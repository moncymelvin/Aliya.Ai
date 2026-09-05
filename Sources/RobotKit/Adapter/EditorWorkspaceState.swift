import Foundation

/// What an editor is currently working on.
public struct EditorWorkspaceState: Sendable, Hashable, Codable {
    public var editor: String
    /// Folders the editor has open, most recent first.
    public var openFolders: [String]
    /// The folder the *frontmost* window is showing, when that can be determined.
    public var activeFolder: String?
    /// The file the frontmost window is showing, from its title.
    public var activeFile: String?
    /// True when the window title says there are unsaved changes.
    public var hasUnsavedChanges: Bool
    /// The project the active folder turns out to be, so "run the tests" has an answer.
    public var projectKind: String?
    public var testCommand: String?

    public init(
        editor: String,
        openFolders: [String] = [],
        activeFolder: String? = nil,
        activeFile: String? = nil,
        hasUnsavedChanges: Bool = false,
        projectKind: String? = nil,
        testCommand: String? = nil
    ) {
        self.editor = editor
        self.openFolders = openFolders
        self.activeFolder = activeFolder
        self.activeFile = activeFile
        self.hasUnsavedChanges = hasUnsavedChanges
        self.projectKind = projectKind
        self.testCommand = testCommand
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            editor: try container.decode(String.self, forKey: .editor, default: ""),
            openFolders: try container.decode([String].self, forKey: .openFolders, default: []),
            activeFolder: try container.decodeIfPresent(String.self, forKey: .activeFolder),
            activeFile: try container.decodeIfPresent(String.self, forKey: .activeFile),
            hasUnsavedChanges: try container.decode(Bool.self, forKey: .hasUnsavedChanges, default: false),
            projectKind: try container.decodeIfPresent(String.self, forKey: .projectKind),
            testCommand: try container.decodeIfPresent(String.self, forKey: .testCommand)
        )
    }
}
