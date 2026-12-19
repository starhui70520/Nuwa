/**
 * @file ChatDatabase.cpp
 * @brief 聊天会话 SQLite 乐观并发存储 (`nuwa_chat.db`) 与应用设置原子文件持久化 (`settings.json`) 实现。
 *
 * 模块职责：
 * - 使用 `QSaveFile` 原子写入 `settings.json`，并在 `loadSettings` 时往返比对归一化键值，遇到无法识别的字段值立即置 `m_settingsReadFailed = true` 并阻断后续覆盖。
 * - `settings.json` 仅保存非敏感配置与当前激活通道的一份系统保护凭据（Windows 为 DPAPI 密文）；旧版明文凭据在首次成功加载时自动迁移重写，非激活通道密钥不落盘。
 * - 计算包含序号、各文本字段长度前缀与可空浮点数的全会话消息 SHA-256 摘要 (`MessageDigest` / `ChatRevision`)。
 * - 实现 `loadSession`（空 ID 默认预取时受 `64` 条消息与 `512 KiB` 字节预算保护）、`loadAllSessions`、`saveSession`（支持 `FullSession` 全量重写与 `ChangedSuffix` 公共前缀跳过增量追加，同事务联动更新 `studio` 绑定与角色调用记录）、`renameSession` 与 `deleteSession`。
 *
 * 调用链与依赖：
 * - 上游：`MainWindow` 会话生命周期管理、`TestPersistence` / `TestHistory` 测试套件。
 * - 下游：`KnowledgeDatabase.h`、`DatabaseInternal.h` (`WriteTransaction`, `prepareHistoryWrite`)、Qt SQL / Core。
 *
 * 核心事务与一致性约束：
 * - 新会话（`!session.revision`）严格只允许 `INSERT`，且写前校验 `messages` 与 `studio` 关联表无孤儿记录；已有会话写前在 `BEGIN IMMEDIATE` 锁内重算数据库当前摘要，一旦与内存 `revision` 不符则置 `m_sessionWriteConflict = true` 并无损回滚。
 * - 主库使用回滚日志 `DELETE` 与 `synchronous=FULL`（而非 WAL），使跨库事务可由 SQLite master journal 统一原子提交与崩溃恢复。
 */
#include "KnowledgeDatabase.h"
#include "DatabaseInternal.h"
#include "CredentialProtector.h"

#include <QCryptographicHash>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>
#include <QSaveFile>
#include <QSqlError>
#include <QStandardPaths>
#include <QTemporaryFile>
#include <QVariant>
#include <algorithm>

