import AgentDEKit
import AgentMsgKit
import SwiftUI

/// One row of the Messages tab: an agentde-msg message, or one of Claude's own cross-session messages.
enum MessageItem: Equatable {
    case msg(Message)
    case claude(ClaudePeerMessages.Item)

    /// Stable across refreshes, so a row keeps its own state (unfolded or not) when new messages arrive.
    var id: String {
        switch self {
        case .msg(let m): "m:" + m.id
        case .claude(let c): "c:\(c.at.timeIntervalSince1970):\(c.outgoing):\(c.peer):\(c.text.prefix(40))"
        }
    }

    var at: Date {
        switch self {
        case .msg(let m): m.at
        case .claude(let item): item.at
        }
    }

    /// Both kinds, newest first. Claude's traffic with its own subagents (ids like `aab3c69ec26945a56`, which older
    /// Claude Code versions didn't mark as such) isn't between sessions, so it's left out.
    static func merged(_ msgs: [Message], _ claude: [ClaudePeerMessages.Item]) -> [MessageItem] {
        (msgs.map { .msg($0) } + claude.filter { !ClaudePeerMessages.isSubagent($0.peer) }.map { .claude($0) }).sorted { $0.at > $1.at }
    }
}

/// The side panel's Messages tab: this tab's agent's messages, newest first, 15 at a time.
struct MessagesPanel: View {
    let tab: TabInfo
    static let page = 15
    @Environment(MsgModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var shown = MessagesPanel.page

    var body: some View {
        let _ = model.version
        let me = MsgModel.entry(tab)
        let msgs = model.store?.involving(tab: me.tab, session: me.session) ?? []
        let claude = tab.agentSession.flatMap { model.peerItems[$0] } ?? []
        let items = MessageItem.merged(msgs, claude)
        TimelineView(.periodic(from: .now, by: 30)) { context in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if items.isEmpty {
                        Text("No messages yet. Agents in other tabs can message this one with agentde-msg, and Claude sessions with SendMessage.")
                            .font(.system(size: 12)).foregroundStyle(theme.muted)
                    }
                    ForEach(Array(items.prefix(shown)), id: \.id) { item in
                        MessageRow(item: item, me: me, now: context.date)
                    }
                    if items.count > shown {
                        Button("\(min(Self.page, items.count - shown)) more of \(items.count - shown)") {
                            withAnimation(.snappy(duration: 0.2)) { shown += Self.page }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.muted)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: tab.agentSession) {
            // Claude's own messages come from its transcript: read now, then what's appended, while the tab shows.
            guard tab.agentID == "claude", let session = tab.agentSession else { return }
            while !Task.isCancelled {
                model.refreshPeers(session: session)
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }
}

private struct MessageRow: View {
    let item: MessageItem
    let me: AgentEntry
    let now: Date
    @Environment(MsgModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var expanded = false

    var body: some View {
        Button { expanded.toggle() } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(header).font(.system(size: 11)).foregroundStyle(theme.muted).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(Self.age(item.at, now: now)).font(.system(size: 11)).monospacedDigit().foregroundStyle(theme.muted)
                }
                Text(expanded ? text : firstLine)
                    .font(.system(size: 12.5)).foregroundStyle(theme.secondary)
                    .lineLimit(expanded ? nil : 2)
                    .fixedSize(horizontal: false, vertical: expanded)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textSelection(.enabled)
    }

    private var header: String {
        switch item {
        case .msg(let m): m.isFrom(tab: me.tab, session: me.session) ? "\(me.name) → \(m.toName)" : "\(m.fromName) → \(me.name)"
        case .claude(let c): c.outgoing ? "\(me.name) → \(c.peer)" : "\(c.peer) → \(me.name)"
        }
    }

    private var text: String {
        switch item {
        case .msg(let m): m.text
        case .claude(let c): c.text
        }
    }

    private var firstLine: String { text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text }

    /// "now", "3m", "2h", "4d".
    static func age(_ date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h" }
        return "\(Int(seconds / 86_400))d"
    }
}
