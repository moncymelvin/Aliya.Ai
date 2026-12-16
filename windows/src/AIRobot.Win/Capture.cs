using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using AIRobot.Core;
using global::Windows.Graphics.Imaging;
using global::Windows.Media.Ocr;
using OcrLine = AIRobot.Core.OcrLine;
using global::Windows.Storage.Streams;

namespace AIRobot.Win;

/// <summary>Screen pixels: capture (GDI) and text recognition (Windows.Media.Ocr, built into Windows 10/11).</summary>
internal static class ScreenReader
{
    public static Bitmap Grab(AIRobot.Core.Rect region)
    {
        var bmp = new Bitmap(region.Width, region.Height, PixelFormat.Format32bppArgb);
        using var g = Graphics.FromImage(bmp);
        g.CopyFromScreen(region.X, region.Y, 0, 0, new Size(region.Width, region.Height), CopyPixelOperation.SourceCopy);
        return bmp;
    }

    /// <summary>Clamps a region to the virtual screen (all monitors).</summary>
    public static AIRobot.Core.Rect Clamp(AIRobot.Core.Rect r)
    {
        var vs = Native.VirtualScreen();
        var x1 = Math.Max(r.X, vs.X);
        var y1 = Math.Max(r.Y, vs.Y);
        var x2 = Math.Min(r.Right, vs.Right);
        var y2 = Math.Min(r.Bottom, vs.Bottom);
        if (x2 <= x1 || y2 <= y1) throw new ArgumentException($"region {r} is outside the screen ({vs})");
        return new AIRobot.Core.Rect(x1, y1, x2 - x1, y2 - y1);
    }

    public static ScreenImage Capture(AIRobot.Core.Rect region, int maxLongestEdge)
    {
        region = Clamp(region);
        using var full = Grab(region);
        var scale = Math.Min(1.0, (double)maxLongestEdge / Math.Max(region.Width, region.Height));
        using var output = scale < 1.0 ? Resize(full, scale) : (Bitmap)full.Clone();
        using var ms = new MemoryStream();
        output.Save(ms, ImageFormat.Png);
        return new ScreenImage(ms.ToArray(), output.Width, output.Height, region, scale);
    }

    private static Bitmap Resize(Bitmap source, double scale)
    {
        var w = Math.Max(1, (int)Math.Round(source.Width * scale));
        var h = Math.Max(1, (int)Math.Round(source.Height * scale));
        var bmp = new Bitmap(w, h, PixelFormat.Format32bppArgb);
        using var g = Graphics.FromImage(bmp);
        g.InterpolationMode = InterpolationMode.HighQualityBicubic;
        g.PixelOffsetMode = PixelOffsetMode.HighQuality;
        g.DrawImage(source, 0, 0, w, h);
        return bmp;
    }

    public static async Task<IReadOnlyList<OcrLine>> RecognizeAsync(AIRobot.Core.Rect region)
    {
        region = Clamp(region);
        var engine = OcrEngine.TryCreateFromUserProfileLanguages()
                     ?? throw new InvalidOperationException("Windows OCR is not available: no OCR language pack is installed for the user's languages (Settings > Time & language > Language).");

        using var full = Grab(region);
        // Small text recognises better when enlarged; the engine has a maximum dimension.
        var max = (double)OcrEngine.MaxImageDimension;
        var longest = (double)Math.Max(full.Width, full.Height);
        var scale = 1.0;
        if (longest > max) scale = max / longest;
        else if (longest < 1200) scale = Math.Min(2.0, max / longest);
        using var img = Math.Abs(scale - 1.0) > 0.01 ? Resize(full, scale) : (Bitmap)full.Clone();

        using var ms = new MemoryStream();
        img.Save(ms, ImageFormat.Png);
        using var stream = new InMemoryRandomAccessStream();
        using (var writer = new DataWriter(stream))
        {
            writer.WriteBytes(ms.ToArray());
            await writer.StoreAsync();
            await writer.FlushAsync();
            writer.DetachStream();
        }
        stream.Seek(0);
        var decoder = await BitmapDecoder.CreateAsync(stream);
        using var software = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied);
        var result = await engine.RecognizeAsync(software);

        var lines = new List<OcrLine>();
        foreach (var line in result.Lines)
        {
            if (line.Words.Count == 0) continue;
            double minX = double.MaxValue, minY = double.MaxValue, maxX = 0, maxY = 0;
            foreach (var w in line.Words)
            {
                var b = w.BoundingRect;
                minX = Math.Min(minX, b.X); minY = Math.Min(minY, b.Y);
                maxX = Math.Max(maxX, b.X + b.Width); maxY = Math.Max(maxY, b.Y + b.Height);
            }
            var bounds = new AIRobot.Core.Rect(
                region.X + (int)Math.Round(minX / scale), region.Y + (int)Math.Round(minY / scale),
                (int)Math.Round((maxX - minX) / scale), (int)Math.Round((maxY - minY) / scale));
            lines.Add(new OcrLine(line.Text, bounds));
        }
        return lines;
    }

    public static IReadOnlyList<string> OcrLanguages()
    {
        try { return OcrEngine.AvailableRecognizerLanguages.Select(l => l.LanguageTag).ToList(); }
        catch { return Array.Empty<string>(); }
    }
}

/// <summary>The clipboard needs a single-threaded apartment; each call gets its own STA thread.</summary>
internal static class ClipboardAccess
{
    public static Task<T> OnSta<T>(Func<T> work)
    {
        var tcs = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try
            {
                Exception? last = null;
                for (var attempt = 0; attempt < 10; attempt++)
                {
                    try { tcs.SetResult(work()); return; }
                    catch (System.Runtime.InteropServices.ExternalException ex) { last = ex; Thread.Sleep(50); } // another app holds the clipboard
                }
                tcs.SetException(last ?? new InvalidOperationException("clipboard unavailable"));
            }
            catch (Exception ex) { tcs.TrySetException(ex); }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.IsBackground = true;
        thread.Start();
        return tcs.Task;
    }

    public static Task<string?> GetText() => OnSta<string?>(() =>
        System.Windows.Forms.Clipboard.ContainsText() ? System.Windows.Forms.Clipboard.GetText() : null);

    public static Task<bool> SetText(string text) => OnSta(() =>
    {
        if (text.Length == 0) System.Windows.Forms.Clipboard.Clear();
        else System.Windows.Forms.Clipboard.SetText(text);
        return true;
    });
}