namespace Nuwa {
using Storage::WriteTransaction;
using Storage::sqlText;

QString resolveAppDataDir(const QString &applicationDirPath, const QString &standardAppDataDir) {
    if (!applicationDirPath.trimmed().isEmpty()) {
        const QString portableDir = QDir(applicationDirPath).filePath(QStringLiteral("data"));
        const QFileInfo info(portableDir);
        if (info.exists() && info.isDir()) {
            QTemporaryFile probe(QDir(portableDir).filePath(QStringLiteral(".nuwa_probe_XXXXXX")));
            if (probe.open()) {
                return portableDir;
            }
        }
    }
    const QString fallback = !standardAppDataDir.trimmed().isEmpty()
        ? standardAppDataDir.trimmed()
        : QStandardPaths::writableLocation(QStandardPaths::AppLocalDataLocation);
    if (!fallback.isEmpty()) {
        return fallback;
    }
    return QDir(applicationDirPath).filePath(QStringLiteral("data"));
}

QString DataDirLock::lockFilePath(const QString &dataDir) {
    const QString trimmed = dataDir.trimmed();
    if (trimmed.isEmpty()) return {};
    return QDir(QDir::cleanPath(QFileInfo(trimmed).absoluteFilePath()))
        .filePath(QStringLiteral(".nuwa_instance.lock"));
}

DataDirLock::DataDirLock(const QString &dataDir)
    : m_dataDir(dataDir.trimmed())
    , m_lockFile(lockFilePath(m_dataDir)) {
    // Long-lived process lock: never expire purely by file age while the owning PID is still alive.
    m_lockFile.setStaleLockTime(0);
}

DataDirLock::~DataDirLock() {
    release();
}

QString DataDirLock::filePath() const {
    return m_lockFile.fileName();
}

bool DataDirLock::tryAcquire(int timeoutMs) {
    if (m_lockFile.isLocked()) return true;
    if (m_dataDir.isEmpty()) return false;
    QDir().mkpath(m_dataDir);
    return m_lockFile.tryLock(std::max(0, timeoutMs));
}

void DataDirLock::release() {
    if (m_lockFile.isLocked()) {
        m_lockFile.unlock();
    }
}

bool DataDirLock::isOwned() const {
    return m_lockFile.isLocked();
}

QLockFile::LockError DataDirLock::error() const {
    return m_lockFile.error();
}

bool DataDirLock::ownerInfo(qint64 *pid, QString *hostname, QString *appName) const {
    return m_lockFile.getLockInfo(pid, hostname, appName);
}

ChatDatabase::ChatDatabase(const QString &dataDir)
    : m_dataDir(dataDir)
    , m_dbPath(QDir(dataDir).filePath(QStringLiteral("nuwa_chat.db")))
    , m_settingsPath(QDir(dataDir).filePath(QStringLiteral("settings.json")))
    , m_avatarsDir(QDir(dataDir).filePath(QStringLiteral("character_avatars")))
    , m_connName(QStringLiteral("nuwa_chat_") + newId()) {
    QDir().mkpath(m_dataDir);
    QDir().mkpath(m_avatarsDir);
    initSchema();
}

ChatDatabase::~ChatDatabase() {
    if (QSqlDatabase::contains(m_connName)) {
        {
            QSqlDatabase d = QSqlDatabase::database(m_connName, false);
            if (d.isOpen()) d.close();
        }
        QSqlDatabase::removeDatabase(m_connName);
    }
}

QSqlDatabase ChatDatabase::db() {
    QSqlDatabase database;
    if (QSqlDatabase::contains(m_connName)) {
        database = QSqlDatabase::database(m_connName, false);
    } else {
        database = QSqlDatabase::addDatabase(QStringLiteral("QSQLITE"), m_connName);
        database.setDatabaseName(m_dbPath);
    }
    if (!database.isOpen()) {
        if (!database.open()) return database;
        if (!Storage::configureAtomicRollbackJournal(database)) database.close();
    }
    return database;
}

void ChatDatabase::initSchema() {
    QSqlDatabase database = db();
    QSqlQuery q(database);
    q.exec(QStringLiteral(
        "CREATE TABLE IF NOT EXISTS sessions ("
        "id TEXT PRIMARY KEY, title TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)"));
    q.exec(QStringLiteral("CREATE INDEX IF NOT EXISTS idx_sessions_updated ON sessions(updated_at DESC)"));
    q.exec(QStringLiteral(
        "CREATE TABLE IF NOT EXISTS messages ("
        "id TEXT PRIMARY KEY, session_id TEXT NOT NULL, seq INTEGER NOT NULL, role TEXT NOT NULL,"
        "content TEXT NOT NULL, reasoning TEXT NOT NULL DEFAULT '', thinking_seconds REAL,"
        "status TEXT NOT NULL DEFAULT 'done', error_message TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL)"));
    q.exec(QStringLiteral("CREATE INDEX IF NOT EXISTS idx_messages_session ON messages(session_id, seq ASC)"));
}

namespace {
const auto kLegacyApiKeyField = QStringLiteral("api_key");
const auto kLegacyRankAiKeyField = QStringLiteral("rankai_api_key");
const auto kProtectedApiKeyField = QStringLiteral("protected_api_key");
const auto kProtectedRankAiKeyField = QStringLiteral("protected_rankai_api_key");

QString activeProtectedField(const AppSettings &settings) {
    return settings.isRankAiPreset() ? kProtectedRankAiKeyField : kProtectedApiKeyField;
}

void assignActiveCredential(AppSettings &settings, QString value) {
    if (settings.isRankAiPreset()) {
        settings.rankAiApiKey = std::move(value);
    } else {
        settings.apiKey = std::move(value);
    }
    settings.forgetInactiveCredential();
}

QString settingsLockPath(const QString &settingsPath) {
    return settingsPath + QStringLiteral(".lock");
}
} // namespace

AppSettings ChatDatabase::loadSettings() const {
    QDir().mkpath(m_dataDir);
    QLockFile lock(settingsLockPath(m_settingsPath));
    if (!lock.tryLock(5000)) {
        m_settingsReadFailed = true;
        return {};
    }
    return loadSettingsUnlocked();
}

AppSettings ChatDatabase::loadSettingsUnlocked() const {
    QFile f(m_settingsPath);
    m_settingsReadFailed = false;
    if (!f.exists()) return {};
    m_settingsReadFailed = true;
    if (!f.open(QIODevice::ReadOnly)) return {};
    const QByteArray raw = f.readAll();
    const bool readError = f.error() != QFileDevice::NoError;
    // Release the read handle before a possible migration rewrite: Windows cannot atomically replace an open file.
    f.close();
    if (readError) return {};
    const QJsonDocument doc = QJsonDocument::fromJson(raw);
    if (!doc.isObject()) return {};
    const auto values = doc.object();

    // 1. Legacy plaintext and protected fields, when present, must be strings; malformed JSON is never "defaulted away".
    bool hasLegacyCredential = false;
    bool hasProtectedCredential = false;
    for (const auto &field : {kLegacyApiKeyField, kLegacyRankAiKeyField, kProtectedApiKeyField, kProtectedRankAiKeyField}) {
        if (!values.contains(field)) continue;
        if (!values.value(field).isString()) return {};
        const bool legacy = field == kLegacyApiKeyField || field == kLegacyRankAiKeyField;
        if (legacy) hasLegacyCredential = true;
        else hasProtectedCredential = true;
    }
    // A file mixing both formats is ambiguous; refuse to guess which credential wins.
    if (hasLegacyCredential && hasProtectedCredential) return {};

    AppSettings settings = AppSettings::fromJson(values);
    const auto normalized = settings.toJson();
    for (auto it = normalized.constBegin(); it != normalized.constEnd(); ++it) {
        // Never replace an unrecognised route or malformed field with its default.
        if (values.contains(it.key()) && values.value(it.key()) != it.value()) return {};
    }

    if (hasProtectedCredential) {
        settings.forgetInactiveCredential();
        const QString activeField = activeProtectedField(settings);
        const bool hadStaleInactive = values.contains(settings.isRankAiPreset() ? kProtectedApiKeyField : kProtectedRankAiKeyField);
        if (values.contains(activeField)) {
            const QString token = values.value(activeField).toString();
            CredentialProtector &protector = systemCredentialProtector();
            QString plain;
            if (token.isEmpty() || !protector.isAvailable() || !protector.unprotect(token, plain) || plain.isEmpty()) {
                plain.clear();
                return {};
            }
            assignActiveCredential(settings, std::move(plain));
        }
        m_settingsReadFailed = false;
        if (hadStaleInactive && !saveSettingsUnlocked(settings)) {
            m_settingsReadFailed = true;
            return {};
        }
        return settings;
    }

    if (hasLegacyCredential) {
        // Migrate: keep only the active channel's key, encrypt it with the platform protector and atomically
        // replace the legacy plaintext file. A failure leaves the original file untouched and fails closed.
        settings.forgetInactiveCredential();
        m_settingsReadFailed = false;
        if (!saveSettingsUnlocked(settings)) {
            m_settingsReadFailed = true;
            return {};
        }
        return settings;
    }

    settings.forgetInactiveCredential();
    m_settingsReadFailed = false;
    return settings;
}

bool ChatDatabase::saveSettingsUnlocked(const AppSettings &input) const {
    if (m_settingsReadFailed) return false;
    AppSettings settings = input;
    // Only the active channel may persist a credential. Switching channels retires the old key completely.
    settings.forgetInactiveCredential();
    QJsonObject values = settings.toJson();
    const QString secret = settings.effectiveSecret();
    if (!secret.isEmpty()) {
        CredentialProtector &protector = systemCredentialProtector();
        if (!protector.isAvailable()) return false;
        const QString token = protector.protect(secret);
        if (token.isEmpty()) return false;
        values.insert(activeProtectedField(settings), token);
    }
    QSaveFile file(m_settingsPath);
    const QByteArray bytes = QJsonDocument(values).toJson(QJsonDocument::Indented);
    return file.open(QIODevice::WriteOnly) && file.write(bytes) == bytes.size() && file.commit();
}

bool ChatDatabase::saveSettings(const AppSettings &input) const {
    if (m_settingsReadFailed) return false;
    QDir().mkpath(m_dataDir);
    QLockFile lock(settingsLockPath(m_settingsPath));
    if (!lock.tryLock(5000)) return false;
    return saveSettingsUnlocked(input);
}

bool ChatDatabase::updateSettings(const std::function<void(AppSettings &)> &mutator, AppSettings *saved) const {
    if (m_settingsReadFailed || !mutator) return false;
    QDir().mkpath(m_dataDir);
    QLockFile lock(settingsLockPath(m_settingsPath));
    if (!lock.tryLock(5000)) return false;
    AppSettings latest = loadSettingsUnlocked();
    if (m_settingsReadFailed) return false;
    mutator(latest);
    latest.forgetInactiveCredential();
    if (!saveSettingsUnlocked(latest)) return false;
    if (saved) *saved = latest;
    return true;
}

static ChatMessage readChatMessage(const QSqlQuery &q) {
    const auto seconds = q.value(5);
    // Aggregate construction avoids generating a UUID and clock value for each stored row.
    return ChatMessage{q.value(0).toString(), q.value(2).toString(), q.value(3).toString(), q.value(4).toString(),
                       seconds.isNull() ? std::nullopt : std::optional<double>(seconds.toDouble()),
                       q.value(6).toString(), q.value(7).toString(), q.value(8).toLongLong()};
}

/**
 * 已加载会话的内存乐观锁修订凭据：保存标题、时间戳、全部消息的 SHA-256 摘要及可选绑定快照。
 */
// A revision belongs to one loaded session, including copies kept by a running
// turn. Its fixed-size message digest never enters JSON, model context or SQLite.
struct ChatRevision {
    QString id;
    QString title;
    qint64 createdAt;
    qint64 updatedAt;
    QByteArray messages;
    // Disengaged for the legacy chat-only bulk reader, empty for an unbound chat.
    std::optional<QVariantList> binding;
};

namespace {
constexpr qint64 prefetchBytes = 512 * 1024;
constexpr int prefetchMessages = 64;
const auto orderedMessages = QStringLiteral(
    "SELECT id,session_id,role,content,reasoning,thinking_seconds,status,error_message,created_at,seq "
    "FROM messages WHERE session_id=? ORDER BY seq,created_at,rowid");

/**
 * 带字段长度前缀的流式 UTF-16 SHA-256 消息序列摘要计算器，消除内嵌 NUL 或字段拼接歧义。
 */
// Length prefixes distinguish embedded NULs and ambiguous field boundaries.
// Hash the existing UTF-16 storage directly, including nullable numeric fields.
class MessageDigest {
    QCryptographicHash hash{QCryptographicHash::Sha256};
    template<class T> void number(T value) {
        hash.addData(QByteArrayView(reinterpret_cast<const char *>(&value), sizeof(value)));
    }
    void text(const QString &value) {
        number(value.size());
        hash.addData(QByteArrayView(reinterpret_cast<const char *>(value.constData()), value.size() * sizeof(QChar)));
    }
public:
    void append(const ChatMessage &m, qint64 sequence) {
        number(sequence);
        text(m.id);
        text(m.role);
        text(m.content);
        text(m.reasoning);
        number(m.thinkingSeconds.has_value());
        if (m.thinkingSeconds) number(*m.thinkingSeconds == 0 ? 0.0 : *m.thinkingSeconds);
        text(m.status);
        text(m.errorMessage);
        number(m.createdAt);
    }
    QByteArray result() const { return hash.result(); }
};

void setRevision(ChatSession &session, const MessageDigest &digest, std::optional<QVariantList> binding = {}) {
    session.revision = std::make_shared<ChatRevision>(ChatRevision{
        session.id, session.title, session.createdAt, session.updatedAt, digest.result(), std::move(binding)});
}

bool readSessionBinding(QSqlDatabase &database, const QString &id, QVariantList &row) {
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral("SELECT mode,group_id,character_id,created_at "
                                  "FROM studio.session_creation_bindings WHERE session_id=?"))) return false;
    q.addBindValue(id);
    if (!q.exec()) return false;
    row.clear();
    if (q.next()) row = {q.value(0), q.value(1), q.value(2), q.value(3)};
    return !q.lastError().isValid();
}

