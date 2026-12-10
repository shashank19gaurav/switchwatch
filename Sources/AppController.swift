import AppKit
import Foundation
import ServiceManagement
import UserNotifications

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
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
    private var notificationRefresh = NotificationSettingsRefresh()
    private weak var notificationsItem: NSMenuItem?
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
        UNUserNotificationCenter.current().delegate = self
        loadConfig()
        refreshNotificationStatus(requestIfNeeded: true)
        refreshUI()
    }

    /// Menu-only app: show notifications even while it is frontmost.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshNotificationStatus()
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
            // Only roles with a valid configured identity are monitored;
            // invalid ones are reported from roleIssues in the menu.
            let roles = PeripheralRole.allCases.filter { loaded.peripherals.byRole[$0] != nil }
            engine = MonitorEngine(
                roles: roles,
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
            // Sampled on this queue so the engine can tell whether the scan
            // observed the mouse after the handoff command returned.
            let sampledAt = Date()
            let result: Result<[PeripheralRole: String], Error>
            do {
                result = .success(try Peripherals.snapshot(expected: expected))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                guard generation == self.scanGeneration else { return }
                self.scanInFlight = false
                let now = Date()
                switch result {
                case .success(let names):
                    self.updateEngine { $0.scanSucceeded(names, startedAt: sampledAt, at: now) }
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
            let finishedAt = Date()
            DispatchQueue.main.async {
                self.finish(
                    report: report,
                    title: "Switch to Windows",
                    combined: true,
                    finishedAt: finishedAt)
            }
        }
    }

    private func finish(report: HandoffReport, title: String, combined: Bool, finishedAt: Date = Date()) {
        busy = false
        lastReport = report
        lastReportTitle = title
        if combined {
            if report.mouseCommandSent {
                updateEngine { $0.switchSucceeded(at: finishedAt) }
            } else {
                updateEngine { $0.switchFailed(at: Date()) }
            }
        }
        refreshUI()
    }

    @objc private func switchToWindows() {
        performHandoff()
    }

    /// True while the combined handoff can still append its departure result
    /// to the last report, so no other command may replace that report.
    private var handoffInProgress: Bool {
        engine?.phase.isHandoffInProgress ?? false
    }

    @objc private func setDisplayInput(_ sender: NSMenuItem) {
        guard !busy, !handoffInProgress, let config = config, configError == nil,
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
        let query = notificationRefresh.begin(requestIfNeeded: requestIfNeeded)
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async {
                guard let requestIfNeeded = self.notificationRefresh.accept(query) else { return }
                let deliverable: Bool
                switch settings.authorizationStatus {
                case .authorized, .provisional, .ephemeral:
                    deliverable = true
                default:
                    deliverable = false
                }
                self.engine?.notificationsAuthorized = deliverable
                self.notificationStatus = settings.authorizationStatus
                if let item = self.notificationsItem {
                    self.configureNotificationsItem(item)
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
                guard let attempt = engine?.alertAttempt(for: role) else { continue }
                post(
                    title: "Device missing",
                    body: detail + " If you switched computers, choose Resume Monitoring when you return.",
                    completion: { [weak self] error in
                        guard let error = error as? UNError, error.code == .notificationsNotAllowed else { return }
                        DispatchQueue.main.async { [weak self] in
                            self?.engine?.notificationDenied(for: role, attempt: attempt)
                            self?.refreshNotificationStatus()
                        }
                    })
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

    private func post(title: String, body: String, completion: ((Error?) -> Void)? = nil) {
        // Submit every alert: the cached authorization may be stale after a
        // System Settings change, and the notification center decides delivery.
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: completion)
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
        guard !busy, !handoffInProgress else { return }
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
        // Pick up authorization granted in System Settings while running.
        refreshNotificationStatus()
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
                    inputItem.isEnabled = !busy && !handoffInProgress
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

        if let config = config, configError == nil {
            for role in PeripheralRole.allCases {
                let title: String
                if let issue = config.peripherals.roleIssues[role] {
                    title = "\(AppText.roleTitle(role)): \(issue)"
                } else if let engine = engine {
                    let name = engine.lastNames[role]
                    if engine.presence[role] == true {
                        title = "\(AppText.roleTitle(role)): \(name ?? "present")"
                    } else if let name = name {
                        title = "\(AppText.roleTitle(role)): \(name) (missing)"
                    } else if engine.scanError != nil {
                        title = "\(AppText.roleTitle(role)): not seen (scan failed)"
                    } else {
                        title = "\(AppText.roleTitle(role)): missing"
                    }
                } else {
                    title = "\(AppText.roleTitle(role)): starting"
                }
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
            if let scanError = engine?.scanError {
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

        let notificationItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        configureNotificationsItem(notificationItem)
        notificationsItem = notificationItem
        menu.addItem(notificationItem)

        let reload = NSMenuItem(
            title: "Reload Configuration",
            action: #selector(reloadConfiguration),
            keyEquivalent: "")
        reload.target = self
        reload.isEnabled = !busy && !handoffInProgress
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

    private func configureNotificationsItem(_ item: NSMenuItem) {
        item.target = nil
        item.action = nil
        item.isEnabled = notificationStatus == .notDetermined
        switch notificationStatus {
        case .authorized, .provisional, .ephemeral:
            item.title = "Notifications: On"
        case .denied:
            item.title = "Notifications: Off (grant in System Settings)"
        case .notDetermined:
            item.title = "Enable Notifications…"
            item.target = self
            item.action = #selector(enableNotifications)
        @unknown default:
            item.title = "Notifications: Unknown"
        }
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
