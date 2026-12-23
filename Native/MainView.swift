import AppKit
import SwiftUI

private func friendlyCodecLabel(_ raw: String) -> String {
    switch raw {
    case "OpusMusic": "高质量音乐"
    case "OpusVoice": "语音"
    default: raw
    }
}

struct MainView: View {
    @EnvironmentObject private var client: ClientModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var editing: ServerBookmark?
    @State private var adding = false
    @State private var lockedChannel: Channel?
    @State private var channelPassword = ""
    @AppStorage("nativeServerSidebarVisible") private var showServers = true
    @AppStorage("nativeChannelSidebarVisible") private var showChannels = true
    @State private var chatDraft = ""

    var body: some View {
        workspaceShell
            .focusedSceneValue(\.channelSidebarVisibility, $showChannels)
            .onChange(of: client.showConnection) { _, show in
                if show {
                    ConnectionWindowController.shared.show(
                        client: client,
                        bookmark: client.selectedServer,
                        isNew: false
                    ) {
                        client.showConnection = false
                    }
                }
            }
            .onChange(of: adding) { _, show in
                if show {
                    ConnectionWindowController.shared.show(
                        client: client,
                        bookmark: nil,
                        isNew: true
                    ) {
                        adding = false
                    }
                }
            }
            .onChange(of: editing) { _, item in
                if let item {
                    ConnectionWindowController.shared.show(
                        client: client,
                        bookmark: item,
                        isNew: false
                    ) {
                        editing = nil
                    }
                }
            }
            .onChange(of: client.showSettings) { _, show in
                if show {
                    SettingsWindowController.shared.show(client: client)
                }
            }
            .alert(
                "无法完成操作",
                isPresented: Binding(
                    get: { client.error != nil }, set: { if !$0 { client.error = nil } })
            ) {
                Button("好", role: .cancel) { client.error = nil }
            } message: {
                Text(client.error ?? "")
            }
            .alert(
                "频道密码",
                isPresented: Binding(
                    get: { lockedChannel != nil },
                    set: {
                        if !$0 {
                            lockedChannel = nil
                            channelPassword = ""
                        }
                    })
            ) {
                SecureField("请输入频道密码", text: $channelPassword)
                Button("加入") {
                    client.joinSelected(password: channelPassword)
                    lockedChannel = nil
                    channelPassword = ""
                }
                Button("取消", role: .cancel) {
                    lockedChannel = nil
                    channelPassword = ""
                }
            } message: {
                Text("加入 \(lockedChannel?.name ?? "")")
            }
    }

