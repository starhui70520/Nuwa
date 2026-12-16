import Foundation
import SQLite3

/// Only the error code can leave the database. Statements may contain private role data.
struct KnowledgeWriteError: LocalizedError {
    let code: Int32
    var errorDescription: String? { "创作数据未保存，请检查存储空间后重试（SQLite \(code)）" }
}

/// Used only while KnowledgeDatabase holds its lock. The primary rows and FTS entries
/// belong to a single transaction, including when SQLite aborts just one statement.
struct KnowledgeWriteTransaction {
    enum Value {
        case text(String?)
        case integer(Int64?)
    }

    let db: OpaquePointer

    func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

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

    func run(_ sql: String, _ values: [Value], requireChange: Bool = false) throws {
        try statement(sql, values) { stmt in
            try check(sqlite3_step(stmt), expected: SQLITE_DONE)
            if requireChange, sqlite3_changes(db) != 1 { throw KnowledgeWriteError(code: SQLITE_CONSTRAINT) }
        }
    }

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

/// Group and character IDs come from the editor that submitted the operation.
/// Check ownership inside the same immediate transaction as the row and FTS update.
extension KnowledgeWriteTransaction {
    enum EntryKind { case lore, memory }
    struct OwnerChanged: LocalizedError {
        var errorDescription: String? { "项目或角色已删除，或条目已属于其他所有者。请核对后重试。" }
    }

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
