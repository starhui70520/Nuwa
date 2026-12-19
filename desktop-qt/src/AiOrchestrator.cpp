/**
 * @file AiOrchestrator.cpp
 * @brief 多协议 SSE 流式网络引擎、导演-角色两阶段多智能体编排器与记忆提取器实现。
 *
 * 模块职责：
 * - 实现 OpenAI (`/v1/chat/completions`)、Anthropic (`/v1/messages` 及 DeepSeek Anthropic 兼容路径) 与 Google Gemini (`:streamGenerateContent?alt=sse`) 的端点规范化与请求报文构造。
 * - 实现 `CharacterCreationService` 全部提示词模板、XML 调用提取（单轮最多 3 次调用）、流式半截 `<call_character` 标签遮蔽与记忆 JSON 数组提取去重。
 * - 实现 `SseStreamSession` 按字节流增量切分 CR/LF 行、校验完成原因与拒绝工具调用/拒绝响应等非正文早停，并在各协议端点返回 400/422 且未吐字时自动剥离 `thinking` / `thinkingConfig` 字段重试一次。
 * - 实现 `ChatTurnController` 与 `MemoryExtractController` 状态流转与取消清理。
 *
 * 调用链与依赖：
 * - 上游：`MainWindow` 创建并监听信号；`TestCore` / `TestCredentials` 单元测试验证。
 * - 下游：`KnowledgeDatabase`（本地三层知识检索与记忆写入）与 `QNetworkAccessManager`（180 秒传输超时、仅允许同源重定向 `SameOriginRedirectPolicy`）。
 *
 * 核心安全与协议约束：
 * - 网络层锁定 `SameOriginRedirectPolicy`，防止自定义网关跨域重定向导致 `Authorization` / `x-api-key` / `x-goog-api-key` 凭据泄露至第三方源。
 * - 子角色调用固定关闭深度思考 (`thinkingEnabled = false`) 且不携带导演主会话历史，仅接收经信息迷雾过滤后的角色知识切片与导演显式透传的 `<knowledge>`，从协议层杜绝角色串戏。
 */
#include "AiOrchestrator.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkRequest>
#include <QRegularExpression>
#include <QUrl>
#include <algorithm>