// Preserve the exact stored mode for comparison while decoding legacy aliases as before.
std::optional<SessionCreationBinding> decodeBinding(const QString &id, const QVariantList &row) {
    if (row.isEmpty()) return {};
    return SessionCreationBinding{id, sessionRoleModeFromKey(row.at(0).toString()), row.at(1).toString(),
                                 row.at(2).toString(), row.at(3).toLongLong()};
}

// The write lock is already held. A timestamp or row count alone would miss
// imports that edit a message in place, renumber it or replace an earlier turn.
bool checkRevision(QSqlDatabase &db, const ChatSession &session, bool &conflict, qsizetype *unchanged = nullptr) {
    const auto &expected = session.revision;
    const auto changed = [&] { conflict = true; return false; };
    QSqlQuery q(db);
    q.setForwardOnly(true);
    if (!q.prepare(QStringLiteral("SELECT title,created_at,updated_at FROM sessions WHERE id=?"))) return false;
    q.addBindValue(session.id);
    if (!q.exec()) return false;
    const bool exists = q.next();
    if (q.lastError().isValid()) return false;
    if (!expected) return !exists || changed(); // New IDs are insert-only.
    if (!exists || session.id != expected->id || q.value(0).toString() != expected->title
        || q.value(1).toLongLong() != expected->createdAt || q.value(2).toLongLong() != expected->updatedAt)
        return changed();
    q.finish();
    if (!q.prepare(orderedMessages)) return false;
    q.addBindValue(session.id);
    if (!q.exec()) return false;
    MessageDigest digest;
    qsizetype position = 0, prefix = 0;
    bool contiguous = true;
    while (q.next()) {
        const auto message = readChatMessage(q);
        const auto sequence = q.value(9).toLongLong();
        digest.append(message, sequence);
        if (sequence != position) contiguous = false;
        if (unchanged && prefix == position && position < session.messages.size()
            && message == session.messages.at(position)) ++prefix;
        ++position;
    }
    if (q.lastError().isValid()) return false;
    if (digest.result() != expected->messages) return changed();
    // Sparse or duplicate imported sequence numbers require a full rewrite.
    if (unchanged && contiguous) *unchanged = prefix;
    if (expected->binding) {
        QVariantList binding;
        if (!readSessionBinding(db, session.id, binding)) return false;
        if (binding != *expected->binding) return changed();
    }
    return true;
}

