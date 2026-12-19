/**
 * @file KnowledgeDatabase.cpp
 * @brief 角色创作工坊 SQLite 数据库 (`nuwa_knowledge.db`)、三层混合知识检索引擎与示例企划种子实现。
 *
 * 模块职责：
 * - 管理 `characters`、`character_memories`、`creation_groups`、`worldbook_entries`、`session_creation_bindings`、`message_character_calls` 及 FTS4 倒排表 (`knowledge_fts_docs` + `knowledge_fts`) 的初始化与事务级 CRUD。
 * - 实现 `retrieveKnowledge` 三层知识召回与 Token 预算裁剪（默认 2800 tokens）：
 *   1. Tier 1：按优先级降序注入角色可见的 `Always` 常驻世界书设定与角色置顶记忆 (`isPinned`)；同时记录因 `isVisibleToCharacter` 被信息迷雾拦截的机密设定标题 (`blockedSecretTitles`)。
 *   2. Tier 2：在当前问题与近期上下文上执行关键词/标题确定性匹配 (`Keyword`) 及基于首跳正文内容的 1-hop 关联设定扩展。
 *   3. Tier 3：提取引号专有名词、ASCII 词与 CJK 2~3 字词组，融合 SQLite FTS4 召回加权与平滑 IDF 打分，补齐长尾世界书与非置顶角色记忆。
 * - 实现 `seedDemoProject` 原子写入《长安夜雨 · 诡案录》双角色（沈清河、苏晚晴）与多可见域世界书演示企划。
 *
 * 调用链与依赖：
 * - 上游：`MainWindow` 工坊状态同步、`AiOrchestrator` 回合上下文装配、`ChatDatabase` 跨库绑定事务及测试套件。
 * - 下游：`DatabaseInternal.h` (`WriteTransaction`) 与 Qt SQL (`QSqlDatabase`, `QSqlQuery`)。
 *
 * 核心事务约束：
 * - 数据库连接使用回滚日志 `DELETE`、`synchronous = FULL` 与 `busy_timeout = 5000`（非 WAL），保证其作为 `ChatDatabase` 附加库时可由 SQLite master journal 与主库原子提交；
 *   `loadAllCharacters` 必须同时读通角色主表与记忆子表才解除 `m_characterReadFailed` 写保护锁。
 */
#include "KnowledgeDatabase.h"
#include "DatabaseInternal.h"

#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QRegularExpression>
#include <QSqlError>
#include <QSqlQuery>
#include <QVariant>
#include <algorithm>
#include <cmath>
#include <functional>

