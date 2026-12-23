import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Centers a popup window cleanly over TSarm's main window, clamped within the active screen's visible frame.
@MainActor private func centerOverMainWindow(_ win: NSWindow) {
    let main = NSApp.windows.first { $0 !== win && $0.canBecomeMain && $0.isVisible }
    guard let main else {
        win.center()
        return
    }
    let mainFrame = main.frame
    let size = win.frame.size
    var x = mainFrame.midX - size.width / 2
    var y = mainFrame.midY - size.height / 2
    if let visible = main.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
        x = max(visible.minX + 12, min(x, visible.maxX - size.width - 12))
        y = max(visible.minY + 12, min(y, visible.maxY - size.height - 12))
    }
    win.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
}

@MainActor final class ConnectionWindowController: NSObject, NSWindowDelegate {
    static let shared = ConnectionWindowController()
    private var window: NSWindow?
    private weak var client: ClientModel?
    private var onClose: (() -> Void)?

    func show(
        client: ClientModel,
        bookmark: ServerBookmark?,
        isNew: Bool,
        onClose: @escaping () -> Void
    ) {
        self.client = client
        self.onClose = onClose
        let root = ConnectionSheet(
            bookmark: bookmark,
            isNew: isNew,
            onDismiss: { [weak self] in self?.close() }
        )
        .environmentObject(client)
        .preferredColorScheme(client.appearanceMode.colorScheme)

        if let window {
            window.title = isNew ? "添加服务器" : "连接服务器"
            window.appearance = client.appearanceMode.nsAppearance
            window.contentViewController = NSHostingController(rootView: root)
            window.setContentSize(NSSize(width: 420, height: 376))
            centerOverMainWindow(window)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingController(rootView: root)
        let win = NSWindow(contentViewController: hosting)
        win.title = isNew ? "添加服务器" : "连接服务器"
        win.styleMask = [.titled, .closable]
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        win.isOpaque = true
        win.backgroundColor = .windowBackgroundColor
        win.appearance = client.appearanceMode.nsAppearance
        win.setContentSize(NSSize(width: 420, height: 376))
        centerOverMainWindow(win)
        win.delegate = self
        self.window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func syncAppearance(_ appearance: NSAppearance?) {
        window?.appearance = appearance
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        let callback = onClose
        onClose = nil
        client?.showConnection = false
        callback?()
    }
}

struct ConnectionSheet: View {
    @EnvironmentObject var client: ClientModel
    let bookmark: ServerBookmark?
    let isNew: Bool
    var onDismiss: () -> Void = {}
    @State private var name = ""
    @State private var address = ""
    @State private var nickname = ""
    @State private var password = ""
    @State private var remember = false
    @State private var validation: String?
    @State private var loadToken = UUID()
    @FocusState private var addressFocused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Palette.accent.opacity(0.12))
                    Image(systemName: isNew ? "plus.circle.fill" : "network")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                }
                .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(isNew ? "添加服务器" : "连接服务器")
                        .font(.system(size: 15, weight: .semibold))
                    Text("默认关闭麦克风，端口留空自动使用 9987")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 0) {
                formRow("名称") {
                    TextField("收藏名称", text: $name)
                        .textFieldStyle(.plain)
                }
                Divider().padding(.leading, 76).opacity(0.5)
                formRow("地址") {
                    TextField("域名或 IP:9987", text: $address)
                        .textFieldStyle(.plain)
                        .focused($addressFocused)
                }
                Divider().padding(.leading, 76).opacity(0.5)
                formRow("昵称") {
                    TextField("进入服务器时显示", text: $nickname)
                        .textFieldStyle(.plain)
                }
                Divider().padding(.leading, 76).opacity(0.5)
                formRow("密码") {
                    SecureField("无密码可留空", text: $password)
                        .textFieldStyle(.plain)
                }
            }
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Palette.hairline, lineWidth: 0.75)
            )

            Toggle("记住服务器密码", isOn: $remember)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .toggleStyle(.checkbox)

            if let validation {
                Label(validation, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                Button("取消", role: .cancel) { onDismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("仅保存") { save(connect: false) }
                Button("连接") { save(connect: true) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(client.busy)
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 16)
        .padding(.bottom, 20)
        .frame(width: 420, height: 376)
        .background(Palette.canvas)
        .tint(Palette.accent)
        .preferredColorScheme(client.appearanceMode.colorScheme)
        .onAppear {
            name = bookmark?.name ?? ""
            address = bookmark?.address ?? ""
            nickname = bookmark?.nickname ?? "Guest"
            password = ""
            remember = false
            validation = nil
            let token = UUID()
            loadToken = token
            if let bookmarkID = bookmark?.id {
                Task.detached(priority: .userInitiated) {
                    let stored = SecureStore.read("password-\(bookmarkID)")
                    await MainActor.run {
                        guard loadToken == token, let stored else { return }
                        password = stored
                        remember = true
                    }
                }
            }
            DispatchQueue.main.async { addressFocused = true }
        }
    }

    private func formRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content)
        -> some View
    {
        HStack(spacing: 12) {
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)
            content()
                .font(.system(size: 13))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
    private func save(connect: Bool) {
        do {
            let item = try client.saveBookmark(
                id: isNew ? nil : bookmark?.id, name: name, address: address, nickname: nickname,
                password: password, rememberPassword: remember)
            if connect { client.connect(item, password: password) }
            onDismiss()
        } catch { validation = error.localizedDescription }
    }
}

@MainActor final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    private var window: NSWindow?
    private weak var client: ClientModel?

    func show(client: ClientModel) {
        self.client = client
        if let window {
            window.appearance = client.appearanceMode.nsAppearance
            if !window.isVisible {
                centerOverMainWindow(window)
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingController(rootView: SettingsView().environmentObject(client))
        let win = NSWindow(contentViewController: hosting)
        win.title = "设置"
        win.styleMask = [.titled, .closable, .miniaturizable]
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        win.isOpaque = true
        win.backgroundColor = .windowBackgroundColor
        win.appearance = client.appearanceMode.nsAppearance
        win.setContentSize(NSSize(width: 580, height: 610))
        centerOverMainWindow(win)
        win.delegate = self
        self.window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func syncAppearance(_ appearance: NSAppearance?) {
        window?.appearance = appearance
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        client?.stopMicTest()
        client?.showSettings = false
    }
}

struct SettingsView: View {
    @EnvironmentObject var client: ClientModel
    @State private var tab = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                NeutralSegmentedControl(
                    options: [(0, "语音与降噪"), (1, "语音包"), (2, "外观与横幅")],
                    selection: $tab
                )
                .frame(width: 320)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 12)

            Rectangle().fill(Palette.hairline).frame(height: 1)

            Group {
                switch tab {
                case 0:
                    AudioAndDspTab().environmentObject(client)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                case 1:
                    SoundPacksTab(soundPacks: client.soundPacks)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                default:
                    MediaDisplayTab().environmentObject(client)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.canvas)

            Rectangle().fill(Palette.hairline).frame(height: 1)

            HStack {
                Text(
                    "TSarm \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")"
                ).font(.system(size: 11)).foregroundStyle(.tertiary)
                Spacer()
                Button("完成") {
                    client.stopMicTest()
                    SettingsWindowController.shared.close()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.canvas)
        .tint(Palette.accent)
        .preferredColorScheme(client.appearanceMode.colorScheme)
        .onDisappear { client.stopMicTest() }
    }
}

private struct SettingsCard<Content: View>: View {
    let title: String
    var trailing: AnyView? = nil
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let trailing { trailing }
            }
            .padding(.horizontal, 4)
            VStack(spacing: 0) {
                content
            }
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Palette.hairline, lineWidth: 0.75)
            )
        }
    }
}

