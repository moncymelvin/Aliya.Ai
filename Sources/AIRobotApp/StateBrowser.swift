import RobotEngine
import RobotKit
import SwiftUI

/// The computer state graph, browsable: applications, their windows, and a window's normalized
/// elements with the detail that actually matters when an automation picked the wrong one.
struct StateBrowser: View {
    @Environment(RobotViewModel.self) private var model

    var body: some View {
        @Bindable var model = model

        HSplitView {
            List(selection: $model.selectedApplication) {
                Section("Applications") {
                    ForEach(model.sortedApplications) { app in
                        ApplicationRow(app: app)
                            .tag(app.id)
                    }
                }
            }
            .frame(minWidth: 220, idealWidth: 260)

            VStack(alignment: .leading, spacing: 0) {
                if let appID = model.selectedApplication {
                    WindowList(applicationID: appID)
                } else {
                    ContentUnavailableView("Select an application", systemImage: "sidebar.left")
                }
            }
            .frame(minWidth: 260)

            ElementInspector()
                .frame(minWidth: 380)
        }
    }
}

struct ApplicationRow: View {
    let app: ApplicationNode

    var body: some View {
        HStack {
            Circle()
                .fill(app.isActive ? Color.green : Color.secondary.opacity(0.3))
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name)
                Text(app.bundleIdentifier ?? "pid \(app.processIdentifier)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if !app.supportsAccessibility {
                // Worth surfacing: it tells you immediately why an element query found nothing.
                Image(systemName: "eye.slash")
                    .foregroundStyle(.orange)
                    .help("This application does not expose an accessibility tree")
            }
            if !app.windows.isEmpty {
                Text("\(app.windows.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct WindowList: View {
    @Environment(RobotViewModel.self) private var model
    let applicationID: ApplicationID

    var body: some View {
        @Bindable var model = model

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Windows").font(.headline)
                Spacer()
                Button {
                    Task { await model.loadTree(for: applicationID) }
                } label: {
                    Label("Read UI tree", systemImage: "list.bullet.indent")
                }
                .help("Walks this application's accessibility tree — the expensive observation")
            }
            .padding(10)

            List(selection: $model.selectedWindow) {
                ForEach(model.state.windows(of: applicationID)) { window in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(window.title ?? "(untitled)").lineLimit(1)
                            if window.isModal {
                                Text("MODAL")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 4)
                                    .background(Color.orange.opacity(0.25), in: Capsule())
                            }
                            if window.isFocused {
                                Image(systemName: "scope").foregroundStyle(.green)
                            }
                        }
                        if let frame = window.frame {
                            Text("\(Int(frame.minX)),\(Int(frame.minY))  \(Int(frame.size.width))×\(Int(frame.size.height))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text("\(model.state.elements(in: window.id).count) elements")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .tag(window.id)
                }
            }
        }
    }
}

struct ElementInspector: View {
    @Environment(RobotViewModel.self) private var model

    var body: some View {
        @Bindable var model = model

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Elements").font(.headline)
                Spacer()
                Toggle("Interactive only", isOn: $model.onlyInteractive)
                    .toggleStyle(.checkbox)
            }
            .padding(10)

            TextField("Filter", text: $model.elementFilter)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)

            if model.selectedWindow == nil {
                ContentUnavailableView("Select a window", systemImage: "macwindow")
            } else if model.visibleElements.isEmpty {
                ContentUnavailableView(
                    "No elements",
                    systemImage: "square.dashed",
                    description: Text("Use “Read UI tree” to walk this application's accessibility tree.")
                )
            } else {
                List(model.visibleElements) { element in
                    ElementRow(element: element)
                }
            }
        }
    }
}

struct ElementRow: View {
    let element: UIElementNode

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(element.role.description)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                if let label = element.label, !label.isEmpty {
                    Text("\"\(label)\"").fontWeight(.medium).lineLimit(1)
                }
                if let stableID = element.stableID {
                    // A developer-assigned identifier is the one thing here that survives a
                    // relaunch, so it is worth calling out visually.
                    Text("#\(stableID)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.purple)
                        .lineLimit(1)
                }
                Spacer()
                if !element.isEnabled {
                    Text("disabled").font(.caption2).foregroundStyle(.secondary)
                }
                if element.isFocused {
                    Image(systemName: "scope").foregroundStyle(.green).font(.caption)
                }
            }

            if case .string(let value) = element.value, !value.isEmpty {
                Text(value).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }

            HStack(spacing: 10) {
                if let frame = element.frame {
                    Text("\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.size.width))×\(Int(frame.size.height))")
                        .font(.caption2.monospacedDigit())
                }
                if !element.actions.isEmpty {
                    Text(element.actions.map(\.name).joined(separator: " "))
                        .font(.caption2.monospaced())
                        .lineLimit(1)
                }
                Text(element.provenance.source.name)
                    .font(.caption2)
                    .foregroundStyle(element.provenance.source == .accessibility ? Color.secondary : Color.orange)
            }
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }
}
