#if canImport(AppKit)
import AppKit
import Foundation
import SwiftUI
import TodayFlowCore
import TodayFlowDesign
import TodayFlowFeatures
import TodayFlowRecognition

/// Owns the app's windows (driver.md lines 145-152). Windows are created on
/// demand, keyed by `WindowKind`, and reused while open. The panel and slim
/// bar are floating `PanelWindow`s; the rest are standard titled windows.
@MainActor
public final class WindowManager: NSObject, NSWindowDelegate {
    private let environment: AppEnvironment
    private var windows: [WindowKind: NSWindow] = [:]
    /// Open task windows' models, so closing a window or quitting can save
    /// edits that have not been written yet.
    private var detailModels: [UUIDv7: DetailViewModel] = [:]
    private let capture: CaptureWindowController
    private let dropLoader = DroppedObjectLoader()
    private let attachmentActions = AttachmentActions()
    private let focus: FocusWindowController
    private let miniCalendar: MiniCalendarWindowController
    /// One shared Today model for the panel, popover, and tray windows.
    public let todayModel: TodayViewModel
    private let trayWindows: TrayWindowController
    /// Shared contacts window model.
    public let contactsModel: ContactsViewModel
    /// Optional two-way Obsidian bridge. Inert until Settings configures it.
    public let obsidian: ObsidianSyncController
    /// Sync with the TodayFlow server (Settings ▸ Sync). Off until paired.
    public let sync: SyncController?
    /// Header badges for server and Obsidian sync.
    public let syncBadges = SyncBadgesModel()
    /// The tab the next Settings window opens on.
    private var settingsTab: String?
    private let contactsImporter = ContactsImporter()
    /// Opens the optional first-run AI setup from Settings or the app menu.
    public var onOpenAISetup: (@MainActor @Sendable () -> Void)?
    /// AI actions surfaced in the Today header.
    public var onAskAI: (() -> Void)?
    public var onPlanDay: (() -> Void)?
    /// Snaps floating windows to screen edges and neighbouring windows.
    public let docking = WindowDockController()
    /// When true, all app windows follow the user across every Space.
    public var showOnAllDesktops: Bool {
        didSet {
            UserDefaults.standard.set(showOnAllDesktops, forKey: Self.desktopsKey)
            for window in windows.values {
                applyDesktopBehavior(to: window)
            }
            onShowOnAllDesktopsChanged?(showOnAllDesktops)
        }
    }
    /// Lets the app menu keep its checkmark in sync with the header anchor.
    public var onShowOnAllDesktopsChanged: ((Bool) -> Void)?

    private static let desktopsKey = "todayflow.allDesktops"

    /// Arranges, sorts and titles open task windows; owns the switcher.
    public let taskWindows: TaskWindowArranger

    /// "Group related tasks" (row menu, task window Group… button).
    public let groupRelated: GroupRelatedController

    func groupRelatedAction(near kind: WindowKind) -> GroupRelatedAction {
        GroupRelatedAction { [weak self] id in
            guard let self else { return }
            self.groupRelated.present(for: id, near: self.windows[kind] ?? NSApp.keyWindow)
        }
    }

    /// The AI Writer (✨ Rewrite buttons and Edit ▸ Rewrite with AI…).
    public let aiWriter: AIWriterController

    /// The ✨ Rewrite action for views in `kind`'s window.
    func rewriteAction(for kind: WindowKind) -> AIRewriteAction {
        AIRewriteAction { [weak self] text, field, applyTitle, apply in
            guard let self else { return }
            self.aiWriter.open(
                text: text, fieldName: field, applyTitle: applyTitle,
                near: self.windows[kind], apply: apply
            )
        }
    }

    /// The shared summary model (driver.md FR-40); the delegate assigns it
    /// after construction. The slim bar reads it in `body` so it stays live.
    public var summary: TodaySummaryModel?

