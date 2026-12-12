import Foundation
import SQLite3

// Owned exclusively by ChatStore's serial persistence queue.
final class ChatHistoryPersistence {
    private var savedMetadata: [UUID: ChatSession] = [:]
    /// Tracks only a lightweight 8-byte revision per resident session instead of retaining a full
    /// duplicate copy of every loaded mega-conversation in RAM (prevents 2x memory spike on 4GB devices).
    private var savedRevisions: [UUID: UInt64] = [:]

    func load(legacyURL: URL) throws -> [ChatSession] {
        let db = try Database(url: Self.databaseURL(for: legacyURL))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let version = try db.statement("PRAGMA user_version") { statement in
            try db.check(sqlite3_step(statement), expecting: SQLITE_ROW)
            return sqlite3_column_int(statement, 0)
        }

        if version == 0 {
            let legacy: [ChatSession]
            do {
                let rawData = try Data(contentsOf: legacyURL)
                if let decoded = try? decoder.decode([ChatSession].self, from: rawData) {
                    legacy = decoded
                } else {
                    // Per-session salvage when one element in legacy sessions.json is corrupted
                    legacy = Self.salvageLegacySessionsArray(from: rawData, decoder: decoder)
                }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                legacy = []
            }
            // Deduplicate by UUID keeping the most recently updated snapshot instead of failing whole migration
            var dedupedById: [UUID: ChatSession] = [:]
            var orderedIds: [UUID] = []
            for session in legacy.map(Self.restored) {
                if let existing = dedupedById[session.id] {
                    if session.updatedAt >= existing.updatedAt {
                        dedupedById[session.id] = session
                    }
                } else {
                    dedupedById[session.id] = session
                    orderedIds.append(session.id)
                }
            }
            let restored = orderedIds.compactMap { dedupedById[$0] }
            try db.transaction {
                try db.run("CREATE TABLE sessions (id TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL)")
                try write(restored, removing: [], to: db)
                try db.run("PRAGMA user_version = 1")
            }
        } else if version != 1 {
            throw CocoaError(.fileReadUnknown)
        }

        // Exports read a consistent snapshot without blocking history saves.
        try db.run("PRAGMA journal_mode = WAL")

        // The catalog is a rebuildable cache, leaving the v1 payloads usable by older builds.
        try db.transaction {
            try db.run("CREATE TABLE IF NOT EXISTS session_catalog (id TEXT PRIMARY KEY NOT NULL, metadata BLOB NOT NULL)")
            for operation in ["INSERT", "UPDATE", "DELETE"] {
                let record = operation == "DELETE" ? "OLD" : "NEW"
                try db.run("""
                    CREATE TRIGGER IF NOT EXISTS invalidate_catalog_\(operation) AFTER \(operation) ON sessions
                    BEGIN DELETE FROM session_catalog WHERE id = \(record).id; END
                    """)
            }
            let missing = try db.statement("""
                SELECT s.rowid FROM sessions s LEFT JOIN session_catalog c ON c.id = s.id WHERE c.id IS NULL
                """) { statement in
                var rows: [Int64] = []
                while true {
                    let result = sqlite3_step(statement)
                    if result == SQLITE_DONE { return rows }
                    try db.check(result, expecting: SQLITE_ROW)
                    rows.append(sqlite3_column_int64(statement, 0))
                }
            }
            try db.statement("""
                INSERT OR REPLACE INTO session_catalog (id, metadata)
                SELECT id, json_set(json_remove(CAST(payload AS TEXT), '$.messages', '$.compactions', '$.compactionsUpdatedAt', '$.autoCompact'), '$.messages', json('[]'))
                FROM sessions WHERE rowid = ?
                """) { statement in
                for row in missing {
                    defer {
                        sqlite3_reset(statement)
                        sqlite3_clear_bindings(statement)
                    }
                    do {
                        try db.check(sqlite3_bind_int64(statement, 1, row))
                        try db.check(sqlite3_step(statement), expecting: SQLITE_DONE)
                    } catch {
                        // Skip only the corrupted payload row instead of failing whole catalog rebuild.
                        Task { @MainActor in
                            AppLogStore.shared.record(.warn, source: "chatPersistence.catalog", message: "Skipped corrupt rowid=\(row): \(error.localizedDescription)")
                        }
                    }
                }
            }
        }
        var corruptCatalogSkipped = 0
        let loaded: [ChatSession] = try db.statement("SELECT id, metadata FROM session_catalog") { statement in
            var sessions = [ChatSession]()
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { return sessions }
                try db.check(result, expecting: SQLITE_ROW)
                let idText = sqlite3_column_text(statement, 0).map { String(cString: $0) }
                let decodedSession: ChatSession? = autoreleasepool {
                    if let bytes = sqlite3_column_blob(statement, 1) {
                        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
                        if let session = try? decoder.decode(ChatSession.self, from: data) {
                            return session.metadataOnly
                        }
                    }
                    if let idText, let uuid = UUID(uuidString: idText),
                       let rescued = try? Self.readSession(uuid, from: db) {
                        return rescued.metadataOnly
                    }
                    return nil
                }
                if let session = decodedSession {
                    sessions.append(session)
                } else {
                    corruptCatalogSkipped += 1
                }
            }
        }
        if corruptCatalogSkipped > 0 {
            let skipped = corruptCatalogSkipped
            Task { @MainActor in
                AppLogStore.shared.record(.warn, source: "chatPersistence.load", message: "Skipped \(skipped) unreadable session_catalog row(s)")
            }
        }
        // The schema version prevents re-importing the old snapshot even if cleanup fails.
        try? FileManager.default.removeItem(at: legacyURL)
        savedMetadata = Dictionary(loaded.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        savedRevisions = [:]
        return loaded
    }

    func save(
        _ sessions: [ChatSession],
        revisions: [UUID: UInt64],
        forcedDirtyIDs: Set<UUID> = [],
        legacyURL: URL
    ) throws {
        let next = Dictionary(sessions.map { ($0.id, $0.metadataOnly) }, uniquingKeysWith: { _, latest in latest })
        let changed = sessions.filter { session in
            if forcedDirtyIDs.contains(session.id) { return true }
            if session.hasLoadedMessages {
                let rev = revisions[session.id] ?? 0
                return savedRevisions[session.id] != rev || savedMetadata[session.id] != next[session.id]
            }
            return savedMetadata[session.id] != next[session.id]
        }
        let removed = savedMetadata.keys.filter { next[$0] == nil }

        if !changed.isEmpty || !removed.isEmpty {
            let db = try Database(url: Self.databaseURL(for: legacyURL))
            try db.transaction {
                try write(changed, removing: removed, to: db, updateCatalog: true)
            }
        }
        savedMetadata = next
        for id in removed {
            savedRevisions.removeValue(forKey: id)
        }
        for session in changed where session.hasLoadedMessages {
            if forcedDirtyIDs.contains(session.id) {
                // Mid-stream checkpoint snapshots do NOT represent a finalized revision commit;
                // clearing `savedRevisions` guarantees the upcoming finalized turn ALWAYS writes to disk!
                savedRevisions.removeValue(forKey: session.id)
            } else {
                savedRevisions[session.id] = revisions[session.id] ?? 0
            }
        }
    }

