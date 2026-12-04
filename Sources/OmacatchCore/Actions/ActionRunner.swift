import Foundation

/// The action engine (spec section 2.3, iOS subset): template interpolation
/// and the safe step set. iOS actions never run shell code — the desktop's
/// scripting steps are desktop-only. URL-launched actions (omacatch://)
/// are limited to the same safe step set: nothing here executes user or
/// URL-supplied code; steps operate on the note content, the clipboard,
/// and system share/open surfaces only.
public struct ActionStep: Codable, Equatable, Sendable {
    public var kind: String
    /// Kind-specific payload: "archive"/"trash"/"tag:<name>" for the
    /// after-steps, "share", "copy", "open" (a URL template), "export".
    public var arg: String?

    public init(kind: String, arg: String? = nil) {
        self.kind = kind
        self.arg = arg
    }
}

public struct ActionSpec: Codable, Equatable, Sendable {
    public var steps: [ActionStep]
    public init(steps: [ActionStep]) { self.steps = steps }
}

public enum Template {
    /// Interpolate the house template tags against a note.
    /// [[title]] first line, [[body]] remaining lines, [[line|N]] one line
    /// (1-based), [[date]] the current date, [[tags]] comma-joined names.
    public static func render(_ text: String, noteID: String,
                              tags: [String], now: Date = Date(),
                              calendar: Calendar = .current) -> String {
        var map: [String: String] = [:]
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        map["title"] = lines.first ?? ""
        map["body"] = lines.dropFirst().joined(separator: "\n")
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .none
        map["date"] = df.string(from: now)
        map["tags"] = tags.joined(separator: ", ")
        for (i, line) in lines.enumerated() {
            map["line|\(i + 1)"] = line
        }
        var out = text
        // Substitute longest-key first so [[line|10]] wins over [[line|1]].
        for key in map.keys.sorted(by: { $0.count > $1.count }) {
            out = out.replacingOccurrences(of: "[[\(key)]]", with: map[key] ?? "")
        }
        return out
    }
}

public enum ActionResult: Equatable, Sendable {
    case done(log: String)
    case failed(log: String)
}

public final class ActionRunner {
    let store: NoteStore
    /// Clipboard write, share sheet present, open URL. The app injects
    /// these so the runner stays testable without UI.
    public var copy: (String) -> Void
    public var share: (String) -> Void
    public var open: (URL) -> Void

    public init(store: NoteStore,
                copy: @escaping (String) -> Void,
                share: @escaping (String) -> Void,
                open: @escaping (URL) -> Void) {
        self.store = store
        self.copy = copy
        self.share = share
        self.open = open
    }

    /// Run one action against a note. Every step is logged into `runs`.
    @discardableResult
    public func run(actionID: String, noteID: String,
                    now: Date = Date()) throws -> ActionResult {
        let started = Date()
        let specText = try store.scalar(
            "SELECT spec FROM actions WHERE id=?", [.text(actionID)])
        let spec = try? JSONDecoder().decode(ActionSpec.self, from: Data(specText.utf8))
        guard let steps = spec?.steps else {
            return .failed(log: "unreadable action spec")
        }
        let content = try store.note(id: noteID)?.content ?? ""
        let tags = try store.tags(of: noteID)
        let rendered = Template.render(content, noteID: noteID, tags: tags, now: now)
        var log: [String] = []
        for step in steps {
            switch step.kind {
            case "copy":
                copy(rendered)
                log.append("copied")
            case "share":
                share(rendered)
                log.append("shared")
            case "open":
                if let arg = step.arg,
                   let url = URL(string: Template.render(
                        arg, noteID: noteID, tags: tags, now: now)) {
                    open(url)
                    log.append("opened \(url.absoluteString)")
                } else {
                    log.append("open skipped (no url)")
                }
            case "export":
                let name = "omacatch-export-\(noteID).txt"
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(name)
                try? rendered.write(to: url, atomically: true, encoding: .utf8)
                log.append("exported \(name)")
            case "archive":
                try store.move(noteID, toFolder: .archive)
                log.append("archived")
            case "trash":
                try store.move(noteID, toFolder: .trash)
                log.append("trashed")
            case "tag":
                if let tag = step.arg, !tag.isEmpty {
                    try store.addTag(tag, to: noteID)
                    log.append("tagged \(tag)")
                }
            default:
                log.append("unknown step \(step.kind) skipped")
            }
        }
        let result = ActionResult.done(log: log.joined(separator: "; "))
        let duration = Int(Date().timeIntervalSince(started) * 1000)
        try store.logRun(actionID: actionID, noteID: noteID,
                         status: "ok", log: result.logText, durationMs: duration)
        return result
    }
}

extension ActionResult {
    public var logText: String {
        switch self {
        case .done(let log): return log
        case .failed(let log): return log
        }
    }
}

extension NoteStore {
    public func logRun(actionID: String, noteID: String?, status: String,
                       log: String, durationMs: Int) throws {
        try bindExec(
            "INSERT INTO runs(id, action_id, note_id, started, status, log, duration_ms) "
            + "VALUES(?, ?, ?, ?, ?, ?, ?)",
            [.text(UUID().uuidString), .text(actionID),
             noteID.map { .text($0) } ?? .text(""),
             .double(Date().timeIntervalSince1970), .text(status),
             .text(log), .int(Int64(durationMs))])
    }

    public func runs(actionID: String) throws -> [(started: TimeInterval, status: String, log: String)] {
        return try queryRaw(
            "SELECT started, status, log FROM runs WHERE action_id=? ORDER BY started DESC LIMIT 50",
            [.text(actionID)]) { row in
            (row.double(0), row.text(1), row.text(2))
        }
    }

    public func saveAction(id: String, name: String, spec: ActionSpec,
                           icon: String? = nil) throws {
        let data = try JSONEncoder().encode(spec)
        try bindExec(
            "INSERT INTO actions(id, name, group_id, sort, spec, icon) VALUES(?, ?, NULL, 0, ?, ?) "
            + "ON CONFLICT(id) DO UPDATE SET name=excluded.name, spec=excluded.spec, icon=excluded.icon",
            [.text(id), .text(name),
             .text(String(data: data, encoding: .utf8) ?? "{}"),
             icon.map { .text($0) } ?? .text("")])
    }

    public func actions() throws -> [(id: String, name: String, spec: String)] {
        return try queryRaw(
            "SELECT id, name, spec FROM actions ORDER BY sort, name", []) { row in
            (row.text(0), row.text(1), row.text(2))
        }
    }
}
