#if canImport(AppKit)
import AppKit
import Foundation
import SwiftUI
import TodayFlowCore
import TodayFlowDesign
import TodayFlowFeatures

/// Owns the menu-bar item (driver.md FR-40, Phase 3 line 517): the progress
/// ring + remaining count, a transient popover hosting the full Today view,
/// and a right-click menu with the standard window commands.
@MainActor
public final class StatusItemController: NSObject {
    public private(set) var statusItem: NSStatusItem
    public private(set) var popover: NSPopover
    private let environment: AppEnvironment
    private let windowManager: WindowManager
    private let summary: TodaySummaryModel

    /// Presents the end-of-day review (FR-43); assigned by the app delegate.
    public var onEndOfDayReview: (() -> Void)?
    /// Presents the AI plan/ask sheets (driver.md §8).
    public var onPlanDay: (() -> Void)?
    public var onDailyReport: (() -> Void)?
    public var onAskAI: (() -> Void)?
    /// NFR-09 export commands.
    public var onExportJSON: (() -> Void)?
    public var onExportCSV: (() -> Void)?
    public var onExportExcel: (() -> Void)?

    public init(
        environment: AppEnvironment,
        windowManager: WindowManager,
        summary: TodaySummaryModel
    ) {
        self.environment = environment
        self.windowManager = windowManager
        self.summary = summary
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = NSPopover()
        super.init()
        configure()
    }

    private func configure() {
        guard let button = statusItem.button else { return }
        button.action = #selector(handleClick)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        popover.behavior = .transient
        popover.contentSize = DesignTokens.Window.menuBar
        popover.contentViewController = NSHostingController(
            rootView: windowManager.makeTodayView()
        )

        installDropTarget(on: button)
        apply(progress: summary.progress)
    }

    /// FR-01: the menu-bar icon accepts drops. The transparent overlay forwards
    /// clicks to this controller and turns drops into a capture sheet.
    private func installDropTarget(on button: NSStatusBarButton) {
        let dropView = StatusDropView()
        dropView.translatesAutoresizingMaskIntoConstraints = false
        dropView.canDrop = { DroppedObjectLoader.canRead($0) }
        dropView.onDrop = { [weak self] pasteboard in
            guard let self else { return false }
            let splitIntoTasks = NSEvent.modifierFlags.contains(.option)
            let types = (pasteboard.types ?? []).map(\.rawValue)
            // Outlook and Mail drag a message as a promised file that is only
            // written when asked; the pasteboard itself has no file or text.
            let promises = DroppedObjectLoader.filePromises(on: pasteboard)
            let fallback = DroppedObjectLoader.objects(from: pasteboard)
            DropDiagnostics.log(
                "menu-bar drop types=\(types) promises=\(promises.count) objects=\(fallback.count)"
            )
            if !promises.isEmpty {
                let sourceApp = DroppedObjectLoader.sourceAppHint(from: types)
                    ?? DroppedObjectLoader.externalSourceApp()
                Task { @MainActor [weak self] in
                    let received = await DroppedObjectLoader.receive(promises, sourceApp: sourceApp)
                    let objects = received.isEmpty ? fallback : received
                    DropDiagnostics.log("menu-bar drop: received=\(received.count) using=\(objects.count)")
                    guard let self else { return }
                    guard !objects.isEmpty else { return self.windowManager.presentDropError() }
                    self.windowManager.receiveDrop(objects, splitIntoTasks: splitIntoTasks)
                }
                return true
            }
            guard !fallback.isEmpty else { return false }
            self.windowManager.receiveDrop(fallback, splitIntoTasks: splitIntoTasks)
            return true
        }
        dropView.onClick = { [weak self] isRightClick in
            self?.handleStatusClick(isRightClick: isRightClick)
        }
        // File promises (Outlook, Mail) list only promise types on the drag.
        dropView.registerForDraggedTypes(
            DroppedObjectLoader.pasteboardTypes
                + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
        )
        button.addSubview(dropView)
        NSLayoutConstraint.activate([
            dropView.leadingAnchor.constraint(equalTo: button.leadingAnchor),
            dropView.trailingAnchor.constraint(equalTo: button.trailingAnchor),
            dropView.topAnchor.constraint(equalTo: button.topAnchor),
            dropView.bottomAnchor.constraint(equalTo: button.bottomAnchor),
        ])
    }

