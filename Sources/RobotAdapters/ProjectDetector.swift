import Foundation
import RobotKit

/// What kind of project lives at a path, and how to build and run it.
///
/// This is the knowledge that lets "run the project" resolve to a command instead of a hunt for
/// a Run button. Detection is by marker file, in a fixed priority order — a Swift package that
/// also has a `package.json` for its docs site is still a Swift package.
public struct ProjectDescriptor: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable {
        case xcodeWorkspace
        case xcodeProject
        case swiftPackage
        case node
        case python
        case rust
        case go
        case make
        case gradle
        case flutter
        case unknown
    }

    public var kind: Kind
    public var rootPath: String
    /// The specific project/workspace file, when the kind has one.
    public var primaryFile: String?
    public var displayName: String

    public init(kind: Kind, rootPath: String, primaryFile: String? = nil, displayName: String) {
        self.kind = kind
        self.rootPath = rootPath
        self.primaryFile = primaryFile
        self.displayName = displayName
    }
}

public enum ProjectDetector {

    /// Identify the project rooted at `path`.
    ///
    /// Accepts a file as well as a directory — pointing at `Package.swift` or an `.xcodeproj`
    /// should work as naturally as pointing at the folder that contains it.
    public static func detect(at path: String) -> ProjectDescriptor? {
        let expanded = (path as NSString).expandingTildeInPath
        let fileManager = FileManager.default

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: expanded, isDirectory: &isDirectory) else { return nil }

        // A path pointing straight at a project file: use its parent as the root.
        if !isDirectory.boolValue || expanded.hasSuffix(".xcodeproj") || expanded.hasSuffix(".xcworkspace") {
            let name = (expanded as NSString).lastPathComponent
            let parent = (expanded as NSString).deletingLastPathComponent
            if expanded.hasSuffix(".xcworkspace") {
                return ProjectDescriptor(kind: .xcodeWorkspace, rootPath: parent, primaryFile: expanded, displayName: name)
            }
            if expanded.hasSuffix(".xcodeproj") {
                return ProjectDescriptor(kind: .xcodeProject, rootPath: parent, primaryFile: expanded, displayName: name)
            }
            if name == "Package.swift" {
                return ProjectDescriptor(kind: .swiftPackage, rootPath: parent, primaryFile: expanded, displayName: (parent as NSString).lastPathComponent)
            }
            if name == "package.json" {
                return ProjectDescriptor(kind: .node, rootPath: parent, primaryFile: expanded, displayName: (parent as NSString).lastPathComponent)
            }
            return nil
        }

        let entries = (try? fileManager.contentsOfDirectory(atPath: expanded)) ?? []
        let displayName = (expanded as NSString).lastPathComponent

        func entry(_ name: String) -> String? {
            entries.contains(name) ? (expanded as NSString).appendingPathComponent(name) : nil
        }
        func entry(withExtension ext: String) -> String? {
            entries.first { $0.hasSuffix(".\(ext)") }.map { (expanded as NSString).appendingPathComponent($0) }
        }

        // Order matters: a workspace supersedes the projects inside it, and an Xcode project
        // supersedes a bare Package.swift sitting next to it.
        if let workspace = entry(withExtension: "xcworkspace") {
            return ProjectDescriptor(kind: .xcodeWorkspace, rootPath: expanded, primaryFile: workspace, displayName: displayName)
        }
        if let project = entry(withExtension: "xcodeproj") {
            return ProjectDescriptor(kind: .xcodeProject, rootPath: expanded, primaryFile: project, displayName: displayName)
        }
        if let manifest = entry("pubspec.yaml") {
            return ProjectDescriptor(kind: .flutter, rootPath: expanded, primaryFile: manifest, displayName: displayName)
        }
        if let manifest = entry("Package.swift") {
            return ProjectDescriptor(kind: .swiftPackage, rootPath: expanded, primaryFile: manifest, displayName: displayName)
        }
        if let manifest = entry("Cargo.toml") {
            return ProjectDescriptor(kind: .rust, rootPath: expanded, primaryFile: manifest, displayName: displayName)
        }
        if let manifest = entry("go.mod") {
            return ProjectDescriptor(kind: .go, rootPath: expanded, primaryFile: manifest, displayName: displayName)
        }
        if let manifest = entry("package.json") {
            return ProjectDescriptor(kind: .node, rootPath: expanded, primaryFile: manifest, displayName: displayName)
        }
        if let manifest = entry("build.gradle") ?? entry("build.gradle.kts") ?? entry("settings.gradle") {
            return ProjectDescriptor(kind: .gradle, rootPath: expanded, primaryFile: manifest, displayName: displayName)
        }
        if let manifest = entry("pyproject.toml") ?? entry("requirements.txt") ?? entry("setup.py") {
            return ProjectDescriptor(kind: .python, rootPath: expanded, primaryFile: manifest, displayName: displayName)
        }
        if let manifest = entry("Makefile") {
            return ProjectDescriptor(kind: .make, rootPath: expanded, primaryFile: manifest, displayName: displayName)
        }

