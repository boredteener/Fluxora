import SwiftUI
import UIKit

/// A number that changes by dragging and can also be typed.
struct Scrub: UIViewRepresentable {
    var name: String
    var value: Double
    /// Values outside are not accepted.
    var range: ClosedRange<Double> = -1_000_000...1_000_000
    /// Draws the value as a bar, and makes one drag over the whole width cover the whole range.
    var isBar = false
    var step = 1.0
    var unit = ""
    /// Small label inside the field, such as X or Y.
    var prefix = ""
    /// The value it rests at. Dragging sticks there for a moment.
    var rest: Double?
    var isWhole = false
    /// Shown instead of the number, for example while an expression is in charge.
    var isLocked = false
    /// New value, and a name shared by everything one drag does. Typed values have no name.
    let set: (Double, String?) -> Void

    func makeUIView(context: Context) -> ScrubControl { ScrubControl() }
    func updateUIView(_ v: ScrubControl, context: Context) { v.spec = self }
    func sizeThatFits(_ p: ProposedViewSize, uiView: ScrubControl, context: Context) -> CGSize? { CGSize(width: max(p.width ?? 90, 44), height: 30) }

    static func text(_ v: Double, step: Double = 0.01, isWhole: Bool = false) -> String {
        guard v.isFinite else { return "–" }
        if isWhole { return String(Int(v.rounded())) }
        let places = abs(v) >= 1000 ? 1 : step < 0.1 ? 3 : 2
        var s = String(format: "%.*f", places, v)
        if s.contains(".") { while s.hasSuffix("0") { s.removeLast() }; if s.hasSuffix(".") { s.removeLast() } }
        return s == "-0" ? "0" : s
    }
}

