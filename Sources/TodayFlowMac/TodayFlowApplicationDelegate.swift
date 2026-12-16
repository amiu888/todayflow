#if canImport(AppKit)
import AppKit
import Foundation
import UniformTypeIdentifiers
import TodayFlowCore
import TodayFlowFeatures

/// The app's `NSApplicationDelegate` (driver.md build order 6): opens the
/// production environment, installs the menu-bar status item, and shows the
/// main panel. The status item is the app's home (6.2), so closing every
/// window keeps the app alive — quit comes from the status-item menu.
@MainActor
public final class TodayFlowApplicationDelegate: NSObject, NSApplicationDelegate {
    public private(set) var environment: AppEnvironment?
    public private(set) var windows: WindowManager?
    public private(set) var statusItem: StatusItemController?
    public private(set) var summary: TodaySummaryModel?
    /// The system-wide capture hotkey (FR-05, default ⌃⌥Space).
    public private(set) var hotKey: GlobalHotKey?
    public private(set) var quickFindHotKey: GlobalHotKey?
    public private(set) var quickFind: QuickFindController?
    /// Nudges and task reminders (FR-42/FR-44).
    public private(set) var notifications: NotificationController?
    /// The automatic end-of-day review (FR-43).
    public private(set) var endOfDayReview: EndOfDayReviewController?
    /// The on-screen popup for tasks due in 12 hours, 5 hours and 1 hour.
    public private(set) var dueNudges: DueNudgeController?
    private weak var dueNudgesMenuItem: NSMenuItem?
    private weak var dockingMenuItem: NSMenuItem?
    private weak var allDesktopsMenuItem: NSMenuItem?
    /// AI planning and Q&A windows (driver.md §8).
    public private(set) var dayPlan: DayPlanWindowController?
    public private(set) var askAI: AskWindowController?
    /// "What I did today" for management.
    public private(set) var dailyReport: DailyReportController?
    /// Optional first-run model download / AI choice.
    public private(set) var aiSetup: AIOnboardingController?

    public override init() {}