        return ProjectDescriptor(kind: .unknown, rootPath: expanded, displayName: displayName)
    }

    /// The command that runs this project, if one can be determined without guessing.
    ///
    /// Returns `nil` for kinds where "run" is genuinely ambiguous, rather than inventing a
    /// plausible command. Guessing wrong here means executing an arbitrary command on the
    /// user's machine, so silence is the correct answer when unsure.
    public static func runCommand(for project: ProjectDescriptor) -> ShellCommand? {
        switch project.kind {
        case .swiftPackage:
            return ShellCommand(executable: "/usr/bin/swift", arguments: ["run"],
                                workingDirectory: project.rootPath, timeout: 600)
        case .node:
            guard let scripts = packageScripts(at: project) else { return nil }
            // Honour what the project actually declares rather than assuming `npm start`.
            for candidate in ["dev", "start", "serve"] where scripts.contains(candidate) {
                return ShellCommand(executable: "/usr/bin/env", arguments: ["npm", "run", candidate],
                                    workingDirectory: project.rootPath, timeout: 600)
            }
            return nil
        case .rust:
            return ShellCommand(executable: "/usr/bin/env", arguments: ["cargo", "run"],
                                workingDirectory: project.rootPath, timeout: 600)
        case .go:
            return ShellCommand(executable: "/usr/bin/env", arguments: ["go", "run", "."],
                                workingDirectory: project.rootPath, timeout: 600)
        case .flutter:
            return ShellCommand(executable: "/usr/bin/env", arguments: ["flutter", "run"],
                                workingDirectory: project.rootPath, timeout: 900)
        case .make:
            return ShellCommand(executable: "/usr/bin/make", arguments: ["run"],
                                workingDirectory: project.rootPath, timeout: 600)
        case .xcodeProject, .xcodeWorkspace, .python, .gradle, .unknown:
            // Xcode "run" needs a scheme and a destination — the Xcode adapter decides that.
            // The others have no single conventional entry point.
            return nil
        }
    }

    /// The command that builds this project.
    public static func buildCommand(for project: ProjectDescriptor) -> ShellCommand? {
        switch project.kind {
        case .swiftPackage:
            return ShellCommand(executable: "/usr/bin/swift", arguments: ["build"],
                                workingDirectory: project.rootPath, timeout: 900)
        case .node:
            guard let scripts = packageScripts(at: project), scripts.contains("build") else { return nil }
            return ShellCommand(executable: "/usr/bin/env", arguments: ["npm", "run", "build"],
                                workingDirectory: project.rootPath, timeout: 900)
        case .rust:
            return ShellCommand(executable: "/usr/bin/env", arguments: ["cargo", "build"],
                                workingDirectory: project.rootPath, timeout: 900)
        case .go:
            return ShellCommand(executable: "/usr/bin/env", arguments: ["go", "build", "./..."],
                                workingDirectory: project.rootPath, timeout: 900)
        case .gradle:
            return ShellCommand(executable: "/usr/bin/env", arguments: ["./gradlew", "build"],
                                workingDirectory: project.rootPath, timeout: 1800)
        case .flutter:
            return ShellCommand(executable: "/usr/bin/env", arguments: ["flutter", "build", "apk", "--debug"],
                                workingDirectory: project.rootPath, timeout: 1800)
        case .make:
            return ShellCommand(executable: "/usr/bin/make", arguments: [],
                                workingDirectory: project.rootPath, timeout: 900)
        case .xcodeProject, .xcodeWorkspace, .python, .unknown:
            return nil
        }
    }

    /// The command that runs this project's tests.
    ///
    /// "Run the tests" is the request this whole adapter layer exists to answer without touching
    /// a UI: every one of these is deterministic, has an exit code, and produces output a machine
    /// can read. Clicking a Run button in an editor to do the same thing would be slower, less
    /// reliable, and would tell the robot far less about what happened.
    public static func testCommand(for project: ProjectDescriptor) -> ShellCommand? {
        switch project.kind {
        case .swiftPackage:
            return ShellCommand(executable: "/usr/bin/swift", arguments: ["test"],
                                workingDirectory: project.rootPath, timeout: 1800)
        case .node:
            guard let scripts = packageScripts(at: project), scripts.contains("test") else { return nil }
            return ShellCommand(executable: "/usr/bin/env", arguments: ["npm", "test", "--silent"],
                                workingDirectory: project.rootPath, timeout: 1800)
        case .rust:
            return ShellCommand(executable: "/usr/bin/env", arguments: ["cargo", "test"],
                                workingDirectory: project.rootPath, timeout: 1800)
        case .go:
            return ShellCommand(executable: "/usr/bin/env", arguments: ["go", "test", "./..."],
                                workingDirectory: project.rootPath, timeout: 1800)
        case .python:
            // Only when the project says how. Running `pytest` at a directory that never asked
            // for it collects whatever it finds, which is not the same request.
            let root = project.rootPath
            let markers = ["pytest.ini", "pyproject.toml", "setup.cfg", "tox.ini"]
            guard markers.contains(where: { FileManager.default.fileExists(atPath: root + "/" + $0) })
                || FileManager.default.fileExists(atPath: root + "/tests") else { return nil }
            return ShellCommand(executable: "/usr/bin/env", arguments: ["python3", "-m", "pytest", "-q"],
                                workingDirectory: root, timeout: 1800)
        case .gradle:
            return ShellCommand(executable: "/usr/bin/env", arguments: ["./gradlew", "test"],
                                workingDirectory: project.rootPath, timeout: 1800)
        case .flutter:
            return ShellCommand(executable: "/usr/bin/env", arguments: ["flutter", "test"],
                                workingDirectory: project.rootPath, timeout: 1800)
        case .make:
            return ShellCommand(executable: "/usr/bin/make", arguments: ["test"],
                                workingDirectory: project.rootPath, timeout: 1800)
        case .xcodeProject, .xcodeWorkspace:
            // `xcodebuild test` needs a scheme and a destination. The Xcode adapter decides those.
            return nil
        case .unknown:
            return nil
        }
    }

    private static func packageScripts(at project: ProjectDescriptor) -> Set<String>? {
        guard let manifest = project.primaryFile,
              let data = FileManager.default.contents(atPath: manifest),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scripts = json["scripts"] as? [String: Any] else { return nil }
        return Set(scripts.keys)
    }
}