namespace Nuwa {

namespace {
const QString OPEN_TAG_PREFIX = QStringLiteral("<call_character");
const QString CLOSE_TAG = QStringLiteral("</call_character>");

/** 规范化 OpenAI 兼容协议流式对话端点 URL（自动补全 `/chat/completions` 或 `/v1/chat/completions`）。 */
QString normalizeOpenAiEndpoint(const QString &baseUrl) {
    QString url = baseUrl.trimmed();
    while (url.endsWith(QLatin1Char('/'))) url.chop(1);
    if (url.endsWith(QStringLiteral("/chat/completions"))) return url;
    static const QRegularExpression verRe(QStringLiteral("/v\\d+$"));
    if (url.endsWith(QStringLiteral("/v1")) || verRe.match(url).hasMatch()) {
        return url + QStringLiteral("/chat/completions");
    }
    return url + QStringLiteral("/v1/chat/completions");
}

/** 规范化 Anthropic Messages 协议端点 URL（针对 `api.deepseek.com` 自动补全 `/anthropic/v1/messages`）。 */
QString normalizeAnthropicEndpoint(const QString &baseUrl) {
    QString url = baseUrl.trimmed();
    while (url.endsWith(QLatin1Char('/'))) url.chop(1);
    if (url.endsWith(QStringLiteral("/messages"))) return url;
    if (url.toLower().contains(QStringLiteral("api.deepseek.com")) && !url.toLower().contains(QStringLiteral("/anthropic"))) {
        return url + QStringLiteral("/anthropic/v1/messages");
    }
    if (url.endsWith(QStringLiteral("/v1"))) return url + QStringLiteral("/messages");
    return url + QStringLiteral("/v1/messages");
}

/** 规范化 Google Gemini SSE 流式生成端点 URL（剥离冗余 `models/` 前缀并拼接 `:streamGenerateContent?alt=sse`）。 */
QString normalizeGeminiEndpoint(const QString &baseUrl, const QString &model) {
    QString url = baseUrl.trimmed();
    while (url.endsWith(QLatin1Char('/'))) url.chop(1);
    QString cleanModel = model.trimmed().isEmpty() ? Defaults::DefaultGeminiModel : model.trimmed();
    if (cleanModel.startsWith(QStringLiteral("models/"))) cleanModel = cleanModel.mid(7);
    if (url.contains(QStringLiteral("/v1beta"))) {
        return url + QStringLiteral("/models/") + cleanModel + QStringLiteral(":streamGenerateContent?alt=sse");
    }
    return url + QStringLiteral("/v1beta/models/") + cleanModel + QStringLiteral(":streamGenerateContent?alt=sse");
}
} // namespace

// ============================================================================
// CharacterCreationService (1:1 Port of Android CharacterCreationService.kt)
// ============================================================================

QString CharacterCreationService::buildCharacterSystemPrompt(
    const CharacterCard &character,
    const std::optional<CreationGroup> &group,
    const QList<WorldbookEntry> &pinnedLore,
    const QList<CharacterMemoryEntry> &pinnedMemories,
    bool isSubAgentInvocation) {
    QString out;
    out += QStringLiteral("你将严格扮演角色「%1」").arg(character.name);
    if (!character.aliases.isEmpty()) {
        out += QStringLiteral("（别名/称呼：%1）").arg(character.aliases.join(QStringLiteral("、")));
    }
    out += QStringLiteral("。\n\n");

    out += QStringLiteral("【角色性格与语言风格】\n");
    out += (character.personality.trimmed().isEmpty() ? QStringLiteral("贴合角色身份自然表达。") : character.personality.trimmed());
    out += QStringLiteral("\n\n");

    out += QStringLiteral("【角色设定与背景】\n");
    out += (character.persona.trimmed().isEmpty() ? QStringLiteral("暂无额外设定。") : character.persona.trimmed());
    out += QStringLiteral("\n\n");

    if (group.has_value()) {
        out += QStringLiteral("【所属世界/企划：%1】\n").arg(group->name);
        if (!group->description.trimmed().isEmpty()) {
            out += group->description.trimmed() + QLatin1Char('\n');
        }
        out += QLatin1Char('\n');
    }

    if (!pinnedLore.isEmpty()) {
        out += QStringLiteral("【常驻世界观法则（角色已知）】\n");
        for (const auto &lore : pinnedLore) {
            out += QStringLiteral("- 《%1》：%2\n").arg(lore.title, lore.content.trimmed());
        }
        out += QLatin1Char('\n');
    }

    if (!pinnedMemories.isEmpty()) {
        out += QStringLiteral("【角色核心长期记忆】\n");
        for (const auto &mem : pinnedMemories) {
            out += QStringLiteral("- %1\n").arg(mem.content.trimmed());
        }
        out += QLatin1Char('\n');
    }

    out += QStringLiteral("【演绎铁律】\n");
    out += QStringLiteral("1. 始终以「%1」的第一视角、性格底色与口癖作出反应，严禁跳出角色解释设定或自称AI。\n").arg(character.name);
    out += QStringLiteral("2. 严守认知边界：你只知道上述设定、你自己的记忆以及当前场景明确告知你的信息，绝不开启上帝视角未卜先知。\n");
    if (isSubAgentInvocation) {
        out += QStringLiteral(
            "3. 当前你正被创作主会话调用「角色对话接口」：请直接给出「%1」在当下情境中的真实动作神态、心理直觉与原声台词（精炼鲜活，120～360字左右），供主会话采纳成文。")
                   .arg(character.name);
    } else {
        out += QStringLiteral("3. 自然承接用户互动，兼具贴合人设的动作神态细节与鲜活台词。");
    }
    return out;
}

QString CharacterCreationService::buildDynamicCharacterKnowledgePrefix(
    const KnowledgeRetrievalResult &retrieval,
    const QString &injectedDirectorKnowledge) {
    QList<WorldbookEntry> dynamicLore = retrieval.triggeredLore;
    dynamicLore.append(retrieval.ftsRecalledLore);
    const auto &dynamicMems = retrieval.recalledMemories;
    const QString cleanInjected = injectedDirectorKnowledge.trimmed();
    if (dynamicLore.isEmpty() && dynamicMems.isEmpty() && cleanInjected.isEmpty()) return {};

    QString out = QStringLiteral("<character_context_slice>\n");
    if (!cleanInjected.isEmpty()) {
        out += QStringLiteral("【当前场景与主会话透传背景】\n") + cleanInjected + QLatin1Char('\n');
    }
    if (!dynamicLore.isEmpty()) {
        out += QStringLiteral("【关联世界书设定（角色知情范围）】\n");
        for (const auto &e : dynamicLore) {
            out += QStringLiteral("- [%1] %2：%3\n").arg(e.category, e.title, e.content.trimmed());
        }
    }
    if (!dynamicMems.isEmpty()) {
        out += QStringLiteral("【唤醒的角色相关记忆】\n");
        for (const auto &m : dynamicMems) {
            out += QStringLiteral("- %1\n").arg(m.content.trimmed());
        }
    }
    out += QStringLiteral("</character_context_slice>");
    return out;
}

QString CharacterCreationService::buildCreationDirectorSystemPrompt(
    const QString &baseSystemPrompt,
    const CreationGroup &group,
    const QList<CharacterCard> &cast,
    const QList<WorldbookEntry> &pinnedDirectorLore) {
    QString out;
    if (!baseSystemPrompt.trimmed().isEmpty()) {
        out += baseSystemPrompt.trimmed() + QStringLiteral("\n\n");
    }
    out += QStringLiteral("你当前处于创作分组「%1」的主控创作会话（导演与叙事统筹 Agent）。\n").arg(group.name);
    if (!group.description.trimmed().isEmpty()) {
        out += QStringLiteral("企划简介：%1\n").arg(group.description.trimmed());
    }
    out += QLatin1Char('\n');

    if (!pinnedDirectorLore.isEmpty()) {
        out += QStringLiteral("【世界书常驻设定与导演大纲】\n");
        for (const auto &lore : pinnedDirectorLore) {
            QString scopeTag;
            switch (lore.visibilityScope) {
            case LoreVisibilityScope::DirectorOnly: scopeTag = QStringLiteral("（仅导演主会话机密，角色不知情）"); break;
            case LoreVisibilityScope::SpecificCharacters: scopeTag = QStringLiteral("（仅部分指定角色知情）"); break;
            case LoreVisibilityScope::AllCharacters: scopeTag = QStringLiteral("（公开常识）"); break;
            }
            out += QStringLiteral("- 《%1》%2：%3\n").arg(lore.title, scopeTag, lore.content.trimmed());
        }
        out += QLatin1Char('\n');
    }

    if (!cast.isEmpty()) {
        out += QStringLiteral("【本创作分组可调用的独立角色对话接口】\n");
        for (const auto &c : cast) {
            const QString aliasNote = c.aliases.isEmpty()
                ? QString()
                : QStringLiteral("（别名：%1）").arg(c.aliases.join(QLatin1Char('/')));
            out += QStringLiteral("- 角色名：「%1」%2｜性格摘要：%3｜设定摘要：%4\n")
                       .arg(c.name, aliasNote, c.personality.trimmed().left(90), c.persona.trimmed().left(90));
        }
        out += QLatin1Char('\n');
        out += QStringLiteral(
            "【角色对话接口调用协议（重要）】\n"
            "当剧情推进、场景描写或用户提问涉及到上述某个（或某几个）角色出场发言、做决策或产生心理/动作反应时（尤其是用户点名或 @角色 时），请先调用该角色的对话接口获取其本色反应，不要直接越俎代庖替角色编造台词！\n"
            "调用方式：在输出正文前，先严格按以下 XML 格式输出 1～2 个调用块，并在输出完 `</call_character>` 后立即停止本轮输出，等待系统返回 `<character_response>`：\n"
            "<call_character name=\"角色精确名称\">\n"
            "<knowledge>你选择性透露给该角色的当前环境、前情背景与线索（严禁把该角色不知情的「仅导演机密」透传给角色！）</knowledge>\n"
            "<prompt>当前向该角色抛出的具体情境、对手言行或需要TA回应的问题</prompt>\n"
            "</call_character>\n\n"
            "收到系统回传的 `<character_response name=\"...\">...</character_response>` 后，请直接利用并融合该角色的真实台词、神态与态度，输出连贯、高质量的最终正文或回复（此时不要再输出 `<call_character>` 标签）。\n"
            "若用户仅在进行纯大纲探讨、设定咨询且无需角色出场发言，则无需输出 `<call_character>`，直接正常回复即可。");
    }
    return out;
}

QString CharacterCreationService::buildDirectorTurnKnowledgePrefix(const KnowledgeRetrievalResult &retrieval) {
    QList<WorldbookEntry> dynamicLore = retrieval.triggeredLore;
    dynamicLore.append(retrieval.ftsRecalledLore);
    if (dynamicLore.isEmpty()) return {};
    QString out = QStringLiteral("<worldbook_recalled_context>\n");
    for (const auto &lore : dynamicLore) {
        QString note;
        if (lore.visibilityScope == LoreVisibilityScope::DirectorOnly) {
            note = QStringLiteral(" [导演隐藏机密·勿直接透传给不知情角色]");
        } else if (lore.visibilityScope == LoreVisibilityScope::SpecificCharacters) {
            note = QStringLiteral(" [仅特定角色知情]");
        }
        out += QStringLiteral("- 《%1》%2：%3\n").arg(lore.title, note, lore.content.trimmed());
    }
    out += QStringLiteral("</worldbook_recalled_context>");
    return out;
}

std::optional<CharacterCard> CharacterCreationService::matchCharacterInCast(
    const QString &rawName, const QList<CharacterCard> &cast) {
    QString clean = rawName.trimmed();
    if (clean.startsWith(QChar(0x300C)) && clean.endsWith(QChar(0x300D))) clean = clean.mid(1, clean.size() - 2);
    if (clean.startsWith(QLatin1Char('"')) && clean.endsWith(QLatin1Char('"'))) clean = clean.mid(1, clean.size() - 2);
    clean = clean.trimmed();
    if (clean.isEmpty() || cast.isEmpty()) return std::nullopt;
    const QString lower = clean.toLower();
    for (const auto &c : cast) {
        if (c.name.trimmed().toLower() == lower) return c;
    }
    for (const auto &c : cast) {
        for (const auto &a : c.aliases) {
            if (a.trimmed().toLower() == lower) return c;
        }
    }
    for (const auto &c : cast) {
        const QString cl = c.name.toLower();
        if (cl.contains(lower) || lower.contains(cl)) return c;
    }
    return std::nullopt;
}

QPair<QString, QList<ParsedCharacterCall>> CharacterCreationService::extractCharacterCalls(const QString &rawText) {
    static const QRegularExpression callRe(
        QStringLiteral("<call_character\\b([^>]*)>([\\s\\S]*?)</call_character>"),
        QRegularExpression::CaseInsensitiveOption);
    static const QRegularExpression nameRe(
        QStringLiteral("name\\s*=\\s*[\"'「]([^\"'」]+)[\"'」]"),
        QRegularExpression::CaseInsensitiveOption);
    static const QRegularExpression knowRe(
        QStringLiteral("<knowledge>([\\s\\S]*?)</knowledge>"),
        QRegularExpression::CaseInsensitiveOption);
    static const QRegularExpression promptRe(
        QStringLiteral("<prompt>([\\s\\S]*?)</prompt>"),
        QRegularExpression::CaseInsensitiveOption);

    auto it = callRe.globalMatch(rawText);
    QList<QRegularExpressionMatch> matches;
    while (it.hasNext()) matches.append(it.next());
    if (matches.isEmpty()) return {rawText, {}};

    const QString preText = rawText.left(matches.first().capturedStart()).trimmed();
    QList<ParsedCharacterCall> calls;
    for (const auto &m : matches) {
        const QString attrs = m.captured(1);
        const QString inner = m.captured(2);
        const QString attrName = nameRe.match(attrs).captured(1).trimmed();
        const QString knowledge = knowRe.match(inner).captured(1).trimmed();
        const auto pm = promptRe.match(inner);
        QString prompt;
        if (pm.hasMatch()) {
            prompt = pm.captured(1).trimmed();
        } else {
            prompt = inner;
            prompt.remove(knowRe);
            prompt = prompt.trimmed();
        }
        if (!attrName.isEmpty() && !prompt.isEmpty()) {
            calls.append({attrName, knowledge, prompt});
            if (calls.size() >= 3) break;
        }
    }
    return {preText, calls};
}

QString CharacterCreationService::visibleDirectorStreamPrefix(const QString &rawStreamed) {
    const QString lower = rawStreamed.toLower();
    const qsizetype fullIdx = lower.indexOf(OPEN_TAG_PREFIX);
    if (fullIdx >= 0) {
        QString res = rawStreamed.left(fullIdx);
        while (!res.isEmpty() && res.back().isSpace()) res.chop(1);
        return res;
    }
    const qsizetype maxCheck = std::min<qsizetype>(OPEN_TAG_PREFIX.size() - 1, lower.size());
    for (qsizetype len = maxCheck; len >= 1; --len) {
        const QString tail = lower.right(len);
        if (OPEN_TAG_PREFIX.startsWith(tail)) {
            return rawStreamed.left(rawStreamed.size() - len);
        }
    }
    return rawStreamed;
}

bool CharacterCreationService::shouldCutoverToCharacterExecution(const QString &rawStreamed) {
    const QString lower = rawStreamed.toLower();
    const qsizetype lastClose = lower.lastIndexOf(CLOSE_TAG);
    if (lastClose < 0) return false;
    const QString afterClose = lower.mid(lastClose + CLOSE_TAG.size());
    if (afterClose.contains(QStringLiteral("<call_"))) return false;
    const QString trimmedAfter = afterClose.trimmed();
    if (trimmedAfter.startsWith(QLatin1Char('<'))) {
        if (OPEN_TAG_PREFIX.startsWith(trimmedAfter.left(OPEN_TAG_PREFIX.size()))) return false;
    }
    return trimmedAfter.size() > 18;
}

QList<CharacterMemoryEntry> CharacterCreationService::parseExtractedMemoriesJson(
    const QString &raw,
    const QString &characterId,
    const QSet<QString> &existingContents,
    const QString &sourceSessionId) {
    const qsizetype start = raw.indexOf(QLatin1Char('['));
    const qsizetype end = raw.lastIndexOf(QLatin1Char(']'));
    if (start < 0 || end <= start) return {};
    const QJsonDocument doc = QJsonDocument::fromJson(raw.mid(start, end - start + 1).toUtf8());
    if (!doc.isArray()) return {};
    const QJsonArray arr = doc.array();
    const qint64 now = nowMs();
    QList<CharacterMemoryEntry> out;
    const int limit = std::min<int>(5, arr.size());
    for (int i = 0; i < limit; ++i) {
        if (!arr[i].isObject()) continue;
        const QJsonObject obj = arr[i].toObject();
        const QString content = obj.value(QStringLiteral("content")).toString().trimmed();
        if (content.size() < 4 || existingContents.contains(content)) continue;
        QStringList kws;
        QSet<QString> seenKw;
        for (const auto &kv : obj.value(QStringLiteral("keywords")).toArray()) {
            const QString ks = kv.toString().trimmed();
            if (ks.size() >= 2 && ks.size() <= 20 && !seenKw.contains(ks)) {
                seenKw.insert(ks);
                kws.append(ks);
            }
        }
        CharacterMemoryEntry entry;
        entry.id = newId();
        entry.characterId = characterId;
        entry.content = content;
        entry.keywords = kws;
        entry.isPinned = obj.value(QStringLiteral("pinned")).toBool(false);
        entry.sourceSessionId = sourceSessionId;
        entry.createdAt = now + i;
        entry.updatedAt = now + i;
        out.append(entry);
    }
    return out;
}

// ============================================================================
// SseStreamSession (Native QtNetwork Async SSE Streaming)
// ============================================================================

QList<ChatMessage> replayableHistory(const QList<ChatMessage> &history) {
    QList<ChatMessage> result;
    const auto valid = [](const ChatMessage &message) {
        return message.status == QLatin1String("done") && message.errorMessage.trimmed().isEmpty()
            && !message.content.trimmed().isEmpty();
    };
    for (qsizetype i = 1; i < history.size(); ++i) {
        const auto &question = history[i - 1];
        const auto &answer = history[i];
        if (question.role == QLatin1String("user") && answer.role == QLatin1String("assistant")
            && valid(question) && valid(answer)) {
            result.append(question);
            result.append(answer);
        }
    }
    return result;
}

SseStreamSession::SseStreamSession(QNetworkAccessManager *nam, const SseRequestSpec &spec, QObject *parent)
    : QObject(parent), m_nam(nam), m_spec(spec) {
    m_spec.history = replayableHistory(spec.history);
}

void SseStreamSession::start() {
    if (m_spec.secret.trimmed().isEmpty()) {
        emit failed(AppSettings::missingCredentialHint());
        return;
    }
    const QString lowerUrl = m_spec.baseUrl.toLower();
    const bool includeThinking = m_spec.thinkingEnabled
        && (m_spec.protocol != ApiProtocol::OpenAI
            || lowerUrl.contains(QStringLiteral("deepseek.com"))
            || lowerUrl.contains(QStringLiteral("rankai.rankchord.com")));
    launchRequest(includeThinking);
}

void SseStreamSession::abort(bool silent) {
    m_aborted = true;
    m_silentAbort = silent;
    if (m_reply) {
        m_reply->abort();
    }
}

void SseStreamSession::launchRequest(bool includeThinking) {
    m_lineBuf.clear();
    m_eventData.clear();
    m_streamError.clear();
    m_protocolFinished = false;
    m_hasVisibleText = false;
    m_receivedAnyDelta = false;

    QString endpoint;
    QJsonObject body;
    QNetworkRequest req;
    req.setHeader(QNetworkRequest::ContentTypeHeader, QStringLiteral("application/json"));
    req.setRawHeader("Accept", "text/event-stream");
    req.setRawHeader("User-Agent", "NuwaPC-QtCpp/0.3.3");
    req.setTransferTimeout(180000);

    if (m_spec.protocol == ApiProtocol::OpenAI) {
        endpoint = normalizeOpenAiEndpoint(m_spec.baseUrl);
        req.setRawHeader("Authorization", QByteArray("Bearer ") + m_spec.secret.trimmed().toUtf8());
        QJsonArray msgs;
        if (!m_spec.systemPrompt.trimmed().isEmpty()) {
            msgs.append(QJsonObject{{QStringLiteral("role"), QStringLiteral("system")}, {QStringLiteral("content"), m_spec.systemPrompt.trimmed()}});
        }
        for (const auto &m : m_spec.history) {
            msgs.append(QJsonObject{{QStringLiteral("role"), m.role}, {QStringLiteral("content"), m.content}});
        }
        msgs.append(QJsonObject{{QStringLiteral("role"), QStringLiteral("user")}, {QStringLiteral("content"), m_spec.questionText}});
        body.insert(QStringLiteral("model"), m_spec.model);
        body.insert(QStringLiteral("messages"), msgs);
        body.insert(QStringLiteral("stream"), true);
        if (includeThinking) {
            body.insert(QStringLiteral("thinking"), QJsonObject{{QStringLiteral("type"), QStringLiteral("enabled")}});
        }
    } else if (m_spec.protocol == ApiProtocol::Anthropic) {
        endpoint = normalizeAnthropicEndpoint(m_spec.baseUrl);
        req.setRawHeader("x-api-key", m_spec.secret.trimmed().toUtf8());
        req.setRawHeader("anthropic-version", "2023-06-01");
        QJsonArray msgs;
        for (const auto &m : m_spec.history) {
            msgs.append(QJsonObject{{QStringLiteral("role"), m.role}, {QStringLiteral("content"), m.content}});
        }
        msgs.append(QJsonObject{{QStringLiteral("role"), QStringLiteral("user")}, {QStringLiteral("content"), m_spec.questionText}});
        body.insert(QStringLiteral("model"), m_spec.model);
        body.insert(QStringLiteral("max_tokens"), 8192);
        body.insert(QStringLiteral("stream"), true);
        body.insert(QStringLiteral("messages"), msgs);
        if (!m_spec.systemPrompt.trimmed().isEmpty()) {
            body.insert(QStringLiteral("system"), m_spec.systemPrompt.trimmed());
        }
        if (includeThinking) {
            body.insert(QStringLiteral("thinking"), QJsonObject{{QStringLiteral("type"), QStringLiteral("enabled")}, {QStringLiteral("budget_tokens"), 4096}});
        }
    } else {
        endpoint = normalizeGeminiEndpoint(m_spec.baseUrl, m_spec.model);
        req.setRawHeader("x-goog-api-key", m_spec.secret.trimmed().toUtf8());
        QJsonArray contents;
        for (const auto &m : m_spec.history) {
            const QString gRole = (m.role == QLatin1String("assistant")) ? QStringLiteral("model") : QStringLiteral("user");
            contents.append(QJsonObject{
                {QStringLiteral("role"), gRole},
                {QStringLiteral("parts"), QJsonArray{QJsonObject{{QStringLiteral("text"), m.content}}}},
            });
        }
        contents.append(QJsonObject{
            {QStringLiteral("role"), QStringLiteral("user")},
            {QStringLiteral("parts"), QJsonArray{QJsonObject{{QStringLiteral("text"), m_spec.questionText}}}},
        });
        body.insert(QStringLiteral("contents"), contents);
        if (!m_spec.systemPrompt.trimmed().isEmpty()) {
            body.insert(QStringLiteral("systemInstruction"),
                        QJsonObject{{QStringLiteral("parts"), QJsonArray{QJsonObject{{QStringLiteral("text"), m_spec.systemPrompt.trimmed()}}}}});
        }
        if (includeThinking) {
            body.insert(QStringLiteral("generationConfig"),
                        QJsonObject{{QStringLiteral("thinkingConfig"), QJsonObject{{QStringLiteral("includeThoughts"), true}}}});
        }
    }

    req.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::SameOriginRedirectPolicy);
    req.setUrl(QUrl(endpoint));
    m_reply = m_nam->post(req, QJsonDocument(body).toJson(QJsonDocument::Compact));
    m_reply->setProperty("hadThinking", includeThinking);
    connect(m_reply, &QNetworkReply::readyRead, this, &SseStreamSession::onReadyRead);
    connect(m_reply, &QNetworkReply::finished, this, &SseStreamSession::onFinished);
}

