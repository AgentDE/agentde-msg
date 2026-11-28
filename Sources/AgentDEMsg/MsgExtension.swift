import AgentDEKit
import AgentMsgKit
import Foundation
import SwiftUI

/// agentde-msg in AgentDE: messages between the agents in its tabs, whatever agent they run. Each tab gets the
/// socket's path (`AGENTDE_MSG_SOCKET`) for the `agentde-msg` MCP server and hook; the app keeps the messages,
/// hands them to Claude mid-turn through its hook, types them into an idle agent's chat otherwise, and shows them
/// in the side panel's Messages tab.
public final class MsgExtension: AgentDEExtension {
    public let id = "msg"
    public let name = "Messages"
    let model = MsgModel()

    public init() {}

    public func start(host: AgentDEHost) { model.start(host: host) }
    public func stop() { model.stop() }

    public func launchEnvironment(for tab: TabInfo) -> [String: String] {
        guard let path = model.socketPath else { return [:] }
        return [Wire.socketVariable: path]
    }

    public func agentWentIdle(_ tab: TabInfo) { model.deliver() }
    public func agentSessionsChanged() { model.deliver() }

    public func sidePanelTabs(for tab: TabInfo) -> [SidePanelTab] {
        guard tab.isAgent else { return [] }
        return [SidePanelTab(id: "messages", title: "Messages", symbol: "bubble.left.and.bubble.right",
                             view: AnyView(MessagesPanel(tab: tab).environment(model)), trailing: true)]
    }
}

@Observable
final class MsgModel {
    @ObservationIgnored weak var host: AgentDEHost?
    @ObservationIgnored private var server: SocketServer?
    @ObservationIgnored private(set) var store: MessageStore?
    @ObservationIgnored private var retry: DispatchWorkItem?
    /// Bumped when messages change, so views refresh.
    private(set) var version = 0
    private(set) var socketPath: String?
    /// Claude's own cross-session messages, per session, read from its transcript.
    @ObservationIgnored private var peers: [String: ClaudePeerMessages] = [:]
    /// Each Claude session's transcript, once found.
    @ObservationIgnored private var transcripts: [String: URL] = [:]
    @ObservationIgnored private let peerQueue = DispatchQueue(label: "agentde.msg.peers", qos: .utility)
    private(set) var peerItems: [String: [ClaudePeerMessages.Item]] = [:]

    /// Where the socket and messages live: beside the state file for a test instance (`AGENTDE_STATE`), else the
    /// app's config folder.
    static func folder(config: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let state = environment["AGENTDE_STATE"], !state.isEmpty {
            return URL(fileURLWithPath: (state as NSString).expandingTildeInPath).deletingLastPathComponent()
        }
        return config
    }

    func start(host: AgentDEHost) {
        self.host = host
        let folder = Self.folder(config: host.configDirectory)
        store = MessageStore(url: folder.appendingPathComponent("messages.json"))
        let path = folder.appendingPathComponent("msg.sock").path
        let server = SocketServer(path: path) { [weak self] pid, request in
            self?.handle(pid: pid, request) ?? WireResponse(ok: false, text: "AgentDE is closing.")
        }
        if server.start() {
            self.server = server
            socketPath = path
        } else {
            DebugLog.log("agentde-msg: couldn't open its socket at \(path)", "msg")
        }
        deliver()
    }

    func stop() {
        retry?.cancel()
        retry = nil
        server?.stop()
        server = nil
    }

    /// The agents open in tabs, as agentde-msg names them.
    var agents: [AgentEntry] {
        (host?.allTabs ?? []).filter(\.isAgent).map(Self.entry)
    }

    static func entry(_ tab: TabInfo) -> AgentEntry {
        AgentEntry(tab: tab.id.uuidString, session: tab.agentSession, name: tab.title,
                   kind: tab.agentID ?? (tab.agentSession != nil ? "claude" : "shell"),
                   present: tab.agentPresent, busy: tab.state == .working || tab.state == .needsYou)
    }

    func handle(pid: pid_t, _ request: WireRequest) -> WireResponse {
        guard let store else { return WireResponse(ok: false, text: "AgentDE's messages aren't ready yet.") }
        let sender = host?.tab(owningProcess: pid).flatMap { id in host?.tabInfo(id) }.map(Self.entry)
        let response = Desk.handle(request, sender: sender, agents: agents, store: store)
        if request.op != "list" { changed() }
        if request.op == "send", response.ok { deliver() }
        return response
    }

    private func changed() { version += 1 }

    /// Types each waiting message into its recipient's chat when that agent is idle, through the app's guarded
    /// typing (never over a draft, a prompt, or while you're typing there); what's held back is tried again soon.
    func deliver() {
        guard let store, let host else { return }
        let agents = self.agents
        for (message, tab) in Desk.deliveries(store.undelivered, agents: agents) {
            guard let id = UUID(uuidString: tab), host.type(Agents.typed(message) + "\r", into: id) else { continue }
            store.markDelivered(message.id)
            DebugLog.log("agentde-msg: \(message.id) typed into tab \(tab.prefix(8))", "msg")
            changed()
        }
        retry?.cancel()
        // Only messages whose agent is running can be delivered; the rest wait for it to come back.
        guard store.undelivered.contains(where: { Desk.recipientTab(of: $0, in: agents)?.present == true }) else { return }
        let work = DispatchWorkItem { [weak self] in self?.deliver() }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    /// Reads what's new in a Claude session's transcript, off the main thread.
    func refreshPeers(session: String) {
        let reader = peers[session] ?? ClaudePeerMessages()
        let known = transcripts[session]
        peerQueue.async { [weak self] in
            guard let self else { return }
            let url = known ?? ClaudePeerMessages.transcript(session: session)
            if let url { reader.scan(url) }
            let items = reader.items
            DispatchQueue.main.async {
                self.peers[session] = reader
                if let url { self.transcripts[session] = url }
                if self.peerItems[session] != items { self.peerItems[session] = items }
            }
        }
    }
}
