// ClaudeTouchBar: turns the whole Touch Bar into a Claude Code control panel.
//
// - When the front terminal (Terminal, iTerm2, Ghostty, Warp, VS Code, tmux, Xirp, ...) is showing
//   a Claude session, the bar shows that session.
// - When any session needs approval (or finishes a long task) while you are elsewhere, the bar
//   pops up an alert you can act on from any app.
// - Every live session gets a little mascot in a strip; tap one to jump to it.
//
// Data sources (all local):
//   ~/.claude/touchbar/state/<tty>.json             written by ~/.claude/touchbar/hook.sh
//   ~/.claude/touchbar/state/<tty>.statusline.json  written by ~/.claude/touchbar/statusline.sh

import AppKit
import ApplicationServices
import ServiceManagement

// MARK: - Private DFRFoundation functions (looked up at runtime)

private let dfrHandle = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_LAZY)

private func dfrFunction<T>(_ name: String, _ type: T.Type) -> T? {
    guard let handle = dfrHandle, let sym = dlsym(handle, name) else { return nil }
    return unsafeBitCast(sym, to: type)
}

private let setControlStripPresence = dfrFunction(
    "DFRElementSetControlStripPresenceForIdentifier", (@convention(c) (CFString, Bool) -> Void).self)
private let showsCloseBoxWhenFrontMost = dfrFunction(
    "DFRSystemModalShowsCloseBoxWhenFrontMost", (@convention(c) (Bool) -> Void).self)

// MARK: - Palette

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

// MARK: - Config

/// A button you define in the config file. It types `send` into the session (then Enter, unless
/// `enter` is false), or runs `shell` in the session's folder.
struct CustomButton {
    let label: String
    let symbol: String?
    let send: String?
    let enter: Bool
    let shell: String?
}

/// ~/.config/claude-touchbar/config.json. Every key is optional; see config.example.json.
struct Config {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/claude-touchbar/config.json")

    var accent: NSColor?
    var commands = ["clear", "compact", "model", "context", "cost", "resume", "rewind",
                    "memory", "review", "init", "agents", "mcp", "config", "status",
                    "doctor", "help", "exit"]
    var buttons: [CustomButton] = []
    var mainItems = ["usage", "status", "sessions", "stop", "mode", "transcript", "commands", "keys", "model"]
    var statusWidth: CGFloat = 412
    var models: [(String, String)?]?
    var alerts = true
    var doneAlertSeconds: Double = 20
    var ticker = true
    var error: String?

    static func load() -> Config {
        var c = Config()
        guard let data = try? Data(contentsOf: url) else { return c }
        guard let obj = (try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed])) as? [String: Any] else {
            c.error = "config.json isn't valid JSON"
            return c
        }
        if let hex = obj["accent"] as? String, let v = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) {
            c.accent = NSColor(hex: v)
        }
        if let v = obj["commands"] as? [String] { c.commands = v.map { $0.hasPrefix("/") ? String($0.dropFirst()) : $0 } }
        if let v = obj["buttons"] as? [[String: Any]] {
            c.buttons = v.compactMap { b in
                guard let label = b["label"] as? String else { return nil }
                return CustomButton(label: label, symbol: b["symbol"] as? String, send: b["send"] as? String,
                                    enter: b["enter"] as? Bool ?? true, shell: b["shell"] as? String)
            }
        }
        if let v = obj["main"] as? [String] { c.mainItems = v }
        if let v = obj["statusWidth"] as? Double { c.statusWidth = CGFloat(min(max(v, 200), 700)) }
        if let v = obj["models"] as? [Any] {
            c.models = v.map { m in
                if let pair = m as? [String], pair.count == 2 { return (pair[0], pair[1]) }
                if let d = m as? [String: String], let id = d["id"] { return (d["name"] ?? id, id) }
                return nil   // anything else draws the "Older" divider
            }
        }
        if let v = obj["alerts"] as? Bool { c.alerts = v }
        if let v = obj["doneAlertSeconds"] as? Double { c.doneAlertSeconds = v }
        if let v = obj["ticker"] as? Bool { c.ticker = v }
        return c
    }
}

let config = Config.load()

enum Palette {
    static let orange = config.accent ?? NSColor(hex: 0xD97757)
    static let orangeDeep = config.accent?.blended(withFraction: 0.5, of: .black) ?? NSColor(hex: 0x8A4630)
    static let chip = NSColor(hex: 0x2B2321)        // warm charcoal buttons
    static let chipLit = NSColor(hex: 0x4A3A34)     // selected session
    static let pill = NSColor(hex: 0x1E1917)        // status panel
    static let text = NSColor(hex: 0xF5EFEA)
    static let textSoft = NSColor(hex: 0xB9ADA5)
    static let textDim = NSColor(hex: 0x7F736C)
    static let green = NSColor(hex: 0x4FB37E)
    static let greenDeep = NSColor(hex: 0x24694A)
    static let red = NSColor(hex: 0xE0614F)
    static let redDeep = NSColor(hex: 0x7E2E25)
    static let amber = NSColor(hex: 0xF2B44A)
    static let teal = NSColor(hex: 0x5EB8B0)
    static let grey = NSColor(hex: 0x8C827C)
}

let stateDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/touchbar/state")
let terminalID = "com.apple.Terminal"
let itermID = "com.googlecode.iterm2"
let xirpID = "com.spotify.xirp"

/// The Claude Code spinner.
let spinnerFrames = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"]

// MARK: - Shell helpers

@discardableResult
func run(_ path: String, _ args: [String]) -> String? {
    guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return out
}

let tmuxPath: String? = {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return ["\(home)/.local/bin/tmux", "/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
}()

/// Brings a window forward by picking it from the app's Window menu. Unlike AppleScript or
/// AXRaise, this also switches to the window's desktop (Space) when it's on another one.
func raiseViaWindowMenu(app bundleID: String, title: String) {
    guard AXIsProcessTrusted(),
          let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return }
    // Titles read "user — ✳ tab title — running command — size". The spinner glyph and the
    // command change all the time, so compare just the tab title, without symbols.
    func key(_ t: String) -> String {
        let parts = t.components(separatedBy: " — ")
        let part = parts.count >= 3 ? parts[1] : t
        return String(String.UnicodeScalarView(part.unicodeScalars.filter {
            !(0x2190...0x2BFF).contains($0.value) && !$0.properties.isWhitespace }))
    }
    let want = key(title)
    func attr(_ e: AXUIElement, _ a: String) -> AnyObject? {
        var v: AnyObject?
        AXUIElementCopyAttributeValue(e, a as CFString, &v)
        return v
    }
    let ax = AXUIElementCreateApplication(running.processIdentifier)
    guard let bar = attr(ax, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return }
    for top in (attr(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
        guard (attr(top, kAXTitleAttribute) as? String) == "Window" else { continue }
        for menu in (attr(top, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
            for item in (attr(menu, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            where key(attr(item, kAXTitleAttribute) as? String ?? "") == want {
                AXUIElementPerformAction(item, kAXPressAction as CFString)
                return
            }
        }
    }
}

/// Runs AppleScript through osascript, so it is safe off the main thread and can't stall the bar.
@discardableResult
func appleScript(_ source: String) -> String? {
    guard let out = run("/usr/bin/osascript", ["-e", source]) else { return nil }
    let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

func isRunning(_ bundleID: String) -> Bool {
    !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
}

// MARK: - Keys

/// A keystroke the bar can send, either as a real key event to the front app or through tmux.
enum Key {
    case enter, escape, shiftTab, ctrlO, ctrlC, tab, up, down, left, right, paste
    case text(String)

    /// Sends to whatever app is in front. Needs Accessibility permission.
    func post() {
        switch self {
        case .enter: Key.press(36)
        case .escape: Key.press(53)
        case .shiftTab: Key.press(48, .maskShift)
        case .ctrlO: Key.press(31, .maskControl)
        case .ctrlC: Key.press(8, .maskControl)
        case .tab: Key.press(48)
        case .up: Key.press(126)
        case .down: Key.press(125)
        case .left: Key.press(123)
        case .right: Key.press(124)
        case .paste: Key.press(9, .maskCommand)
        case .text(let s): Key.type(s)
        }
    }

    /// Arguments for `tmux send-keys`, or nil if this key can't go through tmux.
    var tmuxArgs: [String]? {
        switch self {
        case .enter: return ["Enter"]
        case .escape: return ["Escape"]
        case .shiftTab: return ["BTab"]
        case .ctrlO: return ["C-o"]
        case .ctrlC: return ["C-c"]
        case .tab: return ["Tab"]
        case .up: return ["Up"]
        case .down: return ["Down"]
        case .left: return ["Left"]
        case .right: return ["Right"]
        case .paste: return nil
        case .text(let s): return ["-l", s]
        }
    }

    private static func press(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        }
    }

    private static func type(_ text: String) {
        let src = CGEventSource(stateID: .hidSystemState)
        for unit in text.utf16 {
            var u = unit
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down)
                e?.flags = []
                e?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &u)
                e?.post(tap: .cghidEventTap)
            }
        }
    }
}

// MARK: - The mascot

/// The Claude Code mascot from the welcome banner, decoded from its block characters
/// ( ▐▛███▜▌ / ▝▜█████▛▘ / ▘▘ ▝▝ ) into an 18-wide pixel grid. The gaps on row 1 are the eyes.
private let mascotBody = [
    "000111111111111000",
    "000110111111011000",
    "011111111111111110",
    "000111111111111000",
]
private let legsStand = "000010100000010100"
private let legsStep = "000001010010100000"

enum Pose { case stand, walk, sleep, wave, jump }

private struct Pixel: Hashable { let x: Int, y: Int }

/// Draws the mascot in a pose. `frame` drives the animation (walking, waving, jumping, blinking,
/// floating z's). Pixels are taller than wide, like the terminal's quarter-block characters.
/// With `extras`, there's room on the right for "z z" (sleeping) or "!" (needs you).
func mascotImage(color: NSColor, pose: Pose, frame: Int, pixel: CGFloat, extras: Bool = true) -> NSImage {
    let pw = pixel, ph = pixel * 1.9
    let cols = extras ? 23 : 18, rows = 6
    let beat = (frame / 3) % 2 == 0

    let top = (pose == .jump && beat) ? 0 : 1
    let armsUp = pose == .wave && beat
    let eyesClosed = pose == .sleep || frame % 32 < 2

    var px = Set<Pixel>()
    for (r, row) in mascotBody.enumerated() {
        for (x, ch) in row.enumerated() where ch == "1" {
            if armsUp && r == 2 && (x == 1 || x == 16) { continue }
            px.insert(Pixel(x: x, y: top + r))
        }
    }
    if eyesClosed { px.insert(Pixel(x: 5, y: top + 1)); px.insert(Pixel(x: 12, y: top + 1)) }
    if armsUp {
        for x in [1, 16] { px.insert(Pixel(x: x, y: top + 1)); px.insert(Pixel(x: x, y: top)) }
    }
    let legs = (pose == .walk && !beat) ? legsStep : legsStand
    for (x, ch) in legs.enumerated() where ch == "1" { px.insert(Pixel(x: x, y: top + 4)) }

    let size = NSSize(width: CGFloat(cols) * pw, height: CGFloat(rows) * ph)
    return NSImage(size: size, flipped: true) { _ in
        color.setFill()
        for p in px {
            NSRect(x: CGFloat(p.x) * pw, y: CGFloat(p.y) * ph, width: pw + 0.01, height: ph + 0.01).fill()
        }
        guard extras else { return true }
        switch pose {
        case .sleep:
            // Two z's drifting up.
            let drift = CGFloat(frame % 24) / 24
            for (i, scale) in [(0, 1.0), (1, 0.7)] {
                let font = NSFont.systemFont(ofSize: ph * 1.5 * scale, weight: .heavy)
                let z = NSAttributedString(string: "z", attributes: [
                    .font: font, .foregroundColor: color.withAlphaComponent(0.55 + 0.3 * CGFloat(1 - i))])
                let x = CGFloat(18 + i * 2) * pw
                let y = CGFloat(2 - i * 2) * ph - drift * ph * 0.8
                z.draw(at: NSPoint(x: x, y: max(0, y)))
            }
        case .wave:
            // A pixel "!" that blinks.
            if beat {
                Palette.amber.setFill()
                for y in [0, 1, 2, 4] {
                    NSRect(x: 20 * pw, y: CGFloat(y + 0) * ph, width: pw * 1.4, height: ph + 0.01).fill()
                }
            }
        default:
            break
        }
        return true
    }
}

// MARK: - Text helpers

func symbol(_ name: String, size: CGFloat = 14, weight: NSFont.Weight = .semibold) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: weight))
}

