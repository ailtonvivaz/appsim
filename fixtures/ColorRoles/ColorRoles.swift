import SwiftUI
import UIKit

@main
struct ColorRolesApp: App {
    var body: some Scene {
        WindowGroup { ColorRoles() }
    }
}

private struct ColorRoles: View {
    @Environment(\.colorScheme) private var scheme
    @State private var count = 2

    private func strip<Content: View>(_ name: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 0, content: content)
            .frame(width: 300, height: 40)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
            .accessibilityIdentifier(name)
    }

    var body: some View {
        VStack(spacing: 12) {
            strip("foreground") {
                Rectangle().foregroundStyle(.primary)
                Rectangle().foregroundStyle(.secondary)
                Rectangle().foregroundStyle(.tertiary)
                Rectangle().foregroundStyle(.quaternary)
                Rectangle().foregroundStyle(.quinary)
            }
            strip("system") {
                Color(uiColor: .label)
                Color(uiColor: .secondaryLabel)
                Color(uiColor: .tertiaryLabel)
                Color(uiColor: .quaternaryLabel)
                Color(uiColor: .placeholderText)
            }
            strip("fills") {
                Rectangle().fill(.fill)
                Rectangle().fill(.fill.secondary)
                Rectangle().fill(.fill.tertiary)
                Rectangle().fill(.fill.quaternary)
                Rectangle().fill(.separator)
            }
            strip("mixed") {
                Color.primary
                Color.secondary
                // Explicit colors can have the same components as a host style.
                Color(.sRGB, white: 0, opacity: 66.0 / 255)
                Color(.sRGB, white: 0, opacity: 12.0 / 255)
                Color(.sRGB, white: 1, opacity: 63.0 / 255)
            }
            Stepper("Items \(count)", value: $count)
                .accessibilityIdentifier("items")
                .frame(width: 300)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(scheme == .dark ? Color.black : Color.white)
    }
}