namespace Nuwa {
using Storage::WriteTransaction;
using Storage::sqlText;

namespace {
const QString KIND_LORE = QStringLiteral("lore");
const QString KIND_MEMORY = QStringLiteral("memory");

/** 在同一事务内同步将角色加入指定创作群组，或从所有群组的 `character_ids_json` 中移除已删除角色。 */
bool updateGroupMembership(QSqlDatabase &database, const QString &characterId, const QString &attachGroupId = {}) {
    QSqlQuery select(database);
    const bool removing = attachGroupId.isEmpty();
    if (!select.prepare(removing
            ? QStringLiteral("SELECT id, character_ids_json FROM creation_groups")
            : QStringLiteral("SELECT id, character_ids_json FROM creation_groups WHERE id = ?"))) return false;
    if (!removing) select.addBindValue(attachGroupId);
    if (!select.exec()) return false;
    QMap<QString, QStringList> changes;
    bool found = false;
    while (select.next()) {
        found = true;
        const QString encoded = select.value(1).toString();
        if (!QJsonDocument::fromJson(encoded.toUtf8()).isArray()) return false;
        auto ids = decodeStringList(encoded);
        if (removing) {
            if (!ids.removeAll(characterId)) continue;
        } else {
            if (ids.contains(characterId)) continue;
            ids.append(characterId);
        }
        changes.insert(select.value(0).toString(), ids);
    }
    if (select.lastError().isValid() || (!removing && !found)) return false;
    select.finish();
    for (auto it = changes.cbegin(); it != changes.cend(); ++it) {
        QSqlQuery update(database);
        if (!update.prepare(QStringLiteral("UPDATE creation_groups SET character_ids_json = ?, updated_at = ? WHERE id = ?"))) return false;
        update.addBindValue(encodeStringList(it.value()));
        update.addBindValue(nowMs());
        update.addBindValue(it.key());
        if (!update.exec() || update.numRowsAffected() != 1) return false;
    }
    return true;
}

bool isCjkChar(QChar ch) {
    const ushort u = ch.unicode();
    return u >= 0x4E00 && u <= 0x9FFF;
}

const QSet<QString> &stopWords() {
    static const QSet<QString> s = {
        QStringLiteral("什么"), QStringLiteral("怎么"), QStringLiteral("为什么"), QStringLiteral("不是"),
        QStringLiteral("没有"), QStringLiteral("可以"), QStringLiteral("这个"), QStringLiteral("那个"),
        QStringLiteral("一个"), QStringLiteral("我们"), QStringLiteral("你们"), QStringLiteral("他们"),
        QStringLiteral("她们"), QStringLiteral("自己"), QStringLiteral("知道"), QStringLiteral("觉得"),
        QStringLiteral("现在"), QStringLiteral("时候"), QStringLiteral("因为"), QStringLiteral("所以"),
        QStringLiteral("但是"), QStringLiteral("如果"), QStringLiteral("就是"), QStringLiteral("还是"),
        QStringLiteral("已经"), QStringLiteral("一下"), QStringLiteral("一点"), QStringLiteral("这样"),
        QStringLiteral("那样"), QStringLiteral("这里"), QStringLiteral("那里"), QStringLiteral("其实"),
        QStringLiteral("应该"), QStringLiteral("需要"), QStringLiteral("可能"), QStringLiteral("一定"),
        QStringLiteral("非常"), QStringLiteral("然后"), QStringLiteral("继续"),
    };
    return s;
}

/** 基于平滑 IDF 词项权重、关键词命中加权 (`1.65x`) 与 FTS4 召回加权 (`1.2x`) 对候选文档排序并过滤低于 `1.8` 分的噪声项。 */
template <typename T>
QList<QPair<T, double>> scoreDocumentsByIdf(
    const QList<T> &docs,
    const QStringList &terms,
    const QSet<QString> &ftsBoostIds,
    const std::function<QString(const T &)> &textOf,
    const std::function<QStringList(const T &)> &keywordsOf,
    const std::function<QString(const T &)> &idOf) {
    if (docs.isEmpty() || terms.isEmpty()) return {};
    const int n = docs.size();
    QList<QString> lowerTexts;
    lowerTexts.reserve(n);
    QList<QSet<QString>> lowerKws;
    lowerKws.reserve(n);

    for (const auto &d : docs) {
        lowerTexts.append(textOf(d).toLower());
        QSet<QString> ks;
        for (const auto &k : keywordsOf(d)) {
            const QString c = k.trimmed().toLower();
            if (!c.isEmpty()) ks.insert(c);
        }
        lowerKws.append(ks);
    }

    QList<QPair<QString, double>> termWeights;
    for (const auto &term : terms) {
        int df = 0;
        for (const auto &txt : lowerTexts) {
            if (txt.contains(term)) ++df;
        }
        if (df > 0) {
            const double idf = std::log((n + 1.5) / (df + 0.5)) + 0.6;
            const double lenMul = term.size() >= 3 ? 1.6 : 1.0;
            termWeights.append({term, idf * lenMul});
        }
    }
    if (termWeights.isEmpty()) return {};

    QList<QPair<T, double>> scored;
    for (int i = 0; i < n; ++i) {
        const QString &txt = lowerTexts[i];
        const QSet<QString> &kws = lowerKws[i];
        double score = 0.0;
        for (const auto &tw : termWeights) {
            if (txt.contains(tw.first)) {
                bool inKw = false;
                for (const auto &k : kws) {
                    if (k.contains(tw.first)) {
                        inKw = true;
                        break;
                    }
                }
                score += tw.second * (inKw ? 1.65 : 1.0);
            }
        }
        if (ftsBoostIds.contains(idOf(docs[i]))) {
            score *= 1.2;
        }
        if (score >= 1.8) {
            scored.append({docs[i], score});
        }
    }
    std::sort(scored.begin(), scored.end(), [](const auto &a, const auto &b) {
        return a.second > b.second;
    });
    return scored;
}
} // namespace

int estimateTextTokens(const QString &text) {
    if (text.isEmpty()) return 0;
    int cjk = 0;
    int other = 0;
    for (QChar ch : text) {
        if (isCjkChar(ch)) {
            ++cjk;
        } else if (!ch.isSpace()) {
            ++other;
        }
    }
    return std::max(1, static_cast<int>(cjk * 1.15 + other / 3.6));
}

QString tokenizeForFtsIndex(const QString &rawText) {
    if (rawText.isEmpty()) return {};
    const QString lower = rawText.toLower();
    QStringList tokens;
    tokens.reserve(128);

    static const QRegularExpression asciiRe(QStringLiteral("[a-z0-9]+"));
    auto it = asciiRe.globalMatch(lower);
    while (it.hasNext() && tokens.size() < 1200) {
        const QString tok = it.next().captured(0);
        if (tok.size() >= 2) tokens.append(tok);
    }

    QString cjkRun;
    auto flushCjk = [&]() {
        if (cjkRun.isEmpty()) return;
        if (cjkRun.size() == 1) {
            if (tokens.size() < 1200) tokens.append(cjkRun);
        } else {
            for (int i = 0; i + 1 < cjkRun.size() && tokens.size() < 1200; ++i) {
                tokens.append(cjkRun.mid(i, 2));
            }
        }
        cjkRun.clear();
    };

    for (QChar ch : lower) {
        if (isCjkChar(ch)) {
            cjkRun.append(ch);
        } else {
            flushCjk();
            if (tokens.size() >= 1200) break;
        }
    }
    flushCjk();
    return tokens.join(QLatin1Char(' '));
}

QString encodeStringList(const QStringList &list) {
    QJsonArray arr;
    QSet<QString> seen;
    for (const auto &raw : list) {
        const QString s = raw.trimmed();
        if (!s.isEmpty() && !seen.contains(s)) {
            seen.insert(s);
            arr.append(s);
        }
    }
    return QString::fromUtf8(QJsonDocument(arr).toJson(QJsonDocument::Compact));
}

QStringList decodeStringList(const QString &json) {
    if (json.trimmed().isEmpty()) return {};
    const QJsonDocument doc = QJsonDocument::fromJson(json.toUtf8());
    if (!doc.isArray()) return {};
    QStringList out;
    for (const auto &v : doc.array()) {
        const QString s = v.toString().trimmed();
        if (!s.isEmpty()) out.append(s);
    }
    return out;
}

// ============================================================================
// KnowledgeDatabase
// ============================================================================

KnowledgeDatabase::KnowledgeDatabase(const QString &dbFilePath)
    : m_dbPath(dbFilePath)
    , m_connName(QStringLiteral("nuwa_knowledge_") + newId()) {
    QDir().mkpath(QFileInfo(m_dbPath).absolutePath());
    initSchema();
}

KnowledgeDatabase::~KnowledgeDatabase() {
    if (QSqlDatabase::contains(m_connName)) {
        {
            QSqlDatabase d = QSqlDatabase::database(m_connName, false);
            if (d.isOpen()) d.close();
        }
        QSqlDatabase::removeDatabase(m_connName);
    }
}

QSqlDatabase KnowledgeDatabase::db() {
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

void KnowledgeDatabase::initSchema() {
    QSqlDatabase database = db();
    QSqlQuery q(database);
    const QStringList stmts = {
        QStringLiteral(
            "CREATE TABLE IF NOT EXISTS characters ("
            "id TEXT PRIMARY KEY, name TEXT NOT NULL, aliases_json TEXT NOT NULL DEFAULT '[]',"
            "avatar_preset TEXT NOT NULL DEFAULT 'ink_sword', avatar_uri TEXT,"
            "personality TEXT NOT NULL, persona TEXT NOT NULL,"
            "created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)"),
        QStringLiteral(
            "CREATE TABLE IF NOT EXISTS character_memories ("
            "id TEXT PRIMARY KEY, character_id TEXT NOT NULL, content TEXT NOT NULL,"
            "keywords_json TEXT NOT NULL DEFAULT '[]', is_pinned INTEGER NOT NULL DEFAULT 0,"
            "source_session_id TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)"),
        QStringLiteral("CREATE INDEX IF NOT EXISTS idx_char_mem_cid ON character_memories(character_id, updated_at DESC)"),
        QStringLiteral(
            "CREATE TABLE IF NOT EXISTS creation_groups ("
            "id TEXT PRIMARY KEY, name TEXT NOT NULL, description TEXT NOT NULL DEFAULT '',"
            "character_ids_json TEXT NOT NULL DEFAULT '[]', created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)"),
        QStringLiteral(
            "CREATE TABLE IF NOT EXISTS worldbook_entries ("
            "id TEXT PRIMARY KEY, group_id TEXT NOT NULL, title TEXT NOT NULL,"
            "category TEXT NOT NULL DEFAULT '设定', content TEXT NOT NULL,"
            "keywords_json TEXT NOT NULL DEFAULT '[]', activation_mode TEXT NOT NULL DEFAULT 'keyword',"
            "visibility_scope TEXT NOT NULL DEFAULT 'all', allowed_character_ids_json TEXT NOT NULL DEFAULT '[]',"
            "priority INTEGER NOT NULL DEFAULT 50, enabled INTEGER NOT NULL DEFAULT 1,"
            "created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)"),
        QStringLiteral("CREATE INDEX IF NOT EXISTS idx_worldbook_gid ON worldbook_entries(group_id, priority DESC)"),
        QStringLiteral(
            "CREATE TABLE IF NOT EXISTS session_creation_bindings ("
            "session_id TEXT PRIMARY KEY, mode TEXT NOT NULL, group_id TEXT,"
            "character_id TEXT, created_at INTEGER NOT NULL)"),
        QStringLiteral(
            "CREATE TABLE IF NOT EXISTS message_character_calls ("
            "id TEXT PRIMARY KEY, session_id TEXT NOT NULL, assistant_message_id TEXT NOT NULL,"
            "character_id TEXT NOT NULL, character_name TEXT NOT NULL, avatar_preset TEXT NOT NULL,"
            "avatar_uri TEXT, injected_knowledge TEXT NOT NULL DEFAULT '',"
            "prompt_to_character TEXT NOT NULL DEFAULT '', character_reply TEXT NOT NULL DEFAULT '',"
            "recalled_memories_used INTEGER NOT NULL DEFAULT 0, triggered_lore_titles_json TEXT NOT NULL DEFAULT '[]',"
            "status TEXT NOT NULL DEFAULT 'done', elapsed_ms INTEGER, seq_order INTEGER NOT NULL DEFAULT 0,"
            "created_at INTEGER NOT NULL)"),
        QStringLiteral("CREATE INDEX IF NOT EXISTS idx_char_calls_session ON message_character_calls(session_id, seq_order ASC)"),
        QStringLiteral(
            "CREATE TABLE IF NOT EXISTS knowledge_fts_docs ("
            "doc_id INTEGER PRIMARY KEY AUTOINCREMENT, doc_kind TEXT NOT NULL,"
            "entity_id TEXT NOT NULL, owner_id TEXT NOT NULL, active INTEGER NOT NULL DEFAULT 1)"),
        QStringLiteral("CREATE INDEX IF NOT EXISTS idx_kfts_entity ON knowledge_fts_docs(doc_kind, entity_id) WHERE active = 1"),
        QStringLiteral("CREATE VIRTUAL TABLE IF NOT EXISTS knowledge_fts USING fts4(tokens, content=\"\", tokenize=simple, order=desc)"),
    };
    for (const auto &sql : stmts) {
        q.exec(sql);
    }
}

bool KnowledgeDatabase::indexEntityInTx(QSqlDatabase &database, const QString &docKind, const QString &entityId,
                                        const QString &ownerId, const QString &rawText) {
    if (!deactivateEntityInTx(database, docKind, entityId)) return false;
    const QString tokens = tokenizeForFtsIndex(rawText);
    if (tokens.isEmpty()) return true;

    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral("INSERT INTO knowledge_fts_docs(doc_kind, entity_id, owner_id, active) VALUES (?, ?, ?, 1)"))) return false;
    q.addBindValue(docKind);
    q.addBindValue(entityId);
    q.addBindValue(ownerId);
    if (!q.exec() || q.numRowsAffected() != 1) return false;
    const qint64 docId = q.lastInsertId().toLongLong();
    if (docId <= 0 || !q.prepare(QStringLiteral("INSERT INTO knowledge_fts(docid, tokens) VALUES (?, ?)"))) return false;
    q.addBindValue(docId);
    q.addBindValue(tokens);
    return q.exec() && q.numRowsAffected() == 1;
}

