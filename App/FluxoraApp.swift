import SwiftUI
import UIKit
import FluxoraCore
import FluxoraRender

@main struct FluxoraApp: App {
    @State private var app = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView(app: app)
                .onOpenURL { app.open(file: $0) }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in app.memoryWarning() }
        }
        .onChange(of: phase) { _, now in
            if now == .background { app.enteredBackground() } else if now == .active { app.becameActive() }
        }
    }
}

enum Appearance: Int, CaseIterable {
    case system, light, dark
    var title: String { ["System", "Light", "Dark"][rawValue] }
    var style: UIUserInterfaceStyle { [.unspecified, .light, .dark][rawValue] }
}

struct RootView: View {
    let app: AppModel
    @AppStorage(Pref.appearance) private var appearance = 0

    var body: some View {
        ZStack {
            Color.back.ignoresSafeArea()
            if let e = app.editor { EditorScreen(editor: e).id(ObjectIdentifier(e)) } else { HomeScreen(app: app) }
            if let busy = app.busy {
                ZStack {
                    Color.black.opacity(0.45).ignoresSafeArea()
                    HStack(spacing: 12) { ProgressView(); Text(busy).font(.ui).foregroundStyle(Color.ink).lineLimit(2) }.padding(18).background(Color.panel).border(Color.line)
                }
            }
        }
        .tint(.signal)
        .background(WindowStyle(style: (Appearance(rawValue: appearance) ?? .system).style))
        .onChange(of: app.message?.id, initial: true) { present() }
    }

    /// Shown with UIKit, because a message has to appear on top of whatever sheet is open.
    private func present() {
        guard let m = app.message else { return }
        DispatchQueue.main.async {
            let a = UIAlertController(title: m.title, message: m.text, preferredStyle: .alert)
            if let t = m.actionTitle { a.addAction(UIAlertAction(title: t, style: .default) { _ in m.action?() }) }
            a.addAction(UIAlertAction(title: m.actionTitle == nil ? "OK" : "Cancel", style: .cancel))
            Ask.top(nil)?.present(a, animated: true)
            app.message = nil
        }
    }
}

/// Light and dark are set on the window, so sheets, menus and alerts follow at once.
private struct WindowStyle: UIViewRepresentable {
    let style: UIUserInterfaceStyle
    final class Probe: UIView {
        var style = UIUserInterfaceStyle.unspecified { didSet { window?.overrideUserInterfaceStyle = style } }
        override func didMoveToWindow() { window?.overrideUserInterfaceStyle = style }
    }
    func makeUIView(context: Context) -> Probe { let v = Probe(); v.isUserInteractionEnabled = false; return v }
    func updateUIView(_ v: Probe, context: Context) { v.style = style }
}

/// Opens the system share sheet.
@MainActor func share(_ items: [Any]) {
    guard let top = Ask.top(nil) else { return }
    let c = UIActivityViewController(activityItems: items, applicationActivities: nil)
    // On iPad the sheet needs a place to point at.
    c.popoverPresentationController?.sourceView = top.view
    c.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
    c.popoverPresentationController?.permittedArrowDirections = []
    top.present(c, animated: true)
}

/// Numbers and dates as the interface writes them.
enum Say {
    static func rate(_ fps: Double) -> String { Scrub.text(fps, step: 0.01) + " fps" }
    static func length(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : s < 10 ? String(format: "%.1f s", s) : String(format: "%d:%02d", t / 60, t % 60)
    }
    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    static func ago(_ d: Date) -> String {
        if Date().timeIntervalSince(d) < 60 { return "Just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: d, relativeTo: Date())
    }
}
