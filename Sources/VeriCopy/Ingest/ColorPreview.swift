import AppKit
import SwiftUI

/// The mode switch's colours. Each mode has its own, so you can tell at a glance which one
/// you're in; the words and the highlight say it too, so colour is never the only signal.
enum ModeTint {
    static let classicKey = "modeTintClassic"
    static let visualKey = "modeTintVisual"
    /// A second colour turns the highlight into a left-to-right gradient. Empty means solid.
    static let classicEndKey = "modeTintClassicEnd"
    static let visualEndKey = "modeTintVisualEnd"

    /// The built-in colours, used until a different one is picked in the preview panel.
    static func builtIn(_ mode: InterfaceMode) -> Color {
        switch mode {
        case .classic: return .accentColor
        case .visual: return .blue
        }
    }

    static func key(_ mode: InterfaceMode) -> String {
        mode == .classic ? classicKey : visualKey
    }

    static func color(for mode: InterfaceMode, hex: String) -> Color {
        color(hex: hex) ?? builtIn(mode)
    }

    /// "#7A5AF8" → a colour. Nil for anything else, which means "use the built-in one".
    static func color(hex: String) -> Color? {
        var text = hex.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        return Color(.sRGB,
                     red: Double((value >> 16) & 0xFF) / 255,
                     green: Double((value >> 8) & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255)
    }

    /// The highlight's paint: a gradient from the first colour to the second when there is a
    /// second, else the first colour alone.
    static func style(for mode: InterfaceMode, hex: String, endHex: String) -> AnyShapeStyle {
        let start = color(for: mode, hex: hex)
        guard let end = color(hex: endHex) else { return AnyShapeStyle(start) }
        return AnyShapeStyle(LinearGradient(colors: [start, end], startPoint: .leading, endPoint: .trailing))
    }

    static func hex(of color: Color) -> String {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return "" }
        let r = Int((rgb.redComponent * 255).rounded())
        let g = Int((rgb.greenComponent * 255).rounded())
        let b = Int((rgb.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

/// A developer flag for trying colours without rebuilding. Launch with it and a small
/// floating panel opens with a colour well per mode; the switch in the main window changes
/// as you pick:
///
///     open -a VeriCopy --args -colorPreview YES
///
/// (`-colorPreview YES` is read from the launch arguments through UserDefaults, so it lasts
/// for that launch only.) Picked colours are saved, so they stay after you quit; Reset in
/// the panel goes back to the built-in ones.
enum ColorPreview {
    static let flag = "colorPreview"
    private static var panel: NSPanel?

    static func openIfRequested() {
        guard UserDefaults.standard.bool(forKey: flag) else { return }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 260),
                            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = "Colour Preview"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: ColorPreviewPanel())
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)
        panel.center()
        panel.orderFront(nil)
        self.panel = panel
    }
}

private struct ColorPreviewPanel: View {
    @AppStorage(ModeTint.classicKey) private var classicHex = ""
    @AppStorage(ModeTint.visualKey) private var visualHex = ""
    @AppStorage(ModeTint.classicEndKey) private var classicEndHex = ""
    @AppStorage(ModeTint.visualEndKey) private var visualEndHex = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pick a colour and the switch at the top of the sidebar changes as you go.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            row(.classic, hex: $classicHex, endHex: $classicEndHex)
            row(.visual, hex: $visualHex, endHex: $visualEndHex)
            HStack {
                Button("Reset to Built-in") {
                    classicHex = ""
                    visualHex = ""
                    classicEndHex = ""
                    visualEndHex = ""
                }
                Spacer()
                Button("Copy Hex Values") {
                    let text = "Classic \(describe(classicHex, classicEndHex, .classic)), "
                        + "Visual Ingest \(describe(visualHex, visualEndHex, .visual))"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            }
        }
        .padding(18)
        .frame(width: 400)
    }

    private func row(_ mode: InterfaceMode, hex: Binding<String>, endHex: Binding<String>) -> some View {
        let isGradient = ModeTint.color(hex: endHex.wrappedValue) != nil
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(mode.menuTitle)
                    .fontWeight(.medium)
                    .frame(width: 100, alignment: .leading)
                well(mode.menuTitle, hex: hex, fallback: ModeTint.builtIn(mode))
                if isGradient {
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    well("\(mode.menuTitle) gradient end", hex: endHex, fallback: .red)
                }
                Spacer()
                Toggle("Gradient", isOn: Binding {
                    isGradient
                } set: { on in
                    // A gradient starts out ending in red, like a purple-to-red border.
                    endHex.wrappedValue = on ? "#E5484D" : ""
                })
                .toggleStyle(.checkbox)
            }
            // A sample of the highlight, painted the way the switch paints it.
            Capsule()
                .fill(ModeTint.style(for: mode, hex: hex.wrappedValue, endHex: endHex.wrappedValue))
                .frame(height: 6)
                .accessibilityHidden(true)
            Text(describe(hex.wrappedValue, endHex.wrappedValue, mode))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    private func well(_ title: String, hex: Binding<String>, fallback: Color) -> some View {
        ColorPicker(title, selection: Binding {
            ModeTint.color(hex: hex.wrappedValue) ?? fallback
        } set: { color in
            hex.wrappedValue = ModeTint.hex(of: color)
        }, supportsOpacity: false)
        .labelsHidden()
    }

    /// "#7A5AF8 → #E5484D", or one colour.
    private func describe(_ hex: String, _ endHex: String, _ mode: InterfaceMode) -> String {
        let start = shown(hex, mode)
        return ModeTint.color(hex: endHex) == nil ? start : "\(start) → \(endHex)"
    }

    /// The saved hex, or the built-in colour's.
    private func shown(_ hex: String, _ mode: InterfaceMode) -> String {
        hex.isEmpty ? "\(ModeTint.hex(of: ModeTint.builtIn(mode))) (built-in)" : hex
    }
}
