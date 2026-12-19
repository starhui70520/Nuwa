/**
 * @file AiOrchestrator.h
 * @brief 多协议异步 SSE 流式传输会话、角色/导演双阶段编排服务与角色长期记忆提炼控制器声明。
 *
 * 模块职责：
 * - `CharacterCreationService`：无状态纯函数集，负责构建角色第一视角与导演统筹 System Prompt、组装三层检索上下文切片、解析 `<call_character>` XML 指令、流式隐藏未闭合标签前缀及解析记忆提炼 JSON。
 * - `SseStreamSession`：基于 `QNetworkAccessManager` 的原生异步 SSE 客户端，统一适配 OpenAI、Anthropic 与 Google Gemini 流式协议、思考链增量分发及 `thinking` / `thinkingConfig` 参数不兼容（HTTP 400/422）自动无思考降级重试。
 * - `ChatTurnController`：驱动单轮对话状态机，自动分流普通对话、1v1 角色直聊与“导演 Pass 1 -> 最多 3 个子角色顺序演绎 -> 导演 Pass 2 融合正文”两阶段多智能体编排。
 * - `MemoryExtractController`：从近期有效互动记录中调用 LLM 提炼最多 5 条去重后的角色新增长期记忆并写入 `KnowledgeDatabase`。
 *
 * 调用链与依赖：
 * - 上游：`MainWindow` 发起对话生成、停止生成与角色记忆提取；`TestCore` / `TestCredentials` 协议与编排单测。
 * - 下游：`KnowledgeDatabase.h`、`Models.h` 与 Qt Network (`QNetworkAccessManager`, `QNetworkReply`)。
 *
 * 核心约束：
 * - 所有控制器与 `SseStreamSession` 均运行在 Qt 主线程事件循环，采用异步非阻塞 I/O，流式 UI 刷新信号按 32ms~40ms 节流。
 * - `replayableHistory` 严格过滤仅保留相邻且双方均成功完成（`status == "done"`、无错误且正文非空）的 `user -> assistant` 问答对，防止残缺报错回合污染多轮上下文。
 */
#pragma once

#include "KnowledgeDatabase.h"
#include "Models.h"
#include <QElapsedTimer>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QObject>
#include <functional>

namespace Nuwa {

/** 从导演 Pass 1 输出中解析出的单次 `<call_character>` 角色调用参数。 */
struct ParsedCharacterCall {
    QString characterName;
    QString injectedKnowledge;
    QString promptToCharacter;
};

/**
 * 角色创作工坊提示词工程、`<call_character>` XML 协议解析与记忆 JSON 清洗纯函数服务（1:1 对齐移动端语义）。
 */
class CharacterCreationService {
public:
    static QString buildCharacterSystemPrompt(
        const CharacterCard &character,
        const std::optional<CreationGroup> &group,
        const QList<WorldbookEntry> &pinnedLore,
        const QList<CharacterMemoryEntry> &pinnedMemories,
        bool isSubAgentInvocation);

    static QString buildDynamicCharacterKnowledgePrefix(
        const KnowledgeRetrievalResult &retrieval,
        const QString &injectedDirectorKnowledge = {});

    static QString buildCreationDirectorSystemPrompt(
        const QString &baseSystemPrompt,
        const CreationGroup &group,
        const QList<CharacterCard> &cast,
        const QList<WorldbookEntry> &pinnedDirectorLore);

    static QString buildDirectorTurnKnowledgePrefix(const KnowledgeRetrievalResult &retrieval);

    static std::optional<CharacterCard> matchCharacterInCast(
        const QString &rawName,
        const QList<CharacterCard> &cast);

    static QPair<QString, QList<ParsedCharacterCall>> extractCharacterCalls(const QString &rawText);
    static QString visibleDirectorStreamPrefix(const QString &rawStreamed);
    static bool shouldCutoverToCharacterExecution(const QString &rawStreamed);

    static QList<CharacterMemoryEntry> parseExtractedMemoriesJson(
        const QString &raw,
        const QString &characterId,
        const QSet<QString> &existingContents,
        const QString &sourceSessionId);
};

/** 过滤历史消息列表，仅提取连续配对且状态均为成功完成的 `user` 与 `assistant` 消息序列。 */
// Only adjacent successful pairs may contribute to a new request or memory extraction.
QList<ChatMessage> replayableHistory(const QList<ChatMessage> &history);

/** 单次 LLM SSE 流式 HTTP 请求参数规格。 */
struct SseRequestSpec {
    ApiProtocol protocol = ApiProtocol::OpenAI;
    QString baseUrl;
    QString secret;
    QString model;
    QString systemPrompt;
    QList<ChatMessage> history;
    QString questionText;
    bool thinkingEnabled = false;
};

/**
 * 跨协议（OpenAI / Anthropic / Gemini）异步 Server-Sent Events 流式请求会话。
 * 严格校验协议级完成标记（`[DONE]` / `stop` / `message_stop` / `STOP`）与非空可见正文，拒绝静默截断。
 */
class SseStreamSession : public QObject {
    Q_OBJECT
public:
    explicit SseStreamSession(QNetworkAccessManager *nam, const SseRequestSpec &spec, QObject *parent = nullptr);
    void start();
    void abort(bool silent = false);
    bool receivedOutput() const { return m_receivedAnyDelta; }

signals:
    void thinkingDelta(const QString &text);
    void textDelta(const QString &text);
    void completed();
    void failed(const QString &errorMessage);

private slots:
    void onReadyRead();
    void onFinished();

private:
    void launchRequest(bool includeThinking);
    void consumeBytes(const QByteArray &bytes, bool atEnd);
    void processSseLine(const QByteArray &line);
    void processSseEvent();

