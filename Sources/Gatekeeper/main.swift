import AppKit
import WebKit

// MARK: - Config

struct Config: Codable {
    var agentKey: String = ""
    var baseURL: String = "https://timeboxinglife.com"
    /// Re-check readiness this often while idle (seconds).
    var pollInterval: TimeInterval = 300
    /// Re-check this often while the takeover is up (seconds).
    var gatePollInterval: TimeInterval = 15
    /// Also require a journal entry today before the gate releases.
    var requireJournal: Bool = false
    /// Enforcement window: gate only between these hours (Romo's day: 8am–10pm).
    var enforceFromHour: Int = 8
    var enforceUntilHour: Int = 22

    init() {}

    // Tolerant decoding: missing keys fall back to defaults so adding fields
    // never wipes an existing config (and its saved agent key).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            ((try? c.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
        }
        agentKey = value(.agentKey, "")
        baseURL = value(.baseURL, "https://timeboxinglife.com")
        pollInterval = value(.pollInterval, 300)
        gatePollInterval = value(.gatePollInterval, 15)
        requireJournal = value(.requireJournal, false)
        enforceFromHour = value(.enforceFromHour, 8)
        enforceUntilHour = value(.enforceUntilHour, 22)
    }

    static var dir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TimeBoxGatekeeper", isDirectory: true)
    }
    static var path: URL { dir.appendingPathComponent("config.json") }

    static func load() -> Config {
        guard let data = try? Data(contentsOf: path),
              let cfg = try? JSONDecoder().decode(Config.self, from: data) else { return Config() }
        return cfg
    }

    func save() {
        try? FileManager.default.createDirectory(at: Config.dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) { try? data.write(to: Config.path) }
    }
}

// MARK: - Readiness client

struct Readiness: Decodable {
    struct Top3: Decodable {
        let count: Int
        let complete: Bool
    }
    let ready: Bool
    let date: String
    let top3: Top3
    let unsorted_brain_dumps: Int
    let journaled_today: Bool?
}

enum ReadinessResult {
    case ready
    case notReady(Readiness)
    case unavailable(String) // network/auth failure — never enforce on failure
}

func fetchReadiness(config: Config, completion: @escaping (ReadinessResult) -> Void) {
    guard !config.agentKey.isEmpty,
          let url = URL(string: config.baseURL + "/api/public/agent/readiness") else {
        completion(.unavailable("no agent key configured"))
        return
    }
    var req = URLRequest(url: url, timeoutInterval: 15)
    req.setValue("Bearer \(config.agentKey)", forHTTPHeaderField: "Authorization")
    URLSession.shared.dataTask(with: req) { data, resp, err in
        let done: (ReadinessResult) -> Void = { r in DispatchQueue.main.async { completion(r) } }
        if let err { done(.unavailable(err.localizedDescription)); return }
        guard let http = resp as? HTTPURLResponse, let data else {
            done(.unavailable("no response")); return
        }
        guard http.statusCode == 200 else {
            done(.unavailable("HTTP \(http.statusCode)")); return
        }
        guard let r = try? JSONDecoder().decode(Readiness.self, from: data) else {
            done(.unavailable("bad payload")); return
        }
        var ready = r.ready
        if config.requireJournal, r.journaled_today == false { ready = false }
        done(ready ? .ready : .notReady(r))
    }.resume()
}

// MARK: - Takeover window

/// Borderless NSWindows refuse key/main status by default, which silently
/// blocks all keyboard input (and focus-dependent clicks) in the webview —
/// this subclass is what makes the sign-in form typable.
final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Full-screen, always-on-top window showing the /gate page.
/// Release paths: readiness turns ready (auto), or hold ⌥+Esc ~3s (escape hatch).
final class GateWindowController: NSObject {
    private var windows: [NSWindow] = []
    private var webView: WKWebView?
    private var escapeHeldSince: Date?
    private var keyMonitor: Any?
    var onEscapeHatch: (() -> Void)?

    var isShowing: Bool { !windows.isEmpty }

    func show(config: Config) {
        guard windows.isEmpty else { return }
        NSApp.setActivationPolicy(.regular)

        for (i, screen) in NSScreen.screens.enumerated() {
            let win = KeyableWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.level = .screenSaver
            win.isOpaque = true
            win.backgroundColor = .black
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            win.isReleasedWhenClosed = false

            if i == 0 {
                let wv = WKWebView(frame: screen.frame)
                wv.load(URLRequest(url: URL(string: config.baseURL + "/gate")!))
                let hint = NSTextField(labelWithString: "TimeBox Gatekeeper — finishes when you're ready · hold ⌥⎋ 3s to bail out")
                hint.textColor = NSColor.white.withAlphaComponent(0.35)
                hint.font = .systemFont(ofSize: 11)
                hint.translatesAutoresizingMaskIntoConstraints = false

                let container = NSView(frame: screen.frame)
                wv.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(wv)
                container.addSubview(hint)
                NSLayoutConstraint.activate([
                    wv.topAnchor.constraint(equalTo: container.topAnchor),
                    wv.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -24),
                    wv.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                    wv.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                    hint.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                    hint.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -5),
                ])
                win.contentView = container
                webView = wv
            } else {
                // Secondary displays: plain black curtain so there is nowhere to hide.
                let label = NSTextField(labelWithString: "Eyes on the gate →")
                label.textColor = NSColor.white.withAlphaComponent(0.5)
                label.font = .systemFont(ofSize: 22, weight: .light)
                label.translatesAutoresizingMaskIntoConstraints = false
                let v = NSView(frame: screen.frame)
                v.addSubview(label)
                NSLayoutConstraint.activate([
                    label.centerXAnchor.constraint(equalTo: v.centerXAnchor),
                    label.centerYAnchor.constraint(equalTo: v.centerYAnchor),
                ])
                win.contentView = v
            }
            win.makeKeyAndOrderFront(nil)
            if i == 0, let wv = webView { win.makeFirstResponder(wv) }
            windows.append(win)
        }
        NSApp.activate(ignoringOtherApps: true)
        // Re-assert key status on the gate window (activation can steal it).
        if let main = windows.first {
            main.makeKeyAndOrderFront(nil)
            if let wv = webView { main.makeFirstResponder(wv) }
        }

        // Escape hatch: hold Option+Escape for ~3 seconds.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            let isEscape = event.keyCode == 53 && event.modifierFlags.contains(.option)
            if event.type == .keyDown, isEscape {
                if let since = self.escapeHeldSince {
                    if Date().timeIntervalSince(since) >= 3.0 {
                        self.escapeHeldSince = nil
                        self.onEscapeHatch?()
                    }
                } else {
                    self.escapeHeldSince = Date()
                }
                return nil
            }
            if event.type == .keyUp, event.keyCode == 53 { self.escapeHeldSince = nil }
            return event
        }
    }

    func dismiss() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        escapeHeldSince = nil
        webView = nil
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        NSApp.setActivationPolicy(.accessory)
    }

    func reloadGate() {
        webView?.reload()
    }
}