    // Apple Music-inspired fixed-frame shell: toggling the server sidebar never enlarges the window.
    private var workspaceShell: some View {
        HStack(spacing: 0) {
            if showServers {
                servers
                    .frame(width: 204)
                    .transition(.move(edge: .leading).combined(with: .opacity))
                Rectangle()
                    .fill(Palette.hairline)
                    .frame(width: 1)
            }
            Group {
                if showChannels {
                    HSplitView {
                        channelTree.frame(minWidth: 200, idealWidth: 245, maxWidth: 360)
                        rightWorkspace.frame(minWidth: 300, maxWidth: .infinity)
                    }
                } else {
                    rightWorkspace.frame(minWidth: 300, maxWidth: .infinity)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.canvas)
            // Apple Music-inspired centered Liquid Glass capsule floating over crisp canvas;
            // scrollable lists carry matching bottom clearance so controls never collide behind glass.
            .overlay(alignment: .bottom) {
                voiceBar
                    .padding(.horizontal, 18)
                    .padding(.bottom, 14)
            }
        }
        .frame(minWidth: 780, minHeight: 540)
        .background(Palette.canvas)
        .animation(.easeOut(duration: 0.18), value: showServers)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .navigationTitle(client.connected ? client.serverName : "TSarm")
        .navigationSubtitle(
            client.connected ? "\(client.channels.count) 个频道 · \(client.members.count) 位成员" : ""
        )
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        showServers.toggle()
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                }
                .help(showServers ? "隐藏服务器栏" : "显示服务器栏")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if let channel = client.selected, client.connected,
                    channel.id != client.currentChannel
                {
                    Button("加入频道", systemImage: "arrow.right.circle") { join(channel) }
                        .help("加入选中的频道")
                }
                Button {
                    client.appearanceMode = colorScheme == .dark ? .light : .dark
                } label: {
                    Image(systemName: colorScheme == .dark ? "sun.max.fill" : "moon.fill")
                }
                .help(colorScheme == .dark ? "切换为浅色模式" : "切换为深色模式")
                .accessibilityLabel(colorScheme == .dark ? "切换为浅色模式" : "切换为深色模式")
                Button(
                    client.busy ? "断开" : "连接",
                    systemImage: client.busy ? "xmark.circle" : "network"
                ) {
                    if client.busy { client.disconnect() } else { client.showConnection = true }
                }
                .labelStyle(.titleAndIcon).font(.system(size: 13, weight: .medium))
                .help(client.busy ? "断开连接" : "连接服务器 ⌘K")
                Button("设置", systemImage: "gearshape") {
                    client.showSettings = true
                }
                .labelStyle(.titleAndIcon).font(.system(size: 13, weight: .medium))
                .help("设置（降噪 / 语音包 / 外观）⌘,")
            }
        }
    }

    private var servers: some View {
        VStack(spacing: 0) {
            Text("服务器")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 6)

            List(client.bookmarks) { item in
                let isSelected = client.selectedBookmark == item.id
                HStack(spacing: 10) {
                    Image(systemName: "server.rack")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Palette.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(client.activeBookmark == item.id ? client.status.label : item.address)
                            .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if client.activeBookmark == item.id, client.connected {
                        Circle().fill(Palette.speaking).frame(width: 7, height: 7)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    isSelected ? Palette.selection : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .contentShape(Rectangle())
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 1, leading: 8, bottom: 1, trailing: 8))
                .listRowSeparator(.hidden)
                .onTapGesture {
                    client.selectedBookmark = item.id
                }
                .simultaneousGesture(
                    TapGesture(count: 2).onEnded {
                        if !client.busy {
                            client.selectedBookmark = item.id
                            client.showConnection = true
                        }
                    }
                )
                .contextMenu {
                    Button("连接…") {
                        client.selectedBookmark = item.id
                        client.showConnection = true
                    }.disabled(client.busy)
                    Button("编辑…") { editing = item }
                    Button("移除收藏", role: .destructive) { client.removeBookmark(item) }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)

            Divider().opacity(0.45)
            Button("添加服务器", systemImage: "plus") { adding = true }
                .font(.system(size: 13))
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
        }
        .background(SidebarMaterialView())
    }

    private var channelTree: some View {
        VStack(spacing: 0) {
            if client.connected {
                HStack(spacing: 8) {
                    Image(systemName: "server.rack").font(.system(size: 13))
                        .foregroundStyle(Palette.brand)
                    Text(client.serverName).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Spacer()
                    Text("\(client.members.count)").font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                Rectangle().fill(Palette.hairline).frame(height: 1)
            }
            Spacer().frame(height: 8)
            List(client.treeItems) { item in
                switch item {
                case .channel(let ch, let depth):
                    channelTreeRow(ch, depth: depth)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                        .listRowSeparator(.hidden)
                case .member(let member, let depth):
                    memberTreeRow(member, depth: depth)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                        .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear.frame(height: 78)
            }
            .overlay {
                if client.channels.isEmpty {
                    VStack(spacing: 10) {
                        if client.busy { ProgressView().controlSize(.small) }
                        Text(client.busy ? "正在加载…" : "暂无频道")
                            .font(.system(size: 13)).foregroundStyle(.tertiary)
                    }.allowsHitTesting(false)
                }
            }
        }
        .background(Palette.canvas)
    }

    private func channelTreeRow(_ channel: Channel, depth: Int) -> some View {
        let joined = client.currentChannel == channel.id
        let isSelected = client.selectedMemberID == nil && client.selectedChannel == channel.id
        let count = client.channelMemberCounts[channel.id] ?? 0
        return HStack(spacing: 6) {
            Image(systemName: joined ? "waveform" : "bubble.left.fill")
                .font(.system(size: 11))
                .foregroundStyle(
                    joined
                        ? Palette.accent
                        : (channel.locked
                            ? Palette.warning
                            : (isSelected ? Palette.accent : Palette.accent.opacity(0.6)))
                )
            Text(channel.name)
                .font(.system(size: 13, weight: joined || isSelected ? .semibold : .regular))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if channel.locked {
                Image(systemName: "lock.fill").font(.system(size: 11))
                    .foregroundStyle(Palette.warning.opacity(0.9))
            }
            if count > 0 {
                Text("\(count)").font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, CGFloat(min(depth, 4)) * 14 + 8)
        .padding(.trailing, 8)
        .padding(.vertical, 5)
        .background(
            isSelected
                ? Palette.selection
                : (joined ? Palette.accent.opacity(0.10) : Color.clear),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            client.selectedMemberID = nil
            client.selectedChannel = channel.id
        }
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                client.selectedMemberID = nil
                client.selectedChannel = channel.id
                join(channel)
            }
        )
        .contextMenu {
            Button("加入频道") {
                client.selectedMemberID = nil
                client.selectedChannel = channel.id
                join(channel)
            }.disabled(!client.connected || joined)
            Button("复制频道名称") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(channel.name, forType: .string)
            }
        }
    }

    private func memberTreeRow(_ member: Member, depth: Int) -> some View {
        let isOwn = member.id == client.ownID
        let isSelected = client.selectedMemberID == member.id
        let localVol = client.userVolume(for: member)
        return MemberTreeRowView(
            member: member,
            isOwn: isOwn,
            isSelected: isSelected,
            depth: depth,
            localVolume: localVol,
            avatarPath: client.showAvatars
                ? member.avatarFile.flatMap { client.avatarPaths[$0] } : nil,
            speakingState: client.speakingState,
            ownTransmitting: isOwn && client.transmitting
        )
        .contentShape(Rectangle())
        .onTapGesture {
            client.selectedMemberID = member.id
            client.selectedChannel = member.channel
        }
        .contextMenu {
            if !isOwn {
                Button(localVol <= 0.01 ? "取消本地静音" : "本地静音") {
                    client.toggleUserLocalMute(for: member)
                }
                Menu("调整音量（\(Int(localVol * 100))%）") {
                    ForEach([0.0, 0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { level in
                        Button(level == 0 ? "静音 (0%)" : "\(Int(level * 100))%") {
                            client.setUserVolume(for: member, level)
                        }
                    }
                }
                Divider()
                Button("戳一下 (Poke)") { client.sendPoke(to: member.id) }
            }
            Button("复制昵称") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(member.name, forType: .string)
            }
        }
    }

    private func join(_ channel: Channel) {
        if channel.id == client.currentChannel { return }
        if channel.locked { lockedChannel = channel } else { client.joinSelected() }
    }

    // Open-surface voice-first workspace: Banner GIF + borderless Info area + crisp divider + compact chat strip.
    private var rightWorkspace: some View {
        VSplitView {
            VStack(alignment: .leading, spacing: 14) {
                if client.showBanner {
                    bannerCard
                }
                infoSection
                    .padding(.horizontal, 4)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 220, maxHeight: .infinity)
            .background(Palette.canvas)

            CompactChatPane(draft: $chatDraft)
                .environmentObject(client)
                .padding(.bottom, 74)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 210, idealHeight: 270, maxHeight: 440)
                .background(Palette.canvas)
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.canvas)
    }

    @ViewBuilder private var bannerCard: some View {
        if !client.effectiveBannerSource.isEmpty {
            InlineMediaBanner(
                source: client.effectiveBannerSource,
                linkURL: client.serverBannerLink,
                onChooseCustom: client.chooseCustomBanner,
                onResetDefault: client.resetCustomBanner,
                hasCustom: !client.customBannerPath.isEmpty
            )
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Palette.surface)
                VStack(spacing: 8) {
                    Image(nsImage: QuietSpeakIcon.homepage).renderingMode(.template)
                        .frame(width: 40, height: 40)
                        .foregroundStyle(Palette.brand.opacity(0.8))
                    Text(client.connected ? client.serverName : "TSarm")
                        .font(.system(size: 15, weight: .semibold))
                    Button("选择 GIF / 图片横幅…") { client.chooseCustomBanner() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.brand)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 170)
        }
    }

    @ViewBuilder private var infoSection: some View {
        Group {
            if !client.connected {
                VStack(spacing: 10) {
                    Text(client.busy ? client.statusDetail : "选择一个服务器开始语音频道")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if client.busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("连接服务器…") { client.showConnection = true }
                            .buttonStyle(.borderedProminent).controlSize(.regular)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            } else if let member = client.selectedMember {
                MemberDetailSection(member: member)
                    .environmentObject(client)
            } else if let channel = client.selected {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(channel.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                        Spacer()
                        if channel.id != client.currentChannel {
                            Button("加入频道") { join(channel) }
                                .controlSize(.small)
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    if let topic = channel.topic, !topic.isEmpty,
                        topic.trimmingCharacters(in: .whitespacesAndNewlines) != channel.name
                    {
                        Text(topic).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(3)
                    }
                    HStack(spacing: 14) {
                        Text("\(client.channelMemberCounts[channel.id] ?? 0) 人在线")
                        Text(friendlyCodecLabel(channel.codec))
                        if channel.locked {
                            Label("需要密码", systemImage: "lock.fill").foregroundStyle(Palette.warning)
                        }
                    }
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
            }
        }
        .frame(minHeight: 88, alignment: .topLeading)
    }

    private var voiceBar: some View {
        VStack(spacing: 6) {
            if let warning = client.audioWarning {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(Palette.warning)
                    Text(warning).font(.system(size: 11)).foregroundStyle(.secondary)
                    Button {
                        client.audioWarning = nil
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 10))
                    }.buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Palette.warning.opacity(0.12), in: Capsule())
            }
            ViewThatFits(in: .horizontal) {
                voiceControls(compact: false)
                voiceControls(compact: true)
            }
            .modifier(VoicePanelMaterial())
        }
    }

    private func voiceControls(compact: Bool) -> some View {
        let ownMember = client.members.first(where: { $0.id == client.ownID })
        let ownAvatar =
            client.showAvatars ? ownMember?.avatarFile.flatMap { client.avatarPaths[$0] } : nil
        return HStack(spacing: compact ? 8 : 12) {
            if !compact {
                if let ownAvatar {
                    StaticAvatarView(source: ownAvatar, size: 28, speaking: client.transmitting)
                } else {
                    ZStack {
                        Circle().fill(Palette.accent.opacity(0.12))
                        Image(systemName: "person.fill").font(.system(size: 12))
                            .foregroundStyle(Palette.accent)
                    }
                    .frame(width: 28, height: 28)
                }
            }
            Text(ownMember?.name ?? client.selectedServer?.nickname ?? "你")
                .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                .frame(minWidth: 44, maxWidth: compact ? 80 : 120, alignment: .leading)
            Divider().frame(height: 20).opacity(0.35)
            HStack(spacing: compact ? 2 : 4) {
                voiceButton(
                    client.microphoneEnabled ? "mic.fill" : "mic.slash.fill",
                    label: client.microphoneEnabled ? "关闭麦克风" : "开启麦克风",
                    tint: !client.connected
                        ? Color.primary.opacity(0.30)
                        : (client.microphoneEnabled ? Palette.speaking : Color.primary.opacity(0.55))
                ) { client.toggleMicrophone() }
                voiceButton(
                    client.deafened ? "speaker.slash.fill" : "headphones",
                    label: client.deafened ? "恢复耳机" : "耳机静音",
                    tint: !client.connected
                        ? Color.primary.opacity(0.30)
                        : (client.deafened ? Palette.warning : Palette.speaking)
                ) { client.toggleDeafen() }
                if !compact {
                    Button {
                        client.noiseSuppression.toggle()
                    } label: {
                        Image(systemName: client.noiseSuppression ? "waveform" : "waveform.slash")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(
                                client.noiseSuppression
                                    ? Palette.speaking : Color.primary.opacity(0.45)
                            )
                            .frame(width: 30, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(
                        client.noiseSuppression
                            ? "关闭 RNNoise 降噪（当前强度 \(Int(client.noiseSuppressionStrength * 100))%）"
                            : "开启 RNNoise 降噪"
                    )
                    .accessibilityLabel(client.noiseSuppression ? "关闭降噪" : "开启降噪")
                }
                Button {
                    client.showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 15))
                        .foregroundStyle(Color.primary.opacity(0.68))
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("打开设置（降噪 / 语音包 / 外观）⌘,")
                .accessibilityLabel("设置")
            }
            Divider().frame(height: 20).opacity(0.35)
            Picker("说话方式", selection: $client.talkMode) {
                ForEach(TalkMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .tint(.primary)
            .foregroundStyle(.primary)
            .frame(width: compact ? 92 : 102)
            .disabled(!client.connected)
            .onChange(of: client.talkMode) {
                client.holding = false
                client.updateAudio()
            }
            if client.talkMode == .pushToTalk {
                HoldToTalk(
                    enabled: client.connected && client.microphoneEnabled && !client.deafened,
                    active: client.transmitting, onHold: client.setHolding
                )
                .frame(width: compact ? 104 : 124, height: 28)
                .help("按住按钮或 ⌥ Option 说话；键盘快捷键仅在 TSarm 位于前台时生效")
            } else {
                HStack(spacing: 4) {
                    Circle()
                        .fill(
                            client.transmitting
                                ? Palette.speaking
                                : (client.microphoneRequested ? Palette.accent.opacity(0.7) : Color.secondary.opacity(0.35))
                        )
                        .frame(width: 6, height: 6)
                    Text(
                        client.microphoneRequested
                            ? (client.canSendAudio
                                ? (client.talkMode == .vad ? "待命" : "开麦") : "等待权限")
                            : "未开麦"
                    )
                    .font(.system(size: 11, weight: .medium)).lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(
                        client.transmitting ? Palette.speaking : .secondary
                    )
                }
                .padding(.trailing, 4)
            }
        }
        .padding(.horizontal, compact ? 12 : 16)
        .frame(height: 48)
    }

    private func voiceButton(
        _ icon: String, label: String, tint: Color, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 16))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!client.connected).help(label).accessibilityLabel(label)
    }
}

