import SwiftUI
import UIKit

@main
struct SymbolRowsApp: App {
    var body: some Scene {
        WindowGroup { SymbolRows() }
    }
}

private struct SymbolRows: View {
    @State private var taps = 0
    @State private var measurements = ""
    private var model: String {
        ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "Unknown"
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Library") {
                    Text("Books").accessibilityIdentifier("plain")
                    Label("Events", systemImage: "calendar")
                        .accessibilityIdentifier("calendar")
                        .listRowSeparatorTint(Color(.sRGB, red: 1, green: 0, blue: 0), edges: .bottom)
                    Label("Recordings", systemImage: "mic")
                        .accessibilityIdentifier("mic")
                    Button {
                        taps += 1
                    } label: {
                        Label("Bookmarks \(taps)", systemImage: "bookmark")
                    }
                    .accessibilityIdentifier("bookmark")
                    Label("First line\nSecond line", systemImage: "map")
                        .accessibilityIdentifier("wrapped")
                    Label("Custom height", systemImage: "photo")
                        .frame(height: 80)
                        .accessibilityIdentifier("tall")
                }
                Text(model).accessibilityIdentifier("model")
                Button("Inspect symbols") { measurements = symbolMeasurements() }
                    .accessibilityIdentifier("inspect")
                    .accessibilityValue(measurements)
            }
            .navigationTitle("Library")
        }
    }
}

// Read both the source image metrics and the pixels delivered to the five
// SwiftUI labels. A layer's scale alone does not establish its resolution.
@MainActor
private func symbolMeasurements() -> String {
    func bitmap(_ image: CGImage) -> String { "\(image.width)x\(image.height)" }

    var layers: [String] = []
    func visit(_ layer: CALayer) {
        if NSStringFromClass(type(of: layer)) == "SwiftUI.ImageLayer",
           let content = layer.contents, CFGetTypeID(content as CFTypeRef) == CGImage.typeID {
            layers.append(bitmap(content as! CGImage))
        }
        for sublayer in layer.sublayers ?? [] { visit(sublayer) }
    }
    for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
        if let window = scene.keyWindow { visit(window.layer) }
    }

    func symbol(_ name: String, _ points: CGFloat, _ scale: CGFloat) -> String {
        let config = UIImage.SymbolConfiguration(pointSize: points, weight: .regular, scale: .medium)
        let traits = UITraitCollection.current.modifyingTraits { $0.displayScale = scale }
        guard let image = UIImage(systemName: name, withConfiguration: config.withTraitCollection(traits))
        else { return "missing" }
        let edges = image.alignmentRectInsets
        let values = [image.size.width, image.size.height, edges.top, edges.bottom,
                      image.baselineOffsetFromBottom ?? -1]
        let metrics = values.map { String(Int(($0 * image.scale).rounded())) }.joined(separator: ",")
        return "\(Int(image.scale))x\(metrics)"
    }

    let format = UIGraphicsImageRendererFormat()
    format.scale = 2
    let custom = UIGraphicsImageRenderer(size: CGSize(width: 13, height: 7), format: format).image {
        UIColor.red.setFill()
        $0.fill(CGRect(x: 0, y: 0, width: 13, height: 7))
    }.withAlignmentRectInsets(UIEdgeInsets(top: 1, left: 0, bottom: 2, right: 0))
    let insets = custom.alignmentRectInsets
    let own = "\(custom.cgImage.map(bitmap) ?? "missing"),\(Int(insets.top)),\(Int(insets.bottom))"
    return [layers.sorted().joined(separator: ","), symbol("mic", 17, 3), symbol("calendar", 13, 3),
            symbol("photo", 22, 3), symbol("mic", 17, 1), symbol("mic", 17, 2),
            symbol("mic", 17, 3), own].joined(separator: "|")
}
