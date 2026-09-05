import Foundation
import RobotKit
import RobotMacOS

/// The Figma half of a real task: pull the images for a design file straight from the Figma REST
/// API, using the personal access token the robot keeps in its keychain.
///
/// This is deliberately *not* MCP and *not* the browser. Getting a token is a UI task the robot
/// does by driving Figma's settings page; using it is an HTTP task the robot does from its own
/// command-line tier. The token is read from `CredentialStore` (keychain first, environment as a
/// documented fallback), registered for redaction, and sent only in the `X-Figma-Token` header to
/// `api.figma.com`. It is never printed, logged, or sent anywhere else. The image bytes come from
/// pre-signed CDN URLs that carry their own authorization, so downloads need no token at all.
extension AIRobotCLI {

    static func figmaCommand(_ arguments: Arguments) async throws {
        let store = CredentialStore()
        guard let resolved = store.resolve("FIGMA_ACCESS_TOKEN"), !resolved.value.isEmpty else {
            throw CLIError.failed(
                "no FIGMA_ACCESS_TOKEN available — capture one with:\n"
                + "  airobot credentials capture-clipboard FIGMA_ACCESS_TOKEN")
        }
        let token = resolved.value
        let positional = arguments.positional

        switch positional.first ?? "me" {
        case "me":
            let data = try await figmaGET("/v1/me", token: token)
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let handle = obj["handle"] as? String ?? "?"
                let email = obj["email"] as? String ?? "?"
                print("\(Style.green("✓")) authenticated as \(handle) <\(email)>  (token from \(resolved.source.rawValue))")
            } else {
                FileHandle.standardOutput.write(data)
            }

        case "get":
            guard let path = positional.dropFirst().first else {
                throw CLIError.usage("airobot figma get <api-path> [--out FILE]")
            }
            let data = try await figmaGET(path, token: token)
            if let out = arguments.flag("out") {
                let expanded = (out as NSString).expandingTildeInPath
                try data.write(to: URL(fileURLWithPath: expanded))
                print("wrote \(data.count) bytes → \(expanded)")
            } else {
                FileHandle.standardOutput.write(data)
            }

        case "pull":
            guard let key = positional.dropFirst(1).first, let node = positional.dropFirst(2).first else {
                throw CLIError.usage("airobot figma pull <fileKey> <nodeId> --out DIR")
            }
            let out = (arguments.flag("out") ?? "~/Downloads/Figma-Export")
            try await figmaPull(key: key, nodeId: node, outDir: (out as NSString).expandingTildeInPath, token: token)

        default:
            throw CLIError.usage("airobot figma <me|get PATH|pull KEY NODE --out DIR>")
        }
    }

    // MARK: - Pull

    /// Download every activity's cover and step images from a section node into one folder per
    /// activity, named by the activity's on-canvas title.
    static func figmaPull(key: String, nodeId: String, outDir: String, token: String) async throws {
        print("Fetching the design tree…")
        let treeData = try await figmaGET("/v1/files/\(key)/nodes?ids=\(nodeId)", token: token)
        print("Fetching original image references…")
        let fillsData = try await figmaGET("/v1/files/\(key)/images", token: token)

        // imageRef -> pre-signed CDN URL for the original uploaded asset (full source resolution).
        let refToURL: [String: String] = {
            guard let root = try? JSONSerialization.jsonObject(with: fillsData) as? [String: Any],
                  let meta = root["meta"] as? [String: Any],
                  let images = meta["images"] as? [String: String] else { return [:] }
            return images
        }()

        guard let treeRoot = try? JSONSerialization.jsonObject(with: treeData) as? [String: Any],
              let nodes = treeRoot["nodes"] as? [String: Any],
              let entry = nodes[nodeId] as? [String: Any],
              let document = entry["document"] as? [String: Any] else {
            throw CLIError.failed("could not parse the section node \(nodeId)")
        }

        let sectionName = document["name"] as? String ?? "section"
        let activities = document["children"] as? [[String: Any]] ?? []
        print("Section \"\(sectionName)\" — \(activities.count) activities\n")

        // ---- tree helpers ----
        func children(_ n: [String: Any]) -> [[String: Any]] { n["children"] as? [[String: Any]] ?? [] }
        func imageRef(of n: [String: Any]) -> String? {
            guard let fills = n["fills"] as? [[String: Any]] else { return nil }
            for f in fills where (f["type"] as? String) == "IMAGE" {
                if let r = f["imageRef"] as? String { return r }
            }
            return nil
        }
        func firstImageRef(in n: [String: Any]) -> String? {
            if let r = imageRef(of: n) { return r }
            for c in children(n) { if let r = firstImageRef(in: c) { return r } }
            return nil
        }
        func texts(in n: [String: Any], into arr: inout [String]) {
            if (n["type"] as? String) == "TEXT", let s = n["characters"] as? String { arr.append(s) }
            for c in children(n) { texts(in: c, into: &arr) }
        }

        // ---- build the download plan ----
        struct Job: Sendable { let dir: String; let base: String; let url: String }
        var jobs: [Job] = []
        var missing = 0
        var usedFolders = Set<String>()

        for (index, activity) in activities.enumerated() {
            let kids = children(activity)
            let stepsFrame = kids.first { ($0["name"] as? String) == "Steps" }
            let coverFrame = kids.first { ($0["name"] as? String) != "Steps" }

            // Title: the longest text in the cover frame (labels like "251" lose to the real title).
            var title = activity["name"] as? String ?? "Activity_\(index + 1)"
            if let cover = coverFrame {
                var ts: [String] = []; texts(in: cover, into: &ts)
                if let longest = ts.max(by: { $0.count < $1.count }), !longest.isEmpty { title = longest }
            }

            var folderName = sanitizeFolder(title)
            // Guard against two activities resolving to the same folder.
            if usedFolders.contains(folderName.lowercased()) {
                folderName = "\(folderName) (\(index + 1))"
            }
            usedFolders.insert(folderName.lowercased())
            let dir = outDir + "/" + folderName

            var planned: [(String, String)] = []   // (base, imageRef)
            if let cover = coverFrame, let ref = firstImageRef(in: cover) { planned.append(("cover", ref)) }
            if let steps = stepsFrame {
                // Order step frames by reading order (top-to-bottom, then left-to-right) and
                // number them sequentially. Numbering by the on-canvas "Step N" label instead is
                // unsafe: those labels can repeat or skip, and two "step-4"s would silently
                // overwrite one another — losing an image.
                let stepFrames = children(steps)
                    .compactMap { frame -> (x: Double, y: Double, ref: String)? in
                        guard let ref = firstImageRef(in: frame) else { return nil }
                        let box = frame["absoluteBoundingBox"] as? [String: Any]
                        let x = (box?["x"] as? Double) ?? 0
                        let y = (box?["y"] as? Double) ?? 0
                        return (x, y, ref)
                    }
                    .sorted { a, b in
                        if abs(a.y - b.y) > 50 { return a.y < b.y }
                        return a.x < b.x
                    }
                for (i, s) in stepFrames.enumerated() {
                    planned.append(("step-\(i + 1)", s.ref))
                }
            }

            for (base, ref) in planned {
                if let url = refToURL[ref] {
                    jobs.append(Job(dir: dir, base: base, url: url))
                } else {
                    missing += 1
                }
            }
            print("  \(pad("\(index + 1)/\(activities.count)", 8))\(pad(folderName, 46)) \(planned.count) image(s)")
        }

        print("\nPlanned \(jobs.count) downloads into \(outDir)\(missing > 0 ? "  (\(missing) refs had no source URL)" : "")")
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        // ---- download, bounded concurrency ----
        var ok = 0, fail = 0, done = 0
        let total = jobs.count
        var cursor = 0
        let batchSize = 8
        while cursor < jobs.count {
            let batch = Array(jobs[cursor..<min(cursor + batchSize, jobs.count)])
            await withTaskGroup(of: Bool.self) { group in
                for job in batch {
                    group.addTask { await downloadImage(job.url, toDir: job.dir, base: job.base) }
                }
                for await success in group { if success { ok += 1 } else { fail += 1 } }
            }
            cursor += batchSize
            done = ok + fail
            FileHandle.standardError.write(Data("\r  downloaded \(done)/\(total)…".utf8))
        }
        FileHandle.standardError.write(Data("\n".utf8))
        print("\n\(Style.green("✓")) done — \(ok) images saved, \(fail) failed, into \(outDir)")
    }

    // MARK: - HTTP

    /// One session for every Figma call, with a hard resource ceiling so a throttled or stalled
    /// response fails fast instead of hanging the whole run.
    static let httpSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 240
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: cfg)
    }()

    static func figmaGET(_ path: String, token: String) async throws -> Data {
        let full = path.hasPrefix("http") ? path : "https://api.figma.com" + path
        guard let url = URLComponents(string: full)?.url else {
            throw CLIError.failed("not a valid Figma API path: \(path)")
        }
        var request = URLRequest(url: url)
        request.setValue(token, forHTTPHeaderField: "X-Figma-Token")
        request.timeoutInterval = 60
        let (data, response) = try await AIRobotCLI.httpSession.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CLIError.failed("no HTTP response from Figma") }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data.prefix(600), encoding: .utf8) ?? "<binary>"
            throw CLIError.failed("Figma API \(http.statusCode) for \(url.path): \(body)")
        }
        return data
    }

    /// Fetch one pre-signed CDN image and write it into `dir` with an extension chosen from the
    /// response's content type. Returns whether it succeeded; a single failure never aborts a run.
    static func downloadImage(_ urlString: String, toDir dir: String, base: String) async -> Bool {
        guard let url = URL(string: urlString) else { return false }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 120
            let (data, response) = try await AIRobotCLI.httpSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty else {
                return false
            }
            let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            let ext: String
            if ct.contains("png") { ext = "png" }
            else if ct.contains("jpeg") || ct.contains("jpg") { ext = "jpg" }
            else if ct.contains("webp") { ext = "webp" }
            else if ct.contains("gif") { ext = "gif" }
            else if ct.contains("svg") { ext = "svg" }
            else { ext = "png" }
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: "\(dir)/\(base).\(ext)"))
            return true
        } catch {
            return false
        }
    }

    /// A filesystem-safe folder name that still reads like the title.
    static func sanitizeFolder(_ raw: String) -> String {
        let collapsed = raw.replacingOccurrences(of: "\n", with: " ")
        var out = ""
        for ch in collapsed {
            if "/\\:*?\"<>|".contains(ch) { out.append("-") }
            else { out.append(ch) }
        }
        out = out.trimmingCharacters(in: .whitespaces)
        out = out.replacingOccurrences(of: "  ", with: " ")
        if out.count > 120 { out = String(out.prefix(120)).trimmingCharacters(in: .whitespaces) }
        return out.isEmpty ? "Untitled" : out
    }
}
