import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers

@_silgen_name("qs_initialize") private func coreInitialize()
@_silgen_name("qs_command") private func coreCommand(_ json: UnsafePointer<CChar>)
@_silgen_name("qs_poll") private func corePoll() -> UnsafeMutablePointer<CChar>
@_silgen_name("qs_free_string") private func coreFree(_ pointer: UnsafeMutablePointer<CChar>)

enum ConnectionStatus {
    case offline, connecting, connected, reconnecting
    var label: String {
        switch self {
        case .offline: "未连接"
        case .connecting: "正在连接"
        case .connected: "已连接"
        case .reconnecting: "正在重连"
        }
    }
}

enum TalkMode: String, CaseIterable, Identifiable {
    case pushToTalk = "按键说话"
    case openMic = "持续说话"
    case vad = "语音激活"
    var id: String { rawValue }

    var coreValue: String {
        switch self {
        case .pushToTalk: "pushToTalk"
        case .openMic: "continuous"
        case .vad: "vad"
        }
    }
}

/// Isolated high-frequency state so 20 Hz level meter updates never re-render the main window.
@MainActor final class AudioMeterState: ObservableObject {
    @Published var db: Double = -50
    @Published var vadProb: Double = 0
    @Published var active = false
}

/// Isolated speaking indicator state so voice activity flashes never re-render lists or chat.
@MainActor final class SpeakingState: ObservableObject {
    @Published var active: Set<UInt16> = []
    @Published var ownActive = false
}

@MainActor final class ClientModel: ObservableObject {
    @Published var bookmarks: [ServerBookmark]
    @Published var selectedBookmark: UUID?
    @Published var activeBookmark: UUID?
    @Published var status: ConnectionStatus = .offline
    @Published var statusDetail = "选择服务器"
    @Published var serverName = "TSarm"
    @Published var serverUID = ""
    @Published var serverBannerURL = ""
    @Published var serverBannerLink = ""
    @Published var serverInfo: ServerInfo?
    @Published var channels: [Channel] = [] { didSet { rebuildFlatChannels() } }
    @Published var members: [Member] = [] { didSet { rebuildVisibleMembers() } }
    @Published var messages: [ChatMessage] = [] { didSet { rebuildVisibleMessages() } }
    @Published private(set) var flatChannels: [(channel: Channel, depth: Int)] = []
    @Published private(set) var channelMemberCounts: [UInt64: Int] = [:]
    @Published private(set) var membersByChannel: [UInt64: [Member]] = [:]
    @Published private(set) var treeItems: [ChannelTreeItem] = []
    @Published private(set) var visibleMembers: [Member] = []
    @Published private(set) var visibleMessages: [ChatMessage] = []
    @Published var avatarPaths: [String: String] = [:]
    @Published var perUserVolumes: [String: Double] = [:]
    @Published var ownID: UInt16 = 0
    @Published var currentChannel: UInt64 = 0
    @Published var selectedMemberID: UInt16?
    @Published var selectedChannel: UInt64? {
        didSet {
            rebuildVisibleMembers()
            rebuildVisibleMessages()
        }
    }
    @Published var microphoneEnabled = false
    @Published var deafened = false
    @Published var holding = false
    @Published var canSendAudio = false
    @Published var talkMode: TalkMode = .pushToTalk {
        didSet { UserDefaults.standard.set(talkMode.rawValue, forKey: "talkMode") }
    }
    @Published var volume: Double = 1 {
        didSet { scheduleAudioUpdate() }
    }
    // DSP & Capture Settings
    @Published var noiseSuppression = true {
        didSet {
            UserDefaults.standard.set(noiseSuppression, forKey: "dsp.noiseSuppression")
            updateAudio()
        }
    }
    @Published var noiseSuppressionStrength: Double = 1.0 {
        didSet { scheduleAudioUpdate() }
    }
    @Published var typingAttenuation = true {
        didSet {
            UserDefaults.standard.set(typingAttenuation, forKey: "dsp.typingAttenuation")
            updateAudio()
        }
    }
    @Published var trackpadSuppression = true {
        didSet {
            UserDefaults.standard.set(trackpadSuppression, forKey: "dsp.trackpadSuppression")
            updateAudio()
        }
    }
    @Published var echoCancellation = true {
        didSet {
            UserDefaults.standard.set(echoCancellation, forKey: "dsp.echoCancellation")
            updateAudio()
        }
    }
    @Published var echoReduction = true {
        didSet {
            UserDefaults.standard.set(echoReduction, forKey: "dsp.echoReduction")
            updateAudio()
        }
    }
    @Published var duckingDb: Double = 10 {
        didSet {
            UserDefaults.standard.set(duckingDb, forKey: "dsp.duckingDb")
            updateAudio()
        }
    }
    @Published var vadAuto = true {
        didSet {
            UserDefaults.standard.set(vadAuto, forKey: "dsp.vadAuto")
            updateAudio()
        }
    }
    @Published var vadThreshold: Double = -15 {
        didSet { scheduleAudioUpdate() }
    }
    @Published var addVadToPtt = false {
        didSet {
            UserDefaults.standard.set(addVadToPtt, forKey: "dsp.addVadToPtt")
            updateAudio()
        }
    }
    @Published var releaseDelayMs: Int = 300 {
        didSet {
            UserDefaults.standard.set(releaseDelayMs, forKey: "dsp.releaseDelayMs")
            updateAudio()
        }
    }
    @Published var captureDevice = "default" {
        didSet {
            UserDefaults.standard.set(captureDevice, forKey: "audio.captureDevice")
            updateAudio()
        }
    }
    @Published var playbackDevice = "default" {
        didSet {
            UserDefaults.standard.set(playbackDevice, forKey: "audio.playbackDevice")
            updateAudio()
        }
    }
    @Published var inputDevices: [String] = []
    @Published var outputDevices: [String] = []
    @Published var micTesting = false
    // Media & Display Settings
    @Published var showBanner = true {
        didSet { UserDefaults.standard.set(showBanner, forKey: "media.showBanner") }
    }
    @Published var showAvatars = true {
        didSet {
            UserDefaults.standard.set(showAvatars, forKey: "media.showAvatars")
            if showAvatars { requestMissingAvatars() }
        }
    }
    @Published var customBannerPath = "" {
        didSet { UserDefaults.standard.set(customBannerPath, forKey: "media.customBannerPath") }
    }
    @Published var appearanceMode: AppearanceMode = .system {
        didSet {
            UserDefaults.standard.set(appearanceMode.rawValue, forKey: "ui.appearanceMode")
            applyAppearance()
        }
    }