bool clearMessageSuffix(QSqlDatabase &db, const QString &id, qsizetype kept) {
    const auto where = kept ? QStringLiteral(" FROM messages WHERE session_id=? AND seq>=?")
                            : QStringLiteral(" FROM messages WHERE session_id=?");
    QSqlQuery q(db);
    const auto execute = [&](const QString &sql) {
        if (!q.prepare(sql)) return false;
        q.addBindValue(id);
        if (kept) q.addBindValue(kept);
        return q.exec();
    };
    return execute(QStringLiteral("DELETE") + where) && execute(QStringLiteral("SELECT 1") + where + QStringLiteral(" LIMIT 1"))
        && !q.next() && !q.lastError().isValid();
}
} // namespace

// With no selection, preflight byte lengths without materializing large text in
// Qt. Skip the entire conversation if it exceeds either budget.
std::optional<ChatSession> ChatDatabase::loadSession(const QString &id, std::optional<SessionCreationBinding> &binding) {
    m_historyReadFailed = true;
    QSqlDatabase database = db();
    WriteTransaction snapshot(database, QDir(m_dataDir).filePath(QStringLiteral("nuwa_knowledge.db")));
    if (!snapshot) return {};
    QSqlQuery q(database);
    q.setForwardOnly(true);
    if (!id.isEmpty()) {
        if (!q.prepare(QStringLiteral("SELECT id,title,created_at,updated_at,0 FROM sessions WHERE id=?"))) return {};
        q.addBindValue(id);
    } else if (q.exec(QStringLiteral("SELECT octet_length('')"))) {
        q.finish();
        if (!q.prepare(QStringLiteral(
            "SELECT id,title,created_at,updated_at,octet_length(id)+octet_length(title) FROM sessions "
            "WHERE rowid=(SELECT rowid FROM sessions ORDER BY updated_at DESC,rowid ASC LIMIT 1) "
            "AND octet_length(id)+octet_length(title)<=?"))) return {};
        q.addBindValue(prefetchBytes);
    } else {
        // Older SQLite builds can still load a complete explicit selection.
        if (!q.prepare(QStringLiteral("SELECT id,title,created_at,updated_at,0 FROM sessions WHERE 0"))) return {};
    }
    if (!q.exec()) return {};
    std::optional<ChatSession> session;
    qint64 bytes = 0;
    if (q.next()) {
        session = ChatSession{q.value(0).toString(), q.value(1).toString(), {},
                              q.value(2).toLongLong(), q.value(3).toLongLong()};
        bytes = q.value(4).toLongLong();
    }
    if (q.lastError().isValid()) return {};
    q.finish();
    if (id.isEmpty() && session) {
        if (!q.prepare(QStringLiteral(
            "SELECT octet_length(id)+octet_length(session_id)+octet_length(role)+octet_length(content)+"
            "octet_length(reasoning)+octet_length(status)+octet_length(error_message) "
            "FROM messages WHERE session_id=? LIMIT ?"))) return {};
        q.addBindValue(session->id);
        q.addBindValue(prefetchMessages + 1);
        if (!q.exec()) return {};
        int count = 0;
        while (q.next()) {
            bytes += q.value(0).toLongLong();
            if (++count > prefetchMessages || bytes > prefetchBytes) { session.reset(); break; }
        }
        if (q.lastError().isValid()) return {};
        q.finish();
    }
    if (!q.prepare(orderedMessages)) return {};
    q.addBindValue(session ? session->id : QString());
    if (!q.exec()) return {};
    MessageDigest digest;
    while (q.next()) {
        if (!session) return {};
        session->messages.append(readChatMessage(q));
        digest.append(session->messages.constLast(), q.value(9).toLongLong());
    }
    if (q.lastError().isValid()) return {};
    q.finish();
    QVariantList link;
    if (!readSessionBinding(database, session ? session->id : QString(), link) || !snapshot.commit()) return {};
    binding.reset();
    if (session) {
        setRevision(*session, digest, link);
        binding = decodeBinding(session->id, link);
        m_sessionWriteConflict = false;
    }
    m_historyReadFailed = false;
    return session;
}