func attributed(_ parts: [(String, NSColor, NSFont)]) -> NSAttributedString {
    let s = NSMutableAttributedString()
    for (text, color, font) in parts {
        s.append(NSAttributedString(string: text, attributes: [.foregroundColor: color, .font: font]))
    }
    return s
}

func truncated(_ s: NSAttributedString) -> NSAttributedString {
    let m = NSMutableAttributedString(attributedString: s)
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byTruncatingTail
    m.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: m.length))
    return m
}

// MARK: - Buttons

final class ActionButton: NSButton {
    var handler: () -> Void = {}

    convenience init(title: String = "", attributedTitle: NSAttributedString? = nil, symbol name: String? = nil,
                     tint: NSColor = Palette.text, background: NSColor? = Palette.chip,
                     width: CGFloat? = nil, handler: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        self.handler = handler
        self.target = self
        self.action = #selector(fire)
        self.bezelColor = background
        if background == nil { isBordered = false }
        if let name, let img = symbol(name)?.withSymbolConfiguration(.init(paletteColors: [tint])) {
            // Touch Bar buttons ignore contentTintColor, so the colour is baked into the symbol.
            image = img
            imagePosition = title.isEmpty && attributedTitle == nil ? .imageOnly : .imageLeading
        }
        if let attributedTitle {
            self.attributedTitle = attributedTitle
        } else if !title.isEmpty {
            self.attributedTitle = attributed([(title, tint, .systemFont(ofSize: 14, weight: .semibold))])
        }
        if let width { widthAnchor.constraint(equalToConstant: width).isActive = true }
    }

    @objc func fire() { handler() }
}

// MARK: - Background work

/// An agent or command a session started in the background that hasn't reported back yet.
struct BackgroundTask: Equatable {
    let isAgent: Bool
    let label: String
    let started: Double
}

/// What a session's transcript says right now: unfinished background work, and the latest thing
/// Claude wrote. A launch is a tool call with run_in_background; it's finished once a
/// <task-notification> with the same tool-use id appears. Reads only what's new since last time
/// (the last 3 MB on first sight), so a busy session costs almost nothing per refresh.
enum TranscriptWatch {
    struct Entry {
        var offset: UInt64 = 0
        var launches: [(id: String, task: BackgroundTask)] = []
        var finished = Set<String>()
        var said: String?
    }
    nonisolated(unsafe) private static var cache: [String: Entry] = [:]
    private static let tailBytes: UInt64 = 3_000_000
    private static let idPattern = try! NSRegularExpression(pattern: "<tool-use-id>(toolu_[A-Za-z0-9_]+)</tool-use-id>")
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func read(path: String, now: Double) -> (background: [BackgroundTask], said: String?) {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.uint64Value
        else { return ([], nil) }
        var e = cache[path] ?? Entry()
        if size < e.offset { e = Entry() }                      // rewritten: start over
        let first = e.offset == 0
        if size > e.offset, let handle = FileHandle(forReadingAtPath: path) {
            defer { try? handle.close() }
            let start = first && size > tailBytes ? size - tailBytes : e.offset
            try? handle.seek(toOffset: start)
            var data = handle.readDataToEndOfFile()
            // Only whole lines; a half-written last line is read next time.
            if let lastNL = data.lastIndex(of: 0x0A) {
                data = data.prefix(through: lastNL)
                e.offset = start + UInt64(data.count)
            } else {
                data = Data()
            }
            var lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
            if first && start > 0, !lines.isEmpty { lines.removeFirst() }   // probably cut in half
            scan(lines, into: &e, now: now)
        }
        cache[path] = e
        let running = e.launches.filter { !e.finished.contains($0.id) && now - $0.task.started < 6 * 3600 }.map(\.task)
        return (running, e.said)
    }

    private static func scan(_ lines: [Substring], into e: inout Entry, now: Double) {
        for line in lines {
            if line.contains("<tool-use-id>") {
                let text = String(line), ns = text as NSString
                for m in idPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    e.finished.insert(ns.substring(with: m.range(at: 1)))
                }
            }
            let background = line.contains("run_in_background")
            let saysText = line.contains("\"type\":\"text\"")
            guard background || saysText, line.contains("\"assistant\""),
                  let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  obj["type"] as? String == "assistant",
                  let message = obj["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { continue }
            let started = (obj["timestamp"] as? String).flatMap { iso.date(from: $0) }?.timeIntervalSince1970 ?? now
            for c in content {
                if c["type"] as? String == "text", let t = c["text"] as? String, let clean = plain(t) {
                    e.said = clean
                }
                guard c["type"] as? String == "tool_use", let id = c["id"] as? String,
                      let input = c["input"] as? [String: Any], input["run_in_background"] as? Bool == true else { continue }
                let name = c["name"] as? String ?? ""
                var label = (input["description"] as? String) ?? (input["command"] as? String) ?? name
                if label.count > 60 { label = String(label.prefix(59)) + "…" }
                e.launches.append((id, BackgroundTask(isAgent: name != "Bash", label: label, started: started)))
            }
        }
        if e.launches.count > 200 { e.launches.removeFirst(e.launches.count - 200) }
    }

    /// Claude's markdown as one plain line for the ticker.
    private static func plain(_ s: String) -> String? {
        var t = s.replacingOccurrences(of: "```[\\s\\S]*?```", with: " ", options: .regularExpression)
        for mark in ["**", "__", "`", "#"] { t = t.replacingOccurrences(of: mark, with: "") }
        t = t.replacingOccurrences(of: "\\[([^\\]]*)\\]\\([^)]*\\)", with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return nil }
        return t.count > 400 ? String(t.prefix(399)) + "…" : t
    }
}

// MARK: - Status of one session

struct Question: Equatable {
    let text: String
    let header: String
    let multi: Bool
    let options: [String]
}

struct Status: Equatable {
    enum Kind { case ready, busy, asking, waiting, done }

    var questions: [Question] = []   // Claude is asking you these (AskUserQuestion)
    var isPlan = false               // Claude wants a plan approved (ExitPlanMode)
    var usage: String?               // e.g. "7d 10%"
    var usagePct: Double = 0

    var kind: Kind = .ready
    var title = "Ready"
    var detail = ""
    var elapsed: String?
    var turnSeconds: Double = 0
    var name = ""
    var mode: String?
    var context: Double?     // 0...100
    var cost: Double?
    var model: String?       // e.g. "Opus 5.5"
    var modelID: String?     // e.g. "claude-opus-5-5"
    var effort: String?      // e.g. "medium"
    var said: String?        // the latest thing Claude wrote, for the ticker
    var added = 0            // lines added / removed this session
    var removed = 0

    var accent: NSColor {
        switch kind {
        case .busy: return Palette.orange
        case .asking, .waiting: return Palette.amber
        case .done: return Palette.green
        case .ready: return Palette.grey
        }
    }

    var modeColor: NSColor {
        switch mode {
        case "plan": return Palette.teal
        case "bypass": return Palette.red
        case "…": return Palette.textDim
        default: return Palette.orange
        }
    }

    init() {}

    init(state: [String: Any]?, line: [String: Any]?, name: String, now: Double,
         background: [BackgroundTask] = [], said: String? = nil) {
        self.name = name
        self.said = said
        let event = state?["event"] as? String ?? "SessionStart"
        let tool = state?["tool"] as? String
        let message = (state?["message"] as? String) ?? ""
        let since = state?["since"] as? Double
        let at = state?["at"] as? Double
        var info = (state?["detail"] as? String) ?? ""
        if ["Read", "Edit", "Write", "NotebookEdit"].contains(tool ?? ""), !info.isEmpty {
            info = (info as NSString).lastPathComponent
        }

        switch state?["mode"] as? String {
        case "acceptEdits": mode = "accept edits"
        case "bypassPermissions": mode = "bypass"
        case "plan": mode = "plan"
        case "auto": mode = "auto"
        case "dontAsk": mode = "don't ask"
        default: mode = nil
        }

        if let cw = line?["context_window"] as? [String: Any], let pct = cw["used_percentage"] as? Double {
            context = pct
        }
        if let c = line?["cost"] as? [String: Any] {
            cost = c["total_cost_usd"] as? Double
            added = c["total_lines_added"] as? Int ?? 0
            removed = c["total_lines_removed"] as? Int ?? 0
        }
        if let m = line?["model"] as? [String: Any] {
            model = m["display_name"] as? String
            modelID = m["id"] as? String
        }
        if let e = line?["effort"] as? [String: Any] { effort = e["level"] as? String }

        switch event {
        case "UserPromptSubmit", "PostToolUse":
            kind = .busy; title = "Thinking"
        case "PreToolUse":
            kind = .busy; title = tool ?? "Working"; detail = info
        case "PreCompact":
            kind = .busy; title = "Compacting"
        case "PermissionRequest":
            kind = .asking; title = "Allow \(tool ?? "this")?"; detail = info
        case "Notification":
            if message.localizedCaseInsensitiveContains("permission") {
                kind = .asking; title = "Needs approval"; detail = message
            } else {
                kind = .waiting; title = "Waiting for you"
            }
        case "Stop":
            kind = .done; title = "Done"
        default:
            kind = .ready; title = "Ready"
        }

        // Questions and plan approval get their own buttons instead of Allow / Deny.
        if event == "PreToolUse" || event == "PermissionRequest" {
            if tool == "AskUserQuestion", let qs = state?["questions"] as? [[String: Any]], !qs.isEmpty {
                questions = qs.map {
                    Question(text: $0["q"] as? String ?? "", header: $0["h"] as? String ?? "",
                             multi: $0["multi"] as? Bool ?? false, options: $0["options"] as? [String] ?? [])
                }
                kind = .asking
                title = questions[0].header.isEmpty ? "Question" : questions[0].header
                detail = questions[0].text
            } else if tool == "ExitPlanMode" {
                kind = .asking; isPlan = true
                title = "Plan ready"; detail = "approve it to start, or keep planning"
            }
        }

        // Usage limits: show whichever window is most used.
        if let limits = line?["rate_limits"] as? [String: Any] {
            let names = ["five_hour": "5h", "seven_day": "7d", "seven_day_opus": "7d Opus", "seven_day_sonnet": "7d Sonnet"]
            var best: (String, Double)?
            for (key, value) in limits {
                guard let pct = (value as? [String: Any])?["used_percentage"] as? Double else { continue }
                if best == nil || pct > best!.1 { best = (names[key] ?? key, pct) }
            }
            if let best { usage = "\(best.0) \(Int(best.1))%"; usagePct = best.1 }
        }

        // Background agents and commands still running. If Claude has finished its own turn,
        // it's really waiting on them.
        var backgroundSince: Double?
        if !background.isEmpty {
            let agentCount = background.filter(\.isAgent).count
            let commandCount = background.count - agentCount
            var parts: [String] = []
            if agentCount > 0 { parts.append(agentCount == 1 ? "1 agent" : "\(agentCount) agents") }
            if commandCount > 0 { parts.append(commandCount == 1 ? "1 command" : "\(commandCount) commands") }
            backgroundSince = background.map(\.started).min()
            switch kind {
            case .done, .ready, .waiting:
                kind = .busy
                title = "Waiting on " + parts.joined(separator: ", ")
                detail = background.map(\.label).joined(separator: " · ")
            case .busy:
                title += " · \(background.count) in background"
            case .asking:
                break
            }
        }

        // The ticker: when there's no tool detail, show the latest thing Claude wrote.
        if config.ticker, detail.isEmpty, let said, kind == .busy || kind == .done || kind == .waiting {
            detail = said
        }

        func clock(_ seconds: Double) -> String {
            let s = max(0, Int(seconds))
            return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                             : String(format: "%d:%02d", s / 60, s % 60)
        }
        if let since {
            if kind == .busy { elapsed = clock(now - (title.hasPrefix("Waiting on") ? (backgroundSince ?? since) : since)) }
            if kind == .done, let at { turnSeconds = at - since; elapsed = clock(turnSeconds) }
        }
    }
}

// MARK: - Sessions

struct Session {
    let tty: String
    var pid = 0
    var app: String?            // bundle id of the app showing it (Terminal, iTerm2, Ghostty, ...)
    var isXirp = false
    var xirpSession: String?
    var tmuxSocket: String?     // set when it runs inside tmux: keys go straight to its pane
    var tmuxPane: String?
    var tmuxPaneTTY: String?
    var tmuxClient: String?     // tty of a terminal attached to that tmux session, if any
    var status = Status()
    var at: Double = 0          // last hook event
    var promptAt: Double = 0    // last prompt you sent
    var viewedAt: Double = 0    // last time Xirp showed this chat
    var cwd = ""
    var pr: PRInfo?

