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
    /// Bedtime: curtain comes down an hour before bedtimeHour, lifts at bedtimeEndHour.
    var bedtimeEnabled: Bool = true
    var bedtimeHour: Int = 22
    var bedtimeEndHour: Int = 1
    /// Epoch seconds; while now < this, the bedtime curtain stays away ("skip tonight").
    var bedtimeSkipUntil: Double? = nil
    /// Don't auto-dismiss a takeover while the user interacted in the last N seconds.
    var interactionGrace: TimeInterval = 45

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
        bedtimeEnabled = value(.bedtimeEnabled, true)
        bedtimeHour = value(.bedtimeHour, 22)
        bedtimeEndHour = value(.bedtimeEndHour, 1)
        bedtimeSkipUntil = ((try? c.decodeIfPresent(Double.self, forKey: .bedtimeSkipUntil)) ?? nil)
        interactionGrace = value(.interactionGrace, 45)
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

enum TakeoverContent {
    case gate            // webview on /gate
    case bedtime(snoozeAvailable: Bool)
}

/// If the app isn't active when the curtain appears, a normal NSButton eats
/// the first click just to activate the app — which reads as "the snooze
/// button doesn't work." Accept the first mouse so one click always counts.
final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Google blocks OAuth inside webviews that look embedded ("disallowed_useragent")
/// and sign-in flows often open popups, which a bare WKWebView silently drops.
/// Safari UA + loading popup requests in place makes the login actually work.
let safariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

final class WebViewDelegate: NSObject, WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // window.open / target=_blank: load it in the same webview instead of dropping it.
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }
}

/// Full-screen, always-on-top takeover across all displays.
/// Release paths: readiness turns ready / bedtime window ends (auto, only when
/// the user has been idle past the grace period), hold ⌥+Esc ~3s, or the
/// always-visible corner bail button (mouse-only escape — must never rely on
/// the app being key, because macOS can refuse programmatic activation).
final class GateWindowController: NSObject {
    private var windows: [NSWindow] = []
    private var webView: WKWebView?
    private let webDelegate = WebViewDelegate()
    private var escapeHeldSince: Date?
    private var keyMonitor: Any?
    private var keyAssertTimer: Timer?
    private(set) var lastInteraction = Date.distantPast
    private(set) var content: TakeoverContent?
    var onEscapeHatch: (() -> Void)?
    var onBedtimeSnooze: (() -> Void)?

    var isShowing: Bool { !windows.isEmpty }
    var showingBedtime: Bool {
        if case .bedtime = content { return true }
        return false
    }

    func userIsIdle(grace: TimeInterval) -> Bool {
        Date().timeIntervalSince(lastInteraction) > grace
    }

