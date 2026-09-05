import CoreGraphics
import Foundation
import RobotKit
import RobotMacOS

/// A real-time controller for RopeClimb — the "body acts fast" half of the split.
///
/// The brain understands the game in ~4-second turns; this loop runs many times a second, which
/// is what a real-time physics game needs. It is deliberately game-specific: general reasoning
/// sets the goal ("clear this level"), and this hand-written policy executes it, the same way a
/// person's reflexes execute an intention they did not have to think through.
///
/// The model, read from the game's own source:
///   • One cursor grabs the *nearest* rope handle (handles hang at the left/right screen edges).
///   • Releasing pays the rope out — the ring sinks, accelerating. So height is only held by
///     pulling, and climbing is *alternating* pulls faster than the slip.
///   • Pulling the left rope swings the ring up-and-left; the right, up-and-right. So to climb
///     while centering under the finish, pull whichever side is *opposite* the ring's drift.
///
/// Perception is a gold-blob centroid: the ring is a bright gold torus, unmistakable on the green
/// board. The finish hole is gold too but fixed at the top, so the top band is ignored.
struct RopeClimbPlayer {

    let window: RobotRect      // the game window, in screen points
    let capturer = ScreenCapturer()
    let input = InputSynthesizer()

    /// Where the ring is, in screen points, plus how strong the detection was.
    struct Sighting { let x: Double; let y: Double; let pixels: Int }

    /// Find the ring: the gold blob below the finish band. Returns screen-point coordinates.
    func locateRing(topSkip: Double = 0.16, bottomSkip: Double = 0.02) async -> Sighting? {
        guard let frame = try? await capturer.capture(.region(window)) else { return nil }
        let image = frame.image
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }

        var data = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        // The ring and the gold STARS and the finish hole are all gold, so "lowest gold" latches
        // onto a star the moment the ring climbs past it — which is exactly why the controller
        // went blind. Instead: label connected gold regions and take the LARGEST one (the ring is
        // a fat torus, ~700px; stars are small), ignoring the fixed finish hole in the top band.
        // Done on a half-res mask so the flood fill is cheap enough for a real-time loop.
        let mw = w / 2, mh = h / 2
        var mask = [Bool](repeating: false, count: mw * mh)
        for my in 0..<mh {
            for mx in 0..<mw {
                let i = (my * 2 * w + mx * 2) * 4
                let r = data[i], g = data[i + 1], b = data[i + 2]
                if r > 175 && g > 130 && b < 115 && Int(r) + Int(g) > 330 { mask[my * mw + mx] = true }
            }
        }
        // Flood-fill connected components; track the largest whose centre sits below the finish
        // band (top of screen = high data-row = high `my` here, since row 0 is screen-bottom).
        var visited = [Bool](repeating: false, count: mw * mh)
        var stack = [Int]()
        var bestSize = 0, bestSumX = 0, bestSumY = 0
        let finishFloor = Int(Double(mh) * (1.0 - topSkip))   // ignore blobs above this (finish)
        for start in 0..<(mw * mh) where mask[start] && !visited[start] {
            stack.removeAll(keepingCapacity: true); stack.append(start)
            visited[start] = true
            var size = 0, sx = 0, sy = 0
            while let idx = stack.popLast() {
                let cx = idx % mw, cy = idx / mw
                size += 1; sx += cx; sy += cy
                let neighbours = [idx - 1, idx + 1, idx - mw, idx + mw]
                if cx > 0, mask[idx-1], !visited[idx-1] { visited[idx-1] = true; stack.append(idx-1) }
                if cx < mw-1, mask[idx+1], !visited[idx+1] { visited[idx+1] = true; stack.append(idx+1) }
                if cy > 0, mask[idx-mw], !visited[idx-mw] { visited[idx-mw] = true; stack.append(idx-mw) }
                if cy < mh-1, mask[idx+mw], !visited[idx+mw] { visited[idx+mw] = true; stack.append(idx+mw) }
                _ = neighbours
            }
            let centreY = sy / max(size, 1)
            if size > bestSize, centreY < finishFloor {   // below the finish band, and largest
                bestSize = size; bestSumX = sx; bestSumY = sy
            }
        }
        guard bestSize > 60 else { return nil }            // ~240px full-res; smaller = a star

