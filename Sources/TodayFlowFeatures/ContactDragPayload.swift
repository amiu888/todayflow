import Foundation
import UniformTypeIdentifiers
import TodayFlowCore

/// The drag type for a contact row. It must also be listed under
/// `UTExportedTypeDeclarations` in `Resources/Info.plist`: without that
/// declaration a drag starts, but no drop target in the app accepts it.
public extension UTType {
    static let todayFlowContact = UTType(exportedAs: "com.todayflow.contact")
}

/// Internal drag payload for moving a contact between groups. The source group
/// is included so a drop from one group to another is a move, while a drag from
/// All Contacts is an add.
public struct ContactDragPayload: Sendable, Hashable {
    public let contactId: UUIDv7
    public let sourceGroupId: UUIDv7?

    public init(contactId: UUIDv7, sourceGroupId: UUIDv7?) {
        self.contactId = contactId
        self.sourceGroupId = sourceGroupId
    }

    private var encoded: String {
        sourceGroupId.map { "\(contactId.uuid.uuidString)|\($0.uuid.uuidString)" }
            ?? contactId.uuid.uuidString
    }

    /// The drag source. The payload is plain UTF-8 bytes, so it reads back
    /// the same after the trip through the drag pasteboard.
    @MainActor
    public func itemProvider() -> NSItemProvider {
        let value = encoded
        let provider = NSItemProvider()
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.todayFlowContact.identifier,
            visibility: .all
        ) { completion in
            completion(Data(value.utf8), nil)
            return nil
        }
        return provider
    }

    /// Reads a payload from anything a drop can hand back: the bytes written
    /// by `itemProvider()`, a temporary file holding them, a string, or the
    /// archived string older builds put on the pasteboard.
    public static func payload(from item: Any?) -> ContactDragPayload? {
        if let string = item as? String {
            return decode(string)
        }
        if let url = item as? URL, url.isFileURL {
            return payload(from: try? Data(contentsOf: url))
        }
        if let data = item as? Data {
            if let string = String(data: data, encoding: .utf8),
               let payload = decode(string)
            {
                return payload
            }
            if let string = try? NSKeyedUnarchiver.unarchivedObject(
                ofClass: NSString.self,
                from: data
            ) {
                return decode(string as String)
            }
        }
        return nil
    }

    public static func decode(_ value: String) -> ContactDragPayload? {
        let parts = value.split(separator: "|", maxSplits: 1).map(String.init)
        guard let first = parts.first, let uuid = UUID(uuidString: first) else {
            return nil
        }
        let source = parts.count > 1
            ? UUID(uuidString: parts[1]).map(UUIDv7.init)
            : nil
        return ContactDragPayload(contactId: UUIDv7(uuid), sourceGroupId: source)
    }

    @MainActor
    public static func loadAll(from providers: [NSItemProvider]) async -> [ContactDragPayload] {
        var payloads: [ContactDragPayload] = []
        for provider in providers {
            guard provider.hasItemConformingToTypeIdentifier(
                UTType.todayFlowContact.identifier
            ) else { continue }
            let type = UTType.todayFlowContact.identifier
            // Bytes first: after a real drag the system may hand `loadItem`
            // a temporary file instead of the value.
            var payload: ContactDragPayload? = await withCheckedContinuation { continuation in
                _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                    continuation.resume(returning: Self.payload(from: data))
                }
            }
            if payload == nil {
                payload = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: type, options: nil) { item, _ in
                        continuation.resume(returning: Self.payload(from: item))
                    }
                }
            }
            if let payload {
                payloads.append(payload)
            }
        }
        return payloads
    }
}