    func show(config: Config, content: TakeoverContent) {
        if isShowing {
            // Already up; switch content only if the kind changed (gate <-> bedtime).
            if showingBedtime != isBedtime(content) {
                dismiss()
            } else {
                return
            }
        }
        self.content = content
        lastInteraction = Date() // opening counts as activity; grace starts now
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
                win.contentView = mainContentView(config: config, content: content, frame: screen.frame)
            } else {
                win.contentView = curtainView(frame: screen.frame)
            }
            win.makeKeyAndOrderFront(nil)
            if i == 0, let wv = webView { win.makeFirstResponder(wv) }
            windows.append(win)
        }
        NSApp.activate(ignoringOtherApps: true)
        // Re-assert key status on the main window (activation can steal it).
        if let main = windows.first {
            main.makeKeyAndOrderFront(nil)
            if let wv = webView { main.makeFirstResponder(wv) }
        }

        // macOS 14+ can refuse programmatic activation, leaving the keyboard
        // pointed at the app underneath the takeover. Keep re-asserting until
        // we're genuinely active and key.
        keyAssertTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, let main = self.windows.first else { return }
            if !NSApp.isActive {
                NSApp.activate(ignoringOtherApps: true)
            }
            if main.isVisible, !main.isKeyWindow {
                main.makeKeyAndOrderFront(nil)
                if let wv = self.webView { main.makeFirstResponder(wv) }
            }
        }

        // Track interaction (so we never yank the screen mid-typing) and run
        // the ⌥+Esc escape hatch.
        keyMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .scrollWheel]
        ) { [weak self] event in
            guard let self else { return event }
            self.lastInteraction = Date()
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

    private func isBedtime(_ c: TakeoverContent) -> Bool {
        if case .bedtime = c { return true }
        return false
    }

    private func mainContentView(config: Config, content: TakeoverContent, frame: NSRect) -> NSView {
        let container = NSView(frame: frame)
        let hint = NSTextField(labelWithString: "TimeBox Gatekeeper · hold ⌥⎋ 3s or use the corner button to bail out")
        hint.textColor = NSColor.white.withAlphaComponent(0.35)
        hint.font = .systemFont(ofSize: 11)
        hint.translatesAutoresizingMaskIntoConstraints = false

        // Mouse-only escape that works even if the app never becomes key.
        let bail = FirstMouseButton(title: "Let me out (10 min)", target: self, action: #selector(bailClicked))
        bail.bezelStyle = .rounded
        bail.alphaValue = 0.6
        bail.translatesAutoresizingMaskIntoConstraints = false

        switch content {
        case .gate:
            let wv = WKWebView(frame: frame)
            wv.customUserAgent = safariUA
            wv.uiDelegate = webDelegate
            wv.load(URLRequest(url: URL(string: config.baseURL + "/gate")!))
            wv.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(wv)
            container.addSubview(hint)
            container.addSubview(bail)
            NSLayoutConstraint.activate([
                wv.topAnchor.constraint(equalTo: container.topAnchor),
                wv.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -24),
                wv.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                wv.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                hint.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                hint.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -5),
                bail.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
                bail.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            ])
            webView = wv

        case .bedtime(let snoozeAvailable):
            let moon = NSTextField(labelWithString: "🌙")
            moon.font = .systemFont(ofSize: 64)
            let title = NSTextField(labelWithString: "Wind down.")
            title.textColor = .white
            title.font = .systemFont(ofSize: 34, weight: .light)
            let bedStr = String(format: "%d:00", config.bedtimeHour > 12 ? config.bedtimeHour - 12 : config.bedtimeHour)
            let sub = NSTextField(labelWithString: "Bed at \(bedStr)pm. Tomorrow's top 3 will thank you.")
            sub.textColor = NSColor.white.withAlphaComponent(0.6)
            sub.font = .systemFont(ofSize: 16, weight: .light)

            let stack = NSStackView(views: [moon, title, sub])
            stack.orientation = .vertical
            stack.spacing = 18
            stack.alignment = .centerX

            if snoozeAvailable {
                let snooze = FirstMouseButton(title: "Snooze 10 min (your one snooze)", target: self, action: #selector(bedtimeSnoozeClicked))
                snooze.bezelStyle = .rounded
                snooze.controlSize = .large
                stack.addArrangedSubview(snooze)
            } else {
                let spent = NSTextField(labelWithString: "Snooze already spent tonight.")
                spent.textColor = NSColor.white.withAlphaComponent(0.4)
                spent.font = .systemFont(ofSize: 12)
                stack.addArrangedSubview(spent)
            }

            stack.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(stack)
            container.addSubview(hint)
            container.addSubview(bail)
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                hint.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                hint.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -5),
                bail.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
                bail.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            ])
        }
        return container
    }

    @objc private func bailClicked() {
        DispatchQueue.main.async { [weak self] in
            self?.onEscapeHatch?()
        }
    }

    private func curtainView(frame: NSRect) -> NSView {
        let label = NSTextField(labelWithString: showingBedtime ? "🌙" : "Eyes on the gate →")
        label.textColor = NSColor.white.withAlphaComponent(0.5)
        label.font = .systemFont(ofSize: 22, weight: .light)
        label.translatesAutoresizingMaskIntoConstraints = false
        let v = NSView(frame: frame)
        v.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: v.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: v.centerYAnchor),
        ])
        return v
    }

    @objc private func bedtimeSnoozeClicked() {
        // Defer past the button's action dispatch — tearing the window down
        // from inside its own click handler is asking for trouble.
        DispatchQueue.main.async { [weak self] in
            self?.onBedtimeSnooze?()
        }
    }

    func dismiss() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        keyAssertTimer?.invalidate()
        keyAssertTimer = nil
        escapeHeldSince = nil
        webView = nil
        content = nil
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        NSApp.setActivationPolicy(.accessory)
    }
}