bool KnowledgeDatabase::deactivateEntityInTx(QSqlDatabase &database, const QString &docKind, const QString &entityId) {
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral("UPDATE knowledge_fts_docs SET active = 0 WHERE doc_kind = ? AND entity_id = ? AND active = 1"))) return false;
    q.addBindValue(docKind);
    q.addBindValue(entityId);
    if (!q.exec()) return false;
    // RAISE(IGNORE) can suppress an update without producing a driver error.
    if (!q.prepare(QStringLiteral("SELECT 1 FROM knowledge_fts_docs WHERE doc_kind = ? AND entity_id = ? AND active = 1 LIMIT 1"))) return false;
    q.addBindValue(docKind);
    q.addBindValue(entityId);
    return q.exec() && !q.next() && !q.lastError().isValid();
}

bool KnowledgeDatabase::upsertMemoryInTx(QSqlDatabase &database, const CharacterMemoryEntry &mem) {
    if (mem.id.trimmed().isEmpty() || mem.characterId.trimmed().isEmpty() || mem.content.trimmed().isEmpty()) return false;
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral(
        "INSERT OR REPLACE INTO character_memories "
        "(id, character_id, content, keywords_json, is_pinned, source_session_id, created_at, updated_at) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?)"))) return false;
    q.addBindValue(mem.id);
    q.addBindValue(mem.characterId);
    q.addBindValue(mem.content.trimmed());
    q.addBindValue(encodeStringList(mem.keywords));
    q.addBindValue(mem.isPinned ? 1 : 0);
    q.addBindValue(mem.sourceSessionId.isEmpty() ? QVariant() : QVariant(mem.sourceSessionId));
    q.addBindValue(mem.createdAt);
    q.addBindValue(mem.updatedAt);
    if (!q.exec() || q.numRowsAffected() != 1) return false;

    return indexEntityInTx(database, KIND_MEMORY, mem.id, mem.characterId,
                           mem.keywords.join(QLatin1Char(' ')) + QLatin1Char('\n') + mem.content);
}

QList<CharacterCard> KnowledgeDatabase::loadAllCharacters() {
    // A card save replaces its entire memory list. Do not publish a partial read
    // or accept a stale replacement until both queries have succeeded together.
    m_characterReadFailed = true;
    QSqlDatabase database = db();
    WriteTransaction snapshot(database);
    if (!snapshot) return {};
    QMap<QString, QList<CharacterMemoryEntry>> memByChar;
    {
        QSqlQuery q(database);
        if (!q.exec(QStringLiteral(
            "SELECT id, character_id, content, keywords_json, is_pinned, source_session_id, created_at, updated_at "
            "FROM character_memories ORDER BY is_pinned DESC, updated_at DESC"))) return {};
        while (q.next()) {
            CharacterMemoryEntry m;
            m.id = q.value(0).toString();
            m.characterId = q.value(1).toString();
            m.content = q.value(2).toString();
            m.keywords = decodeStringList(q.value(3).toString());
            m.isPinned = q.value(4).toInt() != 0;
            m.sourceSessionId = q.value(5).toString();
            m.createdAt = q.value(6).toLongLong();
            m.updatedAt = q.value(7).toLongLong();
            memByChar[m.characterId].append(m);
        }
        if (q.lastError().isValid()) return {};
    }

    QList<CharacterCard> out;
    QSqlQuery q(database);
    if (!q.exec(QStringLiteral(
        "SELECT id, name, aliases_json, avatar_preset, avatar_uri, personality, persona, created_at, updated_at "
        "FROM characters ORDER BY updated_at DESC"))) return {};
    while (q.next()) {
        CharacterCard c;
        c.id = q.value(0).toString();
        c.name = q.value(1).toString();
        c.aliases = decodeStringList(q.value(2).toString());
        c.avatarPreset = avatarPresetFromKey(q.value(3).toString());
        c.avatarUri = q.value(4).toString();
        c.personality = q.value(5).toString();
        c.persona = q.value(6).toString();
        c.createdAt = q.value(7).toLongLong();
        c.updatedAt = q.value(8).toLongLong();
        c.memories = memByChar.value(c.id);
        out.append(c);
    }
    if (q.lastError().isValid()) return {};
    q.finish();
    if (!snapshot.commit()) return {};
    m_characterReadFailed = false;
    return out;
}

bool KnowledgeDatabase::upsertCharacter(const CharacterCard &card, const QString &attachGroupId) {
    if (m_characterReadFailed) return false;
    QSqlDatabase database = db();
    WriteTransaction tx(database);
    if (!tx || !upsertCharacterInTx(database, card)) return false;
    if (!attachGroupId.isEmpty() && !updateGroupMembership(database, card.id, attachGroupId)) return false;
    return tx.commit();
}

bool KnowledgeDatabase::upsertCharacterInTx(QSqlDatabase &database, const CharacterCard &card) {
    if (card.id.trimmed().isEmpty() || card.name.trimmed().isEmpty()) return false;
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral(
        "INSERT OR REPLACE INTO characters "
        "(id, name, aliases_json, avatar_preset, avatar_uri, personality, persona, created_at, updated_at) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"))) return false;
    q.addBindValue(card.id);
    q.addBindValue(card.name.trimmed());
    q.addBindValue(encodeStringList(card.aliases));
    q.addBindValue(avatarPresetMeta(card.avatarPreset).key);
    q.addBindValue(card.avatarUri.trimmed().isEmpty() ? QVariant() : QVariant(card.avatarUri.trimmed()));
    q.addBindValue(sqlText(card.personality.trimmed()));
    q.addBindValue(sqlText(card.persona.trimmed()));
    q.addBindValue(card.createdAt);
    q.addBindValue(card.updatedAt);
    if (!q.exec() || q.numRowsAffected() != 1) return false;

    QSet<QString> existingIds;
    if (!q.prepare(QStringLiteral("SELECT id FROM character_memories WHERE character_id = ?"))) return false;
    q.addBindValue(card.id);
    if (!q.exec()) return false;
    while (q.next()) existingIds.insert(q.value(0).toString());
    if (q.lastError().isValid()) return false;
    q.finish();

    QSet<QString> keepIds;
    for (const auto &m : card.memories) {
        if (keepIds.contains(m.id)) return false;
        keepIds.insert(m.id);
    }

    for (const auto &remId : existingIds) {
        if (!keepIds.contains(remId)) {
            QSqlQuery dq(database);
            if (!dq.prepare(QStringLiteral("DELETE FROM character_memories WHERE id = ?"))) return false;
            dq.addBindValue(remId);
            if (!dq.exec() || dq.numRowsAffected() != 1) return false;
            if (!deactivateEntityInTx(database, KIND_MEMORY, remId)) return false;
        }
    }
    for (auto mem : card.memories) {
        mem.characterId = card.id;
        if (!upsertMemoryInTx(database, mem)) return false;
    }
    return true;
}

