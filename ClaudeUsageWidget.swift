// Claude Usage Widget
// A small desktop widget with the Claude plan limits: session, week, per-model limits, extra usage.
// Made by João Matos.
//
// Data: GET https://api.anthropic.com/api/oauth/usage, using the Claude login that Hermes already
// holds in ~/.hermes/auth.json. The widget never refreshes or stores that login. When the token has
// expired it runs `hermes usage --json`, so Hermes refreshes its own credential.

import AppKit
import SwiftUI

// MARK: - Data

struct LimitRow: Identifiable, Sendable {
    let id: String
    let label: String
    let percent: Double
    let resetsAt: Date?
    let isSession: Bool
}

struct Snapshot: Sendable {
    var rows: [LimitRow] = []
    var extraEnabled = false
    var extraText: String? = nil
    var fetchedAt: Date? = nil
    var error: String? = nil
}

final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

enum Fetcher {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    static func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }

    static func date(_ v: Any?) -> Date? {
        guard var s = v as? String else { return nil }
        if let r = s.range(of: #"\.\d+"#, options: .regularExpression) { s.removeSubrange(r) }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    static func money(_ v: Any?) -> String? {
        guard let d = v as? [String: Any], let minor = num(d["amount_minor"]) else { return nil }
        let amount = minor / pow(10, num(d["exponent"]) ?? 2)
        let cur = (d["currency"] as? String) ?? "USD"
        let sym = cur == "USD" ? "$" : (cur == "EUR" ? "€" : cur + " ")
        return sym + String(format: "%.2f", amount)
    }

    /// The Claude access token Hermes holds, and whether it has expired. Read-only.
    static func token() -> (value: String, expired: Bool)? {
        let url = home.appendingPathComponent(".hermes/auth.json")
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let pool = root["credential_pool"] as? [String: Any],
              let list = pool["anthropic"] as? [[String: Any]] else { return nil }
        for e in list {
            guard let t = e["access_token"] as? String, !t.isEmpty else { continue }
            let exp = num(e["expires_at_ms"]) ?? 0
            let nowMs = Date().timeIntervalSince1970 * 1000
            return (t, exp > 0 && nowMs > exp)
        }
        return nil
    }

    static func get(_ token: String) -> (status: Int, json: [String: Any]?) {
        var req = URLRequest(url: endpoint)
        req.timeoutInterval = 15
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("claude-code/2.1.0", forHTTPHeaderField: "User-Agent")
        let box = Box<(Int, [String: Any]?)>((0, nil))
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            var obj: [String: Any]? = nil
            if let data = data { obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
            box.value = (code, obj)
            sem.signal()
        }.resume()
        sem.wait()
        return (box.value.0, box.value.1)
    }

    /// Runs `hermes usage --json`. Hermes refreshes its own login when needed.
    static func hermesUsage() -> [String: Any]? {
        let candidates = [".hermes/hermes-agent/.hermes/bin/hermes", ".local/bin/hermes"]
            .map { home.appendingPathComponent($0).path } + ["/opt/homebrew/bin/hermes", "/usr/local/bin/hermes"]
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["usage", "--provider", "anthropic", "--json"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { if p.isRunning { p.terminate() } }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8), let start = text.firstIndex(of: "{"),
              let json = String(text[start...]).data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
    }

    static func parse(_ p: [String: Any]) -> Snapshot {
        var s = Snapshot()
        if let limits = p["limits"] as? [[String: Any]] {
            for (i, l) in limits.enumerated() {
                guard let pct = num(l["percent"]) else { continue }
                let kind = (l["kind"] as? String) ?? ""
                let label: String
                switch kind {
                case "session": label = "SESSION"
                case "weekly_all": label = "WEEK"
                default:
                    let scope = l["scope"] as? [String: Any]
                    let model = scope?["model"] as? [String: Any]
                    label = ((model?["display_name"] as? String) ?? (scope?["surface"] as? String) ?? kind).uppercased()
                }
                s.rows.append(LimitRow(id: "\(i)", label: label, percent: pct,
                                       resetsAt: date(l["resets_at"]), isSession: kind == "session"))
            }
        }
        if s.rows.isEmpty {
            let keys = [("five_hour", "SESSION"), ("seven_day", "WEEK"), ("seven_day_opus", "OPUS"), ("seven_day_sonnet", "SONNET")]
            for (key, label) in keys {
                if let w = p[key] as? [String: Any], let u = num(w["utilization"]) {
                    s.rows.append(LimitRow(id: key, label: label, percent: u,
                                           resetsAt: date(w["resets_at"]), isSession: key == "five_hour"))
                }
            }
        }
        if let sp = p["spend"] as? [String: Any], (sp["enabled"] as? Bool) == true {
            s.extraEnabled = true
            if let used = money(sp["used"]) {
                if let limit = money(sp["limit"]) { s.extraText = used + " / " + limit } else { s.extraText = used }
            }
        } else if let ex = p["extra_usage"] as? [String: Any], (ex["is_enabled"] as? Bool) == true {
            s.extraEnabled = true
        }
        return s
    }

    static func parseCLI(_ p: [String: Any]) -> Snapshot {
        var s = Snapshot()
        for (i, w) in ((p["windows"] as? [[String: Any]]) ?? []).enumerated() {
            guard let pct = num(w["used_percent"]) else { continue }
            let raw = ((w["label"] as? String) ?? "").lowercased()
            let session = raw.contains("session")
            let label = session ? "SESSION" : (raw == "current week" ? "WEEK" : raw.replacingOccurrences(of: " week", with: "").uppercased())
            s.rows.append(LimitRow(id: "\(i)", label: label, percent: pct, resetsAt: date(w["resets_at"]), isSession: session))
        }
        for d in ((p["details"] as? [String]) ?? []) where d.lowercased().hasPrefix("extra usage:") {
            s.extraEnabled = true
            s.extraText = d.dropFirst("extra usage:".count).trimmingCharacters(in: .whitespaces)
        }
        return s
    }

    /// Blocking. Call off the main thread (except in --snapshot mode).
    static func load() -> Snapshot {
        var cli: [String: Any]? = nil
        var cred = token()
        if cred == nil {
            cli = hermesUsage()
            cred = token()
        }
        var out: Snapshot? = nil
        var problem = "no Claude login"
        if let c = cred {
            var r: (status: Int, json: [String: Any]?) = c.expired ? (401, nil) : get(c.value)
            if r.status == 401 || r.status == 403 {
                cli = hermesUsage()
                if let c2 = token(), c2.value != c.value { r = get(c2.value) }
            }
            if r.status == 200, let j = r.json {
                out = parse(j)
            } else {
                problem = r.status == 0 ? "offline" : "HTTP \(r.status)"
            }
        }
        if out == nil || out!.rows.isEmpty, let cli = cli {
            let s = parseCLI(cli)
            if !s.rows.isEmpty { out = s }
        }
        var s = out ?? Snapshot()
        if s.rows.isEmpty { s.error = problem } else { s.fetchedAt = Date() }
        return s
    }
}