    var alertKey: String { "\(tty)-\(Int(at))" }
}

/// A tmux pane or attached client, from `tmux list-panes` / `list-clients`.
private struct TmuxPane { let socket: String; let id: String; let session: String }
private struct TmuxClient { let socket: String; let pid: Int; let tty: String; let session: String; let paneTTY: String }

let demoMode = CommandLine.arguments.contains { $0.hasPrefix("--demo") }

/// Made-up sessions for screenshots: `--demo`, `--demo-alert`, `--demo-question`.
/// `--demo-tour=<epoch>` plays a scripted story starting at that time, for recording a video.
enum Demo {
    static let tourStart: Double? = CommandLine.arguments
        .first { $0.hasPrefix("--demo-tour=") }.flatMap { Double($0.dropFirst(12)) }

    /// The page the tour shows at time t.
    static func tourPage(_ t: Double) -> Controller.Page {
        switch t {
        case 19..<23: return .sessions
        case 23..<26.5: return .models
        case 26.5..<29: return .effort
        default: return .main
        }
    }

    static func tour(now: Double, start: Double) -> [Session] {
        let t = now - start
        let tt = min(max(t, 0), 33)
        var line: [String: Any] = [:]
        line["context_window"] = ["used_percentage": 22.0 + tt * 0.6]
        let added: Int = 120 + Int(tt * 6.5), removed: Int = 14 + Int(tt * 0.9)
        line["cost"] = ["total_cost_usd": 1.12 + tt * 0.031, "total_lines_added": added, "total_lines_removed": removed] as [String: Any]
        line["model"] = t >= 26 ? ["display_name": "Sonnet 5.5", "id": "claude-sonnet-5-5"]
                                : ["display_name": "Opus 5.5", "id": "claude-opus-5-5"]
        line["effort"] = ["level": t >= 28.6 ? "high" : "medium"]
        line["rate_limits"] = ["seven_day": ["used_percentage": 23.0]]
        func make(_ tty: String, _ name: String, _ state: [String: Any], said: String? = nil,
                  pr: PRInfo? = nil, bg: [BackgroundTask] = []) -> Session {
            var s = Session(tty: tty)
            s.app = terminalID
            s.cwd = "/Users/you/code/" + name
            s.status = Status(state: state, line: line, name: name, now: now, background: bg, said: said)
            s.at = state["at"] as? Double ?? now
            s.pr = pr
            return s
        }
        let since = start - 41
        var main: [String: Any] = ["event": "PostToolUse", "mode": "acceptEdits", "since": since, "at": now - 1]
        var said = "I'll add a ticker that scrolls my latest message under the status, so you can follow along from any app."
        switch t {
        case ..<3: break
        case 3..<6: main["event"] = "PreToolUse"; main["tool"] = "Edit"; main["detail"] = "Sources/StatusPill.swift"
        case 6..<29: main["event"] = "PreToolUse"; main["tool"] = "Bash"; main["detail"] = "swift build -c release"
            said = "Building the app to check the ticker renders on the bar."
        default: main["event"] = "Stop"; main["at"] = start + 29
            said = "Done. The ticker scrolls under the status, tests pass, and PR #42 is green."
        }
        var other: [String: Any] = ["event": "PostToolUse", "since": start - 20, "at": now - 1]
        switch t {
        case 9..<12.8:
            other = ["event": "PermissionRequest", "tool": "Bash", "detail": "npm test -- --coverage", "since": start - 20, "at": start + 9]
        case 14..<17.8:
            other = ["event": "PreToolUse", "tool": "AskUserQuestion", "since": start - 20, "at": start + 14,
                     "questions": [["q": "Which database should the cache use?", "h": "Database", "multi": false,
                                    "options": ["Redis", "SQLite", "In memory"]]]]
        default: break
        }
        return [
            make("demo1", "touchbar-app", main, said: said,
                 pr: PRInfo(number: 42, url: "", state: "OPEN", checks: t >= 29 ? .passing : .pending)),
            make("demo2", "api-server", other, said: "Running the test suite with coverage."),
            make("demo3", "docs-site", ["event": "Stop", "since": now - 300, "at": now - 60],
                 said: "Rebuilt the docs and fixed three broken links."),
            make("demo4", "data-pipeline", ["event": "Stop", "since": now - 900, "at": now - 800],
                 bg: [BackgroundTask(isAgent: true, label: "Explore: find slow queries", started: now - 95)]),
        ]
    }

    static func sessions(now: Double) -> [Session] {
        if let start = tourStart { return tour(now: now, start: start) }
        let args = CommandLine.arguments
        let line: [String: Any] = [
            "context_window": ["used_percentage": 38.0],
            "cost": ["total_cost_usd": 2.41, "total_lines_added": 318, "total_lines_removed": 42],
            "model": ["display_name": "Opus 5.5", "id": "claude-opus-5-5"],
            "effort": ["level": "high"],
            "rate_limits": ["seven_day": ["used_percentage": 23.0], "five_hour": ["used_percentage": 9.0]],
        ]
        func make(_ tty: String, _ name: String, _ state: [String: Any], said: String? = nil,
                  pr: PRInfo? = nil, bg: [BackgroundTask] = []) -> Session {
            var s = Session(tty: tty)
            s.app = terminalID
            s.cwd = "/Users/you/code/" + name
            s.status = Status(state: state, line: line, name: name, now: now, background: bg, said: said)
            s.at = state["at"] as? Double ?? now
            s.pr = pr
            return s
        }
        let main = make("demo1", "touchbar-app",
            ["event": "PostToolUse", "mode": "acceptEdits", "since": now - 154, "at": now - 2],
            said: "The ticker now scrolls Claude's latest message under the status, and the installer merges hooks into settings.json without touching your own.",
            pr: PRInfo(number: 42, url: "", state: "OPEN", checks: .passing))
        var asking: [String: Any] = ["event": "PermissionRequest", "tool": "Bash", "detail": "npm test -- --coverage",
                                     "since": now - 40, "at": now - 3]
        if args.contains("--demo-question") {
            asking = ["event": "PreToolUse", "tool": "AskUserQuestion", "since": now - 40, "at": now - 3,
                      "questions": [["q": "Which database should the cache use?", "h": "Database", "multi": false,
                                     "options": ["Redis", "SQLite", "In memory"]]]]
        }
        return [
            main,
            make("demo2", "api-server", asking),
            make("demo3", "docs-site", ["event": "Stop", "since": now - 300, "at": now - 60],
                 said: "Rebuilt the docs and fixed three broken links."),
            make("demo4", "data-pipeline", ["event": "Stop", "since": now - 900, "at": now - 800], said: nil,
                 bg: [BackgroundTask(isAgent: true, label: "Explore: find slow queries", started: now - 95)]),
        ]
    }
}

/// Finds every running Claude session and what it's doing.
enum Scanner {
    static func scan(now: Double) -> [Session] {
        if demoMode { return Demo.sessions(now: now) }
        // 1. All processes, to find claude and its ancestors.
        guard let ps = run("/bin/ps", ["-axo", "pid=,ppid=,tty=,comm="]) else { return [] }
        var ttyOf: [Int: String] = [:], parentOf: [Int: Int] = [:]
        var claudes: [(pid: Int, tty: String)] = []
        for line in ps.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count == 4, let pid = Int(parts[0]), let ppid = Int(parts[1]) else { continue }
            let tty = String(parts[2])
            ttyOf[pid] = tty; parentOf[pid] = ppid
            if (parts[3].trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent == "claude", tty != "??" {
                claudes.append((pid, tty))
            }
        }

        /// The GUI app a process runs under: the first ancestor that is a running application.
        var appCache: [Int: String?] = [:]
        func appOf(_ pid: Int) -> String? {
            var chain: [Int] = []
            var p = pid, found: String?? = nil
            while p > 1, chain.count < 40 {
                if let cached = appCache[p] { found = cached; break }
                chain.append(p)
                // Skip helper processes (VS Code's terminal runs under "Code Helper"), keep climbing.
                if let id = NSRunningApplication(processIdentifier: pid_t(p))?.bundleIdentifier,
                   !id.lowercased().contains("helper") { found = id; break }
                guard let parent = parentOf[p] else { break }
                p = parent
            }
            let result = found ?? nil
            for c in chain { appCache[c] = result }
            return result
        }

        let states = Dictionary(uniqueKeysWithValues: claudes.map { ($0.tty, readJSON("\($0.tty).json")) })

        // 2. tmux: every pane and attached client, on the default socket and any a hook reported.
        var sockets = ["/private/tmp/tmux-\(getuid())/default"]
        for st in states.values { if let sock = st?["tmuxSocket"] as? String, !sockets.contains(sock) { sockets.append(sock) } }
        var panes: [String: TmuxPane] = [:]       // pane tty -> pane
        var clients: [TmuxClient] = []
        if let tmux = tmuxPath {
            for sock in sockets where FileManager.default.fileExists(atPath: sock) {
                if let out = run(tmux, ["-S", sock, "list-panes", "-a", "-F", "#{pane_tty} #{pane_id} #{session_name}"]) {
                    for line in out.split(separator: "\n") {
                        let f = line.split(separator: " ", maxSplits: 2)
                        guard f.count == 3 else { continue }
                        panes[(String(f[0]) as NSString).lastPathComponent] = TmuxPane(socket: sock, id: String(f[1]), session: String(f[2]))
                    }
                }
                if let out = run(tmux, ["-S", sock, "list-clients", "-F", "#{client_pid} #{client_tty} #{pane_tty} #{session_name}"]) {
                    for line in out.split(separator: "\n") {
                        let f = line.split(separator: " ", maxSplits: 3)
                        guard f.count == 4, let pid = Int(f[0]) else { continue }
                        clients.append(TmuxClient(socket: sock, pid: pid, tty: (String(f[1]) as NSString).lastPathComponent,
                                                  session: String(f[3]), paneTTY: (String(f[2]) as NSString).lastPathComponent))
                    }
                }
            }
        }

        let viewed = isRunning(xirpID) ? xirpLastViewed() : [:]

        // 3. Put it together.
        var seen = Set<String>()
        var sessions: [Session] = []
        for c in claudes where !seen.contains(c.tty) {
            seen.insert(c.tty)
            var s = Session(tty: c.tty)
            s.pid = c.pid
            let state = states[c.tty] ?? nil
            let line = readJSON("\(c.tty).statusline.json")

            // In tmux? claude owns the pane, or sits one level below a wrapper that does (Xirp).
            let parentTTY = parentOf[c.pid].flatMap { ttyOf[$0] }
            let paneTTY = panes[c.tty] != nil ? c.tty : parentTTY.flatMap { panes[$0] != nil ? $0 : nil }
            if let paneTTY, let pane = panes[paneTTY] {
                s.tmuxPaneTTY = paneTTY
                s.tmuxSocket = pane.socket
                s.tmuxPane = pane.id
                if pane.session.hasPrefix("xirp-") {
                    s.isXirp = true
                    s.xirpSession = String(pane.session.dropFirst(5))
                }
                if let client = clients.first(where: { $0.socket == pane.socket && $0.session == pane.session }) {
                    s.tmuxClient = client.tty
                    s.app = appOf(client.pid)
                }
            } else if state?["host"] as? String == "xirp" {
                s.isXirp = true
                s.xirpSession = state?["xirpSession"] as? String
                s.tmuxSocket = state?["tmuxSocket"] as? String
                s.tmuxPane = state?["tmuxPane"] as? String
            }
            if s.isXirp { s.app = xirpID }
            if s.app == nil { s.app = appOf(c.pid) }

            let cwd = (state?["cwd"] as? String) ?? (line?["cwd"] as? String) ?? ""
            s.cwd = cwd
            let named = (line?["session_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let name = named ?? (cwd.isEmpty ? c.tty : (cwd as NSString).lastPathComponent)

            let transcript = (line?["transcript_path"] as? String).map { TranscriptWatch.read(path: $0, now: now) }
            s.status = Status(state: state, line: line, name: name, now: now,
                              background: transcript?.background ?? [], said: transcript?.said)
            s.at = state?["at"] as? Double ?? 0
            s.promptAt = state?["promptAt"] as? Double ?? 0
            if let id = s.xirpSession { s.viewedAt = viewed[id] ?? 0 }
            sessions.append(s)
        }
        return sessions.sorted { $0.tty.localizedStandardCompare($1.tty) == .orderedAscending }
    }

    /// The tty of the selected tab in Terminal or iTerm2, when one of them is in front.
    static func frontTTY(app: String?) -> String? {
        let script: String
        switch app {
        case terminalID: script = "tell application id \"\(terminalID)\" to get tty of selected tab of front window"
        case itermID: script = "tell application id \"\(itermID)\" to get tty of current session of current window"
        default: return nil
        }
        return appleScript(script).map { ($0 as NSString).lastPathComponent }
    }

    /// Title of an app's focused window, through Accessibility. Terminals put the running
    /// program's title there, which helps pick the right Claude session in apps without tab APIs.
    static func focusedWindowTitle(pid: pid_t) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        var window: AnyObject?, title: AnyObject?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let w = window, CFGetTypeID(w) == AXUIElementGetTypeID() else { return nil }
        AXUIElementCopyAttributeValue(w as! AXUIElement, kAXTitleAttribute as CFString, &title)
        return title as? String
    }

    /// For each attached tmux client: its tty and the tty of the pane it's showing.
    static func tmuxClientPanes(sockets: Set<String>) -> [String: String] {
        guard let tmux = tmuxPath else { return [:] }
        var out: [String: String] = [:]
        for sock in sockets {
            guard let text = run(tmux, ["-S", sock, "list-clients", "-F", "#{client_tty} #{pane_tty}"]) else { continue }
            for line in text.split(separator: "\n") {
                let f = line.split(separator: " ")
                guard f.count == 2 else { continue }
                out[(String(f[0]) as NSString).lastPathComponent] = (String(f[1]) as NSString).lastPathComponent
            }
        }
        return out
    }

    /// When Xirp last showed each chat, from the `sessionLastViewedAt` map Xirp keeps in its
    /// Local Storage. Xirp updates it as you switch chats. Returns seconds, keyed by session id.
    static func xirpLastViewed() -> [String: Double] {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Xirp/Local Storage/leveldb")
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [:] }
        let logs = files.filter { $0.pathExtension == "log" || $0.pathExtension == "ldb" }.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        let marker = "sessionLastViewedAt\":{"
        for file in logs.prefix(4) {
            guard let data = try? Data(contentsOf: file),
                  let text = String(data: data, encoding: .isoLatin1) else { continue }
            // Newest copy is last in the file; fall back to earlier copies if one is split.
            var searchEnd = text.endIndex
            while let r = text.range(of: marker, options: .backwards, range: text.startIndex..<searchEnd) {
                searchEnd = r.lowerBound
                let start = text.index(before: r.upperBound)          // the "{"
                guard let close = text[start...].firstIndex(of: "}") else { continue }
                let json = String(text[start...close])
                if let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Double] {
                    return obj.mapValues { $0 / 1000 }
                }
            }
        }
        return [:]
    }

    static func readJSON(_ file: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent(file)) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

}

