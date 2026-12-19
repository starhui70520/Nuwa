/**
 * @file History.cpp
 * @brief 侧边栏聊天历史跨库只读分页检索与 SQLite FTS5 UTF-16 短语加速索引实现。
 *
 * 模块职责：
 * - 实现线程私有的 RAII SQLite 连接包装器 `HistoryConnection`（只读查询仅在库文件已存在时打开并 `ATTACH` `nuwa_knowledge.db` 为 `studio`，绝不意外创建空库）。
 * - 实现 `phrase()` 编码器（将每个小写 UTF-16 代码单元编码为 4 位十六进制 ASCII 词元，消息间以非十六进制哨兵 `z` 隔开），使 FTS5 短语查询能够对单字、CJK、标点、Emoji 及内嵌 NUL 执行 100% 精确连续子串匹配。
 * - 实现索引对象自检 (`inspectIndex`)、防外部同名对象覆盖保护 (`collision`)、触发器自动安装与短事务渐进回填 (`installIndex` / `seedIndex`)、单会话 `4 MiB` 词元上限熔断 (`dirty = 2`) 以及稠密/稀疏创作项目自适应 JOIN 计划 (`readHistoryPage`)。
 *
 * 调用链与依赖：
 * - 上游：`History.h` 公开接口及 `DatabaseInternal.h` 中的 `Storage::prepareHistoryWrite`（供 `ChatDatabase` 写入前兜底摘除残缺索引触发器）。
 * - 下游：Qt SQL (`QSqlDatabase`, `QSqlQuery`)。
 *
 * 核心事务与并发约束：
 * - 聊天库与知识库使用回滚日志 `DELETE` + `synchronous=FULL` 以支持跨库崩溃原子提交；读写连接统一配置 `QSQLITE_BUSY_TIMEOUT=5000`，
 *   容忍另一连接短暂的提交排他锁；析构时先 `db.close()` 回滚未提交事务并置空句柄，再 `removeDatabase(name)` 避免 Qt 连接池告警。
 * - FTS5 候选集在同一只读快照内合并全部 `dirty IN (1, 2)` 会话并对原文二次复核；当候选超过 `candidateLimit (256)` 时自动切换按时间倒序流式扫描，集满一页即停。
 */
#include "History.h"
#include "DatabaseInternal.h"

#include <QDir>
#include <QFileInfo>
#include <QSqlDatabase>
#include <QSqlError>
#include <QSqlQuery>
#include <QVariant>

