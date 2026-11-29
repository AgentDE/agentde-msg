import Foundation

/// What the app does with each request: who may send, where a message goes, what a reply closes. Pure apart from
/// the store, so it's tested without an app.
public enum Desk {
    /// `sender` is the agent in the tab the request came from (nil: not from one of the app's tabs); `agents` are
    /// the agents open in tabs.
    public static func handle(_ request: WireRequest, sender: AgentEntry?, agents: [AgentEntry], store: MessageStore,
                              now: Date = Date()) -> WireResponse {
        guard let sender else {
            return WireResponse(ok: false, text: "Only an agent in one of AgentDE's tabs can use agentde-msg.")
        }
        switch request.op {
        case "list":
            return WireResponse(ok: true, text: Agents.directory(agents, me: sender.tab))
        case "read":
            let open = store.open(for: sender.tab, session: sender.session)
            guard !open.isEmpty else { return WireResponse(ok: true, text: "No open messages.") }
            return WireResponse(ok: true, text: open.map { m in
                "- [\(m.id)] from \(m.fromName): \(m.text) → reply: send reply_to \(m.id); or close \(m.id)"
            }.joined(separator: "\n"))
        case "close":
            guard let id = request.id, let m = store.message(id), m.isFor(tab: sender.tab, session: sender.session) else {
                return WireResponse(ok: false, text: "You have no message \(request.id ?? ""). read lists yours.")
            }
            guard m.isOpen else { return WireResponse(ok: true, text: "\(id) was already closed.") }
            store.close(id, at: now)
            return WireResponse(ok: true, text: "Closed \(id).")
        case "take":
            let waiting = store.open(for: sender.tab, session: sender.session).filter { $0.deliveredAt == nil }
            guard !waiting.isEmpty else { return WireResponse(ok: true, text: "") }
            for m in waiting { store.markDelivered(m.id, at: now) }
            return WireResponse(ok: true, text: Agents.context(waiting))
        case "send":
            guard let text = request.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                return WireResponse(ok: false, text: "`text` is required.")
            }
            guard text.count <= Wire.messageLimit else {
                return WireResponse(ok: false, text: "\(text.count) characters; the limit is \(Wire.messageLimit).")
            }
            var recipient: AgentEntry
            if let replyTo = request.replyTo {
                // An answer goes to whoever sent the message, in the tab it's in now if its session moved.
                guard let original = store.message(replyTo), original.isFor(tab: sender.tab, session: sender.session) else {
                    return WireResponse(ok: false, text: "You have no message \(replyTo). read lists yours.")
                }
                recipient = agents.first { original.fromSession != nil && $0.session == original.fromSession }
                    ?? agents.first { $0.tab == original.fromTab }
                    ?? AgentEntry(tab: original.fromTab, session: original.fromSession, name: original.fromName, kind: "", present: false, busy: false)
            } else {
                switch Agents.resolve(request.to ?? "", in: agents) {
                case .success(let found): recipient = found
                case .failure(let error): return WireResponse(ok: false, text: error.message)
                }
            }
            guard recipient.tab != sender.tab else { return WireResponse(ok: false, text: "That's you.") }
            let message = store.add(text, from: sender, to: recipient, replyTo: request.replyTo, at: now)
            if let replyTo = request.replyTo { store.close(replyTo, at: now) }
            let closed = request.replyTo.map { ", and closed \($0)" } ?? ""
            let how = !recipient.present
                ? " \(recipient.name) isn't running now (its tab is closed, or the agent left it), so it waits until it's back."
                : " It reaches their chat mid-turn where their agent allows, or once they're idle; a reply comes to yours."
            return WireResponse(ok: true, text: "Sent \(message.id) to \(recipient.name)\(closed).\(how)")
        default:
            return WireResponse(ok: false, text: "Unknown request \(request.op).")
        }
    }

    /// Which waiting messages to type in now: each to its recipient's tab while the agent there runs and is idle,
    /// one per tab per pass, oldest first.
    public static func deliveries(_ waiting: [Message], agents: [AgentEntry]) -> [(message: Message, tab: String)] {
        var taken = Set<String>()
        var result: [(Message, String)] = []
        for m in waiting.sorted(by: { $0.at < $1.at }) {
            guard let agent = recipientTab(of: m, in: agents), agent.present, !agent.busy, !taken.contains(agent.tab) else { continue }
            taken.insert(agent.tab)
            result.append((m, agent.tab))
        }
        return result
    }

    /// The tab a message's recipient is in now: where its conversation runs, else the tab it was sent to.
    public static func recipientTab(of m: Message, in agents: [AgentEntry]) -> AgentEntry? {
        agents.first { m.toSession != nil && $0.session == m.toSession } ?? agents.first { $0.tab == m.toTab }
    }
}