QList<ChatSession> ChatDatabase::loadAllSessions() {
    // A failed child query must never look like a successful list of empty chats.
    m_historyReadFailed = true;
    QSqlDatabase database = db();
    WriteTransaction snapshot(database);
    if (!snapshot) return {};
    struct StoredMessages { QList<ChatMessage> rows; QList<qint64> positions; };
    QHash<QString, StoredMessages> msgsBySid;
    {
        QSqlQuery q(database);
        q.setForwardOnly(true);
        if (!q.exec(QStringLiteral(
            "SELECT id,session_id,role,content,reasoning,thinking_seconds,status,error_message,created_at,seq "
            "FROM messages ORDER BY session_id,seq,created_at,rowid"))) return {};
        while (q.next()) {
            auto &messages = msgsBySid[q.value(1).toString()];
            messages.rows.append(readChatMessage(q));
            messages.positions.append(q.value(9).toLongLong());
        }
        if (q.lastError().isValid()) return {};
    }

    QList<ChatSession> sessions;
    QSqlQuery q(database);
    q.setForwardOnly(true);
    if (!q.exec(QStringLiteral("SELECT id, title, created_at, updated_at FROM sessions ORDER BY updated_at DESC"))) return {};
    while (q.next()) {
        ChatSession s{q.value(0).toString(), q.value(1).toString(), {},
                      q.value(2).toLongLong(), q.value(3).toLongLong()};
        auto messages = msgsBySid.take(s.id);
        s.messages = std::move(messages.rows);
        MessageDigest digest;
        for (qsizetype i = 0; i < s.messages.size(); ++i) digest.append(s.messages.at(i), messages.positions.at(i));
        setRevision(s, digest);
        sessions.append(std::move(s));
    }
    if (q.lastError().isValid()) return {};
    q.finish();
    if (!snapshot.commit()) return {};
    m_historyReadFailed = false;
    return sessions;
}