namespace Nuwa {
namespace {

// Each operation owns its connection on the calling thread. No application settings or
// model state cross the thread boundary, and a failed lookup cannot create a database.
class HistoryConnection {
    const QString name = newId();
public:
    QSqlDatabase db = QSqlDatabase::addDatabase(QStringLiteral("QSQLITE"), name);
    HistoryConnection(const QString &directory, bool readOnly) {
        const QString path = QDir(directory).filePath(QStringLiteral("nuwa_chat.db"));
        if (!QFileInfo::exists(path)) return;
        db.setDatabaseName(path);
        // Rollback journals briefly exclude readers while a writer commits; wait instead of failing the page.
        db.setConnectOptions(readOnly ? QStringLiteral("QSQLITE_OPEN_READONLY;QSQLITE_BUSY_TIMEOUT=5000")
                                      : QStringLiteral("QSQLITE_BUSY_TIMEOUT=5000"));
        if (!db.open()) return;
        if (readOnly) {
            QSqlQuery attach(db);
            const QString studio = QDir(directory).filePath(QStringLiteral("nuwa_knowledge.db"));
            if (!QFileInfo::exists(studio) || !attach.prepare(QStringLiteral("ATTACH DATABASE ? AS studio"))) {
                db.close();
                return;
            }
            attach.addBindValue(studio);
            if (!attach.exec()) db.close();
        }
    }
    ~HistoryConnection() {
        db.close(); // Rolls back any incomplete batch or read transaction.
        db = {};
        QSqlDatabase::removeDatabase(name);
    }
};

// One ASCII token per lowercased UTF-16 code unit gives literal, contiguous phrase
// matching for one-character searches, CJK, punctuation, emoji, and embedded NUL.
// 'z' cannot be a hexadecimal token and keeps message boundaries distinct.
QString phrase(const QString &text) {
    constexpr char digits[] = "0123456789abcdef";
    QString result;
    result.reserve(text.size() * 5);
    for (const auto c : text.toLower()) {
        const auto u = c.unicode();
        for (int shift = 12; shift >= 0; shift -= 4)
            result += QLatin1Char(digits[(u >> shift) & 15]);
        result += QLatin1Char(' ');
    }
    return result;
}

struct IndexObject {
    QString name;
    QString sql;
    QString oldTrigger;
};

const QList<IndexObject> &indexObjects() {
    static const auto objects = [] {
        QList<IndexObject> definitions{
            {"history_fts_v1", "CREATE VIRTUAL TABLE history_fts_v1 USING fts5(tokens, tokenize='ascii', "
                               "content='', contentless_delete=1)", {}},
            {"history_refs_v1", "CREATE TABLE history_refs_v1(docid INTEGER PRIMARY KEY, session_id TEXT NOT NULL UNIQUE, "
                                "dirty INTEGER NOT NULL DEFAULT 1)", {}},
            {"history_scan_v1", "CREATE TABLE history_scan_v1(last_row INTEGER)", {}},
            {"hs_pending", "CREATE INDEX hs_pending ON history_refs_v1(docid) WHERE dirty=1", {}},
            {"hs_oversize", "CREATE INDEX hs_oversize ON history_refs_v1(docid) WHERE dirty=2", {}}
        };
        // These triggers use ordinary SQLite only. A nested RAISE(IGNORE) can make an
        // upsert appear successful, so check the queue inside the same statement.
        for (const QString &table : {QStringLiteral("sessions"), QStringLiteral("messages")}) {
            const QString field = table == QLatin1String("sessions") ? QStringLiteral("id") : QStringLiteral("session_id");
            for (const auto &event : {QStringLiteral("insert"), QStringLiteral("update"), QStringLiteral("delete")}) {
                const auto name = QStringLiteral("hs_") + table.left(1) + event.left(1);
                QString sql = QStringLiteral("CREATE TRIGGER %1 AFTER %2 ON %3 BEGIN ").arg(name, event, table);
                QString previous = sql;
                const auto mark = [&](const QString &source) {
                    const auto update = QStringLiteral("INSERT INTO history_refs_v1(session_id) VALUES(%1.%2) "
                        "ON CONFLICT(session_id) DO UPDATE SET dirty=1 WHERE dirty<>1; ").arg(source, field);
                    previous += update;
                    sql += update + QStringLiteral("SELECT RAISE(ABORT,'history queue failed') WHERE NOT EXISTS "
                        "(SELECT 1 FROM history_refs_v1 WHERE session_id=%1.%2 AND dirty=1); ").arg(source, field);
                };
                if (event != QLatin1String("insert")) mark(QStringLiteral("OLD"));
                if (event != QLatin1String("delete")) mark(QStringLiteral("NEW"));
                definitions.append({name, sql + QStringLiteral("END"), previous + QStringLiteral("END")});
            }
        }
        return definitions;
    }();
    return objects;
}

struct IndexState {
    QSet<QString> current;
    QSet<QString> triggers;
    bool collision = false;
    bool complete() const { return !collision && current.size() == indexObjects().size(); }
};

bool inspectIndex(QSqlDatabase &db, IndexState &state) {
    QSqlQuery q(db);
    if (!q.exec(QStringLiteral(
        "SELECT lower(name),sql FROM sqlite_master WHERE lower(name) GLOB 'hs_*' OR "
        "lower(name) IN ('history_refs_v1','history_fts_v1','history_scan_v1')"))) return false;
    while (q.next()) {
        const auto name = q.value(0).toString();
        auto sql = q.value(1).toString();
        // SQLite quotes a table name after ALTER TABLE ... RENAME TO and back.
        sql.replace(" ON \"sessions\" BEGIN ", " ON sessions BEGIN ");
        sql.replace(" ON \"messages\" BEGIN ", " ON messages BEGIN ");
        for (const auto &object : indexObjects()) {
            if (name != object.name) continue;
            const bool trigger = !object.oldTrigger.isEmpty();
            if (sql == object.sql) state.current.insert(name);
            else if (!trigger || sql != object.oldTrigger) { state.collision = true; break; }
            if (trigger) state.triggers.insert(name);
            break;
        }
    }
    return !q.lastError().isValid();
}

// Drop only definitions we generated. A foreign table, index or trigger with the
// same name disables acceleration and is never replaced or emptied.
bool detachTriggers(QSqlDatabase &db, const IndexState &state) {
    QSqlQuery q(db);
    for (const auto &name : state.triggers) {
        if (!q.exec(QStringLiteral("DROP TRIGGER main.") + name)) return false;
    }
    return true;
}

bool installIndex(QSqlDatabase &db) {
    IndexState current;
    if (!inspectIndex(db, current) || current.collision) return false;
    if (current.complete()) return true;
    // Another process may have finished installing while we waited for the lock.
    QSqlQuery q(db);
    if (!q.exec(QStringLiteral("BEGIN IMMEDIATE"))) return false;
    IndexState state;
    if (!inspectIndex(db, state) || state.collision) return false;
    if (state.complete()) return db.commit();
    if (!detachTriggers(db, state)) return false;
    for (const auto &object : indexObjects()) {
        if (state.current.contains(object.name) && object.oldTrigger.isEmpty()) continue;
        if (!q.exec(object.sql)) return false;
    }
    // A missing trigger may have missed arbitrary writes. Publish an empty accelerator
    // and a fresh scan cursor atomically. Failure (including missing FTS5) rolls back.
    return q.exec(QStringLiteral("INSERT INTO history_fts_v1(history_fts_v1) VALUES('delete-all')"))
        && q.exec(QStringLiteral("DELETE FROM history_refs_v1"))
        && q.exec(QStringLiteral("DELETE FROM history_scan_v1"))
        && q.exec(QStringLiteral("SELECT 1 FROM history_refs_v1 UNION ALL SELECT 1 FROM history_scan_v1 LIMIT 1"))
        && !q.next() && !q.lastError().isValid()
        && q.exec(QStringLiteral("INSERT INTO history_scan_v1 VALUES(NULL)")) && q.numRowsAffected() == 1
        && db.commit();
}

// Backfill in short transactions. A skipped row must never advance the cursor.
bool seedIndex(QSqlDatabase &db, const HistoryCancelled &cancelled) {
    while (!cancelled || !cancelled()) {
        QSqlQuery q(db);
        if (!db.transaction() || !q.exec(QStringLiteral("SELECT last_row FROM history_scan_v1"))) return false;
        if (!q.next()) return !q.lastError().isValid() && db.commit();
        const auto start = q.value(0);
        q.finish();
        const auto slice = start.isNull() ? QStringLiteral("") : QStringLiteral(" WHERE rowid>?");
        if (!q.prepare(QStringLiteral("SELECT count(*),max(rowid) FROM (SELECT rowid FROM sessions")
                       + slice + QStringLiteral(" ORDER BY rowid LIMIT 1024)"))) return false;
        if (!start.isNull()) q.addBindValue(start);
        if (!q.exec() || !q.next()) return false;
        const int count = q.value(0).toInt();
        const auto end = q.value(1);
        q.finish();
        if (!q.prepare(QStringLiteral("INSERT INTO history_refs_v1(session_id) SELECT id FROM sessions")
                       + slice + QStringLiteral(" ORDER BY rowid LIMIT 1024 ON CONFLICT(session_id) DO UPDATE SET dirty=1"))) return false;
        if (!start.isNull()) q.addBindValue(start);
        if (!q.exec() || q.numRowsAffected() != count) return false;
        if (count < 1024) {
            if (!q.exec(QStringLiteral("DELETE FROM history_scan_v1"))) return false;
        } else {
            if (!q.prepare(QStringLiteral("UPDATE history_scan_v1 SET last_row=?"))) return false;
            q.addBindValue(end);
            if (!q.exec()) return false;
        }
        if (q.numRowsAffected() != 1 || !db.commit()) return false;
    }
    return false;
}

constexpr int candidateLimit = 256;
// Recheck candidates against the source in the SAME snapshot, including every dirty ID.
// Broad queries take the date-ordered path and stop as soon as one page is full.
bool candidates(QSqlDatabase &db, const QString &query, QStringList &ids) {
    IndexState state;
    if (query.size() > 256 || !inspectIndex(db, state) || !state.complete()) return false;
    QSqlQuery q(db);
    q.setForwardOnly(true);
    if (!q.exec(QStringLiteral("SELECT last_row FROM history_scan_v1")) || q.next() || q.lastError().isValid()) return false;
    q.finish();
    if (!q.prepare(QStringLiteral("SELECT session_id FROM history_refs_v1 WHERE dirty=1 UNION ALL "
                                  "SELECT session_id FROM history_refs_v1 WHERE dirty=2 LIMIT ?"))) return false;
    q.addBindValue(candidateLimit + 1);
    if (!q.exec()) return false;
    while (q.next()) ids.append(q.value(0).toString());
    if (q.lastError().isValid() || ids.size() > candidateLimit) return false;
    q.finish();
    if (!q.prepare(QStringLiteral(
            "SELECT r.session_id FROM history_fts_v1 JOIN history_refs_v1 r ON r.docid=history_fts_v1.rowid "
            "WHERE history_fts_v1 MATCH ? AND r.dirty=0 LIMIT ?"))) return false;
    q.addBindValue(QLatin1Char('"') + phrase(query) + QLatin1Char('"'));
    q.addBindValue(candidateLimit + 1);
    if (!q.exec()) return false;
    while (q.next()) ids.append(q.value(0).toString());
    return !q.lastError().isValid();
}

// Sequential fallback avoids a random message lookup and studio join per session
// when FTS5 is unavailable or still warming up. Stop collecting broad hit sets.
bool scanCandidates(QSqlDatabase &db, const QString &term, QStringList &ids, const HistoryCancelled &cancelled) {
    QSqlQuery q(db);
    q.setForwardOnly(true);
    if (!q.exec(QStringLiteral("SELECT session_id,content FROM messages UNION ALL SELECT id,title FROM sessions"))) return false;
    QSet<QString> found;
    while (q.next()) {
        if (cancelled && cancelled()) return false;
        if (!q.value(1).toString().toLower().contains(term)) continue;
        found.insert(q.value(0).toString());
        if (found.size() > candidateLimit) break;
    }
    if (q.lastError().isValid()) return false;
    ids = found.values();
    return true;
}
} // namespace

bool Storage::prepareHistoryWrite(QSqlDatabase &db) {
    // A surviving trigger pointing to a missing queue would block the very first
    // save. Keep an incomplete accelerator offline until the worker rebuilds it.
    IndexState state;
    return inspectIndex(db, state) && (state.complete() || detachTriggers(db, state));
}

bool updateHistoryIndex(const QString &directory, const HistoryCancelled &cancelled) {
    if (cancelled && cancelled()) return false;
    HistoryConnection connection(directory, false);
    auto &db = connection.db;
    if (!db.isOpen() || !installIndex(db) || !seedIndex(db, cancelled)) return false;
    QSqlQuery pending(db), source(db), store(db), erase(db), clean(db), remove(db);
    pending.setForwardOnly(true);
    source.setForwardOnly(true);
    if (!pending.prepare(QStringLiteral("SELECT docid, session_id FROM history_refs_v1 WHERE dirty=1 LIMIT 128"))
        || !source.prepare(QStringLiteral(
             "SELECT s.title,m.content FROM sessions s LEFT JOIN messages m ON s.id=m.session_id WHERE s.id=?"))
        || !store.prepare(QStringLiteral("INSERT OR REPLACE INTO history_fts_v1(rowid, tokens) VALUES(?,?)"))
        || !erase.prepare(QStringLiteral("DELETE FROM history_fts_v1 WHERE rowid=?"))
        || !clean.prepare(QStringLiteral("UPDATE history_refs_v1 SET dirty=? WHERE docid=?"))
        || !remove.prepare(QStringLiteral("DELETE FROM history_refs_v1 WHERE docid=?"))) return false;

    while (!cancelled || !cancelled()) {
        if (!db.transaction() || !pending.exec()) return false;
        QList<QPair<qint64, QString>> batch;
        while (pending.next()) batch.append({pending.value(0).toLongLong(), pending.value(1).toString()});
        if (pending.lastError().isValid()) return false;
        pending.finish();
        if (batch.isEmpty()) return db.commit();
        for (const auto &[docid, id] : std::as_const(batch)) {
            if (cancelled && cancelled()) return false;
            source.bindValue(0, id);
            if (!source.exec()) return false;
            QString tokens;
            bool present = false;
            bool oversized = false;
            // Do not build an unbounded token string for a single long conversation.
            // State 2 always rechecks the original rows until the next edit queues it again.
            const auto append = [&](const QString &text) {
                constexpr qsizetype maxUnits = 4 * 1024 * 1024;
                if (text.size() > (maxUnits - tokens.size()) / 5) { oversized = true; return; }
                tokens += phrase(text);
                tokens += QStringLiteral("z ");
            };
            while (source.next()) {
                if (cancelled && cancelled()) return false;
                if (!present) append(source.value(0).toString());
                present = true;
                if (!oversized && !source.value(1).isNull()) append(source.value(1).toString());
                if (oversized) break;
            }
            if (source.lastError().isValid()) return false;
            source.finish();
            auto &index = !present || oversized ? erase : store;
            auto &refs = present ? clean : remove;
            index.bindValue(0, docid);
            if (present && !oversized) index.bindValue(1, tokens);
            if (present) clean.bindValue(0, oversized ? 2 : 0);
            refs.bindValue(present ? 1 : 0, docid);
            if (!index.exec() || !refs.exec() || refs.numRowsAffected() != 1) return false;
        }
        if (!db.commit()) return false;
    }
    return false;
}

HistoryPage readHistoryPage(const QString &directory, const QString &query, const QString &groupId,
                            std::optional<HistoryCursor> after, int limit, const HistoryCancelled &cancelled) {
    if (limit < 1 || limit > 100 || (cancelled && cancelled())) return {};
    HistoryConnection connection(directory, true);
    auto &db = connection.db;
    if (!db.isOpen() || !db.transaction()) return {};
    HistoryPage page;
    const auto literal = query.trimmed();
    const auto term = literal.toLower();
    QStringList matches;
    if (!term.isEmpty()) {
        page.indexed = candidates(db, term, matches);
        if (!page.indexed && !scanCandidates(db, term, matches, cancelled)) return {};
    }
    const bool narrow = !term.isEmpty() && matches.size() <= candidateLimit;
    const auto cursor = after ? QStringLiteral(" AND s.updated_at<=? AND (s.updated_at<? OR s.rowid>?)") : QString();
    const auto bindCursor = [&](QSqlQuery &q) {
        if (!after) return;
        q.addBindValue(after->updatedAt);
        q.addBindValue(after->updatedAt);
        q.addBindValue(after->rowId);
    };

    // For a dense project, an ordinary join may sort every binding. Force a
    // date-ordered scan only if the next 256 sessions already contain a page
    // plus one. Sparse projects keep the binding-first plan, including old hits.
    bool recentGroup = false;
    if (!groupId.isEmpty() && term.isEmpty()) {
        QSqlQuery sample(db);
        if (!sample.prepare(QStringLiteral("SELECT 1 FROM (SELECT s.id FROM sessions s WHERE 1") + cursor
            + QStringLiteral(" ORDER BY s.updated_at DESC,s.rowid LIMIT 256) recent "
                             "CROSS JOIN studio.session_creation_bindings b ON recent.id=b.session_id "
                             "WHERE b.group_id=? LIMIT 1 OFFSET ?"))) return {};
        bindCursor(sample);
        sample.addBindValue(groupId);
        sample.addBindValue(limit);
        if (!sample.exec()) return {};
        recentGroup = sample.next();
        if (sample.lastError().isValid() || (cancelled && cancelled())) return {};
    }
    QString sql = QStringLiteral(
        "SELECT s.id, s.title, s.updated_at, s.rowid, b.mode, b.group_id, b.character_id, b.created_at FROM sessions s");
    sql += recentGroup ? QStringLiteral(" CROSS JOIN ") : QStringLiteral(" LEFT JOIN ");
    sql += QStringLiteral("studio.session_creation_bindings b ON s.id=b.session_id WHERE 1");
    if (!groupId.isEmpty()) sql += QStringLiteral(" AND b.group_id=?");
    else if (term.isEmpty()) sql += QStringLiteral(" AND coalesce(b.group_id,'')=''");
    if (narrow) {
        // No source rows can match an empty candidate set. Still validate the schema.
        sql += matches.isEmpty() ? QStringLiteral(" AND 0")
            : QStringLiteral(" AND s.id IN (") + QStringLiteral("?,").repeated(matches.size()).chopped(1) + QLatin1Char(')');
    }
    sql += cursor;
    sql += QStringLiteral(" ORDER BY s.updated_at DESC, s.rowid ASC");
    if (term.isEmpty()) sql += QStringLiteral(" LIMIT ?");
    // Order one metadata row per conversation. Only read bodies for a visible
    // candidate whose title did not match, never put them in SQLite's sorter.
    QSqlQuery q(db), bodies(db);
    q.setForwardOnly(true);
    bodies.setForwardOnly(true);
    if (!q.prepare(sql) || (!term.isEmpty() && !bodies.prepare(
            QStringLiteral("SELECT content,id FROM messages WHERE session_id=?")))) return {};
    if (!groupId.isEmpty()) q.addBindValue(groupId);
    if (narrow) for (const auto &id : std::as_const(matches)) q.addBindValue(id);
    bindCursor(q);
    if (term.isEmpty()) q.addBindValue(limit + 1);
    if (!q.exec()) return {};
    while (q.next()) {
        if (cancelled && cancelled()) return {};
        const qint64 rowId = q.value(3).toLongLong();
        const auto title = q.value(1).toString();
        HistoryHit target{{}, literal};
        if (!term.isEmpty() && !title.toLower().contains(term)) {
            bodies.bindValue(0, q.value(0));
            if (!bodies.exec()) return {};
            bool hit = false;
            while (bodies.next()) {
                if (cancelled && cancelled()) return {};
                if (bodies.value(0).toString().toLower().contains(term)) {
                    target.messageId = bodies.value(1).toString();
                    hit = true;
                    break;
                }
            }
            if (bodies.lastError().isValid()) return {};
            bodies.finish();
            if (!hit) continue;
        }
        if (page.rows.size() == limit) { page.more = true; break; }
        HistoryRow row{q.value(0).toString(), title, {q.value(2).toLongLong(), rowId}, std::nullopt, target};
        if (!q.value(4).isNull()) {
            row.binding = SessionCreationBinding{row.id, sessionRoleModeFromKey(q.value(4).toString()),
                                                q.value(5).toString(), q.value(6).toString(), q.value(7).toLongLong()};
        }
        page.rows.append(row);
    }
    if (q.lastError().isValid()) return {};
    q.finish();
    if (!db.commit()) return {};
    page.ok = true;
    return page;
}
} // namespace Nuwa