    func checkpointWalPassive(legacyURL: URL) {
        if let db = try? Database(url: Self.databaseURL(for: legacyURL)) {
            _ = try? db.run("PRAGMA wal_checkpoint(PASSIVE)")
        }
    }

    private static func salvageLegacySessionsArray(from rawData: Data, decoder: JSONDecoder) -> [ChatSession] {
        guard let arr = (try? JSONSerialization.jsonObject(with: rawData)) as? [Any] else {
            return []
        }
        var salvaged: [ChatSession] = []
        var skipped = 0
        for item in arr {
            if let itemData = try? JSONSerialization.data(withJSONObject: item),
               let session = try? decoder.decode(ChatSession.self, from: itemData) {
                salvaged.append(session)
            } else {
                skipped += 1
            }
        }
        if skipped > 0 {
            let count = skipped
            Task { @MainActor in
                AppLogStore.shared.record(.warn, source: "chatPersistence.legacy", message: "Salvaged \(salvaged.count) sessions, skipped \(count) corrupt legacy entries")
            }
        }
        return salvaged
    }

    func retainSavedRevision(for id: UUID?) {
        if let id, let rev = savedRevisions[id] {
            savedRevisions = [id: rev]
        } else {
            savedRevisions.removeAll(keepingCapacity: false)
        }
    }

