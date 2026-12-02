import Foundation

/// One call an AI tool made, as the app answered it.
public struct AIActivityEntry: Codable, Equatable, Sendable, Identifiable {
    public var time: Date
    /// The operation (`start`, `snapshot.revert`, `exec`, …).
    public var tool: String
    /// The VM's name as Tandem knows it; what the request called it when no VM matched.
    public var vm: String?
    /// `started` (accepted, and it may take a while), `allowed`, `denied` (a permission said no) or `failed`
    /// (allowed, but it did not work).
    public var outcome: String
    /// What the call was about: the command, the folder, the snapshot, with the options that change what it
    /// does (`elevated`, `force`, `read-write`, …) first.
    public var summary: String?
    /// The refusal or the error, for `denied` and `failed`.
    public var message: String?
    /// Who asked, when it was not an AI tool: `cli` for the `tandem` command. Requests that change who may
    /// use a VM are logged for every client.
    public var client: String?

    public var id: String { "\(time.timeIntervalSince1970)-\(tool)-\(vm ?? "")-\(outcome)-\(summary ?? "")" }

    public init(time: Date, tool: String, vm: String?, outcome: String, summary: String? = nil, message: String? = nil, client: String? = nil) {
        self.time = time; self.tool = tool; self.vm = vm; self.outcome = outcome; self.summary = summary; self.message = message
        self.client = client
    }
}

/// A record of what AI tools asked Tandem to do, kept in `ai-activity.log` in the library folder (one JSON
/// object per line, readable by the owner only). It lets the person see what an agent did and what it was
/// refused, whatever the VM's AI level.
///
/// The log is written from what clients send, so nothing a client sends may grow it without bound: every
/// field is cut to a fixed length, one entry is at most `maxEntryBytes`, and `keptFiles` older files are
/// kept when the log is moved aside. Pushing the real history out therefore takes several megabytes of
/// requests, each of them an entry of its own, not three.
public enum AIActivityLog {
    public static let fileName = "ai-activity.log"
    /// The log is moved aside (to `ai-activity.log.1`) when it grows past this many bytes.
    public static let maxBytes = 1_000_000
    /// Older logs kept: `ai-activity.log.1` (the newest of them) to `.5`.
    public static let keptFiles = 5
    /// No entry's line is longer than this.
    public static let maxEntryBytes = 4096
    private static let lock = NSLock()