final class ScrubControl: UIView, UIGestureRecognizerDelegate {
    var spec: Scrub! { didSet { if !isDragging { shown = spec.value }; refresh() } }
    private var shown = 0.0, startValue = 0.0, lastX: CGFloat = 0, raw = 0.0
    private var isDragging = false, gesture = "", isResting = false
    private let pan = UIPanGestureRecognizer(), tap = UITapGestureRecognizer()
    private static var count = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        contentMode = .redraw
        pan.addTarget(self, action: #selector(panned)); pan.delegate = self; pan.maximumNumberOfTouches = 1
        tap.addTarget(self, action: #selector(tapped))
        addGestureRecognizer(pan); addGestureRecognizer(tap)
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: ScrubControl, _: UITraitCollection) in v.setNeedsDisplay() }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func refresh() {
        accessibilityLabel = spec.prefix.isEmpty ? spec.name : "\(spec.name) \(spec.prefix)"
        accessibilityIdentifier = "scrub." + (accessibilityLabel ?? "")
        accessibilityValue = Scrub.text(shown, step: spec.step, isWhole: spec.isWhole) + spec.unit
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let c = UIGraphicsGetCurrentContext(), let spec else { return }
        let r = bounds.insetBy(dx: 0.5, dy: 1.5), box = UIBezierPath(roundedRect: r, cornerRadius: 3)
        Theme.raised.setFill(); box.fill()
        if spec.isBar {
            let span = spec.range.upperBound - spec.range.lowerBound
            func at(_ v: Double) -> CGFloat { r.minX + r.width * CGFloat(min(max((v - spec.range.lowerBound) / max(span, 1e-9), 0), 1)) }
            // The bar grows from zero when the range has both signs.
            let zero = at(spec.range.contains(0) ? 0 : spec.range.lowerBound), now = at(shown)
            c.saveGState(); box.addClip()
            c.setFillColor(Theme.accent.withAlphaComponent(spec.isLocked ? 0.1 : 0.24).cgColor); c.fill(CGRect(x: min(zero, now), y: r.minY, width: abs(now - zero), height: r.height))
            c.setFillColor((spec.isLocked ? Theme.faint : Theme.accent).cgColor); c.fill(CGRect(x: min(max(now - 1, r.minX), r.maxX - 2), y: r.minY, width: 2, height: r.height))
            c.restoreGState()
        }
        (isDragging ? Theme.accent : Theme.line).setStroke(); box.lineWidth = 1; box.stroke()
        let font = UIFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium), small = UIFont.systemFont(ofSize: 10, weight: .semibold)
        var left = r.minX + 6
        if !spec.prefix.isEmpty {
            let s = spec.prefix as NSString, a: [NSAttributedString.Key: Any] = [.font: small, .foregroundColor: Theme.dim], w = s.size(withAttributes: a)
            if w.width < r.width * 0.5 { s.draw(at: CGPoint(x: left, y: r.midY - w.height / 2), withAttributes: a); left += w.width + 4 }
        }
        let number = NSMutableAttributedString(string: Scrub.text(shown, step: spec.step, isWhole: spec.isWhole), attributes: [.font: font, .foregroundColor: spec.isLocked ? Theme.good : Theme.text])
        if !spec.unit.isEmpty { number.append(NSAttributedString(string: (spec.unit == "%" || spec.unit == "°" ? "" : " ") + spec.unit, attributes: [.font: UIFont.systemFont(ofSize: 10), .foregroundColor: Theme.dim])) }
        let size = number.size(), room = r.maxX - 6 - left
        if size.width > room, room > 0 {
            // Long numbers shrink instead of being cut off.
            c.saveGState()
            let k = max(room / size.width, 0.6)
            c.translateBy(x: r.maxX - 6 - size.width * k, y: r.midY); c.scaleBy(x: k, y: k)
            number.draw(at: CGPoint(x: 0, y: -size.height / 2))
            c.restoreGState()
        } else { number.draw(at: CGPoint(x: r.maxX - 6 - size.width, y: r.midY - size.height / 2)) }
    }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === pan else { return true }
        let v = pan.velocity(in: self)
        return !spec.isLocked && abs(v.x) > abs(v.y)
    }

    private func limited(_ v: Double) -> Double {
        let w = min(max(v, spec.range.lowerBound), spec.range.upperBound)
        return spec.isWhole ? w.rounded() : w
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        let moved = g.translation(in: self)
        switch g.state {
        case .began:
            Self.count += 1
            gesture = "scrub-\(Self.count)"
            isDragging = true; raw = shown; lastX = 0; isResting = false
            Haptic.tap()
        case .changed:
            let dx = Double(moved.x - lastX)
            lastX = moved.x
            // Moving the finger away from the field slows it down for fine work.
            let away = abs(moved.y), fine = away < 50 ? 1.0 : away < 110 ? 0.25 : 0.06
            let perPoint = spec.isBar ? (spec.range.upperBound - spec.range.lowerBound) / Double(max(bounds.width, 60)) : spec.step
            raw = min(max(raw + dx * perPoint * fine, spec.range.lowerBound), spec.range.upperBound)
            var v = limited(raw)
            if let rest = spec.rest, abs(raw - rest) < perPoint * fine * 4 {
                v = rest
                if !isResting { isResting = true; Haptic.snap() }
            } else { isResting = false }
            // Dragging lands on round numbers that suit the speed of the drag.
            if !spec.isWhole, !isResting { let grid = Self.grid(perPoint * fine); v = limited((v / grid).rounded() * grid) }
            if v != shown { shown = v; spec.set(v, gesture) }
            refresh()
        default:
            isDragging = false
            refresh()
        }
    }

    /// The largest of 1, 0.5, 0.2, 0.1 and so on that is not coarser than one point of movement.
    private static func grid(_ perPoint: Double) -> Double {
        let p = pow(10, (log10(max(perPoint, 1e-6))).rounded(.down)), k = perPoint / p
        return p * (k >= 5 ? 5 : k >= 2 ? 2 : 1)
    }

    override func accessibilityIncrement() { nudge(1) }
    override func accessibilityDecrement() { nudge(-1) }
    private func nudge(_ d: Double) {
        guard !spec.isLocked else { return }
        let s = spec.isWhole ? 1 : spec.isBar ? (spec.range.upperBound - spec.range.lowerBound) / 20 : spec.step * 5
        shown = limited(shown + d * s)
        spec.set(shown, nil)
        refresh()
    }

    @objc private func tapped() {
        guard !spec.isLocked else { return }
        let spec = spec!, limits = abs(spec.range.lowerBound) < 99_999 && abs(spec.range.upperBound) < 99_999 ? "\(Scrub.text(spec.range.lowerBound)) to \(Scrub.text(spec.range.upperBound))" + (spec.unit.isEmpty ? "" : " " + spec.unit) : nil
        Ask.number(from: self, title: accessibilityLabel ?? spec.name, detail: limits, value: shown, text: Scrub.text(shown, step: spec.step, isWhole: spec.isWhole)) { [weak self] v in
            guard let self else { return }
            self.shown = self.limited(v)
            spec.set(self.shown, nil)
            self.refresh()
        }
    }
}