// MARK: - Model

@MainActor
final class Model: ObservableObject {
    @Published var snap = Snapshot()
    @Published var now = Date()
    var onChange: (() -> Void)?
    private var loading = false
    private var lastTry = Date.distantPast
    private var timers: [Timer] = []

    func start() {
        refresh()
        timers.append(Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            guard let me = self else { return }
            Task { @MainActor in me.refresh() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let me = self else { return }
            Task { @MainActor in me.now = Date() }
        })
    }

    func refreshIfOlder(than seconds: TimeInterval) {
        if Date().timeIntervalSince(lastTry) > seconds { refresh() }
    }

    func refresh() {
        if loading { return }
        loading = true
        lastTry = Date()
        Task {
            let s = await Task.detached(priority: .utility) { Fetcher.load() }.value
            self.loading = false
            if s.error != nil && !self.snap.rows.isEmpty {
                self.snap.error = s.error
            } else {
                self.snap = s
            }
            self.now = Date()
            self.onChange?()
        }
    }
}

extension Snapshot {
    /// Made-up numbers for screenshots and the public demo (`--demo`).
    static func demo(now: Date = Date()) -> Snapshot {
        var s = Snapshot()
        s.rows = [
            LimitRow(id: "s", label: "SESSION", percent: 37, resetsAt: now.addingTimeInterval(2 * 3600 + 14 * 60), isSession: true),
            LimitRow(id: "w", label: "WEEK", percent: 58, resetsAt: now.addingTimeInterval(3 * 86_400 + 5 * 3600), isSession: false),
            LimitRow(id: "m", label: "OPUS", percent: 84, resetsAt: now.addingTimeInterval(3 * 86_400 + 5 * 3600), isSession: false),
        ]
        s.fetchedAt = now.addingTimeInterval(-90)
        return s
    }
}

