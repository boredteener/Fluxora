import Foundation
import JavaScriptCore

/// What an expression can see while it runs.
public struct ExpressionScope {
    public var time: Double
    public var compTime: Double
    public var fps: Double
    public var compWidth: Double
    public var compHeight: Double
    public var compDuration: Double
    public var layerIndex: Int
    public var layerName: String
    public var inPoint: Double
    public var outPoint: Double
    public var seed: Int
    /// The property's own keyframed value at a layer time.
    public var valueAt: (Double) -> [Double]
    public var keyTimes: [Double]
    /// Reads another property: layer name or index, property path, composition time.
    public var lookup: (_ layer: String, _ path: String, _ compTime: Double) -> [Double]?
}

/// Runs expressions in a sandboxed JavaScript context. Scripts get numbers in and numbers out: there is no
/// file, network or device access, and a script that runs too long is stopped.
public final class ExpressionEngine {
    public private(set) var errors: [String: String] = [:]
    private var context: JSContext
    private var compiled: [String: JSValue] = [:]
    private var scope: ExpressionScope?
    private var lastException: String?

    public init() {
        context = JSContext(virtualMachine: JSVirtualMachine())!
        install()
    }

    private func install() {
        context.exceptionHandler = { [weak self] _, e in self?.lastException = e?.toString() }
        let valueAt: @convention(block) (Double) -> [Double] = { [weak self] t in self?.scope?.valueAt(t) ?? [0] }
        let lookup: @convention(block) (String, String, Double) -> Any = { [weak self] layer, path, t in
            self?.scope?.lookup(layer, path, t) ?? NSNull()
        }
        context.setObject(valueAt, forKeyedSubscript: "__valueAt" as NSString)
        context.setObject(lookup, forKeyedSubscript: "__lookup" as NSString)
        context.evaluateScript(Self.prelude)
    }

    /// Evaluates an expression. Falls back to `value` when it fails, and records why.
    public func evaluate(_ source: String, value: [Double], scope: ExpressionScope) -> [Double] {
        self.scope = scope
        defer { self.scope = nil }
        lastException = nil
        let function: JSValue
        if let f = compiled[source] {
            function = f
        } else {
            guard let literal = (try? JSONEncoder().encode(source)).flatMap({ String(data: $0, encoding: .utf8) }),
                  let f = context.evaluateScript("__compile(\(literal))"), lastException == nil, f.isObject else {
                errors[source] = lastException ?? "This expression could not be read."
                return value
            }
            compiled[source] = f
            function = f
        }
        let info: [String: Any] = [
            "time": scope.time, "compTime": scope.compTime, "fps": scope.fps, "width": scope.compWidth, "height": scope.compHeight,
            "duration": scope.compDuration, "index": scope.layerIndex, "name": scope.layerName, "inPoint": scope.inPoint,
            "outPoint": scope.outPoint, "seed": scope.seed, "value": value, "keys": scope.keyTimes,
        ]
        let result = function.call(withArguments: [info])
        if let message = lastException { errors[source] = message; return value }
        var out: [Double] = []
        if let r = result, r.isArray {
            out = (r.toArray() ?? []).compactMap { ($0 as? NSNumber)?.doubleValue }
        } else if let r = result, r.isNumber || r.isBoolean {
            out = [r.toDouble()]
        }
        guard !out.isEmpty, out.allSatisfy(\.isFinite) else {
            errors[source] = "The result must be a number or a list of numbers."
            return value
        }
        errors[source] = nil
        // A single number fills every dimension. Short lists keep the remaining dimensions unchanged.
        if out.count == 1, value.count > 1 { return Array(repeating: out[0], count: value.count) }
        return value.indices.map { out.indices.contains($0) ? out[$0] : value[$0] }
    }