void SseStreamSession::onReadyRead() {
    if (!m_reply || m_aborted) return;
    consumeBytes(m_reply->readAll(), false);
    if (m_reply && !m_streamError.isEmpty() && !m_reply->isFinished()) m_reply->abort();
}

void SseStreamSession::consumeBytes(const QByteArray &bytes, bool atEnd) {
    m_lineBuf.append(bytes);
    qsizetype start = 0;
    for (qsizetype i = 0; i < m_lineBuf.size() && !m_aborted && m_streamError.isEmpty(); ++i) {
        if (m_lineBuf[i] != '\n' && m_lineBuf[i] != '\r') continue;
        if (m_lineBuf[i] == '\r' && i + 1 == m_lineBuf.size() && !atEnd) break;
        processSseLine(m_lineBuf.mid(start, i - start));
        if (m_lineBuf[i] == '\r' && i + 1 < m_lineBuf.size() && m_lineBuf[i + 1] == '\n') ++i;
        start = i + 1;
    }
    m_lineBuf.remove(0, start);
    if (atEnd && !m_aborted && m_streamError.isEmpty()) {
        if (!m_lineBuf.isEmpty()) processSseLine(m_lineBuf);
        if (!m_aborted && m_streamError.isEmpty()) processSseEvent();
    }
}

