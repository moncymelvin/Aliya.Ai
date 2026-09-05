import Foundation
import RobotAdapters
import RobotKit
import Testing
@testable import RobotEngine

@Suite("Deterministic intent parsing")
struct IntentParserTests {
    let parser = IntentParser()

    @Test("A backtick-quoted command is a shell command")
    func backticksMeanShell() throws {
        // Without the backticks, "run X" much more often means "run the project X".
        let parsed = try #require(parser.parse("run `swift build`"))
        guard case .runCommand(let command) = parsed.intent else {
            Issue.record("expected runCommand, got \(parsed.intent)")
            return
        }
        #expect(command.describedText == "swift build")
        #expect(parsed.confidence > 0.9)
    }

    @Test("Pressing and clicking produce element intents")
    func pressVerbs() throws {
        for phrase in ["press Continue", "click the Continue button", "tap \"Continue\""] {
            let parsed = try #require(parser.parse(phrase), "should have parsed \(phrase)")
            guard case .press(let query) = parsed.intent else {
                Issue.record("expected press for \(phrase), got \(parsed.intent)")
                continue
            }
            #expect(query.text?.lowercased().contains("continue") == true)
        }
    }

    @Test("Typing into a named field is distinguished from typing at the cursor")
    func typeIntoField() throws {
        let intoField = try #require(parser.parse("type Ada into the name field"))
        guard case .setText(let query, let text) = intoField.intent else {
            Issue.record("expected setText, got \(intoField.intent)")
            return
        }
        #expect(text == "Ada")
        #expect(query.roleHints.contains(.textField))

        let atCursor = try #require(parser.parse("type hello world"))
        guard case .typeText(let text) = atCursor.intent else {
            Issue.record("expected typeText, got \(atCursor.intent)")
            return
        }
        #expect(text == "hello world")
    }

    @Test("Key chords are parsed with their modifiers")
    func keyChords() throws {
        let parsed = try #require(parser.parse("press key cmd+shift+p"))
        guard case .pressKey(let stroke) = parsed.intent else {
            Issue.record("expected pressKey, got \(parsed.intent)")
            return
        }
        #expect(stroke.key == "p")
        #expect(stroke.modifiers == [.command, .shift])
    }

    @Test("A URL is recognized with or without a scheme")
    func urlParsing() throws {
        for phrase in ["open https://example.com", "go to example.com"] {
            let parsed = try #require(parser.parse(phrase), "should have parsed \(phrase)")
            guard case .openURL(let url, _) = parsed.intent else {
                Issue.record("expected openURL for \(phrase), got \(parsed.intent)")
                continue
            }
            #expect(url.hasPrefix("https://"))
        }
    }

    @Test("An existing directory is opened as a project")
    func directoryIsAProject() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("airobot-parse-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let parsed = try #require(parser.parse("open \(directory.path)"))
        guard case .openProject = parsed.intent else {
            Issue.record("expected openProject, got \(parsed.intent)")
            return
        }
    }

    @Test("Quotes around a target are stripped, including smart quotes")
    func quotesAreStripped() throws {
        // macOS substitutes smart quotes automatically, so pasted UI labels arrive with them.
        for phrase in ["press \"Sign In\"", "press \u{201C}Sign In\u{201D}", "press 'Sign In'"] {
            let parsed = try #require(parser.parse(phrase), "should have parsed \(phrase)")
            guard case .press(let query) = parsed.intent else { continue }
            #expect(query.text == "Sign In")
        }
    }

    @Test("A goal the parser does not recognize returns nothing rather than a guess")
    func unrecognizedGoalsReturnNil() {
        // Returning nil costs one fallthrough. Returning a wrong intent costs a wrong action on
        // a real computer.
        #expect(parser.parse("figure out why the build is broken") == nil)
        #expect(parser.parse("") == nil)
        #expect(parser.parse("make my code better somehow") == nil)
    }

    @Test("Launching only claims applications that are actually installed")
    func launchRequiresInstalledApplication() {
        // Otherwise "open settings" would try to launch a nonexistent app instead of falling
        // through to looking at the screen.
        #expect(parser.parse("launch Definitely Not An Installed App 9000") == nil)
    }
}

@Suite("Project detection")
struct ProjectDetectorTests {

    private func makeProject(_ files: [String: String]) throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("airobot-project-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, contents) in files {
            try contents.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        return directory
    }