        let scale = frame.scale
        let mxCentroid = Double(bestSumX) / Double(bestSize)
        let myCentroid = Double(bestSumY) / Double(bestSize)
        let cx = (mxCentroid * 2.0) / scale + window.minX
        let imageYTopDown = Double(h) - (myCentroid * 2.0)   // half-res→full, bottom-origin→top-down
        let cy = imageYTopDown / scale + window.minY
        return Sighting(x: cx, y: cy, pixels: bestSize * 4)
    }

    /// Ring position plus a safe column to aim for: the black holes in the band just above the
    /// ring are the immediate hazard, so steer toward the widest gap between them rather than
    /// blindly toward centre — the corridor weaves, and dead-centre often IS a hole.
    struct View { let ring: Sighting; let targetNormX: Double }

    func perceive() async -> View? {
        guard let ring = await locateRing() else { return nil }
        guard let frame = try? await capturer.capture(.region(window)) else {
            return View(ring: ring, targetNormX: 0.5)
        }
        let image = frame.image
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return View(ring: ring, targetNormX: 0.5)
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Band ABOVE the ring, in data (bottom-origin) rows. Screen-up = larger data-row.
        let scale = frame.scale
        let ringRowFromBottom = Double(h) - (ring.y - window.minY) * scale
        let lo = Int(ringRowFromBottom + Double(h) * 0.05)      // just above the ring
        let hi = Int(ringRowFromBottom + Double(h) * 0.24)      // a corridor-height ahead
        let bins = 24
        var blocked = [Int](repeating: 0, count: bins)
        var yy = max(0, lo)
        while yy < min(h, hi) {
            let rowBase = yy * w * 4
            var x = 0
            while x < w {
                let i = rowBase + x * 4
                if data[i] < 45 && data[i+1] < 45 && data[i+2] < 45 {   // a hole (black)
                    blocked[min(bins - 1, x * bins / w)] += 1
                }
                x += 1
            }
            yy += 1
        }
        // A bin is a hazard if densely black. Aim for the safe bin nearest the finish column
        // (centre) so we keep climbing up the middle where possible.
        let rows = max(1, min(h, hi) - max(0, lo))
        let threshold = rows * (w / bins) / 6           // ~17% black = a hole spans this bin
        var bestBin = -1, bestScore = Double.greatestFiniteMagnitude
        for b in 4..<(bins - 4) where blocked[b] < threshold {
            let score = abs(Double(b) + 0.5 - Double(bins) / 2)   // prefer centre-ish safe columns
            if score < bestScore { bestScore = score; bestBin = b }
        }
        let targetNormX = bestBin >= 0 ? (Double(bestBin) + 0.5) / Double(bins) : 0.5
        return View(ring: ring, targetNormX: targetNormX)
    }

    /// Tap once to start, then alternate pulls to climb and centre the ring under the finish.
    func play(forSeconds seconds: Double) async {
        // Start the level: a tap anywhere dismisses "TAP TO START".
        try? await input.click(at: RobotPoint(x: window.midX, y: window.midY))
        try? await Task.sleep(for: .milliseconds(400))

        let targetX = window.midX
        let deadline = Date().addingTimeInterval(seconds)
        var best = window.maxY
        var blind = 0
        var preferRight = true      // which side to favour this burst (steering)

        while Date() < deadline {
            // A BURST of rapid alternating pulls with NO capture between them: the only moments
            // both ropes are released (and sinking) are the ~30ms hand-offs, so height sticks.
            // Bias the alternation toward the steering side so we climb while re-centring.
            for k in 0..<10 {
                let alt = (k % 2 == 0)
                let side = alt ? (preferRight ? 1 : 0) : (preferRight ? 0 : 1)
                await pull(side: side)
                if Date() >= deadline { break }
            }

            // One read between bursts: update steering and check for the end.
            guard let ring = await locateRing() else {
                blind += 1
                if blind >= 3 { break }               // a win/lose dialog hides the ring
                continue
            }
            blind = 0
            best = min(best, ring.y)
            if ring.y < window.minY + window.size.height * 0.24 { break }  // at/near the finish
            // Favour the rope OPPOSITE the drift so the ring drifts back toward the finish column.
            preferRight = ring.x < targetX
        }
        let climbed = window.maxY - best
        print(String(format: "stopped — best height reached: %.0f pt above the bottom", climbed))
    }

    /// One quick pull on a rope: grab its handle (which rests near the top pulley after each
    /// release) at the screen edge, and drag it firmly DOWN — that shortens the ring side and
    /// raises it. The handle springs back to the top when released, so the grab point is stable.
    func pull(side: Int) async {
        let w = window.size.width, h = window.size.height
        let x = side == 0 ? window.minX + w * 0.06 : window.maxX - w * 0.06
        let grabY = window.minY + h * 0.21      // where the handle hangs near the pulley
        let toY = window.minY + h * 0.66        // a long, firm pull downward
        try? await input.drag(from: RobotPoint(x: x, y: grabY),
                              to: RobotPoint(x: x, y: toY), seconds: 0.13)
    }

    /// Two-hand play through the game's RobotBridge: hold BOTH ropes and pull together to climb,
    /// balancing left/right to steer the ring up the corridor toward the finish. Writes a control
    /// file the game reads each frame. Because both ropes stay HELD between updates, the ring does
    /// not sink while the controller thinks — the whole reason two hands beat one cursor.
    func playBridge(forSeconds seconds: Double) async {
        let controlPath = "/tmp/ropeclimb-control.txt"
        // Kick the level off (dismiss "TAP TO START"), then the bridge takes over.
        try? await input.click(at: RobotPoint(x: window.midX, y: window.minY + window.size.height * 0.5))
        try? await Task.sleep(for: .milliseconds(400))

        let deadline = Date().addingTimeInterval(seconds)
        let base = 0.30                 // gentler pull → slower, controllable climb
        var blind = 0
        var topNy = 0.0                 // highest the ring reached (normalised, bottom-up)

        while Date() < deadline {
            guard let view = await perceive() else {
                writeControl(controlPath, leftNy: base, rightNy: base)
                blind += 1
                if blind >= 8 { break }
                try? await Task.sleep(for: .milliseconds(60))
                continue
            }
            blind = 0
            let ring = view.ring
            let nx = (ring.x - window.minX) / window.size.width
            let ny = 1.0 - (ring.y - window.minY) / window.size.height   // bottom-up
            topNy = max(topNy, ny)

            // The final approach is where it kept dying: racing up and clipping a hole beside the
            // finish. So above ~60% up, ease the pull (climb slowly) and aim dead at the finish
            // column (0.5), threading precisely into the gold hole rather than a neighbour.
            // The win needs the BALL *at* the finish hole — not above it. Below the hole, climb
            // the safe corridor. At the hole's height (~0.75 of the board), switch to closed-loop
            // HEIGHT-HOLD: pull deeper if below the hole, ease if above it, so the ring parks at
            // the hole and the marble drops in — while locking dead-centre on the gold column.
            // (Pushing forever overshot above the hole; hovering let it sink. Holding is the win.)
            let goalNy = 0.75
            let target: Double, pull: Double, gain: Double, tick: UInt64
            if ny > 0.58 {
                let heightErr = goalNy - ny                     // >0 = below the hole, rise
                pull = max(0.06, min(0.50, base - heightErr * 1.4))
                target = 0.5; gain = 1.2; tick = 45             // lock on the finish column
            } else {
                pull = base; target = view.targetNormX; gain = 0.55; tick = 40
            }
            let errX = nx - target
            let steer = max(-0.14, min(0.14, errX * gain))
            let leftNy = max(0.04, pull - steer)
            let rightNy = max(0.04, pull + steer)
            writeControl(controlPath, leftNy: leftNy, rightNy: rightNy)
            try? await Task.sleep(for: .milliseconds(tick))
        }
        try? FileManager.default.removeItem(atPath: controlPath)   // hand control back
        print(String(format: "bridge stopped — highest the ring reached: %.0f%% up the board", topNy * 100))
    }

    /// One control line: both fingers at the screen edges (where the handles are), both held,
    /// each pulled to its own depth. Written atomically so the game never reads a half-line.
    func writeControl(_ path: String, leftNy: Double, rightNy: Double) {
        let line = String(format: "%.3f %.3f 1 %.3f %.3f 1", 0.06, leftNy, 0.94, rightNy)
        let tmp = path + ".tmp"
        guard (try? line.write(toFile: tmp, atomically: false, encoding: .utf8)) != nil else { return }
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.moveItem(atPath: tmp, toPath: path)
    }
}