bool ChatDatabase::saveSession(ChatSession &session, const std::optional<SessionCreationBinding> &binding,
                               const QList<CharacterInvocationRecord> &calls, WriteScope scope) {
    m_sessionWriteConflict = false;
    if (m_historyReadFailed || session.id.trimmed().isEmpty() || (binding && binding->sessionId != session.id)) return false;
    QSqlDatabase database = db();
    const auto studioPath = QDir(m_dataDir).filePath(QStringLiteral("nuwa_knowledge.db"));
    const auto &base = session.revision;
    const bool withStudio = binding || !calls.isEmpty() || (base ? base->binding.has_value() : QFileInfo::exists(studioPath));
    WriteTransaction tx(database, withStudio ? studioPath : QString(), WriteTransaction::Immediate);
    qsizetype kept = 0;
    if (!tx || !Storage::prepareHistoryWrite(database)
        || !checkRevision(database, session, m_sessionWriteConflict,
                          scope == WriteScope::ChangedSuffix ? &kept : nullptr)) return false;

    // Never adopt orphaned rows as part of a newly generated ID.
    if (!base && (!Storage::noSessionRows(database, "messages", session.id)
        || (withStudio && (!Storage::noSessionRows(database, "studio.session_creation_bindings", session.id)
                           || !Storage::noSessionRows(database, "studio.message_character_calls", session.id))))) return false;
    if (binding && base && !base->binding.has_value() && !Storage::noSessionRows(database, "studio.session_creation_bindings", session.id))
        return false;
    QSqlQuery q(database);
    if (!q.prepare(base ? QStringLiteral("UPDATE sessions SET title=?,created_at=?,updated_at=? WHERE id=?")
                        : QStringLiteral("INSERT INTO sessions(title,created_at,updated_at,id) VALUES(?,?,?,?)"))) return false;
    q.addBindValue(sqlText(session.title));
    q.addBindValue(session.createdAt);
    q.addBindValue(session.updatedAt);
    q.addBindValue(session.id);
    if (!q.exec() || q.numRowsAffected() != 1) return false;
    if (base && !clearMessageSuffix(database, session.id, kept)) return false;

    MessageDigest digest;
    if (!q.prepare(QStringLiteral(
            "INSERT INTO messages "
            "(id, session_id, seq, role, content, reasoning, thinking_seconds, status, error_message, created_at) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"))) return false;
    for (int seq = 0; seq < session.messages.size(); ++seq) {
        const auto &m = session.messages.at(seq);
        const bool user = m.role == QLatin1String("user");
        const bool assistant = m.role == QLatin1String("assistant");
        const bool validStatus = m.status == QLatin1String("done") || (assistant && (m.status == QLatin1String("streaming")
            || m.status == QLatin1String("stopped") || m.status == QLatin1String("error")));
        if (m.id.trimmed().isEmpty() || (!user && !assistant) || !validStatus) return false;
        digest.append(m, seq);
        if (seq < kept) continue;
        q.bindValue(0, m.id);
        q.bindValue(1, session.id);
        q.bindValue(2, seq);
        q.bindValue(3, m.role);
        q.bindValue(4, sqlText(m.content));
        q.bindValue(5, sqlText(m.reasoning));
        q.bindValue(6, m.thinkingSeconds.has_value() ? QVariant(m.thinkingSeconds.value()) : QVariant());
        q.bindValue(7, m.status);
        q.bindValue(8, sqlText(m.errorMessage));
        q.bindValue(9, m.createdAt);
        if (!q.exec() || q.numRowsAffected() != 1) return false;
    }
    if (binding && !Storage::saveSessionBindingInTx(database, *binding, true)) return false;
    for (const auto &call : calls) {
        if (call.sessionId != session.id
            || std::none_of(session.messages.cbegin(), session.messages.cend(), [&](const auto &m) {
                return m.id == call.assistantMessageId && m.role == QLatin1String("assistant");
            }) || !Storage::upsertCharacterCallInTx(database, call, true)) return false;
    }
    std::optional<QVariantList> storedBinding;
    if (withStudio) {
        if (!readSessionBinding(database, session.id, storedBinding.emplace())) return false;
        if (binding && decodeBinding(session.id, *storedBinding) != binding) return false;
    }
    if (!tx.commit()) return false;
    setRevision(session, digest, std::move(storedBinding));
    return true;
}

