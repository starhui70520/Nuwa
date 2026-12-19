/**
 * @file MainWindow.h
 * @brief Nuwa Qt 桌面端主窗口及聊天输入器、角色调用折叠卡片、助手富文本消息复合控件声明。
 *
 * 模块职责：
 * - `ComposerTextEdit`：支持 `Enter` 提交发送、`Shift+Enter` 换行的多行消息输入框。
 * - `CharacterInvocationCardWidget`：可折叠展示导演主会话对子角色的调用详情（透传背景、情境提问、角色原声回复、耗时、命中世界书/记忆统计及单次互动提炼记忆入口）。
 * - `AssistantMessageWidget`：聚合展示深度思考折叠面板、子角色调用卡片列表、Markdown 回复正文、停止/错误横幅及一键复制工具栏。
 * - `NuwaMainWindow`：统筹左侧三段式扁平侧边栏（角色 / 项目 / 游标分页聊天与全文搜索）、右侧按 64 条分页的消息视口、角色快捷 `@` 提及栏、后台单线程历史检索/FTS5 建索引调度及乐观锁写冲突恢复（重试保存 / 另存本轮为新对话）。
 *
 * 调用链与依赖：
 * - 上游：`main.cpp` 启动主界面；`TestHistory`、`TestCredentials`、`TestPersistence`、`VerifyUi` 驱动集成测试与截图巡检。
 * - 下游：`AiOrchestrator.h`、`Dialogs.h`、`KnowledgeDatabase.h`、`History.h`、`MessageText.h`、`Theme.h`。
 *
 * 核心并发与数据安全约束：
 * - 侧边栏异步分页检索与 FTS5 索引任务运行在 `maxThreadCount == 1` 的独立 `QThreadPool` (`m_historyWorkers`) 中，通过单调递增代数 `m_historyGeneration` 取消过期任务并丢弃陈旧回调；析构时强制递增代数并 `waitForDone()`。
 * - `m_sessions` 仅驻留完整加载的当前活动会话，绝不混入侧边栏 `HistoryRow` 摘要；流式回合落盘遇到并发冲突时暂存至 `m_pendingSessionWrites`，并在窗口关闭 (`closeEvent`) 或切换会话前拦截提醒，杜绝静默丢数据。
 */
#pragma once

#include "AiOrchestrator.h"
#include "Dialogs.h"
#include "KnowledgeDatabase.h"
#include "History.h"
#include "Models.h"
#include "Theme.h"

#include <QFrame>
#include <QHBoxLayout>
#include <QLabel>
#include <QLineEdit>
#include <QMainWindow>
#include <QNetworkAccessManager>
#include <QPlainTextEdit>
#include <QPointer>
#include <QPushButton>
#include <QScrollArea>
#include <QSplitter>
#include <QTimer>
#include <QThreadPool>
#include <atomic>
#include <memory>
#include <QVBoxLayout>

namespace Nuwa {

class MessageTextLabel;

/** 拦截回车键触发发送信号（保留 `Shift+Enter` 插入换行）的输入编辑器。 */
class ComposerTextEdit : public QPlainTextEdit {
    Q_OBJECT
public:
    explicit ComposerTextEdit(QWidget *parent = nullptr) : QPlainTextEdit(parent) {}
signals:
    void submitRequested();
protected:
    void keyPressEvent(QKeyEvent *event) override;
};

/** 展示单次子角色接口调用过程、透传知识切片与原声回应的可折叠审计卡片。 */
class CharacterInvocationCardWidget : public QFrame {
    Q_OBJECT
public:
    CharacterInvocationCardWidget(
        const CharacterInvocationRecord &record,
        const NuwaPalette &palette,
        const QString &extractingCharId,
        const std::function<void(const CharacterInvocationRecord &)> &onExtractMemory,
        bool expanded = false,
        QWidget *parent = nullptr);

    void toggleExpand();

private:
    CharacterInvocationRecord m_record;
    bool m_expanded = false;
    QLabel *m_chevron = nullptr;
    QLabel *m_summaryLbl = nullptr;
    QWidget *m_detailBox = nullptr;
};

/** 助手消息复合视图：整合思考过程折叠框、角色调用卡片组、有界 Markdown 正文及异常状态提示。 */
class AssistantMessageWidget : public QWidget {
    Q_OBJECT
public:
    AssistantMessageWidget(
        const ChatMessage &message,
        const QList<CharacterInvocationRecord> &invocations,
        const NuwaPalette &palette,
        const QString &extractingCharId,
        const std::function<void(const CharacterInvocationRecord &)> &onExtractMemory,
        const std::function<void(const QString &)> &onCopyText,
        QWidget *parent = nullptr);