/// Channel tree member row observing only the isolated SpeakingState.
private struct MemberTreeRowView: View {
    let member: Member
    let isOwn: Bool
    let isSelected: Bool
    let depth: Int
    let localVolume: Double
    let avatarPath: String?
    @ObservedObject var speakingState: SpeakingState
    let ownTransmitting: Bool

    private var speaking: Bool {
        speakingState.active.contains(member.id) || (isOwn && speakingState.ownActive) || ownTransmitting
    }

    var body: some View {
        HStack(spacing: 6) {
            if let avatarPath {
                StaticAvatarView(source: avatarPath, size: 18, speaking: speaking)
            } else {
                Circle()
                    .fill(
                        speaking
                            ? Palette.speaking
                            : (isSelected ? Palette.accent : Palette.accent.opacity(0.55))
                    )
                    .frame(width: 8, height: 8)
                    .frame(width: 18, height: 18)
            }
            Text(member.name + (isOwn ? "（你）" : ""))
                .font(.system(size: 13, weight: speaking || isSelected ? .semibold : .regular))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if !isOwn && localVolume <= 0.01 {
                Image(systemName: "speaker.slash.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.warning)
                    .help("已本地静音")
            } else if !isOwn && abs(localVolume - 1.0) >= 0.02 {
                Text("\(Int(localVolume * 100))%")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if member.away == true {
                Image(systemName: "moon.zzz.fill").font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else if member.deafened {
                Image(systemName: "speaker.slash.fill").font(.system(size: 11))
                    .foregroundStyle(Palette.warning.opacity(0.9))
            } else if member.muted {
                Image(systemName: "mic.slash.fill").font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, CGFloat(min(depth, 5)) * 14 + 8)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
        .background(
            speaking
                ? Palette.speaking.opacity(isSelected ? 0.18 : 0.11)
                : (isSelected ? Palette.selection : Color.clear),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
    }
}

/// Fixed-height selected member info section with avatar and inline volume control.
/// Selecting yourself adjusts master playback volume; selecting others adjusts their local volume.
private struct MemberDetailSection: View {
    @EnvironmentObject var client: ClientModel
    let member: Member
    @State private var draftVolume: Double = 1.0

    private var isOwn: Bool { member.id == client.ownID }
    private var avatarPath: String? {
        client.showAvatars ? member.avatarFile.flatMap { client.avatarPaths[$0] } : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if let avatarPath {
                    StaticAvatarView(source: avatarPath, size: 48, speaking: false)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Palette.accent.opacity(0.12))
                        Text(String(member.name.prefix(1)))
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Palette.brand)
                    }
                    .frame(width: 48, height: 48)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(member.name + (isOwn ? "（你）" : ""))
                        .font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    statusText(
                        member.away == true
                            ? "离开"
                            : member.deafened
                                ? "耳机静音" : member.muted ? "麦克风静音" : "在线",
                        color: member.away == true || member.deafened || member.muted
                            ? Palette.warning : Palette.speaking
                    )
                }
                Spacer()
                if !isOwn {
                    Button("戳一下") { client.sendPoke(to: member.id) }
                        .buttonStyle(SubtleButtonStyle(compact: true))
                }
            }
            .frame(height: 48)

            HStack(spacing: 10) {
                Button {
                    if isOwn {
                        client.toggleDeafen()
                    } else {
                        client.toggleUserLocalMute(for: member)
                        draftVolume = client.userVolume(for: member)
                    }
                } label: {
                    let mutedIcon = isOwn ? client.deafened : draftVolume <= 0.01
                    Image(systemName: mutedIcon ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(mutedIcon ? Palette.warning : Palette.brand)
                        .frame(width: 22)
                }
                .buttonStyle(.borderless)
                .help(
                    isOwn
                        ? (client.deafened ? "恢复耳机" : "耳机静音")
                        : (draftVolume <= 0.01 ? "取消本地静音" : "本地静音此人")
                )

                Text(isOwn ? "播放音量" : "本地音量")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 56, alignment: .leading)
                if isOwn {
                    Slider(value: $client.volume, in: 0...1.5)
                    Text("\(Int(client.volume * 100))%")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                    Button("重置") {
                        client.volume = 1.0
                    }
                    .buttonStyle(SubtleButtonStyle(compact: true))
                    .disabled(abs(client.volume - 1.0) < 0.01)
                } else {
                    Slider(value: $draftVolume, in: 0...2.0) { _ in
                        client.setUserVolume(for: member, draftVolume)
                    }
                    .onChange(of: draftVolume) { _, newValue in
                        client.setUserVolume(for: member, newValue)
                    }
                    Text("\(Int(draftVolume * 100))%")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                    Button("重置") {
                        draftVolume = 1.0
                        client.setUserVolume(for: member, 1.0)
                    }
                    .buttonStyle(SubtleButtonStyle(compact: true))
                    .disabled(abs(draftVolume - 1.0) < 0.01)
                }
            }
            .frame(height: 24)
        }
        .padding(.vertical, 4)
        .onAppear { draftVolume = client.userVolume(for: member) }
        .onChange(of: member.id) { _, _ in draftVolume = client.userVolume(for: member) }
        .onChange(of: client.userVolume(for: member)) { _, newValue in
            if abs(newValue - draftVolume) > 0.02 { draftVolume = newValue }
        }
    }