void SseStreamSession::processSseLine(const QByteArray &line) {
    if (line.isEmpty()) {
        processSseEvent();
    } else if (line.startsWith("data:")) {
        if (!m_eventData.isEmpty()) m_eventData.append('\n');
        m_eventData.append(line.mid(5));
    } else if (line.startsWith("event:")) {
        if (line.mid(6).trimmed() == "error") m_streamError = QStringLiteral("服务端返回了流式错误");
    } else if (!line.startsWith(':') && !line.startsWith("id:") && !line.startsWith("retry:")) {
        m_streamError = QStringLiteral("收到无法识别的流式数据");
    }
}

void SseStreamSession::processSseEvent() {
    const QByteArray payload = m_eventData.trimmed();
    m_eventData.clear();
    if (payload.isEmpty()) return;
    if (payload == "[DONE]" && m_spec.protocol == ApiProtocol::OpenAI) {
        m_protocolFinished = true;
        return;
    }
    const QJsonDocument doc = QJsonDocument::fromJson(payload);
    if (!doc.isObject()) {
        m_streamError = QStringLiteral("流式响应格式错误");
        return;
    }
    const auto obj = doc.object();
    const auto type = obj.value(QStringLiteral("type")).toString();
    if ((obj.contains(QStringLiteral("error")) && !obj.value(QStringLiteral("error")).isNull())
        || type == QLatin1String("error")) {
        m_streamError = QStringLiteral("服务端返回了流式错误");
        return;
    }

    const auto malformed = [this]() { m_streamError = QStringLiteral("流式响应格式错误"); };
    const auto malformedText = [](const QJsonValue &value) {
        return !value.isUndefined() && !value.isNull() && !value.isString();
    };
    const auto deliver = [this](const QString &text, bool thinking = false) {
        if (text.isEmpty() || m_aborted || !m_streamError.isEmpty()) return;
        if (m_protocolFinished) {
            m_streamError = QStringLiteral("结束标记后仍有响应内容");
            return;
        }
        m_receivedAnyDelta = true;
        if (thinking) {
            emit thinkingDelta(text);
        } else {
            if (!text.trimmed().isEmpty()) m_hasVisibleText = true;
            emit textDelta(text);
        }
    };
    const auto incomplete = [this](const QString &reason) {
        m_streamError = reason.contains(QLatin1String("token"), Qt::CaseInsensitive) || reason == QLatin1String("length")
            ? QStringLiteral("已达到输出上限，回复不完整")
            : QStringLiteral("服务端未正常完成本次回复");
    };

    if (m_spec.protocol == ApiProtocol::OpenAI) {
        const auto list = obj.value(QStringLiteral("choices"));
        if (!list.isUndefined() && !list.isArray()) return malformed();
        const auto choices = list.toArray();
        if (choices.isEmpty()) return; // Usage-only event.
        if (!choices[0].isObject()) return malformed();
        const auto choice = choices[0].toObject();
        const auto chunk = choice.value(QStringLiteral("delta"));
        if (!chunk.isUndefined() && !chunk.isNull() && !chunk.isObject()) return malformed();
        const auto delta = chunk.toObject();
        if (malformedText(delta.value(QStringLiteral("content"))) || malformedText(choice.value(QStringLiteral("finish_reason")))) {
            return malformed();
        }
        QString reasoning = delta.value(QStringLiteral("reasoning_content")).toString();
        if (reasoning.isEmpty()) reasoning = delta.value(QStringLiteral("reasoning")).toString();
        deliver(reasoning, true);
        deliver(delta.value(QStringLiteral("content")).toString());
        const auto reason = choice.value(QStringLiteral("finish_reason")).toString();
        if (!delta.value(QStringLiteral("refusal")).toString().isEmpty()
            || !delta.value(QStringLiteral("tool_calls")).toArray().isEmpty()
            || delta.value(QStringLiteral("function_call")).isObject()) {
            incomplete({});
        } else if (reason == QLatin1String("stop")) {
            m_protocolFinished = true;
        } else if (!reason.isEmpty()) {
            incomplete(reason);
        }
    } else if (m_spec.protocol == ApiProtocol::Anthropic) {
        if (type == QLatin1String("content_block_delta")) {
            const auto delta = obj.value(QStringLiteral("delta")).toObject();
            const auto kind = delta.value(QStringLiteral("type")).toString();
            if (kind.isEmpty() || (kind == QLatin1String("text_delta") && !delta.value(QStringLiteral("text")).isString())) {
                return malformed();
            }
            if (kind == QLatin1String("thinking_delta")) deliver(delta.value(QStringLiteral("thinking")).toString(), true);
            else if (kind == QLatin1String("text_delta")) deliver(delta.value(QStringLiteral("text")).toString());
            else if (kind == QLatin1String("input_json_delta")) incomplete({});
        } else if (type == QLatin1String("content_block_start")) {
            const auto part = obj.value(QStringLiteral("content_block")).toObject();
            if (part.value(QStringLiteral("type")).toString() == QLatin1String("tool_use")) incomplete({});
            else deliver(part.value(QStringLiteral("text")).toString());
        } else if (type == QLatin1String("message_delta")) {
            const auto delta = obj.value(QStringLiteral("delta"));
            if (!delta.isObject() || malformedText(delta.toObject().value(QStringLiteral("stop_reason")))) return malformed();
            const auto reason = delta.toObject().value(QStringLiteral("stop_reason")).toString();
            if (!reason.isEmpty() && reason != QLatin1String("end_turn") && reason != QLatin1String("stop_sequence")) {
                incomplete(reason);
            }
        } else if (type == QLatin1String("message_stop")) {
            m_protocolFinished = true;
        }
    } else {
        if (!obj.value(QStringLiteral("promptFeedback")).toObject().value(QStringLiteral("blockReason")).toString().isEmpty()) {
            incomplete({});
            return;
        }
        const auto list = obj.value(QStringLiteral("candidates"));
        if (!list.isUndefined() && !list.isArray()) return malformed();
        const auto candidates = list.toArray();
        if (candidates.isEmpty()) return;
        if (!candidates[0].isObject()) return malformed();
        const auto candidate = candidates[0].toObject();
        const auto content = candidate.value(QStringLiteral("content"));
        const auto parts = content.toObject().value(QStringLiteral("parts"));
        if ((!content.isUndefined() && !content.isObject()) || (!parts.isUndefined() && !parts.isArray())
            || malformedText(candidate.value(QStringLiteral("finishReason")))) return malformed();
        for (const auto &item : parts.toArray()) {
            const auto part = item.toObject();
            if (!item.isObject() || malformedText(part.value(QStringLiteral("text")))) return malformed();
            if (part.contains(QStringLiteral("functionCall"))) incomplete({});
            deliver(part.value(QStringLiteral("text")).toString(), part.value(QStringLiteral("thought")).toBool());
        }
        const auto reason = candidate.value(QStringLiteral("finishReason")).toString();
        if (reason == QLatin1String("STOP")) m_protocolFinished = true;
        else if (!reason.isEmpty()) incomplete(reason);
    }
}