extension AIRobotCLI {
    /// `airobot ropeclimb [--scan] [--seconds N]` — the real-time player.
    static func ropeClimbCommand(_ arguments: Arguments) async throws {
        guard let win = RopeClimbLocator.window() else {
            throw CLIError.failed("RopeClimb window not found — launch the game first")
        }
        // Mouse events land on the frontmost window; bring the game forward before playing.
        _ = try? await InputSynthesizer().moveMouse(to: RobotPoint(x: win.midX, y: win.midY))
        RopeClimbLocator.focus()
        try? await Task.sleep(for: .milliseconds(400))
        let player = RopeClimbPlayer(window: win)

        if arguments.has("scan") {
            // Calibration: report where the ring is seen, without touching anything.
            for _ in 0..<5 {
                if let s = await player.locateRing() {
                    print("ring at \(Int(s.x)),\(Int(s.y))  (\(s.pixels) px)  window \(Int(win.minX)),\(Int(win.minY)) \(Int(win.size.width))x\(Int(win.size.height))")
                } else {
                    print("ring not detected")
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
            return
        }

        let seconds = arguments.integer("seconds") ?? 30
        if arguments.has("bridge") {
            await player.playBridge(forSeconds: Double(seconds))
        } else {
            await player.play(forSeconds: Double(seconds))
        }
    }
}


/// Finds the RopeClimb window's screen rectangle via the window server.
enum RopeClimbLocator {
    static func window() -> RobotRect? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infos = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in infos {
            let owner = (info[kCGWindowOwnerName as String] as? String) ?? ""
            guard owner.contains("RopeClimb") else { continue }
            guard let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? CGFloat, let y = bounds["Y"] as? CGFloat,
                  let w = bounds["Width"] as? CGFloat, let h = bounds["Height"] as? CGFloat,
                  w > 100, h > 100 else { continue }
            return RobotRect(x: Double(x), y: Double(y), width: Double(w), height: Double(h))
        }
        return nil
    }

    static func focus() {
        let script = "tell application \"System Events\" to set frontmost of (first process whose name contains \"RopeClimb\") to true"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        p.standardError = Pipe()
        try? p.run(); p.waitUntilExit()
    }
}