    func applyAppearance() {
        NSApp?.appearance = appearanceMode.nsAppearance
        SettingsWindowController.shared.syncAppearance(appearanceMode.nsAppearance)
        ConnectionWindowController.shared.syncAppearance(appearanceMode.nsAppearance)
    }

    @Published var showConnection = false
    @Published var showSettings = false
    @Published var error: String?
    @Published var audioWarning: String?
    @Published var outputDevice = "系统默认输出设备"
    @Published var testingSpeakers = false

    let meter = AudioMeterState()
    let speakingState = SpeakingState()
    let soundPacks = SoundPackManager()

    private var speakerTimes: [UInt16: Date] = [:]
    private var requestedAvatars: Set<String> = []
    private var timer: Timer?
    private var eventMonitor: Any?
    private var inactiveObserver: NSObjectProtocol?
    private var permissionRequest = UUID()
    private var lastAudio: String?
    private var welcomed = false
    private var followJoinedChannel = true
    private var releaseWorkItem: DispatchWorkItem?
    private var audioUpdateWorkItem: DispatchWorkItem?
    private var userVolumeSaveWorkItem: DispatchWorkItem?
    private var lastHoldingForClick = false
    private var lastChannelSignature = 0
    private var appliedClientVolumes: [UInt16: Double] = [:]

