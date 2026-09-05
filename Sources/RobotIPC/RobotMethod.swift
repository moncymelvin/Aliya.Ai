import Foundation

/// Every method the robot's control protocol defines.
///
/// This is the canonical command surface for the local robot, and it is deliberately free of any
/// transport assumption. Nothing here knows whether it arrived over a Unix socket from the CLI or
/// over a WebSocket from a browser extension; a method is a name, a direction and a payload
/// schema. Adding the WebSocket bridge later is a new `MessageTransport`, not a new protocol.
///
/// Direction is part of the type because it is a correctness property, not documentation: a
/// client that sends `approval.request` to the daemon, or a daemon that receives `event.state`,
/// is confused, and `MessageValidator` rejects it rather than letting it fall through to a
/// handler that will misinterpret it.
public enum RobotMethod: String, Sendable, Hashable, Codable, CaseIterable {

    // MARK: Client → daemon

    /// Handshake. Must be the first message on every connection.
    case daemonHello = "daemon.hello"
    case daemonInfo = "daemon.info"
    case daemonShutdown = "daemon.shutdown"
    /// Who is attached right now. Identity only; see `ConnectedClientInfo`.
    case daemonClients = "daemon.clients"

    case controlStatus = "control.status"
    case controlPause = "control.pause"
    case controlResume = "control.resume"
    case controlStop = "control.stop"
    case controlReset = "control.reset"

    /// Return the world as last observed. Cheap; no system calls.
    case stateSnapshot = "state.snapshot"
    /// Re-observe a scope, then return the result. Expensive; scope it tightly.
    case stateObserve = "state.observe"
    case stateFind = "state.find"

    case actionPerform = "action.perform"
    case actionWaitFor = "action.waitFor"

    case taskStart = "task.start"
    case taskAwait = "task.await"
    case taskCancel = "task.cancel"
    case taskList = "task.list"

    case skillsList = "skills.list"
    case skillsGet = "skills.get"
    case skillsSave = "skills.save"
    case skillsDelete = "skills.delete"
    case skillsRuns = "skills.runs"
    /// Run one skill deliberately. The only way an unproven candidate is ever executed.
    case skillsRun = "skills.run"

    case logTail = "log.tail"

    case eventsSubscribe = "events.subscribe"
    case eventsUnsubscribe = "events.unsubscribe"

    /// Reading from an open shell session. A read, so it is here rather than expressed as an
    /// action — opening, writing and closing all go through `action.perform`, because those are
    /// things the robot *does* and belong in the audit log with everything else it does.
    case terminalRead = "terminal.read"
    case terminalList = "terminal.list"

    /// Listing what is inside a menu path. A read: selecting an item is an ordinary action, so it
    /// goes through `action.perform` with the same approval and audit path as everything else.
    case menuDescribe = "menu.describe"

    /// Read the text in a window or region. A read, and an expensive one — nothing calls it
    /// speculatively, and it needs Screen Recording permission that most users never grant.
    case screenRead = "screen.read"
    /// An actual image of the screen. Rare, explicit, and off by default in every surface.
    case screenCapture = "screen.capture"

    /// A compact summary of the realtime perception loop, when one is running.
    case realtimeState = "realtime.state"

    /// Structured reads of a browser. Acting on a page is an ordinary `action.perform`, so it
    /// passes the same approval, safety and audit path as everything else.
    case browserTabs = "browser.tabs"
    case browserPage = "browser.page"
    case browserAccess = "browser.access"

    /// What the editor is working on. A read.
    case editorWorkspace = "editor.workspace"

    /// Reads about simulators. Acting on one is an ordinary `action.perform`.
    case simulatorList = "simulator.list"
    case simulatorApplications = "simulator.applications"
    case simulatorLog = "simulator.log"

    // MARK: Daemon → client

    /// A batch of state changes, with the generation they end at.
    case eventState = "event.state"
    /// Progress or completion of a task the daemon is running.
    case eventTask = "event.task"
    case eventLog = "event.log"
    /// The client has fallen behind the daemon's bounded event history and must re-snapshot.
    case eventGap = "event.gap"
    /// The daemon is asking a human, via this client, to approve an action. A request, not a
    /// notification — it expects an answer.
    case approvalRequest = "approval.request"

    // MARK: Classification

    public enum Direction: Sendable, Hashable {
        case clientToDaemon
        case daemonToClient
    }

    public var direction: Direction {
        switch self {
        case .eventState, .eventTask, .eventLog, .eventGap, .approvalRequest:
            return .daemonToClient
        default:
            return .clientToDaemon
        }
    }

    /// Whether the sender expects a response. Everything except the `event.*` family does.
    public var expectsResponse: Bool {
        switch self {
        case .eventState, .eventTask, .eventLog, .eventGap:
            return false
        default:
            return true
        }
    }

    /// Whether this method may be called before the handshake completes.
    ///
    /// Only the handshake itself. Anything else on an unauthenticated connection is refused, so
    /// that peer identity is established before the daemon does any work on a peer's behalf.
    public var isAllowedBeforeHandshake: Bool {
        self == .daemonHello
    }

    /// Whether this method changes something on the computer.
    ///
    /// Used by dry-run and by the audit log. A read-only method never needs approval and never
    /// appears in the action log.
    public var isMutating: Bool {
        switch self {
        case .actionPerform, .actionWaitFor, .taskStart, .taskCancel,
             .skillsSave, .skillsDelete, .daemonShutdown,
             .controlPause, .controlResume, .controlStop, .controlReset:
            return true
        default:
            return false
        }
    }

    public static let clientMethods: [RobotMethod] = allCases.filter { $0.direction == .clientToDaemon }
    public static let daemonMethods: [RobotMethod] = allCases.filter { $0.direction == .daemonToClient }
}
