using System.Runtime.InteropServices;
using AIRobot.Core;
using static AIRobot.Win.Native;

namespace AIRobot.Win;

/// <summary>
/// Real keyboard and mouse input through SendInput. Text is sent as Unicode characters, so any
/// language and any keyboard layout types correctly. Windows silently drops input aimed at a
/// process with higher integrity (an elevated app) — callers check that before relying on this.
/// </summary>
internal sealed class InputSynthesizer
{
    private static readonly int InputSize = Marshal.SizeOf<INPUT>();

    private static readonly Dictionary<string, ushort> Vk = new(StringComparer.OrdinalIgnoreCase)
    {
        ["enter"] = 0x0D, ["tab"] = 0x09, ["escape"] = 0x1B, ["space"] = 0x20, ["backspace"] = 0x08,
        ["delete"] = 0x2E, ["insert"] = 0x2D, ["home"] = 0x24, ["end"] = 0x23, ["pageup"] = 0x21, ["pagedown"] = 0x22,
        ["left"] = 0x25, ["up"] = 0x26, ["right"] = 0x27, ["down"] = 0x28,
        ["printscreen"] = 0x2C, ["capslock"] = 0x14, ["numlock"] = 0x90, ["scrolllock"] = 0x91, ["pause"] = 0x13,
        ["apps"] = 0x5D, ["volumeup"] = 0xAF, ["volumedown"] = 0xAE, ["volumemute"] = 0xAD,
        ["playpause"] = 0xB3, ["nexttrack"] = 0xB0, ["prevtrack"] = 0xB1,
        ["plus"] = 0xBB, ["equals"] = 0xBB, ["minus"] = 0xBD, ["comma"] = 0xBC, ["period"] = 0xBE, ["slash"] = 0xBF,
        ["backslash"] = 0xDC, ["semicolon"] = 0xBA, ["quote"] = 0xDE, ["backtick"] = 0xC0,
        ["bracketleft"] = 0xDB, ["bracketright"] = 0xDD,
        ["ctrl"] = 0x11, ["alt"] = 0x12, ["shift"] = 0x10, ["win"] = 0x5B,
    };

    private static readonly HashSet<ushort> Extended = new()
    {
        0x2E, 0x2D, 0x24, 0x23, 0x21, 0x22, 0x25, 0x26, 0x27, 0x28, 0x5B, 0x5C, 0x5D, 0x90, 0x2C, 0x6F,
        0xAF, 0xAE, 0xAD, 0xB3, 0xB0, 0xB1, 0xA3, 0xA5,
    };

    /// <summary>Maps a normalized key name to a virtual-key code, plus any modifiers a character needs (e.g. shift for "@").</summary>
    public static (ushort vk, List<string> extraModifiers) Resolve(string key)
    {
        var extra = new List<string>();
        if (Vk.TryGetValue(key, out var code)) return (code, extra);
        if (key.Length > 1 && key[0] is 'f' or 'F' && int.TryParse(key[1..], out var f) && f is >= 1 and <= 24)
            return ((ushort)(0x70 + f - 1), extra);
        if (key.StartsWith("numpad", StringComparison.OrdinalIgnoreCase) && int.TryParse(key[6..], out var n) && n is >= 0 and <= 9)
            return ((ushort)(0x60 + n), extra);
        if (key.Length == 1)
        {
            var c = key[0];
            if (c is >= 'a' and <= 'z') return ((ushort)(0x41 + (c - 'a')), extra);
            if (c is >= '0' and <= '9') return ((ushort)(0x30 + (c - '0')), extra);
            var scan = VkKeyScanW(c);
            if (scan != -1)
            {
                var shiftState = (scan >> 8) & 0xFF;
                if ((shiftState & 1) != 0) extra.Add("shift");
                if ((shiftState & 2) != 0) extra.Add("ctrl");
                if ((shiftState & 4) != 0) extra.Add("alt");
                return ((ushort)(scan & 0xFF), extra);
            }
        }
        throw new ArgumentException($"unknown key \"{key}\"");
    }

    private static INPUT Key(ushort vk, bool up)
    {
        uint flags = up ? KEYEVENTF_KEYUP : 0;
        if (Extended.Contains(vk)) flags |= KEYEVENTF_EXTENDEDKEY;
        return new INPUT
        {
            type = INPUT_KEYBOARD,
            U = new InputUnion { ki = new KEYBDINPUT { wVk = vk, wScan = (ushort)MapVirtualKeyW(vk, 0), dwFlags = flags } },
        };
    }

    private static INPUT Unicode(char c, bool up) => new()
    {
        type = INPUT_KEYBOARD,
        U = new InputUnion { ki = new KEYBDINPUT { wVk = 0, wScan = c, dwFlags = KEYEVENTF_UNICODE | (up ? KEYEVENTF_KEYUP : 0) } },
    };

    private static void Send(List<INPUT> inputs)
    {
        if (inputs.Count == 0) return;
        var sent = SendInput((uint)inputs.Count, inputs.ToArray(), InputSize);
        if (sent != inputs.Count)
            throw new InvalidOperationException($"Windows accepted {sent} of {inputs.Count} input events (error {Marshal.GetLastWin32Error()}). "
                + "Input is blocked when the target runs as Administrator, on the lock screen, or on a UAC prompt.");
    }