void SseStreamSession::onFinished() {
    QNetworkReply *reply = m_reply;
    if (!reply) return;
    m_reply = nullptr;
    const int httpStatus = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
    const bool hadThinking = reply->property("hadThinking").toBool();
    const auto err = reply->error();
    if (!m_aborted && m_streamError.isEmpty()) {
        consumeBytes(reply->isOpen() ? reply->readAll() : QByteArray(), true);
    }
    reply->deleteLater();

    if (m_aborted) {
        if (!m_silentAbort) emit failed(QStringLiteral("已停止生成"));
    } else if (httpStatus < 200 || httpStatus >= 300) {
        if (hadThinking && !m_triedWithoutThinking && !m_receivedAnyDelta && (httpStatus == 400 || httpStatus == 422)) {
            m_triedWithoutThinking = true;
            launchRequest(false);
            return;
        }
        emit failed(httpStatus > 0 ? QStringLiteral("请求失败（HTTP %1）").arg(httpStatus) : QStringLiteral("未收到有效 HTTP 响应"));
    } else if (!m_streamError.isEmpty()) {
        emit failed(m_streamError);
    } else if (err != QNetworkReply::NoError) {
        emit failed(QStringLiteral("网络连接中断，回复不完整"));
    } else if (!m_protocolFinished) {
        emit failed(QStringLiteral("未收到正常结束标记，回复不完整"));
    } else if (!m_hasVisibleText) {
        emit failed(QStringLiteral("未收到有效回复正文"));
    } else {
        emit completed();
    }
}

// ============================================================================
// ChatTurnController (Normal / Character 1v1 / Two-Stage Director Orchestrator)
// ============================================================================

ChatTurnController::ChatTurnController(
    QNetworkAccessManager *nam,
    KnowledgeDatabase *knowledgeDb,
    const AppSettings &settings,
    const QString &sessionId,
    const QString &assistantMsgId,
    const QList<ChatMessage> &history,
    const QString &questionText,
    const std::optional<SessionCreationBinding> &binding,
    const std::optional<CreationGroup> &group,
    const std::optional<CharacterCard> &character,
    const QList<CharacterCard> &cast,
    const QList<WorldbookEntry> &groupLore,
    QObject *parent)
    : QObject(parent)
    , m_nam(nam)
    , m_knowledgeDb(knowledgeDb)
    , m_settings(settings)
    , m_sessionId(sessionId)
    , m_assistantMsgId(assistantMsgId)
    , m_history(replayableHistory(history))
    , m_questionText(questionText)
    , m_binding(binding)
    , m_group(group)
    , m_character(character)
    , m_cast(cast)
    , m_groupLore(groupLore) {}

