/// 模块职责：Nuwa 聊天历史 SQLite WAL 持久化引擎（`ChatHistoryPersistence`）与物理隔离的百万级消息倒排全文检索引擎（`SearchTokenizer` / `SearchIndexStore`），提供旧版 `sessions.json` 自动抢救迁移、元数据目录表（`session_catalog`）双线程分批极速冷启动加载、基于 64 位修订号的增量落盘、预写删除清理日志（`history_cleanup`）以及零主库锁竞争的 CJK 二元分词 FTS4 搜索。
/// 调用链与依赖：主库实例由 `ChatStore` 的串行持久化队列独占持有；`SearchIndexStore` 维护独立的 `nuwa_search_index.sqlite3` 并通过 `SearchCancellationToken` 支持 `sqlite3_interrupt` C 层毫秒级查询打断；依赖 `HistoryRecord`、`HistoryCleanup`、`ContextCompaction` 与 `SessionCatalogDecoder`。
/// 核心约束与不变量：`ChatHistoryPersistence` 实例方法严禁跨线程并发调用；内存中对未激活会话仅保留轻量目录元数据与 8 字节 `savedRevisions` 以消除 4GB 设备双倍内存峰值（流式中途检查点写入必须通过 `forcedDirtyIDs` 清除 `savedRevisions` 以确保终态必落盘）；物理删除本地附件前必须在同一 SQLite 事务内写入 `history_cleanup` 且在扫描引用时确认全表 JSON 完整未损坏，杜绝因单行损坏误删仍在使用的附件。

import Foundation
import SQLite3

/// 由 `ChatStore` 串行持久化队列独占持有的会话历史 SQLite 存储与生命周期管理器。
final class ChatHistoryPersistence {
    /// Every varying field of ChatSession.metadataOnly except the dictionary key.
    /// Keep exact equality, without storing empty message and compaction state
    /// in both the committed and pending dictionaries for every catalog row.
    private struct SavedMetadata: Equatable {
        let title: String
        let rootMessageId: UUID?
        let createdAt: Date
        let updatedAt: Date
        let pinnedAt: Date?
        let isPinned: Bool

        init(_ session: ChatSession) {
            title = session.title
            rootMessageId = session.rootMessageId
            createdAt = session.createdAt
            updatedAt = session.updatedAt
            pinnedAt = session.pinnedAt
            isPinned = session.isPinned
        }
    }

    private var savedMetadata: [UUID: SavedMetadata] = [:]
    /// Tracks only a lightweight 8-byte revision per resident session instead of retaining a full
    /// duplicate copy of every loaded mega-conversation in RAM (prevents 2x memory spike on 4GB devices).
    private var savedRevisions: [UUID: UInt64] = [:]

    /// 冷启动目录解码并发策略：低内存（≤4GB）或单核设备走串行解码，高配多核设备采用双 Worker 有界并发解码。
    enum CatalogDecoding: Int {
        case serial = 1
        case paired = 2

        static func preferred(
            constrainedMemory: Bool = ChatMemoryBudget.isConstrainedDevice,
            activeProcessors: Int = ProcessInfo.processInfo.activeProcessorCount
        ) -> CatalogDecoding {
            constrainedMemory || activeProcessors < 2 ? .serial : .paired
        }
    }

    let catalogDecoding: CatalogDecoding

    init(catalogDecoding: CatalogDecoding = .preferred()) {
        self.catalogDecoding = catalogDecoding
    }

    /// SQLite and all fallback reads stay on the persistence queue. A worker
    /// receives only an immutable copy of metadata, never SQLite-owned memory.
    private struct CatalogRow: Sendable {
        let key: String?
        let data: Data?

        func decode(using decoder: JSONDecoder) -> ChatSession? {
            autoreleasepool {
                guard let data, let session = SessionCatalogDecoder.decode(data)
                    ?? (try? decoder.decode(HistoryRecord.self, from: data).session.metadataOnly) else { return nil }
                // A valid blob under the wrong UUID would hide its own session
                // and duplicate another row. Recover via the durable payload.
                if let key, let id = UUID(uuidString: key), id != session.id { return nil }
                return session
            }
        }
    }

    /// Synchronous, bounded fork/join. Each worker uses its own decoder. Only
    /// the finished arrays are shared, published under lock, then read in order
    /// after concurrentPerform rejoins both workers.
    private final class CatalogBatch: @unchecked Sendable {
        private let rows: [CatalogRow]
        private let lock = NSLock()
        private var finished: [[ChatSession?]] = [[], []]

        init(rows: [CatalogRow]) { self.rows = rows }

        func decode() -> [[ChatSession?]] {
            DispatchQueue.concurrentPerform(iterations: 2) { worker in
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let start = worker * rows.count / 2
                let end = (worker + 1) * rows.count / 2
                var local: [ChatSession?] = []
                local.reserveCapacity(end - start)
                for index in start..<end {
                    local.append(rows[index].decode(using: decoder))
                }
                lock.lock()
                finished[worker] = local
                lock.unlock()
            }
            return finished
        }
    }

