import SwiftUI

@main
struct KeyboardApp: App {
    var body: some Scene {
        WindowGroup {
            KeyboardScreen()
        }
    }
}

private struct KeyboardScreen: View {
    @State private var text = ""
    @FocusState private var editing: Bool

    var body: some View {
        ZStack {
            VStack(spacing: 12) {
                Text(editing ? "Editing" : "Ready")
                    .accessibilityIdentifier("focus")
                Spacer(minLength: 0)
                TextField("Message", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .focused($editing)
                    .accessibilityIdentifier("message")
                    .padding(.trailing, 76)
            }
            .padding(16)

            // This sibling deliberately stays below the keyboard. The field
            // uses SwiftUI's default keyboard safe area without any observers.
            VStack {
                Spacer(minLength: 0)
                HStack {
                    Spacer(minLength: 0)
                    Text("Fixed")
                        .accessibilityIdentifier("fixed")
                }
            }
            .padding(16)
            .allowsHitTesting(false)
            .ignoresSafeArea(.keyboard, edges: .bottom)
        }
    }
}
