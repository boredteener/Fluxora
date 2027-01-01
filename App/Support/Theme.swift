import SwiftUI
import UIKit

/// Colors and sizes used everywhere. Flat surfaces, thin lines and one accent, so the picture being edited stays the
/// brightest thing on screen.
enum Theme {
    private static func pair(_ light: UInt32, _ dark: UInt32) -> UIColor {
        func color(_ v: UInt32) -> UIColor { UIColor(red: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1) }
        return UIColor { $0.userInterfaceStyle == .dark ? color(dark) : color(light) }
    }

    static let back = pair(0xDADCDF, 0x101113)
    static let panel = pair(0xF1F2F3, 0x1A1C1E)
    static let raised = pair(0xFFFFFF, 0x25282B)
    static let track = pair(0xE4E6E8, 0x151618)
    static let line = pair(0xC3C6CA, 0x303438)
    static let text = pair(0x17191B, 0xE9EAEB)
    static let dim = pair(0x62676D, 0x90969D)
    static let faint = pair(0x9BA1A8, 0x5A6067)
    static let accent = pair(0xC9421B, 0xFF6B3D)
    static let onAccent = pair(0xFFFFFF, 0x1A0B05)
    static let key = pair(0xA06A00, 0xF0B429)
    static let good = pair(0x1C7C54, 0x3FB67F)
    static let warn = pair(0xB3261E, 0xFF6B60)

    /// Layer labels. Muted so many of them side by side stay calm.
    static let labels: [UIColor] = [0x5E7FA6, 0x8A6FB0, 0xB0657A, 0xB9804A, 0x8F9A4C, 0x4F9A7C, 0x4C94A6, 0x7C7F86].map { pair($0, $0) }
    /// Channel colors in the graph editor.
    static let axes: [UIColor] = [pair(0xC23B3B, 0xFF6464), pair(0x2C8A48, 0x59C878), pair(0x2F62C4, 0x6C9BFF), pair(0x70757B, 0xB4B9BF)]
}

extension Color {
    static let back = Color(Theme.back), panel = Color(Theme.panel), raised = Color(Theme.raised), track = Color(Theme.track), line = Color(Theme.line)
    static let ink = Color(Theme.text), dim = Color(Theme.dim), faint = Color(Theme.faint), signal = Color(Theme.accent), onSignal = Color(Theme.onAccent), key = Color(Theme.key), good = Color(Theme.good), warn = Color(Theme.warn)

    init(_ v: [Double]) { self.init(.sRGB, red: v[0], green: v.count > 1 ? v[1] : v[0], blue: v.count > 2 ? v[2] : v[0], opacity: v.count > 3 ? v[3] : 1) }
    var components: [Double] {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        return [Double(r), Double(g), Double(b), Double(a)]
    }
}

extension Font {
    static let ui = Font.system(size: 13), uiBold = Font.system(size: 13, weight: .semibold), small = Font.system(size: 11), tiny = Font.system(size: 10, weight: .medium)
    static let number = Font.system(size: 13).monospacedDigit(), smallNumber = Font.system(size: 11).monospacedDigit()
}

/// Compact icon with a full size touch area, and its name in a tooltip after a long press.
struct IconButton: View {
    let icon: String
    let name: String
    var isOn = false
    var size: CGFloat = 15
    var width: CGFloat = 38
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var showsName = false

    init(_ icon: String, _ name: String, isOn: Bool = false, size: CGFloat = 15, width: CGFloat = 38, action: @escaping () -> Void) {
        self.icon = icon; self.name = name; self.isOn = isOn; self.size = size; self.width = width; self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: size, weight: .medium))
                .foregroundStyle(isOn ? Color.signal : isEnabled ? Color.ink : Color.faint)
                .frame(width: width, height: 38).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in showsName = true })
        .popover(isPresented: $showsName) { Text(name).font(.ui).padding(10).presentationCompactAdaptation(.popover) }
    }
}

struct Divide: View {
    var vertical = false
    var body: some View { Color.line.frame(width: vertical ? 1 : nil, height: vertical ? nil : 1) }
}

/// Flat text button for actions inside panels.
struct PanelButton: ButtonStyle {
    var isPrimary = false
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.ui).lineLimit(1)
            .padding(.horizontal, 10).frame(minHeight: 32)
            .foregroundStyle(isPrimary ? Color.onSignal : isEnabled ? Color.ink : Color.faint)
            .background(isPrimary ? Color.signal : Color.raised).overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(isPrimary ? Color.clear : Color.line))
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .opacity(configuration.isPressed ? 0.6 : isEnabled ? 1 : 0.5).contentShape(Rectangle())
    }
}