    void updateContent(
        const ChatMessage &message,
        const QList<CharacterInvocationRecord> &invocations,
        const QString &extractingCharId);

    void expandFirstInvocationForPreview();

private:
    void updateInvocations(const QList<CharacterInvocationRecord> &invocations, const QString &extractingCharId);
    void updateThinkHeader();

    ChatMessage m_message;
    NuwaPalette m_palette;
    std::function<void(const CharacterInvocationRecord &)> m_onExtractMemory;
    std::function<void(const QString &)> m_onCopyText;
    bool m_thinkingExpanded = false;

    QFrame *m_thinkingFrame = nullptr;
    QPushButton *m_thinkHdrBtn = nullptr;
    MessageTextLabel *m_thinkBody = nullptr;
    QWidget *m_invocationsContainer = nullptr;
    QVBoxLayout *m_invocationsLayout = nullptr;
    QLabel *m_waitingLbl = nullptr;
    MessageTextLabel *m_answerLbl = nullptr;
    MessageTextLabel *m_errorLbl = nullptr;
    QWidget *m_actionBar = nullptr;
};

/** Nuwa PC 主应用窗口：管理会话生命周期、后台历史检索分页、工坊弹窗协同与多智能体流式对话。 */
class NuwaMainWindow : public QMainWindow {
    Q_OBJECT
public:
    explicit NuwaMainWindow(const QString &dataDir, QWidget *parent = nullptr,
                            QNetworkAccessManager *network = nullptr,
                            std::unique_ptr<DataDirLock> writerLock = {});
    ~NuwaMainWindow() override;

    // Public helpers used by UI actions and verification harness
    bool hasWriterLock() const { return m_writerLock && m_writerLock->isOwned(); }
    void seedDemoProject();
    void startNormalNewChat();
    void startCharacterSession(const QString &characterId, const QString &groupId);
    void startCreationSession(const QString &groupId);
    void selectSession(const QString &sessionId, const HistoryHit &hit = {});
    void toggleTheme();
    void showToast(const QString &text);
    void hideToast();

    const CreationStudioState &studioState() const { return m_studioState; }
    const NuwaPalette &currentPalette() const { return m_palette; }
    ChatDatabase &chatDb() { return m_chatDb; }
    KnowledgeDatabase &knowledgeDb() { return m_knowledgeDb; }
    QList<ChatSession> &sessions() { return m_sessions; }
    CreationStudioState &mutableStudioState() { return m_studioState; }
    KnowledgeRetrievalResult previewLocalKnowledge(const QString &groupId, const QString &query, const QString &charId);
    void expandFirstAssistantInvocation();

protected:
    void resizeEvent(QResizeEvent *event) override;
    void closeEvent(QCloseEvent *event) override;

private:
    bool loadChatHistory(const QString &sessionId = {});
    void scheduleHistorySearch();
    void appendHistoryPage(const HistoryPage &page, const QString &groupId);
    std::optional<HistoryCursor> historyCursor(const QString &groupId) const;
    void refreshStorageHint();
    void loadStudioState();
    void buildUi();
    void applyTheme();
    void applyLoadedSettings(const AppSettings &applied, bool forceRefreshUi = false);
    void refreshAllUi(const HistoryHit &hit = {});
    void refreshSidebar(bool reuseSearch = false);
    QWidget *buildFlatSectionHeader(const QString &title);
    QWidget *buildCharacterListRow(const CharacterCard &card, bool isActive);
    QWidget *buildProjectListRow(const CreationGroup &group);
    QFrame *buildSidebarSessionRow(const HistoryRow &session, bool indented = false, const QString &rolePrefix = {});
    void showCharacterRowMenu(const CharacterCard &card, QWidget *anchor);
    void showProjectRowMenu(const CreationGroup &group, QWidget *anchor);
    void showSessionMenu(const QString &sessionId, const QString &title, QWidget *anchor);
    void refreshHeaderAndRoleBar();
    void refreshTranscript(const HistoryHit &hit = {});
    QWidget *buildWelcomeCard(const std::optional<SessionCreationBinding> &binding);
    QWidget *buildUserBubble(const ChatMessage &msg);
    void scrollToBottom();
    void syncSendButton();

