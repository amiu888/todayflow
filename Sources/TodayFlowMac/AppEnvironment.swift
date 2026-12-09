import Foundation
import GRDB
import TodayFlowCore
import TodayFlowPersistence
import TodayFlowRecognition

/// The app's composition root (driver.md §11 build order 6, line 215): every
/// dependency is injected through the constructor — no hidden singletons, and
/// tests swap in in-memory doubles.
@MainActor
public final class AppEnvironment {
    public let workItems: any WorkItemRepository
    public let links: any LinkRepository
    public let attachments: any AttachmentRepository
    public let contacts: any ContactRepository
    public let settings: any SettingRepository
    public let keychain: any KeychainStore
    /// Per-task custom reminders (FR-42).
    public let reminders: any ReminderRepository
    /// Checkable action list inside each task.
    public let actions: any ActionItemRepository
    /// Append-only audit trail (FR-20 activity log).
    public let activities: any ActivityRepository
    public let pipeline: RecognitionPipeline
    /// Copies transient drops into the app container and bookmarks files
    /// (driver.md §7 step 2); the capture sheet uses it on save.
    public let materializer: Materializer

    /// The user's working-hours model (driver.md line 49). Refreshed from the
    /// settings store by `loadSettings()`.
    public var workCalendar: WorkCalendar

    /// Optional AI clients (driver.md §8); `nil` in tests/previews.
    public let ai: AIEnvironment?
    /// The production database location/queue, used for daily backups.
    public let databaseURL: URL?
    public let databaseQueue: DatabaseQueue?

    public init(
        workItems: any WorkItemRepository,
        links: any LinkRepository,
        attachments: any AttachmentRepository,
        contacts: (any ContactRepository)? = nil,
        settings: any SettingRepository,
        keychain: any KeychainStore,
        reminders: (any ReminderRepository)? = nil,
        actions: (any ActionItemRepository)? = nil,
        activities: (any ActivityRepository)? = nil,
        pipeline: RecognitionPipeline,
        materializer: Materializer = Materializer(
            fileAccess: FileManagerFileAccess(),
            attachmentsDirectory: AppEnvironment.defaultAttachmentsDirectory()
        ),
        workCalendar: WorkCalendar = .standard,
        ai: AIEnvironment? = nil,
        databaseURL: URL? = nil,
        databaseQueue: DatabaseQueue? = nil
    ) {
        self.workItems = workItems
        self.links = links
        self.attachments = attachments
        self.contacts = contacts ?? InMemoryContactRepository()
        self.settings = settings
        self.keychain = keychain
        self.reminders = reminders ?? InMemoryReminderRepository()
        self.actions = actions ?? InMemoryActionItemRepository()
        self.activities = activities ?? InMemoryActivityRepository()
        self.pipeline = pipeline
        self.materializer = materializer
        self.workCalendar = workCalendar
        self.ai = ai
        self.databaseURL = databaseURL
        self.databaseQueue = databaseQueue
    }

    /// Production wiring: one SQLite file in Application Support
    /// (driver.md line 248: everything in one local SQLite database, GRDB, WAL).
    public static func makeProduction(databaseURL: URL? = nil) throws -> AppEnvironment {
        let environmentURL = ProcessInfo.processInfo.environment["TODAYFLOW_DB_PATH"]
            .map { URL(fileURLWithPath: $0) }
        let url = databaseURL ?? environmentURL ?? defaultDatabaseURL()
        let queue = try TodayFlowDatabase.make(at: url)
        let settings = GRDBSettingRepository(queue: queue)
        // A test copy sets TODAYFLOW_KEYCHAIN_SERVICE so it never reads or
        // replaces the real app's secrets (sync token, AI key).
        let keychain = SecurityKeychainStore(
            service: ProcessInfo.processInfo.environment["TODAYFLOW_KEYCHAIN_SERVICE"] ?? "TodayFlow"
        )
        return AppEnvironment(
            workItems: GRDBWorkItemRepository(queue: queue),
            links: GRDBLinkRepository(queue: queue),
            attachments: GRDBAttachmentRepository(queue: queue),
            contacts: GRDBContactRepository(queue: queue),
            settings: settings,
            keychain: keychain,
            reminders: GRDBReminderRepository(queue: queue),
            actions: GRDBActionItemRepository(queue: queue),
            activities: GRDBActivityRepository(queue: queue),
            pipeline: .standard,
            ai: AIEnvironment(settingsRepository: settings, keychain: keychain),
            databaseURL: url,
            databaseQueue: queue
        )
    }

    /// `~/Library/Application Support/TodayFlow/todayflow.sqlite`.
    public static func defaultDatabaseURL() -> URL {
        applicationSupportDirectory()
            .appendingPathComponent("todayflow.sqlite")
    }

    /// `~/Library/Application Support/TodayFlow/Attachments` — where copies of
    /// transient drops (.eml/.msg/.ics and pasted images) live.
    public static func defaultAttachmentsDirectory() -> URL {
        applicationSupportDirectory()
            .appendingPathComponent("Attachments", isDirectory: true)
    }

    private static func applicationSupportDirectory() -> URL {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("TodayFlow", isDirectory: true)
    }

    /// Makes one daily snapshot, keeping the last seven (driver.md NFR-09).
    /// Runs best-effort: a failed backup must never prevent the app starting.
    public func backupDatabaseIfNeeded(at date: Date = .now) async {
        guard let databaseQueue, let databaseURL else { return }
        let directory = databaseURL
            .deletingLastPathComponent()
            .appendingPathComponent("Backups", isDirectory: true)
        _ = try? await DatabaseBackup(directory: directory, keep: 7)
            .run(queue: databaseQueue, at: date)
    }

    /// Loads the stored business-hours settings (driver.md line 49). A missing
    /// or corrupt value keeps the current calendar, mirroring
    /// `SettingsViewModel.load()`.
    public func loadSettings() async {
        guard
            let raw = await settings.value(for: SettingKeys.workCalendar),
            let data = raw.data(using: .utf8),
            let stored = try? JSONDecoder().decode(WorkCalendarSettings.self, from: data)
        else { return }
        workCalendar = stored.calendar
    }
}
