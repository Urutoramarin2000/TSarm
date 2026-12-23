import AppKit
import SwiftUI

@main struct QuietSpeakApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var client = ClientModel()
    @FocusedValue(\.channelSidebarVisibility) private var channelSidebarVisibility
    var body: some Scene {
        WindowGroup("TSarm") {
            MainView().environmentObject(client)
                .frame(minWidth: 780, minHeight: 540)
                .tint(Palette.accent)
                .preferredColorScheme(client.appearanceMode.colorScheme)
                .onAppear {
                    delegate.client = client
                    client.applyAppearance()
                }
        }
        .defaultSize(width: 1060, height: 680)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .sidebar) {
                if let visibility = channelSidebarVisibility {
                    Toggle("显示频道列表", isOn: visibility)
                        .keyboardShortcut("2", modifiers: [.command, .shift])
                }
            }
            CommandGroup(after: .toolbar) {
                Picker("外观模式", selection: $client.appearanceMode) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("连接服务器…") { client.showConnection = true }.keyboardShortcut("k")
            }
            CommandMenu("语音") {
                Button(client.microphoneEnabled ? "关闭麦克风" : "开启麦克风") { client.toggleMicrophone() }
                    .keyboardShortcut("m", modifiers: [.command, .shift]).disabled(
                        !client.connected)
                Button(client.deafened ? "恢复耳机" : "耳机静音") { client.toggleDeafen() }
                    .keyboardShortcut("d", modifiers: [.command, .shift]).disabled(
                        !client.connected)
                Divider()
                Button("断开连接") { client.disconnect() }.disabled(!client.busy)
            }
            CommandGroup(replacing: .appSettings) {
                Button("设置…") { client.showSettings = true }.keyboardShortcut(",")
            }
        }
        MenuBarExtra {
            Text(client.connected ? client.serverName : "TSarm · 未连接")
            if let channel = client.joined { Text(channel.name) }
            Divider()
            Button(client.microphoneEnabled ? "关闭麦克风" : "开启麦克风") { client.toggleMicrophone() }
                .disabled(!client.connected)
            Button(client.deafened ? "恢复耳机" : "耳机静音") { client.toggleDeafen() }.disabled(
                !client.connected)
            Button("显示 TSarm") {
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
            }
            Button("设置…") {
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
                client.showSettings = true
            }
            Button("断开连接") { client.disconnect() }.disabled(!client.busy)
            Divider()
            Button("退出 TSarm") { NSApp.terminate(nil) }
        } label: {
            Image(nsImage: QuietSpeakIcon.template)
                .renderingMode(.template)
                .accessibilityLabel(client.transmitting ? "TSarm，正在说话" : "TSarm")
        }
    }
}
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var client: ClientModel?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { client?.shutdown() }
}

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    var icon: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

enum Palette {
    // Crisp Apple-native accent (matches Apple Music dark mode vibrant blue & light clarity).
    static let accent = Color(
        nsColor: NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
                return NSColor(srgbRed: 0.039, green: 0.518, blue: 1.0, alpha: 1) // #0A84FF
            }
            return NSColor(srgbRed: 0.0, green: 0.478, blue: 1.0, alpha: 1) // #007AFF
        })
    static let brand = accent
    // Refined semantic colors.
    static let speaking = Color(
        nsColor: NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
                return NSColor(srgbRed: 0.188, green: 0.820, blue: 0.345, alpha: 1) // #30D158
            }
            return NSColor(srgbRed: 0.102, green: 0.659, blue: 0.290, alpha: 1) // #1AA84A
        })
    static let warning = Color(
        nsColor: NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
                return NSColor(srgbRed: 1.0, green: 0.624, blue: 0.039, alpha: 1) // #FF9F0A
            }
            return NSColor(srgbRed: 0.890, green: 0.490, blue: 0.0, alpha: 1) // #E37D00
        })
    // Apple Music-matched neutral canvas (pure white light / warm velvety graphite #1F1F1F dark).
    static let canvas = Color(
        nsColor: NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
                return NSColor(srgbRed: 0.122, green: 0.122, blue: 0.122, alpha: 1) // #1F1F1F
            }
            return NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1) // #FFFFFF
        })
    // Seamless unified surface matching main canvas (light #FFFFFF / dark #1F1F1F) for one-piece look.
    static let sidebar = canvas
    // Secondary surface for cards, composer pill & form groups.
    static let surface = Color(
        nsColor: NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
                return NSColor(srgbRed: 0.173, green: 0.173, blue: 0.173, alpha: 1) // #2C2C2C
            }
            return NSColor(srgbRed: 0.957, green: 0.957, blue: 0.965, alpha: 1) // #F4F4F6
        })
    static let input = Color(
        nsColor: NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
                return NSColor(srgbRed: 0.176, green: 0.176, blue: 0.180, alpha: 1) // #2D2D2E
            }
            return NSColor(srgbRed: 0.961, green: 0.961, blue: 0.969, alpha: 1) // #F5F5F7
        })
    static let hairline = Color(
        nsColor: NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
                return NSColor(white: 1.0, alpha: 0.08)
            }
            return NSColor(white: 0.0, alpha: 0.08)
        })
    static let selection = Color(
        nsColor: NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
                return NSColor(white: 1.0, alpha: 0.11)
            }
            return NSColor(white: 0.0, alpha: 0.065)
        })
}
