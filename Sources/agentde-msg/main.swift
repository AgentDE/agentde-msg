import AgentMsgKit
import Foundation

// agentde-msg            the MCP server (stdio), for an agent in one of AgentDE's tabs
// agentde-msg hook       Claude Code's PostToolUse hook: hands over messages waiting for this agent, as context
// Both reach the app through its socket (the one a tab names in AGENTDE_MSG_SOCKET, else the app's usual one); the
// app decides who's asking from the caller's process, so outside its tabs they do nothing.
setvbuf(stdout, nil, _IOLBF, 0)
let socket = Wire.socketPath()
func ask(_ request: WireRequest) -> WireResponse? { Wire.ask(request, socket: socket) }

switch CommandLine.arguments.dropFirst().first {
case nil:
    let server = MCPServer(ask: ask)
    while let line = readLine(strippingNewline: true) {
        if let reply = server.handle(line) { print(reply) }
    }
case "hook":
    _ = FileHandle.standardInput.readDataToEndOfFile()
    if let response = ask(WireRequest(op: "take")), response.ok, !response.text.isEmpty,
       let data = try? JSONSerialization.data(withJSONObject: ["hookSpecificOutput": ["hookEventName": "PostToolUse", "additionalContext": response.text]]),
       let json = String(data: data, encoding: .utf8) {
        print(json)
    }
case let other:
    FileHandle.standardError.write(Data("usage: agentde-msg [hook] (got \(other ?? ""))\n".utf8))
    exit(2)
}