// MARK: - App delegate (menu bar)

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var config = Config.load()
    private let gate = GateWindowController()
    private var pollTimer: Timer?
    private var snoozedUntil: Date?
    private var bedtimeSnoozeDay: String? // yyyy-mm-dd the single bedtime snooze was spent
    private var lastStatus = "Not checked yet"

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "🚪"
        gate.onEscapeHatch = { [weak self] in
            self?.snooze(minutes: 10)
            self?.gate.dismiss()
            self?.schedulePoll()
        }
        gate.onBedtimeSnooze = { [weak self] in
            guard let self else { return }
            self.bedtimeSnoozeDay = Self.dayString()
            self.snooze(minutes: 10)
            self.gate.dismiss()
            self.schedulePoll()
        }
        rebuildMenu()
        schedulePoll()
        checkNow()
    }

    private static func dayString() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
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
        let bedtimeItem = NSMenuItem(title: "Bedtime curtain (9pm)", action: #selector(toggleBedtime), keyEquivalent: "")
        bedtimeItem.state = config.bedtimeEnabled ? .on : .off
        menu.addItem(bedtimeItem)
        if config.bedtimeEnabled {
            let skipped = (config.bedtimeSkipUntil ?? 0) > Date().timeIntervalSince1970
            let skipItem = NSMenuItem(
                title: skipped ? "Bedtime skipped tonight ✓" : "Skip bedtime tonight",
                action: skipped ? nil : #selector(skipBedtimeTonight),
                keyEquivalent: ""
            )
            menu.addItem(skipItem)
        }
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

    /// Bedtime curtain window: from bedtimeHour-1 through bedtimeEndHour (may cross midnight).
    private func inBedtimeWindow(hour: Int) -> Bool {
        guard config.bedtimeEnabled else { return false }
        let start = config.bedtimeHour - 1
        let end = config.bedtimeEndHour
        if start <= end { return hour >= start && hour < end }
        return hour >= start || hour < end
    }

    private func checkNow() {
        if let snoozedUntil, snoozedUntil > Date() { return }
        let hour = Calendar.current.component(.hour, from: Date())

        // Bedtime beats everything else — unless tonight is skipped.
        let bedtimeSkipped = (config.bedtimeSkipUntil ?? 0) > Date().timeIntervalSince1970
        if inBedtimeWindow(hour: hour), !bedtimeSkipped {
            let snoozeAvailable = bedtimeSnoozeDay != Self.dayString()
            lastStatus = "Bedtime 🌙"
            statusItem.button?.title = "🚪🌙"
            if !gate.showingBedtime {
                gate.show(config: config, content: .bedtime(snoozeAvailable: snoozeAvailable))
                schedulePoll()
            }
            rebuildMenu()
            return
        }
        if gate.showingBedtime {
            gate.dismiss()
            schedulePoll()
        }

        let inWindow = hour >= config.enforceFromHour && hour < config.enforceUntilHour
        if !inWindow {
            if gate.isShowing, gate.userIsIdle(grace: config.interactionGrace) {
                gate.dismiss()
                schedulePoll()
            }
            lastStatus = "Off hours (\(config.enforceFromHour):00–\(config.enforceUntilHour):00)"
            statusItem.button?.title = "🚪🌙"
            rebuildMenu()
            return
        }

        fetchReadiness(config: config) { [weak self] result in
            guard let self else { return }
            // A takeover never disappears under a user who touched it in the
            // last `interactionGrace` seconds — mid-login vanish was a bug.
            let mayDismiss = self.gate.userIsIdle(grace: self.config.interactionGrace)
            switch result {
            case .ready:
                self.lastStatus = "Ready ✅"
                self.statusItem.button?.title = "🚪✅"
                if self.gate.isShowing, mayDismiss {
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
                    self.gate.show(config: self.config, content: .gate)
                    self.schedulePoll()
                }
            case .unavailable(let why):
                // Fail OPEN: never lock the machine because wifi or the API is
                // down — but also never yank it mid-interaction.
                self.lastStatus = "Unavailable (\(why))"
                self.statusItem.button?.title = "🚪"
                if self.gate.isShowing, mayDismiss {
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
        gate.show(config: config, content: .gate)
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

    @objc private func toggleBedtime() {
        config.bedtimeEnabled.toggle()
        config.save()
        rebuildMenu()
        checkNow()
    }

    @objc private func skipBedtimeTonight() {
        // Skip through the end of the current-or-upcoming window: the next
        // time the clock reads bedtimeEndHour:00 is exactly that boundary.
        let next = Calendar.current.nextDate(
            after: Date(),
            matching: DateComponents(hour: config.bedtimeEndHour, minute: 0),
            matchingPolicy: .nextTime
        ) ?? Date().addingTimeInterval(4 * 3600)
        config.bedtimeSkipUntil = next.timeIntervalSince1970
        config.save()
        if gate.showingBedtime {
            gate.dismiss()
            schedulePoll()
        }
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