    public init(environment: AppEnvironment) {
        self.environment = environment
        self.capture = CaptureWindowController(environment: environment)
        self.aiWriter = AIWriterController(environment: environment)
        self.groupRelated = GroupRelatedController(environment: environment)
        self.taskWindows = TaskWindowArranger()
        self.capture.rewriteAction = AIRewriteAction { [aiWriter] text, field, applyTitle, apply in
            aiWriter.open(text: text, fieldName: field, applyTitle: applyTitle, near: NSApp.keyWindow, apply: apply)
        }
        self.focus = FocusWindowController(environment: environment)
        self.miniCalendar = MiniCalendarWindowController(environment: environment)
        let model = TodayViewModel(
            repository: environment.workItems,
            linkRepository: environment.links,
            attachmentRepository: environment.attachments,
            settingRepository: environment.settings,
            calendar: environment.workCalendar,
            deviceId: "local"
        )
        self.todayModel = model
        self.trayWindows = TrayWindowController(model: model)
        self.contactsModel = ContactsViewModel(
            repository: environment.contacts,
            workItems: environment.workItems
        )
        self.obsidian = ObsidianSyncController(
            workItems: environment.workItems,
            links: environment.links,
            contacts: environment.contacts,
            attachments: environment.attachments,
            activities: environment.activities,
            settings: environment.settings,
            keychain: environment.keychain,
            calendar: environment.workCalendar
        )
        self.sync = environment.databaseQueue.map {
            SyncController(
                queue: $0,
                databaseURL: environment.databaseURL,
                settings: environment.settings,
                keychain: environment.keychain
            )
        }
        self.showOnAllDesktops = UserDefaults.standard.object(forKey: Self.desktopsKey) as? Bool ?? false
        super.init()
        self.todayModel.startWorkflowPolling()
        self.obsidian.onStatusChange = { [weak self] status in self?.syncBadges.obsidian = status }
        self.sync?.onStatusChange = { [weak self] status in self?.syncBadges.server = status }
        self.syncBadges.onOpenServer = { [weak self] in self?.showSettings(tab: "Sync") }
        self.syncBadges.onOpenObsidian = { [weak self] in self?.showSettings(tab: "Obsidian") }
        self.syncBadges.onSyncServerNow = { [weak self] in
            guard let sync = self?.sync else { return }
            Task { @MainActor in await sync.syncNow() }
        }
        self.syncBadges.onSyncObsidianNow = { [weak self] in self?.syncObsidianNow() }
        self.obsidian.start()
        if let sync = self.sync {
            Task { @MainActor in await sync.start() }
        }
        self.todayModel.onOpenTask = { [weak self] id in self?.show(.detail(id)) }
        self.taskWindows.windowsProvider = { [weak self] in
            var result: [UUIDv7: NSWindow] = [:]
            for (kind, window) in self?.windows ?? [:] {
                if case .detail(let id) = kind { result[id] = window }
            }
            return result
        }
        self.taskWindows.itemProvider = { [weak self] id in self?.detailModels[id]?.item }
        self.taskWindows.panelProvider = { [weak self] in self?.windows[.panel] ?? self?.windows[.slimBar] }
        self.taskWindows.onClose = { [weak self] id in self?.windows[.detail(id)]?.performClose(nil) }
        self.todayModel.onGroupRelated = { [weak self] id in
            self?.groupRelated.present(for: id, near: self?.windows[.panel] ?? self?.windows[.slimBar])
        }
        self.todayModel.onFocusTask = { [weak self] id in self?.presentFocus(id) }
        self.contactsModel.onOpenTask = { [weak self] id in self?.show(.detail(id)) }
        let mainWindowProvider: @MainActor () -> NSWindow? = { [weak self] in
            self?.windows[.panel] ?? self?.windows[.slimBar]
        }
        self.capture.mainWindowProvider = mainWindowProvider
        self.focus.mainWindowProvider = mainWindowProvider
        self.trayWindows.panelFrame = { [weak self] in self?.windows[.panel]?.frame }
        self.trayWindows.panelWindow = { [weak self] in self?.windows[.panel] }
        self.miniCalendar.onOpenDetail = { [weak self] id in self?.show(.detail(id)) }
        self.miniCalendar.onOpenMain = { [weak self] in
            self?.show(.panel)
            self?.miniCalendar.dismiss()
        }
        self.capture.onSaved = { [weak self] id in
            guard let self else { return }
            NotificationCenter.default.post(name: TodayFlowEvents.itemsChanged, object: nil)
            self.show(.panel)

            Task { @MainActor [weak self] in
                guard let self else { return }
                let item = await self.environment.workItems.item(id)
                let message = self.captureConfirmation(for: item)
                // Let the Today view's notification subscription attach when
                // the panel was closed and has just been recreated.
                try? await Task.sleep(for: .milliseconds(150))
                NotificationCenter.default.post(
                    name: TodayFlowEvents.captureSaved,
                    object: nil,
                    userInfo: ["message": message]
                )
            }
        }
    }

    /// Opens an empty quick-add capture panel (FR-05 hotkey).
    public func showCapture() {
        capture.present()
    }

    /// Opens the quick-add panel seeded with dropped objects (FR-01/FR-06).
    /// `splitIntoTasks` is the ⌥-drop behavior: one task per object.
    public func showCapture(dropped: [DroppedObject], splitIntoTasks: Bool = false) {
        guard !dropped.isEmpty else {
            showCapture()
            return
        }
        let recognized = dropped.map { environment.pipeline.recognize($0) }
        capture.present(
            dropped: dropped,
            recognized: recognized,
            splitIntoTasks: splitIntoTasks
        )
    }

