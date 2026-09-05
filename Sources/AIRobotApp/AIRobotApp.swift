import RobotEngine
import RobotKit
import SwiftUI

@main
struct AIRobotApp: App {
    @State private var model = RobotViewModel()

    var body: some Scene {
        WindowGroup("Aliya.AI") {
            RootView()
                .environment(model)
                .task { await model.start() }
                .frame(minWidth: 1000, minHeight: 640)
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Emergency Stop") {
                    Task { await model.emergencyStop() }
                }
                .keyboardShortcut(".", modifiers: [.command, .shift])
            }
        }
    }
}

/// The assistant first, the debug surface one click away.
///
/// The window opens on Aliya — where you type or speak — because that is what the app is *for*.
/// The rest (state graph, events, skills, capabilities, logs) answers "why did it do that", and
/// lives behind the picker. A plain segmented picker with a `switch`, not a `TabView`: macOS's
/// TabView sizing misbehaved badly enough here (content pinned to the bottom of a void) that
/// owning the layout outright is the fix.
struct RootView: View {
    @Environment(RobotViewModel.self) private var model
    @State private var selectedTab: Tab = .aliya

    enum Tab: String, CaseIterable, Identifiable {
        case aliya = "Aliya"
        case state = "State"
        case events = "Events"
        case skills = "Skills"
        case capabilities = "Capabilities"
        case logs = "Logs"

        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            ControlBar()
            Divider()

            if let error = model.bootstrapError {
                ContentUnavailableView(
                    "The robot could not start",
                    systemImage: "exclamationmark.triangle",
                    description: Text(error)
                )
            } else if !model.hasAccessibility {
                PermissionGate()
            } else {
                Picker("", selection: $selectedTab) {
                    ForEach(Tab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 60)
                .padding(.vertical, 8)

                content(for: selectedTab)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .sheet(item: Binding(
            get: { model.pendingApproval },
            set: { if $0 == nil { model.resolveApproval(.denied(reason: "dismissed")) } }
        )) { pending in
            ApprovalSheet(request: pending.request)
        }
    }

    @ViewBuilder
    private func content(for tab: Tab) -> some View {
        switch tab {
        case .aliya: TaskRunner()
        case .state: StateBrowser()
        case .events: EventFeed()
        case .skills: SkillsView()
        case .capabilities: CapabilitiesView()
        case .logs: LogViewer()
        }
    }
}

/// Pause, stop and status. Always visible — a kill switch you have to navigate to is not a kill
/// switch.
struct ControlBar: View {
    @Environment(RobotViewModel.self) private var model

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)
            Text(statusText)
                .font(.headline)

            if model.isBusy {
                ProgressView().controlSize(.small)
            }

            Divider().frame(height: 18)

            Text(model.state.frontmostApplicationNode?.name ?? "no frontmost application")
                .foregroundStyle(.secondary)
            if let window = model.state.focusedWindowNode?.title {
                Text("— \(window)").foregroundStyle(.tertiary).lineLimit(1)
            }

            Spacer()

            let counts = model.state.counts
            Text("\(counts.applications) apps · \(counts.windows) windows · \(counts.elements) elements")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            Divider().frame(height: 18)

            // The architecture, made visible: the brain reasons, the body acts. This app is the
            // body; a reasoning client — Claude Desktop over MCP — is the brain, when one is used.
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                Text("BODY: AIRobot")
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .help("AIRobot is the local body. It perceives and operates the Mac. A reasoning "
                + "client (Claude Desktop, over the local MCP server) is the brain.")

            // Whether a brain is on the line right now. Claude Desktop holds the MCP server
            // process open for exactly as long as it is connected, so the process *is* the truth
            // — no heartbeat protocol to invent, nothing to go stale.
            HStack(spacing: 4) {
                Image(systemName: model.brainConnected ? "brain.fill" : "brain")
                Text(model.brainConnected ? "BRAIN: Claude" : "BRAIN: —")
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(model.brainConnected ? .teal : .secondary)
            .help(model.brainConnected
                ? "Claude is connected over MCP and can observe and drive this Mac through Aliya."
                : "No reasoning client is connected. Open Claude Desktop (with the airobot MCP "
                    + "server configured) to give Aliya a brain.")

            Button {
                Task { await model.refreshAll() }
            } label: {
                Label("Observe", systemImage: "arrow.clockwise")
            }

            switch model.controlMode {
            case .running:
                Button { Task { await model.pause() } } label: {
                    Label("Pause", systemImage: "pause.fill")
                }
            case .paused:
                Button { Task { await model.resume() } } label: {
                    Label("Resume", systemImage: "play.fill")
                }
            case .stopped:
                Button { Task { await model.resetControl() } } label: {
                    Label("Reset", systemImage: "arrow.counterclockwise")
                }
            }

            Button(role: .destructive) {
                Task { await model.emergencyStop() }
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .disabled(model.controlMode == .stopped)
            .keyboardShortcut(".", modifiers: [.command, .shift])
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var statusColor: Color {
        switch model.controlMode {
        case .running: return .green
        case .paused: return .orange
        case .stopped: return .red
        }
    }

    private var statusText: String {
        switch model.controlMode {
        case .running: return "Running"
        case .paused: return "Paused"
        case .stopped: return "Stopped"
        }
    }
}

struct PermissionGate: View {
    @Environment(RobotViewModel.self) private var model

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "hand.raised")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("Accessibility permission required")
                .font(.title2.bold())
            Text("""
            AIRobot reads the accessibility tree to understand what is on screen and to act on \
            specific controls rather than on coordinates. Without this permission it can see \
            which applications are running and nothing else.
            """)
            .multilineTextAlignment(.center)
            .foregroundStyle(.secondary)
            .frame(maxWidth: 460)

            HStack {
                Button("Open System Settings") {
                    PermissionManagerBridge.openAccessibilitySettings()
                }
                .buttonStyle(.borderedProminent)

                Button("Re-check") {
                    Task { await model.refreshAll() }
                }
            }

            ForEach(model.permissions, id: \.kind) { status in
                HStack {
                    Image(systemName: status.isGranted ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(status.isGranted ? .green : .secondary)
                    Text("\(status.kind.rawValue): \(status.detail)")
                        .font(.caption)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

/// A tiny shim so the view layer does not import the macOS module directly.
enum PermissionManagerBridge {
    @MainActor
    static func openAccessibilitySettings() {
        RobotEngine.openAccessibilitySettings()
    }
}