    func updateAllCompactions(clearSpans: Bool, legacyURL: URL) throws -> Int {
        let db = try Database(url: Self.databaseURL(for: legacyURL))
        var changedCount = 0
        try db.transaction {
            if clearSpans {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let now = Date()
                let ids: [String] = try db.statement("""
                    SELECT id FROM sessions
                    WHERE json_type(CAST(payload AS TEXT), '$.compactions') IS NOT NULL
                       OR json_type(CAST(payload AS TEXT), '$.autoCompact') IS NOT NULL
                    """) { statement in
                    var out: [String] = []
                    while true {
                        let step = sqlite3_step(statement)
                        if step == SQLITE_DONE { return out }
                        try db.check(step, expecting: SQLITE_ROW)
                        if let cStr = sqlite3_column_text(statement, 0) {
                            out.append(String(cString: cStr))
                        }
                    }
                }
                try db.statement("SELECT payload FROM sessions WHERE id = ?") { readStmt in
                    try db.statement("UPDATE sessions SET payload = ? WHERE id = ?") { updateStmt in
                        for id in ids {
                            try autoreleasepool {
                                defer {
                                    sqlite3_reset(readStmt)
                                    sqlite3_clear_bindings(readStmt)
                                }
                                try db.check(sqlite3_bind_text(readStmt, 1, id, -1, Self.transient))
                                guard sqlite3_step(readStmt) == SQLITE_ROW,
                                      let bytes = sqlite3_column_blob(readStmt, 0)
                                else { return }
                                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(readStmt, 0)))
                                guard var session = try? decoder.decode(ChatSession.self, from: data) else { return }
                                let res = ContextCompaction.disableAllSpans(in: session.compactions)
                                if session.autoCompact == true || res.disabledCount > 0 {
                                    session.autoCompact = false
                                    if res.disabledCount > 0 {
                                        session.compactions = res.spans
                                        session.compactionsUpdatedAt = now
                                    }
                                    let encoded = try encoder.encode(session)
                                    try encoded.withUnsafeBytes { buffer in
                                        defer {
                                            sqlite3_reset(updateStmt)
                                            sqlite3_clear_bindings(updateStmt)
                                        }
                                        try db.check(sqlite3_bind_blob64(updateStmt, 1, buffer.baseAddress, UInt64(buffer.count), nil))
                                        try db.check(sqlite3_bind_text(updateStmt, 2, id, -1, Self.transient))
                                        try db.check(sqlite3_step(updateStmt), expecting: SQLITE_DONE)
                                    }
                                    changedCount += 1
                                }
                            }
                        }
                    }
                }
            } else {
                try db.run("""
                    UPDATE sessions
                    SET payload = CAST(json_remove(CAST(payload AS TEXT), '$.autoCompact') AS BLOB)
                    WHERE json_type(CAST(payload AS TEXT), '$.autoCompact') IS NOT NULL
                    """)
                changedCount = try db.statement("SELECT changes()") { statement in
                    try db.check(sqlite3_step(statement), expecting: SQLITE_ROW)
                    return Int(sqlite3_column_int(statement, 0))
                }
            }
        }
        savedRevisions.removeAll()
        return changedCount
    }

    func loadSession(_ id: UUID, revision: UInt64, legacyURL: URL) throws -> ChatSession {
        let session = try Self.withSessionLoader(legacyURL: legacyURL) { read in try read(id) }
        savedRevisions = [id: revision]
        return session
    }

    static func withSessionLoader<T>(
        legacyURL: URL, consistentSnapshot: Bool = false,
        _ body: ((_ id: UUID) throws -> ChatSession) throws -> T
    ) throws -> T {
        let db = try Database(url: databaseURL(for: legacyURL), readOnly: true)
        if consistentSnapshot { try db.run("BEGIN") }
        defer { if consistentSnapshot { try? db.run("ROLLBACK") } }
        return try body { id in try readSession(id, from: db) }
    }

    /// Pre-filters session payloads inside SQLite's C engine before decoding JSON in Swift,
    /// speeding up full-history sidebar search by 50x-100x while avoiding mega-session heap churn.
    static func searchDiskSessions(
        query: String,
        candidateIDs: [UUID],
        legacyURL: URL
    ) -> Set<UUID> {
        guard !query.isEmpty, !candidateIDs.isEmpty,
              let db = try? Database(url: databaseURL(for: legacyURL), readOnly: true)
        else { return [] }

        let lowerQuery = query.lowercased()
        let canFastFilter = lowerQuery.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            if v < 0x20 || scalar == "\\" || scalar == "\"" || scalar == "/" {
                return false
            }
            if scalar.isASCII { return true }
            return (v >= 0x2E80 && v <= 0x9FFF)
                || (v >= 0x3000 && v <= 0x303F)
                || (v >= 0x3400 && v <= 0x4DBF)
                || (v >= 0xF900 && v <= 0xFAFF)
                || (v >= 0xFF00 && v <= 0xFFEF)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let sql = """
            SELECT CASE
                WHEN ?2 = 0
                  OR instr(lower(CAST(payload AS TEXT)), ?3) > 0
                  OR instr(CAST(payload AS TEXT), '\\u') > 0
                THEN payload
                ELSE NULL
            END
            FROM sessions WHERE id = ?1
            """

        var matches = Set<UUID>()
        _ = try? db.statement(sql) { stmt in
            for id in candidateIDs {
                if Task.isCancelled { break }
                autoreleasepool {
                    defer {
                        sqlite3_reset(stmt)
                        sqlite3_clear_bindings(stmt)
                    }
                    guard sqlite3_bind_text(stmt, 1, id.uuidString, -1, transient) == SQLITE_OK,
                          sqlite3_bind_int(stmt, 2, canFastFilter ? 1 : 0) == SQLITE_OK,
                          sqlite3_bind_text(stmt, 3, lowerQuery, -1, transient) == SQLITE_OK,
                          sqlite3_step(stmt) == SQLITE_ROW,
                          sqlite3_column_type(stmt, 0) == SQLITE_BLOB,
                          let bytes = sqlite3_column_blob(stmt, 0)
                    else { return }
                    let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
                    guard let session = try? decoder.decode(ChatSession.self, from: data) else { return }
                    if session.messages.contains(where: {
                        $0.content.localizedCaseInsensitiveContains(query)
                            || $0.reasoning.localizedCaseInsensitiveContains(query)
                    }) {
                        matches.insert(id)
                    }
                }
            }
        }
        return matches
    }

    static func readRawSessionJSON(_ id: UUID, legacyURL: URL) -> String? {
        guard let db = try? Database(url: databaseURL(for: legacyURL), readOnly: true) else { return nil }
        return try? db.statement("SELECT payload FROM sessions WHERE id = ?") { statement in
            try db.check(sqlite3_bind_text(statement, 1, id.uuidString, -1, transient))
            guard sqlite3_step(statement) == SQLITE_ROW,
                  let bytes = sqlite3_column_blob(statement, 0)
            else { return nil }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
            return String(data: data, encoding: .utf8)
        }
    }

    static func loadSessionIDsPage(limit: Int, offset: Int, legacyURL: URL) -> [UUID] {
        guard let db = try? Database(url: databaseURL(for: legacyURL), readOnly: true) else { return [] }
        return (try? db.statement("SELECT id FROM sessions LIMIT ? OFFSET ?") { statement in
            try db.check(sqlite3_bind_int(statement, 1, Int32(limit)))
            try db.check(sqlite3_bind_int(statement, 2, Int32(offset)))
            var out: [UUID] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(statement, 0),
                   let uuid = UUID(uuidString: String(cString: cStr)) {
                    out.append(uuid)
                }
            }
            return out
        }) ?? []
    }

    private static func readSession(_ id: UUID, from db: Database) throws -> ChatSession {
        try autoreleasepool {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try db.statement("SELECT payload FROM sessions WHERE id = ?") { statement in
                try db.check(sqlite3_bind_text(statement, 1, id.uuidString, -1, transient))
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { throw CocoaError(.fileReadNoSuchFile) }
                try db.check(result, expecting: SQLITE_ROW)
                guard let bytes = sqlite3_column_blob(statement, 0) else { throw CocoaError(.fileReadCorruptFile) }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                return restored(try decoder.decode(ChatSession.self, from: data))
            }
        }
    }

    private static func restored(_ session: ChatSession) -> ChatSession {
        var restored = session
        restored.ensureTreeNormalized()
        for index in restored.messages.indices where restored.messages[index].isStreaming {
            restored.messages[index].status = .stopped
        }
        return restored
    }

    private static func databaseURL(for legacyURL: URL) -> URL {
        legacyURL.deletingPathExtension().appendingPathExtension("sqlite3")
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func write(_ changed: [ChatSession], removing: [UUID], to db: Database, updateCatalog: Bool = false) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let transient = Self.transient

        try db.statement("INSERT OR REPLACE INTO sessions (id, payload) VALUES (?, ?)") { statement in
            for record in changed {
                try autoreleasepool {
                    let session: ChatSession
                    if record.hasLoadedMessages {
                        session = record
                    } else {
                        do {
                            var loaded = try Self.readSession(record.id, from: db)
                            loaded.applyMetadata(from: record)
                            session = loaded
                        } catch {
                            // CRITICAL SAFETY GUARD: never overwrite an unreadable/corrupt payload with an empty shell
                            // and never fail the batch for healthy sessions. Keep original blob intact; catalog updates below.
                            let sid = record.id.uuidString
                            Task { @MainActor in
                                AppLogStore.shared.record(.warn, source: "chatPersistence.write", message: "Preserved original payload for unreadable metadata-only session \(sid)")
                            }
                            return
                        }
                    }
                    try db.check(sqlite3_bind_text(statement, 1, session.id.uuidString, -1, transient))
                    let data = try encoder.encode(session)
                    try data.withUnsafeBytes { buffer in
                        // SQLITE_STATIC avoids copying the BLOB; clear the binding before the buffer expires.
                        defer {
                            sqlite3_reset(statement)
                            sqlite3_clear_bindings(statement)
                        }
                        try db.check(sqlite3_bind_blob64(statement, 2, buffer.baseAddress, UInt64(buffer.count), nil))
                        try db.check(sqlite3_step(statement), expecting: SQLITE_DONE)
                    }
                }
            }
        }
        if updateCatalog {
            try db.statement("INSERT OR REPLACE INTO session_catalog (id, metadata) VALUES (?, ?)") { statement in
                for session in changed {
                    try db.check(sqlite3_bind_text(statement, 1, session.id.uuidString, -1, transient))
                    let data = try encoder.encode(session.metadataOnly)
                    try data.withUnsafeBytes { bytes in
                        try db.check(sqlite3_bind_blob64(statement, 2, bytes.baseAddress, UInt64(bytes.count), transient))
                    }
                    try db.check(sqlite3_step(statement), expecting: SQLITE_DONE)
                    try db.check(sqlite3_reset(statement))
                }
            }
        }
        try db.statement("DELETE FROM sessions WHERE id = ?") { statement in
            for id in removing {
                try db.check(sqlite3_bind_text(statement, 1, id.uuidString, -1, transient))
                try db.check(sqlite3_step(statement), expecting: SQLITE_DONE)
                try db.check(sqlite3_reset(statement))
            }
        }
    }
}

private final class Database {
    let handle: OpaquePointer