// MARK: - Sizes (the same as Apple's desktop widgets)

/// Apple's desktop widgets sit in 180 pt grid cells, 8 pt from the screen edges, with an 8 pt inset inside
/// each cell: small 164 x 164, medium 344 x 164, large 344 x 344, corners about 22 pt (continuous).
enum WidgetSize: String, CaseIterable {
    case small, medium, large

    var size: NSSize {
        switch self {
        case .small: return NSSize(width: 164, height: 164)
        case .medium: return NSSize(width: 344, height: 164)
        case .large: return NSSize(width: 344, height: 344)
        }
    }
    var title: String { rawValue.capitalized }
}

enum Grid {
    static let cell: CGFloat = 180
    static let edge: CGFloat = 8   // screen edge to the first cell
    static let inset: CGFloat = 8  // cell edge to the widget
    static let radius: CGFloat = 22
}

// MARK: - View

struct WidgetView: View {
    @ObservedObject var model: Model
    var kind: WidgetSize

    private let bright = Color.white.opacity(0.93)
    private let mid = Color.white.opacity(0.62)
    private let dim = Color.white.opacity(0.42)
    private let red = Color(red: 0.93, green: 0.23, blue: 0.21)

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "EEE HH:mm"
        return f
    }()

    private func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    var body: some View {
        Group {
            if model.snap.rows.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    header(kind == .small ? "CLAUDE" : "CLAUDE USAGE")
                    Spacer(minLength: 0)
                    Text(model.snap.error ?? "loading").font(mono(10)).foregroundColor(dim)
                    Spacer(minLength: 0)
                }
            } else {
                switch kind {
                case .small: small
                case .medium: medium
                case .large: large
                }
            }
        }
        .padding(kind == .large ? 18 : 15)
        .frame(width: kind.size.width, height: kind.size.height, alignment: .topLeading)
    }

    private var session: LimitRow? { model.snap.rows.first(where: { $0.isSession }) }
    private var others: [LimitRow] { model.snap.rows.filter { !$0.isSession } }

    private var status: String {
        if let e = model.snap.error { return e }
        if let t = model.snap.fetchedAt { return Self.clock.string(from: t) }
        return ""
    }

    private func header(_ title: String) -> some View {
        HStack(spacing: 7) {
            Rectangle().fill(red).frame(width: 5, height: 5)
            Text(title).font(mono(10, .bold)).tracking(1.6).foregroundColor(bright).lineLimit(1)
            Spacer(minLength: 4)
            Text(status).font(mono(9)).foregroundColor(dim).lineLimit(1)
        }
    }

    private func bar(_ r: LimitRow, height: CGFloat = 3) -> some View {
        let share = CGFloat(min(max(r.percent, 0), 100) / 100)
        return GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12))
                Capsule().fill(r.percent >= 80 ? red : Color.white.opacity(0.88))
                    .frame(width: share <= 0 ? 0 : max(height, g.size.width * share))
            }
        }
        .frame(height: height)
    }

    private func pct(_ r: LimitRow, _ size: CGFloat) -> some View {
        Text("\(Int(r.percent.rounded()))%").font(mono(size, .semibold))
            .foregroundColor(r.percent >= 80 ? red : bright)
    }

    /// The big session block: label, large percentage, bar, time to reset.
    private func hero(_ r: LimitRow, size: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(r.label).font(mono(9.5, .semibold)).tracking(1.2).foregroundColor(mid)
            pct(r, size)
            bar(r, height: 4)
            Text(resetText(r, short: false)).font(mono(9)).foregroundColor(dim).lineLimit(1)
        }
    }

    /// One compact line: label and percentage, a thin bar under it.
    private func line(_ r: LimitRow, reset: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(r.label).font(mono(9, .semibold)).tracking(1.1).foregroundColor(mid).lineLimit(1)
                Spacer(minLength: 2)
                if reset { Text(resetText(r, short: true)).font(mono(8.5)).foregroundColor(dim).lineLimit(1) }
                pct(r, 11)
            }
            bar(r)
        }
    }

    private var extra: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("EXTRA USAGE").font(mono(9, .semibold)).tracking(1.1).foregroundColor(mid)
            Spacer(minLength: 0)
            Text(model.snap.extraEnabled ? (model.snap.extraText ?? "ON") : "OFF")
                .font(mono(9.5, .semibold)).foregroundColor(model.snap.extraEnabled ? bright : dim)
        }
    }

    private var small: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("CLAUDE")
            Spacer(minLength: 8)
            if let s = session { hero(s, size: 24) }
            Spacer(minLength: 8)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(others.prefix(1))) { r in line(r, reset: false) }
            }
        }
    }

    private var medium: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("CLAUDE USAGE")
            Spacer(minLength: 10)
            HStack(alignment: .bottom, spacing: 16) {
                if let s = session { hero(s, size: 30).frame(width: 130, alignment: .leading) }
                Rectangle().fill(Color.white.opacity(0.10)).frame(width: 1)
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(Array(others.prefix(3))) { r in line(r, reset: true) }
                    }
                    Spacer(minLength: 6)
                    extra
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }

    private var large: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("CLAUDE USAGE")
            Spacer(minLength: 12)
            if let s = session { hero(s, size: 40) }
            Spacer(minLength: 12)
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(others.prefix(4))) { r in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(r.label).font(mono(9.5, .semibold)).tracking(1.2).foregroundColor(mid)
                            Spacer(minLength: 0)
                            pct(r, 13)
                        }
                        bar(r)
                        Text(resetText(r, short: false)).font(mono(9)).foregroundColor(dim)
                    }
                }
            }
            Spacer(minLength: 12)
            Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1).padding(.bottom, 10)
            extra
        }
    }

    private func resetText(_ r: LimitRow, short: Bool) -> String {
        guard let d = r.resetsAt else { return short ? "" : (r.isSession ? "no active session" : "no reset time") }
        let secs = d.timeIntervalSince(model.now)
        if secs <= 0 { return short ? "now" : "reset due" }
        if r.isSession || secs < 86_400 {
            let m = Int(secs / 60)
            let t = m >= 60 ? "\(m / 60)h \(String(format: "%02d", m % 60))m" : "\(m)m"
            return short ? t : "resets in " + t
        }
        return (short ? "" : "resets ") + Self.day.string(from: d)
    }
}