    @Test("A Swift package is detected and gets a run command")
    func swiftPackage() throws {
        let directory = try makeProject(["Package.swift": "// swift-tools-version: 6.0"])
        defer { try? FileManager.default.removeItem(at: directory) }

        let project = try #require(ProjectDetector.detect(at: directory.path))
        #expect(project.kind == .swiftPackage)
        #expect(ProjectDetector.runCommand(for: project)?.describedText.contains("swift run") == true)
    }

    @Test("A Node project's run command follows the scripts it actually declares")
    func nodeScriptsAreRead() throws {
        // Assuming `npm start` when the project only defines `dev` is a guess, and a wrong
        // guess here runs an arbitrary command on the user's machine.
        let withDev = try makeProject(["package.json": #"{"scripts": {"dev": "vite"}}"#])
        defer { try? FileManager.default.removeItem(at: withDev) }
        let devProject = try #require(ProjectDetector.detect(at: withDev.path))
        #expect(ProjectDetector.runCommand(for: devProject)?.describedText.contains("run dev") == true)

        let withoutScripts = try makeProject(["package.json": #"{"name": "x"}"#])
        defer { try? FileManager.default.removeItem(at: withoutScripts) }
        let bare = try #require(ProjectDetector.detect(at: withoutScripts.path))
        #expect(ProjectDetector.runCommand(for: bare) == nil)
    }

    @Test("An Xcode project has no generic run command")
    func xcodeHasNoGenericRunCommand() throws {
        // Running an Xcode scheme needs a destination the detector cannot know; the Xcode
        // adapter decides that.
        let directory = try makeProject([:])
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true
        )

        let project = try #require(ProjectDetector.detect(at: directory.path))
        #expect(project.kind == .xcodeProject)
        #expect(ProjectDetector.runCommand(for: project) == nil)
    }

    @Test("A workspace outranks the projects inside it")
    func workspaceWinsOverProject() throws {
        let directory = try makeProject([:])
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["App.xcodeproj", "App.xcworkspace"] {
            try FileManager.default.createDirectory(
                at: directory.appendingPathComponent(name), withIntermediateDirectories: true
            )
        }
        #expect(ProjectDetector.detect(at: directory.path)?.kind == .xcodeWorkspace)
    }

    @Test("Pointing straight at a manifest works as well as at its folder")
    func manifestPathIsAccepted() throws {
        let directory = try makeProject(["Package.swift": "// swift-tools-version: 6.0"])
        defer { try? FileManager.default.removeItem(at: directory) }

        let project = try #require(ProjectDetector.detect(at: directory.appendingPathComponent("Package.swift").path))
        #expect(project.kind == .swiftPackage)
        #expect(project.rootPath == directory.path.replacingOccurrences(of: "/private", with: "")
            || project.rootPath == directory.path)
    }

    @Test("A folder with no markers is reported as unknown, not misidentified")
    func unknownProject() throws {
        let directory = try makeProject(["notes.txt": "hello"])
        defer { try? FileManager.default.removeItem(at: directory) }

        let project = try #require(ProjectDetector.detect(at: directory.path))
        #expect(project.kind == .unknown)
        #expect(ProjectDetector.runCommand(for: project) == nil)
    }
}

@Suite("Xcode build log parsing")
struct BuildDiagnosticTests {

    @Test("Errors and warnings are extracted with their source locations")
    func parsesDiagnostics() {
        let log = """
        Building for debugging...
        /Users/x/App/Sources/View.swift:42:17: error: cannot find 'foo' in scope
        /Users/x/App/Sources/View.swift:10:5: warning: variable 'y' was never used
        note: something informational
        ** BUILD FAILED **
        """
        let diagnostics = XcodeAdapter.parseDiagnostics(log)

        #expect(diagnostics.filter { $0.severity == .error }.count == 1)
        #expect(diagnostics.filter { $0.severity == .warning }.count == 1)

        let error = diagnostics.first { $0.severity == .error }
        #expect(error?.line == 42)
        #expect(error?.column == 17)
        #expect(error?.file?.hasSuffix("View.swift") == true)
        #expect(error?.message == "cannot find 'foo' in scope")
    }

    @Test("A diagnostic repeated per target is reported once")
    func duplicatesAreCollapsed() {
        // xcodebuild emits the same diagnostic once for every target that compiled the file.
        let line = "/Users/x/A.swift:1:1: error: boom"
        let diagnostics = XcodeAdapter.parseDiagnostics([line, line, line].joined(separator: "\n"))
        #expect(diagnostics.count == 1)
    }

    @Test("Ordinary build output produces no diagnostics")
    func plainOutputIsIgnored() {
        #expect(XcodeAdapter.parseDiagnostics("Compiling A.swift\nLinking App\n** BUILD SUCCEEDED **").isEmpty)
    }
}
