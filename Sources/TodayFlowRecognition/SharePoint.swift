import Foundation
import TodayFlowCore

/// A SharePoint or OneDrive for work link dragged from the browser: a folder,
/// a file, a site or a page. The name is read from the link itself, because
/// fetching the page only returns Microsoft's sign-in page.
public struct SharePointReference: Sendable, Hashable {
    public enum Kind: String, Sendable { case folder, file, site, page, list }

    public let kind: Kind
    /// The folder or file name, or nil when the link doesn't say (a short
    /// sharing link such as `/:f:/s/Site/Eh…`).
    public let name: String?
    /// The site name, or "OneDrive" for a personal OneDrive.
    public let site: String?
    public let url: URL

    public init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host()?.lowercased(), Self.isSharePointHost(host)
        else { return nil }
        self.url = url
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = components?.queryItems ?? []
        func value(_ name: String) -> String? {
            query.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
                .flatMap { $0.isEmpty ? nil : $0 }
        }
        var parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }

        // Sharing links: /:f:/s/Site/<token>, /:w:/r/sites/Site/Docs/Memo.docx
        var sharedKind: Kind?
        if let first = parts.first, first.count == 3, first.hasPrefix(":"), first.hasSuffix(":") {
            sharedKind = first == ":f:" ? .folder : .file
            parts.removeFirst()
            let mode = parts.first
            if !parts.isEmpty { parts.removeFirst() }
            if mode == "s" || mode == "t" {
                // /s/Site/<token>: the token says nothing readable.
                self.kind = sharedKind ?? .file
                self.site = parts.first
                self.name = nil
                return
            }
            if mode == "g", parts.first == "personal" {
                self.kind = sharedKind ?? .file
                self.site = "OneDrive"
                self.name = nil
                return
            }
            // `r` (and anything else) carries the real path.
        }

        let site: String? = {
            if host.contains("-my.sharepoint.") || parts.first == "personal" || parts.first == "my" {
                return "OneDrive"
            }
            if let index = parts.firstIndex(where: { $0 == "sites" || $0 == "teams" }),
               index + 1 < parts.count
            {
                return parts[index + 1]
            }
            return nil
        }()
        self.site = site

        // Office for the web: _layouts/15/Doc.aspx?file=Forecast.xlsx
        if let file = value("file") {
            self.kind = .file
            self.name = file
            return
        }
        // A library or OneDrive view with the folder in `id`.
        if let id = value("id") {
            let name = id.split(separator: "/").last.map(String.init)
            // A file preview in a library view also names its `parent` folder.
            self.kind = value("parent") != nil ? .file : .folder
            self.name = name
            return
        }
        // …/Shared Documents/Forms/AllItems.aspx without an id: the library.
        if let forms = parts.firstIndex(of: "Forms"), forms > 0 {
            self.kind = .folder
            self.name = parts[forms - 1]
            return
        }
        if let lists = parts.firstIndex(of: "Lists"), lists + 1 < parts.count {
            self.kind = .list
            self.name = parts[lists + 1]
            return
        }
        if let last = parts.last, last.lowercased().hasSuffix(".aspx") {
            self.kind = .page
            self.name = String(last.dropLast(5))
            return
        }
        let siteIndex = parts.firstIndex { $0 == "sites" || $0 == "teams" }
        if let siteIndex, parts.count <= siteIndex + 2 {
            self.kind = sharedKind ?? .site
            self.name = site
            return
        }
        guard let last = parts.last, last != "_layouts" else {
            self.kind = sharedKind ?? .site
            self.name = site
            return
        }
        self.kind = sharedKind ?? (Self.hasExtension(last) ? .file : .folder)
        self.name = last
    }

    static func isSharePointHost(_ host: String) -> Bool {
        ["sharepoint.com", "sharepoint.us", "sharepoint-mil.us", "sharepoint.de"].contains {
            host == $0 || host.hasSuffix("." + $0)
        }
    }

    private static func hasExtension(_ name: String?) -> Bool {
        guard let name, let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        let ext = name[name.index(after: dot)...]
        return (1...5).contains(ext.count) && ext.allSatisfy { $0.isLetter || $0.isNumber }
    }

    /// The first SharePoint link in dragged text or HTML.
    public static func firstURL(in text: String) -> URL? {
        guard text.count <= 200_000 else { return nil }
        for token in text.split(whereSeparator: { $0.isWhitespace || $0 == "\"" || $0 == "'" }) {
            let cleaned = String(token).trimmingCharacters(in: CharacterSet(charactersIn: "<>()[]{}.,;"))
            guard cleaned.lowercased().hasPrefix("http") else { continue }
            if let url = URL(string: cleaned), SharePointReference(url: url) != nil { return url }
        }
        return nil
    }

    /// For a folder synced by OneDrive
    /// (`~/Library/CloudStorage/OneDrive-SharedLibraries-Org/Site - Documents/…`),
    /// the "Site - Documents" part; nil for any other path.
    public static func syncedLibrary(forPath path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard let index = parts.firstIndex(where: { $0.hasPrefix("OneDrive-SharedLibraries-") }),
              index + 1 < parts.count
        else { return nil }
        return parts[index + 1]
    }
}

/// Recognizes SharePoint and OneDrive for work links: titles the task with the
/// folder or file name instead of "contoso.sharepoint.com".
public struct SharePointRecognizer: ObjectRecognizer {
    public init() {}

    public func canHandle(_ object: DroppedObject) -> Bool {
        object.url.flatMap(SharePointReference.init(url:)) != nil
    }

    public func recognize(_ object: DroppedObject) -> RecognizedObject {
        guard let url = object.url, let item = SharePointReference(url: url) else {
            return RecognizedObject(type: .url, displayName: "SharePoint")
        }
        let linkText = object.text.flatMap(Self.linkName)
        let kindWord = item.kind == .folder ? "folder" : item.kind.rawValue
        let name = item.name ?? linkText
            ?? [item.site, kindWord].compactMap { $0 }.joined(separator: " ")
        var metadata = [
            MetadataKeys.link: url.absoluteString,
            MetadataKeys.domain: url.host() ?? "",
            MetadataKeys.sharePointKind: item.kind.rawValue,
        ]
        if let site = item.site { metadata[MetadataKeys.sharePointSite] = site }
        return RecognizedObject(
            type: .url,
            uti: object.uti?.identifier,
            displayName: name,
            sourceApp: object.sourceApp,
            reference: url.absoluteString,
            metadata: metadata.filter { !$0.value.isEmpty },
            suggestedTitle: name
        )
    }

    /// The first line of the drag text that isn't a link: the browser's link text.
    static func linkName(_ text: String) -> String? {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && !$0.lowercased().hasPrefix("http") }
            .map { String($0.prefix(140)) }
    }
}