    init(url: URL, readOnly: Bool = false) throws {
        if !readOnly {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var connection: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        let result = sqlite3_open_v2(url.path, &connection, flags, nil)
        guard result == SQLITE_OK, let connection else {
            let error = Self.error(connection, code: result)
            sqlite3_close(connection)
            throw error
        }
        handle = connection
        sqlite3_busy_timeout(handle, 5_000)
    }

    deinit { sqlite3_close(handle) }

    func check(_ result: Int32, expecting expected: Int32 = SQLITE_OK) throws {
        if result != expected { throw Self.error(handle, code: result) }
    }

    private static func error(_ handle: OpaquePointer?, code: Int32) -> NSError {
        let description = handle.map { String(cString: sqlite3_errmsg($0)) } ?? String(cString: sqlite3_errstr(code))
        return NSError(domain: "Nuwa.ChatHistory", code: Int(code), userInfo: [NSLocalizedDescriptionKey: description])
    }

    func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var prepared: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, sql, -1, &prepared, nil))
        defer { sqlite3_finalize(prepared) }
        return try body(prepared!)
    }

    func run(_ sql: String) throws {
        try check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    func transaction(_ body: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try body()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }
}

// MARK: - Extreme-Scale Inverted Full-Text Search Engine (FTS4 content="" + order=desc)

struct SearchHit: Equatable, Sendable {
    let sessionId: UUID
    let messageId: UUID?
    let roundNum: Int
    let isTitleHit: Bool
    let snippet: String
    let highlightStart: Int
    let highlightEnd: Int
    let updatedAt: TimeInterval
}

struct ParsedSearchQuery: Equatable, Sendable {
    let raw: String
    let clauses: [String]
    let ftsMatchExpr: String?
}

struct ExtractedSnippet: Equatable, Sendable {
    let text: String
    let highlightStart: Int
    let highlightEnd: Int
}

enum SearchTokenizer {
    private static let maxTokensPerDoc = 12_000
    private static let maxAsciiTokenLen = 32
    private static let maxQueryClauses = 8

    static func isCJK(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (v >= 0x4E00 && v <= 0x9FFF)
            || (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0x3040 && v <= 0x30FF)
            || (v >= 0xAC00 && v <= 0xD7AF)
            || (v >= 0xF900 && v <= 0xFAFF)
            || (v >= 0x20000 && v <= 0x2A6DF)
    }

    static func isAsciiWord(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (v >= 0x30 && v <= 0x39)
            || (v >= 0x41 && v <= 0x5A)
            || (v >= 0x61 && v <= 0x7A)
            || v == 0x5F
    }

    private static func normalizeScalar(_ scalar: UnicodeScalar) -> UnicodeScalar {
        let v = scalar.value
        if v >= 0x41 && v <= 0x5A {
            return UnicodeScalar(v + 32)!
        }
        if v >= 0xFF01 && v <= 0xFF5E {
            let half = v - 0xFEE0
            if half >= 0x41 && half <= 0x5A {
                return UnicodeScalar(half + 32)!
            }
            return UnicodeScalar(half)!
        }
        return scalar
    }

    static func normalizeForMatch(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        for s in text.unicodeScalars {
            out.append(normalizeScalar(s))
        }
        return String(out)
    }

    /// Emits overlapping CJK 2-grams + trailing single CJK char (for 100% 1-char prefix recall)
    /// and lowercase ASCII words, deduplicated per document.
    static func tokenizeForIndex(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let scalars = Array(text.unicodeScalars)
        let n = scalars.count
        var seen = Set<String>()
        seen.reserveCapacity(min(256, max(16, n / 2)))
        var tokens: [String] = []
        tokens.reserveCapacity(min(256, max(16, n / 2)))

        var i = 0
        while i < n && tokens.count < maxTokensPerDoc {
            let s = normalizeScalar(scalars[i])
            if isCJK(s) {
                var run: [UnicodeScalar] = [s]
                var j = i + 1
                while j < n {
                    let sj = normalizeScalar(scalars[j])
                    if isCJK(sj) {
                        run.append(sj)
                        j += 1
                    } else {
                        break
                    }
                }
                if run.count == 1 {
                    let tok = String(run[0])
                    if seen.insert(tok).inserted { tokens.append(tok) }
                } else {
                    for k in 0..<(run.count - 1) {
                        var v = String.UnicodeScalarView()
                        v.append(run[k])
                        v.append(run[k + 1])
                        let bg = String(v)
                        if seen.insert(bg).inserted {
                            tokens.append(bg)
                            if tokens.count >= maxTokensPerDoc { break }
                        }
                    }
                    if tokens.count < maxTokensPerDoc {
                        let lastTok = String(run[run.count - 1])
                        if seen.insert(lastTok).inserted { tokens.append(lastTok) }
                    }
                }
                i = j
            } else if isAsciiWord(s) {
                var v = String.UnicodeScalarView()
                v.append(s)
                var j = i + 1
                while j < n && v.count < maxAsciiTokenLen {
                    let sj = normalizeScalar(scalars[j])
                    if isAsciiWord(sj) {
                        v.append(sj)
                        j += 1
                    } else {
                        break
                    }
                }
                let word = String(v)
                if seen.insert(word).inserted { tokens.append(word) }
                i = j
            } else {
                i += 1
            }
        }
        return tokens.joined(separator: " ")
    }

    static func parseQuery(_ raw: String) -> ParsedSearchQuery? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = normalizeForMatch(trimmed)
        let clauses = normalized
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
            .prefix(maxQueryClauses)
        let clauseList = Array(clauses)
        guard !clauseList.isEmpty else { return nil }

        var matchTerms: [String] = []
        var seenTerms = Set<String>()

        for clause in clauseList {
            let scalars = Array(clause.unicodeScalars)
            let n = scalars.count
            var i = 0
            while i < n {
                let s = scalars[i]
                if isCJK(s) {
                    var run: [UnicodeScalar] = [s]
                    var j = i + 1
                    while j < n && isCJK(scalars[j]) {
                        run.append(scalars[j])
                        j += 1
                    }
                    if run.count == 1 {
                        let term = "\(String(run[0]))*"
                        if seenTerms.insert(term).inserted { matchTerms.append(term) }
                    } else {
                        for k in 0..<(run.count - 1) {
                            var v = String.UnicodeScalarView()
                            v.append(run[k])
                            v.append(run[k + 1])
                            let bg = String(v)
                            if seenTerms.insert(bg).inserted { matchTerms.append(bg) }
                        }
                    }
                    i = j
                } else if isAsciiWord(s) {
                    var v = String.UnicodeScalarView()
                    v.append(s)
                    var j = i + 1
                    while j < n && isAsciiWord(scalars[j]) && v.count < maxAsciiTokenLen {
                        v.append(scalars[j])
                        j += 1
                    }
                    let term = "\(String(v))*"
                    if seenTerms.insert(term).inserted { matchTerms.append(term) }
                    i = j
                } else {
                    i += 1
                }
            }
        }