// MARK: - Xirp's open chat

/// Reads which chat Xirp has open from its window, through Accessibility. The open chat's header
/// has an image labelled "Worktree <folder>", where <folder> is that session's worktree folder.
enum XirpWindow {
    nonisolated(unsafe) private static var enabledFor: pid_t = 0

    static func openWorktree() -> String? {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: xirpID).first else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        if enabledFor != app.processIdentifier {
            // Electron only exposes its web content once an assistive app asks for it.
            AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            enabledFor = app.processIdentifier
        }
        var visited = 0
        func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
            var v: AnyObject?
            AXUIElementCopyAttributeValue(e, name as CFString, &v)
            return v
        }
        func search(_ e: AXUIElement, depth: Int) -> String? {
            visited += 1
            if visited > 4000 || depth > 40 { return nil }
            for key in ["AXDescription", "AXTitle"] {
                if let t = attr(e, key) as? String, t.hasPrefix("Worktree ") { return String(t.dropFirst(9)) }
            }
            for child in (attr(e, "AXChildren") as? [AXUIElement]) ?? [] {
                if let found = search(child, depth: depth + 1) { return found }
            }
            return nil
        }
        guard let window = (attr(root, "AXFocusedWindow") ?? attr(root, "AXMainWindow")) else { return nil }
        return search(window as! AXUIElement, depth: 0)
    }
}

// MARK: - Pull requests

/// The pull request for a session's branch and the state of its checks, from `gh`.
struct PRInfo: Equatable {
    enum Checks { case passing, failing, pending, none }
    let number: Int
    let url: String
    let state: String     // OPEN, MERGED, CLOSED
    let checks: Checks
}

/// Looks up each session folder's PR with `gh pr view` in the background, at most once a minute.
final class PRWatch {
    private let queue = DispatchQueue(label: "local.claudetouchbar.pr")
    private var cache: [String: (at: Date, info: PRInfo?)] = [:]
    private var inFlight = Set<String>()
    private let gh: String? = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/gh", "/opt/homebrew/bin/gh", "/usr/local/bin/gh"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    /// Cached answer for a folder (main thread). Starts a refresh when it's over a minute old.
    func info(for cwd: String) -> PRInfo? {
        guard !cwd.isEmpty, let gh else { return nil }
        let entry = cache[cwd]
        if (entry == nil || Date().timeIntervalSince(entry!.at) > 60), !inFlight.contains(cwd) {
            inFlight.insert(cwd)
            queue.async { [weak self] in
                let info = PRWatch.fetch(gh: gh, cwd: cwd)
                DispatchQueue.main.async {
                    self?.cache[cwd] = (Date(), info)
                    self?.inFlight.remove(cwd)
                }
            }
        }
        return entry?.info
    }

    private static func fetch(gh: String, cwd: String) -> PRInfo? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: gh)
        p.arguments = ["pr", "view", "--json", "number,url,state,statusCheckRollup"]
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "")
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let number = obj["number"] as? Int else { return nil }
        let rollup = obj["statusCheckRollup"] as? [[String: Any]] ?? []
        let failed: Set<String> = ["FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE", "ERROR"]
        let waiting: Set<String> = ["IN_PROGRESS", "QUEUED", "PENDING", "WAITING", "REQUESTED", "EXPECTED"]
        var checks = PRInfo.Checks.none
        if rollup.contains(where: { failed.contains($0["conclusion"] as? String ?? "") || failed.contains($0["state"] as? String ?? "") }) {
            checks = .failing
        } else if rollup.contains(where: { waiting.contains($0["status"] as? String ?? "") || waiting.contains($0["state"] as? String ?? "") }) {
            checks = .pending
        } else if !rollup.isEmpty {
            checks = .passing
        }
        return PRInfo(number: number, url: obj["url"] as? String ?? "", state: obj["state"] as? String ?? "OPEN", checks: checks)
    }
}

// MARK: - Status pill

/// The rounded status panel: state glyph, what's happening, then name, time, cost, mode,
/// and a thin context-window meter along the bottom edge.
final class StatusPill: NSView {
    var status = Status() { didSet { if status != oldValue { needsDisplay = true } } }
    var prefix: String? { didSet { if prefix != oldValue { needsDisplay = true } } }
    var frameIndex = 0 { didSet { if status.kind != .done || scrolling { needsDisplay = true } } }
    private var scrolling = false
    var onTap: (() -> Void)?
    var pr: PRInfo? { didSet { if pr != oldValue { needsDisplay = true } } }
    var onPRTap: ((PRInfo) -> Void)?
    private var prRect = NSRect.zero
    private var widthConstraint: NSLayoutConstraint!

    init(width: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 30))
        translatesAutoresizingMaskIntoConstraints = false
        widthConstraint = widthAnchor.constraint(equalToConstant: width)
        widthConstraint.isActive = true
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        let tap = NSClickGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.allowedTouchTypes = .direct
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError() }

    var width: CGFloat {
        get { widthConstraint.constant }
        set { if abs(widthConstraint.constant - newValue) > 0.5 { widthConstraint.constant = newValue } }
    }

    @objc private func tapped(_ g: NSClickGestureRecognizer) {
        if let pr, prRect.insetBy(dx: -6, dy: -6).contains(g.location(in: self)) {
            onPRTap?(pr)
        } else {
            onTap?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let s = status
        let r = bounds.insetBy(dx: 1, dy: 1)
        let shape = NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8)

        let tint: CGFloat = s.kind == .asking ? 0.22 : (s.kind == .done ? 0.10 : 0.06)
        let fill = Palette.pill.blended(withFraction: tint, of: s.accent) ?? Palette.pill
        fill.setFill()
        shape.fill()

        // Context meter along the bottom, clipped to the pill.
        if let ctx = s.context {
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            let meter = ctx >= 85 ? Palette.red : (ctx >= 65 ? Palette.amber : Palette.orange)
            Palette.text.withAlphaComponent(0.06).setFill()
            NSRect(x: r.minX, y: r.minY, width: r.width, height: 2.5).fill()
            meter.withAlphaComponent(0.85).setFill()
            NSRect(x: r.minX, y: r.minY, width: r.width * CGFloat(min(ctx, 100)) / 100, height: 2.5).fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        s.accent.withAlphaComponent(s.kind == .ready ? 0.25 : 0.55).setStroke()
        shape.lineWidth = 1
        shape.stroke()

        // With a ticker, the pill has two rows: status on top, Claude's latest words scrolling below.
        let asking = s.kind == .asking
        let twoRow = config.ticker && !asking && prefix == nil && !s.detail.isEmpty
        let cy = twoRow ? r.midY + 6.5 : r.midY          // centre of the status row
        let big: CGFloat = twoRow ? 13 : 14, small: CGFloat = twoRow ? 11 : 12

        func draw(_ text: NSAttributedString, x: CGFloat) {
            text.draw(at: NSPoint(x: x, y: cy - text.size().height / 2 + 0.5))
        }

        // Left: state glyph, centred on the whole pill.
        var x = r.minX + 11
        var glyphColor = s.accent
        let glyph: String
        switch s.kind {
        case .busy: glyph = spinnerFrames[frameIndex % spinnerFrames.count]
        case .asking:
            glyph = "?"
            glyphColor = s.accent.withAlphaComponent(frameIndex / 4 % 2 == 0 ? 1 : 0.45)
        case .waiting:
            glyph = "●"
            glyphColor = s.accent.withAlphaComponent(frameIndex / 4 % 2 == 0 ? 1 : 0.35)
        case .done: glyph = "✓"
        case .ready: glyph = "✻"
        }
        let glyphText = attributed([(glyph, glyphColor, .systemFont(ofSize: 17, weight: .bold))])
        glyphText.draw(at: NSPoint(x: x + (16 - glyphText.size().width) / 2, y: r.midY - glyphText.size().height / 2 + 0.5))
        x += 24
        let textLeft = x

        // Right: mode badge, cost, lines changed, elapsed time, PR, name.
        var right = r.maxX - 8
        // Right-side extras only go in if the status title keeps at least this much room.
        let titleRoom: CGFloat = 120
        func fits(_ w: CGFloat) -> Bool { right - w - 10 >= x + titleRoom }
        if let mode = s.mode, !asking {
            let label = attributed([(mode.uppercased(), s.modeColor, .systemFont(ofSize: twoRow ? 9 : 10, weight: .bold))])
            let size = label.size()
            let h: CGFloat = twoRow ? 13 : 18
            let badge = NSRect(x: right - size.width - (twoRow ? 10 : 14), y: cy - h / 2, width: size.width + (twoRow ? 10 : 14), height: h)
            let capsule = NSBezierPath(roundedRect: badge, xRadius: h / 2, yRadius: h / 2)
            s.modeColor.withAlphaComponent(0.16).setFill(); capsule.fill()
            s.modeColor.withAlphaComponent(0.6).setStroke(); capsule.lineWidth = 1; capsule.stroke()
            label.draw(at: NSPoint(x: badge.minX + (twoRow ? 5 : 7), y: badge.midY - size.height / 2))
            right = badge.minX - 10
        }
        if let cost = s.cost, cost > 0, !asking,
           case let t = attributed([(String(format: "$%.2f", cost), Palette.textDim,
                                     .monospacedDigitSystemFont(ofSize: small, weight: .medium))]),
           fits(t.size().width) {
            right -= t.size().width
            draw(t, x: right)
            right -= 10
        }
        if s.added + s.removed > 0, !asking,
           case let t = attributed([("+\(s.added)", Palette.green, .monospacedDigitSystemFont(ofSize: small - 1, weight: .semibold)),
                                    (" −\(s.removed)", Palette.red, .monospacedDigitSystemFont(ofSize: small - 1, weight: .semibold))]),
           fits(t.size().width) {
            right -= t.size().width
            draw(t, x: right)
            right -= 10
        }
        if let elapsed = s.elapsed {
            let t = attributed([(elapsed, Palette.textSoft, .monospacedDigitSystemFont(ofSize: big - 1, weight: .medium))])
            right -= t.size().width
            draw(t, x: right)
            right -= 10
        }
        prRect = .zero
        if let pr {
            let (mark, color): (String, NSColor) = {
                switch (pr.state, pr.checks) {
                case ("MERGED", _): return (" merged", Palette.teal)
                case ("CLOSED", _): return (" closed", Palette.textDim)
                case (_, .passing): return (" ✓", Palette.green)
                case (_, .failing): return (" ✗", Palette.red)
                case (_, .pending): return (" ●", Palette.amber)
                default: return ("", Palette.textSoft)
                }
            }()
            let t = attributed([("#\(pr.number)", Palette.textSoft, .monospacedDigitSystemFont(ofSize: small, weight: .semibold)),
                                (mark, color, .systemFont(ofSize: small, weight: .bold))])
            if fits(t.size().width) {
                right -= t.size().width
                draw(t, x: right)
                prRect = NSRect(x: right, y: r.minY, width: t.size().width, height: r.height)
                right -= 10
            }
        }
        if !s.name.isEmpty {
            let p = attributed([(s.name, Palette.textDim, .systemFont(ofSize: small, weight: .medium))])
            let w = min(p.size().width, asking ? 90 : 150, max(0, right - 10 - x - titleRoom))
            if w >= 40 {
                let rect = NSRect(x: right - w, y: cy - p.size().height / 2 + 0.5, width: w, height: p.size().height)
                truncated(p).draw(in: rect)
                right = rect.minX - 12
            }
        }

        // Middle: optional prefix (alerts), title, and the detail inline when there's one row.
        if let prefix {
            let t = attributed([(prefix, s.accent, .systemFont(ofSize: big, weight: .bold))])
            let w = min(t.size().width, max(0, right - x))
            truncated(t).draw(in: NSRect(x: x, y: cy - t.size().height / 2 + 0.5, width: w, height: t.size().height))
            x += w + 6
        }
        let title = attributed([(s.title, Palette.text, .systemFont(ofSize: big, weight: .semibold))])
        let tw = min(title.size().width, max(0, right - x))
        truncated(title).draw(in: NSRect(x: x, y: cy - title.size().height / 2 + 0.5,
                                         width: tw, height: title.size().height))
        x += tw + 8

        scrolling = false
        guard !s.detail.isEmpty else { return }
        let detailFont: NSFont = twoRow ? .systemFont(ofSize: 11, weight: .regular)
                                        : .monospacedSystemFont(ofSize: 12, weight: .regular)
        let d = attributed([(s.detail, Palette.textSoft, detailFont)])
        let box = twoRow
            ? NSRect(x: textLeft, y: r.midY - 7.5 - d.size().height / 2 + 0.5, width: r.maxX - 10 - textLeft, height: d.size().height)
            : NSRect(x: x, y: r.midY - d.size().height / 2 + 0.5, width: right - x, height: d.size().height)
        guard box.width > 30 else { return }
        if config.ticker, d.size().width > box.width + 4 {
            // Too long: scroll it like a ticker, pausing briefly at the start of each pass.
            scrolling = true
            let gap: CGFloat = 48, speed: CGFloat = 3.5, pause = 14
            let loop = d.size().width + gap
            let cycle = Int(loop / speed) + pause
            let offset = CGFloat(max(0, frameIndex % cycle - pause)) * speed
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: box).addClip()
            d.draw(at: NSPoint(x: box.minX - offset, y: box.minY))
            d.draw(at: NSPoint(x: box.minX - offset + loop, y: box.minY))
            NSGradient(starting: fill.withAlphaComponent(0), ending: fill)?
                .draw(in: NSRect(x: box.maxX - 20, y: box.minY, width: 20, height: box.height), angle: 0)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            truncated(d).draw(in: box)
        }
    }
}

