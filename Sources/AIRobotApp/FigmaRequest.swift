import Foundation

/// "Download all the images from this Figma frame into a folder per title."
///
/// The robot already knows how to do this — `airobot figma pull` walks the node tree, resolves
/// every image fill to its original upload, and writes one folder per activity with its steps
/// inside. What was missing was a way to *ask* for it in a sentence, which is what this parses.
///
/// A Figma URL carries both halves of the job: the file key and the node. Rather than make the
/// person dig those out, take the URL they already have in the address bar.
struct FigmaRequest: Sendable, Equatable {
    /// The file key, from `/design/<key>/…`.
    let fileKey: String
    /// The node in the API's own form — the URL writes `108-6449`, the API wants `108:6449`.
    let nodeID: String
    /// Where the folders land.
    let outputDirectory: URL
    /// The file's own name, for saying something human back.
    let title: String

    static func parse(_ command: String) -> FigmaRequest? {
        let lowered = command.lowercased()
        guard lowered.contains("figma") else { return nil }

        // Asking *about* Figma is not asking to download it.
        let verbs = ["download", "pull", "save", "export", "grab", "fetch", "get"]
        guard verbs.contains(where: lowered.contains) else { return nil }

        guard let range = command.range(
            of: #"https?://[^\s]*figma\.com/[^\s]+"#, options: .regularExpression
        ) else { return nil }

        guard let components = URLComponents(string: String(command[range])) else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        guard let marker = parts.firstIndex(where: { $0 == "design" || $0 == "file" }),
              parts.count > marker + 1 else { return nil }

        let key = parts[marker + 1]
        let slug = parts.count > marker + 2 ? parts[marker + 2] : "Figma-Export"

        // The node is what pins this to one frame rather than the whole file.
        guard let node = components.queryItems?
            .first(where: { $0.name == "node-id" })?.value, !node.isEmpty else { return nil }

        return FigmaRequest(
            fileKey: key,
            nodeID: node.replacingOccurrences(of: "-", with: ":"),
            outputDirectory: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Downloads")
                .appendingPathComponent(slug),
            title: slug.replacingOccurrences(of: "-", with: " ")
        )
    }
}