bool KnowledgeDatabase::upsertCharacterMemory(const CharacterMemoryEntry &mem) {
    return upsertCharacterMemories({mem});
}

bool KnowledgeDatabase::upsertCharacterMemories(const QList<CharacterMemoryEntry> &memories) {
    if (memories.isEmpty()) return true;
    QSqlDatabase database = db();
    WriteTransaction tx(database);
    if (!tx) return false;
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral("UPDATE characters SET updated_at = ? WHERE id = ?"))) return false;
    for (const auto &mem : memories) {
        if (!upsertMemoryInTx(database, mem)) return false;
        q.bindValue(0, nowMs());
        q.bindValue(1, mem.characterId);
        if (!q.exec() || q.numRowsAffected() != 1) return false;
    }
    return tx.commit();
}

bool KnowledgeDatabase::deleteCharacterMemory(const QString &memoryId) {
    QSqlDatabase database = db();
    WriteTransaction tx(database);
    if (!tx) return false;
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral("DELETE FROM character_memories WHERE id = ?"))) return false;
    q.addBindValue(memoryId);
    if (!q.exec() || q.numRowsAffected() != 1) return false;
    if (!deactivateEntityInTx(database, KIND_MEMORY, memoryId)) return false;
    return tx.commit();
}

bool KnowledgeDatabase::deleteCharacter(const QString &characterId) {
    QSqlDatabase database = db();
    WriteTransaction tx(database);
    if (!tx) return false;
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral("SELECT id FROM character_memories WHERE character_id = ?"))) return false;
    q.addBindValue(characterId);
    if (!q.exec()) return false;
    while (q.next()) {
        if (!deactivateEntityInTx(database, KIND_MEMORY, q.value(0).toString())) return false;
    }
    if (q.lastError().isValid()) return false;
    q.finish();

    if (!q.prepare(QStringLiteral("DELETE FROM character_memories WHERE character_id = ?"))) return false;
    q.addBindValue(characterId);
    if (!q.exec()) return false;

    if (!q.prepare(QStringLiteral("DELETE FROM characters WHERE id = ?"))) return false;
    q.addBindValue(characterId);
    if (!q.exec() || q.numRowsAffected() != 1) return false;
    return updateGroupMembership(database, characterId) && tx.commit();
}

QList<CreationGroup> KnowledgeDatabase::loadAllCreationGroups() {
    QSqlDatabase database = db();
    QList<CreationGroup> out;
    QSqlQuery q(database);
    q.exec(QStringLiteral(
        "SELECT id, name, description, character_ids_json, created_at, updated_at "
        "FROM creation_groups ORDER BY updated_at DESC"));
    while (q.next()) {
        CreationGroup g;
        g.id = q.value(0).toString();
        g.name = q.value(1).toString();
        g.description = q.value(2).toString();
        g.characterIds = decodeStringList(q.value(3).toString());
        g.createdAt = q.value(4).toLongLong();
        g.updatedAt = q.value(5).toLongLong();
        out.append(g);
    }
    return out;
}

bool KnowledgeDatabase::upsertCreationGroup(const CreationGroup &group) {
    QSqlDatabase database = db();
    WriteTransaction tx(database);
    return tx && upsertCreationGroupInTx(database, group) && tx.commit();
}

bool KnowledgeDatabase::upsertCreationGroupInTx(QSqlDatabase &database, const CreationGroup &group) {
    if (group.id.trimmed().isEmpty() || group.name.trimmed().isEmpty()) return false;
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral(
        "INSERT OR REPLACE INTO creation_groups "
        "(id, name, description, character_ids_json, created_at, updated_at) "
        "VALUES (?, ?, ?, ?, ?, ?)"))) return false;
    q.addBindValue(group.id);
    q.addBindValue(group.name.trimmed());
    q.addBindValue(sqlText(group.description.trimmed()));
    q.addBindValue(encodeStringList(group.characterIds));
    q.addBindValue(group.createdAt);
    q.addBindValue(group.updatedAt);
    if (!q.exec() || q.numRowsAffected() != 1) return false;
    return true;
}

bool KnowledgeDatabase::deleteCreationGroup(const QString &groupId) {
    QSqlDatabase database = db();
    WriteTransaction tx(database);
    if (!tx) return false;
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral("SELECT id FROM worldbook_entries WHERE group_id = ?"))) return false;
    q.addBindValue(groupId);
    if (!q.exec()) return false;
    while (q.next()) {
        if (!deactivateEntityInTx(database, KIND_LORE, q.value(0).toString())) return false;
    }
    if (q.lastError().isValid()) return false;
    q.finish();

    if (!q.prepare(QStringLiteral("DELETE FROM worldbook_entries WHERE group_id = ?"))) return false;
    q.addBindValue(groupId);
    if (!q.exec()) return false;

    if (!q.prepare(QStringLiteral("DELETE FROM session_creation_bindings WHERE group_id = ?"))) return false;
    q.addBindValue(groupId);
    if (!q.exec()) return false;

    if (!q.prepare(QStringLiteral("DELETE FROM creation_groups WHERE id = ?"))) return false;
    q.addBindValue(groupId);
    if (!q.exec() || q.numRowsAffected() != 1) return false;
    return tx.commit();
}

QMap<QString, QList<WorldbookEntry>> KnowledgeDatabase::loadAllWorldbookByGroup() {
    QSqlDatabase database = db();
    QMap<QString, QList<WorldbookEntry>> out;
    QSqlQuery q(database);
    q.exec(QStringLiteral(
        "SELECT id, group_id, title, category, content, keywords_json, activation_mode, "
        "visibility_scope, allowed_character_ids_json, priority, enabled, created_at, updated_at "
        "FROM worldbook_entries ORDER BY priority DESC, updated_at DESC"));
    while (q.next()) {
        WorldbookEntry e;
        e.id = q.value(0).toString();
        e.groupId = q.value(1).toString();
        e.title = q.value(2).toString();
        e.category = q.value(3).toString();
        e.content = q.value(4).toString();
        e.keywords = decodeStringList(q.value(5).toString());
        e.activationMode = loreActivationFromKey(q.value(6).toString());
        e.visibilityScope = loreVisibilityFromKey(q.value(7).toString());
        e.allowedCharacterIds = decodeStringList(q.value(8).toString());
        e.priority = q.value(9).toInt();
        e.enabled = q.value(10).toInt() != 0;
        e.createdAt = q.value(11).toLongLong();
        e.updatedAt = q.value(12).toLongLong();
        out[e.groupId].append(e);
    }
    return out;
}

bool KnowledgeDatabase::upsertWorldbookEntry(const WorldbookEntry &entry) {
    QSqlDatabase database = db();
    WriteTransaction tx(database);
    return tx && upsertWorldbookEntryInTx(database, entry) && tx.commit();
}