bool ChatDatabase::recoverInterruptedStreaming(ChatSession &session, const DataDirLock &writerLock) {
    if (!writerLock.isOwned()
        || QFileInfo(writerLock.filePath()) != QFileInfo(DataDirLock::lockFilePath(m_dataDir))) {
        return false;
    }
    bool hasStreaming = false;
    for (const auto &message : session.messages) {
        if (message.status == QLatin1String("streaming")) {
            hasStreaming = true;
            break;
        }
    }
    if (!hasStreaming) return false;
    ChatSession recovered = session;
    for (auto &message : recovered.messages) {
        if (message.status == QLatin1String("streaming")) {
            message.status = QStringLiteral("stopped");
        }
    }
    if (!saveSession(recovered, std::nullopt, {}, WriteScope::ChangedSuffix)) {
        return false;
    }
    session = std::move(recovered);
    return true;
}

bool ChatDatabase::renameSession(const QString &sessionId, const QString &title, ChatSession *resident) {
    m_sessionWriteConflict = false;
    QSqlDatabase database = db();
    const bool withStudio = resident && resident->revision && resident->revision->binding.has_value();
    WriteTransaction tx(database, withStudio ? QDir(m_dataDir).filePath(QStringLiteral("nuwa_knowledge.db")) : QString(),
                        WriteTransaction::Immediate);
    if (!tx || !Storage::prepareHistoryWrite(database)) return false;
    if (resident && (resident->id != sessionId || !resident->revision
        || !checkRevision(database, *resident, m_sessionWriteConflict))) return false;
    const auto updated = nowMs();
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral("UPDATE sessions SET title=?,updated_at=? WHERE id=?"))) return false;
    q.addBindValue(title.trimmed());
    q.addBindValue(updated);
    q.addBindValue(sessionId);
    if (!q.exec() || q.numRowsAffected() != 1 || !tx.commit()) return false;
    if (resident) {
        auto version = std::make_shared<ChatRevision>(*resident->revision);
        resident->title = version->title = title.trimmed();
        resident->updatedAt = version->updatedAt = updated;
        resident->revision = std::move(version);
    }
    return true;
}

