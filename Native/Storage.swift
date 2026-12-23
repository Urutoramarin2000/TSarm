import Foundation
import Security

struct ServerBookmark: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var address: String
    var nickname: String
}

// Stores private TS3 keys and optional saved passwords in user-only (0600) files under Application Support
// so personal ad-hoc builds never trigger repeated macOS Keychain password prompts across rebuilds.
enum SecureStore {
    private static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
        return base.appendingPathComponent("TSarm/secrets", isDirectory: true)
    }

    private static func fileURL(for account: String) -> URL {
        let safe = account.replacingOccurrences(
            of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        return directory.appendingPathComponent(safe)
    }

    static func read(_ account: String) -> String? {
        let url = fileURL(for: account)
        guard let data = try? Data(contentsOf: url),
            let text = String(data: data, encoding: .utf8),
            !text.isEmpty
        else { return nil }
        return text
    }

    @discardableResult static func save(_ value: String, account: String) -> Bool {
        let fm = FileManager.default
        let url = fileURL(for: account)
        if value.isEmpty {
            try? fm.removeItem(at: url)
            return true
        }
        do {
            try fm.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let data = Data(value.utf8)
            try data.write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }
}

struct Channel: Identifiable, Decodable {
    let id: UInt64
    let parent: UInt64
    let order: UInt64
    let name: String
    let topic: String?
    let locked: Bool
    let codec: String
    let iconId: UInt32?
    let isDefault: Bool?

    init(
        id: UInt64, parent: UInt64, order: UInt64, name: String, topic: String?, locked: Bool,
        codec: String, iconId: UInt32? = nil, isDefault: Bool? = nil
    ) {
        self.id = id
        self.parent = parent
        self.order = order
        self.name = name
        self.topic = topic
        self.locked = locked
        self.codec = codec
        self.iconId = iconId
        self.isDefault = isDefault
    }
}

struct Member: Identifiable, Decodable, Equatable {
    let id: UInt16
    let channel: UInt64
    let name: String
    let muted: Bool
    let deafened: Bool
    let uid: String?
    let avatarFile: String?
    let avatarHash: String?
    let away: Bool?
    let awayMessage: String?
    let iconId: UInt32?
    let serverGroups: [UInt64]?

    init(
        id: UInt16, channel: UInt64, name: String, muted: Bool, deafened: Bool,
        uid: String? = nil, avatarFile: String? = nil, avatarHash: String? = nil,
        away: Bool? = nil, awayMessage: String? = nil, iconId: UInt32? = nil,
        serverGroups: [UInt64]? = nil
    ) {
        self.id = id
        self.channel = channel
        self.name = name
        self.muted = muted
        self.deafened = deafened
        self.uid = uid
        self.avatarFile = avatarFile
        self.avatarHash = avatarHash
        self.away = away
        self.awayMessage = awayMessage
        self.iconId = iconId
        self.serverGroups = serverGroups
    }
}

enum ChannelTreeItem: Identifiable, Equatable {
    case channel(Channel, depth: Int)
    case member(Member, depth: Int)

    var id: String {
        switch self {
        case .channel(let ch, _): return "c:\(ch.id)"
        case .member(let m, _): return "m:\(m.id)"
        }
    }

    static func == (lhs: ChannelTreeItem, rhs: ChannelTreeItem) -> Bool {
        switch (lhs, rhs) {
        case (.channel(let a, let da), .channel(let b, let db)):
            return a.id == b.id && a.name == b.name && a.locked == b.locked && da == db
        case (.member(let a, let da), .member(let b, let db)):
            return a == b && da == db
        default:
            return false
        }
    }
}

struct ServerInfo: Decodable {
    let name: String
    let uid: String?
    let welcome: String?
    let hostmessage: String?
    let platform: String?
    let version: String?
    let maxClients: UInt16?
    let hostbannerUrl: String?
    let hostbannerGfxUrl: String?
    let hostbannerMode: String?
    let iconId: UInt32?
}

private let chatTimeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.timeStyle = .short
    f.dateStyle = .none
    return f
}()

struct ChatMessage: Identifiable {
    let id = UUID()
    let time: Date
    let timeText: String
    let sender: String
    let text: String
    let channel: UInt64
    let scope: String
    let outgoing: Bool

    init(
        sender: String, text: String, channel: UInt64, scope: String, outgoing: Bool,
        time: Date = Date()
    ) {
        self.time = time
        self.timeText = chatTimeFormatter.string(from: time)
        self.sender = sender
        self.text = text
        self.channel = channel
        self.scope = scope
        self.outgoing = outgoing
    }
}

struct Snapshot: Decodable {
    let server: String
    let welcome: String
    let serverInfo: ServerInfo?
    let own: UInt16
    let currentChannel: UInt64
    let channels: [Channel]
    let clients: [Member]
}

// TeamSpeak channel order stores a predecessor, rather than a numeric rank.
func orderedChannels(_ channels: [Channel], parent: UInt64) -> [Channel] {
    var pending = channels.filter { $0.parent == parent }.sorted { $0.id < $1.id }
    var result: [Channel] = []
    var previous: UInt64 = 0
    while !pending.isEmpty {
        let index = pending.firstIndex { $0.order == previous } ?? 0
        let channel = pending.remove(at: index)
        result.append(channel)
        previous = channel.id
    }
    return result
}

struct ConnectionAddress {
    static func normalize(_ raw: String) throws -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw InputError("请输入服务器地址") }
        guard !text.contains(where: { $0.isWhitespace }) else { throw InputError("服务器地址不能包含空格") }
        if text.lowercased().hasPrefix("ts3server://") {
            guard let url = URLComponents(string: text), let host = url.host else {
                throw InputError("无效的 TS3 连接地址")
            }
            let port = url.port ?? 9987
            guard (1...65535).contains(port) else { throw InputError("端口需要在 1–65535 之间") }
            if let explicitPort = url.port {
                return host.contains(":") ? "[\(host)]:\(explicitPort)" : "\(host):\(explicitPort)"
            }
            return host.contains(":") ? "[\(host)]:9987" : host
        }
        guard !text.contains("/"), !text.contains("?"), !text.contains("#") else {
            throw InputError("请输入域名或 IP，可附带 :端口")
        }
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]"), close > text.startIndex else {
                throw InputError("IPv6 地址格式不正确")
            }
            let suffix = String(text[text.index(after: close)...])
            if suffix.isEmpty { return text + ":9987" }
            guard suffix.hasPrefix(":"), let port = Int(suffix.dropFirst()),
                (1...65535).contains(port)
            else { throw InputError("端口需要在 1–65535 之间") }
            return text
        }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2 {
            guard !parts[0].isEmpty, let port = Int(parts[1]), (1...65535).contains(port) else {
                throw InputError("端口需要在 1–65535 之间")
            }
            return text
        }
        if parts.count > 2 { return "[\(text)]:9987" }
        return text
    }
}
struct InputError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