bool KnowledgeDatabase::upsertWorldbookEntryInTx(QSqlDatabase &database, const WorldbookEntry &entry) {
    if (entry.id.trimmed().isEmpty() || entry.groupId.trimmed().isEmpty()) return false;
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral(
        "INSERT OR REPLACE INTO worldbook_entries "
        "(id, group_id, title, category, content, keywords_json, activation_mode, "
        "visibility_scope, allowed_character_ids_json, priority, enabled, created_at, updated_at) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"))) return false;
    q.addBindValue(entry.id);
    q.addBindValue(entry.groupId);
    q.addBindValue(entry.title.trimmed());
    q.addBindValue(entry.category.trimmed().isEmpty() ? QStringLiteral("设定") : entry.category.trimmed());
    q.addBindValue(entry.content.trimmed());
    q.addBindValue(encodeStringList(entry.keywords));
    q.addBindValue(loreActivationKey(entry.activationMode));
    q.addBindValue(loreVisibilityKey(entry.visibilityScope));
    q.addBindValue(encodeStringList(entry.allowedCharacterIds));
    q.addBindValue(entry.priority);
    q.addBindValue(entry.enabled ? 1 : 0);
    q.addBindValue(entry.createdAt);
    q.addBindValue(entry.updatedAt);
    if (!q.exec() || q.numRowsAffected() != 1) return false;

    if (entry.enabled) {
        if (!indexEntityInTx(database, KIND_LORE, entry.id, entry.groupId,
                        entry.title + QLatin1Char(' ') + entry.category + QLatin1Char(' ')
                            + entry.keywords.join(QLatin1Char(' ')) + QLatin1Char('\n') + entry.content)) return false;
    } else {
        if (!deactivateEntityInTx(database, KIND_LORE, entry.id)) return false;
    }
    if (!q.prepare(QStringLiteral("UPDATE creation_groups SET updated_at = ? WHERE id = ?"))) return false;
    q.addBindValue(nowMs());
    q.addBindValue(entry.groupId);
    if (!q.exec() || q.numRowsAffected() != 1) return false;
    return true;
}

bool KnowledgeDatabase::deleteWorldbookEntry(const QString &entryId) {
    QSqlDatabase database = db();
    WriteTransaction tx(database);
    if (!tx) return false;
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral("DELETE FROM worldbook_entries WHERE id = ?"))) return false;
    q.addBindValue(entryId);
    if (!q.exec() || q.numRowsAffected() != 1) return false;
    if (!deactivateEntityInTx(database, KIND_LORE, entryId)) return false;
    return tx.commit();
}

QMap<QString, SessionCreationBinding> KnowledgeDatabase::loadAllSessionBindings() {
    QSqlDatabase database = db();
    QMap<QString, SessionCreationBinding> out;
    QSqlQuery q(database);
    q.exec(QStringLiteral("SELECT session_id, mode, group_id, character_id, created_at FROM session_creation_bindings"));
    while (q.next()) {
        SessionCreationBinding b;
        b.sessionId = q.value(0).toString();
        b.mode = sessionRoleModeFromKey(q.value(1).toString());
        b.groupId = q.value(2).toString();
        b.characterId = q.value(3).toString();
        b.createdAt = q.value(4).toLongLong();
        out.insert(b.sessionId, b);
    }
    return out;
}

bool Storage::saveSessionBindingInTx(QSqlDatabase &database, const SessionCreationBinding &binding, bool attached) {
    const QString prefix = attached ? QStringLiteral("studio.") : QStringLiteral("");
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral(
        "INSERT OR REPLACE INTO %1session_creation_bindings "
        "(session_id, mode, group_id, character_id, created_at) VALUES (?, ?, ?, ?, ?)").arg(prefix))) return false;
    q.addBindValue(binding.sessionId);
    q.addBindValue(sessionRoleModeKey(binding.mode));
    q.addBindValue(binding.groupId.isEmpty() ? QVariant() : QVariant(binding.groupId));
    q.addBindValue(binding.characterId.isEmpty() ? QVariant() : QVariant(binding.characterId));
    q.addBindValue(binding.createdAt);
    if (!q.exec() || q.numRowsAffected() != 1) return false;
    return true;
}

bool KnowledgeDatabase::saveSessionBinding(const SessionCreationBinding &binding) {
    QSqlDatabase database = db();
    WriteTransaction tx(database);
    return tx && Storage::saveSessionBindingInTx(database, binding, false) && tx.commit();
}

// A BEFORE DELETE trigger can ignore only one row and still return SQL success.
bool Storage::noSessionRows(QSqlDatabase &database, const QString &table, const QString &id, const QString &column) {
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral("SELECT 1 FROM %1 WHERE %2=? LIMIT 1").arg(table, column))) return false;
    q.addBindValue(id);
    return q.exec() && !q.next() && !q.lastError().isValid();
}

bool Storage::deleteSessionBindingsInTx(QSqlDatabase &database, const QStringList &sessionIds, bool attached) {
    const QString prefix = attached ? QStringLiteral("studio.") : QStringLiteral("");
    QSqlQuery q(database);
    for (const auto &sid : sessionIds) {
        if (!q.prepare(QStringLiteral("DELETE FROM %1session_creation_bindings WHERE session_id = ?").arg(prefix))) return false;
        q.addBindValue(sid);
        if (!q.exec()) return false;
        if (!q.prepare(QStringLiteral("DELETE FROM %1message_character_calls WHERE session_id = ?").arg(prefix))) return false;
        q.addBindValue(sid);
        if (!q.exec()) return false;
    }
    for (const auto &sid : sessionIds) {
        if (!Storage::noSessionRows(database, prefix + QStringLiteral("session_creation_bindings"), sid)
            || !Storage::noSessionRows(database, prefix + QStringLiteral("message_character_calls"), sid)) return false;
    }
    return true;
}

bool KnowledgeDatabase::deleteSessionBindings(const QStringList &sessionIds) {
    QSqlDatabase database = db();
    WriteTransaction tx(database);
    return tx && Storage::deleteSessionBindingsInTx(database, sessionIds, false) && tx.commit();
}

QMap<QString, QList<CharacterInvocationRecord>> KnowledgeDatabase::loadCharacterCallsForSession(const QString &sessionId) {
    QSqlDatabase database = db();
    QMap<QString, QList<CharacterInvocationRecord>> out;
    QSqlQuery q(database);
    q.prepare(QStringLiteral(
        "SELECT id, session_id, assistant_message_id, character_id, character_name, avatar_preset, "
        "avatar_uri, injected_knowledge, prompt_to_character, character_reply, recalled_memories_used, "
        "triggered_lore_titles_json, status, elapsed_ms, seq_order, created_at "
        "FROM message_character_calls WHERE session_id = ? ORDER BY seq_order ASC, created_at ASC"));
    q.addBindValue(sessionId);
    q.exec();
    while (q.next()) {
        CharacterInvocationRecord r;
        r.id = q.value(0).toString();
        r.sessionId = q.value(1).toString();
        r.assistantMessageId = q.value(2).toString();
        r.characterId = q.value(3).toString();
        r.characterName = q.value(4).toString();
        r.avatarPreset = avatarPresetFromKey(q.value(5).toString());
        r.avatarUri = q.value(6).toString();
        r.injectedKnowledge = q.value(7).toString();
        r.promptToCharacter = q.value(8).toString();
        r.characterReply = q.value(9).toString();
        r.recalledMemoriesUsed = q.value(10).toInt();
        r.triggeredLoreTitles = decodeStringList(q.value(11).toString());
        r.status = callStatusFromKey(q.value(12).toString());
        if (!q.value(13).isNull()) r.elapsedMs = q.value(13).toLongLong();
        r.seqOrder = q.value(14).toInt();
        r.createdAt = q.value(15).toLongLong();
        out[r.assistantMessageId].append(r);
    }
    return out;
}

