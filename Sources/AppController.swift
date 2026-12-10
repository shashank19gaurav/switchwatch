import AppKit
import Foundation
import ServiceManagement
import UserNotifications

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let hardwareQueue = DispatchQueue(label: "desk-handoff.commands")
    private let scanQueue = DispatchQueue(label: "desk-handoff.peripherals")
    private let hardware: HandoffHardware

    private var pollTimer: Timer?
    private var scanInFlight = false
    private var scanGeneration = 0
    private var busy = false

    private var config: Config?
    private var configError: String?
    private var engine: MonitorEngine?
    private var lastReport: HandoffReport?
    private var lastReportTitle: String?

    private var notificationStatus: UNAuthorizationStatus = .notDetermined
    private var notificationsAuthorized = false
    private var loginError: String?

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        hardware = HandoffHardware.live()
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
        loadConfig()
        refreshNotificationStatus(requestIfNeeded: true)
        refreshUI()
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // MARK: - Configuration and polling

    private func loadConfig() {
        pollTimer?.invalidate()
        pollTimer = nil
        scanGeneration += 1
        scanInFlight = false
        do {
            let loaded = try ConfigLoader.load()
            config = loaded
            configError = nil
            engine = MonitorEngine(
                roles: PeripheralRole.allCases,
                timing: MonitorTiming(),
                start: Date())
            startPolling()
        } catch {
            config = nil
            engine = nil
            configError = AppText.describe(error)
        }
        refreshUI()
    }

    private func startPolling() {
        let interval = engine?.timing.pollInterval ?? 1
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.poll()
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        poll()
    }

    /// Peripheral sampling runs on its own serial queue, independent of the
    /// command queue, so it keeps observing devices while a handoff runs.
    private func poll() {
        guard config != nil, engine != nil else { return }
        updateEngine { $0.tick(at: Date()) }
        guard !scanInFlight else { return }
        guard let expected = config?.peripherals.byRole else { return }
        scanInFlight = true
        let generation = scanGeneration
        scanQueue.async {
            let result: Result<[PeripheralRole: String], Error>
            do {
                result = .success(try Peripherals.snapshot(expected: expected))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                self.scanInFlight = false
                guard generation == self.scanGeneration else { return }
                let now = Date()
                switch result {
                case .success(let names):
                    self.updateEngine { $0.scanSucceeded(names, at: now) }
                case .failure(let error):
                    self.updateEngine { $0.scanFailed(AppText.describe(error), at: now) }
                }
            }
        }
    }

    private func updateEngine(_ body: (inout MonitorEngine) -> [MonitorEffect]) {
        guard var engine = engine else { return }
        let effects = body(&engine)
        self.engine = engine
        emit(effects)
        refreshUI()
    }

    // MARK: - Shared handoff action

    private func handoffBlockers() -> [String] {
        HandoffGate.blockers(
            busy: busy,
            configError: configError,
            config: config,
            phase: engine?.phase)
    }

    /// The combined menu action. Gating, entering the Switching state, and the
    /// no-overlap guard all happen on the main thread before any hardware work
    /// is dispatched.
    private func performHandoff() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.performHandoff() }
            return
        }
        guard handoffBlockers().isEmpty, let config = config else { return }
        busy = true
        lastReport = nil
        lastReportTitle = "Switch to Windows"
        updateEngine { $0.beginSwitch(at: Date()) }
        let workflow = HandoffWorkflow(config: config, hardware: hardware)
        hardwareQueue.async {
            let report = workflow.runCombined()
            DispatchQueue.main.async {
                self.finish(report: report, title: "Switch to Windows", combined: true)
            }
        }
    }

    private func finish(report: HandoffReport, title: String, combined: Bool) {
        busy = false
        lastReport = report
        lastReportTitle = title
        if combined {
            if report.mouseCommandSent {
                updateEngine { $0.switchSucceeded(at: Date()) }
            } else {
                updateEngine { $0.switchFailed(at: Date()) }
            }
        }
        refreshUI()
    }

    @objc private func switchToWindows() {
        performHandoff()
    }

    @objc private func setDisplayInput(_ sender: NSMenuItem) {
        guard !busy, let config = config, configError == nil,
              let rawRole = sender.representedObject as? String,
              let role = DisplayRole(rawValue: rawRole),
              let source = HandoffInput(rawValue: sender.tag) else { return }
        busy = true
        let displayName = config.display(role)?.name ?? role.rawValue
        let workflow = HandoffWorkflow(config: config, hardware: hardware)
        hardwareQueue.async {
            let report = workflow.setInput(role: role, source: source)
            DispatchQueue.main.async {
                self.finish(report: report, title: "\(displayName) → \(source.title)", combined: false)
            }
        }
    }

    @objc private func resumeMonitoring() {
        updateEngine { $0.resumeMonitoring(at: Date()) }
    }

    // MARK: - Notifications

    private func refreshNotificationStatus(requestIfNeeded: Bool = false) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async {
                self.notificationStatus = settings.authorizationStatus
                switch settings.authorizationStatus {
                case .authorized, .provisional, .ephemeral:
                    self.notificationsAuthorized = true
                default:
                    self.notificationsAuthorized = false
                }
                if requestIfNeeded && settings.authorizationStatus == .notDetermined {
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
                        DispatchQueue.main.async { self.refreshNotificationStatus() }
                    }
                }
            }
        }
    }

    @objc private func enableNotifications() {
        refreshNotificationStatus(requestIfNeeded: true)
    }

    private func emit(_ effects: [MonitorEffect]) {
        for effect in effects {
            switch effect {
            case .notifyMissing(let role, let name):
                let roleTitle = AppText.roleTitle(role)
                let detail = name == roleTitle
                    ? "\(roleTitle) is missing on this Mac."
                    : "\(roleTitle) (\(name)) is missing on this Mac."
                post(
                    title: "Device missing",
                    body: detail + " If you switched computers, choose Resume Monitoring when you return.")
            case .notifyUnconfirmedHandoff:
                let timeout = engine?.timing.departureTimeout ?? 12
                if let report = lastReport {
                    lastReport = HandoffReporting.appendingUnconfirmedDeparture(
                        to: report,
                        timeout: timeout)
                }
                post(
                    title: "Handoff unconfirmed",
                    body: "Mouse departure was not confirmed within \(Int(timeout)) seconds. Check the mouse Easy-Switch channel.")
            }
        }
    }

    private func post(title: String, body: String) {
        guard notificationsAuthorized else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    // MARK: - Login item

    @objc private func toggleLogin() {
        loginError = nil
        if #available(macOS 13.0, *) {
            do {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                } else {
                    try SMAppService.mainApp.register()
                }
            } catch {
                loginError = "Start at Login: \(error.localizedDescription)"
            }
        } else {
            loginError = "Start at Login needs macOS 13 or newer."
        }
        refreshUI()
    }

    @objc private func openLoginItems() {
        if #available(macOS 13.0, *) {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    // MARK: - Config folder

    @objc private func reloadConfiguration() {
        guard !busy else { return }
        loadConfig()
        refreshUI()
    }

    @objc private func openConfigFolder() {
        let folder = ConfigLoader.defaultURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        let status = NSMenuItem(title: statusLine(), action: nil, keyEquivalent: "")
        status.isEnabled = false
        status.toolTip = statusLine()
        menu.addItem(status)

        if let report = lastReport {
            let title = lastReportTitle ?? "Last command"
            let item = NSMenuItem(title: "Last: \(title)", action: nil, keyEquivalent: "")
            let steps = NSMenu()
            steps.autoenablesItems = false
            for step in report.steps {
                let stepItem = NSMenuItem(
                    title: "\(step.status.symbol)  \(step.title) — \(step.detail)",
                    action: nil,
                    keyEquivalent: "")
                stepItem.isEnabled = false
                steps.addItem(stepItem)
            }
            if steps.items.isEmpty {
                let empty = NSMenuItem(title: "No steps", action: nil, keyEquivalent: "")
                empty.isEnabled = false
                steps.addItem(empty)
            }
            item.submenu = steps
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let blockers = handoffBlockers()
        let switchItem = NSMenuItem(
            title: "Switch to Windows",
            action: #selector(switchToWindows),
            keyEquivalent: "")
        switchItem.target = self
        switchItem.isEnabled = blockers.isEmpty
        if !blockers.isEmpty {
            switchItem.toolTip = blockers.joined(separator: "; ")
        }
        menu.addItem(switchItem)
        if let firstBlocker = blockers.first {
            let hint = NSMenuItem(title: firstBlocker, action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }

        let displaysItem = NSMenuItem(title: "Displays", action: nil, keyEquivalent: "")
        let displaysMenu = NSMenu()
        displaysMenu.autoenablesItems = false
        if let config = config, configError == nil {
            for role in DisplayRole.allCases {
                guard let display = config.display(role) else { continue }
                let displayItem = NSMenuItem(title: display.name, action: nil, keyEquivalent: "")
                let inputsMenu = NSMenu()
                inputsMenu.autoenablesItems = false
                for source in HandoffInput.allCases {
                    let inputItem = NSMenuItem(
                        title: source.title,
                        action: #selector(setDisplayInput(_:)),
                        keyEquivalent: "")
                    inputItem.target = self
                    inputItem.tag = source.rawValue
                    inputItem.representedObject = role.rawValue
                    inputItem.isEnabled = !busy
                    inputsMenu.addItem(inputItem)
                }
                displayItem.submenu = inputsMenu
                displaysMenu.addItem(displayItem)
            }
        } else {
            let item = NSMenuItem(title: "Configuration unavailable", action: nil, keyEquivalent: "")
            item.isEnabled = false
            displaysMenu.addItem(item)
        }
        displaysItem.submenu = displaysMenu
        menu.addItem(displaysItem)

        menu.addItem(.separator())

        if let engine = engine {
            for role in PeripheralRole.allCases {
                let title: String
                let name = engine.lastNames[role]
                let isPresent = engine.presence[role] == true
                if isPresent {
                    title = "\(AppText.roleTitle(role)): \(name ?? "present")"
                } else if let name = name {
                    title = "\(AppText.roleTitle(role)): \(name) (missing)"
                } else if engine.scanError != nil {
                    title = "\(AppText.roleTitle(role)): not seen (scan failed)"
                } else {
                    title = "\(AppText.roleTitle(role)): missing"
                }
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
            if let scanError = engine.scanError {
                let item = NSMenuItem(title: "Scan error: \(scanError)", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
        }

        let resume = NSMenuItem(
            title: "Resume Monitoring",
            action: #selector(resumeMonitoring),
            keyEquivalent: "")
        resume.target = self
        resume.isEnabled = engine?.phase.isAway == true
        menu.addItem(resume)

        menu.addItem(.separator())

        if #available(macOS 13.0, *) {
            if SMAppService.mainApp.status == .requiresApproval {
                let item = NSMenuItem(
                    title: "Start at Login: Approval Needed…",
                    action: #selector(openLoginItems),
                    keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            } else {
                let item = NSMenuItem(
                    title: "Start at Login",
                    action: #selector(toggleLogin),
                    keyEquivalent: "")
                item.target = self
                item.state = SMAppService.mainApp.status == .enabled ? .on : .off
                menu.addItem(item)
            }
        } else {
            let item = NSMenuItem(title: "Start at Login (needs macOS 13)", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        switch notificationStatus {
        case .authorized, .provisional, .ephemeral:
            let item = NSMenuItem(title: "Notifications: On", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        case .denied:
            let item = NSMenuItem(title: "Notifications: Off (grant in System Settings)", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        case .notDetermined:
            let item = NSMenuItem(
                title: "Enable Notifications…",
                action: #selector(enableNotifications),
                keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        @unknown default:
            let item = NSMenuItem(title: "Notifications: Unknown", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        let reload = NSMenuItem(
            title: "Reload Configuration",
            action: #selector(reloadConfiguration),
            keyEquivalent: "")
        reload.target = self
        reload.isEnabled = !busy
        menu.addItem(reload)

        let folder = NSMenuItem(
            title: "Open Config Folder",
            action: #selector(openConfigFolder),
            keyEquivalent: "")
        folder.target = self
        menu.addItem(folder)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit Desk Handoff",
            action: #selector(quit),
            keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func statusLine() -> String {
        if let configError = configError {
            return "Config error: \(configError)"
        }
        guard let engine = engine else {
            return "Loading…"
        }
        var text = engine.statusText
        if busy { text += " (working…)" }
        if let loginError = loginError { text += " — \(loginError)" }
        return text
    }

    // MARK: - Status icon

    private func refreshUI() {
        guard let button = statusItem.button else { return }
        let state: MonitorIcon
        if configError != nil {
            state = .scanError
        } else {
            state = engine?.icon ?? .starting
        }
        let symbol: String
        let description: String
        switch state {
        case .starting:
            symbol = "hourglass"
            description = "Desk Handoff starting"
        case .monitoring:
            symbol = "display"
            description = "Desk Handoff monitoring"
        case .missing:
            symbol = "exclamationmark.triangle.fill"
            description = "Desk Handoff: device missing"
        case .switching:
            symbol = "arrow.left.arrow.right"
            description = "Desk Handoff: switching to Windows"
        case .awaiting:
            symbol = "arrow.right.circle"
            description = "Desk Handoff: awaiting mouse departure"
        case .away:
            symbol = "moon.fill"
            description = "Desk Handoff: away on Windows"
        case .scanError:
            symbol = "exclamationmark.circle"
            description = configError != nil
                ? "Desk Handoff: configuration error"
                : "Desk Handoff: peripheral scan failed"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        image?.isTemplate = true
        button.image = image
        button.toolTip = description
    }
}