    /// 打开或首次迁移初始化会话数据库（自动从旧版 `sessions.json` 逐条抢救去重升迁至 v1 表结构，校验并增量修复 `session_catalog` 触发器缓存，最后流式分批解码全部会话轻量目录元数据）。
    func load(legacyURL: URL, phase: ((String) -> Void)? = nil) throws -> [ChatSession] {
        let db = try Database(url: Self.databaseURL(for: legacyURL))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let version = try db.statement("PRAGMA user_version") { statement in
            try db.check(sqlite3_step(statement), expecting: SQLITE_ROW)
            return sqlite3_column_int(statement, 0)
        }

        try db.run("""
            CREATE TABLE IF NOT EXISTS image_memory (
                session TEXT NOT NULL, message TEXT NOT NULL, attachment TEXT NOT NULL,
                owner TEXT NOT NULL, sharing TEXT NOT NULL, character TEXT NOT NULL,
                note BLOB NOT NULL, PRIMARY KEY(session, message, attachment)
            )
            """)
        try db.run("CREATE INDEX IF NOT EXISTS image_scope ON image_memory(owner, sharing, character)")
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
        try db.run("CREATE TABLE IF NOT EXISTS history_cleanup (id TEXT PRIMARY KEY NOT NULL, manifest BLOB NOT NULL)")

        try db.run("""
            CREATE TRIGGER IF NOT EXISTS erase_image_memory AFTER DELETE ON sessions
            BEGIN DELETE FROM image_memory WHERE session = OLD.id; END
            """)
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
            phase?("schema")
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
            phase?("catalog_check")
            try db.statement("""
                INSERT OR REPLACE INTO session_catalog (id, metadata)
                SELECT id, json_set(json_remove(CAST(payload AS TEXT), '$.messages', '$.compactions', '$.compactionsUpdatedAt', '$.compactionRetry', '$.autoCompact', '$.fixedMemories', '$.fixedMemoriesUpdatedAt'), '$.messages', json('[]'))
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
        phase?("catalog_repair")
        var corruptCatalogSkipped = 0
        let loaded: [ChatSession] = try db.statement("SELECT id, metadata FROM session_catalog") { statement in
            var sessions: [ChatSession] = []
            var batch: [CatalogRow] = []
            var batchBytes = 0
            let maxBytes = 512 * 1024
            let maxRows = 1_024

            func append(_ session: ChatSession?, key: String?) {
                if let session {
                    sessions.append(session)
                } else if let key, let id = UUID(uuidString: key),
                          let restored = try? Self.readSession(id, from: db) {
                    sessions.append(restored.metadataOnly)
                } else {
                    corruptCatalogSkipped += 1
                }
            }

            func consume() {
                guard !batch.isEmpty else { return }
                if batch.count < 256 {
                    for row in batch { append(row.decode(using: decoder), key: row.key) }
                } else {
                    var offset = 0
                    for chunk in CatalogBatch(rows: batch).decode() {
                        for session in chunk {
                            append(session, key: batch[offset].key)
                            offset += 1
                        }
                    }
                }
                batch.removeAll(keepingCapacity: true)
                batchBytes = 0
            }

            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE {
                    consume()
                    return sessions
                }
                try db.check(result, expecting: SQLITE_ROW)
                let count = Int(sqlite3_column_bytes(statement, 1))
                if batchBytes + count >= maxBytes { consume() }
                let row = CatalogRow(
                    key: sqlite3_column_text(statement, 0).map { String(cString: $0) },
                    data: sqlite3_column_blob(statement, 1).map { Data(bytes: $0, count: count) }
                )
                if catalogDecoding == .serial || count >= maxBytes {
                    append(row.decode(using: decoder), key: row.key)
                } else {
                    batch.append(row)
                    batchBytes += count
                    if batch.count >= maxRows { consume() }
                }
            }
        }
        phase?("catalog_read_decode")
        if corruptCatalogSkipped > 0 {
            let skipped = corruptCatalogSkipped
            Task { @MainActor in
                AppLogStore.shared.record(.warn, source: "chatPersistence.load", message: "Skipped \(skipped) unreadable session_catalog row(s)")
            }
        }
        // The schema version prevents re-importing the old snapshot even if cleanup fails.
        try? FileManager.default.removeItem(at: legacyURL)
        // Avoid materializing a second full (UUID, ChatSession) tuple array on launch.
        savedMetadata = Dictionary(loaded.lazy.map { ($0.id, SavedMetadata($0)) }, uniquingKeysWith: { first, _ in first })
        savedRevisions = [:]
        phase?("metadata_cache")
        return loaded
    }

    /// 基于会话元数据相等性与 64 位内容修订号（`revisions`）筛选变更集，在单个 `BEGIN IMMEDIATE` 事务内增量写入 `sessions` 与 `session_catalog`（支持直接透传已校验 CRC 的归档暂存原始切片）。
    func save(
        _ sessions: [ChatSession],
        revisions: [UUID: UInt64],
        forcedDirtyIDs: Set<UUID> = [],
        inheritedImages: [UUID: [ImageMemoryNote]] = [:],
        legacyURL: URL,
        archivePayload: ((UUID) throws -> Data?)? = nil
    ) throws {
        let next = Dictionary(sessions.lazy.map { ($0.id, SavedMetadata($0)) }, uniquingKeysWith: { _, latest in latest })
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
                try write(changed, removing: removed, to: db, updateCatalog: true, archivePayload: archivePayload)
                // The branch and its owner records become visible together. A subsequent
                // checkpoint must never restore an old grant, alias, or deleted photograph.
                if !inheritedImages.isEmpty {
                    for branch in changed where savedMetadata[branch.id] == nil {
                        guard let notes = inheritedImages[branch.id] else { continue }
                        let byMessage = Dictionary(branch.messages.map { ($0.id, $0) },
                                                   uniquingKeysWith: { first, _ in first })
                        for note in notes where note.key.session == branch.id {
                            guard let source = byMessage[note.key.message], source.role == .user,
                                  source.files.contains(where: note.matches) else { continue }
                            guard !note.owner.isEmpty, !note.visibility.shared else { throw ImageMemoryError.changed }
                            try Self.writeImageNote(note, in: db)
                        }
                    }
                }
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

    /// 在删除会话的同一主库事务中收集被删会话引用的全部本地附件文件名并持久化写入 `history_cleanup` 待清理清单，确保提交后再安全推进物理文件与二级索引清理。
    func commitDeletion(
        sessionIDs: Set<UUID>, clearAll: Bool, localFileNames: Set<String>, legacyURL: URL
    ) throws -> HistoryCleanup {
        let db = try Database(url: Self.databaseURL(for: legacyURL))
        var work = HistoryCleanup(sessionIDs: sessionIDs, localFileNames: localFileNames, clearAll: clearAll)
        try db.transaction {
            if clearAll {
                try db.statement("SELECT id FROM sessions") { stmt in
                    while true {
                        let code = sqlite3_step(stmt)
                        if code == SQLITE_DONE { break }
                        try db.check(code, expecting: SQLITE_ROW)
                        if let text = sqlite3_column_text(stmt, 0), let id = UUID(uuidString: String(cString: text)) {
                            work.sessionIDs.insert(id)
                        }
                    }
                }
                work.localFileNames.formUnion(try Self.referencedFiles(db))
                try db.run("DELETE FROM sessions")
                try db.run("DELETE FROM session_catalog")
            } else {
                // Even an unloaded session may be the final owner of a file.
                work.localFileNames.formUnion(try Self.referencedFiles(db, only: sessionIDs))
                try write([], removing: Array(sessionIDs), to: db)
            }
            let data = try JSONEncoder().encode(work)
            try db.statement("INSERT INTO history_cleanup (id, manifest) VALUES (?, ?)") { stmt in
                try db.check(sqlite3_bind_text(stmt, 1, work.id.uuidString, -1, Self.transient))
                try data.withUnsafeBytes { raw in
                    try db.check(sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), Self.transient))
                }
                try db.check(sqlite3_step(stmt), expecting: SQLITE_DONE)
            }
        }
        for id in work.sessionIDs {
            savedMetadata.removeValue(forKey: id)
            savedRevisions.removeValue(forKey: id)
        }
        return work
    }

    private static func referencedFiles(_ db: Database, only ids: Set<UUID>? = nil) throws -> Set<String> {
        if ids?.isEmpty == true { return [] }
        let filter = ids == nil ? "" : "WHERE s.id = ?"
        return try db.statement("""
            SELECT DISTINCT CASE WHEN f.type = 'object' THEN json_extract(f.value, '$.localFileName') END
            FROM sessions s,
                 json_each(CASE WHEN json_valid(CAST(s.payload AS TEXT)) THEN CAST(s.payload AS TEXT) ELSE '{}' END, '$.messages') m,
                 json_each(CASE WHEN m.type = 'object' THEN m.value ELSE '{}' END, '$.files') f
            \(filter)
            """) { stmt in
            var files = Set<String>()
            func collect() throws {
                while true {
                    let code = sqlite3_step(stmt)
                    if code == SQLITE_DONE { return }
                    try db.check(code, expecting: SQLITE_ROW)
                    if let text = sqlite3_column_text(stmt, 0) {
                        let bytes = UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(stmt, 0)))
                        files.insert(String(decoding: bytes, as: UTF8.self))
                    }
                }
            }
            if let ids {
                for id in ids {
                    try db.check(sqlite3_reset(stmt))
                    try db.check(sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.transient))
                    try collect()
                }
            } else {
                try collect()
            }
            return files
        }
    }

    /// 扫描当前主库所有存活会话仍在引用的本地附件文件名全集（若检测到任何一行 JSON 载荷损坏则抛出异常中止物理垃圾回收，宁留孤儿文件绝不误删有效附件）。
    func referencedLocalFiles(legacyURL: URL) throws -> Set<String> {
        let db = try Database(url: Self.databaseURL(for: legacyURL))
        // A damaged payload may still own an attachment. Do not authorize
        // physical deletion from an incomplete reference scan.
        try db.statement("""
            SELECT 1 FROM sessions
            WHERE CASE WHEN json_valid(CAST(payload AS TEXT))
                       THEN COALESCE(json_type(CAST(payload AS TEXT), '$.messages'), '') != 'array'
                       ELSE 1 END
            LIMIT 1
            """) { stmt in
            let code = sqlite3_step(stmt)
            guard code != SQLITE_ROW else { throw CocoaError(.fileReadCorruptFile) }
            try db.check(code, expecting: SQLITE_DONE)
        }
        return try Self.referencedFiles(db)
    }

    /// 读取待重放的 `history_cleanup` 任务队列，并自动剔除已被重新导入或仍被当前存活会话引用的会话 ID 与附件文件名。
    func pendingCleanup(legacyURL: URL) throws -> [HistoryCleanup] {
        let db = try Database(url: Self.databaseURL(for: legacyURL))
        var pending = try db.statement("SELECT manifest FROM history_cleanup ORDER BY rowid") { stmt in
            var pending: [HistoryCleanup] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { return pending }
                try db.check(code, expecting: SQLITE_ROW)
                guard let bytes = sqlite3_column_blob(stmt, 0) else { throw CocoaError(.fileReadCorruptFile) }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
                pending.append(try JSONDecoder().decode(HistoryCleanup.self, from: data))
            }
        }
        if !pending.isEmpty {
            let surviving = Set(savedMetadata.keys)
            let inUse = pending.contains { !$0.localFileNames.isEmpty } ? try Self.referencedFiles(db) : []
            for i in pending.indices {
                pending[i].sessionIDs.subtract(surviving)
                pending[i].localFileNames.subtract(inUse)
            }
        }
        return pending
    }

    /// 在物理文件与关联二级库清理完毕后，从 `history_cleanup` 表移除对应任务记录。
    func acknowledgeCleanup(_ id: UUID, legacyURL: URL) throws {
        let db = try Database(url: Self.databaseURL(for: legacyURL))
        try db.statement("DELETE FROM history_cleanup WHERE id = ?") { stmt in
            try db.check(sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.transient))
            try db.check(sqlite3_step(stmt), expecting: SQLITE_DONE)
        }
    }

    /// 以 `PASSIVE` 非阻塞模式对主会话库执行 WAL 检查点刷盘。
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

    /// 仅保留当前单驻留活跃会话的已保存修订号（配合内存卸载释放其余会话的修订号条目）。
    func retainSavedRevision(for id: UUID?) {
        if let id, let rev = savedRevisions[id] {
            savedRevisions = [id: rev]
        } else {
            savedRevisions.removeAll(keepingCapacity: false)
        }
    }

    /// 全局批量更新或禁用所有磁盘会话的上下文压缩开关与压缩跨度（当用户在隐私设置中关闭外部压缩授权时调用）。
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
                       OR json_type(CAST(payload AS TEXT), '$.compactionRetry') IS NOT NULL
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
                                try db.check(sqlite3_step(readStmt), expecting: SQLITE_ROW)
                                guard let bytes = sqlite3_column_blob(readStmt, 0) else { throw CocoaError(.fileReadCorruptFile) }
                                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(readStmt, 0)))
                                var session = try decoder.decode(HistoryRecord.self, from: data).session
                                let res = ContextCompaction.disableAllSpans(in: session.compactions)
                                if session.autoCompact == true || res.disabledCount > 0 || session.compactionRetry != nil {
                                    session.autoCompact = false
                                    session.compactionRetry = nil
                                    if res.disabledCount > 0 {
                                        session.compactions = res.spans
                                        session.compactionsUpdatedAt = now
                                    }
                                    let encoded = try encoder.encode(HistoryRecord(session))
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

    /// 按需从只读连接加载单个会话的完整消息树与压缩跨度，并登记其初始驻留修订号。
    func loadSession(_ id: UUID, revision: UInt64, legacyURL: URL) throws -> ChatSession {
        let session = try Self.withSessionLoader(legacyURL: legacyURL) { read in try read(id) }
        savedRevisions = [id: revision]
        return session
    }

    /// 打开只读数据库连接（可选开启一致性读事务快照供全量导出使用），向闭包提供按 ID 读取完整归一化会话的加载器。
    static func withSessionLoader<T>(
        legacyURL: URL, consistentSnapshot: Bool = false,
        _ body: ((_ id: UUID) throws -> ChatSession) throws -> T
    ) throws -> T {
        let db = try Database(url: databaseURL(for: legacyURL), readOnly: true)
        if consistentSnapshot { try db.run("BEGIN") }
        defer { if consistentSnapshot { try? db.run("ROLLBACK") } }
        return try body { id in try readSession(id, from: db) }
    }

    static func readRawSessionJSON(_ id: UUID, legacyURL: URL) -> String? {
        guard let db = try? Database(url: databaseURL(for: legacyURL), readOnly: true) else { return nil }
        return readRawSessionJSON(id, from: db)
    }

    fileprivate static func readRawSessionJSON(_ id: UUID, from db: Database) -> String? {
        try? db.statement("SELECT payload FROM sessions WHERE id = ?") { statement in
            try db.check(sqlite3_bind_text(statement, 1, id.uuidString, -1, transient))
            guard sqlite3_step(statement) == SQLITE_ROW,
                  let bytes = sqlite3_column_blob(statement, 0)
            else { return nil }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
            return String(data: data, encoding: .utf8)
        }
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
                return restored(try decoder.decode(HistoryRecord.self, from: data).session)
            }
        }
    }

    private static func restored(_ session: ChatSession) -> ChatSession {
        var restored = session
        restored.ensureTreeNormalized()
        restored.compactions = restored.compactions?.map(ContextCompaction.withCurrentEstimate)
        for index in restored.messages.indices where restored.messages[index].isStreaming {
            restored.messages[index].status = .stopped
        }
        return restored
    }

    fileprivate static func databaseURL(for legacyURL: URL) -> URL {
        legacyURL.deletingPathExtension().appendingPathExtension("sqlite3")
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func write(
        _ changed: [ChatSession], removing: [UUID], to db: Database, updateCatalog: Bool = false,
        archivePayload: ((UUID) throws -> Data?)? = nil
    ) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let transient = Self.transient

        // UPSERT avoids the implicit DELETE of REPLACE on connections with recursive triggers.
        let hasNotes = try db.statement("SELECT 1 FROM image_memory LIMIT 1") { sqlite3_step($0) == SQLITE_ROW }
        try db.statement("INSERT INTO sessions (id, payload) VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET payload = excluded.payload") { statement in
            for record in changed {
                try autoreleasepool {
                    let data: Data
                    if record.hasLoadedMessages {
                        data = try encoder.encode(HistoryRecord(record))
                    } else if let staged = try archivePayload?(record.id) {
                        // Already encoded with the same date strategy and CRC-checked
                        // by the archive reader. The surrounding transaction is unchanged.
                        data = staged
                    } else {
                        let original: ChatSession
                        do {
                            original = try Self.readSession(record.id, from: db)
                        } catch {
                            // A strict archive transaction must not commit an empty catalog shell.
                            if archivePayload != nil { throw error }
                            let sid = record.id.uuidString
                            Task { @MainActor in
                                AppLogStore.shared.record(.warn, source: "chatPersistence.write", message: "Preserved original payload for unreadable metadata-only session \(sid)")
                            }
                            return
                        }
                        var loaded = original
                        loaded.applyMetadata(from: record)
                        data = try encoder.encode(HistoryRecord(loaded))
                    }
                    if hasNotes {
                        let notes = try Self.imageNotes(in: db, session: record.id, owner: "", character: nil)
                        if !notes.isEmpty {
                            let source: ChatSession
                            if record.hasLoadedMessages { source = record }
                            else {
                                let decoder = JSONDecoder()
                                decoder.dateDecodingStrategy = .iso8601
                                source = try decoder.decode(HistoryRecord.self, from: data).session
                            }
                            let messages = Dictionary(source.messages.lazy.filter { $0.role == .user && !$0.files.isEmpty }
                                .map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                            for note in notes where messages[note.key.message]?.files.contains(where: note.matches) != true {
                                try Self.removeImageNote(note.key, in: db)
                            }
                        }
                    }
                    try db.check(sqlite3_bind_text(statement, 1, record.id.uuidString, -1, transient))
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
                    let data = try encoder.encode(HistoryRecord(session.metadataOnly))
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

    /// 轻量级 SQLite3 C API RAII 连接封装（5 秒忙碌等待超时，支持预编译语句自动 `finalize` 与 `BEGIN IMMEDIATE` 显式事务回滚）。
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

/// 全文搜索单条会话命中结果（含匹配消息 ID、轮次号、是否为标题命中及带高亮区间的上下文摘要片段）。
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

/// 经全角转半角、大小写折叠与 CJK 二元切分后的结构化搜索查询表达式。
struct ParsedSearchQuery: Equatable, Sendable {
    let raw: String
    let clauses: [String]
    let ftsMatchExpr: String?
}

/// 从匹配正文中截取出的单行预览摘要及首处命中词的高亮字符起止下标。
struct ExtractedSnippet: Equatable, Sendable {
    let text: String
    let highlightStart: Int
    let highlightEnd: Int
}

/// 面向中英混合长文本的零外部依赖搜索分词、FTS4 查询编译、高亮片段抽取及免整包反序列化单消息 JSON 提取器。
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
        // ASCII lowercasing is identical to normalizeScalar on this subset.
        // Preserve the scalar path for mixed scripts and full-width forms.
        if text.utf8.allSatisfy({ $0 < 0x80 }) { return text.lowercased() }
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

    /// 将用户输入查询词拆分为最多 8 个空白分隔子句并编译为 SQLite FTS4 `MATCH` 布尔前缀/二元语法表达式。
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
        // Most titles in a large history are misses. Do not expand them into
        // two Character buffers per keystroke before rejecting the first clause.
        let normStr = normalizeForMatch(rawText)
        guard let first = clauses.first, let firstRange = normStr.range(of: first) else { return nil }
        let rawChars = Array(rawText)
        guard normStr.count == rawChars.count else {
            return extractSnippetFallback(rawText, clauses: clauses, radiusBefore: radiusBefore, radiusAfter: radiusAfter)
        }
        var bestPos = normStr.distance(from: normStr.startIndex, to: firstRange.lowerBound)
        var bestLen = first.count
        for clause in clauses.dropFirst() {
            guard let range = normStr.range(of: clause) else { return nil }
            let pos = normStr.distance(from: normStr.startIndex, to: range.lowerBound)
            if pos < bestPos {
                bestPos = pos
                bestLen = clause.count
            }
        }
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

    /// 计算字符串 UTF-8 字节序列的确定性 64 位 FNV-1a 哈希值（跨进程稳定，绝不随 Swift `Hasher` 随机种子变化）。
    static func stableHash64(_ text: String) -> Int64 {
        var h: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            h ^= UInt64(byte)
            h = h &* 0x100000001b3
        }
        return Int64(bitPattern: h)
    }
}

/// 线程安全的 SQLite C 层查询中断令牌：在锁保护下绑定连接句柄并调用 `sqlite3_interrupt`，保证 `detach()` 解除绑定后数据库关闭绝不发生悬垂指针访问。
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
        // detach() must not close the database between the pointer read and interrupt.
        if let handle { sqlite3_interrupt(handle) }
        lock.unlock()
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

    /// One transaction per bounded batch, preserving the old single-request API.
    /// A failed row or cancellation rolls back the entire batch, including timestamps.
    func indexSessionsIncrementalSync(_ sessions: [ChatSession]) throws -> Int {
        try writeQueue.sync { try indexBatchLocked(sessions) { $0 } }
    }

    @discardableResult
    func indexSessionIncrementalSync(_ session: ChatSession) -> Int {
        (try? indexSessionsIncrementalSync([session])) ?? 0
    }

    func indexSessionIncrementalAsync(_ session: ChatSession) {
        writeQueue.async { [weak self] in
            _ = try? self?.indexBatchLocked([session], load: { $0 })
        }
    }

    /// Backfill from committed rows. Use one payload connection and one index transaction
    /// for a small burst, while retaining only one fully decoded conversation at a time.
    @discardableResult
    func backfillSessionsSync(_ ids: ArraySlice<UUID>) throws -> Int {
        try writeQueue.sync {
            try ChatHistoryPersistence.withSessionLoader(legacyURL: legacyURL) { read in
                try indexBatchLocked(ids) { id in try? read(id) }
            }
        }
    }

    private func indexBatchLocked<Batch: Collection>(
        _ items: Batch, load: (Batch.Element) -> ChatSession?
    ) throws -> Int {
        guard !items.isEmpty else { return 0 }
        try Task.checkCancellation()
        let db = try Database(url: indexURL)
        try ensureSchema(db)
        var inserted = 0
        try db.transaction {
            for item in items {
                try Task.checkCancellation()
                inserted += try autoreleasepool {
                    guard let session = load(item) else { return 0 }
                    return try indexSessionLocked(session, db: db)
                }
            }
            try Task.checkCancellation()
        }
        return inserted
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

    /// Contentless FTS4 cannot rebuild from deleted documents. Drop the old token
    /// table when clearing all history, then lazily recreate it for new sessions.
    func removeCommittedSessions(_ ids: Set<UUID>, clearAll: Bool) throws {
        try writeQueue.sync {
            let db = try Database(url: indexURL)
            try ensureSchema(db)
            try db.transaction {
                if clearAll {
                    try db.run("DELETE FROM search_docs")
                    try db.run("DELETE FROM indexed_sessions")
                    try db.run("DROP TABLE search_fts")
                } else {
                    for sql in ["DELETE FROM search_docs WHERE session_id = ?", "DELETE FROM indexed_sessions WHERE session_id = ?"] {
                        try db.statement(sql) { stmt in
                            for id in ids {
                                sqlite3_reset(stmt)
                                try db.check(sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.transient))
                                try db.check(sqlite3_step(stmt), expecting: SQLITE_DONE)
                            }
                        }
                    }
                }
            }
            if clearAll {
                initialized = false
                try ensureSchema(db)
            }
        }
    }

    func getIndexedTimestampsSync(for ids: [UUID]? = nil) -> [UUID: TimeInterval] {
        writeQueue.sync {
            guard ids?.isEmpty != true, FileManager.default.fileExists(atPath: indexURL.path),
                  let db = try? Database(url: indexURL, readOnly: true)
            else { return [:] }
            let predicate = ids.map { " WHERE session_id IN (" + Array(repeating: "?", count: $0.count).joined(separator: ",") + ")" } ?? ""
            return (try? db.statement("SELECT session_id, updated_at FROM indexed_sessions" + predicate) { stmt in
                if let ids {
                    for (i, id) in ids.enumerated() {
                        try db.check(sqlite3_bind_text(stmt, Int32(i + 1), id.uuidString, -1, Self.transient))
                    }
                }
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
                UPDATE indexed_sessions SET title = ?, title_hash = ? WHERE session_id = ?
                """) { stmt in
                // updated_at records the last complete body index, not the latest rename.
                try db.check(sqlite3_bind_text(stmt, 1, title, -1, Self.transient))
                try db.check(sqlite3_bind_int64(stmt, 2, titleHash))
                try db.check(sqlite3_bind_text(stmt, 3, sessionId, -1, Self.transient))
                try db.check(sqlite3_step(stmt), expecting: SQLITE_DONE)
            }
        }
    }

    /// Stream candidates in FTS posting order until enough distinct, verified
    /// sessions have matched. A long conversation can occupy many consecutive
    /// postings; stopping after a fixed number of rows loses older conversations.
    func search(
        query: String,
        limitSessions: Int = 80,
        titleBySessionId: [UUID: String],
        cancellation: SearchCancellationToken
    ) -> [UUID: SearchHit] {
        guard limitSessions > 0,
              let parsed = SearchTokenizer.parseQuery(query),
              let matchExpr = parsed.ftsMatchExpr,
              !cancellation.isCancelled,
              FileManager.default.fileExists(atPath: indexURL.path),
              let db = try? Database(url: indexURL, readOnly: true)
        else { return [:] }

        _ = try? db.run("PRAGMA cache_size = -8000")
        cancellation.attach(db.handle)
        defer { cancellation.detach() }

        // ChatStore already checks all live titles. Avoid duplicate title candidates
        // when the caller wants body hits only.
        let filter = titleBySessionId.isEmpty ? "AND d.role <> 0" : ""
        let sql = """
            SELECT d.session_id, d.message_id, d.round_num, d.role, d.updated_at
            FROM search_fts f
            INNER JOIN search_docs d ON d.doc_id = f.docid
            WHERE search_fts MATCH ? AND d.active = 1 \(filter)
            ORDER BY f.docid DESC
            """
        let sourceURL = ChatHistoryPersistence.databaseURL(for: legacyURL)
        let source = try? Database(url: sourceURL, readOnly: true)
        var cachedID: UUID?
        var cachedPayload: String?
        var hits: [UUID: SearchHit] = [:]
        do {
            try db.statement(sql) { stmt in
                try db.check(sqlite3_bind_text(stmt, 1, matchExpr, -1, Self.transient))
                while hits.count < limitSessions, !cancellation.isCancelled {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE || rc == SQLITE_INTERRUPT { break }
                    try db.check(rc, expecting: SQLITE_ROW)
                    guard let sidText = sqlite3_column_text(stmt, 0),
                          let sid = UUID(uuidString: String(cString: sidText)),
                          hits[sid] == nil else { continue }
                    // Release Foundation temporaries even on a long sequence of false positives.
                    autoreleasepool {
                        let titleHit = sqlite3_column_int(stmt, 3) == 0
                        let messageID: UUID?
                        let snippet: ExtractedSnippet
                        if titleHit {
                            guard let title = titleBySessionId[sid],
                                  let text = SearchTokenizer.extractSnippet(
                                      title, clauses: parsed.clauses, radiusBefore: 24, radiusAfter: 48
                                  ) else { return }
                            messageID = nil
                            snippet = text
                        } else {
                            guard let source, let mid = sqlite3_column_text(stmt, 1),
                                  let uuid = UUID(uuidString: String(cString: mid)) else { return }
                            if cachedID != sid {
                                // One raw payload at a time even if every match is a long novel.
                                cachedPayload = nil
                                cachedID = sid
                                cachedPayload = ChatHistoryPersistence.readRawSessionJSON(sid, from: source)
                            }
                            guard let payload = cachedPayload, !cancellation.isCancelled,
                                  let body = SearchTokenizer.extractMessageText(fromSessionJSON: payload, messageId: uuid),
                                  let text = SearchTokenizer.extractSnippet(body, clauses: parsed.clauses) else { return }
                            messageID = uuid
                            snippet = text
                        }
                        hits[sid] = SearchHit(
                            sessionId: sid,
                            messageId: messageID,
                            roundNum: Int(sqlite3_column_int(stmt, 2)),
                            isTitleHit: titleHit,
                            snippet: snippet.text,
                            highlightStart: snippet.highlightStart,
                            highlightEnd: snippet.highlightEnd,
                            updatedAt: sqlite3_column_double(stmt, 4)
                        )
                    }
                }
            }
        } catch {
            return [:]
        }
        return cancellation.isCancelled ? [:] : hits
    }
}