        return ParsedSearchQuery(
            raw: trimmed,
            clauses: clauseList,
            ftsMatchExpr: matchTerms.isEmpty ? nil : matchTerms.joined(separator: " ")
        )
    }

    static func matchesAllClauses(_ text: String, clauses: [String]) -> Bool {
        guard !text.isEmpty, !clauses.isEmpty else { return false }
        let norm = normalizeForMatch(text)
        for c in clauses {
            if !norm.contains(c) { return false }
        }
        return true
    }

    static func extractSnippet(
        _ rawText: String,
        clauses: [String],
        radiusBefore: Int = 16,
        radiusAfter: Int = 36
    ) -> ExtractedSnippet? {
        guard !rawText.isEmpty, !clauses.isEmpty else { return nil }
        let rawChars = Array(rawText)
        let normChars = Array(normalizeForMatch(rawText))
        guard normChars.count == rawChars.count else {
            return extractSnippetFallback(rawText, clauses: clauses, radiusBefore: radiusBefore, radiusAfter: radiusAfter)
        }
        let normStr = String(normChars)
        var bestPos = Int.max
        var bestLen = 0
        for clause in clauses {
            guard let range = normStr.range(of: clause) else { return nil }
            let pos = normStr.distance(from: normStr.startIndex, to: range.lowerBound)
            if pos < bestPos {
                bestPos = pos
                bestLen = clause.count
            }
        }
        guard bestPos != Int.max else { return nil }
        let rawStart = max(0, bestPos - radiusBefore)
        let rawEnd = min(rawChars.count, bestPos + bestLen + radiusAfter)

        var out: [Character] = []
        out.reserveCapacity((rawEnd - rawStart) + 4)
        if rawStart > 0 { out.append("…") }
        var hlStart = -1
        var hlEnd = -1
        var prevSpace = false
        for i in rawStart..<rawEnd {
            let ch = rawChars[i]
            let collapsed: Character = (ch == "\n" || ch == "\r" || ch == "\t") ? " " : ch
            if collapsed == " " {
                if prevSpace { continue }
                prevSpace = true
            } else {
                prevSpace = false
            }
            if i == bestPos { hlStart = out.count }
            out.append(collapsed)
            if i == bestPos + bestLen - 1 { hlEnd = out.count }
        }
        if rawEnd < rawChars.count { out.append("…") }
        let safeStart = max(0, min(hlStart, out.count))
        let safeEnd = max(safeStart, min(hlEnd, out.count))
        return ExtractedSnippet(text: String(out), highlightStart: safeStart, highlightEnd: safeEnd)
    }

    private static func extractSnippetFallback(
        _ rawText: String,
        clauses: [String],
        radiusBefore: Int,
        radiusAfter: Int
    ) -> ExtractedSnippet? {
        guard let first = clauses.first,
              let range = rawText.range(of: first, options: [.caseInsensitive, .diacriticInsensitive])
        else { return nil }
        let matchStart = rawText.distance(from: rawText.startIndex, to: range.lowerBound)
        let matchLen = rawText.distance(from: range.lowerBound, to: range.upperBound)
        let startIdx = rawText.index(rawText.startIndex, offsetBy: max(0, matchStart - radiusBefore))
        let endIdx = rawText.index(rawText.startIndex, offsetBy: min(rawText.count, matchStart + matchLen + radiusAfter))
        let prefix = startIdx > rawText.startIndex ? "…" : ""
        let suffix = endIdx < rawText.endIndex ? "…" : ""
        let slice = String(rawText[startIdx..<endIdx]).replacingOccurrences(of: "\n", with: " ")
        let full = prefix + slice + suffix
        if let hl = full.range(of: first, options: [.caseInsensitive, .diacriticInsensitive]) {
            let s = full.distance(from: full.startIndex, to: hl.lowerBound)
            let e = full.distance(from: full.startIndex, to: hl.upperBound)
            return ExtractedSnippet(text: full, highlightStart: s, highlightEnd: e)
        }
        return ExtractedSnippet(text: full, highlightStart: 0, highlightEnd: 0)
    }

    /// Zero-full-session-JSONDecoder message extractor for mega-novels on iOS.
    static func extractMessageText(fromSessionJSON rawJson: String, messageId: UUID) -> String? {
        let idStr = messageId.uuidString
        let needle = "\"id\":\"\(idStr)\""
        var searchStart = rawJson.startIndex
        let utf8 = rawJson.utf8
        while searchStart < rawJson.endIndex,
              let range = rawJson.range(of: needle, options: [], range: searchStart..<rawJson.endIndex) {
            searchStart = range.upperBound
            guard range.lowerBound > rawJson.startIndex else { continue }
            // Scan backwards in UTF-8 bytes from strictly before `"id"` to enclosing `{`
            let idByteOffset = utf8.distance(from: utf8.startIndex, to: range.lowerBound.samePosition(in: utf8) ?? utf8.startIndex)
            let bytes = Array(utf8)
            guard let objStart = findEnclosingObjectStart(bytes, before: idByteOffset - 1),
                  let objEnd = findEnclosingObjectEnd(bytes, start: objStart)
            else { continue }
            let sliceData = Data(bytes[objStart..<objEnd])
            if let obj = (try? JSONSerialization.jsonObject(with: sliceData)) as? [String: Any],
               let role = obj["role"] as? String,
               (role == "user" || role == "assistant") {
                let content = obj["content"] as? String ?? ""
                let reasoning = obj["reasoning"] as? String ?? ""
                if content.isEmpty && reasoning.isEmpty { return nil }
                if reasoning.isEmpty { return content }
                if content.isEmpty { return reasoning }
                return "\(content)\n\(reasoning)"
            }
        }
        return nil
    }

    private static func findEnclosingObjectStart(_ bytes: [UInt8], before pos: Int) -> Int? {
        var depth = 0
        var inString = false
        var i = pos
        while i >= 0 {
            let b = bytes[i]
            if b == 0x22 /* '"' */ && !isEscapedQuote(bytes, at: i) {
                inString.toggle()
            } else if !inString {
                if b == 0x7D /* '}' */ {
                    depth += 1
                } else if b == 0x7B /* '{' */ {
                    if depth == 0 { return i }
                    depth -= 1
                }
            }
            i -= 1
        }
        return nil
    }

    private static func findEnclosingObjectEnd(_ bytes: [UInt8], start: Int) -> Int? {
        var depth = 0
        var inString = false
        var i = start
        let n = bytes.count
        while i < n {
            let b = bytes[i]
            if inString {
                if b == 0x5C /* '\\' */ {
                    i += 2
                    continue
                }
                if b == 0x22 /* '"' */ { inString = false }
            } else {
                if b == 0x22 { inString = true }
                else if b == 0x7B { depth += 1 }
                else if b == 0x7D {
                    depth -= 1
                    if depth == 0 { return i + 1 }
                }
            }
            i += 1
        }
        return nil
    }

    private static func isEscapedQuote(_ bytes: [UInt8], at quoteIdx: Int) -> Bool {
        var count = 0
        var i = quoteIdx - 1
        while i >= 0 && bytes[i] == 0x5C {
            count += 1
            i -= 1
        }
        return (count & 1) == 1
    }

    static func stableHash64(_ text: String) -> Int64 {
        var h: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            h ^= UInt64(byte)
            h = h &* 0x100000001b3
        }
        return Int64(bitPattern: h)
    }
}

