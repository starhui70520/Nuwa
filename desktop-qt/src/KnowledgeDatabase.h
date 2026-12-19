/**
 * @file KnowledgeDatabase.h
 * @brief 角色工坊三层本地知识引擎库 (`KnowledgeDatabase`) 与乐观并发聊天持久化库 (`ChatDatabase`) 声明。
 *
 * 模块职责：
 * - 声明 Token 估算 (`estimateTextTokens`)、FTS4 中英混合分词 (`tokenizeForFtsIndex`) 与 JSON 字符串列表编解码工具。
 * - 定义 `KnowledgeDatabase`：管理 `nuwa_knowledge.db` 中的角色卡、长期记忆、创作群组、世界书设定、会话角色绑定与子角色调用审计记录，并提供毫秒级三层混合检索（常驻设定 + 关键词 1-hop 触发 + FTS4/IDF 召回 + 角色信息迷雾隔离）及《长安夜雨 · 诡案录》一键示例初始化。
 * - 定义 `ChatDatabase`：管理 `settings.json`、`character_avatars/` 目录与 `nuwa_chat.db` 会话消息存储，内置基于 SHA-256 消息摘要快照 (`ChatRevision`) 的乐观并发冲突检测与增量后缀写入优化 (`WriteScope::ChangedSuffix`)。
 *
 * 调用链与依赖：
 * - 上游：`MainWindow`、`AiOrchestrator` (`ChatTurnController` / `MemoryExtractController`) 及 `TestPersistence` / `TestCore` 测试套件。
 * - 下游：`Models.h`、`DatabaseInternal.h` 与 Qt SQL / Core。
 *
 * 核心约束：
 * - `KnowledgeDatabase` 与 `ChatDatabase` 实例绑定创建线程（GUI 主线程）的专属命名 SQLite 连接，不可跨线程直接调用同一实例方法（后台分页读取须走 `History.h` 独立连接）。
 * - 当 `settingsReadFailed()`、`characterReadFailed()` 或 `historyReadFailed()` 为 `true` 时，对应写入接口自动拒绝落盘，防止损坏或未识别的配置/历史被默认空数据覆盖。
 */
#pragma once

#include "Models.h"
#include <QDir>
#include <QLockFile>
#include <QSqlDatabase>
#include <QString>
#include <functional>

namespace Nuwa {

/** 解析桌面端持久化数据目录：若程序同级 `data/` 目录已存在且真实可写（便携模式）则优先复用，否则回退至操作系统用户本地应用数据目录 (`AppLocalDataLocation`)。 */
QString resolveAppDataDir(const QString &applicationDirPath, const QString &standardAppDataDir = {});

/** 估算中英文混合文本的 LLM Token 消耗量（CJK 按 1.15 倍计，其余非空白字符按 1/3.6 计）。 */
int estimateTextTokens(const QString &text);
/** 将原始文本切分为小写 ASCII 词元与 CJK 二元语法 (Bigram) 词元序列（上限 1200 个词元），供 FTS4 建索引与检索。 */
QString tokenizeForFtsIndex(const QString &rawText);
/** 将字符串列表去空、保序去重后编码为紧凑 JSON 数组文本。 */
QString encodeStringList(const QStringList &list);
/** 将紧凑 JSON 数组文本解码为去空后的 `QStringList`，格式非法时返回空列表。 */
QStringList decodeStringList(const QString &json);

/**
 * 角色创作工坊 SQLite 持久化与本地三层知识检索引擎 (`nuwa_knowledge.db`)。
 */
class KnowledgeDatabase {
public:
    explicit KnowledgeDatabase(const QString &dbFilePath);
    ~KnowledgeDatabase();

    KnowledgeDatabase(const KnowledgeDatabase &) = delete;
    KnowledgeDatabase &operator=(const KnowledgeDatabase &) = delete;

    // Characters & Memories
    QList<CharacterCard> loadAllCharacters();
    bool characterReadFailed() const { return m_characterReadFailed; }
    bool upsertCharacter(const CharacterCard &card, const QString &attachGroupId = {});
    bool upsertCharacterMemory(const CharacterMemoryEntry &mem);
    bool upsertCharacterMemories(const QList<CharacterMemoryEntry> &memories);
    bool deleteCharacterMemory(const QString &memoryId);
    bool deleteCharacter(const QString &characterId);

    // Creation Groups & Worldbook
    QList<CreationGroup> loadAllCreationGroups();
    bool upsertCreationGroup(const CreationGroup &group);
    bool deleteCreationGroup(const QString &groupId);
    QMap<QString, QList<WorldbookEntry>> loadAllWorldbookByGroup();
    bool upsertWorldbookEntry(const WorldbookEntry &entry);
    bool deleteWorldbookEntry(const QString &entryId);

    // Session Bindings & Invocation Records
    QMap<QString, SessionCreationBinding> loadAllSessionBindings();
    bool saveSessionBinding(const SessionCreationBinding &binding);
    bool deleteSessionBindings(const QStringList &sessionIds);
    QMap<QString, QList<CharacterInvocationRecord>> loadCharacterCallsForSession(const QString &sessionId);
    bool upsertCharacterCall(const CharacterInvocationRecord &record);

