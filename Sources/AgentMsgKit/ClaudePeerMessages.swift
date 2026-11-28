import Foundation

/// Claude Code's own cross-session messages (`SendMessage`, and the peer messages it delivers), read from a
/// session's transcript so the Messages tab can show them beside agentde-msg's. Messages with the session's own
/// subagents aren't cross-session and are left out. Reads only what was appended since the last call.
public final class ClaudePeerMessages {
    public struct Item: Equatable, Sendable {
        public var outgoing: Bool
        /// The other session's name (or its address when there's no name).
        public var peer: String
        public var text: String
        public var at: Date
    }

    public private(set) var items: [Item] = []

    /// A Claude Code subagent's id (`a` and 16 lowercase hex digits), which older versions sent to without marking it.
    public static func isSubagent(_ peer: String) -> Bool {
        peer.count == 17 && peer.first == "a" && peer.dropFirst().allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }
    public static let limit = 200
    private var offset: UInt64 = 0
    private var partial = Data()
    private var pending: [String: (to: String, text: String)] = [:]
    /// Names that addresses (`uds:…`) last messaged in with, so a reply shows the name.
    private var names: [String: String] = [:]
    /// The session the transcript is (its file's name), the time of its first line, and whether it's a fork.
    /// A fork's transcript starts with a copy of its parent's conversation, which isn't this session's.
    private var session: String?
    private var startedAt: Date?
    private var forked = false

    public init() {}

