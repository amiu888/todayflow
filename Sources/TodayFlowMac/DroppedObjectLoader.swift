#if canImport(AppKit)
import AppKit
import Foundation
import UniformTypeIdentifiers
import TodayFlowCore
import TodayFlowRecognition

/// Turns AppKit drop payloads (`NSItemProvider`, `NSPasteboard`) into the
/// recognition pipeline's `DroppedObject` (driver.md §7 steps 1–2, FR-01/FR-06).
///
/// Loading is async because a provider may vend its contents lazily (for
/// example after a cross-process drag). All work stays on the main actor: the
/// providers themselves are not `Sendable`, and the drop path is short enough
/// that hopping actors would only delay the 300 ms sheet budget (NFR-01).
@MainActor
public struct DroppedObjectLoader {
    /// The pasteboard UTI an `NSFilePromiseProvider` advertises.
    static let promisedFileType = "com.apple.pasteboard.promised-file-url"

    public init() {}

    /// Loads every provider in order. A provider that yields nothing is
    /// skipped rather than failing the whole drop.
    public func load(from providers: [NSItemProvider]) async -> [DroppedObject] {
        var objects: [DroppedObject] = []
        objects.reserveCapacity(providers.count)
        for provider in providers {
            if let object = await load(provider) {
                objects.append(object)
            }
        }
        return objects
    }