// MARK: - App delegate (menu bar)

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var config = Config.load()
    private let gate = GateWindowController()
    private var pollTimer: Timer?
    private var snoozedUntil: Date?
    private var lastStatus = "Not checked yet"

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "🚪"
        gate.onEscapeHatch = { [weak self] in
            self?.snooze(minutes: 10)
            self?.gate.dismiss()
        }
        rebuildMenu()
        schedulePoll()
        checkNow()
    }

    private func rebuildMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Status: \(lastStatus)", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Check now", action: #selector(checkNowClicked), keyEquivalent: "r")
        menu.addItem(withTitle: "Gate me now", action: #selector(gateNow), keyEquivalent: "g")
        menu.addItem(withTitle: "Snooze 1 hour", action: #selector(snoozeHour), keyEquivalent: "")
        menu.addItem(.separator())
        let journalItem = NSMenuItem(title: "Require journal entry too", action: #selector(toggleJournal), keyEquivalent: "")
        journalItem.state = config.requireJournal ? .on : .off
        menu.addItem(journalItem)
        menu.addItem(withTitle: "Set agent key…", action: #selector(setKey), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Gatekeeper", action: #selector(quit), keyEquivalent: "q")
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
    }

    private func schedulePoll() {
        pollTimer?.invalidate()
        let interval = gate.isShowing ? config.gatePollInterval : config.pollInterval
        pollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.checkNow()
        }
    }

    private func checkNow() {
        if let snoozedUntil, snoozedUntil > Date() { return }
        let hour = Calendar.current.component(.hour, from: Date())
        let inWindow = hour >= config.enforceFromHour && hour < config.enforceUntilHour
        if !inWindow {
            // Outside the day window (before 8am / after 10pm): never gate,
            // and release any takeover that's still up.
            if gate.isShowing { gate.dismiss(); schedulePoll() }
            lastStatus = "Off hours (\(config.enforceFromHour):00–\(config.enforceUntilHour):00)"
            statusItem.button?.title = "🚪🌙"
            rebuildMenu()
            return
        }

        fetchReadiness(config: config) { [weak self] result in
            guard let self else { return }
            switch result {
            case .ready:
                self.lastStatus = "Ready ✅"
                self.statusItem.button?.title = "🚪✅"
                if self.gate.isShowing {
                    self.gate.dismiss()
                    self.schedulePoll()
                }
            case .notReady(let r):
                var parts: [String] = []
                if !r.top3.complete { parts.append("top3 \(r.top3.count)/3") }
                if r.unsorted_brain_dumps > 0 { parts.append("\(r.unsorted_brain_dumps) unsorted") }
                if self.config.requireJournal, r.journaled_today == false { parts.append("no journal yet") }
                self.lastStatus = "Not ready — " + parts.joined(separator: ", ")
                self.statusItem.button?.title = "🚪🔴"
                if !self.gate.isShowing {
                    self.gate.show(config: self.config)
                    self.schedulePoll()
                }
            case .unavailable(let why):
                // Fail OPEN: never lock the machine because wifi or the API is down.
                self.lastStatus = "Unavailable (\(why))"
                self.statusItem.button?.title = "🚪"
                if self.gate.isShowing {
                    self.gate.dismiss()
                    self.schedulePoll()
                }
            }
            self.rebuildMenu()
        }
    }

    private func snooze(minutes: Int) {
        snoozedUntil = Date().addingTimeInterval(TimeInterval(minutes * 60))
        lastStatus = "Snoozed \(minutes)m"
        statusItem.button?.title = "🚪💤"
        rebuildMenu()
    }

    @objc private func checkNowClicked() { checkNow() }

    @objc private func gateNow() {
        gate.show(config: config)
        schedulePoll()
    }

    @objc private func snoozeHour() {
        snooze(minutes: 60)
        if gate.isShowing { gate.dismiss(); schedulePoll() }
    }

    @objc private func toggleJournal() {
        config.requireJournal.toggle()
        config.save()
        rebuildMenu()
        checkNow()
    }

    @objc private func setKey() {
        let alert = NSAlert()
        alert.messageText = "TimeBox agent key"
        alert.informativeText = "Paste your TimeBox Agent API key (starts with your key prefix). It is stored locally in ~/Library/Application Support/TimeBoxGatekeeper/config.json."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = config.agentKey
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            config.agentKey = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            config.save()
            checkNow()
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