// MARK: - Controller

final class Controller: NSObject, NSTouchBarDelegate {
    enum Page { case main, commands, keys, sessions, models, effort }

    private let bar = NSTouchBar()
    private let trayID = NSTouchBarItem.Identifier("local.claudetouchbar.tray")
    private var statusItem: NSStatusItem?
    private var loginItem: NSMenuItem?

    // What's on screen
    private var shown = false
    private var page = Page.main
    private var frame = 0

    // Sessions
    private var sessions: [Session] = []
    private var current: Session?          // the session you're looking at
    private var currentIsFront = false     // its app is in front
    // Peek: the bar opened from the Control Strip while no Claude chat is in front.
    private var peeking = false
    private var peekTTY: String?           // session being peeked at (nil = best guess)
    private var peekFront: String?         // app that was in front when the peek started
    private var tappedAt: [String: Double] = [:]
    private var lastKinds: [String: Status.Kind] = [:]
    private var modePendingAt: [String: Double] = [:]

    // Alerts from other sessions
    private var alert: Session?
    private var alertIsDone = false
    private var doneUntil: [String: Double] = [:]
    private var dismissed = Set<String>()

    // Views that update in place
    private let mainPill = StatusPill(width: 520)
    private let alertPill = StatusPill(width: 460)
    private var brandButton: ActionButton?
    private var alertMascot: ActionButton?
    private let strip = NSStackView()                 // session chips on the sessions page
    private let stripScroll = NSScrollView()
    private var stripButtons: [String: ActionButton] = [:]
    private var stripOrder: [String] = []
    private var sessionsButton: ActionButton?
    private var modelButton: ActionButton?
    private let prWatch = PRWatch()
    private let usageLabel: NSTextField = {
        let l = NSTextField(labelWithString: "")
        l.maximumNumberOfLines = 2
        l.translatesAutoresizingMaskIntoConstraints = false
        l.widthAnchor.constraint(equalToConstant: 40).isActive = true
        return l
    }()

    // Answering Claude's questions from the bar
    private var answered: [String: Int] = [:]      // alertKey -> how many questions you've answered
    private let questionStack = NSStackView()
    private let questionScroll = NSScrollView()
    private var questionWidth: NSLayoutConstraint!
    private var questionSig = ""
    private var modelChoices: [(id: String, button: ActionButton)] = []
    private var effortChoices: [(level: String, button: ActionButton)] = []

    // Models on the model page: (shown name, id passed to /model). nil marks the "Older" divider.
    // Taken from the models Claude Code 2.1.333 knows, without date-pinned or cloud-provider duplicates.
    // The config file can replace this list.
    private let models: [(String, String)?] = config.models ?? [
        ("Default", "default"),
        ("Opus 5.5", "claude-opus-5-5"), ("Opus 5.5 · 1M", "claude-opus-5-5[1m]"),
        ("Sonnet 5.5", "claude-sonnet-5-5"), ("Sonnet 5.5 · 1M", "claude-sonnet-5-5[1m]"),
        ("Haiku 5.5", "claude-haiku-5-5"),
        ("Fable 5.2", "claude-fable-5-2"),
        nil,
        ("Opus 5", "claude-opus-5"), ("Opus 5 · 1M", "claude-opus-5[1m]"),
        ("Sonnet 5", "claude-sonnet-5"), ("Sonnet 5 · 1M", "claude-sonnet-5[1m]"),
        ("Fable 5.1", "claude-fable-5-1"), ("Fable 5.1 · 1M", "claude-fable-5-1[1m]"),
        ("Fable 5", "claude-fable-5"),
        ("Opus 4.8", "claude-opus-4-8"), ("Opus 4.8 · 1M", "claude-opus-4-8[1m]"),
        ("Opus 4.7", "claude-opus-4-7"),
        ("Opus 4.6", "claude-opus-4-6"), ("Opus 4.6 · 1M", "claude-opus-4-6[1m]"),
        ("Sonnet 4.6", "claude-sonnet-4-6"), ("Sonnet 4.6 · 1M", "claude-sonnet-4-6[1m]"),
        ("Opus 4.5", "claude-opus-4-5"), ("Sonnet 4.5", "claude-sonnet-4-5"), ("Haiku 4.5", "claude-haiku-4-5"),
        ("Opus 4.1", "claude-opus-4-1"), ("Opus 4", "claude-opus-4-0"), ("Sonnet 4", "claude-sonnet-4-0"),
    ]

    // Effort levels for /effort, shown after you pick a model.
    private let efforts = ["auto", "low", "medium", "high", "xhigh", "max"]

    // Slash commands on the "/" page, after your own buttons. Each one is typed and run in the current session.
    private let commands = config.commands

    // The config file's modification date at launch; a change relaunches the app to apply it.
    private let configStamp = (try? FileManager.default.attributesOfItem(atPath: Config.url.path)[.modificationDate]) as? Date

    // MARK: Setup

    func start() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        bar.delegate = self
        showsCloseBoxWhenFrontMost?(false)

        strip.orientation = .horizontal
        strip.spacing = 6
        stripScroll.drawsBackground = false
        stripScroll.hasHorizontalScroller = false
        stripScroll.hasVerticalScroller = false
        stripScroll.documentView = strip
        stripScroll.translatesAutoresizingMaskIntoConstraints = false
        stripScroll.widthAnchor.constraint(equalToConstant: 930).isActive = true
        mainPill.onTap = { [weak self] in self?.sendToCurrent(.ctrlO) }
        let openPR: (PRInfo) -> Void = { pr in if let url = URL(string: pr.url) { NSWorkspace.shared.open(url) } }
        mainPill.onPRTap = openPR
        alertPill.onPRTap = openPR
        questionStack.orientation = .horizontal
        questionStack.alignment = .centerY
        questionStack.spacing = 6
        questionScroll.drawsBackground = false
        questionScroll.hasHorizontalScroller = false
        questionScroll.hasVerticalScroller = false
        questionScroll.documentView = questionStack
        questionScroll.translatesAutoresizingMaskIntoConstraints = false
        questionWidth = questionScroll.widthAnchor.constraint(equalToConstant: 500)
        questionWidth.isActive = true
        alertPill.onTap = { [weak self] in if let a = self?.alert { self?.focus(a) } }

        installControlStripButton()
        installMenuBarItem()
        // Lets scripts and hotkey tools open the peek: post "local.claudetouchbar.peek".
        DistributedNotificationCenter.default().addObserver(forName: .init("local.claudetouchbar.peek"),
                                                            object: nil, queue: .main) { [weak self] _ in self?.startPeek() }
        // Same as tapping a session chip: post "local.claudetouchbar.select" with the session's tty as object.
        DistributedNotificationCenter.default().addObserver(forName: .init("local.claudetouchbar.select"),
                                                            object: nil, queue: .main) { [weak self] n in
            if let tty = n.object as? String { self?.select(tty) }
        }