    /// FR-40: remaining count + mini progress ring.
    public func apply(progress: TodayQuery.Progress) {
        guard let button = statusItem.button else { return }
        button.image = StatusItemIcon.image(fraction: progress.fraction)
        button.title = progress.isCleared ? " ✓" : " \(progress.remaining)"
        let ring = ProgressRingModel(done: progress.done, total: progress.total)
        button.toolTip = "\(ring.doneLabel) · \(ring.remainingLabel)"
    }

    @objc private func handleClick() {
        handleStatusClick(isRightClick: NSApp.currentEvent?.type == .rightMouseUp)
    }

    /// Shared by the status button action and the drop overlay.
    func handleStatusClick(isRightClick: Bool) {
        if isRightClick {
            showMenu()
        } else {
            toggle()
        }
    }

    /// Left click: restore a minimized Today panel, otherwise open/close the
    /// compact popover. The menu-bar icon is the app's home.
    public func toggle() {
        if let panel = windowManager.window(for: .panel), panel.isMiniaturized {
            windowManager.show(.panel)
            return
        }
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func showMenu() {
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    /// The right-click menu: the standard window commands + quit.
    public var menu: NSMenu {
        let menu = NSMenu()
        menu.addItem(item("New Task…", #selector(newTask)))
        menu.addItem(.separator())
        menu.addItem(item("Open Today", #selector(openPanel)))
        menu.addItem(item("End-of-day review…", #selector(openEndOfDayReview)))
        menu.addItem(item("Daily report…", #selector(openDailyReport)))
        menu.addItem(.separator())
        menu.addItem(item("Plan my day…", #selector(openPlanDay)))
        menu.addItem(item("Ask about tasks…", #selector(openAskAI)))
        menu.addItem(.separator())
        menu.addItem(item("Mini Calendar", #selector(toggleMiniCalendar)))
        menu.addItem(item("Slim bar", #selector(toggleSlimBar)))
        menu.addItem(item("Calendar", #selector(openCalendar)))
        menu.addItem(item("Insights", #selector(openInsights)))
        menu.addItem(item("Upcoming", #selector(openUpcoming)))
        menu.addItem(item("Completed", #selector(openCompleted)))
        menu.addItem(item("All Tasks & Search", #selector(openAllTasks)))
        menu.addItem(item("Hierarchy", #selector(openHierarchy)))
        menu.addItem(item("Settings", #selector(openSettings)))
        menu.addItem(.separator())
        menu.addItem(item("Export JSON…", #selector(exportJSON)))
        menu.addItem(item("Export CSV…", #selector(exportCSV)))
        menu.addItem(item("Export Excel…", #selector(exportExcel)))
        menu.addItem(.separator())
        menu.addItem(item("Quit TodayFlow", #selector(quit)))
        return menu
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        menuItem.target = self
        return menuItem
    }

    @objc private func newTask() { windowManager.showCapture() }

    @objc private func openPanel() { windowManager.show(.panel) }

    @objc private func openEndOfDayReview() { onEndOfDayReview?() }

    @objc private func openPlanDay() { onPlanDay?() }
    @objc private func openDailyReport() { onDailyReport?() }

    @objc private func openAskAI() { onAskAI?() }

    @objc private func toggleSlimBar() {
        if windowManager.isOpen(.slimBar) {
            windowManager.close(.slimBar)
        } else {
            windowManager.show(.slimBar)
        }
    }

    @objc private func openCalendar() { windowManager.show(.calendar) }

    @objc private func toggleMiniCalendar() { windowManager.toggleMiniCalendar() }

    @objc private func openInsights() { windowManager.show(.insights) }

    @objc private func openUpcoming() { windowManager.show(.upcoming) }

    @objc private func openCompleted() { windowManager.show(.completed) }

    @objc private func openAllTasks() { windowManager.show(.allTasks) }

    @objc private func openHierarchy() { windowManager.show(.hierarchy) }

    @objc private func openSettings() { windowManager.show(.settings) }

    @objc private func exportJSON() { onExportJSON?() }

    @objc private func exportCSV() { onExportCSV?() }

    @objc private func exportExcel() { onExportExcel?() }

    @objc private func quit() { NSApp.terminate(nil) }
}
#endif