    ChatSession *activeSession();
    void openCharacterStudio(const std::optional<CharacterCard> &initialChar = std::nullopt,
                             bool createNew = false,
                             const QString &attachGroupId = {});
    void openCreationGroupDialog(const std::optional<CreationGroup> &group);
    void openNewInGroupDialog(const CreationGroup &group);
    void openSettingsDialog();

    bool saveCharacterCard(const CharacterCard &card, const QString &attachGroupId);
    bool deleteCharacterCard(const QString &characterId);
    bool saveCharacterMemory(const CharacterMemoryEntry &mem);
    bool deleteCharacterMemory(const QString &memId);
    bool saveCreationGroup(const CreationGroup &group);
    bool deleteCreationGroup(const QString &groupId);
    bool saveWorldbookEntry(const WorldbookEntry &entry);
    bool deleteWorldbookEntry(const QString &entryId);

    void extractCharacterMemories(const QString &characterId, const QString &transcriptOverride = {});
    void cancelMemoryExtraction();
    void insertCharacterMention(const QString &characterName);
    void renameSession(const QString &sessionId, QString title);
    void deleteSession(const QString &sessionId);
    void stopActiveTurn();
    void sendMessage();
    bool confirmWrite(bool saved);
    bool retryPendingSessionWrites();
    void savePendingTurnAsNew();

    QString m_dataDir;
    // Declared before databases so the exclusive writer lock is acquired first and released last.
    std::unique_ptr<DataDirLock> m_writerLock;
    ChatDatabase m_chatDb;
    KnowledgeDatabase m_knowledgeDb;
    QNetworkAccessManager *m_nam = nullptr;

    AppSettings m_settings;
    NuwaPalette m_palette;
    // Fully read conversations only. Page summaries are never eligible for writes.
    QList<ChatSession> m_sessions;
    qsizetype m_transcriptOffset = 0;
    QMap<QString, QList<HistoryCursor>> m_historyCursors;
    QMap<QString, HistoryPage> m_historyPages;
    QTimer m_searchTimer;
    QTimer m_indexTimer;
    QThreadPool m_historyWorkers;
    std::atomic<quint64> m_historyGeneration{0};
    QMap<QString, QList<CharacterInvocationRecord>> m_pendingSessionWrites;
    QString m_activeSessionId;
    CreationStudioState m_studioState;
    QSet<QString> m_expandedGroupIds;
    bool m_charactersExpanded = false;
    bool m_chatsExpanded = false;
    bool m_searchVisible = false;
    bool m_sidebarVisible = true;
    QString m_searchQuery;

    QPointer<ChatTurnController> m_activeTurn;
    QPointer<AssistantMessageWidget> m_activeLiveWidget;
    QString m_activeLiveMsgId;
    QPointer<MemoryExtractController> m_memController;
    QPointer<CharacterStudioDialog> m_openStudioDialog;
    QPointer<CreationGroupWorldbookDialog> m_openWorldbookDialog;

    QSplitter *m_splitter = nullptr;
    QFrame *m_sidebar = nullptr;
    QPushButton *m_btnCollapse = nullptr;
    QPushButton *m_btnSearchToggle = nullptr;
    QPushButton *m_btnNewChatPill = nullptr;
    QLineEdit *m_inSearch = nullptr;
    QVBoxLayout *m_sideLayout = nullptr;
    QFrame *m_sideFooter = nullptr;
    QLabel *m_modelStatusLbl = nullptr;
    QPushButton *m_btnTheme = nullptr;
    QPushButton *m_btnSettings = nullptr;

    QFrame *m_chatPane = nullptr;
    QFrame *m_topBar = nullptr;
    QFrame *m_topCapsule = nullptr;
    QLabel *m_headerTitleLbl = nullptr;
    QLabel *m_headerModeBadge = nullptr;
    QScrollArea *m_chatScroll = nullptr;
    QVBoxLayout *m_transcriptLayout = nullptr;

    QWidget *m_roleBarWidget = nullptr;
    QHBoxLayout *m_roleBarLayout = nullptr;
    QFrame *m_composerCard = nullptr;
    ComposerTextEdit *m_inComposer = nullptr;
    QPushButton *m_btnThinking = nullptr;
    QLabel *m_composerHintLbl = nullptr;
    QPushButton *m_btnSend = nullptr;

    QLabel *m_toastLbl = nullptr;
    QTimer *m_toastTimer = nullptr;
};

} // namespace Nuwa
