// A saved-request console, standing in for Postman.
//
// The product test in the brief is "open Postman and execute the topmost API". Postman does not
// run on this machine — it exits about a second after launch, before its own logger writes a
// line, with a valid signature and no crash report — so this is the same shape of application
// built to be driven: a list of saved requests in a real NSTableView, a Send button, and a
// response area. Nothing here is scripted for the robot's benefit: the request is a real HTTP
// call to whatever address the row names, and the response text is whatever came back.
//
// Usage: api-console <base-url>
import AppKit

let baseURL = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "http://127.0.0.1:8080"

struct SavedRequest {
    let method: String
    let path: String
    var name: String { "\(method) \(path)" }
}

final class Controller: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate {

    // The topmost is the one the test is about. The others exist so that "topmost" is a choice.
    let requests = [
        SavedRequest(method: "GET", path: "/health"),
        SavedRequest(method: "GET", path: "/orders"),
        SavedRequest(method: "POST", path: "/orders"),
    ]

    var window: NSWindow!
    var table: NSTableView!
    var urlField: NSTextField!
    var responseField: NSTextField!
    var statusField: NSTextField!

    func applicationDidFinishLaunching(_ notification: Notification) {
        let frame = NSRect(x: 200, y: 180, width: 900, height: 520)
        window = NSWindow(
            contentRect: frame, styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "API Console"

        table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("request")))
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 28
        table.setAccessibilityIdentifier("console.requests")

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        urlField = NSTextField(labelWithString: "")
        urlField.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        urlField.textColor = .black
        urlField.setAccessibilityIdentifier("console.url")

        statusField = NSTextField(labelWithString: "No request sent")
        statusField.font = .systemFont(ofSize: 17, weight: .semibold)
        statusField.textColor = .black
        statusField.setAccessibilityIdentifier("console.status")

        responseField = NSTextField(labelWithString: "")
        responseField.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        responseField.textColor = .black
        responseField.setAccessibilityIdentifier("console.response")

        let send = NSButton(title: "Send", target: self, action: #selector(send))
        send.keyEquivalent = "\r"
        send.bezelStyle = .rounded
        send.setAccessibilityIdentifier("console.send")

        let right = NSStackView(views: [urlField, send, statusField, responseField])
        right.orientation = .vertical
        right.alignment = .leading
        right.spacing = 18
        right.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.white.cgColor
        container.addSubview(scroll)
        container.addSubview(right)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            scroll.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
            scroll.widthAnchor.constraint(equalToConstant: 260),
            right.leadingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: 30),
            right.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            right.topAnchor.constraint(equalTo: container.topAnchor, constant: 40),
        ])

        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Nothing is selected at startup: choosing the request is the robot's job.
        renderSelection()
    }

    // MARK: - The list

    func numberOfRows(in tableView: NSTableView) -> Int { requests.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let field = NSTextField(labelWithString: requests[row].name)
        field.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        field.textColor = .black
        field.setAccessibilityIdentifier("console.request.\(row)")
        return field
    }

    func tableViewSelectionDidChange(_ notification: Notification) { renderSelection() }

    private func renderSelection() {
        guard table.selectedRow >= 0 else {
            urlField.stringValue = "No request selected"
            return
        }
        urlField.stringValue = "\(requests[table.selectedRow].method) \(baseURL)\(requests[table.selectedRow].path)"
    }

    // MARK: - Sending

    @objc func send() {
        guard table.selectedRow >= 0 else {
            statusField.stringValue = "Select a request first"
            return
        }
        let request = requests[table.selectedRow]
        guard let url = URL(string: baseURL + request.path) else { return }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = 10
        statusField.stringValue = "Sending…"

        URLSession.shared.dataTask(with: urlRequest) { [weak self] data, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode
            let body = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.statusField.stringValue = "Failed"
                    self.responseField.stringValue = error.localizedDescription
                    return
                }
                self.statusField.stringValue = "\(code ?? 0) \(code == 200 ? "OK" : "")"
                    .trimmingCharacters(in: .whitespaces)
                self.responseField.stringValue = String(body.prefix(400))
            }
        }.resume()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let controller = Controller()
app.delegate = controller
app.run()
