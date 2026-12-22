import AppKit
import UniformTypeIdentifiers

/// One site whose links open in a Mac app instead of the browser.
struct LinkApp: Equatable {
    /// A web address with a host, as `LinkApps.normalized` returns it.
    let address: String
    /// The app's path.
    let app: String

    var appName: String {
        (FileManager.default.displayName(atPath: app) as NSString).deletingPathExtension
    }
    var isInstalled: Bool { FileManager.default.fileExists(atPath: app) }
}

/// Settings › This Mac › Open links in (docs/link_apps.md). The list is empty
/// until the user adds a site, and then every link opens in the browser, as
/// `AgendaLinkPolicy.openInBrowser` always did. It's kept in this Mac's
/// preferences, because apps are per Mac: it isn't on the board and never syncs.
enum LinkApps {
    static let key = "AgendaLinkApps"

    static func load(from defaults: UserDefaults = .standard) -> [LinkApp] {
        (defaults.array(forKey: key) ?? []).compactMap { item in
            guard let entry = item as? [String: Any],
                  let address = (entry["address"] as? String).flatMap(normalized),
                  let app = entry["app"] as? String, isApp(app) else { return nil }
            return LinkApp(address: address, app: app)
        }
    }

    static func save(_ apps: [LinkApp], to defaults: UserDefaults = .standard) {
        if apps.isEmpty { defaults.removeObject(forKey: key); return }
        defaults.set(apps.map { ["address": $0.address, "app": $0.app] }, forKey: key)
    }

    /// Adds a site, replacing its earlier choice.
    static func adding(_ new: LinkApp, to apps: [LinkApp]) -> [LinkApp] {
        (apps.filter { $0.address != new.address } + [new]).sorted { $0.address < $1.address }
    }

    static func isApp(_ path: String) -> Bool {
        path.hasPrefix("/") && (path as NSString).pathExtension.lowercased() == "app"
    }

    /// What someone typed or pasted, as the start of a web address: a missing
    /// scheme is https, and the query and anything after # are dropped, so any
    /// page of a site whose pages differ only after the # stands for the site.
    /// Nil when it isn't a web address.
    static func normalized(_ text: String) -> String? {
        var typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.contains("://") { typed = "https://" + typed }
        guard !typed.contains(where: \.isWhitespace), var parts = URLComponents(string: typed),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil else { return nil }
        parts.scheme = scheme
        parts.host = host
        parts.query = nil
        parts.fragment = nil
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        if parts.percentEncodedPath.isEmpty { parts.path = "/" }
        return parts.string
    }

    /// The choice for a link: same site, under the same path. The most
    /// specific address wins.
    static func match(_ url: URL, in apps: [LinkApp]) -> LinkApp? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        let path = pathOf(url)
        return apps.filter { choice in
            guard let base = URL(string: choice.address), AgendaLinkPolicy.isSameOrigin(url, base) else { return false }
            let start = pathOf(base)
            return path == start || path.hasPrefix(start.hasSuffix("/") ? start : start + "/")
        }.max { $0.address.count < $1.address.count }
    }

    /// The path with `.` and `..` resolved, as a browser's `URL` would, so
    /// `/docs/../admin` is `/admin` here and in the page's tooltip alike.
    private static func pathOf(_ url: URL) -> String {
        let path = URLComponents(url: url.standardized, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? ""
        return path.isEmpty ? "/" : path
    }

    /// Asks which app, in the standard Open panel. Nil when cancelled.
    @MainActor
    static func chooseApp(for address: String) -> String? {
        let panel = NSOpenPanel()
        panel.message = "Choose the app that opens links to \(address)"
        panel.prompt = "Choose"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let path = panel.url?.path, isApp(path) else { return nil }
        return path
    }
}