    /// Converts an AppKit drop and routes it: onto a row, it becomes
    /// attachments on that task (FR-04); anywhere else it opens the sheet.
    /// Returns immediately so the drag operation completes without waiting for
    /// the provider loads.
    @discardableResult
    public func handleDrop(_ providers: [NSItemProvider], onto itemId: UUIDv7? = nil) -> Bool {
        // The provider load is async and some apps withdraw their item after
        // the drop callback returns. Snapshot the drag pasteboard synchronously
        // first; it is the most reliable source for Finder file drags.
        let pasteboardFallback = DroppedObjectLoader.objectsFromDragPasteboard()
        // Outlook and Mail drag a message as a file promise. SwiftUI accepts
        // it but may hand over no providers, so read the promise here, while
        // the drag pasteboard still exists.
        let dragPasteboard = NSPasteboard(name: .drag)
        let promises = DroppedObjectLoader.filePromises(on: dragPasteboard)
        let promiseSource = DroppedObjectLoader.sourceAppHint(
            from: (dragPasteboard.types ?? []).map(\.rawValue)
        ) ?? DroppedObjectLoader.externalSourceApp()
        DropDiagnostics.log(
            "drop providers=\(providers.count) "
                + "types=\(providers.map(\.registeredTypeIdentifiers)) "
                + "pasteboardFallback=\(pasteboardFallback.count) promises=\(promises.count)"
        )

        guard !providers.isEmpty || !pasteboardFallback.isEmpty || !promises.isEmpty else {
            DropDiagnostics.log("drop: no providers and no pasteboard objects")
            return false
        }

        // Read the modifier at drop time, before the async provider loads.
        let splitIntoTasks = NSEvent.modifierFlags.contains(.option)
        Task { @MainActor [weak self] in
            guard let self else { return }
            var loaded = await self.dropLoader.load(from: providers)
            if loaded.isEmpty, !promises.isEmpty {
                loaded = await DroppedObjectLoader.receive(promises, sourceApp: promiseSource)
            }
            let objects = loaded.isEmpty ? pasteboardFallback : loaded
            DropDiagnostics.log("drop: loaded=\(loaded.count) using=\(objects.count)")
            guard !objects.isEmpty else {
                self.presentDropError()
                return
            }
            if let itemId {
                DropDiagnostics.log("drop route=attach item=\(itemId) objects=\(objects.count)")
                await self.attach(objects, to: itemId)
            } else {
                DropDiagnostics.log("drop route=capture objects=\(objects.count)")
                self.showCapture(dropped: objects, splitIntoTasks: splitIntoTasks)
            }
        }
        return true
    }

    /// ⌘V (or the Paste button) in a task window: attaches the clipboard's
    /// images, files, links, or text to that task. Returns false when the key
    /// should fall through to the focused text field, or nothing is attachable.
    public func handlePaste(onto itemId: UUIDv7, isEditingText: Bool) -> Bool {
        let pasteboard = NSPasteboard.general
        let types = pasteboard.types ?? []
        if types.isEmpty, !isEditingText {
            return ClipboardAccess.explainIfBlocked(pasteboard)
        }
        guard DroppedObjectLoader.pasteRoute(
            types: types,
            isEditingText: isEditingText
        ) == .attach else { return false }
        let objects = DroppedObjectLoader.objectsFromClipboard(pasteboard)
        if objects.isEmpty { return ClipboardAccess.explainIfBlocked(pasteboard) }
        DropDiagnostics.log("paste route=attach item=\(itemId) objects=\(objects.count)")
        guard !objects.isEmpty else { return false }
        Task { @MainActor [weak self] in
            await self?.attach(objects, to: itemId, origin: "paste")
        }
        return true
    }

    /// ⌘V in the Today panel: starts a new task from the clipboard's image,
    /// file, or link, exactly like dropping it on the panel background.
    public func handlePanelPaste(isEditingText: Bool) -> Bool {
        let pasteboard = NSPasteboard.general
        let types = pasteboard.types ?? []
        if types.isEmpty, !isEditingText {
            return ClipboardAccess.explainIfBlocked(pasteboard)
        }
        guard DroppedObjectLoader.pasteRoute(
            types: types,
            isEditingText: isEditingText
        ) == .attach else { return false }
        let objects = DroppedObjectLoader.objectsFromClipboard(pasteboard)
        if objects.isEmpty { return ClipboardAccess.explainIfBlocked(pasteboard) }
        DropDiagnostics.log("paste route=capture objects=\(objects.count)")
        guard !objects.isEmpty else { return false }
        showCapture(dropped: objects, splitIntoTasks: false)
        return true
    }

    /// Handles objects that were already converted (menu-bar drags and
    /// `application(_:open:)` file drops).
    public func receiveDrop(_ objects: [DroppedObject], splitIntoTasks: Bool = false) {
        showCapture(dropped: objects, splitIntoTasks: splitIntoTasks)
    }

    /// Opens the focused-work timer for one task.
    public func presentFocus(_ id: UUIDv7) {
        focus.present(itemId: id)
    }

    /// Opens a full tray window with every task, reorder, and remove controls.
    public func openTray(_ id: UUIDv7) {
        trayWindows.open(trayId: id)
    }