void ChatTurnController::start() {
    m_running = true;
    const QString issue = m_settings.requestIssue();
    if (!issue.isEmpty()) {
        finishNow({}, QStringLiteral("error"), issue);
        return;
    }
    m_emitTimer.start();
    if (m_binding.has_value()
        && m_binding->mode == SessionRoleMode::CreationSession
        && m_group.has_value()
        && !m_cast.isEmpty()) {
        startDirectorPass1();
    } else {
        startSinglePass();
    }
}

void ChatTurnController::cancel() {
    if (!m_running) return;
    m_cancelled = true;
    if (m_activeStream) {
        m_activeStream->abort(true);
        m_activeStream->deleteLater();
        m_activeStream = nullptr;
    }
    if (!m_liveRecords.isEmpty() && m_liveRecords.last().status == CharacterCallStatus::Streaming) {
        m_liveRecords.last().status = CharacterCallStatus::Error;
        m_liveRecords.last().elapsedMs = std::max<qint64>(1, m_charTimer.elapsed());
        emit invocationsUpdated(m_assistantMsgId, m_liveRecords);
    }
    const QString partial = m_pass2Buf.isEmpty() ? m_pass1Raw : m_pass2Buf;
    const bool director = m_binding && m_binding->mode == SessionRoleMode::CreationSession && m_group && !m_cast.isEmpty();
    finishNow((director ? CharacterCreationService::visibleDirectorStreamPrefix(partial) : partial).trimmed(),
              QStringLiteral("stopped"));
}

void ChatTurnController::emitLiveThrottled(const QString &visibleContent, bool force) {
    if (force || m_emitTimer.elapsed() >= 32) {
        m_emitTimer.restart();
        emit liveUpdated(m_assistantMsgId, visibleContent, m_thinkingBuf, m_hasThinkSec, m_thinkSec);
    }
}

void ChatTurnController::finishNow(const QString &content, const QString &status, const QString &errorMsg) {
    if (!m_running) return;
    m_running = false;
    if (m_thinkStarted && !m_hasThinkSec) {
        m_hasThinkSec = true;
        m_thinkSec = std::max(0.1, std::round(m_thinkTimer.elapsed() / 100.0) / 10.0);
    }
    if (status == QLatin1String("done") && content.trimmed().isEmpty()) {
        emit finishedTurn(m_assistantMsgId, content, m_thinkingBuf, m_hasThinkSec, m_thinkSec,
                          QStringLiteral("error"), QStringLiteral("未收到有效回复正文"));
        return;
    }
    emit finishedTurn(m_assistantMsgId, content, m_thinkingBuf, m_hasThinkSec, m_thinkSec, status, errorMsg);
}

void ChatTurnController::startSinglePass() {
    QString sysPrompt = m_settings.systemPrompt;
    QString qText = m_questionText;

    QStringList tailParts;
    const int tailStart = std::max<int>(0, m_history.size() - 4);
    for (int i = tailStart; i < m_history.size(); ++i) tailParts.append(m_history[i].content);
    const QString recentTail = tailParts.join(QLatin1Char('\n'));

    if (m_binding.has_value()) {
        if (m_binding->mode == SessionRoleMode::CharacterChat && m_character.has_value()) {
            const auto retrieval = m_knowledgeDb->retrieveKnowledge(m_questionText, recentTail, m_groupLore, m_character);
            sysPrompt = CharacterCreationService::buildCharacterSystemPrompt(
                m_character.value(), m_group, retrieval.pinnedLore, retrieval.pinnedMemories, false);
            const QString prefix = CharacterCreationService::buildDynamicCharacterKnowledgePrefix(retrieval);
            if (!prefix.isEmpty()) qText = prefix + QStringLiteral("\n\n") + m_questionText;
        } else if (m_binding->mode == SessionRoleMode::CreationSession && m_group.has_value()) {
            const auto retrieval = m_knowledgeDb->retrieveKnowledge(m_questionText, recentTail, m_groupLore, std::nullopt);
            sysPrompt = CharacterCreationService::buildCreationDirectorSystemPrompt(
                m_settings.systemPrompt, m_group.value(), {}, retrieval.pinnedLore);
            const QString prefix = CharacterCreationService::buildDirectorTurnKnowledgePrefix(retrieval);
            if (!prefix.isEmpty()) qText = prefix + QStringLiteral("\n\n") + m_questionText;
        }
    }

    SseRequestSpec spec;
    spec.protocol = m_settings.effectiveProtocol();
    spec.baseUrl = m_settings.effectiveBaseUrl();
    spec.secret = m_settings.effectiveSecret();
    spec.model = m_settings.effectiveModel(m_settings.thinkingEnabled);
    spec.systemPrompt = sysPrompt;
    spec.history = m_history;
    spec.questionText = qText;
    spec.thinkingEnabled = m_settings.thinkingEnabled;

    m_activeStream = new SseStreamSession(m_nam, spec, this);
    connect(m_activeStream, &SseStreamSession::thinkingDelta, this, [this](const QString &t) {
        if (!m_thinkStarted) {
            m_thinkStarted = true;
            m_thinkTimer.start();
        }
        m_thinkingBuf += t;
        emitLiveThrottled(m_pass1Raw);
    });
    connect(m_activeStream, &SseStreamSession::textDelta, this, [this](const QString &t) {
        if (m_thinkStarted && !m_hasThinkSec) {
            m_hasThinkSec = true;
            m_thinkSec = std::max(0.1, std::round(m_thinkTimer.elapsed() / 100.0) / 10.0);
        }
        m_pass1Raw += t;
        emitLiveThrottled(m_pass1Raw);
    });
    connect(m_activeStream, &SseStreamSession::completed, this, [this]() {
        if (m_cancelled) return;
        m_activeStream->deleteLater();
        m_activeStream = nullptr;
        finishNow(m_pass1Raw.trimmed(), QStringLiteral("done"));
    });
    connect(m_activeStream, &SseStreamSession::failed, this, [this](const QString &err) {
        if (m_cancelled) return;
        m_activeStream->deleteLater();
        m_activeStream = nullptr;
        finishNow(m_pass1Raw.trimmed(), QStringLiteral("error"), err);
    });
    m_activeStream->start();
}

void ChatTurnController::startDirectorPass1() {
    QStringList tailParts;
    const int tailStart = std::max<int>(0, m_history.size() - 4);
    for (int i = tailStart; i < m_history.size(); ++i) tailParts.append(m_history[i].content);
    const QString recentTail = tailParts.join(QLatin1Char('\n'));

    const auto retrieval = m_knowledgeDb->retrieveKnowledge(m_questionText, recentTail, m_groupLore, std::nullopt);
    m_directorSysPrompt = CharacterCreationService::buildCreationDirectorSystemPrompt(
        m_settings.systemPrompt, m_group.value(), m_cast, retrieval.pinnedLore);
    const QString dirPrefix = CharacterCreationService::buildDirectorTurnKnowledgePrefix(retrieval);
    m_qPass1 = dirPrefix.isEmpty() ? m_questionText : (dirPrefix + QStringLiteral("\n\n") + m_questionText);

    SseRequestSpec spec;
    spec.protocol = m_settings.effectiveProtocol();
    spec.baseUrl = m_settings.effectiveBaseUrl();
    spec.secret = m_settings.effectiveSecret();
    spec.model = m_settings.effectiveModel(m_settings.thinkingEnabled);
    spec.systemPrompt = m_directorSysPrompt;
    spec.history = m_history;
    spec.questionText = m_qPass1;
    spec.thinkingEnabled = m_settings.thinkingEnabled;

    m_activeStream = new SseStreamSession(m_nam, spec, this);
    connect(m_activeStream, &SseStreamSession::thinkingDelta, this, [this](const QString &t) {
        if (!m_thinkStarted) {
            m_thinkStarted = true;
            m_thinkTimer.start();
        }
        m_thinkingBuf += t;
        emitLiveThrottled(CharacterCreationService::visibleDirectorStreamPrefix(m_pass1Raw));
    });
    connect(m_activeStream, &SseStreamSession::textDelta, this, [this](const QString &t) {
        if (m_thinkStarted && !m_hasThinkSec) {
            m_hasThinkSec = true;
            m_thinkSec = std::max(0.1, std::round(m_thinkTimer.elapsed() / 100.0) / 10.0);
        }
        m_pass1Raw += t;
        // A complete call tag can still be followed by a stream error or truncation.
        emitLiveThrottled(CharacterCreationService::visibleDirectorStreamPrefix(m_pass1Raw));
    });
    connect(m_activeStream, &SseStreamSession::completed, this, [this]() {
        if (m_cancelled) return;
        m_activeStream->deleteLater();
        m_activeStream = nullptr;
        onDirectorPass1Complete();
    });
    connect(m_activeStream, &SseStreamSession::failed, this, [this](const QString &err) {
        if (m_cancelled) return;
        m_activeStream->deleteLater();
        m_activeStream = nullptr;
        finishNow(CharacterCreationService::visibleDirectorStreamPrefix(m_pass1Raw).trimmed(), QStringLiteral("error"), err);
    });
    m_activeStream->start();
}

