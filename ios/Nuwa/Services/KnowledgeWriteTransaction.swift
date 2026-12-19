import Foundation
import SQLite3

/// 模块职责：为 `KnowledgeDatabase` 提供安全的 SQLite 立即写事务封装、参数绑定校验与实体归属权原子检查。
/// 调用链与依赖：仅在 `KnowledgeDatabase` 持有内部 `NSLock` 期间由其读写方法构造与调用；下游直接调用系统 `SQLite3` C API。
/// 核心约束：
/// 1. 隐私隔离：`KnowledgeWriteError` 仅向外暴露整型 SQLite 错误码，严禁携带包含私密角色设定或记忆正文的 SQL 语句与错误信息。
/// 2. 原子回滚：`commit` 使用 `BEGIN IMMEDIATE`，任一子语句抛错且处于非自动提交态时必定执行 `ROLLBACK`，确保主表行与 FTS4 索引表不发生半写分裂。

/// 知识库写入错误类型：仅向外透出 SQLite 状态码，避免角色私密文本随错误消息泄露至日志上报。
struct KnowledgeWriteError: LocalizedError {
    let code: Int32
    var errorDescription: String? { "创作数据未保存，请检查存储空间后重试（SQLite \(code)）" }
}

/// 知识库受控 SQLite 事务执行器（仅允许在 `KnowledgeDatabase` 持锁上下文中使用）。
struct KnowledgeWriteTransaction {
    /// 支持绑定的强类型 SQLite 参数值（自动处理 `nil` -> `SQLITE_NULL`）。
    enum Value {
        case text(String?)
        case integer(Int64?)
    }

    let db: OpaquePointer

    /// 执行无参数单条或多条 SQL 语句（如 `PRAGMA` / `BEGIN IMMEDIATE` / `COMMIT` / DDL）。
    func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    /// 开启 `BEGIN IMMEDIATE` 写事务执行闭包，成功则 `COMMIT`，中途异常且事务仍活跃时安全 `ROLLBACK`。
    func commit(_ body: (KnowledgeWriteTransaction) throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body(self)
            try execute("COMMIT")
        } catch {
            if sqlite3_get_autocommit(db) == 0 { try? execute("ROLLBACK") }
            throw error
        }
    }

    /// 预编译并单步执行带参写语句；当 `requireChange == true` 时断言 `sqlite3_changes(db) == 1`。
    func run(_ sql: String, _ values: [Value], requireChange: Bool = false) throws {
        try statement(sql, values) { stmt in
            try check(sqlite3_step(stmt), expected: SQLITE_DONE)
            if requireChange, sqlite3_changes(db) != 1 { throw KnowledgeWriteError(code: SQLITE_CONSTRAINT) }
        }
    }

    /// 预编译并迭代带参查询语句，对每一行 `SQLITE_ROW` 同步回调 `body`。
    func rows(_ sql: String, _ values: [Value], _ body: (OpaquePointer) -> Void) throws {
        try statement(sql, values) { stmt in
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { return }
                try check(code, expected: SQLITE_ROW)
                body(stmt)
            }
        }
    }

    private func check(_ result: Int32, expected: Int32 = SQLITE_OK) throws {
        guard result == expected else { throw KnowledgeWriteError(code: result) }
    }

    /// 预编译 SQL、严格校验占位符数量并按 UTF-8 字节长度绑定参数（防 `Int32` 溢出），确保退出时 `sqlite3_finalize`。
    private func statement(_ sql: String, _ values: [Value], _ body: (OpaquePointer) throws -> Void) throws {
        var raw: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &raw, nil))
        guard let stmt = raw else { throw KnowledgeWriteError(code: SQLITE_MISUSE) }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_parameter_count(stmt) == values.count else {
            throw KnowledgeWriteError(code: SQLITE_RANGE)
        }
        for (offset, value) in values.enumerated() {
            let i = Int32(offset + 1)
            switch value {
            case .text(.some(let string)):
                let count = string.utf8.count
                guard let length = Int32(exactly: count) else { throw KnowledgeWriteError(code: SQLITE_TOOBIG) }
                try check(string.withCString {
                    sqlite3_bind_text(stmt, i, $0, length, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                })
            case .integer(.some(let number)):
                try check(sqlite3_bind_int64(stmt, i, number))
            case .text(nil), .integer(nil):
                try check(sqlite3_bind_null(stmt, i))
            }
        }
        try body(stmt)
    }
}

/// 在同一立即写事务内校验世界书/角色记忆的父级所有者存在且条目未被其他项目/角色占用。
extension KnowledgeWriteTransaction {
    /// 待校验归属权的知识条目类别。
    enum EntryKind { case lore, memory }
    /// 父级所有者已被删除或条目 ID 与其他所有者发生跨归属冲突时抛出的本地化错误。
    struct OwnerChanged: LocalizedError {
        var errorDescription: String? { "项目或角色已删除，或条目已属于其他所有者。请核对后重试。" }
    }

    /// 验证 `ownerID` 对应的项目组或角色仍存在，且 `entryID` 未归属于其他 `ownerID`。
    func requireOwner(_ kind: EntryKind, entryID: String, ownerID: String) throws {
        guard !entryID.isEmpty, !ownerID.isEmpty else { throw OwnerChanged() }
        let sql: String
        switch kind {
        case .lore:
            sql = """
                SELECT 1 FROM creation_groups WHERE id = ? AND NOT EXISTS (
                    SELECT 1 FROM worldbook_entries WHERE id = ? AND group_id <> ?
                )
                """
        case .memory:
            sql = """
                SELECT 1 FROM characters WHERE id = ? AND NOT EXISTS (
                    SELECT 1 FROM character_memories WHERE id = ? AND character_id <> ?
                )
                """
        }
        var found = false
        try rows(sql, [.text(ownerID), .text(entryID), .text(ownerID)]) { _ in found = true }
        guard found else { throw OwnerChanged() }
    }
}
