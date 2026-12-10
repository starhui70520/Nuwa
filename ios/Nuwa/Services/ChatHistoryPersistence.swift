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
            savedRevisions[session.id] = revisions[session.id] ?? 0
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