    static let prelude = #"""
    var __s = null, __budget = 0;
    function __tick() { if (++__budget > 200000) throw new Error("This expression ran for too long."); }
    function __unwrap(a) { return a.length === 1 ? a[0] : a; }
    function __hash(n) { var x = Math.sin(n * 127.1 + 311.7) * 43758.5453123; return x - Math.floor(x); }
    function __noise1(x, s) {
      var i = Math.floor(x), f = x - i, u = f * f * f * (f * (f * 6 - 15) + 10);
      var a = __hash(i + s * 57.31) * 2 - 1, b = __hash(i + 1 + s * 57.31) * 2 - 1;
      return a + (b - a) * u;
    }
    function __map(a, f) { return Array.isArray(a) ? a.map(f) : f(a, 0); }
    function __zip(a, b, f) {
      if (Array.isArray(a) && Array.isArray(b)) return a.map(function (v, i) { return f(v, b[i] === undefined ? 0 : b[i]); });
      if (Array.isArray(a)) return a.map(function (v) { return f(v, b); });
      if (Array.isArray(b)) return b.map(function (v) { return f(a, v); });
      return f(a, b);
    }
    var add = function (a, b) { return __zip(a, b, function (x, y) { return x + y; }); };
    var sub = function (a, b) { return __zip(a, b, function (x, y) { return x - y; }); };
    var mul = function (a, b) { return __zip(a, b, function (x, y) { return x * y; }); };
    var div = function (a, b) { return __zip(a, b, function (x, y) { return x / y; }); };
    var clamp = function (v, lo, hi) { return __map(v, function (x) { return Math.min(Math.max(x, lo), hi); }); };
    var length = function (a, b) { var d = b === undefined ? a : sub(a, b); return Array.isArray(d) ? Math.sqrt(d.reduce(function (s, x) { return s + x * x; }, 0)) : Math.abs(d); };
    var normalize = function (a) { var l = length(a); return l > 0 ? div(a, l) : a; };
    var dot = function (a, b) { return a.reduce(function (s, x, i) { return s + x * b[i]; }, 0); };
    var degreesToRadians = function (d) { return d * Math.PI / 180; }, radiansToDegrees = function (r) { return r * 180 / Math.PI; };
    function __ramp(shape) {
      return function (t, a, b, c, d) {
        if (c === undefined) { c = a; d = b; a = 0; b = 1; }
        var u = b === a ? (t >= b ? 1 : 0) : Math.min(Math.max((t - a) / (b - a), 0), 1);
        u = shape(u);
        return __zip(c, d, function (x, y) { return x + (y - x) * u; });
      };
    }
    var linear = __ramp(function (u) { return u; });
    var ease = __ramp(function (u) { return u * u * (3 - 2 * u); });
    var easeIn = __ramp(function (u) { return u * u; });
    var easeOut = __ramp(function (u) { return 1 - (1 - u) * (1 - u); });
    var noise = function (v) { return Array.isArray(v) ? __noise1(v[0] + 17.17 * (v[1] || 0) + 91.7 * (v[2] || 0), 3) : __noise1(v, 3); };