bool Storage::upsertCharacterCallInTx(QSqlDatabase &database, const CharacterInvocationRecord &record, bool attached) {
    const QString prefix = attached ? QStringLiteral("studio.") : QStringLiteral("");
    QSqlQuery q(database);
    if (!q.prepare(QStringLiteral(
        "INSERT INTO %1message_character_calls "
        "(id, session_id, assistant_message_id, character_id, character_name, avatar_preset, avatar_uri, "
        "injected_knowledge, prompt_to_character, character_reply, recalled_memories_used, "
        "triggered_lore_titles_json, status, elapsed_ms, seq_order, created_at) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) "
        "ON CONFLICT(id) DO UPDATE SET "
        "assistant_message_id = excluded.assistant_message_id, "
        "character_id = excluded.character_id, "
        "character_name = excluded.character_name, "
        "avatar_preset = excluded.avatar_preset, "
        "avatar_uri = excluded.avatar_uri, "
        "injected_knowledge = excluded.injected_knowledge, "
        "prompt_to_character = excluded.prompt_to_character, "
        "character_reply = excluded.character_reply, "
        "recalled_memories_used = excluded.recalled_memories_used, "
        "triggered_lore_titles_json = excluded.triggered_lore_titles_json, "
        "status = excluded.status, "
        "elapsed_ms = excluded.elapsed_ms, "
        "seq_order = excluded.seq_order, "
        "created_at = excluded.created_at "
        "WHERE session_id = excluded.session_id").arg(prefix))) return false;
    q.addBindValue(record.id);
    q.addBindValue(record.sessionId);
    q.addBindValue(record.assistantMessageId);
    q.addBindValue(record.characterId);
    q.addBindValue(record.characterName);
    q.addBindValue(avatarPresetMeta(record.avatarPreset).key);
    q.addBindValue(record.avatarUri.isEmpty() ? QVariant() : QVariant(record.avatarUri));
    q.addBindValue(sqlText(record.injectedKnowledge));
    q.addBindValue(sqlText(record.promptToCharacter));
    q.addBindValue(sqlText(record.characterReply));
    q.addBindValue(record.recalledMemoriesUsed);
    q.addBindValue(encodeStringList(record.triggeredLoreTitles));
    q.addBindValue(callStatusKey(record.status));
    q.addBindValue(record.elapsedMs.has_value() ? QVariant(record.elapsedMs.value()) : QVariant());
    q.addBindValue(record.seqOrder);
    q.addBindValue(record.createdAt);
    if (!q.exec() || q.numRowsAffected() != 1) return false;
    return true;
}

bool KnowledgeDatabase::upsertCharacterCall(const CharacterInvocationRecord &record) {
    QSqlDatabase database = db();
    WriteTransaction tx(database);
    return tx && Storage::upsertCharacterCallInTx(database, record, false) && tx.commit();
}

// ============================================================================
// 3-Tier Local Knowledge Engine
// ============================================================================

bool KnowledgeDatabase::matchesLoreTriggers(const WorldbookEntry &entry, const QString &scanLower) {
    static const QRegularExpression cleanRe(QStringLiteral("[【】\\[\\]《》()（）]"));
    QString titleClean = entry.title;
    titleClean.replace(cleanRe, QStringLiteral(" "));
    titleClean = titleClean.trimmed().toLower();
    if (titleClean.size() >= 2 && titleClean.size() <= 16 && !titleClean.contains(QLatin1Char(' '))
        && scanLower.contains(titleClean)) {
        return true;
    }
    for (const auto &kw : entry.keywords) {
        const QString clean = kw.trimmed().toLower();
        if (clean.size() >= 2 && scanLower.contains(clean)) return true;
    }
    return false;
}

QStringList KnowledgeDatabase::extractKnowledgeTerms(const QString &rawQuery) {
    const QString sample = rawQuery.size() > 600
        ? (rawQuery.left(360) + QLatin1Char('\n') + rawQuery.right(240))
        : rawQuery;
    QStringList out;
    QSet<QString> seen;
    const auto &stops = stopWords();
    auto addTerm = [&](const QString &t) {
        if (!t.isEmpty() && !seen.contains(t) && !stops.contains(t)) {
            seen.insert(t);
            out.append(t);
        }
    };

    static const QRegularExpression quotedRe(QStringLiteral("[「『“\"]([^「『“\"」』”]{2,16})[」』”\"]"));
    auto qIt = quotedRe.globalMatch(sample);
    while (qIt.hasNext()) {
        const QString inner = qIt.next().captured(1).trimmed().toLower();
        if (inner.size() >= 2 && inner.size() <= 16) addTerm(inner);
    }

    static const QRegularExpression asciiRe(QStringLiteral("[A-Za-z0-9][A-Za-z0-9._-]{1,}"));
    auto aIt = asciiRe.globalMatch(sample);
    while (aIt.hasNext() && out.size() < 64) {
        addTerm(aIt.next().captured(0).toLower());
    }

    static const QRegularExpression cjkRe(QStringLiteral("[\\x{4e00}-\\x{9fff}]{2,}"));
    auto cIt = cjkRe.globalMatch(sample);
    while (cIt.hasNext() && out.size() < 64) {
        const QString run = cIt.next().captured(0);
        for (int len = 3; len >= 2; --len) {
            if (run.size() < len) continue;
            for (int i = 0; i <= run.size() - len && out.size() < 64; ++i) {
                addTerm(run.mid(i, len));
            }
        }
    }
    return out;
}

QPair<QSet<QString>, QSet<QString>> KnowledgeDatabase::queryFtsCandidates(
    const QStringList &terms, const QString &groupId, const QString &characterId) {
    if (groupId.isEmpty() && characterId.isEmpty()) return {};
    QStringList ftsTokens;
    QSet<QString> seen;
    for (const auto &t : terms) {
        const QStringList pieces = tokenizeForFtsIndex(t).split(QLatin1Char(' '), Qt::SkipEmptyParts);
        for (const auto &piece : pieces) {
            if (piece.size() >= 2 && !seen.contains(piece)) {
                seen.insert(piece);
                ftsTokens.append(piece);
                if (ftsTokens.size() >= 20) break;
            }
        }
        if (ftsTokens.size() >= 20) break;
    }
    if (ftsTokens.isEmpty()) return {};

    QSet<QString> loreHits;
    QSet<QString> memHits;
    const QString matchExpr = ftsTokens.join(QStringLiteral(" OR "));
    QSqlDatabase database = db();
    const auto queryByOwner = [&](const QString &kind, const QString &ownerId, QSet<QString> &hits) {
        if (ownerId.isEmpty()) return;
        QSqlQuery q(database);
        if (!q.prepare(QStringLiteral(
                "SELECT d.entity_id "
                "FROM knowledge_fts f "
                "JOIN knowledge_fts_docs d ON d.doc_id = f.docid "
                "WHERE f.tokens MATCH ? AND d.active = 1 AND d.doc_kind = ? AND d.owner_id = ? "
                "LIMIT 64"))) return;
        q.addBindValue(matchExpr);
        q.addBindValue(kind);
        q.addBindValue(ownerId);
        if (q.exec()) {
            while (q.next()) {
                hits.insert(q.value(0).toString());
            }
        }
    };
    queryByOwner(KIND_LORE, groupId, loreHits);
    queryByOwner(KIND_MEMORY, characterId, memHits);
    return {loreHits, memHits};
}