    private func statusText(_ text: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

/// Compact text-only chat & event log strip backed by native AppKit List.
struct CompactChatPane: View {
    @EnvironmentObject var client: ClientModel
    @Binding var draft: String
    @State private var showLogs = false

    private var filteredMessages: [ChatMessage] {
        if showLogs {
            return client.messages.filter { $0.scope == "log" || $0.scope == "system" }
        }
        return client.visibleMessages.filter { $0.scope != "log" }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                NeutralSegmentedControl(
                    options: [(false, "消息"), (true, "日志")],
                    selection: $showLogs
                )
                .frame(width: 112)
                Spacer()
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            Divider().opacity(0.6)

            ScrollViewReader { proxy in
                List(filteredMessages) { message in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(message.timeText)
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.tertiary)
                        if message.scope != "log" && message.scope != "system" {
                            Text("\(message.sender):")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(
                                    message.scope == "poke" ? Palette.warning : Palette.brand)
                        }
                        Text(message.text)
                            .font(.system(size: 13))
                            .foregroundStyle(
                                message.scope == "log" || message.scope == "system"
                                    ? .secondary : .primary
                            )
                            .textSelection(.enabled)
                        Spacer(minLength: 0)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 2, leading: 14, bottom: 2, trailing: 14))
                    .listRowSeparator(.hidden)
                    .id(message.id)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .overlay {
                    if filteredMessages.isEmpty {
                        Text(showLogs ? "暂无系统日志" : "暂无消息")
                            .font(.system(size: 13))
                            .foregroundStyle(.tertiary)
                            .allowsHitTesting(false)
                    }
                }
                .onChange(of: filteredMessages.last?.id) { _, lastID in
                    if let lastID {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }

            if !showLogs {
                HStack(spacing: 8) {
                    TextField(
                        client.canChat ? "发送文字消息…" : "加入频道后发送消息",
                        text: $draft
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .disabled(!client.canChat)
                    .onSubmit(send)
                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 19))
                            .foregroundStyle(
                                client.canChat
                                    && !draft.trimmingCharacters(in: .whitespacesAndNewlines)
                                        .isEmpty
                                    ? Palette.accent : Color.secondary.opacity(0.35)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(
                        !client.canChat
                            || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || draft.utf8.count > 1024
                    )
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Palette.input, in: Capsule())
                .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 0.75))
                .padding(.horizontal, 14)
                .padding(.top, 6)
                .padding(.bottom, 8)
            }
        }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 1024, client.canChat else { return }
        client.sendChat(text)
        draft = ""
    }
}

// A true mouse-down/mouse-up control avoids toggling a microphone on a normal click.
struct HoldToTalk: NSViewRepresentable {
    let enabled: Bool
    let active: Bool
    let onHold: (Bool) -> Void
    func makeNSView(context: Context) -> HoldButton {
        let b = HoldButton()
        b.bezelStyle = .rounded
        b.onHold = onHold
        return b
    }
    func updateNSView(_ view: HoldButton, context: Context) {
        view.isEnabled = enabled
        view.title = active ? "正在说话…" : "按住说话  ⌥"
        view.onHold = onHold
        view.contentTintColor = active ? .systemGreen : .secondaryLabelColor
    }
    @MainActor final class HoldButton: NSButton {
        var onHold: ((Bool) -> Void)?
        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { return }
            highlight(true)
            onHold?(true)
            while let next = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
                if next.type == .leftMouseUp { break }
                let inside = bounds.contains(convert(next.locationInWindow, from: nil))
                onHold?(inside)
            }
            highlight(false)
            onHold?(false)
        }
    }
}