/// The widget's rounded shape as an image, for the glass view's mask (continuous corners like Apple's).
func shapeMask(_ size: NSSize) -> NSImage {
    NSImage(size: size, flipped: false) { rect in
        let path = RoundedRectangle(cornerRadius: Grid.radius, style: .continuous).path(in: rect).cgPath
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        return true
    }
}

// MARK: - Placement on the grid

/// Where the widget sits on a display: its distance in points from the nearest left/right and top/bottom
/// edges of the usable area. Measuring from the nearest edges keeps it in the same corner when a display or
/// its resolution changes, or when the Mac is docked or undocked.
struct Anchor: Codable, Equatable {
    var screen: String
    var right: Bool
    var dx: CGFloat
    var bottom: Bool
    var dy: CGFloat
}

/// Version 2 saved grid cells counted from the edges; read once so an existing widget stays where it was.
struct OldAnchor: Codable {
    var screen: String
    var right: Bool
    var col: Int
    var bottom: Bool
    var row: Int
}

@MainActor
enum Placement {
    static func uuid(_ s: NSScreen) -> String {
        guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let u = CGDisplayCreateUUIDFromDisplayID(CGDirectDisplayID(n.uint32Value))?.takeRetainedValue(),
              let str = CFUUIDCreateString(nil, u) as String? else { return "main" }
        return str
    }