void ChatTurnController::onDirectorPass1Complete() {
    if (m_cancelled) return;
    if (m_thinkStarted && !m_hasThinkSec) {
        m_hasThinkSec = true;
        m_thinkSec = std::max(0.1, std::round(m_thinkTimer.elapsed() / 100.0) / 10.0);
    }

    const auto extracted = CharacterCreationService::extractCharacterCalls(m_pass1Raw);
    m_preNarrative = extracted.first;
    m_parsedCalls = extracted.second;

    if (m_pass1Raw.count(OPEN_TAG_PREFIX, Qt::CaseInsensitive) != m_pass1Raw.count(CLOSE_TAG, Qt::CaseInsensitive)
        || (m_parsedCalls.isEmpty() && m_pass1Raw.contains(OPEN_TAG_PREFIX, Qt::CaseInsensitive))) {
        finishNow(CharacterCreationService::visibleDirectorStreamPrefix(m_pass1Raw).trimmed(), QStringLiteral("error"),
                  QStringLiteral("角色调用内容不完整"));
        return;
    }
    if (m_parsedCalls.isEmpty()) {
        const QString clean = CharacterCreationService::visibleDirectorStreamPrefix(m_pass1Raw).trimmed();
        finishNow(clean, QStringLiteral("done"));
        return;
    }

    emitLiveThrottled(m_preNarrative, true);
    m_currentCallIdx = 0;
    m_liveRecords.clear();
    m_completedResponses.clear();
    runNextCharacterCall();
}

void ChatTurnController::runNextCharacterCall() {
    if (m_cancelled) return;
    if (m_currentCallIdx >= m_parsedCalls.size()) {
        startDirectorPass2();
        return;
    }

    const auto &call = m_parsedCalls[m_currentCallIdx];
    const auto matchedOpt = CharacterCreationService::matchCharacterInCast(call.characterName, m_cast);
    if (!matchedOpt) {
        finishNow(m_preNarrative, QStringLiteral("error"), QStringLiteral("未找到导演指定的角色，请检查角色名单后重试"));
        return;
    }
    m_currentMatchedChar = *matchedOpt;

    CharacterInvocationRecord rec;
    rec.id = newId();
    rec.sessionId = m_sessionId;
    rec.assistantMessageId = m_assistantMsgId;
    rec.characterId = m_currentMatchedChar.id;
    rec.characterName = m_currentMatchedChar.name;
    rec.avatarPreset = m_currentMatchedChar.avatarPreset;
    rec.avatarUri = m_currentMatchedChar.avatarUri;
    rec.injectedKnowledge = call.injectedKnowledge;
    rec.promptToCharacter = call.promptToCharacter;
    rec.status = CharacterCallStatus::Streaming;
    rec.seqOrder = m_currentCallIdx;

    m_liveRecords.append(rec);
    const int recPos = m_liveRecords.size() - 1;
    emit invocationsUpdated(m_assistantMsgId, m_liveRecords);

    m_currentCharRetrieval = m_knowledgeDb->retrieveKnowledge(
        call.promptToCharacter + QLatin1Char('\n') + call.injectedKnowledge,
        {},
        m_groupLore,
        m_currentMatchedChar,
        2400);

    const QString charSysPrompt = CharacterCreationService::buildCharacterSystemPrompt(
        m_currentMatchedChar,
        m_group,
        m_currentCharRetrieval.pinnedLore,
        m_currentCharRetrieval.pinnedMemories,
        true);
    const QString slice = CharacterCreationService::buildDynamicCharacterKnowledgePrefix(
        m_currentCharRetrieval, call.injectedKnowledge);
    const QString userContent = slice.isEmpty()
        ? (QStringLiteral("【当前情境与对手戏输入】\n") + call.promptToCharacter.trimmed())
        : (slice + QStringLiteral("\n\n【当前情境与对手戏输入】\n") + call.promptToCharacter.trimmed());

    SseRequestSpec spec;
    spec.protocol = m_settings.effectiveProtocol();
    spec.baseUrl = m_settings.effectiveBaseUrl();
    spec.secret = m_settings.effectiveSecret();
    spec.model = m_settings.effectiveModel(false);
    spec.systemPrompt = charSysPrompt;
    spec.history = {};
    spec.questionText = userContent;
    spec.thinkingEnabled = false;

    m_charTimer.start();
    m_charEmitTimer.start();
    m_activeStream = new SseStreamSession(m_nam, spec, this);
    connect(m_activeStream, &SseStreamSession::textDelta, this, [this, recPos](const QString &t) {
        m_liveRecords[recPos].characterReply += t;
        if (m_charEmitTimer.elapsed() >= 40) {
            m_charEmitTimer.restart();
            emit invocationsUpdated(m_assistantMsgId, m_liveRecords);
        }
    });
    connect(m_activeStream, &SseStreamSession::completed, this, [this, recPos]() {
        if (m_cancelled) return;
        m_activeStream->deleteLater();
        m_activeStream = nullptr;

        auto &r = m_liveRecords[recPos];
        r.characterReply = r.characterReply.trimmed();
        r.recalledMemoriesUsed = m_currentCharRetrieval.pinnedMemories.size() + m_currentCharRetrieval.recalledMemories.size();
        r.triggeredLoreTitles = m_currentCharRetrieval.allMatchedLoreTitles();
        r.status = CharacterCallStatus::Done;
        r.elapsedMs = std::max<qint64>(1, m_charTimer.elapsed());
        // The window commits these records with the assistant message.
        m_completedResponses.append({m_currentMatchedChar, r.characterReply});
        emit invocationsUpdated(m_assistantMsgId, m_liveRecords);

        ++m_currentCallIdx;
        runNextCharacterCall();
    });
    connect(m_activeStream, &SseStreamSession::failed, this, [this, recPos](const QString &err) {
        if (m_cancelled) return;
        m_activeStream->deleteLater();
        m_activeStream = nullptr;

        auto &r = m_liveRecords[recPos];
        r.status = CharacterCallStatus::Error;
        r.elapsedMs = std::max<qint64>(1, m_charTimer.elapsed());
        emit invocationsUpdated(m_assistantMsgId, m_liveRecords);
        finishNow(m_preNarrative, QStringLiteral("error"), QStringLiteral("角色请求失败，") + err);
    });
    m_activeStream->start();
}