    QNetworkAccessManager *m_nam = nullptr;
    SseRequestSpec m_spec;
    QNetworkReply *m_reply = nullptr;
    QByteArray m_lineBuf;
    QByteArray m_eventData;
    QString m_streamError;
    bool m_protocolFinished = false;
    bool m_hasVisibleText = false;
    bool m_aborted = false;
    bool m_silentAbort = false;
    bool m_triedWithoutThinking = false;
    bool m_receivedAnyDelta = false;
};

/**
 * 单轮对话全生命周期编排控制器：支持单通流式生成与创作群组两阶段导演-演员协同生成。
 */
class ChatTurnController : public QObject {
    Q_OBJECT
public:
    ChatTurnController(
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
        QObject *parent = nullptr);

    void start();
    void cancel();
    bool isRunning() const { return m_running; }

signals:
    void liveUpdated(const QString &msgId, const QString &content, const QString &reasoning,
                     bool hasThinkSec, double thinkSec);
    void invocationsUpdated(const QString &msgId, const QList<CharacterInvocationRecord> &records);
    void finishedTurn(const QString &msgId, const QString &content, const QString &reasoning,
                      bool hasThinkSec, double thinkSec, const QString &status, const QString &errorMsg);

private:
    void startSinglePass();
    void startDirectorPass1();
    void onDirectorPass1Complete();
    void runNextCharacterCall();
    void startDirectorPass2();
    void emitLiveThrottled(const QString &visibleContent, bool force = false);
    void finishNow(const QString &content, const QString &status, const QString &errorMsg = {});

    QNetworkAccessManager *m_nam = nullptr;
    KnowledgeDatabase *m_knowledgeDb = nullptr;
    AppSettings m_settings;
    QString m_sessionId;
    QString m_assistantMsgId;
    QList<ChatMessage> m_history;
    QString m_questionText;
    std::optional<SessionCreationBinding> m_binding;
    std::optional<CreationGroup> m_group;
    std::optional<CharacterCard> m_character;
    QList<CharacterCard> m_cast;
    QList<WorldbookEntry> m_groupLore;

    SseStreamSession *m_activeStream = nullptr;
    bool m_running = false;
    bool m_cancelled = false;

    QString m_directorSysPrompt;
    QString m_qPass1;
    QString m_pass1Raw;
    QString m_thinkingBuf;
    QElapsedTimer m_thinkTimer;
    bool m_thinkStarted = false;
    bool m_hasThinkSec = false;
    double m_thinkSec = 0.0;
    QElapsedTimer m_emitTimer;

    QString m_preNarrative;
    QList<ParsedCharacterCall> m_parsedCalls;
    int m_currentCallIdx = 0;
    QList<CharacterInvocationRecord> m_liveRecords;
    QList<QPair<CharacterCard, QString>> m_completedResponses;
    QElapsedTimer m_charTimer;
    QElapsedTimer m_charEmitTimer;
    KnowledgeRetrievalResult m_currentCharRetrieval;
    CharacterCard m_currentMatchedChar;

    QString m_pass2Prefix;
    QString m_pass2Buf;
};

/**
 * 角色互动长期记忆异步提炼与自动入库控制器。
 */
class MemoryExtractController : public QObject {
    Q_OBJECT
public:
    MemoryExtractController(
        QNetworkAccessManager *nam,
        KnowledgeDatabase *knowledgeDb,
        const AppSettings &settings,
        const CharacterCard &character,
        const QString &transcript,
        const QString &sourceSessionId,
        QObject *parent = nullptr);

    void start();
    void cancel();
    const QString &sourceSessionId() const { return m_sourceSessionId; }
    bool includesMemory(const QString &id) const;

signals:
    void finishedExtract(const QString &characterId, const QList<CharacterMemoryEntry> &extracted,
                         const QString &errorMsg);

private:
    void launch();

    QNetworkAccessManager *m_nam = nullptr;
    KnowledgeDatabase *m_knowledgeDb = nullptr;
    AppSettings m_settings;
    CharacterCard m_character;
    QString m_transcript;
    QString m_sourceSessionId;
    QString m_systemPrompt;
    QString m_userPrompt;
    QString m_rawBuf;
    SseStreamSession *m_stream = nullptr;
};

} // namespace Nuwa
