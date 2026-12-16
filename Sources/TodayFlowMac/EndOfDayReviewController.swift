#if canImport(AppKit)
import AppKit
import SwiftUI
import TodayFlowCore
import TodayFlowFeatures

/// Hosts the end-of-day review in its own window (driver.md FR-43).
///
/// Presented automatically once per day when end of business passes with open
/// tasks, and on demand from the menu-bar menu. Each presentation builds a
/// fresh view model so the list reflects the current repository state.
@MainActor
public final class EndOfDayReviewController: NSObject, NSWindowDelegate {
    private let environment: AppEnvironment
    private var window: NSWindow?
    private var model: EndOfDayReviewViewModel?
    /// The Today panel (or slim bar) the new window should open beside.
    public var mainWindowProvider: (@MainActor () -> NSWindow?)?
    /// Opens a task's window when its row is clicked in the review.
    public var onOpenTask: (@MainActor (UUIDv7) -> Void)?

    public init(environment: AppEnvironment) {
        self.environment = environment
        super.init()
    }

    public var isPresenting: Bool {
        window?.isVisible ?? false
    }

    public func present() {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let model = EndOfDayReviewViewModel(
            repository: environment.workItems,
            linkRepository: environment.links,
            calendar: environment.workCalendar,
            onFinished: { [weak self] in self?.dismiss() }
        )
        model.onOpenTask = { [weak self] id in self?.onOpenTask?(id) }
        self.model = model
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "End of day"
        window.contentViewController = NSHostingController(
            rootView: EndOfDayReviewView(model: model)
        )
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = false
        window.delegate = self
        WindowSizeMemory.makeResizable(window, name: "endOfDay", minimum: NSSize(width: 400, height: 440))
        WindowPlacement.besideMainWindow(window, main: mainWindowProvider?())
        self.window = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    public func dismiss() {
        window?.close()
        window = nil
        model = nil
    }

    public func windowWillClose(_ notification: Notification) {
        window = nil
        model = nil
    }

    /// The review can sit open for hours. Coming back to it reads the list
    /// again, so a task finished in the Today list or on the iPhone since
    /// then is not offered again (its Done button used to fail).
    public func windowDidBecomeKey(_ notification: Notification) {
        guard let model else { return }
        Task { @MainActor in await model.refresh() }
    }
}
#endif