    public void Chord(KeyChord chord)
    {
        var (vk, extra) = Resolve(chord.Key);
        var modifiers = chord.Modifiers.Concat(extra).Distinct().Select(m => Resolve(m).vk).ToList();
        var inputs = new List<INPUT>();
        foreach (var m in modifiers) inputs.Add(Key(m, false));
        inputs.Add(Key(vk, false));
        inputs.Add(Key(vk, true));
        for (var i = modifiers.Count - 1; i >= 0; i--) inputs.Add(Key(modifiers[i], true));
        Send(inputs);
    }

    /// <summary>Types text as Unicode key events. Newlines become Enter and tabs Tab, which every app understands.</summary>
    public void Type(string text, CancellationToken ct)
    {
        ReleaseStuckModifiers();
        var batch = new List<INPUT>();
        void Flush()
        {
            Send(batch);
            batch.Clear();
            Thread.Sleep(8);
        }
        for (var i = 0; i < text.Length; i++)
        {
            ct.ThrowIfCancellationRequested();
            var c = text[i];
            if (c == '\r') { if (i + 1 < text.Length && text[i + 1] == '\n') continue; c = '\n'; }
            if (c == '\n') { batch.Add(Key(0x0D, false)); batch.Add(Key(0x0D, true)); }
            else if (c == '\t') { batch.Add(Key(0x09, false)); batch.Add(Key(0x09, true)); }
            else { batch.Add(Unicode(c, false)); batch.Add(Unicode(c, true)); }
            if (batch.Count >= 64) Flush();
        }
        Flush();
    }

    /// <summary>A modifier physically held (or left down by an earlier chord) would turn typed text into shortcuts.</summary>
    private void ReleaseStuckModifiers()
    {
        var inputs = new List<INPUT>();
        foreach (var vk in new ushort[] { 0x10, 0x11, 0x12, 0x5B, 0x5C })
            if ((GetAsyncKeyState(vk) & 0x8000) != 0) inputs.Add(Key(vk, true));
        if (inputs.Count > 0) Send(inputs);
    }

    private static INPUT Mouse(uint flags, int data = 0) => new()
    {
        type = INPUT_MOUSE,
        U = new InputUnion { mi = new MOUSEINPUT { dwFlags = flags, mouseData = unchecked((uint)data) } },
    };

    /// <summary>A zero-distance mouse move. Makes this process the source of the last input, which Windows requires before it lets SetForegroundWindow succeed.</summary>
    public void Nudge() => Send(new List<INPUT> { Mouse(MOUSEEVENTF_MOVE) });

    public void MoveTo(int x, int y)
    {
        if (!SetCursorPos(x, y)) throw new InvalidOperationException($"could not move the pointer to {x},{y}");
        // A real move event as well, so hover effects and drag tracking see it.
        Send(new List<INPUT> { Mouse(MOUSEEVENTF_MOVE) });
    }

    public void Click(int x, int y, MouseButton button, int clicks)
    {
        var (down, up) = button switch
        {
            MouseButton.Right => (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP),
            MouseButton.Middle => (MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP),
            _ => (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP),
        };
        MoveTo(x, y);
        Thread.Sleep(30);
        for (var i = 0; i < clicks; i++)
        {
            Send(new List<INPUT> { Mouse(down) });
            Thread.Sleep(25);
            Send(new List<INPUT> { Mouse(up) });
            if (i + 1 < clicks) Thread.Sleep(60);
        }
    }

    public void Drag(int x1, int y1, int x2, int y2, double seconds, CancellationToken ct)
    {
        MoveTo(x1, y1);
        Thread.Sleep(40);
        Send(new List<INPUT> { Mouse(MOUSEEVENTF_LEFTDOWN) });
        try
        {
            var steps = Math.Max(8, (int)(seconds * 60));
            var delay = Math.Max(1, (int)(seconds * 1000 / steps));
            for (var i = 1; i <= steps; i++)
            {
                ct.ThrowIfCancellationRequested();
                var t = (double)i / steps;
                SetCursorPos((int)Math.Round(x1 + (x2 - x1) * t), (int)Math.Round(y1 + (y2 - y1) * t));
                Send(new List<INPUT> { Mouse(MOUSEEVENTF_MOVE) });
                Thread.Sleep(delay);
            }
        }
        finally
        {
            Send(new List<INPUT> { Mouse(MOUSEEVENTF_LEFTUP) });
        }
    }

    public void Wheel(int x, int y, string direction, int notches)
    {
        MoveTo(x, y);
        Thread.Sleep(20);
        var horizontal = direction is "left" or "right";
        var sign = direction is "up" or "right" ? 1 : -1;
        for (var i = 0; i < notches; i++)
        {
            Send(new List<INPUT> { Mouse(horizontal ? MOUSEEVENTF_HWHEEL : MOUSEEVENTF_WHEEL, sign * WHEEL_DELTA) });
            Thread.Sleep(15);
        }
    }
}