    static func screen(for a: Anchor) -> NSScreen {
        NSScreen.screens.first(where: { uuid($0) == a.screen }) ?? NSScreen.main ?? NSScreen.screens[0]
    }

    static func screen(containing f: NSRect) -> NSScreen {
        let center = NSPoint(x: f.midX, y: f.midY)
        func area(_ s: NSScreen) -> CGFloat { let r = s.frame.intersection(f); return r.isNull ? 0 : r.width * r.height }
        return NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? NSScreen.screens.max(by: { area($0) < area($1) }) ?? NSScreen.main ?? NSScreen.screens[0]
    }

    static func frame(_ a: Anchor, _ size: NSSize, on s: NSScreen) -> NSRect {
        let vf = s.visibleFrame
        var x = a.right ? vf.maxX - a.dx - size.width : vf.minX + a.dx
        var y = a.bottom ? vf.minY + a.dy : vf.maxY - a.dy - size.height
        x = min(max(x, vf.minX), vf.maxX - size.width)
        y = min(max(y, vf.minY), vf.maxY - size.height)
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    static func anchor(for r: NSRect, on s: NSScreen) -> Anchor {
        let vf = s.visibleFrame
        let right = r.midX > vf.midX, bottom = r.midY < vf.midY
        return Anchor(screen: uuid(s), right: right, dx: right ? vf.maxX - r.maxX : r.minX - vf.minX,
                      bottom: bottom, dy: bottom ? r.minY - vf.minY : vf.maxY - r.maxY)
    }

    static func fromOld(_ o: OldAnchor, _ size: NSSize) -> NSRect {
        let s = NSScreen.screens.first(where: { uuid($0) == o.screen }) ?? NSScreen.main ?? NSScreen.screens[0]
        let vf = s.visibleFrame, off = Grid.edge + Grid.inset
        let x = o.right ? vf.maxX - off - CGFloat(o.col) * Grid.cell - size.width : vf.minX + off + CGFloat(o.col) * Grid.cell
        let y = o.bottom ? vf.minY + off + CGFloat(o.row) * Grid.cell : vf.maxY - off - CGFloat(o.row) * Grid.cell - size.height
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// Apple's own desktop widgets (Notification Center windows at the widget level): the visible widget, in AppKit coordinates.
    static func appleWidgets() -> [NSRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let level = Int(CGWindowLevelForKey(.desktopIconWindow)) + 2
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return list.compactMap { w in
            guard (w[kCGWindowOwnerName as String] as? String) == "Notification Center",
                  (w[kCGWindowLayer as String] as? Int) == level,
                  ((w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0) > 0,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let x = (b["X"] as? NSNumber)?.doubleValue, let y = (b["Y"] as? NSNumber)?.doubleValue,
                  let wd = (b["Width"] as? NSNumber)?.doubleValue, let h = (b["Height"] as? NSNumber)?.doubleValue,
                  wd >= 100 else { return nil }
            // their window is the whole grid cell; the visible widget is inset like ours
            return NSRect(x: x, y: top - y - h, width: wd, height: h).insetBy(dx: Grid.inset, dy: Grid.inset)
        }
    }

    /// The free spot closest to where the widget was dropped. Next to Apple's widgets it lines up with them
    /// (their 180 pt grid, wherever that group starts); with none nearby it uses a grid 8 pt from the screen edges.
    static func snap(_ f: NSRect, _ size: NSSize) -> Anchor {
        let s = screen(containing: f)
        let vf = s.visibleFrame
        let cw = size.width + 2 * Grid.inset, ch = size.height + 2 * Grid.inset  // our cell(s)
        let busy = appleWidgets().filter { vf.intersects($0) }
        let near = busy.filter { hypot($0.midX - f.midX, $0.midY - f.midY) < 520 }
        // grid origins (the corner of one cell): each nearby Apple widget's own grid, else the screen edges
        var origins: [NSPoint] = near.map { NSPoint(x: $0.minX - Grid.inset, y: $0.minY - Grid.inset) }
        if origins.isEmpty {
            origins = [NSPoint(x: vf.minX + Grid.edge, y: vf.maxY - Grid.edge - ch),
                       NSPoint(x: vf.maxX - Grid.edge - cw, y: vf.minY + Grid.edge)]
        }
        var best: (NSRect, CGFloat)? = nil
        var bestFree: (NSRect, CGFloat)? = nil
        for o in origins {
            let k0 = Int(((vf.minX - o.x) / Grid.cell).rounded(.up)), k1 = Int(((vf.maxX - cw - o.x) / Grid.cell).rounded(.down))
            let j0 = Int(((vf.minY - o.y) / Grid.cell).rounded(.up)), j1 = Int(((vf.maxY - ch - o.y) / Grid.cell).rounded(.down))
            guard k0 <= k1, j0 <= j1 else { continue }
            for k in k0...k1 {
                for j in j0...j1 {
                    let r = NSRect(x: o.x + CGFloat(k) * Grid.cell + Grid.inset, y: o.y + CGFloat(j) * Grid.cell + Grid.inset,
                                   width: size.width, height: size.height)
                    let d = hypot(r.midX - f.midX, r.midY - f.midY)
                    if best == nil || d < best!.1 { best = (r, d) }
                    let free = !busy.contains(where: { $0.intersects(r.insetBy(dx: 2, dy: 2)) })
                    if free && (bestFree == nil || d < bestFree!.1) { bestFree = (r, d) }
                }
            }
        }
        let r = (bestFree ?? best)?.0 ?? frame(anchor(for: f, on: s), size, on: s)
        return anchor(for: r, on: s)
    }
}

// MARK: - Window

final class WidgetWindow: NSWindow {
    var menuProvider: (() -> NSMenu)?
    var onDragEnd: (() -> Void)?
    var dragging = false
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        let control = event.modifierFlags.contains(.control)
        if event.type == .rightMouseDown || (event.type == .leftMouseDown && control) {
            if let menu = menuProvider?(), let view = contentView {
                NSMenu.popUpContextMenu(menu, with: event, for: view)
            }
        } else if event.type == .leftMouseDown {
            dragging = true
            performDrag(with: event)  // returns on mouse up
            dragging = false
            onDragEnd?()
        } else {
            super.sendEvent(event)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let summon = Notification.Name("pt.joaomatos.claude-usage-widget.summon")
    private let model = Model()
    private var window: WidgetWindow!
    private var glass: NSVisualEffectView!
    private var host: NSHostingView<WidgetView>!
    private let defaults = UserDefaults.standard
    private var keepAlive: Timer?
    private var kind: WidgetSize = .small
    private var anchor: Anchor!

    func applicationDidFinishLaunching(_ notification: Notification) {
        let mine = NSRunningApplication.current.processIdentifier
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != mine && $0.isFinishedLaunching }) {
            // Opened again (Spotlight, Finder): ask the running widget to come back on screen, then leave.
            DistributedNotificationCenter.default().postNotificationName(Self.summon, object: nil, userInfo: nil, deliverImmediately: true)
            NSApp.terminate(nil)
            return
        }

        kind = WidgetSize(rawValue: defaults.string(forKey: "size") ?? "") ?? .medium
        let size = kind.size
        host = NSHostingView(rootView: WidgetView(model: model, kind: kind))

        glass = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.appearance = NSAppearance(named: .vibrantDark)
        glass.maskImage = shapeMask(size)

        let tint = NSView(frame: glass.bounds)
        tint.wantsLayer = true
        tint.layer?.backgroundColor = NSColor(calibratedWhite: 0.07, alpha: 0.50).cgColor
        tint.layer?.cornerRadius = Grid.radius
        tint.layer?.cornerCurve = .continuous
        tint.layer?.borderWidth = 1
        tint.layer?.borderColor = NSColor.white.withAlphaComponent(0.11).cgColor
        tint.autoresizingMask = [.width, .height]
        glass.addSubview(tint)

        host.frame = glass.bounds
        host.autoresizingMask = [.width, .height]
        glass.addSubview(host)

        window = WidgetWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        // the same level as Apple's desktop widgets (one above the desktop icons)
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 2)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        window.contentView = glass
        window.menuProvider = { [weak self] in self?.makeMenu() ?? NSMenu() }
        window.onDragEnd = { [weak self] in self?.dropped() }

        anchor = savedAnchor() ?? Placement.snap(oldFrame(size) ?? defaultFrame(size), size)
        saveAnchor()
        place(animate: false)
        window.orderFrontRegardless()

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(occlusionChanged), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        nc.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(woke), name: NSWorkspace.didWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(reshow), name: NSWorkspace.screensDidWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(reshow), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        ws.addObserver(self, selector: #selector(reshow), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(summoned), name: Self.summon, object: nil)
        // macOS can drop desktop-level windows after display sleep or a screen change, or leave them on a
        // display that is gone. Every 10 s: back in front, back on its grid cell.
        keepAlive = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let me = self else { return }
            Task { @MainActor in me.reshow() }
        }

        model.start()
    }

    // MARK: placement

    private func defaultFrame(_ size: NSSize) -> NSRect {
        let vf = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        return NSRect(x: vf.maxX - size.width - 2 * Grid.cell, y: vf.maxY - size.height - 16, width: size.width, height: size.height)
    }

    /// Position saved by version 1 (top-left corner), so the first snap lands near where it was.
    private func oldFrame(_ size: NSSize) -> NSRect? {
        guard defaults.object(forKey: "x") != nil, defaults.object(forKey: "top") != nil else { return nil }
        let x = defaults.double(forKey: "x"), top = defaults.double(forKey: "top")
        defaults.removeObject(forKey: "x")
        defaults.removeObject(forKey: "top")
        return NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
    }

    private func savedAnchor() -> Anchor? {
        guard let d = defaults.data(forKey: "anchor") else { return nil }
        if let a = try? JSONDecoder().decode(Anchor.self, from: d) { return a }
        if let o = try? JSONDecoder().decode(OldAnchor.self, from: d) { return Placement.snap(Placement.fromOld(o, kind.size), kind.size) }
        return nil
    }

    private func saveAnchor() {
        if let d = try? JSONEncoder().encode(anchor) { defaults.set(d, forKey: "anchor") }
    }

    private func target() -> NSRect {
        Placement.frame(anchor, kind.size, on: Placement.screen(for: anchor))
    }

    private func place(animate: Bool) {
        let t = target()
        if window.frame != t { window.setFrame(t, display: true, animate: animate) }
    }

    private func dropped() {
        anchor = Placement.snap(window.frame, kind.size)
        saveAnchor()
        place(animate: true)
    }

    private func setSize(_ k: WidgetSize) {
        guard k != kind else { return }
        kind = k
        defaults.set(k.rawValue, forKey: "size")
        host.rootView = WidgetView(model: model, kind: k)
        glass.maskImage = shapeMask(k.size)
        // keep the same corner; move to the nearest free cell if the bigger size would cover another widget
        let t = target()
        anchor = Placement.snap(t, k.size)
        saveAnchor()
        window.setFrame(target(), display: true, animate: false)
        glass.needsDisplay = true
    }

    // MARK: menu

    private func makeMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(withTitle: "Refresh now", action: #selector(refreshNow), keyEquivalent: "").target = self
        m.addItem(withTitle: "Open usage on claude.ai", action: #selector(openUsage), keyEquivalent: "").target = self
        m.addItem(.separator())
        for k in WidgetSize.allCases {
            let item = NSMenuItem(title: k.title, action: #selector(pickSize(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = k.rawValue
            item.state = k == kind ? .on : .off
            m.addItem(item)
        }
        m.addItem(.separator())
        m.addItem(withTitle: "Quit widget", action: #selector(quit), keyEquivalent: "").target = self
        return m
    }

    @objc private func pickSize(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let k = WidgetSize(rawValue: raw) { setSize(k) }
    }
    @objc private func refreshNow() { model.refresh() }
    @objc private func openUsage() { NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/usage")!) }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func woke() { reshow(); model.refresh() }

    @objc private func reshow() {
        guard let w = window, !w.dragging else { return }
        place(animate: false)
        if !w.isVisible || !w.occlusionState.contains(.visible) { w.orderFrontRegardless() }
    }

    /// Opened again from Spotlight or Finder: if it's on a display that's gone or under another widget, bring it to a free cell.
    @objc private func summoned() {
        if !NSScreen.screens.contains(where: { Placement.uuid($0) == anchor.screen }) ||
            Placement.appleWidgets().contains(where: { $0.intersects(target().insetBy(dx: 2, dy: 2)) }) {
            anchor = Placement.snap(target(), kind.size)
            saveAnchor()
        }
        reshow()
        window.orderFrontRegardless()
        window.alphaValue = 0.25
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.6
            window.animator().alphaValue = 1
        }
    }

    @objc private func occlusionChanged() {
        if window.occlusionState.contains(.visible) { model.refreshIfOlder(than: 120) }
    }

    @objc private func screensChanged() {
        // a display came or went: the anchor puts it back on its own display, or the same corner of the main one
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            // Apple's widgets may have moved too: line up with them again
            self.anchor = Placement.snap(self.target(), self.kind.size)
            self.saveAnchor()
            self.reshow()
        }
    }
}

// MARK: - Entry

@main
enum Main {
    @MainActor static func main() {
        let app = NSApplication.shared
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            snapshot(to: args[i + 1], demo: args.contains("--demo"))
            return
        }
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    /// Self-test: fetch once (or use made-up numbers with --demo), print the values and render all three sizes:
    /// <path>-small.png, <path>-medium.png, <path>-large.png.
    @MainActor static func snapshot(to path: String, demo: Bool) {
        let s = demo ? Snapshot.demo() : Fetcher.load()
        for r in s.rows {
            print("\(r.label): \(Int(r.percent.rounded()))%  resets \(r.resetsAt.map { "\($0)" } ?? "-")")
        }
        print("extra usage: \(s.extraEnabled ? (s.extraText ?? "on") : "off")  error: \(s.error ?? "none")")
        let model = Model()
        model.snap = s
        model.now = Date()
        let base = path.hasSuffix(".png") ? String(path.dropLast(4)) : path
        for k in WidgetSize.allCases {
            let view = WidgetView(model: model, kind: k)
                .background(RoundedRectangle(cornerRadius: Grid.radius, style: .continuous).fill(Color(white: 0.11)))
                .overlay(RoundedRectangle(cornerRadius: Grid.radius, style: .continuous).stroke(Color.white.opacity(0.11), lineWidth: 1))
                .padding(Grid.inset)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else {
                print("render failed")
                return
            }
            let out = "\(base)-\(k.rawValue).png"
            try? png.write(to: URL(fileURLWithPath: out))
            print("snapshot: \(out)")
        }
    }
}
