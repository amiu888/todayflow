import Foundation
import GRDB
import TodayFlowCore

/// GRDB adapter for `SettingRepository` (driver.md §6 `setting` table).
///
/// Reads are non-throwing per the port contract (nil on failure); mutations
/// throw. Settings are local app preferences — unlike work items they never
/// touch the `change_outbox` (sync is a v2 concern, driver.md §11).
public final class GRDBSettingRepository: SettingRepository, Sendable {
    private let queue: DatabaseQueue

    public init(queue: DatabaseQueue) {
        self.queue = queue
    }

    // MARK: - Reads (non-throwing per the port contract: nil on failure)

    public func value(for key: String) async -> String? {
        let value = try? await queue.read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT * FROM setting WHERE key = ?",
                arguments: [key]
            ).map { SettingRecord(row: $0).valueJson }
        }
        return value ?? nil
    }

    // MARK: - Mutations (throwing per the port contract)

    public func set(_ valueJson: String, for key: String) async throws {
        try await queue.write { db in
            if key == SettingKeys.workTrays {
                let old = try String.fetchOne(
                    db, sql: "SELECT value_json FROM setting WHERE key = ?", arguments: [key]
                )
                try Self.logTrayMoves(db, from: Self.trayNames(old), to: Self.trayNames(valueJson))
            }
            try db.execute(
                sql: """
                    INSERT INTO setting (key, value_json) VALUES (?, ?)
                    ON CONFLICT(key) DO UPDATE SET value_json = excluded.value_json
                    """,
                arguments: [key, valueJson]
            )
        }
    }

    /// Task id → the tray it is in.
    private static func trayNames(_ json: String?) -> [UUIDv7: (tray: UUIDv7, name: String)] {
        guard let json,
              let trays = try? JSONDecoder().decode([WorkTray].self, from: Data(json.utf8))
        else { return [:] }
        var names: [UUIDv7: (tray: UUIDv7, name: String)] = [:]
        for tray in trays {
            for id in tray.itemIds { names[id] = (tray.id, tray.name) }
        }
        return names
    }

    /// The log's entries for tasks put in, moved between or taken out of trays.
    private static func logTrayMoves(
        _ db: Database,
        from old: [UUIDv7: (tray: UUIDv7, name: String)],
        to new: [UUIDv7: (tray: UUIDv7, name: String)]
    ) throws {
        for (id, place) in new where old[id]?.tray != place.tray {
            try ActivityLog.note(db, itemId: id.uuid.uuidString, "Moved to tray “\(place.name)”")
        }
        for (id, place) in old where new[id] == nil {
            try ActivityLog.note(db, itemId: id.uuid.uuidString, "Removed from tray “\(place.name)”")
        }
    }

    public func remove(_ key: String) async throws {
        try await queue.write { db in
            try db.execute(
                sql: "DELETE FROM setting WHERE key = ?",
                arguments: [key]
            )
        }
    }
}