        Timer.scheduledTimer(withTimeInterval: Demo.tourStart == nil ? 1.0 : 0.2, repeats: true) { [weak self] _ in self?.refresh() }
        Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in self?.animate() }
        refresh()
    }

    private func installControlStripButton() {
        let item = NSCustomTouchBarItem(identifier: trayID)
        let button = ActionButton(background: Palette.orangeDeep) { [weak self] in self?.startPeek() }
        button.image = mascotImage(color: Palette.orange, pose: .stand, frame: 5, pixel: 1.2, extras: false)
        button.imagePosition = .imageOnly
        item.view = button
        NSTouchBarItem.addSystemTrayItem(item)
        setControlStripPresence?(trayID.rawValue as CFString, true)
    }

    private func installMenuBarItem() {
        let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        si.button?.image = mascotImage(color: .black, pose: .stand, frame: 5, pixel: 0.9, extras: false)
        si.button?.image?.isTemplate = true
        let menu = NSMenu()
        menu.addItem(withTitle: "Claude Touch Bar", action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(withTitle: "Show Claude bar", action: #selector(menuShow), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Hide Claude bar", action: #selector(menuHide), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Edit Config…", action: #selector(editConfig), keyEquivalent: ",").target = self
        if let err = config.error { menu.addItem(withTitle: "⚠︎ \(err)", action: nil, keyEquivalent: "").isEnabled = false }
        let login = menu.addItem(withTitle: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        loginItem = login
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(quit), keyEquivalent: "q").target = self
        si.menu = menu
        statusItem = si
    }

    @objc private func menuShow() { startPeek() }
    @objc private func menuHide() { stopPeek(); dismiss() }

    /// Shows your sessions while you're in another app, as if you were in the chat.
    /// It stays up until you close it, switch app, or go to a Claude chat.
    private func startPeek() {
        if currentIsFront { page = .main; present(force: true); render(); return }
        peeking = true
        peekFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let rank: (Session) -> (Int, Double) = { s in
            (s.status.kind == .asking ? 3 : s.status.kind == .busy ? 2 : s.status.kind == .done ? 1 : 0,
             max(s.promptAt, self.tappedAt[s.tty] ?? 0, s.at))
        }
        peekTTY = sessions.max { rank($0) < rank($1) }?.tty
        current = sessions.first { $0.tty == peekTTY }
        page = current == nil ? .sessions : .main
        present(force: true)
        render()
        refresh()
    }

    private func stopPeek() {
        guard peeking else { return }
        peeking = false
        peekTTY = nil
        if !currentIsFront { current = nil }
        if alert == nil && current == nil { dismiss() } else { render() }
    }
    @objc private func quit() { dismiss(); NSApp.terminate(nil) }

    /// Opens the config file, creating it from the example first if there isn't one.
    @objc private func editConfig() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: Config.url.path) {
            try? fm.createDirectory(at: Config.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let example = Bundle.main.url(forResource: "config.example", withExtension: "json")
            if let example, (try? fm.copyItem(at: example, to: Config.url)) != nil {} else {
                try? "{\n}\n".write(to: Config.url, atomically: true, encoding: .utf8)
            }
        }
        NSWorkspace.shared.open(Config.url)
    }

    /// Starts a fresh copy of the app (to pick up config changes) and quits this one.
    private func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 0.7; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? p.run()
        dismiss()
        NSApp.terminate(nil)
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            loginItem?.title = "Open at Login (failed: \(error.localizedDescription))"
        }
        loginItem?.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    // MARK: Presenting

    private func present(force: Bool = false) {
        guard force || !shown else { return }
        // Placement 1 = full width: hides the Control Strip so the whole bar is Claude.
        NSTouchBar.presentSystemModalTouchBar(bar, placement: 1, systemTrayItemIdentifier: trayID)
        shown = true
    }

    private func dismiss() {
        guard shown else { return }
        NSTouchBar.dismissSystemModalTouchBar(bar)
        shown = false
        // macOS drops the Control Strip button after a system-modal bar closes; put it back.
        setControlStripPresence?(trayID.rawValue as CFString, true)
        page = .main
    }

    // MARK: Refresh (once a second)

    private let scanQueue = DispatchQueue(label: "local.claudetouchbar.scan")
    private var scanning = false
    private var frontTTY: String?
    private var clientPanes: [String: String] = [:]   // tmux client tty -> tty of the pane it shows
    private var frontTitle: String?                    // title of the front window, for other apps
    private var xirpOpen: String?      // worktree folder of the chat Xirp has open

    /// Scans in the background (it runs ps, tmux and osascript), then applies the result here.
    private func refresh() {
        guard !scanning else { return }
        let stamp = (try? FileManager.default.attributesOfItem(atPath: Config.url.path)[.modificationDate]) as? Date
        if stamp != configStamp { relaunch(); return }
        scanning = true
        let frontApp = NSWorkspace.shared.frontmostApplication
        let front = frontApp?.bundleIdentifier
        let frontPID = frontApp?.processIdentifier
        scanQueue.async { [weak self] in
            let now = Date().timeIntervalSince1970
            let found = Scanner.scan(now: now)
            let here = found.filter { $0.app != nil && $0.app == front }
            // Only ask an app which tab is in front if it's running Claude (asking may need permission).
            let tty = here.isEmpty ? nil : Scanner.frontTTY(app: front)
            let sockets = Set(here.compactMap { $0.tmuxClient != nil ? $0.tmuxSocket : nil })
            let clientPanes = sockets.isEmpty ? [:] : Scanner.tmuxClientPanes(sockets: sockets)
            let xirpOpen = front == xirpID ? XirpWindow.openWorktree() : nil
            let title = here.count > 1 && front != terminalID && front != itermID && front != xirpID
                ? frontPID.flatMap(Scanner.focusedWindowTitle) : nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanning = false
                self.xirpOpen = xirpOpen
                self.clientPanes = clientPanes
                self.frontTitle = title
                self.apply(found, front: front, frontTTY: tty, now: now)
            }
        }
    }

    private func apply(_ found: [Session], front: String?, frontTTY: String?, now: Double) {
        sessions = found
        if !demoMode { for i in sessions.indices { sessions[i].pr = prWatch.info(for: sessions[i].cwd) } }
        self.frontTTY = frontTTY

        // Debug log, only when ~/.claude/touchbar/debug exists.
        let debugFlag = stateDir.deletingLastPathComponent().appendingPathComponent("debug")
        if FileManager.default.fileExists(atPath: debugFlag.path) {
            let lines = ["front=\(front ?? "-") frontTTY=\(frontTTY ?? "-") title=\(frontTitle ?? "-") tmux=\(tmuxPath ?? "none") accessibility=\(AXIsProcessTrusted()) xirpOpen=\(xirpOpen ?? "-") current=\(current?.tty ?? "-") currentIsFront=\(currentIsFront)"] + found.map {
                "\($0.tty) app=\($0.app ?? "-") client=\($0.tmuxClient ?? "-") xirp=\($0.xirpSession ?? "-") pane=\($0.tmuxPane ?? "-") kind=\($0.status.kind) title=\($0.status.title) name=\($0.status.name) prompt=\(Int($0.promptAt)) at=\(Int($0.at))"
            }
            try? lines.joined(separator: "\n").write(to: debugFlag.appendingPathExtension("log"), atomically: true, encoding: .utf8)
        }

        // Which session are you looking at?
        let previousTTY = current?.tty
        current = nil
        let here = sessions.filter { $0.app != nil && $0.app == front }
        /// Most recently prompted or tapped, then most recently active.
        func recent(_ list: [Session]) -> Session? {
            list.max { (max($0.promptAt, tappedAt[$0.tty] ?? 0), $0.at) < (max($1.promptAt, tappedAt[$1.tty] ?? 0), $1.at) }
        }
        /// A tmux session counts only while its pane is the one its terminal is showing.
        func showing(_ s: Session) -> Bool {
            guard let client = s.tmuxClient, let pane = clientPanes[client] else { return true }
            return pane == s.tmuxPaneTTY
        }
        if front == xirpID {
            // The chat Xirp has open, read from its window. If that can't be read, fall back to the
            // one Xirp showed most recently, or that you last prompted or tapped.
            let xirpSessions = here.filter(\.isXirp)
            if let folder = xirpOpen,
               let open = xirpSessions.first(where: { $0.cwd.hasSuffix("/" + folder) || $0.cwd.contains("/" + folder + "/") }) {
                current = open
            } else {
                func seen(_ s: Session) -> Double { max(s.viewedAt, s.promptAt, tappedAt[s.tty] ?? 0, s.at / 1e6) }
                current = xirpSessions.max { seen($0) < seen($1) }
            }
        } else if let tty = frontTTY {
            // Terminal / iTerm2 told us the tab in front: Claude itself, or tmux showing Claude.
            current = here.first { $0.tty == tty }
                ?? here.first { $0.tmuxClient == tty && clientPanes[tty] == $0.tmuxPaneTTY }
        } else if !here.isEmpty {
            // Apps that don't say which tab is in front (Ghostty, Warp, VS Code, kitty, ...):
            // prefer a session named in the window title, else the one you used last.
            let pool = here.filter(showing)
            if let title = frontTitle?.lowercased(),
               let named = pool.first(where: { !$0.status.name.isEmpty && title.contains($0.status.name.lowercased()) }) {
                current = named
            } else {
                current = recent(pool)
            }
        }
        currentIsFront = current != nil
        if currentIsFront || (peeking && front != peekFront) { peeking = false; peekTTY = nil }
        if peeking {
            current = sessions.first { $0.tty == peekTTY } ?? sessions.max { $0.at < $1.at }
            peekTTY = current?.tty
            if current == nil && page == .main { page = .sessions }
        }
        if demoMode { current = sessions.first; currentIsFront = true }
        if let start = Demo.tourStart { page = Demo.tourPage(now - start) }
        if CommandLine.arguments.contains("--preview"), current == nil {
            // For screenshots: show a busy session (or any) even when no terminal is in front.
            current = sessions.first { $0.status.kind == .busy } ?? sessions.first
        }
        if current?.tty != previousTTY && previousTTY != nil { page = .main }
        if CommandLine.arguments.contains("--sessions-page") { page = .sessions }   // for screenshots only
        if CommandLine.arguments.contains("--models-page") { page = .models }       // for screenshots only
        if CommandLine.arguments.contains("--effort-page") { page = .effort }       // for screenshots only

        // Mode badge: after ⇧⇥ we don't know the new mode until Claude's next event.
        if let c = current, let pendingAt = modePendingAt[c.tty] {
            if c.at > pendingAt { modePendingAt[c.tty] = nil } else { current?.status.mode = "…" }
        }

        updateAlerts(now: now)

        for s in sessions { lastKinds[s.tty] = s.status.kind }
        let live = Set(sessions.map(\.tty))
        lastKinds = lastKinds.filter { live.contains($0.key) }

        if alert != nil || current != nil || peeking {
            present()
        } else {
            dismiss()
        }
        render()
    }

    private func updateAlerts(now: Double) {
        func isWatched(_ s: Session) -> Bool { (currentIsFront || peeking) && current?.tty == s.tty }

        for s in sessions {
            let before = lastKinds[s.tty]
            if before == .busy, s.status.kind == .done, s.status.turnSeconds >= config.doneAlertSeconds, !isWatched(s) {
                doneUntil[s.tty] = now + 8
            }
        }

        let asking = sessions
            .filter { $0.status.kind == .asking && !isWatched($0) && !dismissed.contains($0.alertKey) }
            .min { $0.at < $1.at }
        let done = sessions
            .filter { (doneUntil[$0.tty] ?? 0) > now && $0.status.kind == .done
                      && !isWatched($0) && !dismissed.contains($0.alertKey) }
            .max { $0.at < $1.at }

        alert = config.alerts ? (asking ?? done) : nil
        if demoMode, Demo.tourStart == nil, !CommandLine.arguments.contains(where: { $0 == "--demo-alert" || $0 == "--demo-question" }) { alert = nil }
        alertIsDone = asking == nil && done != nil
        doneUntil = doneUntil.filter { $0.value > now }
    }

    // MARK: Actions

    /// Keys for the session you're looking at go to the front app, so they act on what you see.
    private func sendToCurrent(_ key: Key) {
        guard !demoMode else { return }
        if currentIsFront { key.post() } else if peeking, let c = current { deliver([key], to: c) }
    }

    /// Keys for a specific session (alerts).
    private func send(_ key: Key, to s: Session) { deliver([key], to: s) }

    /// Types keys straight into a session's tmux pane, without bringing it forward.
    private func viaTmux(_ keys: [Key], _ s: Session) -> Bool {
        guard let pane = s.tmuxPane, let sock = s.tmuxSocket, let tmux = tmuxPath,
              keys.allSatisfy({ $0.tmuxArgs != nil }) else { return false }
        for k in keys { run(tmux, ["-S", sock, "send-keys", "-t", pane] + k.tmuxArgs!) }
        return true
    }

    /// Sends a sequence of keys to one session: straight to the screen if you're looking at it,
    /// through tmux if it runs in tmux, or by bringing it forward first.
    private func deliver(_ keys: [Key], to s: Session) {
        guard !demoMode else { return }
        let postAll = {
            for (i, k) in keys.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06 * Double(i)) { k.post() }
            }
        }
        if s.tty == current?.tty && currentIsFront { postAll(); return }
        if viaTmux(keys, s) { return }
        focus(s)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { postAll() }
    }

    /// Runs one of your buttons from the config file.
    private func runCustom(_ b: CustomButton) {
        if let text = b.send {
            if let c = current, currentIsFront || peeking {
                deliver([.text(text)] + (b.enter ? [.enter] : []), to: c)
            }
        }
        if let command = b.shell {
            let dir = (current?.cwd).flatMap { $0.isEmpty ? nil : $0 } ?? FileManager.default.homeDirectoryForCurrentUser.path
            scanQueue.async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/zsh")
                p.arguments = ["-lc", command]
                p.currentDirectoryURL = URL(fileURLWithPath: dir)
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try? p.run()
            }
        }
        setPage(.main)
    }

    /// The session a question / plan button acts on: the alert if one is up, else the one you're viewing.
    private var askingTarget: Session? { alert ?? current }

    /// Picks option `index` of the current question: arrow down to it, then Enter.
    private func answer(_ index: Int) {
        guard let s = askingTarget else { return }
        let key = s.alertKey
        deliver(Array(repeating: Key.down, count: index) + [.enter], to: s)
        answered[key] = (answered[key] ?? 0) + 1
        render()
    }

    /// Opens a new window running claude in the current session's folder, in iTerm2 if that's
    /// where you are, otherwise Terminal.
    private func newSession() {
        let dir = (current?.cwd).flatMap { $0.isEmpty ? nil : $0 } ?? FileManager.default.homeDirectoryForCurrentUser.path
        let escaped = dir.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let command = "\"cd \" & quoted form of \"\(escaped)\" & \" && claude\""
        let script = current?.app == itermID ? """
            tell application id "\(itermID)"
              activate
              set w to (create window with default profile)
              tell current session of w to write text \(command)
            end tell
            """ : """
            tell application id "\(terminalID)"
              activate
              do script \(command)
            end tell
            """
        scanQueue.async { appleScript(script) }
        setPage(.main)
    }

    /// Rebuilds the answer buttons when the question changes.
    private func updateQuestionRow() {
        guard let s = askingTarget, s.status.kind == .asking, !s.status.questions.isEmpty else { questionSig = ""; return }
        let qs = s.status.questions
        let done = answered[s.alertKey] ?? 0
        let sig = "\(s.alertKey)-\(done)"
        guard sig != questionSig else { return }
        questionSig = sig
        questionStack.arrangedSubviews.forEach { questionStack.removeArrangedSubview($0); $0.removeFromSuperview() }

        if done >= qs.count {
            if qs.count > 1 {
                questionStack.addArrangedSubview(ActionButton(title: "Submit answers", symbol: "paperplane.fill",
                                                              background: Palette.greenDeep) { [weak self] in
                    guard let self, let t = self.askingTarget else { return }
                    self.deliver([.enter], to: t)
                })
            } else {
                questionStack.addArrangedSubview(NSTextField(labelWithAttributedString: attributed([
                    ("Sent", Palette.green, .systemFont(ofSize: 13, weight: .semibold))])))
            }
        } else if qs[done].multi {
            questionStack.addArrangedSubview(NSTextField(labelWithAttributedString: attributed([
                ("Pick several on screen", Palette.textSoft, .systemFont(ofSize: 13, weight: .medium))])))
        } else {
            for (i, option) in qs[done].options.enumerated() {
                let label = option.count > 28 ? String(option.prefix(27)) + "…" : option
                let title = attributed([("\(i + 1)  ", Palette.orange, .systemFont(ofSize: 12, weight: .bold)),
                                        (label, Palette.text, .systemFont(ofSize: 14, weight: .semibold))])
                questionStack.addArrangedSubview(ActionButton(attributedTitle: title) { [weak self] in self?.answer(i) })
            }
        }
        questionStack.frame = NSRect(x: 0, y: 0, width: questionStack.fittingSize.width, height: 30)
    }

    /// Status shown for a session, with the question you're on rather than always the first.
    private func displayStatus(_ s: Session) -> Status {
        var st = s.status
        let qs = st.questions
        guard st.kind == .asking, !qs.isEmpty else { return st }
        let done = answered[s.alertKey] ?? 0
        if done < qs.count {
            st.title = (qs.count > 1 ? "\(done + 1)/\(qs.count) " : "") + (qs[done].header.isEmpty ? "Question" : qs[done].header)
            st.detail = qs[done].text
        } else {
            st.title = qs.count > 1 ? "Submit your answers?" : "Answered"
            st.detail = ""
        }
        return st
    }

    /// Brings a session on screen: its tmux pane, its tab, its app.
    private func focus(_ s: Session) {
        tappedAt[s.tty] = Date().timeIntervalSince1970
        if s.isXirp {
            if let id = s.xirpSession, let url = URL(string: "xirp://launch?action=open-session&sessionId=\(id)") {
                NSWorkspace.shared.open(url)
            }
            NSRunningApplication.runningApplications(withBundleIdentifier: xirpID).first?.activate()
        } else {
            let app = s.app
            scanQueue.async {
                if let pane = s.tmuxPane, let sock = s.tmuxSocket, let client = s.tmuxClient, let tmux = tmuxPath {
                    run(tmux, ["-S", sock, "switch-client", "-c", "/dev/" + client, "-t", pane])
                    run(tmux, ["-S", sock, "select-window", "-t", pane])
                    run(tmux, ["-S", sock, "select-pane", "-t", pane])
                }
                let tab = "/dev/" + (s.tmuxClient ?? s.tty)
                switch app {
                case terminalID:
                    let name = appleScript("""
                        tell application id "\(terminalID)"
                          repeat with w in windows
                            repeat with t in tabs of w
                              if tty of t is "\(tab)" then
                                set selected of t to true
                                set index of w to 1
                                set frontmost of w to true
                                activate
                                return name of w
                              end if
                            end repeat
                          end repeat
                        end tell
                        """)
                    if let name { raiseViaWindowMenu(app: terminalID, title: name) }
                case itermID:
                    let name = appleScript("""
                        tell application id "\(itermID)"
                          repeat with w in windows
                            repeat with t in tabs of w
                              repeat with ss in sessions of t
                                if tty of ss is "\(tab)" then
                                  select w
                                  tell t to select
                                  tell ss to select
                                  activate
                                  return name of w
                                end if
                              end repeat
                            end repeat
                          end repeat
                        end tell
                        """)
                    if let name { raiseViaWindowMenu(app: itermID, title: name) }
                default:
                    DispatchQueue.main.async {
                        if let app { NSRunningApplication.runningApplications(withBundleIdentifier: app).first?.activate() }
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.refresh() }
    }

    private func dismissAlert() {
        if let a = alert { dismissed.insert(a.alertKey); doneUntil[a.tty] = nil }
        alert = nil
        if current == nil && !peeking { dismiss() }
        render()
    }

    // MARK: Rendering

    private func render() {
        guard shown else { return }
        layout()
        updateQuestionRow()
        if let a = alert {
            alertPill.status = displayStatus(a)
            alertPill.prefix = nil
            alertPill.pr = a.pr
            let st = a.status
            alertPill.width = alertIsDone ? 640 : (!st.questions.isEmpty ? 300 : (st.isPlan ? 400 : 455))
            questionWidth.constant = 440
        }
        if let c = current {
            mainPill.status = displayStatus(c)
            mainPill.prefix = nil
            mainPill.pr = c.pr
        } else {
            mainPill.status = Status()
            mainPill.pr = nil
        }
        rebuildStripIfNeeded()
        updateSessionLabels()
        let asking = current?.status.kind == .asking
        mainPill.width = asking && !(current?.status.questions.isEmpty ?? true) ? 330 : config.statusWidth
        if alert == nil { questionWidth.constant = 500 }

        // Usage limit after the brand: window on top, percentage below.
        // Dim normally, amber from 70%, red from 90%.
        if let st = (current ?? sessions.first)?.status, let usage = st.usage,
           let space = usage.lastIndex(of: " ") {
            let color = st.usagePct >= 90 ? Palette.red : (st.usagePct >= 70 ? Palette.amber : Palette.textSoft)
            let text = attributed([(String(usage[..<space]) + "\n", Palette.textDim, .systemFont(ofSize: 9, weight: .bold)),
                                   (String(usage[usage.index(after: space)...]), color,
                                    .monospacedDigitSystemFont(ofSize: 12, weight: .bold))])
            let centred = NSMutableAttributedString(attributedString: text)
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.maximumLineHeight = 12
            centred.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: centred.length))
            usageLabel.attributedStringValue = centred
        } else {
            usageLabel.stringValue = ""
        }
        if let b = modelButton {
            // First letter of the model family: O(pus), S(onnet), H(aiku), F(able).
            let letter = current?.status.model?.first.map { String($0).uppercased() } ?? "?"
            b.attributedTitle = attributed([(letter, Palette.orange, .systemFont(ofSize: 16, weight: .heavy))])
        }
        // Highlight the current session's model and effort.
        for (id, b) in modelChoices {
            b.bezelColor = current?.status.modelID == id ? Palette.orangeDeep : Palette.chip
        }
        for (level, b) in effortChoices {
            b.bezelColor = current?.status.effort == level ? Palette.orangeDeep : Palette.chip
        }
    }

    /// The sessions button shows how many sessions are running, amber if another one needs you.
    /// Each chip on the sessions page shows the session's name and what it's doing.
    private func updateSessionLabels() {
        let needsYou = sessions.contains { $0.status.kind == .asking && $0.tty != current?.tty }
        if let b = sessionsButton {
            let tint = needsYou ? Palette.amber : Palette.textSoft
            b.image = symbol("square.stack.3d.up.fill")?.withSymbolConfiguration(.init(paletteColors: [tint]))
            b.attributedTitle = attributed([(" \(sessions.count)", tint, .systemFont(ofSize: 14, weight: .bold))])
            b.imagePosition = .imageLeading
            b.bezelColor = needsYou ? Palette.amber.withAlphaComponent(0.25) : Palette.chip
        }
        for s in sessions {
            guard let b = stripButtons[s.tty] else { continue }
            let name = s.status.name.count > 18 ? String(s.status.name.prefix(17)) + "…" : s.status.name
            let state = s.status.kind == .busy ? s.status.title : (s.status.kind == .ready ? "Idle" : s.status.title)
            b.attributedTitle = attributed([
                (name, Palette.text, .systemFont(ofSize: 13, weight: .semibold)),
                ("  " + state, s.status.kind == .ready ? Palette.textDim : s.status.accent,
                 .systemFont(ofSize: 12, weight: .medium)),
            ])
        }
        strip.frame = NSRect(origin: .zero, size: strip.fittingSize)
    }

    private func id(_ name: String) -> NSTouchBarItem.Identifier { .init("local.claudetouchbar.\(name)") }

    private func layout() {
        var names: [String]
        if let a = alert {
            if alertIsDone {
                names = ["alertMascot", "alertPill", "goto", "dismiss"]
            } else if a.status.isPlan {
                names = ["alertMascot", "alertPill", "approvePlan", "keepPlanning", "goto", "dismiss"]
            } else if !a.status.questions.isEmpty {
                names = ["alertMascot", "alertPill", "questionOptions", "goto", "dismiss"]
            } else {
                names = ["alertMascot", "alertPill", "allowAlert", "alwaysAlert", "denyAlert", "goto", "dismiss"]
            }
        } else {
            let left = "brand"
            switch page {
            case .main where current?.status.kind == .asking:
                if current?.status.isPlan == true {
                    names = [left, "status", "approvePlan", "keepPlanning"]
                } else if !(current?.status.questions.isEmpty ?? true) {
                    names = [left, "status", "questionOptions"]
                } else {
                    names = [left, "status", "allow", "always", "deny"]
                }
            case .main where peeking:
                // No room for everything: close and open-in-app replace transcript and keys.
                var items = config.mainItems.filter { $0 != "transcript" && $0 != "keys" }
                if let i = items.firstIndex(of: "status") { items.insert("open", at: i + 1) } else { items.append("open") }
                names = ["peekClose"] + items.map { item in
                    if item == "model" { return "modelSwitch" }
                    if item.hasPrefix("button:"),
                       let i = config.buttons.firstIndex(where: { $0.label == item.dropFirst(7) }) { return "custom.\(i)" }
                    return item
                }
            case .main:
                names = [left] + config.mainItems.map { item in
                    if item == "model" { return "modelSwitch" }
                    if item.hasPrefix("button:"),
                       let i = config.buttons.firstIndex(where: { $0.label == item.dropFirst(7) }) { return "custom.\(i)" }
                    return item
                }
            case .commands:
                names = ["back", "commandList"]
            case .keys:
                names = ["back", "keyList"]
            case .sessions:
                names = (peeking ? ["peekClose"] : []) + ["back", "sessionList"]
            case .models:
                names = ["back", "modelList"]
            case .effort:
                names = ["back", "effortLabel", "effortList"]
            }
        }
        let ids = names.map(id)
        if bar.defaultItemIdentifiers != ids { bar.defaultItemIdentifiers = ids }
    }

    private func setPage(_ p: Page) { page = p; render() }

    // MARK: Animation (about 8 frames a second)

    private func pose(for s: Status?, now: Double, at: Double) -> Pose {
        switch s?.kind {
        case .busy: return .walk
        case .asking: return .wave
        case .done: return now - at < 4 ? .jump : .stand
        case .waiting: return .stand
        default: return .sleep
        }
    }

    private func animate() {
        guard shown else { return }
        frame += 1
        mainPill.frameIndex = frame
        alertPill.frameIndex = frame
        let now = Date().timeIntervalSince1970

        if let b = brandButton {
            b.image = mascotImage(color: Palette.orange, pose: pose(for: current?.status, now: now, at: current?.at ?? 0),
                                  frame: frame, pixel: 2.1)
        }
        if let b = alertMascot, let a = alert {
            b.image = mascotImage(color: a.status.accent, pose: alertIsDone ? .jump : .wave, frame: frame, pixel: 2.1)
        }
        for s in sessions {
            guard let b = stripButtons[s.tty] else { continue }
            let color = s.status.kind == .ready ? Palette.grey : s.status.accent
            b.image = mascotImage(color: color, pose: pose(for: s.status, now: now, at: s.at),
                                  frame: frame + (Int(s.tty.filter(\.isNumber)) ?? 0) % 7, pixel: 1.15)
            b.bezelColor = s.tty == current?.tty ? Palette.chipLit : Palette.chip
        }
    }

    private func rebuildStripIfNeeded() {
        let order = sessions.map(\.tty)
        guard order != stripOrder else { return }
        stripOrder = order
        strip.arrangedSubviews.forEach { strip.removeArrangedSubview($0); $0.removeFromSuperview() }
        stripButtons = [:]
        strip.addArrangedSubview(ActionButton(title: "New", symbol: "plus", background: Palette.orangeDeep) { [weak self] in
            self?.newSession()
        })
        for s in sessions {
            let tty = s.tty
            let b = ActionButton(background: Palette.chip) { [weak self] in
                self?.select(tty)
            }
            b.imagePosition = .imageLeading
            stripButtons[tty] = b
            strip.addArrangedSubview(b)
        }
        layout()
    }

    /// A session chip was tapped: show it while peeking, otherwise bring it on screen.
    private func select(_ tty: String) {
                guard let s = self.sessions.first(where: { $0.tty == tty }) else { return }
                self.page = .main
                if self.peeking {
                    self.peekTTY = s.tty
                    self.tappedAt[s.tty] = Date().timeIntervalSince1970
                    self.current = s
                    self.render()
                } else {
                    self.focus(s)
                }
    }

    // MARK: Touch Bar items

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        let item = NSCustomTouchBarItem(identifier: identifier)
        let name = identifier.rawValue.replacingOccurrences(of: "local.claudetouchbar.", with: "")
        let bold = NSFont.systemFont(ofSize: 14, weight: .semibold)
        let brandTitle = attributed([("Claude", Palette.text, .systemFont(ofSize: 15, weight: .semibold))])

        switch name {
        case "brand":
            let b = ActionButton(attributedTitle: brandTitle, background: nil) { [weak self] in self?.setPage(.main) }
            b.image = mascotImage(color: Palette.orange, pose: .stand, frame: 5, pixel: 2.1)
            b.imagePosition = .imageLeading
            b.imageHugsTitle = true
            brandButton = b
            item.view = b
        case "peekClose":
            let b = ActionButton(symbol: "xmark", tint: Palette.textSoft, width: 44) { [weak self] in self?.stopPeek() }
            item.view = b
        case "open":
            item.view = ActionButton(symbol: "arrow.up.forward.app", tint: Palette.text,
                                     background: Palette.orangeDeep, width: 52) { [weak self] in
                guard let self, let c = self.current else { return }
                self.stopPeek()
                self.focus(c)
            }
        case "back":
            let title = attributed([("‹ ", Palette.textSoft, .systemFont(ofSize: 18, weight: .medium))])
            let b = ActionButton(attributedTitle: title, background: nil) { [weak self] in self?.setPage(.main) }
            b.image = mascotImage(color: Palette.orange, pose: .stand, frame: 5, pixel: 1.6, extras: false)
            b.imagePosition = .imageTrailing
            item.view = b
        case "modelSwitch":
            let b = ActionButton(title: "?", width: 44) { [weak self] in self?.setPage(.models) }
            modelButton = b
            item.view = b
        case "modelList":
            modelChoices = []
            var views: [NSView] = []
            for model in models {
                guard let (title, id) = model else {
                    views.append(NSTextField(labelWithAttributedString: attributed([
                        ("  OLDER  ", Palette.textDim, .systemFont(ofSize: 10, weight: .bold))])))
                    continue
                }
                let parts = title.components(separatedBy: " · ")
                var label: [(String, NSColor, NSFont)] = [(parts[0], Palette.text, bold)]
                if parts.count > 1 { label.append(("  " + parts[1], Palette.orange, .systemFont(ofSize: 11, weight: .bold))) }
                let b = ActionButton(attributedTitle: attributed(label)) { [weak self] in
                    self?.sendToCurrent(.text("/model \(id)"))
                    self?.sendToCurrent(.enter)
                    self?.setPage(.effort)      // then choose effort
                }
                modelChoices.append((id, b))
                views.append(b)
            }
            item.view = scrollingRow(views)
            render()
        case "effortLabel":
            item.view = NSTextField(labelWithAttributedString: attributed([
                ("EFFORT", Palette.textDim, .systemFont(ofSize: 11, weight: .bold))]))
        case "effortList":
            effortChoices = efforts.map { level in
                let b = ActionButton(title: level == "xhigh" ? "X-High" : level.capitalized, width: 112) { [weak self] in
                    self?.sendToCurrent(.text("/effort \(level)"))
                    self?.sendToCurrent(.enter)
                    self?.setPage(.main)
                }
                return (level, b)
            }
            let row = NSStackView(views: effortChoices.map(\.button))
            row.orientation = .horizontal
            row.spacing = 8
            item.view = row
            render()
        case "usage":
            item.view = usageLabel
        case "questionOptions":
            item.view = questionScroll
        case "approvePlan":
            item.view = ActionButton(title: "Approve plan", symbol: "checkmark", background: Palette.greenDeep, width: 150) {
                [weak self] in if let t = self?.askingTarget { self?.deliver([.enter], to: t) }
            }
        case "keepPlanning":
            item.view = ActionButton(title: "Keep planning", symbol: "pencil", tint: Palette.teal, width: 150) {
                [weak self] in if let t = self?.askingTarget { self?.deliver([.escape], to: t) }
            }
        case "sessionList":
            item.view = stripScroll
        case "sessions":
            let b = ActionButton(symbol: "square.stack.3d.up.fill", tint: Palette.textSoft, width: 64) { [weak self] in
                self?.setPage(.sessions)
            }
            sessionsButton = b
            updateSessionLabels()
            item.view = b
        case "status":
            item.view = mainPill

        // Current session asking for permission
        case "allow":
            item.view = ActionButton(title: "Allow", symbol: "checkmark", background: Palette.greenDeep, width: 96) {
                [weak self] in self?.sendToCurrent(.enter)
            }
        case "always":
            item.view = ActionButton(title: "Always", symbol: "checkmark.circle", tint: Palette.green, width: 100) {
                [weak self] in self?.sendToCurrent(.text("2"))
            }
        case "deny":
            item.view = ActionButton(title: "Deny", symbol: "xmark", background: Palette.redDeep, width: 92) {
                [weak self] in self?.sendToCurrent(.escape)
            }

        // Alerts from other sessions
        case "alertMascot":
            let b = ActionButton(background: nil) { [weak self] in if let a = self?.alert { self?.focus(a) } }
            b.imagePosition = .imageOnly
            alertMascot = b
            item.view = b
        case "alertPill":
            item.view = alertPill
        case "allowAlert":
            item.view = ActionButton(title: "Allow", symbol: "checkmark", background: Palette.greenDeep, width: 92) {
                [weak self] in if let a = self?.alert { self?.send(.enter, to: a); self?.dismissAlert() }
            }
        case "alwaysAlert":
            item.view = ActionButton(title: "Always", symbol: "checkmark.circle", tint: Palette.green, width: 96) {
                [weak self] in if let a = self?.alert { self?.send(.text("2"), to: a); self?.dismissAlert() }
            }
        case "denyAlert":
            item.view = ActionButton(title: "Deny", symbol: "xmark", background: Palette.redDeep, width: 86) {
                [weak self] in if let a = self?.alert { self?.send(.escape, to: a); self?.dismissAlert() }
            }
        case "goto":
            item.view = ActionButton(title: "Go to", symbol: "arrow.up.forward.app", tint: Palette.text,
                                     background: Palette.orangeDeep, width: 96) {
                [weak self] in if let a = self?.alert { self?.dismissAlert(); self?.focus(a) }
            }
        case "dismiss":
            item.view = ActionButton(symbol: "xmark", tint: Palette.textSoft, width: 44) { [weak self] in
                self?.dismissAlert()
            }

        // Current session controls
        case "stop":
            item.view = ActionButton(symbol: "stop.fill", tint: Palette.red, width: 52) { [weak self] in
                self?.sendToCurrent(.escape)
            }
        case "mode":
            item.view = ActionButton(symbol: "shield.lefthalf.filled", tint: Palette.text, width: 52) { [weak self] in
                guard let self, let c = self.current else { return }
                self.sendToCurrent(.shiftTab)
                self.modePendingAt[c.tty] = c.at
                self.current?.status.mode = "…"
                self.mainPill.status = self.current?.status ?? Status()
            }
        case "transcript":
            item.view = ActionButton(symbol: "text.alignleft", tint: Palette.text, width: 52) { [weak self] in
                self?.sendToCurrent(.ctrlO)
            }
        case "commands":
            let slash = attributed([("/", Palette.orange, .systemFont(ofSize: 18, weight: .bold))])
            item.view = ActionButton(attributedTitle: slash, background: Palette.chip, width: 52) { [weak self] in
                self?.setPage(.commands)
            }
        case "keys":
            item.view = ActionButton(symbol: "keyboard", tint: Palette.textSoft, width: 52) { [weak self] in
                self?.setPage(.keys)
            }

        case _ where name.hasPrefix("custom."):
            guard let i = Int(name.dropFirst(7)), config.buttons.indices.contains(i) else { return nil }
            item.view = customButton(config.buttons[i])
        case "commandList":
            item.view = scrollingRow(config.buttons.map(customButton) + commands.map { cmd in
                let title = attributed([("/", Palette.orange, bold), (cmd, Palette.text, bold)])
                return ActionButton(attributedTitle: title) { [weak self] in
                    self?.sendToCurrent(.text("/" + cmd))
                    self?.sendToCurrent(.enter)
                    self?.setPage(.main)
                }
            })
        case "keyList":
            let k: (Key) -> () -> Void = { key in { [weak self] in self?.sendToCurrent(key) } }
            item.view = scrollingRow([
                ActionButton(symbol: "arrow.up", handler: k(.up)),
                ActionButton(symbol: "arrow.down", handler: k(.down)),
                ActionButton(symbol: "arrow.left", handler: k(.left)),
                ActionButton(symbol: "arrow.right", handler: k(.right)),
                ActionButton(title: "Enter", symbol: "return", background: Palette.orangeDeep, handler: k(.enter)),
                ActionButton(title: "Tab", symbol: "arrow.right.to.line", handler: k(.tab)),
                ActionButton(title: "Esc", symbol: "escape", handler: k(.escape)),
                ActionButton(title: "Rewind", symbol: "arrow.uturn.backward") { [weak self] in
                    self?.sendToCurrent(.escape); self?.sendToCurrent(.escape)
                },
                ActionButton(title: "⌃C", tint: Palette.textSoft, handler: k(.ctrlC)),
                ActionButton(title: "Paste", symbol: "doc.on.clipboard", handler: k(.paste)),
                ActionButton(title: "1", width: 44, handler: k(.text("1"))),
                ActionButton(title: "2", width: 44, handler: k(.text("2"))),
                ActionButton(title: "3", width: 44, handler: k(.text("3"))),
            ])
        default:
            return nil
        }
        return item
    }

    private func customButton(_ b: CustomButton) -> NSView {
        let title = attributed([(b.label, Palette.text, .systemFont(ofSize: 14, weight: .semibold))])
        let button = ActionButton(attributedTitle: title, symbol: b.symbol, tint: Palette.orange,
                                  background: Palette.orangeDeep.withAlphaComponent(0.6)) { [weak self] in self?.runCustom(b) }
        return button
    }

    private func scrollingRow(_ buttons: [NSView]) -> NSView {
        let stack = NSStackView(views: buttons)
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.frame = NSRect(origin: .zero, size: stack.fittingSize)

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.documentView = stack
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(equalToConstant: 930).isActive = true
        return scroll
    }
}

// MARK: - Main

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = Controller()
controller.start()
app.run()