// A note never enters session JSON, ZIPs, markdown, search or the iCloud archive.
// Reads and writes use the same queue and transaction boundary as the source transcript.
extension ChatHistoryPersistence {
    private static func bind(_ values: [String], to stmt: OpaquePointer, in db: Database) throws {
        for (idx, value) in values.enumerated() {
            try db.check(sqlite3_bind_text(stmt, Int32(idx + 1), value, -1, transient))
        }
    }

    private static func removeImageNote(_ key: ImageMemoryKey, in db: Database) throws {
        try db.statement("DELETE FROM image_memory WHERE session=? AND message=? AND attachment=?") { stmt in
            try bind(key.fields, to: stmt, in: db)
            try db.check(sqlite3_step(stmt), expecting: SQLITE_DONE)
        }
    }

    private static func imageNotes(in db: Database, session: UUID, owner: String, character: String?) throws -> [ImageMemoryNote] {
        try db.statement("""
            SELECT note FROM image_memory WHERE session=? OR
             (owner=? AND owner<>'' AND (sharing='user' OR (sharing='character' AND character=? AND character<>'')))
            """) { stmt in
            try bind([session.uuidString, owner, character ?? ""], to: stmt, in: db)
            var result = [ImageMemoryNote]()
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { return result }
                try db.check(code, expecting: SQLITE_ROW)
                guard let bytes = sqlite3_column_blob(stmt, 0) else { throw CocoaError(.fileReadCorruptFile) }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
                result.append(try JSONDecoder().decode(ImageMemoryNote.self, from: data))
            }
        }
    }

    func imageNotes(session: UUID, owner: String, character: String?, legacyURL: URL) throws -> [ImageMemoryNote] {
        let db = try Database(url: Self.databaseURL(for: legacyURL), readOnly: true)
        return try Self.imageNotes(in: db, session: session, owner: owner, character: character)
    }

    private static func writeImageNote(_ note: ImageMemoryNote, in db: Database) throws {
        try db.statement("""
            INSERT OR REPLACE INTO image_memory (session,message,attachment,owner,sharing,character,note)
            VALUES (?,?,?,?,?,?,?)
            """) { stmt in
            let values = note.key.fields + [note.owner, note.visibility.rawValue, note.character ?? ""]
            try bind(values, to: stmt, in: db)
            let data = try JSONEncoder().encode(note)
            try data.withUnsafeBytes { bytes in
                try db.check(sqlite3_bind_blob64(stmt, 7, bytes.baseAddress, UInt64(bytes.count), transient))
            }
            try db.check(sqlite3_step(stmt), expecting: SQLITE_DONE)
        }
    }

    /// Bind an outgoing photo to the initiating account even if its first model request fails.
    /// Repeated sends, branch retries and edited messages cannot reassign an existing occurrence.
    func claimImages(_ question: ChatMessage, session: UUID, owner: String, legacyURL: URL) throws {
        let images = question.files.filter(\.isImage)
        guard !images.isEmpty else { return }
        guard !owner.isEmpty else { throw ImageMemoryError.changed }
        let db = try Database(url: Self.databaseURL(for: legacyURL))
        try db.transaction {
            let notes = try Self.imageNotes(in: db, session: session, owner: "", character: nil)
            let visible = try Self.readSession(session, from: db).visibleMessages()
            guard let source = visible.first(where: { $0.id == question.id && $0.role == .user }) else {
                throw ImageMemoryError.changed
            }
            for file in images {
                let key = ImageMemoryKey(session: session, message: question.id, attachment: file.id)
                let note = ImageMemoryNote(key: key, owner: owner, localName: file.localFileName)
                guard source.files.contains(where: note.matches) else { throw ImageMemoryError.changed }
                if let old = notes.first(where: { $0.key == key }) {
                    guard old.owner == owner, old.matches(file) else { throw ImageMemoryError.changed }
                } else {
                    guard !notes.contains(where: { $0.owner != owner && $0.matches(file) }) else { throw ImageMemoryError.changed }
                    try Self.writeImageNote(note, in: db)
                }
            }
        }
    }

    /// Compare the revision as well as the local file, so an asynchronous description never
    /// revives a deleted image, overwrites a newer alias, or widens a revoked grant.
    func saveImageNote(_ row: ImageMemoryRow, owner: String, character: String?, alias: String,
                       visibility: ImageVisibility, generated: String? = nil, legacyURL: URL) throws {
        let db = try Database(url: Self.databaseURL(for: legacyURL))
        try db.transaction {
            guard !owner.isEmpty, row.owner == owner else { throw ImageMemoryError.changed }
            let source = try Self.readSession(row.id.session, from: db)
            guard let file = ImageMemory.source(row.id, in: source.visibleMessages()),
                  file.localFileName == row.file.localFileName, file.excludeFromMemory != true else {
                throw ImageMemoryError.changed
            }
            let previous = try Self.imageNotes(in: db, session: row.id.session, owner: "", character: nil)
                .first { $0.key == row.id }
            guard row.revision == previous?.revision,
                  previous.map({ $0.owner == owner && $0.matches(file) }) ?? true else { throw ImageMemoryError.changed }
            var next = previous ?? ImageMemoryNote(key: row.id, owner: owner, localName: file.localFileName)
            if row.external {
                guard previous != nil, generated == nil, visibility == .session || visibility == .off else {
                    throw ImageMemoryError.changed
                }
            }
            if let generated {
                let text = generated.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, next.visibility != .off else { throw ImageMemoryError.changed }
                next.description = String(text.prefix(1200))
            } else {
                next.visibility = visibility
                next.character = visibility == .character ? character : nil
                if !row.external {
                    let trimmed = alias.prefix { !$0.isNewline }.trimmingCharacters(in: .whitespacesAndNewlines)
                    next.alias = String(trimmed.prefix(64))
                }
                if visibility == .off { next.alias = ""; next.description = "" }
                if visibility == .character, next.character?.isEmpty != false { throw ImageMemoryError.changed }
                if visibility.shared, next.alias.isEmpty { throw ImageMemoryError.needsAlias }
            }
            next.revision = UUID()
            try Self.writeImageNote(next, in: db)
        }
    }
}