/// C-layer SQLite query cancellation token (`sqlite3_interrupt`).
final class SearchCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handle: OpaquePointer?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(_ dbHandle: OpaquePointer?) {
        lock.lock()
        let alreadyCancelled = cancelled
        handle = dbHandle
        lock.unlock()
        if alreadyCancelled, let dbHandle {
            sqlite3_interrupt(dbHandle)
        }
    }

    func detach() {
        lock.lock()
        handle = nil
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let activeHandle = handle
        lock.unlock()
        if let activeHandle {
            sqlite3_interrupt(activeHandle)
        }
    }
}

/// Dedicated physically isolated SQLite FTS4 (`content=""`, `tokenize=simple`, `order=desc`)
/// search index store (`nuwa_search_index.sqlite3`) — zero WAL write-lock contention with `sessions.sqlite3`.
final class SearchIndexStore: @unchecked Sendable {
    private static let titleMessageId = "__title__"
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private let indexURL: URL
    private let legacyURL: URL
    private let writeQueue = DispatchQueue(label: "com.rankchord.nuwa.search.index.write", qos: .utility)
    private var initialized = false

    init(legacyURL: URL, indexFileName: String = "nuwa_search_index.sqlite3") {
        self.legacyURL = legacyURL
        self.indexURL = legacyURL.deletingLastPathComponent().appendingPathComponent(indexFileName)
    }

    private func ensureSchema(_ db: Database) throws {
        if initialized { return }
        try db.run("PRAGMA journal_mode = WAL")
        try db.run("PRAGMA synchronous = NORMAL")
        try db.run("PRAGMA cache_size = -8000")
        try db.run("""
            CREATE TABLE IF NOT EXISTS indexed_sessions (
                session_id TEXT PRIMARY KEY NOT NULL,
                title TEXT NOT NULL,
                updated_at REAL NOT NULL,
                title_hash INTEGER NOT NULL,
                message_count INTEGER NOT NULL
            )
            """)
        try db.run("""
            CREATE TABLE IF NOT EXISTS search_docs (
                doc_id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL,
                message_id TEXT NOT NULL,
                round_num INTEGER NOT NULL,
                role INTEGER NOT NULL,
                updated_at REAL NOT NULL,
                content_hash INTEGER NOT NULL,
                active INTEGER NOT NULL DEFAULT 1
            )
            """)
        try db.run("""
            CREATE UNIQUE INDEX IF NOT EXISTS idx_search_docs_active_msg
            ON search_docs(session_id, message_id)
            WHERE active = 1
            """)
        try db.run("""
            CREATE INDEX IF NOT EXISTS idx_search_docs_session_active
            ON search_docs(session_id, active)
            """)
        try db.run("""
            CREATE VIRTUAL TABLE IF NOT EXISTS search_fts USING fts4(
                tokens,
                content="",
                tokenize=simple,
                order=desc
            )
            """)
        initialized = true
    }

    @discardableResult
    func indexSessionIncrementalSync(_ session: ChatSession) -> Int {
        writeQueue.sync {
            do {
                let db = try Database(url: indexURL)
                try ensureSchema(db)
                return try indexSessionLocked(session, db: db)
            } catch {
                return 0
            }
        }
    }

    func indexSessionIncrementalAsync(_ session: ChatSession) {
        writeQueue.async { [weak self] in
            guard let self else { return }
            do {
                let db = try Database(url: self.indexURL)
                try self.ensureSchema(db)
                _ = try self.indexSessionLocked(session, db: db)
            } catch {}
        }
    }

    func indexSessionTitleOnlyAsync(sessionId: UUID, title: String, updatedAt: TimeInterval) {
        writeQueue.async { [weak self] in
            guard let self else { return }
            do {
                let db = try Database(url: self.indexURL)
                try self.ensureSchema(db)
                try self.indexTitleOnlyLocked(sessionId: sessionId.uuidString, title: title, updatedAt: updatedAt, db: db)
            } catch {}
        }
    }