bool ChatDatabase::deleteSession(const QString &sessionId, bool includeStudio, const ChatSession *resident) {
    m_sessionWriteConflict = false;
    QSqlDatabase database = db();
    const bool withStudio = includeStudio || (resident && resident->revision && resident->revision->binding.has_value());
    WriteTransaction tx(database, withStudio ? QDir(m_dataDir).filePath(QStringLiteral("nuwa_knowledge.db")) : QString(),
                        WriteTransaction::Immediate);
    if (!tx || !Storage::prepareHistoryWrite(database)) return false;
    if (resident && (resident->id != sessionId || !resident->revision
        || !checkRevision(database, *resident, m_sessionWriteConflict))) return false;
    QSqlQuery q(database);
    if (!clearMessageSuffix(database, sessionId, 0)
        || !q.prepare(QStringLiteral("DELETE FROM sessions WHERE id=?"))) return false;
    q.addBindValue(sessionId);
    if (!q.exec() || q.numRowsAffected() != 1) return false;
    if (includeStudio && !Storage::deleteSessionBindingsInTx(database, {sessionId}, true)) return false;
    return Storage::noSessionRows(database, "messages", sessionId)
        && Storage::noSessionRows(database, "sessions", sessionId, "id") && tx.commit();
}

} // namespace Nuwa