    public static func url(libraryRoot: URL) -> URL { libraryRoot.appendingPathComponent(fileName) }

    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }

    private static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// Text for one field: on one line, without control characters, at most `bytes` of UTF-8.
    static func field(_ text: String?, bytes: Int) -> String? {
        guard let text else { return nil }
        var result = String.UnicodeScalarView()
        var used = 0
        var cut = false
        for scalar in text.unicodeScalars {
            let shown: Unicode.Scalar = scalar.properties.generalCategory == .control || scalar == "\u{2028}" || scalar == "\u{2029}" ? " " : scalar
            let size = UTF8.width(shown)
            if used + size > bytes { cut = true; break }
            result.append(shown)
            used += size
        }
        return String(result) + (cut ? "…" : "")
    }

    /// The entry with every field within its bound.
    static func bounded(_ entry: AIActivityEntry) -> AIActivityEntry {
        AIActivityEntry(time: entry.time, tool: field(entry.tool, bytes: 48) ?? "", vm: field(entry.vm, bytes: 160),
                        outcome: field(entry.outcome, bytes: 16) ?? "", summary: field(entry.summary, bytes: 400),
                        message: field(entry.message, bytes: 400), client: field(entry.client, bytes: 16))
    }

    /// The options of a request that change what it does, so the log shows them even when the rest is cut.
    static func flags(for request: ControlRequest) -> [String] {
        var flags: [String] = []
        switch request.operation {
        case .exec:
            if request.bool("elevated") == true { flags.append("elevated") }
            if let user = request.string("user"), !user.isEmpty { flags.append("user=\(field(user, bytes: 40) ?? "")") }
        case .stop:
            if request.bool("force") == true { flags.append("force") }
        case .share:
            // The same reading as the permission check: an AI tool's share is read-only unless it says otherwise.
            flags.append(request.bool("readOnly") ?? (request.client == .mcp) ? "read-only" : "read-write")
            if request.bool("temporary") == true { flags.append("temporary") }
            if let name = request.string("name"), !name.isEmpty { flags.append("name=\(field(name, bytes: 40) ?? "")") }
        case .sharing:
            if let tier = request.string("aiTier") { flags.append("aiTier=\(field(tier, bytes: 16) ?? "")") }
            if let commands = request.string("commands") { flags.append("commands=\(field(commands, bytes: 16) ?? "")") }
        case .start, .resume:
            if request.bool("waitForTools") == true { flags.append("wait-for-tools") }
        case .clone:
            if request.bool("keepIdentity") == true { flags.append("keep-identity") }
            if request.bool("includeSnapshots") == true { flags.append("with-snapshots") }
        default: break
        }
        return flags
    }

    /// What the log says about a request and its answer. `vmName` is the VM the request turned out to mean;
    /// `outcome` replaces the one read from the answer (for `started`, written before there is an answer).
    public static func entry(for request: ControlRequest, response: ControlResponse?, vmName: String? = nil, outcome fixed: String? = nil,
                             now: Date = Date()) -> AIActivityEntry {
        let outcome: String
        if let fixed { outcome = fixed }
        else if response?.ok == true { outcome = "allowed" }
        else if response?.error?.code == "refused" { outcome = "denied" }
        else { outcome = "failed" }
        var subject: String?
        switch request.operation {
        case .exec: subject = request.string("command")
        case .share: subject = request.string("path")
        case .unshare: subject = request.string("folder")
        case .snapshotTake, .snapshotRevert, .snapshotDelete, .snapshotBaseline: subject = request.string("snapshot") ?? request.string("name")
        case .clone: subject = request.string("name")
        case .launch: subject = request.string("program")
        default: break
        }
        let flags = flags(for: request)
        let parts = (flags.isEmpty ? [] : ["[" + flags.joined(separator: ", ") + "]"]) + (subject.map { [$0] } ?? [])
        return bounded(AIActivityEntry(time: now, tool: request.op, vm: vmName ?? request.vm, outcome: outcome,
                                       summary: parts.isEmpty ? nil : parts.joined(separator: " "),
                                       message: response.flatMap { $0.ok ? nil : $0.error?.message },
                                       client: request.client == .mcp ? nil : request.client.rawValue))
    }

    private static func older(_ index: Int, libraryRoot: URL) -> URL { libraryRoot.appendingPathComponent("\(fileName).\(index)") }

    public static func append(_ entry: AIActivityEntry, libraryRoot: URL, maxBytes: Int = AIActivityLog.maxBytes) {
        lock.lock(); defer { lock.unlock() }
        var bounded = bounded(entry)
        guard var line = try? encoder().encode(bounded) else { return }
        if line.count > maxEntryBytes {
            // Cannot happen with the field bounds above; kept so that the bound on a line does not depend on them.
            bounded.summary = nil; bounded.message = "(entry too long to record in full)"; bounded.vm = field(bounded.vm, bytes: 40)
            guard let short = try? encoder().encode(bounded), short.count <= maxEntryBytes else { return }
            line = short
        }
        line.append(0x0A)
        let fm = FileManager.default
        let file = url(libraryRoot: libraryRoot)
        try? fm.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? Int, size > maxBytes {
            try? fm.removeItem(at: older(keptFiles, libraryRoot: libraryRoot))
            for index in stride(from: keptFiles - 1, through: 1, by: -1) {
                try? fm.moveItem(at: older(index, libraryRoot: libraryRoot), to: older(index + 1, libraryRoot: libraryRoot))
            }
            try? fm.moveItem(at: file, to: older(1, libraryRoot: libraryRoot))
        }
        if !fm.fileExists(atPath: file.path) {
            fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line)
    }

    /// The newest entries, newest first, reading the older files when the current one has too few. Lines
    /// that cannot be read are skipped.
    public static func recent(libraryRoot: URL, limit: Int = 50) -> [AIActivityEntry] {
        lock.lock(); defer { lock.unlock() }
        guard limit > 0 else { return [] }
        var entries: [AIActivityEntry] = []
        let files = [url(libraryRoot: libraryRoot)] + (1...keptFiles).map { older($0, libraryRoot: libraryRoot) }
        for file in files {
            guard let data = try? Data(contentsOf: file) else { continue }
            for line in data.split(separator: 0x0A, omittingEmptySubsequences: true).reversed() {
                if let entry = try? decoder().decode(AIActivityEntry.self, from: Data(line)) { entries.append(entry) }
                if entries.count >= limit { return entries }
            }
        }
        return entries
    }
}
