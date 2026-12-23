import AVFoundation
import AppKit
import Foundation

struct SoundPackInfo: Identifiable, Hashable {
    let id: String
    let name: String
    let author: String
    let directory: URL
    let sourceLabel: String
    let events: [String: String]
}

struct SoundEventDescriptor: Identifiable {
    let id: String
    let title: String
    let category: String
}

/// Thread-safe audio player pool that scans, preloads, and plays TS3 WAVs completely off the main thread.
private final class SoundPlayerEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.quietspeak.soundpack", qos: .userInitiated)
    private var cache: [String: AVAudioPlayer] = [:]
    private var overlapping: [AVAudioPlayer] = []
    private var currentPackID = ""

    func preload(pack: SoundPackInfo) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.currentPackID != pack.id {
                self.cache.removeAll()
                self.overlapping.removeAll()
                self.currentPackID = pack.id
            }
            // Preload key interactive sounds first so the first click is instant.
            let priority = [
                "SOUND_CAPTURE_MUTED", "SOUND_CAPTURE_UNMUTED",
                "SOUND_PLAYBACK_MUTED", "SOUND_PLAYBACK_UNMUTED",
                "SPECIAL_MIC_CLICK_SELF_ON", "SPECIAL_MIC_CLICK_SELF_OFF",
                "CONNECTION_CONNECTED", "CONNECTION_DISCONNECTED",
                "YOU_SWITCHED_CHANNEL", "CHAT_RECEIVED_MESSAGE_CHANNEL",
                "CHAT_SENT_MESSAGE_CHANNEL",
            ]
            for key in priority {
                guard let template = pack.events[key] else { continue }
                let resolved = template.replacingOccurrences(of: "${clientType}", with: "neutral")
                self.loadIfNeeded(pack: pack, filename: resolved)
            }
        }
    }

    func play(pack: SoundPackInfo, filename: String, volume: Float) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.currentPackID != pack.id {
                self.cache.removeAll()
                self.overlapping.removeAll()
                self.currentPackID = pack.id
            }
            guard let player = self.loadIfNeeded(pack: pack, filename: filename) else { return }
            if player.isPlaying {
                let url = pack.directory.appendingPathComponent(filename)
                if let transient = try? AVAudioPlayer(contentsOf: url) {
                    transient.volume = volume
                    transient.play()
                    self.overlapping.removeAll { !$0.isPlaying }
                    self.overlapping.append(transient)
                }
                return
            }
            player.currentTime = 0
            player.volume = volume
            player.play()
        }
    }

    @discardableResult
    private func loadIfNeeded(pack: SoundPackInfo, filename: String) -> AVAudioPlayer? {
        let key = "\(pack.id)::\(filename)"
        if let cached = cache[key] { return cached }
        let url = pack.directory.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path),
            let created = try? AVAudioPlayer(contentsOf: url)
        else { return nil }
        created.prepareToPlay()
        cache[key] = created
        return created
    }
}

@MainActor final class SoundPackManager: ObservableObject {
    static let catalog: [SoundEventDescriptor] = [
        .init(id: "CONNECTION_CONNECTED", title: "已连接服务器", category: "连接"),
        .init(id: "CONNECTION_DISCONNECTED", title: "已断开连接", category: "连接"),
        .init(id: "CONNECTION_LOST_CONNECTION", title: "连接丢失", category: "连接"),
        .init(id: "YOU_SWITCHED_CHANNEL", title: "你切换了频道", category: "频道"),
        .init(id: "YOU_WERE_MOVED_TO_DIFFERENT_CHANNEL", title: "你被移动到其他频道", category: "频道"),
        .init(id: "YOU_WERE_KICKED_FROM_CHANNEL", title: "你被踢出频道", category: "频道"),
        .init(
            id: "CLIENT_CONNECTION_CONNECTED_CURRENT_CHANNEL", title: "成员加入当前频道", category: "成员"),
        .init(
            id: "CLIENT_CONNECTION_DISCONNECTED_CURRENT_CHANNEL", title: "成员断开连接", category: "成员"),
        .init(
            id: "CLIENT_CONNECTION_LOST_CONNECTION_CURRENT_CHANNEL", title: "成员掉线", category: "成员"),
        .init(
            id: "CLIENT_SWITCHED_TO_CURRENT_CHANNEL_APPEARS", title: "成员切入当前频道", category: "成员"),
        .init(
            id: "CLIENT_SWITCHED_FROM_CURRENT_CHANNEL_DISAPPEARS", title: "成员切出当前频道",
            category: "成员"),
        .init(id: "CLIENT_MOVED_TO_CURRENT_CHANNEL_APPEARS", title: "成员被移入当前频道", category: "成员"),
        .init(
            id: "CLIENT_MOVED_FROM_CURRENT_CHANNEL_DISAPPEARS", title: "成员被移出当前频道", category: "成员"),
        .init(
            id: "CLIENT_WAS_KICKED_FROM_SERVER_CURRENT_CHANNEL", title: "成员被踢出服务器", category: "成员"),
        .init(id: "CLIENT_WAS_BANNED_CURRENT_CHANNEL", title: "成员被封禁", category: "成员"),
        .init(id: "SOUND_CAPTURE_MUTED", title: "麦克风静音", category: "语音"),
        .init(id: "SOUND_CAPTURE_UNMUTED", title: "麦克风开启", category: "语音"),
        .init(id: "SOUND_PLAYBACK_MUTED", title: "扬声器静音", category: "语音"),
        .init(id: "SOUND_PLAYBACK_UNMUTED", title: "扬声器恢复", category: "语音"),
        .init(id: "SPECIAL_MIC_CLICK_SELF_ON", title: "按键说话按下提示音", category: "语音"),
        .init(id: "SPECIAL_MIC_CLICK_SELF_OFF", title: "按键说话松开提示音", category: "语音"),
        .init(id: "CHAT_RECEIVED_MESSAGE_CHANNEL", title: "收到频道消息", category: "消息"),
        .init(id: "CHAT_RECEIVED_MESSAGE_SERVER", title: "收到服务器消息", category: "消息"),
        .init(id: "CHAT_RECEIVED_MESSAGE_CLIENT", title: "收到私信", category: "消息"),
        .init(id: "CHAT_SENT_MESSAGE_CHANNEL", title: "发送消息提示音", category: "消息"),
        .init(id: "OTHER_RECEIVED_POKE", title: "收到戳一戳 (Poke)", category: "其他"),
        .init(id: "SPECIAL_SOUND_TEST", title: "测试音效", category: "其他"),
    ]

