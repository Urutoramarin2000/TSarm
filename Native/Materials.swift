import AppKit
import SwiftUI

/// Clean adaptive sidebar surface matching Apple Music (zero muddy wallpaper bleed).
struct SidebarMaterialView: View {
    var body: some View {
        Palette.sidebar
    }
}

struct VoicePanelMaterial: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder func body(content: Content) -> some View {
        let shape = Capsule()
        let isDark = colorScheme == .dark
        let rim = LinearGradient(
            colors: isDark
                ? [Color.white.opacity(0.22), Color.white.opacity(0.06)]
                : [Color.white.opacity(0.95), Color.black.opacity(0.09)],
            startPoint: .top,
            endPoint: .bottom
        )
        #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                content
                    .glassEffect(.regular.interactive(), in: shape)
                    .overlay(shape.strokeBorder(rim, lineWidth: 0.5))
                    .shadow(
                        color: Color.black.opacity(isDark ? 0.42 : 0.12),
                        radius: isDark ? 18 : 14,
                        x: 0,
                        y: isDark ? 8 : 5
                    )
            } else {
                content
                    .background(.regularMaterial, in: shape)
                    .overlay(shape.strokeBorder(rim, lineWidth: 0.5))
                    .shadow(
                        color: Color.black.opacity(isDark ? 0.38 : 0.12),
                        radius: 14,
                        x: 0,
                        y: 5
                    )
            }
        #else
            content
                .background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(rim, lineWidth: 0.5))
                .shadow(
                    color: Color.black.opacity(isDark ? 0.38 : 0.12),
                    radius: 14,
                    x: 0,
                    y: 5
                )
        #endif
    }
}

/// Quiet neutral segmented control replacing loud solid-blue macOS segmented pickers.
struct NeutralSegmentedControl<Selection: Hashable>: View {
    @Environment(\.colorScheme) private var colorScheme
    let options: [(value: Selection, title: String)]
    @Binding var selection: Selection

    var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let active = selection == option.value
                Button {
                    selection = option.value
                } label: {
                    Text(option.title)
                        .font(.system(size: 12, weight: active ? .semibold : .regular))
                        .foregroundStyle(active ? .primary : .secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .background(
                            active
                                ? (isDark ? Color.white.opacity(0.16) : Color.white)
                                : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .shadow(
                            color: active && !isDark ? Color.black.opacity(0.08) : .clear,
                            radius: 2,
                            x: 0,
                            y: 1
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(
            isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.055),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }
}

/// Unified crisp secondary button style (subtle surface fill + hairline border + readable label).
struct SubtleButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 11 : 12, weight: .medium))
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
            .padding(.horizontal, compact ? 8 : 11)
            .frame(minHeight: compact ? 22 : 26)
            .background(
                Palette.surface.opacity(configuration.isPressed ? 0.65 : 1.0),
                in: RoundedRectangle(cornerRadius: compact ? 6 : 7, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: compact ? 6 : 7, style: .continuous)
                    .strokeBorder(Palette.hairline, lineWidth: 0.75)
            )
            .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1.0) : 0.45)
            .contentShape(Rectangle())
    }
}

private struct ChannelSidebarVisibilityKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

extension FocusedValues {
    var channelSidebarVisibility: Binding<Bool>? {
        get { self[ChannelSidebarVisibilityKey.self] }
        set { self[ChannelSidebarVisibilityKey.self] = newValue }
    }
}
