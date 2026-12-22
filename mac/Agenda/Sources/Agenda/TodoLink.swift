import Foundation

/// A link to a todo: `agenda://todo/<number>`, registered in Info.plist
/// (CFBundleURLTypes). Any web page can hold one, so the app takes nothing
/// from it but the number, and only ever shows that todo
/// (`agendaOpenTodo` in static/index.html, behind the `todo_links` switch).
enum TodoLink {
    /// The todo's number, or nil when the link isn't exactly that.
    static func todoNumber(in url: URL, scheme: String = AgendaRuntime.linkScheme) -> Int? {
        guard url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == "todo",
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil else { return nil }
        let digits = url.path.dropFirst()
        guard url.path.first == "/", (1...15).contains(digits.count),
              digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let number = Int(digits), number > 0 else { return nil }
        return number
    }

    /// The page call for a link. A link that names no todo is passed on as 0,
    /// so the page can say so. False when the page has no such function (it is
    /// still loading, or runs the user's own, older copy of the code).
    static func script(number: Int?) -> String {
        "typeof window.agendaOpenTodo === 'function' ? (window.agendaOpenTodo(\(number ?? 0)), true) : false"
    }
}