    // 3-Tier Lightweight Local Knowledge Engine (<2ms, FTS4 + Lorebook + Information Fog)
    KnowledgeRetrievalResult retrieveKnowledge(
        const QString &queryText,
        const QString &recentContextText = {},
        const QList<WorldbookEntry> &groupEntries = {},
        const std::optional<CharacterCard> &forCharacter = std::nullopt,
        int maxTokenBudget = 2800);

    // One-Tap Demo Seeder (《长安夜雨 · 诡案录》)
    CreationGroup seedDemoProject();

private:
    QString m_dbPath;
    QString m_connName;
    bool m_characterReadFailed = false;

    QSqlDatabase db();
    void initSchema();
    bool upsertCharacterInTx(QSqlDatabase &database, const CharacterCard &card);
    bool upsertCreationGroupInTx(QSqlDatabase &database, const CreationGroup &group);
    bool upsertWorldbookEntryInTx(QSqlDatabase &database, const WorldbookEntry &entry);
    bool indexEntityInTx(QSqlDatabase &database, const QString &docKind, const QString &entityId,
                         const QString &ownerId, const QString &rawText);
    bool deactivateEntityInTx(QSqlDatabase &database, const QString &docKind, const QString &entityId);
    bool upsertMemoryInTx(QSqlDatabase &database, const CharacterMemoryEntry &mem);

    static bool matchesLoreTriggers(const WorldbookEntry &entry, const QString &scanLower);
    static QStringList extractKnowledgeTerms(const QString &rawQuery);
    QPair<QSet<QString>, QSet<QString>> queryFtsCandidates(
        const QStringList &terms, const QString &groupId, const QString &characterId);
};

/**
 * 数据目录进程级单写实例排他锁（基于 `QLockFile`）。
 * 仅持有该锁的实例才允许作为数据目录的唯一写进程启动并执行崩溃遗留 `streaming -> stopped` 恢复。
 */
class DataDirLock {
public:
    explicit DataDirLock(const QString &dataDir);
    ~DataDirLock();

    DataDirLock(const DataDirLock &) = delete;
    DataDirLock &operator=(const DataDirLock &) = delete;

    static QString lockFilePath(const QString &dataDir);
    QString filePath() const;
    bool tryAcquire(int timeoutMs = 100);
    void release();
    bool isOwned() const;
    QLockFile::LockError error() const;
    bool ownerInfo(qint64 *pid, QString *hostname, QString *appName) const;

private:
    QString m_dataDir;
    QLockFile m_lockFile;
};

/**
 * 聊天会话、消息历史与本地 `settings.json` 持久化存储管理器 (`nuwa_chat.db`)。
 * 通过 `ChatRevision` SHA-256 摘要校验保障并发导入或外部修改下的写一致性，拒绝静默覆盖未知变更。
 */
class ChatDatabase {
public:
    explicit ChatDatabase(const QString &dataDir);
    ~ChatDatabase();

    ChatDatabase(const ChatDatabase &) = delete;
    ChatDatabase &operator=(const ChatDatabase &) = delete;

    QString dataDir() const { return m_dataDir; }
    QString avatarsDir() const { return m_avatarsDir; }

    AppSettings loadSettings() const;
    bool settingsReadFailed() const { return m_settingsReadFailed; }
    bool saveSettings(const AppSettings &settings) const;
    /** 在设置文件排他锁保护下重读最新持久化设置，仅修补变更字段后原子写回，避免陈旧快照复活已清除凭据。 */
    bool updateSettings(const std::function<void(AppSettings &)> &mutator, AppSettings *saved = nullptr) const;

    QList<ChatSession> loadAllSessions();
    std::optional<ChatSession> loadSession(const QString &id, std::optional<SessionCreationBinding> &binding);
    bool historyReadFailed() const { return m_historyReadFailed; }
    bool sessionWriteConflict() const { return m_sessionWriteConflict; }
    enum class WriteScope { FullSession, ChangedSuffix };
    // A new session is insert-only. A successful commit advances the caller's revision.
    bool saveSession(ChatSession &session,
                     const std::optional<SessionCreationBinding> &binding = std::nullopt,
                     const QList<CharacterInvocationRecord> &calls = {},
                     WriteScope scope = WriteScope::FullSession);
    /** 仅当持有本数据目录排他单写锁 `writerLock` 时，将崩溃遗留的 `streaming` 占位恢复为 `stopped` 并落盘。 */
    bool recoverInterruptedStreaming(ChatSession &session, const DataDirLock &writerLock);
    bool renameSession(const QString &sessionId, const QString &title, ChatSession *resident = nullptr);
    bool deleteSession(const QString &sessionId, bool includeStudio = false, const ChatSession *resident = nullptr);

private:
    QString m_dataDir;
    QString m_dbPath;
    QString m_settingsPath;
    QString m_avatarsDir;
    QString m_connName;
    bool m_historyReadFailed = false;
    bool m_sessionWriteConflict = false;
    mutable bool m_settingsReadFailed = false;

    AppSettings loadSettingsUnlocked() const;
    bool saveSettingsUnlocked(const AppSettings &settings) const;
    QSqlDatabase db();
    void initSchema();
};

} // namespace Nuwa