    function __compile(source) {
      // Every loop pass is counted so a runaway script cannot freeze the editor.
      var guarded = source.replace(/\b(for|while)\s*\(((?:[^()]|\((?:[^()]|\([^()]*\))*\))*)\)\s*(\{)?/g, function (m, k, c, brace) {
        if (k === "while") return "while((__tick(),true)&&(" + c + "))" + (brace || " ");
        return k + "(" + c + ")" + (brace ? "{__tick();" : " ");
      });
      var names = ["time", "value", "thisComp", "thisLayer", "wiggle", "loopOut", "loopIn", "random", "seedRandom", "gaussRandom",
                   "valueAtTime", "velocityAtTime", "velocity", "posterizeTime", "timeToFrames", "framesToTime", "index", "inPoint", "outPoint", "key", "numKeys", "comp", "effect", "transform"];
      var body;
      try { body = new Function(names.join(","), "return (" + guarded + "\n);"); }
      catch (e) { body = new Function(names.join(","), __returnLast(guarded)); }
      return function (s) {
        __s = s; __budget = 0;
        return body.apply(null, __bindings(s));
      };
    }
    // Scripts end with a value rather than a return statement, so the last statement is returned.
    function __returnLast(src) {
      if (/\breturn\b/.test(src)) return src;
      return "return eval(" + JSON.stringify(src) + ");";
    }
    function __bindings(s) {
      var value = s.value.length === 1 ? s.value[0] : s.value, state = { time: s.time, seed: s.seed, timeless: false, n: 0 };
      function at(t) { __tick(); return __unwrap(__valueAt(t)); }
      function rnd() { state.n++; return __hash(state.seed * 13.7 + state.n * 7.31 + (state.timeless ? 0 : Math.round(s.time * s.fps) * 1.618)); }
      function scale(r, a, b) {
        if (a === undefined) return r;
        if (b === undefined) { b = a; a = Array.isArray(b) ? b.map(function () { return 0; }) : 0; }
        return Array.isArray(b) ? b.map(function (v, i) { return a[i] + (v - a[i]) * (i === 0 ? r : rnd()); }) : a + (b - a) * r;
      }
      function wiggle(freq, amp, octaves, mult, t) {
        octaves = octaves || 1; mult = mult === undefined ? 0.5 : mult; t = t === undefined ? state.time : t;
        return __map(value, function (v, d) {
          var sum = 0, a = 1, f = freq;
          for (var o = 0; o < octaves; o++) { sum += __noise1(t * f, s.seed + d * 11.3 + o * 3.7) * a; a *= mult; f *= 2; }
          return v + sum * (Array.isArray(amp) ? amp[d] : amp);
        });
      }
      function loop(kind, count, out) {
        var k = s.keys, n = k.length;
        if (n < 2) return value;
        var a = out ? (count ? k[Math.max(0, n - 1 - count)] : k[0]) : k[0], b = out ? k[n - 1] : (count ? k[Math.min(n - 1, count)] : k[n - 1]);
        var span = b - a, t = state.time;
        if ((out && t <= b) || (!out && t >= a) || span <= 0) return at(t);
        var c = Math.floor((t - a) / span), local = t - a - c * span;
        if (kind === "continue") { var h = 0.001, e = out ? b : a, v1 = at(out ? e - h : e), v2 = at(out ? e : e + h); return add(at(e), mul(sub(v2, v1), (t - e) / h)); }
        if (kind === "pingpong" && Math.abs(c % 2) === 1) return at(b - local);
        if (kind === "offset") return add(at(a + local), mul(sub(at(b), at(a)), c));
        return at(a + local);
      }
      function layer(ref) {
        var id = typeof ref === "number" ? "#" + ref : String(ref);
        function get(path, t) {
          var v = __lookup(id, path, t === undefined ? s.compTime : t);
          if (v === null || v === undefined) throw new Error("Could not find \"" + path + "\" on layer \"" + ref + "\".");
          return __unwrap(v);
        }
        var transform = {}, names = ["position", "scale", "rotation", "opacity", "anchorPoint", "rotationX", "rotationY", "xPosition", "yPosition", "zPosition"], me = { transform: transform };
        names.forEach(function (n) {
          var d = { get: function () { return get("transform." + n); }, enumerable: true };
          Object.defineProperty(transform, n, d); Object.defineProperty(me, n, d);
        });
        me.effect = function (e) { return function (p) { return get("effect." + e + "." + p); }; };
        me.valueAt = function (path, t) { return get(path, t); };
        me.audioLevel = undefined;
        Object.defineProperty(me, "audioLevel", { get: function () { return get("audio.amplitude"); } });
        Object.defineProperty(me, "index", { get: function () { return get("layer.index"); } });
        Object.defineProperty(me, "inPoint", { get: function () { return get("layer.inPoint"); } });
        Object.defineProperty(me, "outPoint", { get: function () { return get("layer.outPoint"); } });
        return me;
      }
      var comp = { layer: layer, width: s.width, height: s.height, duration: s.duration, frameDuration: 1 / s.fps, time: s.compTime };
      var velocityAt = function (t) { var h = 0.5 / s.fps; return div(sub(at(t + h), at(t - h)), 2 * h); };
      var self = layer("#" + s.index);
      return [s.time, value, comp, self, wiggle,
        function (k, n) { return loop(k || "cycle", n, true); }, function (k, n) { return loop(k || "cycle", n, false); },
        function (a, b) { return scale(rnd(), a, b); },
        function (seed, timeless) { state.seed = seed; state.timeless = !!timeless; state.n = 0; },
        function (a, b) { var r = Math.sqrt(-2 * Math.log(Math.max(rnd(), 1e-9))) * Math.cos(2 * Math.PI * rnd()); return scale(0.5 + r / 6, a, b); },
        at, velocityAt, velocityAt(s.time),
        function (f) { state.time = Math.floor(s.time * f) / f; value = at(state.time); return state.time; },
        function (t) { return Math.round((t === undefined ? s.time : t) * s.fps); }, function (f) { return f / s.fps; },
        s.index, s.inPoint, s.outPoint,
        function (i) { var t = s.keys[i - 1]; return { time: t, value: at(t), index: i }; }, s.keys.length, comp, self.effect, self.transform];
    }
    """#

    public static let examples: [(name: String, code: String)] = [
        ("Wiggle", "wiggle(3, 40)"),
        ("Loop keyframes", "loopOut(\"cycle\")"),
        ("Loop back and forth", "loopOut(\"pingpong\")"),
        ("Constant spin", "value + time * 90"),
        ("Pulse", "100 + Math.sin(time * 6) * 10"),
        ("Follow another layer", "thisComp.layer(\"Null\").position"),
        ("Delay another layer", "thisComp.layer(1).valueAt(\"transform.position\", comp.time - 0.1)"),
        ("Fade in and out", "linear(time, inPoint, inPoint + 0.5, 0, 100) * linear(time, outPoint - 0.5, outPoint, 1, 0)"),
        ("React to audio", "100 + thisComp.layer(\"Audio\").audioLevel * 40"),
        ("Decaying bounce", "value + Math.sin(time * 18) * 60 * Math.exp(-time * 4)"),
    ]
}