    /// Converts one provider, preferring files over URLs, URLs over text, and
    /// images over text. That keeps a file dragged from Finder a file (rather
    /// than its filename string) while still accepting a plain-text drag.
    public func load(_ provider: NSItemProvider) async -> DroppedObject? {
        let sourceApp = Self.sourceAppHint(
            from: provider.registeredTypeIdentifiers
        ) ?? Self.externalSourceApp()
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
           let url = await loadURL(provider, type: .fileURL),
           url.isFileURL
        {
            return Self.object(forFileURL: url, sourceApp: sourceApp)
        }

        // File promises (Outlook/Mail messages and calendar events) only exist
        // until the receiver copies them. Ask AppKit to materialize the
        // promised file now; `isFilePromise` tells the Materializer to keep a
        // copy in the app container.
        if provider.registeredTypeIdentifiers.contains(Self.promisedFileType),
           let url = await loadInPlaceFile(provider)
        {
            var object = Self.object(forFileURL: url, sourceApp: sourceApp)
            object.isFilePromise = true
            return object
        }

        // Outlook for Mac: a promised `.eml` (`com.apple.mail.email`) and
        // nothing else. Copy it out before the promise's temp file goes away.
        if let emailType = Self.emailType(in: provider.registeredTypeIdentifiers),
           let url = await loadEmailFile(provider, type: emailType)
        {
            var object = Self.object(forFileURL: url, sourceApp: sourceApp ?? "outlook")
            object.isFilePromise = true
            return object
        }

        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
           let url = await loadURL(provider, type: .url)
        {
            // Some providers only advertise public.url even for a file.
            if url.isFileURL { return Self.object(forFileURL: url, sourceApp: sourceApp) }
            var object = DroppedObject(url: url, sourceApp: sourceApp, uti: .url)
            // Mail/Outlook deep links and Jira cards carry readable text on
            // the same pasteboard item; keep it for the summary/title.
            if Self.isMailScheme(url) || JiraIssueReference(url: url) != nil {
                if let (text, _) = await loadText(provider), !text.isEmpty {
                    object.text = String(text.prefix(20_000))
                } else if JiraIssueReference(url: url) != nil,
                          let (text, _) = await loadRichText(provider),
                          !text.isEmpty
                {
                    object.text = String(text.prefix(20_000))
                }
            }
            // SharePoint links: the browser's link text names the folder or
            // file when the link itself doesn't (`/:f:/s/Site/Eh…`).
            if SharePointReference(url: url) != nil {
                if let name = await loadString(provider, type: Self.urlNameType) {
                    object.text = String(name.prefix(1_000))
                } else if let (text, _) = await loadText(provider), text != url.absoluteString {
                    object.text = String(text.prefix(1_000))
                }
            }
            return object
        }

        // vCard data from Contacts/Outlook (some apps do not use a file URL).
        let vcardType = UTType(importedAs: "public.vcard")
        if provider.hasItemConformingToTypeIdentifier(vcardType.identifier) {
            if let data = await loadData(provider, type: vcardType),
               let text = String(data: data, encoding: .utf8),
               !text.isEmpty
            {
                return DroppedObject(text: text, sourceApp: sourceApp, uti: vcardType)
            }
            let text: String? = await withCheckedContinuation { continuation in
                provider.loadItem(
                    forTypeIdentifier: vcardType.identifier,
                    options: nil
                ) { item, _ in
                    if let string = item as? String {
                        continuation.resume(returning: string)
                    } else if let string = item as? NSString {
                        continuation.resume(returning: string as String)
                    } else if let data = item as? Data {
                        continuation.resume(returning: String(data: data, encoding: .utf8))
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
            if let text, !text.isEmpty {
                return DroppedObject(text: text, sourceApp: sourceApp, uti: vcardType)
            }
        }

        // Ask for concrete image types first: a provider may list `public.png`
        // or `public.tiff` but refuse to vend data through the `public.image`
        // supertype. Safari/Preview screenshots commonly take this path.
        for type in [UTType.png, .tiff, .jpeg, .heic, .image] {
            guard provider.hasItemConformingToTypeIdentifier(type.identifier),
                  let data = await loadData(provider, type: type)
            else { continue }
            return DroppedObject(imageData: data, sourceApp: sourceApp, uti: type)
        }

        // Jira board/backlog cards: the issue lives in the page's private
        // drag data, often with no URL or text at all.
        if let object = await loadWebCustomData(provider, sourceApp: sourceApp) {
            return object
        }

        // Jira's browser drag sometimes exposes only plain text or HTML.
        // Recover the issue URL so the Jira recognizer can title it.
        let plain = await loadText(provider)
        if let (text, _) = plain,
           let jiraURL = JiraIssueReference.firstURL(in: text)
        {
            return DroppedObject(
                url: jiraURL,
                text: String(text.prefix(20_000)),
                sourceApp: sourceApp,
                uti: .url
            )
        }
        // Only a short drag (a link and its name); longer text stays text.
        if let (text, _) = plain, text.count <= 500,
           let sharePointURL = SharePointReference.firstURL(in: text)
        {
            return DroppedObject(
                url: sharePointURL,
                text: String(text.prefix(1_000)),
                sourceApp: sourceApp,
                uti: .url
            )
        }

        // Teams and other rich clients may only put HTML/RTF on the
        // pasteboard. Prefer rich text when the source app is Teams; plain
        // text is cleaner for every other source.
        if let sourceApp, sourceApp.localizedCaseInsensitiveContains("teams"),
           let (text, type) = await loadRichText(provider)
        {
            return DroppedObject(text: text, sourceApp: sourceApp, uti: type)
        }
        if let (text, type) = plain {
            return DroppedObject(text: text, sourceApp: sourceApp, uti: type)
        }
        if let (text, type) = await loadRichText(provider) {
            if let jiraURL = JiraIssueReference.firstURL(in: text) {
                return DroppedObject(
                    url: jiraURL,
                    text: String(text.prefix(20_000)),
                    sourceApp: sourceApp,
                    uti: .url
                )
            }
            return DroppedObject(text: text, sourceApp: sourceApp, uti: type)
        }

        return nil
    }

    /// A Jira issue from Chrome/Safari custom drag data, or nil.
    private func loadWebCustomData(
        _ provider: NSItemProvider,
        sourceApp: String?
    ) async -> DroppedObject? {
        for identifier in WebCustomData.pasteboardTypes
        where provider.registeredTypeIdentifiers.contains(identifier) {
            guard let data = await loadData(provider, type: UTType(importedAs: identifier)) else {
                continue
            }
            if let object = Self.jiraObject(fromWebCustomData: data, sourceApp: sourceApp) {
                return object
            }
            DropDiagnostics.log("drop: \(identifier) \(data.count) bytes, no Jira issue found")
        }
        return nil
    }

    /// Turns custom drag data into a Jira URL object whose text starts with
    /// the card summary, so the recognizer titles the task.
    nonisolated static func jiraObject(
        fromWebCustomData data: Data,
        sourceApp: String?
    ) -> DroppedObject? {
        guard let url = WebCustomData.jiraIssueURL(from: data) else { return nil }
        let text = WebCustomData.cardSummary(from: data)
        return DroppedObject(url: url, text: text, sourceApp: sourceApp, uti: .url)
    }

    /// HTML/RTF from a provider, converted to readable plain text.
    private func loadRichText(_ provider: NSItemProvider) async -> (String, UTType)? {
        for type in [UTType.html, .rtf] {
            guard provider.hasItemConformingToTypeIdentifier(type.identifier) else {
                continue
            }
            if let data = await loadData(provider, type: type),
               let text = Self.plainText(from: data, type: type)
            {
                return (text, type)
            }
            let object: String? = await withCheckedContinuation { continuation in
                provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
                    if let string = item as? String {
                        continuation.resume(returning: string)
                    } else if let string = item as? NSString {
                        continuation.resume(returning: string as String)
                    } else if let attributed = item as? NSAttributedString {
                        continuation.resume(returning: attributed.string)
                    } else if let data = item as? Data {
                        continuation.resume(returning: Self.plainText(from: data, type: type))
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
            if let object, !object.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (object, type)
            }
        }
        return nil
    }

    /// Converts an HTML or RTF payload to plain text without WebKit.
    nonisolated static func plainText(from data: Data, type: UTType) -> String? {
        var text: String?
        if type.conforms(to: .rtf) {
            text = NSAttributedString(rtf: data, documentAttributes: nil)?.string
        } else if type.conforms(to: .html) {
            if let attributed = try? NSAttributedString(
                data: data,
                options: [
                    .documentType: NSAttributedString.DocumentType.html,
                    .characterEncoding: String.Encoding.utf8.rawValue,
                ],
                documentAttributes: nil
            ) {
                text = attributed.string
            } else if let html = String(data: data, encoding: .utf8) {
                text = html.replacingOccurrences(
                    of: "<[^>]+>",
                    with: " ",
                    options: .regularExpression
                )
            }
        }
        guard let text else { return nil }
        let cleaned = text
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Text providers may vend a `String`/`NSString` object rather than a data
    /// representation (this is what `NSItemProvider(object: NSString)` does),
    /// so try the object first and fall back to the data representation.
    /// `public.url-name`: the link text browsers put next to a dragged link.
    nonisolated static let urlNameType = "public.url-name"

    private func loadString(_ provider: NSItemProvider, type: String) async -> String? {
        guard provider.registeredTypeIdentifiers.contains(type) else { return nil }
        let text: String? = await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type, options: nil) { item, _ in
                if let string = item as? String {
                    continuation.resume(returning: string)
                } else if let data = item as? Data {
                    continuation.resume(returning: String(data: data, encoding: .utf8))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private func loadText(_ provider: NSItemProvider) async -> (String, UTType)? {
        for type in [UTType.utf8PlainText, .plainText, .text] {
            guard provider.hasItemConformingToTypeIdentifier(type.identifier) else { continue }

            let object: String? = await withCheckedContinuation { continuation in
                provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
                    if let string = item as? String {
                        continuation.resume(returning: string)
                    } else if let string = item as? NSString {
                        continuation.resume(returning: string as String)
                    } else if let data = item as? Data {
                        continuation.resume(returning: String(data: data, encoding: .utf8))
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
            if let object {
                if !object.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return (object, type)
                }
                continue
            }

            if let data = await loadData(provider, type: type),
               let text = String(data: data, encoding: .utf8),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return (text, type)
            }
        }
        return nil
    }

    // MARK: - Provider loading

    /// Asks for the object first (file URLs and URLs are vended as `URL`), then
    /// falls back to the provider's data representation.
    private func loadURL(_ provider: NSItemProvider, type: UTType) async -> URL? {
        let objectURL: URL? = await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
                // Providers vend file URLs as NSURL, URL, String, or Data
                // depending on the source app and OS version. A Finder drag
                // in particular is not guaranteed to hand back a Swift URL.
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let url = item as? NSURL {
                    continuation.resume(returning: url as URL)
                } else if let string = item as? String {
                    continuation.resume(returning: URL(string: string))
                } else if let data = item as? Data {
                    continuation.resume(returning: Self.url(from: data))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
        if let objectURL { return objectURL }

        guard let data = await loadData(provider, type: type) else { return nil }
        return Self.url(from: data)
    }

    private func loadData(_ provider: NSItemProvider, type: UTType) async -> Data? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }

    /// Materializes a promised file (or an in-place file representation) and
    /// returns its temporary URL. Tries each registered type because promise
    /// providers list the concrete type before the generic promise type.
    private func loadInPlaceFile(_ provider: NSItemProvider, types: [String]? = nil) async -> URL? {
        for type in types ?? provider.registeredTypeIdentifiers {
            let url: URL? = await withCheckedContinuation { continuation in
                provider.loadInPlaceFileRepresentation(forTypeIdentifier: type) { url, _, _ in
                    continuation.resume(returning: url)
                }
            }
            if let url { return url }
        }
        return nil
    }

    /// The email-message type a provider offers (`com.apple.mail.email`,
    /// `public.email-message` or one conforming to it), if any.
    nonisolated static func emailType(in identifiers: [String]) -> String? {
        identifiers.first { id in
            id == "com.apple.mail.email"
                || UTType(id)?.conforms(to: .emailMessage) == true
        }
    }

    private func loadEmailFile(_ provider: NSItemProvider, type: String) async -> URL? {
        // Copy first: the provider deletes its file as soon as the load ends.
        if let url = await loadFileCopy(provider, type: type) { return url }
        return await loadInPlaceFile(provider, types: [type])
    }

    /// Copies a file representation to a temporary folder of our own; the
    /// provider deletes its file when the load finishes.
    private func loadFileCopy(_ provider: NSItemProvider, type: String) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                guard let url else { return continuation.resume(returning: nil) }
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("TodayFlowDrop-\(UUID().uuidString)", isDirectory: true)
                var name = url.lastPathComponent
                if url.pathExtension.isEmpty { name += ".eml" }
                let copy = folder.appendingPathComponent(name)
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: url, to: copy)
                    continuation.resume(returning: copy)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// A source hint encoded in custom pasteboard types. Teams, Outlook, and
    /// Mail may be the frontmost app only until the drop lands, so the custom
    /// type is a more reliable attribution.
    nonisolated static func sourceAppHint(from identifiers: [String]) -> String? {
        let joined = identifiers.joined(separator: " ").lowercased()
        if joined.contains("teams") { return "teams" }
        if joined.contains("outlook") { return "outlook" }
        if joined.contains("contacts") || joined.contains("addressbook") {
            return "contacts"
        }
        if joined.contains("mail") { return "com.apple.mail" }
        return nil
    }

    /// The app the user dragged from. Returns nil when TodayFlow itself is
    /// frontmost (for example ⌘V paste), so the log never claims TodayFlow
    /// supplied its own clipboard content.
    static func externalSourceApp() -> String? {
        guard let identifier = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              identifier != Bundle.main.bundleIdentifier
        else { return nil }
        return identifier
    }

    /// Mail's message links and Outlook's deep links.
    nonisolated static func isMailScheme(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "message" || scheme == "ms-outlook"
    }

    /// `public.file-url` / `public.url` data is normally the UTF-8 URL string,
    /// but older providers may hand back an archived `URL`. Accept both.
    nonisolated static func url(from data: Data) -> URL? {
        if let text = String(data: data, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: trimmed) { return url }
        }
        return URL(dataRepresentation: data, relativeTo: nil)
    }

    // MARK: - File metadata

    /// Builds a `DroppedObject` with the resource metadata recognizers use
    /// (folder flag, UTI, size, modification date) and in-memory bytes for the
    /// small transient formats that may disappear after the drop.
    public static func object(
        forFileURL url: URL,
        sourceApp: String? = nil
    ) -> DroppedObject {
        let values = try? url.resourceValues(forKeys: [
            .isDirectoryKey,
            .contentTypeKey,
            .fileSizeKey,
            .contentModificationDateKey,
        ])
        let ext = url.pathExtension.lowercased()
        // Mail/Outlook/Calendar promise files are copied into the container on
        // save; recognizers parse their bytes, so load them now.
        let fileData = ["eml", "msg", "ics", "vcf", "vcard"].contains(ext)
            ? try? Data(contentsOf: url)
            : nil

        return DroppedObject(
            fileURL: url,
            isDirectory: values?.isDirectory,
            fileData: fileData,
            sourceApp: sourceApp,
            uti: values?.contentType ?? UTType(filenameExtension: ext),
            fileSize: values?.fileSize.map { Int64($0) },
            modificationDate: values?.contentModificationDate
        )
    }

    // MARK: - Pasteboard (⌘V and the menu-bar icon)

    /// The pasteboard types the app accepts. `NSPasteboard.PasteboardType` is
    /// string-backed, so this list can be registered with a view directly.
    /// Image flavors a clipboard item can carry. Screenshot tools differ:
    /// macOS puts PNG, others only JPEG (plus legacy TIFF flavors).
    public static let imagePasteboardTypes: [NSPasteboard.PasteboardType] = [
        .png, .tiff,
        NSPasteboard.PasteboardType(UTType.jpeg.identifier),
        NSPasteboard.PasteboardType(UTType.heic.identifier),
        NSPasteboard.PasteboardType(UTType.gif.identifier),
    ]

    /// The item's image as PNG bytes (pasted images are stored as `.png`).
    static func pngImageData(from item: NSPasteboardItem) -> Data? {
        if let png = item.data(forType: .png) { return png }
        for type in imagePasteboardTypes.dropFirst() {
            guard let data = item.data(forType: type) else { continue }
            if let rep = NSBitmapImageRep(data: data)
                ?? NSImage(data: data)?.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)),
               let png = rep.representation(using: .png, properties: [:])
            {
                return png
            }
            return data
        }
        return nil
    }

    public static let pasteboardTypes: [NSPasteboard.PasteboardType] = [
        .fileURL, .URL, .string, .html, .rtf,
        NSPasteboard.PasteboardType("com.apple.mail.email"),
        NSPasteboard.PasteboardType(UTType.emailMessage.identifier),
        NSPasteboard.PasteboardType(UTType(importedAs: "public.vcard").identifier),
    ] + imagePasteboardTypes
        + WebCustomData.pasteboardTypes.map { NSPasteboard.PasteboardType($0) }

    /// The file promises on a drag pasteboard (Outlook and Mail messages,
    /// calendar events). Empty when the drag carries real files.
    public static func filePromises(on pasteboard: NSPasteboard) -> [NSFilePromiseReceiver] {
        guard pasteboard.availableType(from: [.fileURL]) == nil else { return [] }
        return pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
    }

    /// Asks the source app to write each promised file into a folder of our
    /// own and returns them as objects. Gives up on a promise after `timeout`.
    public static func receive(
        _ promises: [NSFilePromiseReceiver],
        sourceApp: String?,
        timeout: TimeInterval = 30
    ) async -> [DroppedObject] {
        var objects: [DroppedObject] = []
        for promise in promises {
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("TodayFlowDrop-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let expected = max(1, promise.fileNames.count)
            let urls: [URL] = await withCheckedContinuation { continuation in
                let collector = PromiseCollector(expected: expected, continuation: continuation)
                promise.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: .main) { url, error in
                    if let error { DropDiagnostics.log("drop: promise failed \(error.localizedDescription)") }
                    collector.add(error == nil ? url : nil)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { collector.finish() }
            }
            for url in urls {
                var object = Self.object(forFileURL: url, sourceApp: sourceApp)
                object.isFilePromise = true
                objects.append(object)
            }
        }
        return objects
    }

    /// Collects the files of one promise; resumes once, when all arrived or on timeout.
    private final class PromiseCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        private var remaining: Int
        private var continuation: CheckedContinuation<[URL], Never>?

        init(expected: Int, continuation: CheckedContinuation<[URL], Never>) {
            remaining = expected
            self.continuation = continuation
        }

        func add(_ url: URL?) {
            lock.lock()
            if let url { urls.append(url) }
            remaining -= 1
            let done = remaining <= 0
            lock.unlock()
            if done { finish() }
        }

        func finish() {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            let urls = self.urls
            lock.unlock()
            continuation?.resume(returning: urls)
        }
    }

    /// True when a drag contains something the app can turn into an object.
    public static func canRead(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.types?.contains(where: pasteboardTypes.contains) == true
            || !filePromises(on: pasteboard).isEmpty
            || !objects(from: pasteboard).isEmpty
    }

    /// Reads the live drag pasteboard. During a drop this still contains the
    /// file URLs even when the `NSItemProvider` refuses to vend them, which is
    /// the safest fallback for Finder/Outlook/Teams drags.
    public static func objectsFromDragPasteboard() -> [DroppedObject] {
        objects(from: NSPasteboard(name: .drag))
    }

    /// What ⌘V should do with the clipboard while a task window is open.
    public enum PasteRoute: Equatable, Sendable {
        /// Attach the clipboard's objects to the task.
        case attach
        /// Leave the key alone: the focused text field pastes text as usual.
        case passThrough
    }

    /// Decides whether ⌘V attaches the clipboard or types into a text field.
    ///
    /// Copied files and bare images (screenshots, "Copy Image") always attach.
    /// While the user is typing, anything that carries text stays a text paste,
    /// including spreadsheet cells, which also put a picture on the clipboard.
    public static func pasteRoute(
        types: [NSPasteboard.PasteboardType],
        isEditingText: Bool
    ) -> PasteRoute {
        let hasFile = types.contains(.fileURL)
        let hasImage = types.contains(where: imagePasteboardTypes.contains)
        let hasText = types.contains(.string)
        if hasFile { return .attach }
        if isEditingText {
            return hasImage && !hasText ? .attach : .passThrough
        }
        let attachable = types.contains(where: pasteboardTypes.contains)
        return attachable ? .attach : .passThrough
    }

    /// The clipboard's objects for a paste into a task. Image bytes win over a
    /// link on the same item, so "Copy Image" in a browser attaches the picture.
    public static func objectsFromClipboard(
        _ pasteboard: NSPasteboard = .general
    ) -> [DroppedObject] {
        objects(from: pasteboard, preferImages: true).map { object in
            // The clipboard does not say which app copied; the frontmost-app
            // guess used for drags would name TodayFlow itself here.
            var object = object
            if object.sourceApp == Bundle.main.bundleIdentifier {
                object.sourceApp = nil
            }
            return object
        }
    }

    /// Converts every pasteboard item, preserving the order the user selected
    /// or dragged. Files win over images and text within one item.
    public static func objects(
        from pasteboard: NSPasteboard,
        preferImages: Bool = false
    ) -> [DroppedObject] {
        guard let items = pasteboard.pasteboardItems else { return [] }
        let sourceApp = sourceAppHint(
            from: (pasteboard.types ?? []).map(\.rawValue)
        ) ?? externalSourceApp()
        return items.compactMap { item in
            if let string = item.string(forType: .fileURL),
               let url = URL(string: string),
               url.isFileURL
            {
                return object(forFileURL: url, sourceApp: sourceApp)
            }
            if preferImages, let data = pngImageData(from: item) {
                return DroppedObject(imageData: data, sourceApp: sourceApp, uti: .image)
            }
            if let string = item.string(forType: .URL),
               let url = URL(string: string)
            {
                var object = DroppedObject(url: url, sourceApp: sourceApp, uti: .url)
                let text = item.string(forType: .string)
                if (Self.isMailScheme(url) || JiraIssueReference(url: url) != nil),
                   let text,
                   !text.isEmpty,
                   text != string
                {
                    object.text = String(text.prefix(20_000))
                }
                if SharePointReference(url: url) != nil {
                    let name = item.string(forType: NSPasteboard.PasteboardType(urlNameType))
                        ?? text.flatMap { $0 == string ? nil : $0 }
                    object.text = name.map { String($0.prefix(1_000)) }
                }
                return object
            }
            if let data = pngImageData(from: item) {
                return DroppedObject(imageData: data, sourceApp: sourceApp, uti: .image)
            }
            let vcardPasteboardType = NSPasteboard.PasteboardType(
                UTType(importedAs: "public.vcard").identifier
            )
            if let data = item.data(forType: vcardPasteboardType),
               let text = String(data: data, encoding: .utf8),
               !text.isEmpty
            {
                return DroppedObject(
                    text: text,
                    sourceApp: sourceApp,
                    uti: UTType(importedAs: "public.vcard")
                )
            }

            for identifier in WebCustomData.pasteboardTypes {
                if let data = item.data(forType: NSPasteboard.PasteboardType(identifier)),
                   let object = jiraObject(fromWebCustomData: data, sourceApp: sourceApp)
                {
                    return object
                }
            }

            // Rich text (Teams chat cards, Outlook/Mail messages) before the
            // generic plain-text fallback.
            for type in [UTType.html, .rtf] {
                if let data = item.data(
                    forType: NSPasteboard.PasteboardType(type.identifier)
                ), let text = plainText(from: data, type: type) {
                    if let jiraURL = JiraIssueReference.firstURL(in: text) {
                        return DroppedObject(
                            url: jiraURL,
                            text: String(text.prefix(20_000)),
                            sourceApp: sourceApp,
                            uti: .url
                        )
                    }
                    return DroppedObject(text: text, sourceApp: sourceApp, uti: type)
                }
            }
            if let text = item.string(forType: .string) {
                if let jiraURL = JiraIssueReference.firstURL(in: text) {
                    return DroppedObject(
                        url: jiraURL,
                        text: String(text.prefix(20_000)),
                        sourceApp: sourceApp,
                        uti: .url
                    )
                }
                if text.count <= 500, let sharePointURL = SharePointReference.firstURL(in: text) {
                    return DroppedObject(
                        url: sharePointURL,
                        text: String(text.prefix(1_000)),
                        sourceApp: sourceApp,
                        uti: .url
                    )
                }
                return DroppedObject(text: text, sourceApp: sourceApp, uti: .plainText)
            }
            return nil
        }
    }
}
#endif