void ChatTurnController::startDirectorPass2() {
    if (m_cancelled) return;

    QStringList fbBlocks;
    for (const auto &pair : m_completedResponses) {
        fbBlocks.append(QStringLiteral("<character_response name=\"%1\">\n%2\n</character_response>")
                            .arg(pair.first.name, pair.second));
    }
    QString synth = m_qPass1 + QStringLiteral("\n\n");
    if (!m_preNarrative.trimmed().isEmpty()) {
        synth += QStringLiteral("【你已写出的开场铺垫（请自然续接其后，不要重复抄写这段开场）】\n")
            + m_preNarrative + QStringLiteral("\n\n");
    }
    synth += QStringLiteral("【角色对话接口真实返回结果】\n") + fbBlocks.join(QStringLiteral("\n\n")) + QStringLiteral("\n\n");
    synth += QStringLiteral(
        "请综合以上角色真实回应中的语气、口癖、神态动作与态度立场，直接输出完整连贯的最终正文内容（严禁再输出任何 `<call_character>` 或 `<character_response>` XML 标签）。");

    m_pass2Prefix = m_preNarrative.trimmed().isEmpty() ? QString() : (m_preNarrative + QStringLiteral("\n\n"));
    m_pass2Buf = m_pass2Prefix;

    SseRequestSpec spec;
    spec.protocol = m_settings.effectiveProtocol();
    spec.baseUrl = m_settings.effectiveBaseUrl();
    spec.secret = m_settings.effectiveSecret();
    spec.model = m_settings.effectiveModel(false);
    spec.systemPrompt = m_directorSysPrompt;
    spec.history = m_history;
    spec.questionText = synth;
    spec.thinkingEnabled = false;

    m_activeStream = new SseStreamSession(m_nam, spec, this);
    connect(m_activeStream, &SseStreamSession::textDelta, this, [this](const QString &t) {
        m_pass2Buf += t;
        emitLiveThrottled(CharacterCreationService::visibleDirectorStreamPrefix(m_pass2Buf));
    });
    connect(m_activeStream, &SseStreamSession::completed, this, [this]() {
        if (m_cancelled) return;
        m_activeStream->deleteLater();
        m_activeStream = nullptr;

        const auto finalAns = CharacterCreationService::visibleDirectorStreamPrefix(m_pass2Buf).trimmed();
        if (finalAns.size() <= m_pass2Prefix.trimmed().size()) {
            finishNow(finalAns, QStringLiteral("error"), QStringLiteral("未收到合成正文"));
            return;
        }
        finishNow(finalAns, QStringLiteral("done"));
    });
    connect(m_activeStream, &SseStreamSession::failed, this, [this](const QString &err) {
        if (m_cancelled) return;
        m_activeStream->deleteLater();
        m_activeStream = nullptr;
        finishNow(CharacterCreationService::visibleDirectorStreamPrefix(m_pass2Buf).trimmed(), QStringLiteral("error"), err);
    });
    m_activeStream->start();
}

// ============================================================================
// MemoryExtractController
// ============================================================================

MemoryExtractController::MemoryExtractController(
    QNetworkAccessManager *nam,
    KnowledgeDatabase *knowledgeDb,
    const AppSettings &settings,
    const CharacterCard &character,
    const QString &transcript,
    const QString &sourceSessionId,
    QObject *parent)
    : QObject(parent)
    , m_nam(nam)
    , m_knowledgeDb(knowledgeDb)
    , m_settings(settings)
    , m_character(character)
    , m_transcript(transcript)
    , m_sourceSessionId(sourceSessionId) {}

void MemoryExtractController::start() {
    if (m_transcript.trimmed().isEmpty()) {
        emit finishedExtract(m_character.id, {}, {});
        return;
    }

    const QString issue = m_settings.requestIssue();
    if (!issue.isEmpty()) {
        emit finishedExtract(m_character.id, {}, issue);
        return;
    }
    QStringList existingLines;
    const int cap = std::min<int>(20, m_character.memories.size());
    for (int i = 0; i < cap; ++i) existingLines.append(QStringLiteral("- ") + m_character.memories[i].content);
    const QString existingText = existingLines.isEmpty() ? QStringLiteral("（暂无既有记忆）") : existingLines.join(QLatin1Char('\n'));

    m_systemPrompt = QStringLiteral(
        "你是一位精准的角色记忆档案整理员。请从给定的近期互动记录中，为角色「%1」提炼需要长期记住的**新增关键记忆**"
        "（如：新发生的重大事件、与对话者的关系/态度变化、做出的承诺约定、新获知的秘密或重要物品变更）。\n"
        "严格规则：\n"
        "1. 只提取角色「%1」亲身经历或明确知晓的事实，绝不写入角色不知情的场外上帝视角信息。\n"
        "2. 若与【既有记忆】重复或无实质新进展，请返回空数组 `[]`。\n"
        "3. 单条记忆控制在 18～65 字，客观凝练，附带 2～5 个检索关键词。\n"
        "4. 严格只输出合法的 JSON 数组，不要输出 Markdown 代码块或任何额外解释，格式如下：\n"
        "[{\"content\":\"记忆内容\",\"keywords\":[\"关键词1\",\"关键词2\"],\"pinned\":false}]")
                         .arg(m_character.name);

    m_userPrompt = QStringLiteral("【角色名称】%1\n【角色设定摘要】%2\n\n【既有记忆（切勿重复提取）】\n%3\n\n【近期对话/剧情互动片段】\n%4")
                       .arg(m_character.name, m_character.persona.left(200), existingText, m_transcript.right(8000));

    launch();
}

bool MemoryExtractController::includesMemory(const QString &id) const {
    return std::any_of(m_character.memories.cbegin(), m_character.memories.cend(),
                       [&](const auto &memory) { return memory.id == id; });
}

void MemoryExtractController::cancel() {
    if (!m_stream) return;
    m_stream->disconnect(this);
    m_stream->abort(true);
    m_stream->deleteLater();
    m_stream = nullptr;
}

void MemoryExtractController::launch() {
    m_rawBuf.clear();
    SseRequestSpec spec;
    spec.protocol = m_settings.effectiveProtocol();
    spec.baseUrl = m_settings.effectiveBaseUrl();
    spec.secret = m_settings.effectiveSecret();
    spec.model = m_settings.effectiveModel(false);
    spec.systemPrompt = m_systemPrompt;
    spec.questionText = m_userPrompt;
    spec.thinkingEnabled = false;

    m_stream = new SseStreamSession(m_nam, spec, this);
    connect(m_stream, &SseStreamSession::textDelta, this, [this](const QString &t) { m_rawBuf += t; });
    connect(m_stream, &SseStreamSession::completed, this, [this]() {
        m_stream->deleteLater();
        m_stream = nullptr;
        QSet<QString> existing;
        for (const auto &m : m_character.memories) existing.insert(m.content.trimmed());
        const auto extracted = CharacterCreationService::parseExtractedMemoriesJson(
            m_rawBuf, m_character.id, existing, m_sourceSessionId);
        if (!m_knowledgeDb->upsertCharacterMemories(extracted)) {
            emit finishedExtract(m_character.id, {}, QStringLiteral("记忆未保存，请检查本地存储后重试"));
            return;
        }
        emit finishedExtract(m_character.id, extracted, {});
    });
    connect(m_stream, &SseStreamSession::failed, this, [this](const QString &err) {
        m_stream->deleteLater();
        m_stream = nullptr;
        emit finishedExtract(m_character.id, {}, err);
    });
    m_stream->start();
}

} // namespace Nuwa