KnowledgeRetrievalResult KnowledgeDatabase::retrieveKnowledge(
    const QString &queryText,
    const QString &recentContextText,
    const QList<WorldbookEntry> &groupEntries,
    const std::optional<CharacterCard> &forCharacter,
    int maxTokenBudget) {
    const QString combinedScanLower = (queryText + QLatin1Char('\n') + recentContextText).toLower();
    QList<WorldbookEntry> enabledEntries;
    for (const auto &e : groupEntries) {
        if (e.enabled) enabledEntries.append(e);
    }

    QStringList blockedSecrets;
    QList<WorldbookEntry> allowedLore;
    if (forCharacter.has_value()) {
        for (const auto &entry : enabledEntries) {
            if (entry.isVisibleToCharacter(forCharacter->id)) {
                allowedLore.append(entry);
            } else if (matchesLoreTriggers(entry, combinedScanLower)) {
                if (!blockedSecrets.contains(entry.title)) blockedSecrets.append(entry.title);
            }
        }
    } else {
        allowedLore = enabledEntries;
    }

    int usedTokens = 0;
    QList<WorldbookEntry> pinnedLore;
    QList<WorldbookEntry> alwaysList;
    for (const auto &e : allowedLore) {
        if (e.activationMode == LoreActivationMode::Always) alwaysList.append(e);
    }
    std::sort(alwaysList.begin(), alwaysList.end(), [](const auto &a, const auto &b) {
        return a.priority > b.priority;
    });
    for (const auto &e : alwaysList) {
        const int tok = estimateTextTokens(e.title + QLatin1Char('\n') + e.content);
        if (usedTokens + tok <= maxTokenBudget) {
            pinnedLore.append(e);
            usedTokens += tok;
        }
    }

    QList<CharacterMemoryEntry> pinnedMemories;
    if (forCharacter.has_value()) {
        for (const auto &mem : forCharacter->memories) {
            if (!mem.isPinned) continue;
            const int tok = estimateTextTokens(mem.content);
            if (usedTokens + tok <= maxTokenBudget) {
                pinnedMemories.append(mem);
                usedTokens += tok;
            }
        }
    }

    QSet<QString> usedLoreIds;
    for (const auto &e : pinnedLore) usedLoreIds.insert(e.id);
    QSet<QString> usedMemIds;
    for (const auto &m : pinnedMemories) usedMemIds.insert(m.id);

    // Tier 2: Deterministic Lorebook Trigger + 1-hop Expansion
    QList<WorldbookEntry> triggeredLore;
    QList<WorldbookEntry> keywordCandidates;
    for (const auto &e : allowedLore) {
        if (!usedLoreIds.contains(e.id) && e.activationMode == LoreActivationMode::Keyword) {
            keywordCandidates.append(e);
        }
    }
    std::sort(keywordCandidates.begin(), keywordCandidates.end(), [](const auto &a, const auto &b) {
        return a.priority > b.priority;
    });
    for (const auto &e : keywordCandidates) {
        if (matchesLoreTriggers(e, combinedScanLower)) {
            const int tok = estimateTextTokens(e.title + QLatin1Char('\n') + e.content);
            if (usedTokens + tok <= maxTokenBudget) {
                triggeredLore.append(e);
                usedLoreIds.insert(e.id);
                usedTokens += tok;
            }
        }
    }
    if (!triggeredLore.isEmpty()) {
        QStringList firstHopParts;
        for (const auto &e : triggeredLore) firstHopParts.append(e.content);
        const QString firstHopLower = firstHopParts.join(QLatin1Char('\n')).toLower();
        for (const auto &e : keywordCandidates) {
            if (usedLoreIds.contains(e.id)) continue;
            if (matchesLoreTriggers(e, firstHopLower)) {
                const int tok = estimateTextTokens(e.title + QLatin1Char('\n') + e.content);
                if (usedTokens + tok <= maxTokenBudget) {
                    triggeredLore.append(e);
                    usedLoreIds.insert(e.id);
                    usedTokens += tok;
                }
            }
        }
    }

    // Tier 3: FTS4 + IDF Hybrid Retrieval
    QList<WorldbookEntry> ftsRecalledLore;
    QList<CharacterMemoryEntry> recalledMemories;
    const QStringList queryTerms = extractKnowledgeTerms(queryText);

    if (!queryTerms.isEmpty() && usedTokens < maxTokenBudget) {
        const QString gid = groupEntries.isEmpty() ? QString() : groupEntries.first().groupId;
        const QString cid = forCharacter.has_value() ? forCharacter->id : QString();
        const auto ftsIds = queryFtsCandidates(queryTerms, gid, cid);

        QList<WorldbookEntry> remainingLore;
        for (const auto &e : allowedLore) {
            if (usedLoreIds.contains(e.id)) continue;
            if (e.activationMode == LoreActivationMode::Keyword
                || (!forCharacter.has_value() && e.activationMode == LoreActivationMode::ManualOnly)) {
                remainingLore.append(e);
            }
        }
        if (!remainingLore.isEmpty()) {
            const auto ranked = scoreDocumentsByIdf<WorldbookEntry>(
                remainingLore,
                queryTerms,
                ftsIds.first,
                [](const WorldbookEntry &e) {
                    return e.title + QLatin1Char(' ') + e.keywords.join(QLatin1Char(' ')) + QLatin1Char('\n') + e.content;
                },
                [](const WorldbookEntry &e) {
                    QStringList k = e.keywords;
                    k.append(e.title);
                    return k;
                },
                [](const WorldbookEntry &e) { return e.id; });
            for (int i = 0; i < std::min<int>(3, ranked.size()); ++i) {
                const auto &e = ranked[i].first;
                const int tok = estimateTextTokens(e.title + QLatin1Char('\n') + e.content);
                if (usedTokens + tok <= maxTokenBudget) {
                    ftsRecalledLore.append(e);
                    usedLoreIds.insert(e.id);
                    usedTokens += tok;
                }
            }
        }

        if (forCharacter.has_value()) {
            QList<CharacterMemoryEntry> unpinnedMems;
            for (const auto &m : forCharacter->memories) {
                if (!usedMemIds.contains(m.id)) unpinnedMems.append(m);
            }
            for (const auto &m : unpinnedMems) {
                bool hit = false;
                for (const auto &kw : m.keywords) {
                    if (kw.size() >= 2 && combinedScanLower.contains(kw.toLower())) {
                        hit = true;
                        break;
                    }
                }
                if (hit) {
                    const int tok = estimateTextTokens(m.content);
                    if (usedTokens + tok <= maxTokenBudget) {
                        recalledMemories.append(m);
                        usedMemIds.insert(m.id);
                        usedTokens += tok;
                    }
                }
            }
            QList<CharacterMemoryEntry> leftForIdf;
            for (const auto &m : unpinnedMems) {
                if (!usedMemIds.contains(m.id)) leftForIdf.append(m);
            }
            if (!leftForIdf.isEmpty()) {
                const auto ranked = scoreDocumentsByIdf<CharacterMemoryEntry>(
                    leftForIdf,
                    queryTerms,
                    ftsIds.second,
                    [](const CharacterMemoryEntry &m) {
                        return m.keywords.join(QLatin1Char(' ')) + QLatin1Char('\n') + m.content;
                    },
                    [](const CharacterMemoryEntry &m) { return m.keywords; },
                    [](const CharacterMemoryEntry &m) { return m.id; });
                for (int i = 0; i < std::min<int>(4, ranked.size()); ++i) {
                    const auto &m = ranked[i].first;
                    const int tok = estimateTextTokens(m.content);
                    if (usedTokens + tok <= maxTokenBudget) {
                        recalledMemories.append(m);
                        usedMemIds.insert(m.id);
                        usedTokens += tok;
                    }
                }
            }
        }
    }

    return KnowledgeRetrievalResult{
        pinnedLore,
        triggeredLore,
        ftsRecalledLore,
        pinnedMemories,
        recalledMemories,
        blockedSecrets,
    };
}

