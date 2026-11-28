import AgentMsgKit
import Foundation
import Testing
@testable import AgentDEMsg

@Suite("Socket", .serialized)
struct SocketTests {
    /// The socket is private, and the app learns who's asking from the connection (the peer's pid), not the request.
    @Test func answersOverAPrivateSocketKnowingThePeer() throws {
        let folder = URL(fileURLWithPath: "/tmp").appendingPathComponent("agentde-msg-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("msg.sock").path
        let server = SocketServer(path: path, handlerQueue: DispatchQueue(label: "test")) { pid, request in WireResponse(ok: true, text: "\(pid) \(request.op)") }
        #expect(server.start())
        defer { server.stop() }
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let response = Wire.ask(WireRequest(op: "list"), socket: path)
        #expect(response?.text == "\(getpid()) list")
    }

    @Test func noAppMeansNoAnswer() {
        #expect(Wire.ask(WireRequest(op: "list"), socket: "/tmp/agentde-msg-nobody-\(UUID().uuidString.prefix(6)).sock") == nil)
    }

    /// A test instance keeps its socket and messages beside its own state file.
    @Test func aTestInstanceKeepsItsOwnFolder() {
        let config = URL(fileURLWithPath: "/tmp/config")
        #expect(MsgModel.folder(config: config, environment: ["AGENTDE_STATE": "/tmp/x/state.json"]).path == "/tmp/x")
        #expect(MsgModel.folder(config: config, environment: [:]).path == "/tmp/config")
    }
}
