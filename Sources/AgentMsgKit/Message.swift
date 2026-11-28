import Foundation

/// One message from one agent to another. Agents are tabs: a message names the sending and receiving tab, the
/// session each ran then (so a resumed session in another tab still gets its mail), and their names at the time.
public struct Message: Codable, Equatable, Sendable, Identifiable {
    /// "m1", "m2"…, never reused.
    public var id: String
    public var text: String
    public var fromTab: String
    public var fromSession: String?
    public var fromName: String
    public var toTab: String
    public var toSession: String?
    public var toName: String
    /// The message it answers.
    public var replyTo: String?
    public var at: Date
    /// When it was typed into the recipient's chat, or handed to it mid-turn.
    public var deliveredAt: Date?
    /// The recipient replied to it or closed it.
    public var handledAt: Date?

    public init(id: String, text: String, fromTab: String, fromSession: String?, fromName: String, toTab: String,
                toSession: String?, toName: String, replyTo: String? = nil, at: Date = Date()) {
        self.id = id; self.text = text
        self.fromTab = fromTab; self.fromSession = fromSession; self.fromName = fromName
        self.toTab = toTab; self.toSession = toSession; self.toName = toName
        self.replyTo = replyTo; self.at = at
    }

    public var isOpen: Bool { handledAt == nil }

    /// Whether it's for the agent in `tab` running `session`. When both sides know the session, it decides: a
    /// message to a conversation follows it to another tab, and a new conversation in the same tab (after /clear)
    /// doesn't get the old one's mail. Otherwise the tab does.
    public func isFor(tab: String, session: String?) -> Bool { Self.same(tab, session, as: toTab, toSession) }

    public func isFrom(tab: String, session: String?) -> Bool { Self.same(tab, session, as: fromTab, fromSession) }

    static func same(_ tab: String, _ session: String?, as otherTab: String, _ otherSession: String?) -> Bool {
        if let session, let otherSession { return session == otherSession }
        return tab == otherTab
    }
}

/// The messages, kept in one private file (0600) beside the app's state. Not thread-safe: the app uses it on the
/// main thread.
public final class MessageStore {
    public static let limit = 300
    public let url: URL
    public private(set) var messages: [Message] = []
    private var lastID = 0

    struct File: Codable {
        var lastID: Int
        var messages: [Message]
    }

    public init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url), let file = try? Self.decoder.decode(File.self, from: data) {
            messages = file.messages
            lastID = file.lastID
        }
    }

    @discardableResult
    public func add(_ text: String, from: AgentEntry, to: AgentEntry, replyTo: String? = nil, at date: Date = Date()) -> Message {
        lastID += 1
        let message = Message(id: "m\(lastID)", text: text, fromTab: from.tab, fromSession: from.session, fromName: from.name,
                              toTab: to.tab, toSession: to.session, toName: to.name, replyTo: replyTo, at: date)
        messages.append(message)
        // Over the cap, handled ones go first, oldest first.
        while messages.count > Self.limit { messages.remove(at: messages.firstIndex { !$0.isOpen } ?? 0) }
        save()
        return message
    }

    public func message(_ id: String) -> Message? { messages.first { $0.id == id } }

    @discardableResult
    public func close(_ id: String, at date: Date = Date()) -> Bool {
        guard let i = messages.firstIndex(where: { $0.id == id }), messages[i].isOpen else { return false }
        messages[i].handledAt = date
        save()
        return true
    }

    @discardableResult
    public func markDelivered(_ id: String, at date: Date = Date()) -> Bool {
        guard let i = messages.firstIndex(where: { $0.id == id }), messages[i].deliveredAt == nil else { return false }
        messages[i].deliveredAt = date
        save()
        return true
    }

    /// Open messages for an agent, oldest first.
    public func open(for tab: String, session: String?) -> [Message] {
        messages.filter { $0.isOpen && $0.isFor(tab: tab, session: session) }
    }

    /// Open messages not yet typed in or handed over.
    public var undelivered: [Message] { messages.filter { $0.isOpen && $0.deliveredAt == nil } }

    /// Everything to or from an agent, newest first.
    public func involving(tab: String, session: String?) -> [Message] {
        messages.filter { $0.isFor(tab: tab, session: session) || $0.isFrom(tab: tab, session: session) }.sorted { $0.at > $1.at }
    }

    private func save() {
        guard let data = try? Self.encoder.encode(File(lastID: lastID, messages: messages)) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = url.appendingPathExtension("tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: temp)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()
}