CreationGroup KnowledgeDatabase::seedDemoProject() {
    const qint64 now = nowMs();
    const QString charShenId = QStringLiteral("demo_char_shen_qinghe");
    const QString charSuId = QStringLiteral("demo_char_su_wanqing");
    const QString groupId = QStringLiteral("demo_group_changan_rain");

    CharacterCard shen;
    shen.id = charShenId;
    shen.name = QStringLiteral("沈清河");
    shen.aliases = {QStringLiteral("沈帅"), QStringLiteral("沈大人"), QStringLiteral("不良帅")};
    shen.avatarPreset = CharacterAvatarPreset::InkSword;
    shen.personality = QStringLiteral(
        "冷峻克制、毒舌护短、极度敏锐。说话言简意赅，从不废话客套；思考或起疑时习惯用拇指轻轻摩挲腰间横刀刀柄；对陌生人称「阁下」，对熟人直呼其名，绝不会轻易表露内心柔软的一面。");
    shen.persona = QStringLiteral(
        "长安不良人司执刀统领，表面是铁血无情的朝廷鹰犬，实则在暗中追查十年前太液池血案的真相。武功路数为「惊蛰十三刀」，最忌讳别人拿手下兄弟的性命做筹码。");
    shen.createdAt = now - 50000;
    shen.updatedAt = now;
    shen.memories = {
        {QStringLiteral("demo_mem_shen_1"), charShenId,
         QStringLiteral("三日前在朱雀大街古玩摊截获半块刻有「青鸾」暗纹的残玉，怀疑与当年太液池旧案有关。"),
         {QStringLiteral("青鸾"), QStringLiteral("残玉"), QStringLiteral("朱雀大街")}, true, {}, now - 30000, now - 30000},
        {QStringLiteral("demo_mem_shen_2"), charShenId,
         QStringLiteral("曾欠鬼市药庐苏晚晴一次救命之恩，嘴上嫌她配的药苦，但每次受伤仍只信她的金疮药。"),
         {QStringLiteral("苏晚晴"), QStringLiteral("药庐"), QStringLiteral("救命之恩"), QStringLiteral("金疮药")}, false, {}, now - 20000, now - 20000},
    };

    CharacterCard su;
    su.id = charSuId;
    su.name = QStringLiteral("苏晚晴");
    su.aliases = {QStringLiteral("苏姑娘"), QStringLiteral("苏医女"), QStringLiteral("小医仙")};
    su.avatarPreset = CharacterAvatarPreset::JadeHerb;
    su.personality = QStringLiteral(
        "表面温婉笑眯眯、说话慢条斯理，实则腹黑记仇、算账极精。常自称「小女子」，喜欢用草药与毒理打比方（如「这人心呐，比断肠草还难熬」），越生气笑得越甜。");
    su.persona = QStringLiteral(
        "长安西市地下「鬼市药庐」当代传人，医毒双绝，认钱也认理。掌握长安三教九流的地下情报网，但对朝堂高层的机密并不全知。");
    su.createdAt = now - 40000;
    su.updatedAt = now;
    su.memories = {
        {QStringLiteral("demo_mem_su_1"), charSuId,
         QStringLiteral("沈清河上次赊了药庐三瓶上品雪蟾散还没结清银子，见面总要敲打他记着账。"),
         {QStringLiteral("沈清河"), QStringLiteral("雪蟾散"), QStringLiteral("赊账"), QStringLiteral("银子")}, true, {}, now - 25000, now - 25000},
        {QStringLiteral("demo_mem_su_2"), charSuId,
         QStringLiteral("昨夜有一名黑衣哑仆来药庐求购能解「寒鸦散」奇毒的药引，留下一枚带铜绿的旧宫钱。"),
         {QStringLiteral("寒鸦散"), QStringLiteral("奇毒"), QStringLiteral("黑衣"), QStringLiteral("宫钱")}, false, {}, now - 15000, now - 15000},
    };

    CreationGroup demoGroup;
    demoGroup.id = groupId;
    demoGroup.name = QStringLiteral("《长安夜雨 · 诡案录》");
    demoGroup.description = QStringLiteral("架空盛唐悬疑群像创作企划：夜禁后的长安暗流涌动，主会话可按需透传线索并调度角色接口演练对手戏。");
    demoGroup.characterIds = {charShenId, charSuId};
    demoGroup.createdAt = now - 10000;
    demoGroup.updatedAt = now;

    const QList<WorldbookEntry> entries = {
        {QStringLiteral("demo_lore_1"), groupId, QStringLiteral("永夜宵禁与鬼市规矩"), QStringLiteral("世界观法则"),
         QStringLiteral("长安城每逢戌时击鼓八百声闭坊宵禁，坊间严禁私行；唯独西市地下水道连通的「鬼市」彻夜燃青灯开市。鬼市铁律：入市不问出身，但严禁动用官府腰牌拿人，违者将被鬼市十八坊共逐。"),
         {QStringLiteral("宵禁"), QStringLiteral("鬼市"), QStringLiteral("西市"), QStringLiteral("规矩")},
         LoreActivationMode::Always, LoreVisibilityScope::AllCharacters, {}, 100, true, now, now},
        {QStringLiteral("demo_lore_2"), groupId, QStringLiteral("青鸾残玉与寒鸦散"), QStringLiteral("关键道具"),
         QStringLiteral("「青鸾残玉」原为前朝皇室暗卫信物，一分为二，合璧可开启大明宫地库；而奇毒「寒鸦散」正是当年看守地库死士所用的独门剧毒，中毒者脉象如寒冰凝滞，唯有鬼市药庐的赤阳花可解。"),
         {QStringLiteral("青鸾"), QStringLiteral("残玉"), QStringLiteral("寒鸦散"), QStringLiteral("赤阳花"), QStringLiteral("地库")},
         LoreActivationMode::Keyword, LoreVisibilityScope::AllCharacters, {}, 80, true, now, now},
        {QStringLiteral("demo_lore_3"), groupId, QStringLiteral("沈清河的密信（仅沈清河知情）"), QStringLiteral("角色机密"),
         QStringLiteral("今晨沈清河收到神秘上线密信，信中警告：药庐附近已有内卫暗哨潜伏，切勿在苏晚晴面前暴露自己正在追查太液池旧案，以免连累药庐满门。"),
         {QStringLiteral("密信"), QStringLiteral("暗哨"), QStringLiteral("内卫"), QStringLiteral("药庐"), QStringLiteral("苏晚晴")},
         LoreActivationMode::Keyword, LoreVisibilityScope::SpecificCharacters, {charShenId}, 85, true, now, now},
        {QStringLiteral("demo_lore_4"), groupId, QStringLiteral("幕后真相伏笔（仅主会话导演可见）"), QStringLiteral("核心大纲机密"),
         QStringLiteral("【全局隐藏大纲，任何角色目前均不知情】十年前太液池血案的真正幕后主使正是当今礼部尚书裴寂，昨夜去药庐求药的黑衣哑仆其实是裴府逃出的老管家。导演推进剧情时只可流露蛛丝马迹，不可让角色直接未卜先知点破裴寂之名。"),
         {QStringLiteral("太液池"), QStringLiteral("真凶"), QStringLiteral("幕后"), QStringLiteral("黑衣"), QStringLiteral("哑仆"), QStringLiteral("裴寂")},
         LoreActivationMode::Always, LoreVisibilityScope::DirectorOnly, {}, 95, true, now, now},
    };

    QSqlDatabase database = db();
    WriteTransaction tx(database);
    if (!tx || !upsertCharacterInTx(database, shen) || !upsertCharacterInTx(database, su)
        || !upsertCreationGroupInTx(database, demoGroup)
        || !std::all_of(entries.cbegin(), entries.cend(), [&](const auto &e) { return upsertWorldbookEntryInTx(database, e); })
        || !tx.commit()) {
        demoGroup.id.clear();
    }
    return demoGroup;
}

} // namespace Nuwa