private struct AudioAndDspTab: View {
    @EnvironmentObject var client: ClientModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Card 1: Audio devices & playback volume
            SettingsCard(
                title: "音频设备",
                trailing: AnyView(
                    Button("刷新设备") { client.refreshAudioDevices() }
                        .buttonStyle(SubtleButtonStyle(compact: true))
                )
            ) {
                HStack(spacing: 12) {
                    Text("麦克风")
                        .font(.system(size: 13))
                        .frame(width: 56, alignment: .leading)
                    Picker("", selection: $client.captureDevice) {
                        Text("系统默认").tag("default")
                        ForEach(client.inputDevices, id: \.self) { dev in
                            Text(dev).tag(dev)
                        }
                    }
                    .labelsHidden()
                    .tint(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                Rectangle().fill(Palette.hairline).frame(height: 1).padding(.leading, 14)

                HStack(spacing: 12) {
                    Text("扬声器")
                        .font(.system(size: 13))
                        .frame(width: 56, alignment: .leading)
                    Picker("", selection: $client.playbackDevice) {
                        Text("系统默认").tag("default")
                        ForEach(client.outputDevices, id: \.self) { dev in
                            Text(dev).tag(dev)
                        }
                    }
                    .labelsHidden()
                    .tint(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button(client.testingSpeakers ? "播放中…" : "测试") { client.testSpeakers() }
                        .buttonStyle(SubtleButtonStyle(compact: true))
                        .disabled(client.testingSpeakers)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                Rectangle().fill(Palette.hairline).frame(height: 1).padding(.leading, 14)

                HStack(spacing: 12) {
                    Text("播放音量")
                        .font(.system(size: 13))
                        .frame(width: 56, alignment: .leading)
                    Slider(value: $client.volume, in: 0...1.5)
                    Text("\(Int(client.volume * 100))%")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }

            // Card 2: Activation & mic test
            SettingsCard(title: "触发方式") {
                VStack(spacing: 0) {
                    NeutralSegmentedControl(
                        options: TalkMode.allCases.map { ($0, $0.rawValue) },
                        selection: $client.talkMode
                    )
                    .onChange(of: client.talkMode) {
                        client.holding = false
                        client.updateAudio()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    Rectangle().fill(Palette.hairline).frame(height: 1).padding(.leading, 14)

                    if client.talkMode == .pushToTalk {
                        HStack(spacing: 12) {
                            Stepper(
                                "松开延迟：\(client.releaseDelayMs) ms",
                                value: $client.releaseDelayMs, in: 0...1500, step: 50
                            )
                            .font(.system(size: 12))
                            Spacer()
                            Toggle("配合语音激活 (VAD)", isOn: $client.addVadToPtt)
                                .font(.system(size: 12)).toggleStyle(.checkbox)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        Rectangle().fill(Palette.hairline).frame(height: 1).padding(.leading, 14)
                    } else if client.talkMode == .vad {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 12) {
                                Text("检测模式")
                                    .font(.system(size: 13))
                                    .frame(width: 56, alignment: .leading)
                                Picker("", selection: $client.vadAuto) {
                                    Text("自动检测人声").tag(true)
                                    Text("手动分贝阈值").tag(false)
                                }
                                .labelsHidden()
                                .tint(.primary)
                                .frame(maxWidth: 180, alignment: .leading)
                                Text(client.vadAuto ? "自动识别说话，无需手调阈值" : "\(Int(client.vadThreshold)) dB")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            if !client.vadAuto {
                                Slider(value: $client.vadThreshold, in: -45...35)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        Rectangle().fill(Palette.hairline).frame(height: 1).padding(.leading, 14)
                    }

                    MicLevelMeterView(
                        meter: client.meter,
                        vadAuto: client.vadAuto,
                        vadThreshold: client.vadThreshold,
                        testing: client.micTesting,
                        onToggleTest: client.toggleMicTest
                    )
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }

            if let warning = client.audioWarning, !warning.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.warning)
                    Text(warning)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        client.audioWarning = nil
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    Palette.warning.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }

            // Card 3: DSP / Noise suppression
            SettingsCard(title: "降噪与语音处理") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Toggle("消除背景噪音（RNNoise 神经网络降噪）", isOn: $client.noiseSuppression)
                            .font(.system(size: 13)).toggleStyle(.checkbox)
                        Spacer()
                        Text("\(Int(client.noiseSuppressionStrength * 100))%")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Text("弱").font(.system(size: 11)).foregroundStyle(.secondary)
                        Slider(value: $client.noiseSuppressionStrength, in: 0...1)
                            .disabled(!client.noiseSuppression)
                        Text("强").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                Rectangle().fill(Palette.hairline).frame(height: 1).padding(.leading, 14)

                HStack {
                    Toggle("打字声音抑制", isOn: $client.typingAttenuation)
                        .font(.system(size: 12)).toggleStyle(.checkbox)
                    Spacer()
                    Toggle("触控板按压抑制", isOn: $client.trackpadSuppression)
                        .font(.system(size: 12)).toggleStyle(.checkbox)
                    Spacer()
                    Toggle("回声消除", isOn: $client.echoCancellation)
                        .font(.system(size: 12)).toggleStyle(.checkbox)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                Rectangle().fill(Palette.hairline).frame(height: 1).padding(.leading, 14)

                HStack {
                    Toggle("说话时自动压低播放音量 (Ducking)", isOn: $client.echoReduction)
                        .font(.system(size: 12)).toggleStyle(.checkbox)
                    Spacer()
                    Stepper(
                        "\(Int(client.duckingDb)) dB",
                        value: $client.duckingDb, in: 0...25, step: 1
                    )
                    .font(.system(size: 11).monospacedDigit())
                    .disabled(!client.echoReduction)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
        }
    }
}

private struct MicLevelMeterView: View {
    @ObservedObject var meter: AudioMeterState
    let vadAuto: Bool
    let vadThreshold: Double
    let testing: Bool
    let onToggleTest: () -> Void

    var body: some View {
        let fraction = max(0, min(1, (meter.db + 50) / 100))
        HStack(spacing: 10) {
            Button(testing ? "停止测试" : "测试麦克风", action: onToggleTest)
                .buttonStyle(SubtleButtonStyle(compact: true))
                .frame(width: 78, alignment: .leading)
            Circle()
                .fill(meter.active ? Palette.speaking : Color.secondary.opacity(0.35))
                .frame(width: 8, height: 8)
            GeometryReader { geo in
                let thresholdFrac = max(0, min(1, (vadThreshold + 50) / 100))
                let fillWidth = max(testing ? 4 : 0, geo.size.width * fraction)
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                    if fillWidth > 0 {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(
                                meter.active
                                    ? Palette.speaking.opacity(0.85) : Palette.accent.opacity(0.75)
                            )
                            .frame(width: fillWidth, height: 12)
                    }
                    if !vadAuto {
                        Rectangle()
                            .fill(Palette.warning)
                            .frame(width: 2, height: 12)
                            .offset(x: geo.size.width * thresholdFrac - 1)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            .frame(height: 12)
            Text(String(format: "%.0f dB", meter.db))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
                .fixedSize(horizontal: true, vertical: false)
            if testing {
                Text("人声 \(Int(meter.vadProb * 100))%")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(meter.active ? Palette.speaking : .secondary)
                    .frame(width: 58, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct SoundPacksTab: View {
    @ObservedObject var soundPacks: SoundPackManager

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsCard(
                title: "语音包",
                trailing: AnyView(
                    HStack(spacing: 6) {
                        Button("刷新") { soundPacks.refreshPacks() }
                            .buttonStyle(SubtleButtonStyle(compact: true))
                        Button("打开目录") { soundPacks.openSoundPacksFolder() }
                            .buttonStyle(SubtleButtonStyle(compact: true))
                        Button("导入…", action: importSoundPack)
                            .buttonStyle(SubtleButtonStyle(compact: true))
                    }
                )
            ) {
                HStack {
                    Toggle("启用语音包音效", isOn: $soundPacks.enabled)
                        .font(.system(size: 13)).toggleStyle(.checkbox)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                Rectangle().fill(Palette.hairline).frame(height: 1).padding(.leading, 14)

                HStack(spacing: 12) {
                    Text("当前包")
                        .font(.system(size: 13))
                        .frame(width: 56, alignment: .leading)
                    if soundPacks.packs.isEmpty {
                        Text("未检测到语音包（请导入或安装 TS3 语音包）")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("", selection: $soundPacks.selectedPackID) {
                            ForEach(soundPacks.packs) { pack in
                                Text("\(pack.name)（\(pack.sourceLabel)）").tag(pack.id)
                            }
                        }
                        .labelsHidden()
                        .tint(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                Rectangle().fill(Palette.hairline).frame(height: 1).padding(.leading, 14)

                HStack(spacing: 12) {
                    Text("音量")
                        .font(.system(size: 13))
                        .frame(width: 56, alignment: .leading)
                    SoundPackVolumeSlider(soundPacks: soundPacks)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }

            if let err = soundPacks.lastError {
                Label(err, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.warning)
                    .padding(.horizontal, 4)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("事件音效（兼容 TS3 settings.ini / .wav）")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)

                List(SoundPackManager.catalog) { item in
                    SoundEventRow(
                        item: item,
                        soundPacks: soundPacks,
                        available: soundPacks.selectedPack?.events[item.id] != nil,
                        packEnabled: soundPacks.enabled
                    )
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 2, leading: 10, bottom: 2, trailing: 10))
                    .listRowSeparator(.hidden)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Palette.hairline, lineWidth: 0.75)
                )
            }
            .frame(maxHeight: .infinity)
        }
    }

    private func importSoundPack() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "导入"
        panel.message = "选择包含 settings.ini 的语音包文件夹，或 .ts3_soundpack / .zip 文件"
        if panel.runModal() == .OK, let url = panel.url {
            soundPacks.importPack(from: url)
        }
    }
}

private struct MediaDisplayTab: View {
    @EnvironmentObject var client: ClientModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsCard(title: "外观模式") {
                NeutralSegmentedControl(
                    options: AppearanceMode.allCases.map { ($0, $0.label) },
                    selection: $client.appearanceMode
                )
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }

            SettingsCard(title: "图片与动画 GIF") {
                HStack {
                    Toggle("显示右上角服务器横幅 / GIF 动图", isOn: $client.showBanner)
                        .font(.system(size: 13)).toggleStyle(.checkbox)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                Rectangle().fill(Palette.hairline).frame(height: 1).padding(.leading, 14)

                HStack {
                    Toggle("显示成员头像（自动读取 TS3 缓存或从服务器下载）", isOn: $client.showAvatars)
                        .font(.system(size: 13)).toggleStyle(.checkbox)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }

            SettingsCard(
                title: "自定义横幅",
                trailing: AnyView(
                    HStack(spacing: 6) {
                        if !client.customBannerPath.isEmpty {
                            Button("恢复默认", action: client.resetCustomBanner)
                                .buttonStyle(SubtleButtonStyle(compact: true))
                        }
                        Button("选择 GIF / 图片…", action: client.chooseCustomBanner)
                            .buttonStyle(SubtleButtonStyle(compact: true))
                    }
                )
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("选择本地 GIF 或图片后会固定显示在频道页顶部；恢复默认则使用服务器横幅。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !client.effectiveBannerSource.isEmpty {
                        InlineMediaBanner(
                            source: client.effectiveBannerSource,
                            linkURL: "",
                            onChooseCustom: client.chooseCustomBanner,
                            onResetDefault: client.resetCustomBanner,
                            hasCustom: !client.customBannerPath.isEmpty
                        )
                    }
                }
                .padding(14)
            }
        }
    }
}

private struct SoundPackVolumeSlider: View {
    @ObservedObject var soundPacks: SoundPackManager
    @State private var draftVolume: Double = 0.75

    var body: some View {
        HStack {
            Slider(value: $draftVolume, in: 0...1) { editing in
                if !editing { soundPacks.volume = draftVolume }
            }
            Text("\(Int(draftVolume * 100))%")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)
        }
        .onAppear { draftVolume = soundPacks.volume }
    }
}

private struct SoundEventRow: View {
    let item: SoundEventDescriptor
    @ObservedObject var soundPacks: SoundPackManager
    let available: Bool
    let packEnabled: Bool

    var body: some View {
        HStack {
            Toggle(
                item.title,
                isOn: Binding(
                    get: { soundPacks.isEventEnabled(item.id) },
                    set: { soundPacks.setEventEnabled(item.id, $0) }
                )
            )
            .font(.system(size: 12))
            .toggleStyle(.checkbox)
            .disabled(!packEnabled || !available)
            Spacer()
            Text(item.category).font(.system(size: 10)).foregroundStyle(.tertiary)
            Button {
                soundPacks.play(item.id, force: true)
            } label: {
                Image(systemName: "play.fill").font(.system(size: 9))
            }
            .buttonStyle(.borderless)
            .disabled(!available)
            .help(available ? "试听" : "当前语音包不包含此音效")
        }
        .padding(.vertical, 2)
    }
}
