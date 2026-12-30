import SwiftUI

@main
struct ActionRowsApp: App {
    var body: some Scene {
        WindowGroup { ActionRows() }
    }
}

private struct FilledLabel: ButtonStyle {
    var height: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, minHeight: height)
            .padding(.horizontal)
            .background(.tint, in: RoundedRectangle(cornerRadius: 9))
            .foregroundStyle(.white)
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

private enum Treatment: Int, Identifiable {
    case automatic, prominent, tinted
    var id: Int { rawValue }
}

private struct ActionRows: View {
    @State private var review: Treatment?
    @State private var note = ""
    @State private var owner = "Janet"
    @State private var actions = 0

    var body: some View {
        NavigationStack {
            Form {
                Section("Draft") {
                    TextField("Subject", text: $note)
                        .accessibilityIdentifier("subject")
                    TextField("Author", text: $owner)
                        .accessibilityIdentifier("author")
                    Button("Apply", systemImage: "checkmark") { review = .automatic }
                        .accessibilityIdentifier("apply")
                }

                Section("Actions") {
                    Button("Bookmark", systemImage: "bookmark.fill") { review = .prominent }
                        .buttonStyle(FilledLabel(height: 44))
                        .accessibilityIdentifier("bookmark")
                    Button("Send now", systemImage: "paperplane") { review = .tinted }
                        .buttonStyle(FilledLabel(height: 50))
                        .accessibilityIdentifier("send")
                    Button("Share", systemImage: "square.and.arrow.up") { actions += 1 }
                        .buttonStyle(FilledLabel(height: 44))
                        .accessibilityIdentifier("share")
                    Label("Offset", systemImage: "star")
                        .offset(y: 4)
                        .accessibilityIdentifier("offset")
                    LabeledContent("Count", value: String(actions))
                        .accessibilityIdentifier("actions")
                }
            }
            .navigationTitle("Compose")
        }
        .sheet(item: $review) { treatment in
            NavigationStack {
                Form {
                    Text("Review selection")
                }
                .navigationTitle("Review")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", role: .cancel) { review = nil }
                            .accessibilityIdentifier("dismiss")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        switch treatment {
                        case .automatic:
                            Button("Save", action: save)
                                .accessibilityIdentifier("save")
                        case .prominent:
                            Button("Save", action: save)
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("save")
                        case .tinted:
                            Button("Save", action: save)
                                .buttonStyle(.borderedProminent)
                                .tint(.green)
                                .accessibilityIdentifier("save")
                        }
                    }
                }
            }
            .presentationDetents([.medium])
        }
    }

    private func save() {
        actions += 1
        review = nil
    }
}