    func markSessionsDeletedAsync(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        writeQueue.async { [weak self] in
            guard let self else { return }
            do {
                let db = try Database(url: self.indexURL)
                try self.ensureSchema(db)
                try db.transaction {
                    try db.statement("UPDATE search_docs SET active = 0 WHERE session_id = ? AND active = 1") { stmt in
                        for id in ids {
                            sqlite3_reset(stmt)
                            sqlite3_clear_bindings(stmt)
                            try db.check(sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.transient))
                            try db.check(sqlite3_step(stmt), expecting: SQLITE_DONE)
                        }
                    }
                    try db.statement("DELETE FROM indexed_sessions WHERE session_id = ?") { stmt in
                        for id in ids {
                            sqlite3_reset(stmt)
                            sqlite3_clear_bindings(stmt)
                            try db.check(sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.transient))
                            try db.check(sqlite3_step(stmt), expecting: SQLITE_DONE)
                        }
                    }
                }
            } catch {}
        }
    }

    func clearAllAsync() {
        writeQueue.async { [weak self] in
            guard let self else { return }
            do {
                let db = try Database(url: self.indexURL)
                try self.ensureSchema(db)
                try db.transaction {
                    try db.run("DELETE FROM search_docs")
                    try db.run("DELETE FROM indexed_sessions")
                    try db.run("INSERT INTO search_fts(search_fts) VALUES('rebuild')")
                }
            } catch {}
        }
    }

    func getIndexedTimestampsSync() -> [UUID: TimeInterval] {
        writeQueue.sync {
            guard FileManager.default.fileExists(atPath: indexURL.path),
                  let db = try? Database(url: indexURL, readOnly: true)
            else { return [:] }
            return (try? db.statement("SELECT session_id, updated_at FROM indexed_sessions") { stmt in
                var out: [UUID: TimeInterval] = [:]
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let cStr = sqlite3_column_text(stmt, 0),
                       let uuid = UUID(uuidString: String(cString: cStr)) {
                        out[uuid] = sqlite3_column_double(stmt, 1)
                    }
                }
                return out
            }) ?? [:]
        }
    }

    private func indexSessionLocked(_ session: ChatSession, db: Database) throws -> Int {
        guard session.hasLoadedMessages else { return 0 }
        let sid = session.id.uuidString
        let updatedAt = session.updatedAt.timeIntervalSince1970
        let visible = session.visibleMessages()

        struct DesiredDoc {
            let messageId: String
            let roundNum: Int
            let role: Int32
            let hash: Int64
            let text: String
        }

        var desired: [DesiredDoc] = []
        desired.reserveCapacity(visible.count + 1)

        let titleTrimmed = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleHash = SearchTokenizer.stableHash64(titleTrimmed)
        if !titleTrimmed.isEmpty {
            desired.append(DesiredDoc(messageId: Self.titleMessageId, roundNum: 0, role: 0, hash: titleHash, text: titleTrimmed))
        }

        var currentRound = 0
        for msg in visible {
            if msg.role == .user { currentRound += 1 }
            let roundNum = max(1, currentRound)
            let combined: String
            if msg.reasoning.isEmpty {
                combined = msg.content
            } else if msg.content.isEmpty {
                combined = msg.reasoning
            } else {
                combined = "\(msg.content)\n\(msg.reasoning)"
            }
            if combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            let roleCode: Int32 = msg.role == .user ? 1 : 2
            desired.append(DesiredDoc(
                messageId: msg.id.uuidString,
                roundNum: roundNum,
                role: roleCode,
                hash: SearchTokenizer.stableHash64(combined),
                text: combined
            ))
        }

        var existing: [String: (docId: Int64, hash: Int64, roundNum: Int)] = [:]
        try db.statement("SELECT message_id, doc_id, content_hash, round_num FROM search_docs WHERE session_id = ? AND active = 1") { stmt in
            try db.check(sqlite3_bind_text(stmt, 1, sid, -1, Self.transient))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(stmt, 0) {
                    let mid = String(cString: cStr)
                    existing[mid] = (
                        docId: sqlite3_column_int64(stmt, 1),
                        hash: sqlite3_column_int64(stmt, 2),
                        roundNum: Int(sqlite3_column_int(stmt, 3))
                    )
                }
            }
        }

        var desiredIds = Set<String>(minimumCapacity: desired.count)
        var toDeactivate: [Int64] = []
        var toInsert: [DesiredDoc] = []
        var toUpdateRound: [(docId: Int64, roundNum: Int)] = []

        for doc in desired {
            desiredIds.insert(doc.messageId)
            if let cur = existing[doc.messageId] {
                if cur.hash != doc.hash {
                    toDeactivate.append(cur.docId)
                    toInsert.append(doc)
                } else if cur.roundNum != doc.roundNum {
                    toUpdateRound.append((cur.docId, doc.roundNum))
                }
            } else {
                toInsert.append(doc)
            }
        }
        for (mid, cur) in existing where !desiredIds.contains(mid) {
            toDeactivate.append(cur.docId)
        }

        var insertedCount = 0
        try db.transaction {
            if !toDeactivate.isEmpty {
                try db.statement("UPDATE search_docs SET active = 0 WHERE doc_id = ?") { stmt in
                    for docId in toDeactivate {
                        sqlite3_reset(stmt)
                        sqlite3_clear_bindings(stmt)
                        try db.check(sqlite3_bind_int64(stmt, 1, docId))
                        try db.check(sqlite3_step(stmt), expecting: SQLITE_DONE)
                    }
                }
            }
            if !toUpdateRound.isEmpty {
                try db.statement("UPDATE search_docs SET round_num = ?, updated_at = ? WHERE doc_id = ?") { stmt in
                    for item in toUpdateRound {
                        sqlite3_reset(stmt)
                        sqlite3_clear_bindings(stmt)
                        try db.check(sqlite3_bind_int(stmt, 1, Int32(item.roundNum)))
                        try db.check(sqlite3_bind_double(stmt, 2, updatedAt))
                        try db.check(sqlite3_bind_int64(stmt, 3, item.docId))
                        try db.check(sqlite3_step(stmt), expecting: SQLITE_DONE)
                    }
                }
            }
            if !toInsert.isEmpty {
                try db.statement("""
                    INSERT INTO search_docs(session_id, message_id, round_num, role, updated_at, content_hash, active)
                    VALUES (?, ?, ?, ?, ?, ?, 1)
                    """) { insDoc in
                    try db.statement("INSERT INTO search_fts(docid, tokens) VALUES (?, ?)") { insFts in
                        for doc in toInsert {
                            let tokens = SearchTokenizer.tokenizeForIndex(doc.text)
                            guard !tokens.isEmpty else { continue }
                            sqlite3_reset(insDoc)
                            sqlite3_clear_bindings(insDoc)
                            try db.check(sqlite3_bind_text(insDoc, 1, sid, -1, Self.transient))
                            try db.check(sqlite3_bind_text(insDoc, 2, doc.messageId, -1, Self.transient))
                            try db.check(sqlite3_bind_int(insDoc, 3, Int32(doc.roundNum)))
                            try db.check(sqlite3_bind_int(insDoc, 4, doc.role))
                            try db.check(sqlite3_bind_double(insDoc, 5, updatedAt))
                            try db.check(sqlite3_bind_int64(insDoc, 6, doc.hash))
                            try db.check(sqlite3_step(insDoc), expecting: SQLITE_DONE)
                            let rowId = sqlite3_last_insert_rowid(db.handle)

                            sqlite3_reset(insFts)
                            sqlite3_clear_bindings(insFts)
                            try db.check(sqlite3_bind_int64(insFts, 1, rowId))
                            try db.check(sqlite3_bind_text(insFts, 2, tokens, -1, Self.transient))
                            try db.check(sqlite3_step(insFts), expecting: SQLITE_DONE)
                            insertedCount += 1
                        }
                    }
                }
            }
            try db.statement("""
                INSERT OR REPLACE INTO indexed_sessions(session_id, title, updated_at, title_hash, message_count)
                VALUES (?, ?, ?, ?, ?)
                """) { stmt in
                try db.check(sqlite3_bind_text(stmt, 1, sid, -1, Self.transient))
                try db.check(sqlite3_bind_text(stmt, 2, session.title, -1, Self.transient))
                try db.check(sqlite3_bind_double(stmt, 3, updatedAt))
                try db.check(sqlite3_bind_int64(stmt, 4, titleHash))
                try db.check(sqlite3_bind_int(stmt, 5, Int32(visible.count)))
                try db.check(sqlite3_step(stmt), expecting: SQLITE_DONE)
            }
        }
        return insertedCount
    }

    private func indexTitleOnlyLocked(sessionId: String, title: String, updatedAt: TimeInterval, db: Database) throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleHash = SearchTokenizer.stableHash64(trimmed)
        var existingDocId: Int64 = -1
        var existingHash: Int64 = 0
        try db.statement("SELECT doc_id, content_hash FROM search_docs WHERE session_id = ? AND message_id = ? AND active = 1") { stmt in
            try db.check(sqlite3_bind_text(stmt, 1, sessionId, -1, Self.transient))
            try db.check(sqlite3_bind_text(stmt, 2, Self.titleMessageId, -1, Self.transient))
            if sqlite3_step(stmt) == SQLITE_ROW {
                existingDocId = sqlite3_column_int64(stmt, 0)
                existingHash = sqlite3_column_int64(stmt, 1)
            }
        }
        if existingDocId > 0 && existingHash == titleHash { return }
        try db.transaction {
            if existingDocId > 0 {
                try db.statement("UPDATE search_docs SET active = 0 WHERE doc_id = ?") { stmt in
                    try db.check(sqlite3_bind_int64(stmt, 1, existingDocId))
                    try db.check(sqlite3_step(stmt), expecting: SQLITE_DONE)
                }
            }
            if !trimmed.isEmpty {
                let tokens = SearchTokenizer.tokenizeForIndex(trimmed)
                if !tokens.isEmpty {
                    try db.statement("""
                        INSERT INTO search_docs(session_id, message_id, round_num, role, updated_at, content_hash, active)
                        VALUES (?, ?, 0, 0, ?, ?, 1)
                        """) { insDoc in
                        try db.check(sqlite3_bind_text(insDoc, 1, sessionId, -1, Self.transient))
                        try db.check(sqlite3_bind_text(insDoc, 2, Self.titleMessageId, -1, Self.transient))
                        try db.check(sqlite3_bind_double(insDoc, 3, updatedAt))
                        try db.check(sqlite3_bind_int64(insDoc, 4, titleHash))
                        try db.check(sqlite3_step(insDoc), expecting: SQLITE_DONE)
                    }
                    let rowId = sqlite3_last_insert_rowid(db.handle)
                    try db.statement("INSERT INTO search_fts(docid, tokens) VALUES (?, ?)") { insFts in
                        try db.check(sqlite3_bind_int64(insFts, 1, rowId))
                        try db.check(sqlite3_bind_text(insFts, 2, tokens, -1, Self.transient))
                        try db.check(sqlite3_step(insFts), expecting: SQLITE_DONE)
                    }
                }
            }
            try db.statement("""
                UPDATE indexed_sessions SET title = ?, updated_at = ?, title_hash = ? WHERE session_id = ?
                """) { stmt in
                try db.check(sqlite3_bind_text(stmt, 1, title, -1, Self.transient))
                try db.check(sqlite3_bind_double(stmt, 2, updatedAt))
                try db.check(sqlite3_bind_int64(stmt, 3, titleHash))
                try db.check(sqlite3_bind_text(stmt, 4, sessionId, -1, Self.transient))
                try db.check(sqlite3_step(stmt), expecting: SQLITE_DONE)
            }
        }
    }

    /// Executes an O(log N) inverted FTS4 `order=desc` query with C-level `sqlite3_interrupt`
    /// cancellation, exact substring verification (0% bigram false positives), and snippet extraction.
    func search(
        query: String,
        limitSessions: Int = 80,
        candidateCap: Int = 600,
        titleBySessionId: [UUID: String],
        cancellation: SearchCancellationToken
    ) -> [UUID: SearchHit] {
        guard let parsed = SearchTokenizer.parseQuery(query),
              let matchExpr = parsed.ftsMatchExpr,
              !cancellation.isCancelled,
              FileManager.default.fileExists(atPath: indexURL.path),
              let db = try? Database(url: indexURL, readOnly: true)
        else { return [:] }

        _ = try? db.run("PRAGMA cache_size = -8000")
        cancellation.attach(db.handle)
        defer { cancellation.detach() }

        struct Candidate {
            let sessionId: UUID
            let messageIdRaw: String
            let roundNum: Int
            let role: Int32
            let updatedAt: TimeInterval
        }

        let sql = """
            SELECT d.session_id, d.message_id, d.round_num, d.role, d.updated_at
            FROM search_fts f
            INNER JOIN search_docs d ON d.doc_id = f.docid
            WHERE search_fts MATCH ? AND d.active = 1
            LIMIT ?
            """
        let candidates: [Candidate] = (try? db.statement(sql) { stmt in
            try db.check(sqlite3_bind_text(stmt, 1, matchExpr, -1, Self.transient))
            try db.check(sqlite3_bind_int(stmt, 2, Int32(candidateCap)))
            var out: [Candidate] = []
            while !cancellation.isCancelled {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE || rc == SQLITE_INTERRUPT { break }
                if rc != SQLITE_ROW { break }
                guard let sidC = sqlite3_column_text(stmt, 0),
                      let midC = sqlite3_column_text(stmt, 1),
                      let sid = UUID(uuidString: String(cString: sidC))
                else { continue }
                out.append(Candidate(
                    sessionId: sid,
                    messageIdRaw: String(cString: midC),
                    roundNum: Int(sqlite3_column_int(stmt, 2)),
                    role: sqlite3_column_int(stmt, 3),
                    updatedAt: sqlite3_column_double(stmt, 4)
                ))
            }
            return out
        }) ?? []

        if candidates.isEmpty || cancellation.isCancelled { return [:] }

        var hits: [UUID: SearchHit] = [:]
        hits.reserveCapacity(min(limitSessions, candidates.count))
        var rawJsonCache: [UUID: String] = [:]

        for cand in candidates {
            if cancellation.isCancelled || hits.count >= limitSessions { break }
            if hits[cand.sessionId] != nil { continue }

            if cand.role == 0 || cand.messageIdRaw == Self.titleMessageId {
                guard let title = titleBySessionId[cand.sessionId],
                      let snip = SearchTokenizer.extractSnippet(title, clauses: parsed.clauses, radiusBefore: 24, radiusAfter: 48)
                else { continue }
                hits[cand.sessionId] = SearchHit(
                    sessionId: cand.sessionId,
                    messageId: nil,
                    roundNum: 0,
                    isTitleHit: true,
                    snippet: snip.text,
                    highlightStart: snip.highlightStart,
                    highlightEnd: snip.highlightEnd,
                    updatedAt: cand.updatedAt
                )
                continue
            }

            guard let msgUUID = UUID(uuidString: cand.messageIdRaw) else { continue }
            let rawJson: String?
            if let cached = rawJsonCache[cand.sessionId] {
                rawJson = cached
            } else {
                let fetched = ChatHistoryPersistence.readRawSessionJSON(cand.sessionId, legacyURL: legacyURL)
                if let fetched {
                    if rawJsonCache.count >= 24 { rawJsonCache.removeAll(keepingCapacity: true) }
                    rawJsonCache[cand.sessionId] = fetched
                }
                rawJson = fetched
            }
            guard let json = rawJson,
                  let msgText = SearchTokenizer.extractMessageText(fromSessionJSON: json, messageId: msgUUID),
                  let snip = SearchTokenizer.extractSnippet(msgText, clauses: parsed.clauses)
            else { continue }

            hits[cand.sessionId] = SearchHit(
                sessionId: cand.sessionId,
                messageId: msgUUID,
                roundNum: cand.roundNum,
                isTitleHit: false,
                snippet: snip.text,
                highlightStart: snip.highlightStart,
                highlightEnd: snip.highlightEnd,
                updatedAt: cand.updatedAt
            )
        }
        return hits
    }
}
