/**
 * @file DatabaseInternal.h
 * @brief 聊天库 (`nuwa_chat.db`) 与知识工坊库 (`nuwa_knowledge.db`) 跨库原子写事务及内部共享 SQL 辅助接口。
 *
 * 模块职责：
 * - 提供空字符串与 SQL `NULL` 绑定归一化工具 `sqlText`。
 * - 提供回滚日志/同步级别配置与校验工具：SQLite 仅在主库与附加库都使用回滚日志（非 WAL）时才通过 master journal 提供跨库崩溃原子提交。
 * - 提供 RAII 事务守卫 `WriteTransaction`：支持按需动态 `ATTACH DATABASE ... AS studio`，校验两库均处于持久回滚日志模式后开启事务；在任何提前返回或异常路径上自动回滚并在析构时安全 `DETACH`（若回滚/卸载失败则强制关闭连接以阻断脏状态残留）。
 * - 声明跨独立工坊写入与聊天附着事务复用的绑定/角色调用落盘原语及历史索引写前准备钩子 `prepareHistoryWrite`。
 *
 * 调用链与依赖：
 * - 上游：仅限 `ChatDatabase.cpp`、`KnowledgeDatabase.cpp` 与 `History.cpp` 内部包含。
 * - 下游：`Models.h` 与 Qt SQL (`QSqlDatabase`, `QSqlQuery`)。
 *
 * 核心约束：同一个 `QSqlDatabase` 连接不可嵌套开启两个 `WriteTransaction`；当跨库同时更新会话消息与角色绑定/调用记录时，必须使用 `Lock::Immediate` 提前获取写锁以防死锁升级失败。单个库同样使用 `journal_mode=DELETE, synchronous=FULL`，确保跨库事务始终具备崩溃原子性而不是按库独立落盘。
 */
#pragma once

#include "Models.h"

#include <QFileInfo>
#include <QSqlDatabase>
#include <QSqlError>
#include <QSqlQuery>