    @Published var packs: [SoundPackInfo] = []
    @Published var selectedPackID: String {
        didSet {
            UserDefaults.standard.set(selectedPackID, forKey: "soundPackID")
            if let pack = selectedPack { engine.preload(pack: pack) }
        }
    }
    @Published var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: "soundPackEnabled") }
    }
    @Published var volume: Double {
        didSet { UserDefaults.standard.set(volume, forKey: "soundPackVolume") }
    }
    @Published var disabledEvents: Set<String> {
        didSet { UserDefaults.standard.set(Array(disabledEvents), forKey: "soundPackDisabledEvents") }
    }
    @Published var lastError: String?

    private let engine = SoundPlayerEngine()

    var userSoundPacksDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
        return base.appendingPathComponent("QuietSpeak/sound", isDirectory: true)
    }

    var selectedPack: SoundPackInfo? {
        packs.first { $0.id == selectedPackID } ?? packs.first
    }

    init() {
        selectedPackID = UserDefaults.standard.string(forKey: "soundPackID") ?? ""
        if UserDefaults.standard.object(forKey: "soundPackEnabled") == nil {
            enabled = true
        } else {
            enabled = UserDefaults.standard.bool(forKey: "soundPackEnabled")
        }
        if UserDefaults.standard.object(forKey: "soundPackVolume") == nil {
            volume = 0.75
        } else {
            volume = UserDefaults.standard.double(forKey: "soundPackVolume")
        }
        let disabled = UserDefaults.standard.stringArray(forKey: "soundPackDisabledEvents") ?? []
        disabledEvents = Set(disabled)
        refreshPacks()
    }

    func refreshPacks(selectFolderName: String? = nil) {
        let userDir = userSoundPacksDirectory
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let home = FileManager.default.homeDirectoryForCurrentUser
            let roots: [(URL, String)] = [
                (userDir, "自定义"),
                (
                    home.appendingPathComponent("Library/Application Support/TeamSpeak 3/sound"),
                    "TS3 用户"
                ),
                (
                    URL(
                        fileURLWithPath:
                            "/Applications/TeamSpeak 3 Client.app/Contents/SharedSupport/sound"),
                    "TS3 内置"
                ),
            ]
            var found: [SoundPackInfo] = []
            var seenIDs: Set<String> = []
            for (root, sourceLabel) in roots {
                guard
                    let children = try? FileManager.default.contentsOfDirectory(
                        at: root, includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles])
                else { continue }
                for dir in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    var isDir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir),
                        isDir.boolValue
                    else { continue }
                    let iniURL = dir.appendingPathComponent("settings.ini")
                    guard FileManager.default.fileExists(atPath: iniURL.path),
                        let info = Self.parsePack(
                            directory: dir, iniURL: iniURL, sourceLabel: sourceLabel)
                    else { continue }
                    if !seenIDs.contains(info.id) {
                        seenIDs.insert(info.id)
                        found.append(info)
                    }
                }
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.packs = found
                if let selectFolderName,
                    let imported = found.first(where: {
                        $0.sourceLabel == "自定义" && $0.directory.lastPathComponent == selectFolderName
                    })
                {
                    self.selectedPackID = imported.id
                } else if self.selectedPackID.isEmpty
                    || !found.contains(where: { $0.id == self.selectedPackID })
                {
                    if let def = found.first(where: { $0.directory.lastPathComponent == "default" })
                    {
                        self.selectedPackID = def.id
                    } else {
                        self.selectedPackID = found.first?.id ?? ""
                    }
                } else if let pack = self.selectedPack {
                    self.engine.preload(pack: pack)
                }
            }
        }
    }

    func isEventEnabled(_ event: String) -> Bool {
        !disabledEvents.contains(event)
    }

    func setEventEnabled(_ event: String, _ isOn: Bool) {
        if isOn {
            disabledEvents.remove(event)
        } else {
            disabledEvents.insert(event)
        }
    }

    func play(_ event: String, force: Bool = false) {
        guard force || (enabled && isEventEnabled(event)) else { return }
        guard volume > 0.005 else { return }
        guard let pack = selectedPack else { return }
        guard let template = pack.events[event], !template.isEmpty else { return }
        let resolvedName = template.replacingOccurrences(of: "${clientType}", with: "neutral")
        engine.play(pack: pack, filename: resolvedName, volume: Float(min(max(volume, 0), 1)))
    }

    func importPack(from url: URL) {
        lastError = nil
        let userDir = userSoundPacksDirectory
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: userDir, withIntermediateDirectories: true)
                var importedFolder = ""
                let ext = url.pathExtension.lowercased()
                if ext == "zip" || ext == "ts3_soundpack" {
                    let targetName = url.deletingPathExtension().lastPathComponent
                    importedFolder = targetName
                    let dest = userDir.appendingPathComponent(targetName, isDirectory: true)
                    if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                    try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
                    process.arguments = ["-o", "-q", url.path, "-d", dest.path]
                    try process.run()
                    process.waitUntilExit()
                    guard process.terminationStatus == 0 else {
                        Task { @MainActor in self?.lastError = "解压语音包失败" }
                        return
                    }
                    if let iniDir = Self.findSettingsIniDirectory(in: dest), iniDir != dest {
                        let finalDest = userDir.appendingPathComponent(
                            iniDir.lastPathComponent, isDirectory: true)
                        if finalDest != dest && !fm.fileExists(atPath: finalDest.path) {
                            try fm.moveItem(at: iniDir, to: finalDest)
                            try? fm.removeItem(at: dest)
                            importedFolder = finalDest.lastPathComponent
                        }
                    }
                } else {
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue
                    else {
                        Task { @MainActor in
                            self?.lastError = "请选择包含 settings.ini 的语音包文件夹，或 .ts3_soundpack / .zip 文件"
                        }
                        return
                    }
                    let ini = url.appendingPathComponent("settings.ini")
                    guard fm.fileExists(atPath: ini.path) else {
                        Task { @MainActor in self?.lastError = "所选文件夹中缺少 settings.ini" }
                        return
                    }
                    importedFolder = url.lastPathComponent
                    let dest = userDir.appendingPathComponent(
                        url.lastPathComponent, isDirectory: true)
                    if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                    try fm.copyItem(at: url, to: dest)
                }
                let selectedName = importedFolder
                Task { @MainActor [weak self] in
                    self?.refreshPacks(selectFolderName: selectedName)
                }
            } catch {
                let msg = "导入语音包失败：\(error.localizedDescription)"
                Task { @MainActor in self?.lastError = msg }
            }
        }
    }

    func openSoundPacksFolder() {
        try? FileManager.default.createDirectory(
            at: userSoundPacksDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(userSoundPacksDirectory)
    }

    nonisolated private static func findSettingsIniDirectory(in root: URL) -> URL? {
        let fm = FileManager.default
        if fm.fileExists(atPath: root.appendingPathComponent("settings.ini").path) {
            return root
        }
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return nil
        }
        for case let item as URL in enumerator where item.lastPathComponent == "settings.ini" {
            return item.deletingLastPathComponent()
        }
        return nil
    }

    nonisolated private static func parsePack(
        directory: URL, iniURL: URL, sourceLabel: String
    ) -> SoundPackInfo? {
        guard
            let content = (try? String(contentsOf: iniURL, encoding: .utf8))
                ?? (try? String(contentsOf: iniURL, encoding: .isoLatin1))
        else { return nil }
        var section = ""
        var name = directory.lastPathComponent
        var author = ""
        var events: [String: String] = [:]

        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast()).lowercased()
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if section == "info" {
                if key.lowercased() == "name" && !value.isEmpty { name = value }
                if key.lowercased() == "author" { author = value }
            } else if section == "soundfiles" {
                if let file = extractPlayArgument(from: value) {
                    events[key] = file
                }
            }
        }
        let id = "\(sourceLabel):\(directory.lastPathComponent)"
        return SoundPackInfo(
            id: id, name: name, author: author, directory: directory, sourceLabel: sourceLabel,
            events: events)
    }

    nonisolated private static func extractPlayArgument(from expr: String) -> String? {
        guard let start = expr.range(of: "play(")?.upperBound else { return nil }
        let rest = expr[start...].trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("\"") {
            let inner = rest.dropFirst()
            guard let end = inner.firstIndex(of: "\"") else { return nil }
            let file = String(inner[..<end])
            return file.isEmpty ? nil : file
        }
        if rest.hasPrefix("'") {
            let inner = rest.dropFirst()
            guard let end = inner.firstIndex(of: "'") else { return nil }
            let file = String(inner[..<end])
            return file.isEmpty ? nil : file
        }
        return nil
    }
}