    init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: "bookmarks"),
            let saved = try? JSONDecoder().decode([ServerBookmark].self, from: data)
        {
            bookmarks = saved
        } else {
            bookmarks = []
        }
        if let modeRaw = defaults.string(forKey: "talkMode"),
            let mode = TalkMode(rawValue: modeRaw)
        {
            talkMode = mode
        }
        if defaults.object(forKey: "playbackVolume") != nil {
            volume = defaults.double(forKey: "playbackVolume")
        }
        if defaults.object(forKey: "dsp.noiseSuppression") != nil {
            noiseSuppression = defaults.bool(forKey: "dsp.noiseSuppression")
        }
        if defaults.object(forKey: "dsp.noiseSuppressionStrength") != nil {
            noiseSuppressionStrength = defaults.double(forKey: "dsp.noiseSuppressionStrength")
        }
        if defaults.object(forKey: "dsp.typingAttenuation") != nil {
            typingAttenuation = defaults.bool(forKey: "dsp.typingAttenuation")
        }
        if defaults.object(forKey: "dsp.trackpadSuppression") != nil {
            trackpadSuppression = defaults.bool(forKey: "dsp.trackpadSuppression")
        }
        if defaults.object(forKey: "dsp.echoCancellation") != nil {
            echoCancellation = defaults.bool(forKey: "dsp.echoCancellation")
        }
        if defaults.object(forKey: "dsp.echoReduction") != nil {
            echoReduction = defaults.bool(forKey: "dsp.echoReduction")
        }
        if defaults.object(forKey: "dsp.duckingDb") != nil {
            duckingDb = defaults.double(forKey: "dsp.duckingDb")
        }
        if defaults.object(forKey: "dsp.vadAuto") != nil {
            vadAuto = defaults.bool(forKey: "dsp.vadAuto")
        }
        if defaults.object(forKey: "dsp.vadThreshold") != nil {
            vadThreshold = defaults.double(forKey: "dsp.vadThreshold")
        }
        if defaults.object(forKey: "dsp.addVadToPtt") != nil {
            addVadToPtt = defaults.bool(forKey: "dsp.addVadToPtt")
        }
        if defaults.object(forKey: "dsp.releaseDelayMs") != nil {
            releaseDelayMs = defaults.integer(forKey: "dsp.releaseDelayMs")
        }
        captureDevice = defaults.string(forKey: "audio.captureDevice") ?? "default"
        playbackDevice = defaults.string(forKey: "audio.playbackDevice") ?? "default"
        if defaults.object(forKey: "media.showBanner") != nil {
            showBanner = defaults.bool(forKey: "media.showBanner")
        }
        if defaults.object(forKey: "media.showAvatars") != nil {
            showAvatars = defaults.bool(forKey: "media.showAvatars")
        }
        if let modeRaw = defaults.string(forKey: "ui.appearanceMode"),
            let mode = AppearanceMode(rawValue: modeRaw)
        {
            appearanceMode = mode
        }
        if let savedVols = defaults.dictionary(forKey: "audio.perUserVolumes") as? [String: Double]
        {
            perUserVolumes = savedVols
        }
        customBannerPath = defaults.string(forKey: "media.customBannerPath") ?? ""

        selectedBookmark = bookmarks.first?.id
        coreInitialize()
        refreshAudioDevices()
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.poll()
            }
        }
        timer?.tolerance = 0.015
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) {
            [weak self] event in
            MainActor.assumeIsolated {
                self?.setHolding(event.modifierFlags.contains(.option))
            }
            return event
        }
        inactiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.setHolding(false) }
        }
    }

    var selectedServer: ServerBookmark? { bookmarks.first { $0.id == selectedBookmark } }
    var busy: Bool { status != .offline }
    var connected: Bool { status == .connected }
    var selected: Channel? { channels.first { $0.id == selectedChannel } }
    var selectedMember: Member? { members.first { $0.id == selectedMemberID } }
    var joined: Channel? { channels.first { $0.id == currentChannel } }
    var effectiveBannerSource: String {
        if !customBannerPath.isEmpty && FileManager.default.fileExists(atPath: customBannerPath) {
            return customBannerPath
        }
        return serverBannerURL
    }
    var microphoneRequested: Bool {
        connected && microphoneEnabled && !deafened
            && (talkMode == .openMic || talkMode == .vad || holding)
    }
    var transmitting: Bool {
        if !microphoneRequested || !canSendAudio { return false }
        if talkMode == .vad { return meter.active }
        return true
    }
    var canChat: Bool { connected && selectedChannel == currentChannel }

    private func rebuildFlatChannels() {
        var hasher = Hasher()
        hasher.combine(channels.count)
        for c in channels {
            hasher.combine(c.id)
            hasher.combine(c.parent)
            hasher.combine(c.order)
            hasher.combine(c.name)
            hasher.combine(c.locked)
        }
        let sig = hasher.finalize()
        guard sig != lastChannelSignature else { return }
        lastChannelSignature = sig

        var output: [(channel: Channel, depth: Int)] = []
        var seen: Set<UInt64> = []
        func walk(_ parent: UInt64, _ depth: Int) {
            for c in orderedChannels(channels, parent: parent) where !seen.contains(c.id) {
                seen.insert(c.id)
                output.append((c, depth))
                walk(c.id, depth + 1)
            }
        }
        walk(0, 0)
        for c in channels.sorted(by: { $0.id < $1.id }) where !seen.contains(c.id) {
            output.append((c, 0))
        }
        flatChannels = output
        rebuildTreeItems()
    }

    private func rebuildTreeItems() {
        var rows: [ChannelTreeItem] = []
        rows.reserveCapacity(flatChannels.count + members.count)
        for row in flatChannels {
            rows.append(.channel(row.channel, depth: row.depth))
            if let chMembers = membersByChannel[row.channel.id] {
                for m in chMembers {
                    rows.append(.member(m, depth: row.depth + 1))
                }
            }
        }
        if rows != treeItems { treeItems = rows }
    }

    private func rebuildVisibleMembers() {
        var counts: [UInt64: Int] = [:]
        var grouped: [UInt64: [Member]] = [:]
        for m in members {
            counts[m.channel, default: 0] += 1
            grouped[m.channel, default: []].append(m)
        }
        for key in grouped.keys {
            grouped[key]?.sort {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
        let filtered = selectedChannel.flatMap { grouped[$0] } ?? []
        if counts != channelMemberCounts { channelMemberCounts = counts }
        if grouped != membersByChannel { membersByChannel = grouped }
        if filtered != visibleMembers { visibleMembers = filtered }
        if let selID = selectedMemberID, !members.contains(where: { $0.id == selID }) {
            selectedMemberID = nil
        }
        rebuildTreeItems()
    }

    private func rebuildVisibleMessages() {
        visibleMessages = messages.filter {
            $0.scope != "channel" || $0.channel == selectedChannel || $0.channel == currentChannel
        }
    }

    func volumeKey(for member: Member) -> String {
        if let uid = member.uid, !uid.isEmpty { return uid }
        return "name:\(member.name)"
    }

    func userVolume(for member: Member) -> Double {
        perUserVolumes[volumeKey(for: member)] ?? 1.0
    }

    func setUserVolume(for member: Member, _ volume: Double) {
        let clamped = max(0, min(2, volume))
        let key = volumeKey(for: member)
        if abs(clamped - 1.0) < 0.01 {
            perUserVolumes.removeValue(forKey: key)
        } else {
            perUserVolumes[key] = clamped
        }
        appliedClientVolumes[member.id] = clamped
        send(["op": "clientVolume", "client": member.id, "volume": clamped])
        userVolumeSaveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            UserDefaults.standard.set(self.perUserVolumes, forKey: "audio.perUserVolumes")
        }
        userVolumeSaveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120), execute: item)
    }

    func toggleUserLocalMute(for member: Member) {
        if userVolume(for: member) <= 0.01 {
            setUserVolume(for: member, 1.0)
        } else {
            setUserVolume(for: member, 0.0)
        }
    }

    private func applySavedUserVolumes() {
        guard connected else { return }
        for m in members where m.id != ownID {
            let desired = userVolume(for: m)
            if abs((appliedClientVolumes[m.id] ?? 1.0) - desired) > 0.005 {
                appliedClientVolumes[m.id] = desired
                send(["op": "clientVolume", "client": m.id, "volume": desired])
            }
        }
    }

    func sendPoke(to clientID: UInt16, text: String = "戳了一下你") {
        guard connected else { return }
        send(["op": "poke", "client": clientID, "text": text])
    }

    func saveBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(data, forKey: "bookmarks")
        }
    }
    func saveBookmark(
        id: UUID?, name: String, address: String, nickname: String, password: String,
        rememberPassword: Bool
    ) throws -> ServerBookmark {
        let address = try ConnectionAddress.normalize(address)
        let nickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard nickname.count >= 3, nickname.count <= 30, nickname.utf8.count <= 64 else {
            throw InputError("昵称需要为 3–30 个字符（TeamSpeak 服务器限制），且不超过 64 字节")
        }
        let item = ServerBookmark(
            id: id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? address : name,
            address: address, nickname: nickname)
        if let index = bookmarks.firstIndex(where: { $0.id == item.id }) {
            bookmarks[index] = item
        } else {
            bookmarks.append(item)
        }
        selectedBookmark = item.id
        saveBookmarks()
        if !SecureStore.save(rememberPassword ? password : "", account: "password-\(item.id)") {
            throw InputError("无法保存密码；服务器收藏已保存")
        }
        return item
    }
    func removeBookmark(_ item: ServerBookmark) {
        bookmarks.removeAll { $0.id == item.id }
        _ = SecureStore.save("", account: "password-\(item.id)")
        if selectedBookmark == item.id { selectedBookmark = bookmarks.first?.id }
        saveBookmarks()
    }
    func connect(_ item: ServerBookmark, password: String = "") {
        guard !busy else { return }
        do {
            let trimmedNick = item.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmedNick.count >= 3, trimmedNick.count <= 30, trimmedNick.utf8.count <= 64 else {
                throw InputError("昵称「\(trimmedNick)」少于 3 个字符，TeamSpeak 服务器要求昵称至少 3 个字符")
            }
            let address = try ConnectionAddress.normalize(item.address)
            stopMicTest()
            channels = []
            members = []
            messages = []
            speakingState.active = []
            avatarPaths = [:]
            requestedAvatars = []
            appliedClientVolumes = [:]
            selectedMemberID = nil
            serverInfo = nil
            serverUID = ""
            serverBannerURL = ""
            serverBannerLink = ""
            currentChannel = 0
            selectedChannel = nil
            microphoneEnabled = false
            holding = false
            deafened = false
            audioWarning = nil
            error = nil
            welcomed = false
            lastAudio = nil
            status = .connecting
            statusDetail = "正在连接 \(item.address)…"
            activeBookmark = item.id
            selectedBookmark = item.id
            send([
                "op": "connect", "address": address, "nickname": item.nickname,
                "password": password,
                "identity": SecureStore.read("identity") ?? "",
            ])
        } catch { self.error = error.localizedDescription }
    }
    func disconnect() {
        permissionRequest = UUID()
        microphoneEnabled = false
        holding = false
        updateAudio()
        send(["op": "disconnect"])
        statusDetail = "正在断开连接…"
    }
    func joinSelected(password: String = "") {
        guard connected, let selectedChannel, selectedChannel != currentChannel else { return }
        followJoinedChannel = true
        send(["op": "join", "channel": selectedChannel, "password": password])
    }
    func sendChat(_ text: String) {
        guard canChat else { return }
        send(["op": "chat", "text": text, "scope": "channel"])
        soundPacks.play("CHAT_SENT_MESSAGE_CHANNEL")
    }
    func toggleMicrophone() {
        if microphoneEnabled {
            permissionRequest = UUID()
            microphoneEnabled = false
            holding = false
            updateAudio()
            soundPacks.play("SOUND_CAPTURE_MUTED")
            return
        }
        guard connected else { return }
        let request = UUID()
        permissionRequest = request
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            microphoneEnabled = true
            deafened = false
            updateAudio()
            soundPacks.play("SOUND_CAPTURE_UNMUTED")
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    guard let self, self.permissionRequest == request, self.connected else {
                        return
                    }
                    if granted {
                        self.microphoneEnabled = true
                        self.deafened = false
                        self.updateAudio()
                        self.soundPacks.play("SOUND_CAPTURE_UNMUTED")
                    } else {
                        self.audioWarning = "麦克风权限未开启。可在系统设置 → 隐私与安全性 → 麦克风中允许轻语。"
                    }
                }
            }
        default: audioWarning = "麦克风权限未开启。可在系统设置 → 隐私与安全性 → 麦克风中允许轻语。"
        }
    }
    func toggleDeafen() {
        deafened.toggle()
        holding = false
        updateAudio()
        soundPacks.play(deafened ? "SOUND_PLAYBACK_MUTED" : "SOUND_PLAYBACK_UNMUTED")
    }
    func testSpeakers() {
        guard !testingSpeakers else { return }
        guard volume > 0 else {
            audioWarning = "请先提高播放音量，再测试扬声器。"
            return
        }
        audioWarning = nil
        testingSpeakers = true
        send([
            "op": "testOutput",
            "volume": volume,
            "playbackDevice": playbackDevice == "default" ? "" : playbackDevice,
        ])
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            testingSpeakers = false
        }
    }
    func toggleMicTest() {
        if micTesting {
            stopMicTest()
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startMicTestInternal()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    if granted {
                        self?.startMicTestInternal()
                    } else {
                        self?.audioWarning = "需要麦克风权限才能测试降噪与输入音量。"
                    }
                }
            }
        default:
            audioWarning = "需要麦克风权限才能测试降噪与输入音量。"
        }
    }
    private func startMicTestInternal() {
        audioWarning = nil
        micTesting = true
        send([
            "op": "micTest",
            "enabled": true,
            "captureDevice": captureDevice == "default" ? "" : captureDevice,
            "playbackDevice": playbackDevice == "default" ? "" : playbackDevice,
            "volume": volume,
            "dsp": currentDspDict(),
        ])
    }
    func stopMicTest() {
        guard micTesting else { return }
        micTesting = false
        meter.db = -50
        meter.vadProb = 0
        meter.active = false
        send(["op": "micTest", "enabled": false])
    }
    func refreshAudioDevices() {
        send(["op": "listDevices"])
    }
    func setHolding(_ value: Bool) {
        guard talkMode == .pushToTalk else { return }
        let next = value && microphoneEnabled && connected && NSApp.isActive
        releaseWorkItem?.cancel()
        releaseWorkItem = nil
        if next {
            if !holding {
                holding = true
                if !lastHoldingForClick {
                    lastHoldingForClick = true
                    soundPacks.play("SPECIAL_MIC_CLICK_SELF_ON")
                }
                updateAudio()
            }
        } else if holding {
            let delay = max(0, min(releaseDelayMs, 2000))
            if delay > 0 && connected && microphoneEnabled {
                let item = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.holding = false
                    self.lastHoldingForClick = false
                    self.soundPacks.play("SPECIAL_MIC_CLICK_SELF_OFF")
                    self.updateAudio()
                }
                releaseWorkItem = item
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + .milliseconds(delay), execute: item)
            } else {
                holding = false
                lastHoldingForClick = false
                soundPacks.play("SPECIAL_MIC_CLICK_SELF_OFF")
                updateAudio()
            }
        }
    }
    func chooseCustomBanner() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.gif, .png, .jpeg, .webP, .image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            // Copy into app support so it remains available even if the original moves.
            let dir = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first!.appendingPathComponent("QuietSpeak/banners", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent("custom_banner.\(url.pathExtension)")
            try? FileManager.default.removeItem(at: dest)
            if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
                customBannerPath = dest.path
            } else {
                customBannerPath = url.path
            }
            showBanner = true
        }
    }
    func resetCustomBanner() {
        customBannerPath = ""
    }
    private func currentDspDict() -> [String: Any] {
        [
            "activationMode": talkMode.coreValue,
            "vadAuto": vadAuto,
            "vadThreshold": vadThreshold,
            "addVadToPtt": addVadToPtt,
            "releaseDelayMs": releaseDelayMs,
            "typingAttenuation": typingAttenuation,
            "trackpadSuppression": trackpadSuppression,
            "echoCancellation": echoCancellation,
            "noiseSuppression": noiseSuppression,
            "noiseSuppressionStrength": noiseSuppressionStrength,
            "echoReduction": echoReduction,
            "duckingDb": duckingDb,
        ]
    }
    func scheduleAudioUpdate() {
        audioUpdateWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let defaults = UserDefaults.standard
            defaults.set(self.volume, forKey: "playbackVolume")
            defaults.set(self.noiseSuppressionStrength, forKey: "dsp.noiseSuppressionStrength")
            defaults.set(self.vadThreshold, forKey: "dsp.vadThreshold")
            self.updateAudio()
        }
        audioUpdateWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50), execute: item)
    }
    func updateAudio() {
        audioUpdateWorkItem?.cancel()
        audioUpdateWorkItem = nil
        let captureWarm = connected && microphoneEnabled && !deafened
        let payload: [String: Any] = [
            "op": "audio",
            "microphone": microphoneRequested,
            "captureWarm": captureWarm,
            "deafened": deafened,
            "volume": volume,
            "captureDevice": captureDevice == "default" ? "" : captureDevice,
            "playbackDevice": playbackDevice == "default" ? "" : playbackDevice,
            "micTest": micTesting,
            "dsp": currentDspDict(),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: .sortedKeys),
            let string = String(data: data, encoding: .utf8), string != lastAudio
        else { return }
        lastAudio = string
        string.withCString { coreCommand($0) }
    }
    func shutdown() {
        stopMicTest()
        microphoneEnabled = false
        holding = false
        updateAudio()
        send(["op": "disconnect"])
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        if let inactiveObserver { NotificationCenter.default.removeObserver(inactiveObserver) }
        timer?.invalidate()
    }
    private func send(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
            let json = String(data: data, encoding: .utf8)
        else { return }
        json.withCString { coreCommand($0) }
    }
    private func poll() {
        let pointer = corePoll()
        defer { coreFree(pointer) }
        // Fast path: skip String copy and JSON parsing completely when queue is empty ("[]").
        if pointer[0] == 91 && pointer[1] == 93 && pointer[2] == 0 {
            if !speakerTimes.isEmpty { expireSpeakers() }
            return
        }
        let data = Data(bytesNoCopy: pointer, count: strlen(pointer), deallocator: .none)
        if let events = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for event in events { accept(event) }
        }
        if (!microphoneRequested || !canSendAudio) && speakingState.ownActive {
            speakingState.ownActive = false
        }
        if !speakerTimes.isEmpty { expireSpeakers() }
    }
    private func expireSpeakers() {
        let now = Date()
        speakerTimes = speakerTimes.filter { now.timeIntervalSince($0.value) < 0.45 }
        let active = Set(speakerTimes.keys)
        if active != speakingState.active { speakingState.active = active }
    }
    private func requestMissingAvatars() {
        guard showAvatars, connected else { return }
        let avatarDir = MediaCache.shared.cacheDirectory.appendingPathComponent(
            "avatars", isDirectory: true)
        for m in members {
            guard let avatarFile = m.avatarFile, !avatarFile.isEmpty,
                let hash = m.avatarHash, !hash.isEmpty
            else { continue }
            let cacheKey = "\(avatarFile)_\(hash)"
            guard avatarPaths[avatarFile] == nil, !requestedAvatars.contains(cacheKey) else {
                continue
            }
            requestedAvatars.insert(cacheKey)
            // Fast path: reuse existing TS3 local cache if present.
            if let ts3URL = MediaCache.ts3CachedAvatarURL(
                serverUID: serverUID, avatarFile: avatarFile)
            {
                avatarPaths[avatarFile] = ts3URL.path
                continue
            }
            let dest = avatarDir.appendingPathComponent("avatar_\(cacheKey)")
            if FileManager.default.fileExists(atPath: dest.path) {
                avatarPaths[avatarFile] = dest.path
                continue
            }
            send([
                "op": "downloadFile",
                "channel": 0,
                "path": "/avatar_\(avatarFile)",
                "dest": dest.path,
                "kind": "avatar",
                "key": avatarFile,
            ])
        }
    }
    private func accept(_ event: [String: Any]) {
        switch event["type"] as? String {
        case "identity":
            if let value = event["value"] as? String, !SecureStore.save(value, account: "identity")
            {
                error = "身份未能保存到钥匙串，请允许轻语访问钥匙串后再连接。"
                disconnect()
            }
        case "connected":
            status = .connected
            statusDetail = "连接成功"
            updateAudio()
        case "reconnecting":
            status = .reconnecting
            statusDetail = "连接中断，正在尝试重连…"
            microphoneEnabled = false
            holding = false
            lastAudio = nil
            members = []
            channels = []
            speakingState.active = []
            speakerTimes = [:]
        case "disconnected":
            status = .offline
            statusDetail = "已断开连接"
            microphoneEnabled = false
            holding = false
            canSendAudio = false
            activeBookmark = nil
            members = []
            channels = []
            currentChannel = 0
            selectedChannel = nil
            selectedMemberID = nil
            appliedClientVolumes = [:]
            serverInfo = nil
            speakingState.active = []
            speakingState.ownActive = false
            speakerTimes = [:]
            serverBannerURL = ""
            serverBannerLink = ""
        case "snapshot":
            guard let data = try? JSONSerialization.data(withJSONObject: event),
                let s = try? JSONDecoder().decode(Snapshot.self, from: data)
            else { return }
            let changed = currentChannel != s.currentChannel
            serverName = s.server
            if let info = s.serverInfo {
                serverInfo = info
                if let uid = info.uid, !uid.isEmpty { serverUID = uid }
                if let banner = info.hostbannerGfxUrl, !banner.isEmpty {
                    serverBannerURL = banner
                }
                if let link = info.hostbannerUrl {
                    serverBannerLink = link
                }
            }
            ownID = s.own
            currentChannel = s.currentChannel
            channels = s.channels
            members = s.clients
            if changed {
                holding = false
                if microphoneEnabled {
                    microphoneEnabled = false
                    updateAudio()
                }
            }
            if selectedChannel == nil || followJoinedChannel && changed
                || !channels.contains(where: { $0.id == selectedChannel })
            {
                selectedChannel = currentChannel
                followJoinedChannel = false
            }
            if !welcomed {
                welcomed = true
                if selectedMemberID == nil, ownID != 0,
                    members.contains(where: { $0.id == ownID })
                {
                    selectedMemberID = ownID
                }
                if !s.welcome.isEmpty {
                    messages.append(
                        ChatMessage(
                            sender: "服务器", text: s.welcome, channel: 0, scope: "system",
                            outgoing: false))
                }
            }
            requestMissingAvatars()
            applySavedUserVolumes()
        case "chat":
            guard let text = event["text"] as? String, let sender = event["sender"] as? String
            else { return }
            messages.append(
                ChatMessage(
                    sender: sender, text: text,
                    channel: (event["channel"] as? NSNumber)?.uint64Value ?? 0,
                    scope: event["scope"] as? String ?? "channel",
                    outgoing: event["outgoing"] as? Bool ?? false))
            if messages.count > 500 { messages.removeFirst(messages.count - 500) }
        case "log":
            if let text = event["text"] as? String {
                messages.append(
                    ChatMessage(
                        sender: "系统", text: text, channel: 0, scope: "log", outgoing: false))
                if messages.count > 500 { messages.removeFirst(messages.count - 500) }
            }
        case "sound":
            if let key = event["event"] as? String {
                soundPacks.play(key)
            }
        case "audioLevel":
            let nextDb = (event["db"] as? NSNumber)?.doubleValue ?? -50
            let nextVad = (event["vad"] as? NSNumber)?.doubleValue ?? 0
            let nextActive = event["active"] as? Bool ?? false
            if abs(nextDb - meter.db) >= 0.4 { meter.db = nextDb }
            if abs(nextVad - meter.vadProb) >= 0.04 { meter.vadProb = nextVad }
            if nextActive != meter.active { meter.active = nextActive }
            let ownSpeaking = microphoneRequested && canSendAudio && (talkMode != .vad || nextActive)
            if ownSpeaking != speakingState.ownActive { speakingState.ownActive = ownSpeaking }
        case "devices":
            inputDevices = event["inputs"] as? [String] ?? []
            outputDevices = event["outputs"] as? [String] ?? []
        case "fileReady":
            if event["kind"] as? String == "avatar",
                let key = event["key"] as? String,
                let path = event["path"] as? String
            {
                avatarPaths[key] = path
            }
        case "talkPermission": canSendAudio = event["allowed"] as? Bool ?? false
        case "speaking":
            if let id = (event["client"] as? NSNumber)?.uint16Value { speakerTimes[id] = Date() }
        case "status": statusDetail = event["message"] as? String ?? statusDetail
        case "audioError":
            audioWarning = event["message"] as? String
            if event["capture"] as? Bool == true {
                microphoneEnabled = false
                holding = false
                micTesting = false
                updateAudio()
            }
        case "audioDevice": outputDevice = event["name"] as? String ?? "系统默认输出设备"
        case "audioDeviceChanged":
            let kind = event["kind"] as? String ?? "output"
            audioWarning = nil
            refreshAudioDevices()
            if connected || micTesting {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard let self, self.connected || self.micTesting else { return }
                    self.send([
                        "op": "reopenAudio",
                        "kind": kind,
                        "captureDevice": self.captureDevice == "default" ? "" : self.captureDevice,
                        "playbackDevice": self.playbackDevice == "default" ? "" : self.playbackDevice,
                    ])
                }
            }
        case "error", "fatal":
            let raw = event["message"] as? String ?? "发生未知错误"
            if raw.contains("ParameterInvalidSize") {
                error = "服务器拒绝连接：参数长度不合法（常见原因：昵称少于 3 个字符或超过 30 个字符）。"
            } else {
                error = raw
            }
        default: break
        }
    }
}