    /// Attaches the panel to another app's window edge.
    @discardableResult
    public func dockPanel(to bundleId: String, edge: DockEdge) -> Bool {
        show(.panel)
        guard let panel = window(for: .panel) else { return false }
        guard let running = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleId)
            .first
        else {
            presentDockError(
                appName: bundleId,
                reason: "The application is no longer running."
            )
            return false
        }
        let name = running.localizedName ?? bundleId
        guard WindowDockController.frontWindowFrame(for: running.processIdentifier) != nil else {
            presentDockError(
                appName: name,
                reason: "Open a normal window in \(name) first, then try Dock again."
            )
            return false
        }
        docking.dock(
            panel: panel,
            bundleId: bundleId,
            appName: name,
            edge: edge
        )
        return true
    }

    private func presentDockError(appName: String, reason: String) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t dock to \(appName)"
        alert.informativeText = reason
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// Detaches the panel from the other app.
    public func undockPanel() {
        docking.undock()
    }

    /// Collapse the full panel into the corner-friendly mini calendar.
    public func collapseToMiniCalendar() {
        close(.panel)
        miniCalendar.present(mode: .day)
    }

    public func toggleMiniCalendar() {
        miniCalendar.toggle()
    }

    public func showMiniCalendar(mode: MiniCalendarViewModel.Mode) {
        miniCalendar.present(mode: mode)
    }

    public func pinMiniCalendar(to corner: ScreenCorner?) {
        if !miniCalendar.isPresenting {
            miniCalendar.present()
        }
        miniCalendar.pin(to: corner)
    }

    /// Minimize the Today panel; the menu-bar icon restores it.
    public func minimizePanel() {
        guard let panel = windows[.panel] ?? nil else {
            show(.panel)
            return
        }
        panel.miniaturize(nil)
    }

    /// File → Capture Clipboard: the same loader as a drop, from ⌘V content.
    public func captureClipboard() {
        let objects = DroppedObjectLoader.objects(from: .general)
        guard !objects.isEmpty else {
            presentDropError()
            return
        }
        showCapture(dropped: objects)
    }

    /// Adds the dropped objects to an existing task (FR-04).
    private func attach(
        _ objects: [DroppedObject],
        to itemId: UUIDv7,
        origin: String = "drop"
    ) async {
        guard await environment.workItems.item(itemId) != nil else { return }
        let recognized = objects.map { environment.pipeline.recognize($0) }
        let importer = TaskAttachmentImporter(
            attachmentRepository: environment.attachments,
            materializer: environment.materializer
        )
        do {
            try await importer.add(recognized, from: objects, to: itemId, origin: origin)
            NotificationCenter.default.post(name: TodayFlowEvents.attachmentsChanged, object: nil)

            // A drop on a row attaches to that task instead of creating one;
            // say so, otherwise it looks like nothing happened.
            let taskTitle = await environment.workItems.item(itemId)?.title ?? "task"
            let message: String
            if objects.count == 1 {
                message = "Attached “\(recognized[0].displayName)” to “\(taskTitle)”."
            } else {
                message = "Attached \(objects.count) items to “\(taskTitle)”."
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                NotificationCenter.default.post(
                    name: TodayFlowEvents.captureSaved,
                    object: nil,
                    userInfo: ["message": message]
                )
            }
        } catch {
            presentAttachmentError(error)
        }
    }

    /// A drop whose provider vended nothing (a source app can offer an
    /// unsupported private type) should say so instead of failing silently.
    func presentDropError() {
        let alert = NSAlert()
        alert.messageText = "Couldn’t read that drop"
        alert.informativeText = "The app didn’t provide a file, link, image, or text this app can read. Try dragging it from Finder or copying and pasting it."
        alert.alertStyle = .informational
        alert.runModal()
    }

    private func presentAttachmentError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t add the attachment"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.runModal()
    }

    /// True while the quick-add panel is on screen.
    public var isCapturePresenting: Bool {
        capture.isPresenting
    }

    /// Shows the window for `kind`, creating it on first use. Re-showing an
    /// open window just brings it to the front.
    /// Runs `then` with a copy on this Mac, downloading a big synced file
    /// first. The task window shows a spinner while it downloads.
    private func withLocalFile(_ attachment: Attachment, then: @escaping @MainActor (Attachment) -> Void) {
        guard attachment.isOnServerOnly, let sync else {
            then(attachment)
            return
        }
        let id = attachment.id.description
        NotificationCenter.default.post(
            name: TodayFlowEvents.attachmentDownload, object: nil, userInfo: ["id": id, "downloading": true]
        )
        Task { @MainActor in
            let fetched = await sync.fetchFile(for: attachment)
            NotificationCenter.default.post(
                name: TodayFlowEvents.attachmentDownload, object: nil, userInfo: ["id": id, "downloading": false]
            )
            NotificationCenter.default.post(name: TodayFlowEvents.attachmentsChanged, object: nil)
            if let fetched {
                then(fetched)
            } else {
                let alert = NSAlert()
                alert.messageText = "Couldn’t download “\(attachment.displayName)”"
                alert.informativeText = sync.snapshot.isPaired
                    ? "The server doesn’t have this file yet, or it can’t be reached. The Mac that added it uploads it the next time it syncs."
                    : "This Mac isn’t paired with a server. Pair it in Settings ▸ Sync."
                alert.runModal()
            }
        }
    }

    /// Opens Settings on one tab ("Sync", "Obsidian"), reopening the window
    /// if it is already showing another tab.
    public func showSettings(tab: String) {
        if windows[.settings] != nil { close(.settings) }
        settingsTab = tab
        show(.settings)
        settingsTab = nil
    }

    public func show(_ kind: WindowKind) {
        // Keep the AVKit-backed tutorial on its own construction path. Adding
        // it to the shared content switch can make Swift instantiate player
        // metadata while building an unrelated window (for example Settings).
        if case .tutorial = kind {
            showTutorialWindow()
            return
        }
        if case .detail(let id) = kind {
            RecentTasks.record(id)
        }
        if let window = windows[kind] {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            if kind == .panel {
                docking.restoreIfNeeded(panel: window)
            }
            return
        }
        let window = makeWindow(for: kind)
        windows[kind] = window
        window.delegate = self
        place(window, for: kind)
        if case .detail(let id) = kind {
            taskWindows.didOpen(id, window: window)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        if kind == .panel {
            docking.restoreIfNeeded(panel: window)
        }
    }

    /// New windows open beside the main Today panel: to the right when there
    /// is room, otherwise to the left, and clamped on screen as a last resort.
    private func place(_ window: NSWindow, for kind: WindowKind) {
        switch kind {
        case .panel, .slimBar:
            let saved = UserDefaults.standard.string(forKey: Self.frameKey(kind)).map(NSRectFromString)
            let screens = NSScreen.screens.map(\.visibleFrame)
            let main = NSScreen.main?.visibleFrame ?? screens.first ?? window.frame
            window.setFrame(
                PanelPlacement.frame(
                    saved: saved, size: window.frame.size, screens: screens, main: main,
                    minimum: window.frameRect(forContentRect: NSRect(origin: .zero, size: window.contentMinSize)).size
                ),
                display: false
            )
            return
        default:
            break
        }

        // Windows open at the size they were last resized to (one size for
        // all task windows), then take their usual place beside the panel.
        if let name = Self.sizeName(kind) {
            WindowSizeMemory.restore(window, name: name)
        }

        let mainWindow = windows[.panel] ?? windows[.slimBar]
        let screen = mainWindow?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        guard let screen,
              let frame = WindowOpeningLayout.frame(
                  size: window.frame.size,
                  panel: mainWindow?.frame,
                  screen: screen
              )
        else {
            window.center()
            return
        }
        window.setFrame(frame, display: false)
    }

    /// Closes the window for `kind`. The reference is dropped defensively as
    /// well as via `windowWillClose`, so it is deterministic even when the
    /// window was never ordered front.
    public func close(_ kind: WindowKind) {
        windows[kind]?.close()
        windows[kind] = nil
    }

    public func closeAll() {
        for window in Array(windows.values) {
            window.close()
        }
        windows.removeAll()
    }

    public func isOpen(_ kind: WindowKind) -> Bool {
        windows[kind] != nil
    }

    public var openCount: Int {
        windows.count
    }

    public func window(for kind: WindowKind) -> NSWindow? {
        windows[kind]
    }

    // MARK: NSWindowDelegate

    /// The remembered-size name for a window, or nil for the panel and slim
    /// bar (they remember their whole frame).
    static func sizeName(_ kind: WindowKind) -> String? {
        switch kind {
        case .panel, .slimBar: nil
        case .detail: "detail"
        case .hierarchy: "hierarchy"
        case .calendar: "calendar"
        case .insights: "insights"
        case .upcoming: "upcoming"
        case .completed: "completed"
        case .allTasks: "allTasks"
        case .history: "history"
        case .log: "log"
        case .settings: "settings"
        case .contacts: "contacts"
        case .workflows: "workflows"
        case .tutorial: "tutorial"
        }
    }

    /// Where the panel or slim bar was last left; restored when it opens.
    private static func frameKey(_ kind: WindowKind) -> String {
        kind == .slimBar ? "todayflow.frame.slimBar" : "todayflow.frame.panel"
    }

    private func rememberFrame(of window: NSWindow) {
        for kind in [WindowKind.panel, .slimBar] where windows[kind] === window {
            UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: Self.frameKey(kind))
        }
    }

    public func windowDidMove(_ notification: Notification) {
        if let window = notification.object as? NSWindow { rememberFrame(of: window) }
    }

    public func windowDidResize(_ notification: Notification) {
        if let window = notification.object as? NSWindow { rememberFrame(of: window) }
    }

    /// The dictionary is the window's owner (`isReleasedWhenClosed` is false),
    /// so this just drops the reference when the user closes the window.
    public func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        rememberFrame(of: window)
        for (kind, open) in windows where open === window {
            if case .detail(let id) = kind {
                detailModels[id] = nil
                taskWindows.didClose(id)
            }
        }
        windows = windows.filter { $0.value !== window }
    }

    /// Closing a task window (red button or ⌘W) saves unsaved edits first.
    /// If the save fails, the user chooses to keep editing or discard.
    /// Text that was typed but never added (a note, a checklist step, a
    /// subtask) is asked about first: Save, Don't Save or Cancel.
    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let id = detailId(for: sender), let model = detailModels[id] else { return true }
        sender.makeFirstResponder(nil)
        guard model.hasPendingDrafts || model.hasUnsavedChanges else { return true }
        Task { @MainActor [weak self, weak sender] in
            guard let self, let sender else { return }
            if await self.saveBeforeClosing(model, window: sender, discardTitle: "Close Without Saving") {
                sender.close()
            }
        }
        return false
    }

    /// Saves every open task window. Returns `false` if any save failed and
    /// the user chose to stay, or the user cancelled (used before quitting).
    public func saveAllOpenTasks() async -> Bool {
        for (id, model) in detailModels {
            let window = windows[.detail(id)]
            window?.makeFirstResponder(nil)
            guard model.hasPendingDrafts || model.hasUnsavedChanges else { continue }
            guard let window else {
                await model.commitIncludingDrafts()
                continue
            }
            if model.hasPendingDrafts { window.makeKeyAndOrderFront(nil) }
            if !(await saveBeforeClosing(model, window: window, discardTitle: "Quit Anyway")) {
                return false
            }
        }
        return true
    }

    enum DraftChoice { case save, discard, keepEditing }

    /// Saves what a task window holds before it closes. Returns `true` when
    /// the window may close.
    private func saveBeforeClosing(
        _ model: DetailViewModel,
        window: NSWindow,
        discardTitle: String
    ) async -> Bool {
        if model.hasPendingDrafts {
            switch await askAboutDrafts(model, in: window) {
            case .keepEditing: return false
            case .discard: model.discardDrafts()
            case .save: break
            }
        }
        // Edits to the fields save on their own, as they always have.
        if await model.commitIncludingDrafts() { return true }
        window.makeKeyAndOrderFront(nil)
        return confirmDiscard(model.lastError, in: window, discardTitle: discardTitle)
    }

    /// "Save your changes?" as a sheet on the task window. Return saves, Esc
    /// goes back to the task.
    private func askAboutDrafts(_ model: DetailViewModel, in window: NSWindow) async -> DraftChoice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let title = model.edit.title.trimmingCharacters(in: .whitespacesAndNewlines)
        alert.messageText = title.isEmpty
            ? "Save your changes before closing?"
            : "Save your changes to “\(SmartTitle.fitted(title, limit: 60))” before closing?"
        alert.informativeText = "Not saved yet:\n"
            + model.pendingDraftSummary.map { "• \($0)" }.joined(separator: "\n")
            + "\n\nSave keeps it with everything else you changed."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let discard = alert.addButton(withTitle: "Don’t Save")
        discard.hasDestructiveAction = true
        discard.keyEquivalent = "d"
        discard.keyEquivalentModifierMask = .command
        switch await alert.beginSheetModal(for: window) {
        case .alertFirstButtonReturn: return .save
        case .alertThirdButtonReturn: return .discard
        default: return .keepEditing
        }
    }

    private func detailId(for window: NSWindow) -> UUIDv7? {
        for (kind, open) in windows where open === window {
            if case .detail(let id) = kind { return id }
        }
        return nil
    }

    private func registerDetail(_ model: DetailViewModel, id: UUIDv7) {
        detailModels[id] = model
        watchTitle(of: model, id: id)
        model.onSavedAndClosed = { [weak self] message in
            guard let self, let window = self.windows[.detail(id)] else { return }
            let frame = window.frame
            window.close()
            self.windows[.detail(id)] = nil
            SavedToast.show(centeredOn: frame, message: message)
        }
    }

    /// Retitles (and re-sorts) the task window when its task changes.
    private func watchTitle(of model: DetailViewModel, id: UUIDv7) {
        withObservationTracking {
            _ = model.item
        } onChange: { [weak self, weak model] in
            Task { @MainActor in
                guard let self, let model, self.detailModels[id] === model else { return }
                self.taskWindows.didChange(id)
                self.watchTitle(of: model, id: id)
            }
        }
    }

    /// Returns `true` when the user chooses to throw the unsaved edits away.
    private func confirmDiscard(
        _ error: String?,
        in window: NSWindow,
        discardTitle: String = "Close Without Saving"
    ) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Your changes weren't saved"
        alert.informativeText = (error ?? "The task couldn't be saved.")
            + "\n\nKeep editing to try again, or discard your changes."
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: discardTitle)
        return alert.runModal() == .alertSecondButtonReturn
    }

    // MARK: Window construction

    private func makeWindow(for kind: WindowKind) -> NSWindow {
        let window: NSWindow
        switch kind {
        case .panel, .slimBar:
            let style: PanelWindow.Style = kind == .panel ? .panel : .slimBar
            window = PanelWindow(contentRect: NSRect(origin: .zero, size: kind.size), style: style)
        default:
            window = NSWindow(
                contentRect: NSRect(origin: .zero, size: kind.size),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
        }
        window.title = kind.title
        // Standard windows are dragged by their title bars. Background
        // dragging makes an ordinary content click nudge the window; only the
        // borderless slim bar (and the capture/tray surfaces) keep it.
        window.isMovableByWindowBackground = kind == .slimBar
        if case .panel = kind {
            window.contentMinSize = DesignTokens.Window.panelMinimum
        }
        if case .slimBar = kind {
            window.contentMinSize = DesignTokens.Window.slimBar
            window.contentMaxSize = DesignTokens.Window.slimBar
        }
        if case .settings = kind {
            window.contentMinSize = DesignTokens.Window.settings
        }
        if case .contacts = kind {
            window.contentMinSize = DesignTokens.Window.contactsMinimum
        }
        if case .allTasks = kind {
            window.contentMinSize = NSSize(width: 560, height: 420)
        }
        if kind == .history || kind == .log {
            window.contentMinSize = NSSize(width: 480, height: 380)
        }
        if case .workflows = kind {
            window.contentMinSize = NSSize(width: 780, height: 540)
        }
        switch kind {
        case .detail: window.contentMinSize = DesignTokens.Window.detailMinimum
        case .hierarchy: window.contentMinSize = DesignTokens.Window.hierarchyMinimum
        case .calendar: window.contentMinSize = NSSize(width: 700, height: 540)
        case .upcoming, .completed: window.contentMinSize = DesignTokens.Window.listMinimum
        case .insights: window.contentMinSize = DesignTokens.Window.insightsMinimum
        default: break
        }
        if let name = Self.sizeName(kind) {
            WindowSizeMemory.track(window, name: name)
        }
        window.contentView = NSHostingView(rootView: content(for: kind))
        window.isReleasedWhenClosed = false
        applyDesktopBehavior(to: window)
        return window
    }

    private func showTutorialWindow() {
        if let window = windows[.tutorial] {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let window = makeTutorialWindow()
        windows[.tutorial] = window
        window.delegate = self
        place(window, for: .tutorial)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func makeTutorialWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: WindowKind.tutorial.size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = WindowKind.tutorial.title
        window.isMovableByWindowBackground = false
        window.contentMinSize = NSSize(width: 720, height: 480)
        window.contentView = NSHostingView(rootView: TutorialVideoView())
        window.isReleasedWhenClosed = false
        applyDesktopBehavior(to: window)
        return window
    }

    private func applyDesktopBehavior(to window: NSWindow) {
        if showOnAllDesktops {
            window.collectionBehavior.insert(.canJoinAllSpaces)
        } else {
            window.collectionBehavior.remove(.canJoinAllSpaces)
        }
    }

    /// The Today panel hosted with the shared model. The menu-bar popover uses
    /// the same instance, so tray windows and the panel stay in sync.
    public func makeTodayView() -> TodayView {
        TodayView(
            model: todayModel,
            onOpenTask: { [weak self] id in self?.show(.detail(id)) },
            onFocusTask: { [weak self] id in self?.presentFocus(id) },
            onNewTask: { [weak self] in self?.showCapture() },
            onDrop: { [weak self] providers, itemId in
                self?.handleDrop(providers, onto: itemId) ?? false
            },
            onOpenUpcoming: { [weak self] in self?.show(.upcoming) },
            onShowMiniCalendar: { [weak self] in self?.collapseToMiniCalendar() },
            onOpenTray: { [weak self] id in self?.openTray(id) },
            onOpenContacts: { [weak self] in self?.show(.contacts) },
            onOpenAllTasks: { [weak self] in self?.show(.allTasks) },
            onOpenLog: { [weak self] in self?.show(.log) },
            onPaste: { [weak self] isEditingText in
                self?.handlePanelPaste(isEditingText: isEditingText) ?? false
            },
            onOpenWorkflows: { [weak self] in self?.show(.workflows) },
            onOpenSettings: { [weak self] in self?.show(.settings) },
            dockedApp: docking.dockedTarget.map {
                AppDockState(
                    appName: $0.name,
                    edge: $0.edge.rawValue,
                    isDocked: true
                )
            },
            onDockToApp: { [weak self] bundleId, edgeRaw in
                self?.dockPanel(
                    to: bundleId,
                    edge: DockEdge(rawValue: edgeRaw) ?? .left
                ) ?? false
            },
            onUndockApp: { [weak self] in self?.undockPanel() },
            dockedAppProvider: { [weak self] in
                self?.docking.dockedTarget.map {
                    AppDockState(
                        appName: $0.name,
                        edge: $0.edge.rawValue,
                        isDocked: true
                    )
                }
            },
            windowActions: WindowMenuActions(
                toggleDocking: { [weak self] in
                    self?.docking.isEnabled.toggle()
                },
                toggleAllDesktops: { [weak self] in
                    self?.showOnAllDesktops.toggle()
                },
                toggleMiniCalendar: { [weak self] in
                    self?.toggleMiniCalendar()
                },
                showMiniDay: { [weak self] in
                    self?.showMiniCalendar(mode: .day)
                },
                showMiniWeek: { [weak self] in
                    self?.showMiniCalendar(mode: .week)
                },
                pinMiniCalendar: { [weak self] corner in
                    self?.pinMiniCalendar(to: corner)
                }
            ),
            syncBadges: syncBadges
        )
    }

    /// A save confirmation that explains where the task actually landed.
    /// After business hours the capture's due date is the next working day,
    /// which is not on Today's list.
    private func captureConfirmation(for item: WorkItem?) -> String {
        guard let item else { return "Task saved." }
        let now = Date.now
        let eob = environment.workCalendar.endOfBusiness(for: now)
        let isToday = item.startAt <= eob
            && environment.workCalendar.calendar.isDate(item.startAt, inSameDayAs: now)

        if isToday {
            return "Added “\(item.title)” to Today."
        }
        let day = item.endAt.formatted(
            .dateTime.weekday(.wide).month(.abbreviated).day()
        )
        return "Added “\(item.title)” for \(day) — find it in Upcoming."
    }

    /// Assigns the optional breakdown assistant once Settings/Keychain resolve.
    private func attachAssistant(to model: DetailViewModel) {
        guard let ai = environment.ai else { return }
        Task { @MainActor in
            model.assistant = await ai.assistant(for: AIFeatures.breakDown)
            model.corrector = await ai.assistant(for: AIFeatures.correctText)
        }
    }

    private func syncObsidianNow() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let error = await self.obsidian.syncNow() {
                self.presentObsidianError(error)
            }
        }
    }

    private func openObsidianSyncNote() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let error = await self.obsidian.openSyncNote() {
                self.presentObsidianError(error)
            }
        }
    }

    private func openObsidianNote(for item: WorkItem) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let error = await self.obsidian.openNote(for: item) {
                self.presentObsidianError(error)
            }
        }
    }

    private func presentObsidianError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Obsidian"
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        if message.contains("Set up Obsidian") {
            alert.addButton(withTitle: "Open Settings…")
            if alert.runModal() == .alertSecondButtonReturn {
                show(.settings)
            }
        } else {
            alert.runModal()
        }
    }

    @ViewBuilder
    private func content(for kind: WindowKind) -> some View {
        switch kind {
        case .panel:
            makeTodayView()
        case .hierarchy:
            HierarchyView(
                repository: environment.workItems,
                linkRepository: environment.links,
                calendar: environment.workCalendar,
                onOpenDetail: { [weak self] id in self?.show(.detail(id)) }
            )
        case .calendar:
            CalendarView(
                repository: environment.workItems,
                calendar: environment.workCalendar.calendar,
                onOpenDetail: { [weak self] id in self?.show(.detail(id)) }
            )
        case .insights:
            InsightsView(
                repository: environment.workItems,
                calendar: environment.workCalendar.calendar
            )
        case .upcoming:
            UpcomingView(
                repository: environment.workItems,
                calendar: environment.workCalendar,
                onOpenDetail: { [weak self] id in self?.show(.detail(id)) }
            )
        case .completed:
            CompletedHistoryView(
                repository: environment.workItems,
                onOpenDetail: { [weak self] id in self?.show(.detail(id)) }
            )
        case .allTasks:
            AllTasksView(
                model: AllTasksViewModel(
                    repository: environment.workItems,
                    attachmentRepository: environment.attachments,
                    actionRepository: environment.actions,
                    contactRepository: environment.contacts,
                    settingRepository: environment.settings,
                    calendar: environment.workCalendar.calendar,
                    onOpenDetail: { [weak self] id in self?.show(.detail(id)) }
                )
            )
        case .history:
            TaskHistoryView(
                model: TaskHistoryViewModel(
                    repository: environment.workItems,
                    calendar: environment.workCalendar.calendar,
                    onOpenDetail: { [weak self] id in self?.show(.detail(id)) }
                )
            )
        case .log:
            ActivityLogView(
                model: ActivityLogModel(
                    activities: environment.activities,
                    repository: environment.workItems,
                    calendar: environment.workCalendar.calendar,
                    onOpenTask: { [weak self] id in self?.show(.detail(id)) }
                )
            )
        case .settings:
            SettingsView(
                repository: environment.settings,
                keychain: environment.keychain,
                calendar: environment.workCalendar.calendar,
                modelCatalog: environment.ai,
                onOpenAISetup: onOpenAISetup,
                onWatchTutorial: { [weak self] in self?.show(.tutorial) },
                onObsidianSyncNow: { [weak self] in
                    self?.syncObsidianNow()
                },
                onObsidianOpenNote: { [weak self] in
                    self?.openObsidianSyncNote()
                },
                sync: sync,
                initialTab: settingsTab,
                onSaved: { [weak self] in
                    guard let self, let window = self.windows[.settings] else { return }
                    let frame = window.frame
                    self.close(.settings)
                    SavedToast.show(centeredOn: frame)
                }
            )
        case .workflows:
            WorkflowEditorView(
                today: todayModel,
                repository: environment.settings
            )
        case .tutorial:
            EmptyView()
        case .contacts:
            ContactsView(
                model: contactsModel,
                onPickImportFile: { [weak self] in
                    self?.contactsImporter.chooseImportFile()
                },
                onImportFile: { [weak self] url in
                    guard let self else { return [] }
                    return try self.contactsImporter.importFile(at: url)
                },
                onImportFromContacts: { [weak self] in
                    guard let self else { return [] }
                    return try self.contactsImporter.importFromContacts()
                },
                requestContactsAccess: { [weak self] in
                    await self?.contactsImporter.requestAccess() ?? false
                },
                onOpenTask: { [weak self] id in self?.show(.detail(id)) }
            )
        case .slimBar:
            if let summary {
                SlimBarView(
                    summary: summary,
                    onOpen: { [weak self] in self?.show(.panel) },
                    onDismiss: { [weak self] in self?.close(.slimBar) }
                )
            } else {
                EmptyView()
            }
        case .detail(let id):
            let model = DetailViewModel(
                itemId: id,
                repository: environment.workItems,
                linkRepository: environment.links,
                attachmentRepository: environment.attachments,
                contactRepository: environment.contacts,
                activityRepository: environment.activities,
                reminderRepository: environment.reminders,
                actionRepository: environment.actions,
                calendar: environment.workCalendar,
                onClosed: { [weak self] in self?.close(.detail(id)) }
            )
            let _ = attachAssistant(to: model)
            let _ = registerDetail(model, id: id)
            let actions = attachmentActions
            let local: @MainActor (Attachment, @escaping @MainActor (Attachment) -> Void) -> Void = { [weak self] attachment, then in
                self?.withLocalFile(attachment, then: then)
            }
            DetailView(
                model: model,
                onOpenAttachment: { local($0) { actions.open($0) } },
                onOpenAttachmentWith: { local($0) { actions.chooseApplication(for: $0) } },
                defaultApplicationName: { actions.defaultApplicationName(for: $0) },
                onQuickLookAttachment: { local($0) { actions.quickLook($0) } },
                onRevealAttachment: { local($0) { actions.reveal($0) } },
                onDropAttachment: { [weak self] providers in
                    self?.handleDrop(providers, onto: id) ?? false
                },
                onPasteAttachment: { [weak self] isEditingText in
                    self?.handlePaste(onto: id, isEditingText: isEditingText) ?? false
                },
                onOpenInObsidian: { [weak self] item in
                    self?.openObsidianNote(for: item)
                }
            )
            .environment(\.aiRewrite, rewriteAction(for: .detail(id)))
            .environment(\.groupRelated, groupRelatedAction(near: .detail(id)))
        }
    }
}
#endif