    public func applicationDidFinishLaunching(_ notification: Notification) {
        applyAppearance()
        SpellCheckEnabler.shared.start()
        do {
            let environment = try AppEnvironment.makeProduction()
            self.environment = environment
            let summary = TodaySummaryModel(
                repository: environment.workItems,
                calendar: environment.workCalendar
            )
            self.summary = summary
            let windowManager = WindowManager(environment: environment)
            windowManager.summary = summary
            self.windows = windowManager
            windowManager.aiWriter.onOpenSettings = { [weak windowManager] in windowManager?.show(.settings) }
            let review = EndOfDayReviewController(environment: environment)
            self.endOfDayReview = review
            review.onOpenTask = { [weak windowManager] id in windowManager?.show(.detail(id)) }
            let dayPlan = DayPlanWindowController(environment: environment)
            dayPlan.onOpenSettings = { [weak windowManager] in windowManager?.show(.settings) }
            self.dayPlan = dayPlan
            windowManager.onPlanDay = { [weak dayPlan] in dayPlan?.present() }
            let askAI = AskWindowController(environment: environment)
            askAI.onOpenSettings = { [weak windowManager] in windowManager?.show(.settings) }
            self.askAI = askAI
            windowManager.onAskAI = { [weak askAI] in askAI?.present() }
            let aiSetup = AIOnboardingController(environment: environment)
            self.aiSetup = aiSetup
            let mainWindowProvider: @MainActor () -> NSWindow? = { [weak windowManager] in
                windowManager?.window(for: .panel) ?? windowManager?.window(for: .slimBar)
            }
            aiSetup.mainWindowProvider = mainWindowProvider
            dayPlan.mainWindowProvider = mainWindowProvider
            askAI.mainWindowProvider = mainWindowProvider
            review.mainWindowProvider = mainWindowProvider
            let dailyReport = DailyReportController(environment: environment)
            dailyReport.mainWindowProvider = mainWindowProvider
            dailyReport.rewriteAction = AIRewriteAction { [weak windowManager, weak dailyReport] text, field, applyTitle, apply in
                windowManager?.aiWriter.open(
                    text: text, fieldName: field, applyTitle: applyTitle,
                    near: dailyReport?.window, apply: apply
                )
            }
            self.dailyReport = dailyReport
            windowManager.onOpenAISetup = { [weak self] in
                self?.aiSetup?.present(force: true)
            }
            windowManager.onShowOnAllDesktopsChanged = { [weak self] value in
                self?.allDesktopsMenuItem?.state = value ? .on : .off
            }
            let controller = StatusItemController(
                environment: environment,
                windowManager: windowManager,
                summary: summary
            )
            controller.onEndOfDayReview = { [weak review] in review?.present() }
            controller.onPlanDay = { [weak dayPlan] in dayPlan?.present() }
            controller.onDailyReport = { [weak dailyReport] in dailyReport?.present() }
            controller.onAskAI = { [weak askAI] in askAI?.present() }
            controller.onExportJSON = { [weak self] in self?.export(.json) }
            controller.onExportCSV = { [weak self] in self?.export(.csv) }
            controller.onExportExcel = { [weak self] in self?.export(.xlsx) }
            self.statusItem = controller
            installMainMenu()
            summary.onRefreshed = { [weak controller, weak self] progress in
                controller?.apply(progress: progress)
                Task { @MainActor in
                    await self?.notifications?.refresh()
                }
            }
            summary.onEndOfDay = { [weak review] in review?.present() }
            let hotKey = GlobalHotKey { [weak windowManager] in
                windowManager?.showCapture()
            }
            self.hotKey = hotKey
            let quickFind = QuickFindController(environment: environment)
            quickFind.onOpenTask = { [weak windowManager] id in windowManager?.show(.detail(id)) }
            quickFind.onAsk = { [weak askAI] question in askAI?.present(question: question) }
            self.quickFind = quickFind
            // ⌃⌥F (0x03 is the F key) opens Quick Find from any app.
            self.quickFindHotKey = GlobalHotKey(
                identifier: 2, keyCode: 0x03, modifiers: GlobalHotKey.defaultModifiers
            ) { [weak quickFind] in quickFind?.toggle() }
            if !hotKey.isRegistered {
                NSLog("TodayFlow: ⌃⌥Space is unavailable; use the menu-bar New Task item.")
            }
            Task {
                await environment.loadSettings()
                await environment.backupDatabaseIfNeeded()
                // `-seedSample` fills an empty database for screenshots and tutorials.
                await SampleData.seedIfRequested(workItems: environment.workItems, calendar: environment.workCalendar)
                summary.updateCalendar(environment.workCalendar)

                let notifications = NotificationController(
                    repository: environment.workItems,
                    linkRepository: environment.links,
                    reminders: environment.reminders,
                    calendar: environment.workCalendar,
                    onOpen: { windowManager.show(.panel) }
                )
                self.notifications = notifications

                let dueNudges = DueNudgeController(
                    repository: environment.workItems,
                    settings: environment.settings,
                    onOpen: { id in windowManager.show(.detail(id)) }
                )
                self.dueNudges = dueNudges

                await summary.refresh()
                windowManager.show(.panel)
                // The optional AI choice comes first; the notification prompt
                // waits until the setup window closes so a fresh install is
                // not hit by two system dialogs at once.
                if await self.shouldPresentAISetup(environment: environment) {
                    if ProcessInfo.processInfo.environment["TODAYFLOW_UI_TESTING"] != "1" {
                        self.aiSetup?.onClose = {
                            Task { await notifications.requestAuthorization() }
                        }
                    }
                    self.aiSetup?.present(force: true)
                } else {
                    await notifications.requestAuthorization()
                }
                summary.startPolling()
                if ProcessInfo.processInfo.environment["TODAYFLOW_UI_TESTING"] != "1" {
                    dueNudges.start()
                }
                // `-previewDueNudge 1|5|12` on the command line shows a sample.
                if let stage = DueNudgeStage(
                    rawValue: UserDefaults.standard.integer(forKey: "previewDueNudge")
                ) {
                    dueNudges.preview(stage)
                }
            }
        } catch {
            NSLog("TodayFlow: could not open the database — \(error)")
            let alert = NSAlert()
            alert.messageText = "TodayFlow could not start"
            alert.informativeText = "The task database could not be opened: \(error.localizedDescription)"
            alert.alertStyle = .critical
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    /// 6.2: the status item is the app's home — closing every window keeps
    /// the app alive; quit comes from the status-item menu.
    /// Saves open task windows before quitting so no typed text is lost.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let windows else { return .terminateNow }
        Task { @MainActor in
            let ok = await windows.saveAllOpenTasks()
            sender.reply(toApplicationShouldTerminate: ok)
        }
        return .terminateLater
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// FR-01: files dropped on the Dock icon open the capture sheet. (The
    /// SwiftPM executable has no bundle yet, but this is the path a bundled
    /// build uses; it also handles Finder "Open With".)
    public func application(_ application: NSApplication, open urls: [URL]) {
        let objects = urls.map { DroppedObjectLoader.object(forFileURL: $0) }
        windows?.receiveDrop(objects)
    }

    /// Clicking the app in the Dock brings Today forward.
    public func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        windows?.show(.panel)
        return true
    }

    /// Shows the optional AI setup once. Existing users who already have AI
    /// configured are migrated silently; UI tests skip it unless explicitly
    /// asked, so they never block automation.
    private func shouldPresentAISetup(environment: AppEnvironment) async -> Bool {
        guard aiSetup != nil else { return false }
        let process = ProcessInfo.processInfo.environment
        let force = process["TODAYFLOW_SHOW_AI_SETUP"] == "1"
        if force { return true }
        if process["TODAYFLOW_UI_TESTING"] == "1" { return false }
        if await environment.settings.value(for: SettingKeys.aiSetupComplete) == "true" {
            return false
        }
        if let raw = await environment.settings.value(for: SettingKeys.aiEndpoint),
           let data = raw.data(using: .utf8),
           let stored = try? JSONDecoder().decode(AIEndpointSettings.self, from: data),
           stored.enabled
        {
            // Existing installs already made this choice in Settings.
            try? await environment.settings.set(
                "true",
                for: SettingKeys.aiSetupComplete
            )
            return false
        }
        return true
    }

    /// A proper macOS menu bar: standard Edit commands (so text fields work),
    /// File capture/export, and View navigation. The status item remains the
    /// home, but every command is also discoverable here.
    private func installMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        appItem.title = "TodayFlow"
        let appMenu = NSMenu(title: "TodayFlow")
        appMenu.addItem(
            item("About TodayFlow", #selector(about), key: "")
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            item("Settings…", #selector(openSettingsMenu), key: ",")
        )
        appMenu.addItem(
            item("Set Up AI…", #selector(openAISetupMenu), key: "")
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            item("Watch Video Walkthrough", #selector(openTutorialVideo), key: "")
        )
        let appTutorials = item(
            "Tutorials & Guides",
            #selector(openTutorialMenu(_:)),
            key: ""
        )
        appTutorials.representedObject = TutorialLinks.index
        appMenu.addItem(appTutorials)
        appMenu.addItem(.separator())
        appMenu.addItem(
            item("Quit TodayFlow", #selector(quitApp), key: "q")
        )
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(item("New Task…", #selector(newTaskMenu), key: "n"))
        fileMenu.addItem(
            item("Capture Clipboard", #selector(captureClipboardMenu), key: "V", modifiers: [.command, .shift])
        )
        fileMenu.addItem(.separator())
        fileMenu.addItem(item("End-of-Day Review…", #selector(reviewMenu), key: ""))
        fileMenu.addItem(item("Daily Report…", #selector(dailyReportMenu), key: "R", modifiers: [.command, .shift]))
        fileMenu.addItem(item("Plan My Day…", #selector(planMenu), key: ""))
        fileMenu.addItem(item("Ask About Tasks…", #selector(askMenu), key: ""))
        fileMenu.addItem(.separator())
        fileMenu.addItem(item("Export JSON…", #selector(exportJSONMenu), key: ""))
        fileMenu.addItem(item("Export CSV…", #selector(exportCSVMenu), key: ""))
        fileMenu.addItem(item("Export Excel…", #selector(exportExcelMenu), key: ""))
        fileMenu.addItem(.separator())
        fileMenu.addItem(item("Minimize", #selector(minimizeMenu), key: "m"))
        fileMenu.addItem(responderItem("Close Window", #selector(NSWindow.performClose(_:)), key: "w"))
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(responderItem("Undo", Selector(("undo:")), key: "z"))
        editMenu.addItem(responderItem("Redo", Selector(("redo:")), key: "Z"))
        editMenu.addItem(.separator())
        editMenu.addItem(responderItem("Cut", #selector(NSText.cut(_:)), key: "x"))
        editMenu.addItem(responderItem("Copy", #selector(NSText.copy(_:)), key: "c"))
        editMenu.addItem(responderItem("Paste", #selector(NSText.paste(_:)), key: "v"))
        editMenu.addItem(responderItem("Select All", #selector(NSText.selectAll(_:)), key: "a"))
        editMenu.addItem(.separator())
        editMenu.addItem(item("Rewrite with AI…", #selector(rewriteWithAIMenu), key: "r", modifiers: [.command, .control]))
        let spelling = NSMenuItem(title: "Spelling and Grammar", action: nil, keyEquivalent: "")
        let spellingMenu = NSMenu(title: "Spelling and Grammar")
        spellingMenu.addItem(responderItem("Show Spelling and Grammar", #selector(NSText.showGuessPanel(_:)), key: ":"))
        spellingMenu.addItem(responderItem("Check Document Now", #selector(NSText.checkSpelling(_:)), key: ";"))
        spelling.submenu = spellingMenu
        editMenu.addItem(spelling)
        editItem.submenu = editMenu
        main.addItem(editItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let appearanceItem = NSMenuItem(title: "Appearance", action: nil, keyEquivalent: "")
        let appearanceMenu = NSMenu(title: "Appearance")
        appearanceMenu.addItem(item("Dark", #selector(appearanceDark), key: ""))
        appearanceMenu.addItem(item("Light", #selector(appearanceLight), key: ""))
        appearanceMenu.addItem(item("Follow System", #selector(appearanceSystem), key: ""))
        appearanceItem.submenu = appearanceMenu
        viewMenu.addItem(appearanceItem)
        viewMenu.addItem(.separator())
        viewMenu.addItem(item("Today", #selector(showTodayMenu), key: "1"))
        let miniItem = NSMenuItem(title: "Mini Calendar", action: nil, keyEquivalent: "")
        let miniMenu = NSMenu(title: "Mini Calendar")
        miniMenu.addItem(item("Show / Hide", #selector(toggleMiniCalendarMenu), key: "7"))
        miniMenu.addItem(item("Day view", #selector(showMiniDayMenu), key: ""))
        miniMenu.addItem(item("Week view", #selector(showMiniWeekMenu), key: ""))
        miniMenu.addItem(.separator())
        miniMenu.addItem(item("Pin to Top Left", #selector(pinTopLeft), key: ""))
        miniMenu.addItem(item("Pin to Top Right", #selector(pinTopRight), key: ""))
        miniMenu.addItem(item("Pin to Bottom Left", #selector(pinBottomLeft), key: ""))
        miniMenu.addItem(item("Pin to Bottom Right", #selector(pinBottomRight), key: ""))
        miniMenu.addItem(item("Unpin", #selector(unpinMini), key: ""))
        miniItem.submenu = miniMenu
        viewMenu.addItem(miniItem)
        viewMenu.addItem(item("Calendar", #selector(showCalendarMenu), key: "5"))
        viewMenu.addItem(item("Insights", #selector(showInsightsMenu), key: "6"))
        viewMenu.addItem(item("Upcoming", #selector(showUpcomingMenu), key: "2"))
        viewMenu.addItem(item("Completed", #selector(showCompletedMenu), key: "3"))
        viewMenu.addItem(item("Quick Find…", #selector(showQuickFindMenu), key: "k"))
        viewMenu.addItem(
            item("All Tasks & Search", #selector(showAllTasksMenu), key: "f", modifiers: [.command, .shift])
        )
        viewMenu.addItem(item("Task History", #selector(showHistoryMenu), key: "9"))
        viewMenu.addItem(item("Log", #selector(showLogMenu), key: "l"))
        viewMenu.addItem(item("Hierarchy", #selector(showHierarchyMenu), key: "4"))
        viewMenu.addItem(item("Contacts", #selector(showContactsMenu), key: "8"))
        viewMenu.addItem(item("Workflows", #selector(showWorkflowsMenu), key: ""))
        viewMenu.addItem(.separator())
        viewMenu.addItem(item("Slim Bar", #selector(showSlimBarMenu), key: ""))
        viewMenu.addItem(.separator())
        let docking = item("Dock to Edges", #selector(toggleDocking), key: "")
        docking.state = windows?.docking.isEnabled == true ? .on : .off
        dockingMenuItem = docking
        viewMenu.addItem(docking)

        let nudgeItem = NSMenuItem(title: "Due-Soon Popups", action: nil, keyEquivalent: "")
        let nudgeMenu = NSMenu(title: "Due-Soon Popups")
        let nudgeToggle = item("Show When a Task Is Due Soon", #selector(toggleDueNudges), key: "")
        nudgeToggle.state = DueNudgeController.isEnabled ? .on : .off
        dueNudgesMenuItem = nudgeToggle
        nudgeMenu.addItem(nudgeToggle)
        nudgeMenu.addItem(.separator())
        nudgeMenu.addItem(item("Preview: 12 Hours Left", #selector(previewNudge12), key: ""))
        nudgeMenu.addItem(item("Preview: 5 Hours Left", #selector(previewNudge5), key: ""))
        nudgeMenu.addItem(item("Preview: 1 Hour Left", #selector(previewNudge1), key: ""))
        nudgeItem.submenu = nudgeMenu
        viewMenu.addItem(nudgeItem)

        let desktops = item("Show Windows on All Desktops", #selector(toggleAllDesktops), key: "")
        desktops.state = windows?.showOnAllDesktops == true ? .on : .off
        allDesktopsMenuItem = desktops
        viewMenu.addItem(desktops)
        viewItem.submenu = viewMenu
        main.addItem(viewItem)

        // Window: arrange, sort and switch between task windows.
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(responderItem("Minimize", #selector(NSWindow.performMiniaturize(_:)), key: "m"))
        windowMenu.addItem(NSMenuItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        windowMenu.addItem(.separator())
        windowMenu.addItem(item("Task Windows…", #selector(toggleTaskWindowsMenu), key: "t", modifiers: [.command, .option]))
        let arrangeItem = NSMenuItem(title: "Arrange Task Windows", action: nil, keyEquivalent: "")
        let arrangeMenu = NSMenu(title: "Arrange Task Windows")
        for (index, layout) in TaskWindowLayout.allCases.enumerated() {
            let entry = item(layout.label, #selector(arrangeTaskWindowsMenu(_:)), key: "")
            entry.tag = index
            arrangeMenu.addItem(entry)
        }
        arrangeItem.submenu = arrangeMenu
        windowMenu.addItem(arrangeItem)
        let sortItem = NSMenuItem(title: "Sort Task Windows By", action: nil, keyEquivalent: "")
        let sortMenu = NSMenu(title: "Sort Task Windows By")
        for (index, order) in TaskWindowOrder.allCases.enumerated() {
            let entry = item(order.label, #selector(sortTaskWindowsMenu(_:)), key: "")
            entry.tag = index
            sortMenu.addItem(entry)
        }
        sortItem.submenu = sortMenu
        windowMenu.addItem(sortItem)
        windowMenu.addItem(.separator())
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(
            item("Watch Tutorial Video", #selector(openTutorialVideo), key: "")
        )
        let tutorialIndex = item("Tutorial Index on GitHub", #selector(openTutorialMenu(_:)), key: "")
        tutorialIndex.representedObject = TutorialLinks.index
        helpMenu.addItem(tutorialIndex)
        helpMenu.addItem(.separator())
        let gettingStarted = item("Getting Started", #selector(openTutorialMenu(_:)), key: "")
        gettingStarted.representedObject = TutorialLinks.gettingStarted
        helpMenu.addItem(gettingStarted)
        let contactsGuide = item("Contacts, Groups & Tasks", #selector(openTutorialMenu(_:)), key: "")
        contactsGuide.representedObject = TutorialLinks.contacts
        helpMenu.addItem(contactsGuide)
        let jiraGuide = item("Jira Tickets", #selector(openTutorialMenu(_:)), key: "")
        jiraGuide.representedObject = TutorialLinks.jira
        helpMenu.addItem(jiraGuide)
        let aiGuide = item("Local AI Setup", #selector(openTutorialMenu(_:)), key: "")
        aiGuide.representedObject = TutorialLinks.localAI
        helpMenu.addItem(aiGuide)
        let workflowGuide = item("Tray Workflows", #selector(openTutorialMenu(_:)), key: "")
        workflowGuide.representedObject = TutorialLinks.workflows
        helpMenu.addItem(workflowGuide)
        let obsidianGuide = item("Obsidian Sync", #selector(openTutorialMenu(_:)), key: "")
        obsidianGuide.representedObject = TutorialLinks.obsidian
        helpMenu.addItem(obsidianGuide)
        helpMenu.addItem(.separator())
        let videoGuide = item("Video Walkthrough on GitHub", #selector(openTutorialMenu(_:)), key: "")
        videoGuide.representedObject = TutorialLinks.video
        helpMenu.addItem(videoGuide)
        helpItem.submenu = helpMenu
        main.addItem(helpItem)

        NSApp.mainMenu = main
    }

    private func item(
        _ title: String,
        _ action: Selector,
        key: String,
        modifiers: NSEvent.ModifierFlags = [.command]
    ) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: key)
        menuItem.keyEquivalentModifierMask = modifiers
        menuItem.target = self
        return menuItem
    }

    /// Standard Edit commands must travel the responder chain to the focused
    /// text field; a nil target is what makes ⌘C/⌘V/⌘A work.
    private func responderItem(
        _ title: String,
        _ action: Selector,
        key: String
    ) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: key)
        menuItem.keyEquivalentModifierMask = [.command]
        menuItem.target = nil
        return menuItem
    }

    @objc private func about() {
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    /// Edit ▸ Rewrite with AI… (⌃⌘R) for whatever text box has focus.
    @objc private func rewriteWithAIMenu() {
        guard let windows else { return }
        if !windows.aiWriter.rewriteFocusedText() {
            let alert = NSAlert()
            alert.messageText = "Click into some text first"
            alert.informativeText = "Rewrite with AI works on the text box you are typing in. Select part of the text to rewrite only that part."
            alert.runModal()
        }
    }

    @objc private func openSettingsMenu() {
        windows?.show(.settings)
    }

    @objc private func openAISetupMenu() {
        aiSetup?.present(force: true)
    }

    @objc private func openTutorialMenu(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openTutorialVideo() {
        windows?.show(.tutorial)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    @objc private func newTaskMenu() {
        windows?.showCapture()
    }

    @objc private func captureClipboardMenu() {
        windows?.captureClipboard()
    }

    /// Last stop for Edit ▸ Paste (⌘V) when no window, field, or paste
    /// catcher took it — e.g. a tray, History, or Calendar window is in
    /// front. A copied screenshot, file, or link starts a new task instead of
    /// the system beep.
    @objc func paste(_ sender: Any?) {
        let handled = windows?.handlePanelPaste(isEditingText: false) ?? false
        Diagnostics.log(
            "paste",
            "fallback window=\(NSApp.keyWindow?.title ?? "none") handled=\(handled)"
        )
        if !handled { NSSound.beep() }
    }

    @objc private func minimizeMenu() {
        windows?.minimizePanel()
    }

    @objc private func reviewMenu() {
        endOfDayReview?.present()
    }

    @objc private func dailyReportMenu() {
        dailyReport?.present()
    }

    @objc private func planMenu() {
        dayPlan?.present()
    }

    @objc private func askMenu() {
        askAI?.present()
    }

    @objc private func exportJSONMenu() {
        export(.json)
    }

    @objc private func exportCSVMenu() {
        export(.csv)
    }

    @objc private func exportExcelMenu() {
        export(.xlsx)
    }

    // MARK: - Appearance

    private static let appearanceKey = "todayflow.appearance"

    /// Cinematic dark is the default; light and system-follow are one menu
    /// item away and persist across launches.
    private func applyAppearance() {
        switch UserDefaults.standard.string(forKey: Self.appearanceKey) {
        case "light":
            NSApp.appearance = NSAppearance(named: .aqua)
        case "system":
            NSApp.appearance = nil
        default:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    @objc private func appearanceDark() {
        UserDefaults.standard.set("dark", forKey: Self.appearanceKey)
        applyAppearance()
    }

    @objc private func appearanceLight() {
        UserDefaults.standard.set("light", forKey: Self.appearanceKey)
        applyAppearance()
    }

    @objc private func appearanceSystem() {
        UserDefaults.standard.set("system", forKey: Self.appearanceKey)
        applyAppearance()
    }

    @objc private func showTodayMenu() {
        windows?.show(.panel)
    }

    @objc private func showCalendarMenu() {
        windows?.show(.calendar)
    }

    @objc private func toggleMiniCalendarMenu() {
        windows?.toggleMiniCalendar()
    }

    @objc private func showMiniDayMenu() {
        windows?.showMiniCalendar(mode: .day)
    }

    @objc private func showMiniWeekMenu() {
        windows?.showMiniCalendar(mode: .week)
    }

    @objc private func pinTopLeft() { windows?.pinMiniCalendar(to: .topLeft) }
    @objc private func pinTopRight() { windows?.pinMiniCalendar(to: .topRight) }
    @objc private func pinBottomLeft() { windows?.pinMiniCalendar(to: .bottomLeft) }
    @objc private func pinBottomRight() { windows?.pinMiniCalendar(to: .bottomRight) }
    @objc private func unpinMini() { windows?.pinMiniCalendar(to: nil) }

    @objc private func showInsightsMenu() {
        windows?.show(.insights)
    }

    @objc private func showUpcomingMenu() {
        windows?.show(.upcoming)
    }

    @objc private func showCompletedMenu() {
        windows?.show(.completed)
    }

    /// Ticks the current task-window layout and sort in the Window menu.
    @objc func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(arrangeTaskWindowsMenu(_:)), let arranger = windows?.taskWindows {
            menuItem.state = TaskWindowLayout.allCases.firstIndex(of: arranger.layout) == menuItem.tag ? .on : .off
        } else if menuItem.action == #selector(sortTaskWindowsMenu(_:)), let arranger = windows?.taskWindows {
            menuItem.state = TaskWindowOrder.allCases.firstIndex(of: arranger.order) == menuItem.tag ? .on : .off
        }
        return true
    }

    @objc private func toggleTaskWindowsMenu() {
        windows?.taskWindows.toggleSwitcher()
    }

    @objc private func arrangeTaskWindowsMenu(_ sender: NSMenuItem) {
        guard TaskWindowLayout.allCases.indices.contains(sender.tag) else { return }
        windows?.taskWindows.setLayout(TaskWindowLayout.allCases[sender.tag])
    }

    @objc private func sortTaskWindowsMenu(_ sender: NSMenuItem) {
        guard TaskWindowOrder.allCases.indices.contains(sender.tag) else { return }
        windows?.taskWindows.setOrder(TaskWindowOrder.allCases[sender.tag])
    }

    /// ⌘K in the app; ⌃⌥F from any app.
    @objc private func showQuickFindMenu() {
        quickFind?.toggle()
    }

    @objc private func showAllTasksMenu() {
        windows?.show(.allTasks)
    }

    @objc private func toggleDueNudges() {
        DueNudgeController.isEnabled.toggle()
        dueNudgesMenuItem?.state = DueNudgeController.isEnabled ? .on : .off
    }

    @objc private func previewNudge12() { dueNudges?.preview(.twelveHours) }
    @objc private func previewNudge5() { dueNudges?.preview(.fiveHours) }
    @objc private func previewNudge1() { dueNudges?.preview(.oneHour) }

    @objc private func showHistoryMenu() {
        windows?.show(.history)
    }

    @objc private func showLogMenu() {
        windows?.show(.log)
    }

    @objc private func showHierarchyMenu() {
        windows?.show(.hierarchy)
    }

    @objc private func showContactsMenu() {
        windows?.show(.contacts)
    }

    @objc private func showWorkflowsMenu() {
        windows?.show(.workflows)
    }

    @objc private func showSlimBarMenu() {
        windows?.show(.slimBar)
    }

    @objc private func toggleDocking() {
        guard let docking = windows?.docking else { return }
        docking.isEnabled.toggle()
        dockingMenuItem?.state = docking.isEnabled ? .on : .off
    }

    @objc private func toggleAllDesktops() {
        guard let windows else { return }
        windows.showOnAllDesktops.toggle()
        allDesktopsMenuItem?.state = windows.showOnAllDesktops ? .on : .off
    }

    /// NFR-09: export the whole task store as JSON or CSV.
    private func export(_ format: DataExport.Format) {
        guard let environment else { return }
        Task { @MainActor in
            let items = await environment.workItems.allItems()

            let panel = NSSavePanel()
            panel.nameFieldStringValue = "TodayFlow.\(format.fileExtension)"
            switch format {
            case .json:
                panel.allowedContentTypes = [.json]
            case .csv:
                panel.allowedContentTypes = [.commaSeparatedText]
            case .xlsx:
                panel.allowedContentTypes = [
                    UTType(filenameExtension: "xlsx")
                        ?? UTType(filenameExtension: "zip")
                        ?? .data
                ]
            }
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }

            do {
                try DataExport().write(items: items, format: format, to: url)
            } catch {
                self.presentExportError(error)
            }
        }
    }

    private func presentExportError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t export"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.runModal()
    }

    /// Releases the Carbon hotkey before the process exits.
    public func applicationWillTerminate(_ notification: Notification) {
        hotKey?.unregister()
    }
}
#endif