/// Small keyboard prompts.
@MainActor enum Ask {
    static func top(_ v: UIView?) -> UIViewController? {
        let window = v?.window ?? UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        var c = window?.rootViewController
        while let n = c?.presentedViewController, !n.isBeingDismissed { c = n }
        return c
    }

    /// Accepts numbers and simple sums, such as 1920/3 or +20 to add to the current value.
    static func number(from view: UIView?, title: String, detail: String?, value: Double, text: String, done: @escaping (Double) -> Void) {
        let a = UIAlertController(title: title, message: detail, preferredStyle: .alert)
        a.addTextField { f in
            f.text = text; f.keyboardType = .numbersAndPunctuation; f.returnKeyType = .done; f.clearButtonMode = .whileEditing
            f.accessibilityIdentifier = "numberField"
            DispatchQueue.main.async { f.selectAll(nil) }
        }
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        let ok = UIAlertAction(title: "Set", style: .default) { _ in if let v = Sum.value(a.textFields?[0].text ?? "", current: value) { done(v) } }
        a.addAction(ok); a.preferredAction = ok
        top(view)?.present(a, animated: true)
    }

    static func text(title: String, value: String, placeholder: String = "", button: String = "Done", done: @escaping (String) -> Void) {
        let a = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        a.addTextField { f in f.text = value; f.placeholder = placeholder; f.autocapitalizationType = .sentences; f.clearButtonMode = .whileEditing; f.accessibilityIdentifier = "nameField"; DispatchQueue.main.async { f.selectAll(nil) } }
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        let ok = UIAlertAction(title: button, style: .default) { _ in let s = (a.textFields?[0].text ?? "").trimmingCharacters(in: .whitespacesAndNewlines); if !s.isEmpty { done(s) } }
        a.addAction(ok); a.preferredAction = ok
        top(nil)?.present(a, animated: true)
    }
}

/// Reads a typed number or a short calculation.
enum Sum {
    static func value(_ typed: String, current: Double) -> Double? {
        let s = typed.replacingOccurrences(of: ",", with: ".").filter { !$0.isWhitespace }
        guard !s.isEmpty else { return nil }
        // A sign in front of a plain number means that number. Two signs, or * and /, continue from the current value.
        var chars = Array(s)
        var base: Double?
        if let f = chars.first, f == "*" || f == "/" { base = current }
        else if chars.count > 1, chars[0] == "+", chars[1] != "+" { base = current }
        else if chars.count > 1, chars[0] == "-", chars[1] == "-" { chars.removeFirst(); base = current }
        var p = Parser(c: chars)
        let v: Double?
        if let base { v = p.rest(of: base) } else { v = p.sum() }
        guard let v, p.i == p.c.count, v.isFinite else { return nil }
        return v
    }

    private struct Parser {
        let c: [Character]
        var i = 0
        init(c: [Character]) { self.c = c }
        var next: Character? { i < c.count ? c[i] : nil }

        mutating func sum() -> Double? { guard let a = product() else { return nil }; return rest(of: a) }
        /// Continues a calculation that already has a value.
        mutating func rest(of start: Double) -> Double? {
            var v = start
            while let o = next, o != ")" {
                i += 1
                switch o {
                case "+": guard let b = product() else { return nil }; v += b
                case "-": guard let b = product() else { return nil }; v -= b
                case "*": guard let b = factor() else { return nil }; v *= b
                case "/": guard let b = factor(), b != 0 else { return nil }; v /= b
                default: return nil
                }
            }
            return v
        }
        mutating func product() -> Double? {
            guard var v = factor() else { return nil }
            while let o = next, o == "*" || o == "/" {
                i += 1
                guard let b = factor() else { return nil }
                if o == "*" { v *= b } else if b != 0 { v /= b } else { return nil }
            }
            return v
        }
        mutating func factor() -> Double? {
            guard let f = next else { return nil }
            if f == "-" { i += 1; return factor().map { -$0 } }
            if f == "(" { i += 1; guard let v = sum(), next == ")" else { return nil }; i += 1; return v }
            let start = i
            while let d = next, d.isNumber || d == "." { i += 1 }
            return Double(String(c[start..<i]))
        }
    }
}
