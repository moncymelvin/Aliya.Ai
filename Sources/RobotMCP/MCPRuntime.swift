import Foundation
import RobotClient
import RobotKit

/// Runs the MCP server over stdio: read a line, hand it to the server, write the reply.
///
/// stdio is the transport Claude Desktop launches a server on — it spawns the process and speaks
/// JSON-RPC over its standard input and output. That is the whole reason this is safe by
/// construction: there is no socket, no port, nothing on the network. The only thing that can
/// talk to this server is the process that started it.
///
/// Logging goes to stderr, never stdout: stdout is the protocol channel, and a stray log line
/// there would corrupt the stream.
public struct MCPRuntime {
    let server: MCPServer

    public init(server: MCPServer) {
        self.server = server
    }

    public func run(
        input: FileHandle = .standardInput,
        output: FileHandle = .standardOutput
    ) async {
        var buffer = Data()
        while true {
            let chunk = input.availableData
            if chunk.isEmpty { break }         // EOF: the client went away.
            buffer.append(chunk)

            while let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[..<newline]
                buffer.removeSubrange(...newline)
                guard let line = String(data: lineData, encoding: .utf8) else { continue }
                if let reply = await server.handleLine(line) {
                    write(reply + "\n", to: output)
                }
            }
        }
    }

    private func write(_ text: String, to output: FileHandle) {
        output.write(Data(text.utf8))
    }
}
