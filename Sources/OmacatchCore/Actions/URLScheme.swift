import Foundation

/// The omacatch:// scheme: create, open, append, prepend, search. Every
/// parameter is data, never code — there is no URL path to execution.
///   omacatch://create?text=hello            new note with the text
///   omacatch://open?id=<note-id>            open a note
///   omacatch://append?id=<id>&text=...      append to a note
///   omacatch://prepend?id=<id>&text=...     prepend to a note
///   omacatch://search?q=printer             open the search pane
public enum URLCommand: Equatable, Sendable {
    case create(text: String)
    case open(id: String)
    case append(id: String, text: String)
    case prepend(id: String, text: String)
    case search(query: String)
}

public enum URLScheme {
    public static func parse(_ url: URL) -> URLCommand? {
        guard url.scheme?.lowercased() == "omacatch" else { return nil }
        let host = url.host?.lowercased() ?? ""
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems ?? []
        let text = items.first(where: { $0.name == "text" })?.value ?? ""
        let id = items.first(where: { $0.name == "id" })?.value ?? ""
        let q = items.first(where: { $0.name == "q" })?.value ?? ""
        switch host {
        case "create": return .create(text: text)
        case "open": return id.isEmpty ? nil : .open(id: id)
        case "append": return id.isEmpty ? nil : .append(id: id, text: text)
        case "prepend": return id.isEmpty ? nil : .prepend(id: id, text: text)
        case "search": return .search(query: q)
        default: return nil
        }
    }
}