    /// Claude's transcript for a session: `<projects>/<any folder>/<session>.jsonl`.
    public static func transcript(session: String, projects: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects")) -> URL? {
        guard session.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }), !session.isEmpty else { return nil }
        let folders = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        return folders.lazy.map { $0.appendingPathComponent(session + ".jsonl") }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Reads what's new in `url`. A file that shrank is read again from the start.
    public func scan(_ url: URL, chunk: Int = 4 << 20) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size < offset { offset = 0; partial = Data(); items = []; pending = [:]; names = [:]; startedAt = nil; forked = false }
        session = url.deletingPathExtension().lastPathComponent
        guard size > offset else { return }
        try? handle.seek(toOffset: offset)
        while offset < size {
            let more: Bool = autoreleasepool {
                guard let data = try? handle.read(upToCount: chunk), !data.isEmpty else { return false }
                offset += UInt64(data.count)
                let buffer = partial.isEmpty ? data : partial + data
                var start = buffer.startIndex
                while let newline = buffer[start...].firstIndex(of: 0x0A) {
                    process(buffer[start..<newline])
                    start = buffer.index(after: newline)
                }
                partial = Data(buffer[start...])
                return true
            }
            if !more { break }
        }
    }

    private static let markers = ["SendMessage", "tool_result", "\"peer\"", "cross-session-message"].map { Data($0.utf8) }
    private static let dates: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let derivedPrefix = Data(#"{"type":"derived-from""#.utf8)
    private static let forkMarker = Data(#""via":"fork""#.utf8)
    private static let requestSessionKey = Data(#""requestSessionId":""#.utf8)
    private static let timestampKey = Data(#""timestamp":""#.utf8)
    private static let recordPrefix = Data(#"{"type":""#.utf8)
    private static let assistantMarker = Data(#""type":"assistant""#.utf8)

    private func process(_ line: Data) {
        // Forks (the same rules as the workstream's transcript reader): lines stamped before the transcript's first
        // are the parent's, and so is everything up to the last line the parent's requests wrote.
        if startedAt == nil, let key = line.range(of: Self.timestampKey, options: .backwards),
           let end = line[key.upperBound...].firstIndex(of: 0x22) {
            startedAt = Self.dates.date(from: String(decoding: line[key.upperBound..<end], as: UTF8.self))
        }
        if line.starts(with: Self.derivedPrefix) { forked = forked || line.range(of: Self.forkMarker) != nil; return }
        // Conversation lines only (Claude Code's own records, such as request blobs, start with their type).
        if forked, let session, !line.starts(with: Self.recordPrefix), line.range(of: Self.assistantMarker) != nil,
           let key = line.range(of: Self.requestSessionKey), let end = line[key.upperBound...].firstIndex(of: 0x22),
           end > key.upperBound, line[key.upperBound..<end] != Data(session.utf8) {
            items = []; pending = [:]; names = [:]
            return
        }
        guard Self.markers.contains(where: { line.range(of: $0) != nil }),
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        // Conversation lines only: Claude Code's own records (`api-request-blob` and the like) repeat the whole
        // conversation without a time, and would list every message again as just sent.
        guard ["user", "assistant", "attachment", "queue-operation"].contains(object["type"] as? String ?? ""),
              let at = (object["timestamp"] as? String).flatMap({ Self.dates.date(from: $0) }) else { return }
        if let startedAt, at < startedAt.addingTimeInterval(-1) { return }
        // A peer message Claude Code queued (`queue-operation`, only the enqueue), or the prompt it became.
        if object["type"] as? String == "queue-operation" {
            if object["operation"] as? String == "enqueue", let content = object["content"] as? String, let peer = Self.crossSession(content) {
                add(Item(outgoing: false, peer: peer.from, text: peer.body, at: at), address: peer.address)
            }
            return
        }
        // Delivered as an attachment: a peer's, not a subagent reporting back.
        if let attachment = object["attachment"] as? [String: Any], let origin = attachment["origin"] as? [String: Any] {
            if origin["kind"] as? String == "peer", origin["handback"] as? Bool != true, origin["senderTaskId"] == nil,
               let body = origin["body"] as? String {
                let name = (origin["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "another session"
                add(Item(outgoing: false, peer: name, text: Self.withoutNotices(body), at: at), address: origin["from"] as? String)
            }
            return
        }
        guard let message = object["message"] as? [String: Any] else { return }
        if let text = message["content"] as? String, let peer = Self.crossSession(text) {
            add(Item(outgoing: false, peer: peer.from, text: peer.body, at: at), address: peer.address)
            return
        }
        guard let blocks = message["content"] as? [[String: Any]] else { return }
        for block in blocks {
            switch block["type"] as? String {
            case "tool_use":
                guard block["name"] as? String == "SendMessage", let id = block["id"] as? String,
                      let input = block["input"] as? [String: Any], input["recipient_kind"] as? String != "agent",
                      let to = (input["to"] ?? input["recipient"]) as? String,
                      let text = (input["message"] ?? input["content"]) as? String else { continue }
                pending[id] = (to, text)
            case "tool_result":
                guard let id = block["tool_use_id"] as? String, let sent = pending.removeValue(forKey: id),
                      block["is_error"] as? Bool != true else { continue }
                if (object["toolUseResult"] as? [String: Any])?["success"] as? Bool == false { continue }
                add(Item(outgoing: true, peer: names[sent.to] ?? sent.to, text: sent.text, at: at), address: nil)
            default:
                continue
            }
        }
    }

    /// One message once: Claude Code can record a delivery as queued, as an attachment and as the prompt it became.
    private func add(_ item: Item, address: String?) {
        if let address, !item.outgoing { names[address] = item.peer }
        let window: TimeInterval = item.outgoing ? 120 : 6 * 3600
        if items.suffix(20).contains(where: { $0.outgoing == item.outgoing && $0.peer == item.peer && $0.text == item.text
                                                && abs($0.at.timeIntervalSince(item.at)) < window }) { return }
        items.append(item)
        if items.count > Self.limit { items.removeFirst(items.count - Self.limit) }
    }

    /// `<cross-session-message from="uds:…" from-name="x" …>body</cross-session-message>`.
    static func crossSession(_ text: String) -> (from: String, address: String?, body: String)? {
        guard let open = text.range(of: "<cross-session-message"), open.lowerBound == text.startIndex || text[text.index(before: open.lowerBound)].isNewline,
              let close = text.range(of: ">", range: open.upperBound..<text.endIndex) else { return nil }
        let attributes = String(text[open.upperBound..<close.lowerBound])
        func attribute(_ key: String) -> String? {
            attributes.range(of: " \(key)=\"[^\"]*\"", options: .regularExpression).map {
                String(String(attributes[$0]).dropFirst(key.count + 3).dropLast())
            }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let end = text.range(of: "</cross-session-message>", range: close.upperBound..<text.endIndex)?.lowerBound ?? text.endIndex
        // A real delivery always names its sender's address; text that only quotes the format (a compaction
        // summary, notes about transcripts) doesn't.
        guard let address = attribute("from") else { return nil }
        return (attribute("from-name") ?? "another session", address, withoutNotices(String(text[close.upperBound..<end])))
    }

    /// Claude Code's notices about where the sender's content came from, which some copies of a delivery carry.
    static func withoutNotices(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s*<[a-z][a-z0-9-]*/>\s*The session that sent this message[^\n]*"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