namespace Nuwa::Storage {

/** 将默认构造的 null `QString` 转换为非 null 空串 `""`，避免 Qt SQL 驱动将其绑定为 SQL `NULL` 触发 `NOT NULL` 约束错误。 */
// A default-constructed QString binds as SQL NULL even on columns with a default.
inline QString sqlText(const QString &value) {
    return value.isNull() ? QStringLiteral("") : value;
}

/** 读取指定 schema 当前生效的日志模式；查询失败返回空串。 */
inline QString rollbackJournalMode(QSqlDatabase &database, const QString &schema) {
    QSqlQuery q(database);
    if (!q.exec(QStringLiteral("PRAGMA ") + schema + QStringLiteral(".journal_mode")) || !q.next()) return {};
    const QString mode = q.value(0).toString().toLower();
    if (q.lastError().isValid()) return {};
    q.finish();
    return mode;
}

/** 判断是否属于 SQLite 参与 master journal 原子提交的持久回滚日志模式。 */
inline bool isRollbackJournal(const QString &mode) {
    return mode == QLatin1String("delete") || mode == QLatin1String("truncate")
        || mode == QLatin1String("persist");
}

/**
 * 将主连接配置为回滚日志 `DELETE` + `synchronous=FULL` 并校验生效值。
 * WAL 下每个库独立提交，掉电时可能只保留一边；回滚日志配合 master journal 才能保证多库单一事务的崩溃原子性。
 */
inline bool configureAtomicRollbackJournal(QSqlDatabase &database) {
    QSqlQuery q(database);
    if (!q.exec(QStringLiteral("PRAGMA busy_timeout = 5000"))) return false;
    // Leave WAL permanently (the mode is persisted in the database header).
    if (!q.exec(QStringLiteral("PRAGMA journal_mode = DELETE")) || !q.next()) return false;
    const QString mode = q.value(0).toString().toLower();
    q.finish();
    if (mode != QLatin1String("delete")) return false;
    if (!q.exec(QStringLiteral("PRAGMA synchronous = FULL"))) return false;
    if (!q.exec(QStringLiteral("PRAGMA synchronous")) || !q.next()) return false;
    const bool full = q.value(0).toInt() == 2;
    q.finish();
    return full;
}

/**
 * 校验附加的 `studio` 库可参与跨库原子提交。旧版本遗留的 WAL 库在此尝试原地转换为回滚日志；
 * 若被其他连接锁定导致模式仍为 WAL 则拒绝本次跨库事务（fail-closed），绝不在 WAL 上执行跨库写入。
 */
inline bool prepareAttachedAtomicJournal(QSqlDatabase &database) {
    QString mode = rollbackJournalMode(database, QStringLiteral("studio"));
    if (mode == QLatin1String("wal")) {
        QSqlQuery convert(database);
        if (!convert.exec(QStringLiteral("PRAGMA studio.journal_mode = DELETE")) || !convert.next()) return false;
        mode = convert.value(0).toString().toLower();
        convert.finish();
    }
    if (!isRollbackJournal(mode)) return false;
    QSqlQuery q(database);
    if (!q.exec(QStringLiteral("PRAGMA synchronous = FULL"))) return false;
    if (!q.exec(QStringLiteral("PRAGMA synchronous")) || !q.next()) return false;
    const bool full = q.value(0).toInt() == 2;
    q.finish();
    return full;
}

/**
 * RAII SQLite 事务与可选 `studio` 附着库生命周期守卫。
 * 未显式调用 `commit()` 或 `commit()` 失败时，析构函数必定回滚事务并卸载附着库。
 */
// Every early return rolls back. Attach the existing studio database only when
// a chat change reads or writes a binding or invocation records.
class WriteTransaction {
public:
    enum Lock { Deferred, Immediate };
    explicit WriteTransaction(QSqlDatabase &database, const QString &studioPath = {}, Lock lock = Deferred)
        : m_database(database) {
        if (!database.isOpen()) return;
        if (!isRollbackJournal(rollbackJournalMode(database, QStringLiteral("main")))) return;
        if (!studioPath.isEmpty()) {
            QSqlQuery attach(database);
            if (!QFileInfo::exists(studioPath) || !attach.prepare(QStringLiteral("ATTACH DATABASE ? AS studio"))) return;
            attach.addBindValue(studioPath);
            if (!attach.exec()) return;
            m_attached = true;
            if (!prepareAttachedAtomicJournal(database)) {
                // Never run a cross-database transaction unless both files share a rollback-journal commit.
                if (QSqlQuery(database).exec(QStringLiteral("DETACH DATABASE studio"))) {
                    m_attached = false;
                } else {
                    m_database.close();
                    m_attached = false;
                }
                return;
            }
        }
        m_active = lock == Immediate ? QSqlQuery(database).exec(QStringLiteral("BEGIN IMMEDIATE"))
                                     : database.transaction();
    }

    ~WriteTransaction() {
        if (m_active && !m_database.rollback()) m_database.close();
        if (m_attached && m_database.isOpen()
            && !QSqlQuery(m_database).exec(QStringLiteral("DETACH DATABASE studio"))) {
            m_database.close();
        }
    }

    explicit operator bool() const { return m_active; }
    bool commit() {
        if (!m_active || !m_database.commit()) return false;
        m_active = false;
        return true;
    }

    WriteTransaction(const WriteTransaction &) = delete;
    WriteTransaction &operator=(const WriteTransaction &) = delete;
private:
    QSqlDatabase &m_database;
    bool m_active = false;
    bool m_attached = false;
};

// Shared between standalone studio edits and attached chat transactions.
bool saveSessionBindingInTx(QSqlDatabase &database, const SessionCreationBinding &binding, bool attached);
bool deleteSessionBindingsInTx(QSqlDatabase &database, const QStringList &sessionIds, bool attached);
bool upsertCharacterCallInTx(QSqlDatabase &database, const CharacterInvocationRecord &record, bool attached);
bool noSessionRows(QSqlDatabase &database, const QString &table, const QString &id,
                   const QString &column = QStringLiteral("session_id"));

// Call inside the chat write transaction, before touching either source table.
bool prepareHistoryWrite(QSqlDatabase &db);

} // namespace Nuwa::Storage