extension ButtonStyle where Self == PanelButton {
    static var panel: PanelButton { PanelButton() }
    static var primaryPanel: PanelButton { PanelButton(isPrimary: true) }
}

/// Section with a title that folds away.
struct Section2<Content: View, Extra: View>: View {
    let title: String
    let id: String
    @ViewBuilder var extra: Extra
    @ViewBuilder var content: Content
    @AppStorage private var isOpen: Bool

    init(_ title: String, id: String, open: Bool = true, @ViewBuilder extra: () -> Extra, @ViewBuilder content: () -> Content) {
        self.title = title; self.id = id; self.extra = extra(); self.content = content()
        _isOpen = AppStorage(wrappedValue: open, "section." + id)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button { isOpen.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).rotationEffect(.degrees(isOpen ? 90 : 0)).foregroundStyle(Color.dim).frame(width: 12)
                        Text(title).font(.uiBold).foregroundStyle(Color.ink)
                        Spacer(minLength: 0)
                    }.frame(minHeight: 34).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityHint(isOpen ? "Folds this section" : "Opens this section")
                extra
            }.padding(.horizontal, 10).background(Color.panel)
            if isOpen { content.padding(.bottom, 6) }
            Divide()
        }
    }
}

extension Section2 where Extra == EmptyView {
    init(_ title: String, id: String, open: Bool = true, @ViewBuilder content: () -> Content) { self.init(title, id: id, open: open, extra: { EmptyView() }, content: content) }
}

/// Label on the left, any control on the right.
struct Row<Content: View>: View {
    let title: String
    var help: String?
    @ViewBuilder var content: Content
    @State private var showsHelp = false
    init(_ title: String, help: String? = nil, @ViewBuilder content: () -> Content) { self.title = title; self.help = help; self.content = content() }
    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.ui).foregroundStyle(Color.dim).lineLimit(1).minimumScaleFactor(0.8)
                .onLongPressGesture { if help != nil { showsHelp = true } }
                .popover(isPresented: $showsHelp) { Text(help ?? "").font(.ui).padding(12).frame(maxWidth: 260).presentationCompactAdaptation(.popover) }
            Spacer(minLength: 4)
            content
        }.padding(.horizontal, 12).frame(minHeight: 34)
    }
}

/// Menu that looks like a value.
struct ChoiceMenu<Value: Hashable>: View {
    let options: [(Value, String)]
    let value: Value
    var name = ""
    let set: (Value) -> Void
    var body: some View {
        Menu {
            Picker(name, selection: Binding(get: { value }, set: { set($0) })) { ForEach(options, id: \.0) { Text($0.1).tag($0.0) } }
        } label: {
            HStack(spacing: 4) {
                Text(options.first { $0.0 == value }?.1 ?? "–").font(.ui).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Color.dim)
            }.foregroundStyle(Color.ink).padding(.horizontal, 8).frame(minHeight: 28).background(Color.raised).overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.line)).contentShape(Rectangle())
        }.accessibilityLabel(name)
    }
}

/// Small on/off switch that fits dense rows.
struct Check: View {
    let isOn: Bool
    var name = ""
    let set: (Bool) -> Void
    var body: some View {
        Button { set(!isOn) } label: {
            RoundedRectangle(cornerRadius: 2).fill(isOn ? Color.signal : Color.raised).overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(isOn ? Color.signal : Color.line))
                .overlay { if isOn { Image(systemName: "checkmark").font(.system(size: 10, weight: .heavy)).foregroundStyle(Color.onSignal) } }
                .frame(width: 18, height: 18).frame(width: 38, height: 32).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(name).accessibilityValue(isOn ? "On" : "Off").accessibilityAddTraits(.isToggle)
    }
}

/// Tabs drawn as plain text with an underline.
struct TabStrip<Value: Hashable>: View {
    let options: [(Value, String)]
    @Binding var value: Value
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(options, id: \.0) { o in
                    Button { value = o.0 } label: {
                        Text(o.1).font(value == o.0 ? .uiBold : .ui).foregroundStyle(value == o.0 ? Color.ink : Color.dim).padding(.horizontal, 11).frame(height: 34)
                            .overlay(alignment: .bottom) { if value == o.0 { Color.signal.frame(height: 2) } }.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(value == o.0 ? .isSelected : [])
                }
            }
        }.frame(height: 34)
    }
}

enum Haptic {
    private static let light = UIImpactFeedbackGenerator(style: .light), select = UISelectionFeedbackGenerator()
    static func snap() { select.selectionChanged() }
    static func tap() { light.impactOccurred() }
}
