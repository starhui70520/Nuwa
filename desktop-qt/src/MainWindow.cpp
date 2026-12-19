/**
 * @file MainWindow.cpp
 * @brief Nuwa Qt 桌面端主窗口 UI 渲染、异步侧边栏检索分页、流式回合绑定与写冲突无损恢复实现。
 *
 * 模块职责：
 * - 绘制 HiDPI 矢量工具图标，构建侧边栏与主聊天区双栏布局及动态明暗主题刷新 (`applyTheme`)。
 * - 实现 `TranscriptSearchMarker`：在长消息异步排版改变滚动范围期间持续对齐命中消息位置，直至用户主动接管滚动条。
 * - 实现侧边栏 75ms 防抖搜索与 350ms 延迟后台 FTS5 增量索引构建，按复合游标栈 (`m_historyCursors`) 驱动普通会话与展开项目的独立前后翻页。
 * - 实现 `sendMessage` 写前落盘（先以 `ChangedSuffix` 增量保存用户消息与 `streaming` 占位符，确保存储健康且无版本冲突后再发起网络请求）、流式局部刷新及结束后的冲突兜底另存 (`savePendingTurnAsNew`)。
 * - 实现角色记忆提炼外发前的费用与目标域名二次确认弹窗，并在用户确认后二次复核通道与活动会话未发生切换。
 *
 * 调用链与依赖：
 * - 上游：`MainWindow.h` 声明接口。
 * - 下游：`ChatDatabase`、`KnowledgeDatabase`、`History` (`readHistoryPage` / `updateHistoryIndex`)、`ChatTurnController`、`MemoryExtractController`、`MessageText`、`Dialogs`。
 *
 * 核心约束：
 * - 消息流视口每次最多实例化 64 条消息控件 (`pageSize = 64`)，独立于内存中用于保存与上下文回放的完整 `ChatSession::messages`。
 * - `currentReply` 严格校验 `turn == m_activeTurn`、活动会话 ID 与末尾占位消息 ID 三重匹配，防止迟到信号篡改其他会话。
 */
#include "MainWindow.h"
#include "MessageText.h"

#include <QAction>
#include <QApplication>
#include <QCloseEvent>
#include <QSignalBlocker>
#include <QClipboard>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QGuiApplication>
#include <QIcon>
#include <QInputDialog>
#include <QKeyEvent>
#include <QMenu>
#include <QMessageBox>
#include <QPainter>
#include <QPainterPath>
#include <QPen>
#include <QPixmap>
#include <QScrollBar>
#include <QStyle>
#include <algorithm>
#include <cmath>

namespace Nuwa {

namespace {
// A long page can finish sizing after its first paint. Follow the marker's
// actual position and scroll range until the user takes over scrolling.
class TranscriptSearchMarker final : public QPushButton {
public:
    explicit TranscriptSearchMarker(QScrollArea *area)
        : QPushButton(QStringLiteral("↓ 匹配消息 · 查看原文并定位关键词")), m_area(area) {
        setObjectName(QStringLiteral("transcriptHit"));
        setProperty("variant", QStringLiteral("soft"));
        setCursor(Qt::PointingHandCursor);
        auto *bar = area->verticalScrollBar();
        m_align.setSingleShot(true);
        connect(&m_align, &QTimer::timeout, this, [this] {
            auto *content = m_area ? m_area->widget() : nullptr;
            if (!content || !content->isAncestorOf(this)) return;
            m_area->verticalScrollBar()->setValue(mapTo(content, QPoint()).y() - 12);
        });
        connect(bar, &QScrollBar::rangeChanged, this, &TranscriptSearchMarker::schedule);
        const auto release = [this] { m_area.clear(); m_align.stop(); };
        connect(bar, &QScrollBar::actionTriggered, this, release);
        connect(bar, &QScrollBar::sliderPressed, this, release);
        schedule();
    }

protected:
    void moveEvent(QMoveEvent *event) override {
        QPushButton::moveEvent(event);
        schedule();
    }

private:
    void schedule() { if (m_area) m_align.start(0); }
    QPointer<QScrollArea> m_area;
    QTimer m_align;
};

QPixmap makeHiDpiPixmap(int logicalSize) {
    constexpr int dpr = 2;
    QPixmap pm(logicalSize * dpr, logicalSize * dpr);
    pm.setDevicePixelRatio(dpr);
    pm.fill(Qt::transparent);
    return pm;
}

QIcon makeBluePlusIcon(const QString &brandHex) {
    QPixmap pm = makeHiDpiPixmap(22);
    QPainter p(&pm);
    p.setRenderHint(QPainter::Antialiasing);
    p.setBrush(QColor(brandHex));
    p.setPen(Qt::NoPen);
    p.drawEllipse(QRectF(1.0, 1.0, 20.0, 20.0));
    p.setPen(QPen(Qt::white, 2.0, Qt::SolidLine, Qt::RoundCap));
    p.drawLine(QPointF(11.0, 6.2), QPointF(11.0, 15.8));
    p.drawLine(QPointF(6.2, 11.0), QPointF(15.8, 11.0));
    return QIcon(pm);
}

QIcon makeSidebarToggleIcon(const QString &colorHex) {
    QPixmap pm = makeHiDpiPixmap(20);
    QPainter p(&pm);
    p.setRenderHint(QPainter::Antialiasing);
    const QColor c(colorHex);
    p.setPen(QPen(c, 1.6, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
    p.setBrush(Qt::NoBrush);
    p.drawRoundedRect(QRectF(2.0, 3.2, 16.0, 13.6), 2.8, 2.8);
    p.setBrush(c);
    p.setPen(Qt::NoPen);
    p.drawRoundedRect(QRectF(2.0, 3.2, 5.6, 13.6), 2.2, 2.2);
    return QIcon(pm);
}

QIcon makeSearchIcon(const QString &colorHex) {
    QPixmap pm = makeHiDpiPixmap(20);
    QPainter p(&pm);
    p.setRenderHint(QPainter::Antialiasing);
    p.setPen(QPen(QColor(colorHex), 1.65, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
    p.setBrush(Qt::NoBrush);
    p.drawEllipse(QRectF(3.0, 3.0, 11.0, 11.0));
    p.drawLine(QPointF(12.6, 12.6), QPointF(17.0, 17.0));
    return QIcon(pm);
}

QIcon makeThinPlusIcon(const QString &colorHex) {
    QPixmap pm = makeHiDpiPixmap(16);
    QPainter p(&pm);
    p.setRenderHint(QPainter::Antialiasing);
    p.setPen(QPen(QColor(colorHex), 1.6, Qt::SolidLine, Qt::RoundCap));
    p.drawLine(QPointF(8.0, 2.8), QPointF(8.0, 13.2));
    p.drawLine(QPointF(2.8, 8.0), QPointF(13.2, 8.0));
    return QIcon(pm);
}

QPixmap makeFolderPixmap(const QString &colorHex, bool open) {
    QPixmap pm = makeHiDpiPixmap(16);
    QPainter p(&pm);
    p.setRenderHint(QPainter::Antialiasing);
    const QColor c(colorHex);
    p.setPen(QPen(c, 1.45, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
    p.setBrush(open ? QColor(c.red(), c.green(), c.blue(), 26) : Qt::NoBrush);
    QPainterPath path;
    path.moveTo(1.8, 4.4);
    path.lineTo(1.8, 12.6);
    path.quadTo(1.8, 13.5, 2.8, 13.5);
    path.lineTo(13.2, 13.5);
    path.quadTo(14.2, 13.5, 14.2, 12.6);
    path.lineTo(14.2, 5.8);
    path.quadTo(14.2, 4.8, 13.2, 4.8);
    path.lineTo(7.8, 4.8);
    path.lineTo(6.3, 3.2);
    path.lineTo(2.8, 3.2);
    path.quadTo(1.8, 3.2, 1.8, 4.4);
    path.closeSubpath();
    p.drawPath(path);
    return pm;
}

QIcon makeMoreDotsIcon(const QString &colorHex) {
    QPixmap pm = makeHiDpiPixmap(16);
    QPainter p(&pm);
    p.setRenderHint(QPainter::Antialiasing);
    p.setBrush(QColor(colorHex));
    p.setPen(Qt::NoPen);
    p.drawEllipse(QPointF(3.5, 8.0), 1.25, 1.25);
    p.drawEllipse(QPointF(8.0, 8.0), 1.25, 1.25);
    p.drawEllipse(QPointF(12.5, 8.0), 1.25, 1.25);
    return QIcon(pm);
}

QIcon makeThemeIcon(const QString &colorHex, bool darkMode) {
    QPixmap pm = makeHiDpiPixmap(18);
    QPainter p(&pm);
    p.setRenderHint(QPainter::Antialiasing);
    const QColor c(colorHex);
    p.setPen(QPen(c, 1.5, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
    p.setBrush(Qt::NoBrush);
    if (darkMode) {
        p.drawEllipse(QPointF(9.0, 9.0), 3.4, 3.4);
        const double r1 = 5.4, r2 = 7.3;
        for (int i = 0; i < 8; ++i) {
            const double ang = i * 3.14159265 / 4.0;
            p.drawLine(QPointF(9.0 + r1 * std::cos(ang), 9.0 + r1 * std::sin(ang)),
                       QPointF(9.0 + r2 * std::cos(ang), 9.0 + r2 * std::sin(ang)));
        }
    } else {
        QPainterPath moon;
        moon.addEllipse(QPointF(9.2, 9.0), 5.6, 5.6);
        QPainterPath cut;
        cut.addEllipse(QPointF(11.6, 7.2), 4.6, 4.6);
        p.setBrush(c);
        p.setPen(Qt::NoPen);
        p.drawPath(moon.subtracted(cut));
    }
    return QIcon(pm);
}

QIcon makeGearIcon(const QString &colorHex) {
    QPixmap pm = makeHiDpiPixmap(18);
    QPainter p(&pm);
    p.setRenderHint(QPainter::Antialiasing);
    const QColor c(colorHex);
    p.setPen(QPen(c, 1.5, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
    p.setBrush(Qt::NoBrush);
    p.drawEllipse(QPointF(9.0, 9.0), 2.5, 2.5);
    p.drawEllipse(QPointF(9.0, 9.0), 5.2, 5.2);
    for (int i = 0; i < 8; ++i) {
        const double ang = i * 3.14159265 / 4.0;
        p.drawLine(QPointF(9.0 + 5.3 * std::cos(ang), 9.0 + 5.3 * std::sin(ang)),
                   QPointF(9.0 + 7.1 * std::cos(ang), 9.0 + 7.1 * std::sin(ang)));
    }
    return QIcon(pm);
}

std::unique_ptr<DataDirLock> acquireOrAdoptWriterLock(
    const QString &dataDir, std::unique_ptr<DataDirLock> writerLock) {
    if (writerLock) return writerLock;
    auto lock = std::make_unique<DataDirLock>(dataDir);
    lock->tryAcquire(0);
    return lock;
}
} // namespace

// ============================================================================
// ComposerTextEdit
// ============================================================================

void ComposerTextEdit::keyPressEvent(QKeyEvent *event) {
    if (event->key() == Qt::Key_Return || event->key() == Qt::Key_Enter) {
        if (event->modifiers() & Qt::ShiftModifier) {
            QPlainTextEdit::keyPressEvent(event);
        } else {
            event->accept();
            emit submitRequested();
        }
        return;
    }
    QPlainTextEdit::keyPressEvent(event);
}

// ============================================================================
// CharacterInvocationCardWidget
// ============================================================================

CharacterInvocationCardWidget::CharacterInvocationCardWidget(
    const CharacterInvocationRecord &record,
    const NuwaPalette &palette,
    const QString &extractingCharId,
    const std::function<void(const CharacterInvocationRecord &)> &onExtractMemory,
    bool expanded,
    QWidget *parent)
    : QFrame(parent), m_record(record), m_expanded(expanded || record.status == CharacterCallStatus::Streaming) {
    const bool isLive = record.status == CharacterCallStatus::Streaming;
    const bool isExtracting = !extractingCharId.isEmpty() && extractingCharId == record.characterId;

    setObjectName(QStringLiteral("charInvCard"));
    setStyleSheet(QStringLiteral("#charInvCard { background: %1; border: 1px solid %2; border-radius: 14px; }")
                      .arg(palette.cardSubtle, isLive ? palette.brand : palette.controlBorder));

    auto *root = new QVBoxLayout(this);
    root->setContentsMargins(12, 9, 12, 9);
    root->setSpacing(6);

    auto *hdr = new ClickableWidget();
    connect(hdr, &ClickableWidget::clicked, this, &CharacterInvocationCardWidget::toggleExpand);
    auto *hl = new QHBoxLayout(hdr);
    hl->setContentsMargins(0, 0, 0, 0);
    hl->setSpacing(8);
    hl->addWidget(new CharacterAvatarWidget(record.characterName, record.avatarPreset, record.avatarUri, 28));

    auto *tcol = new QVBoxLayout();
    tcol->setSpacing(1);
    const QString statusTag = isLive
        ? QStringLiteral(" · 正在回应…")
        : (record.status == CharacterCallStatus::Error ? QStringLiteral(" · 异常") : QString());
    auto *title = new QLabel(QStringLiteral("调用角色接口 · %1%2").arg(record.characterName, statusTag));
    title->setStyleSheet(QStringLiteral("font-size: 13px; font-weight: 700; color: %1;").arg(palette.labelPrimary));

    QString metaStr;
    if (isLive) {
        metaStr = QStringLiteral("主会话已注入局部背景，等待角色本色回应…");
    } else {
        const double sec = std::round((record.elapsedMs.value_or(0)) / 100.0) / 10.0;
        metaStr = QStringLiteral("耗时 %1s · 唤醒记忆 %2 条").arg(sec, 0, 'f', 1).arg(record.recalledMemoriesUsed);
        if (!record.triggeredLoreTitles.isEmpty()) {
            metaStr += QStringLiteral(" · 世界书 %1 条").arg(record.triggeredLoreTitles.size());
        }
    }
    auto *meta = new QLabel(metaStr);
    meta->setStyleSheet(QStringLiteral("font-size: 11px; color: %1;").arg(palette.labelTertiary));
    tcol->addWidget(title);
    tcol->addWidget(meta);
    hl->addLayout(tcol, 1);

    m_chevron = new QLabel(m_expanded ? QStringLiteral("▴") : QStringLiteral("▾"));
    m_chevron->setStyleSheet(QStringLiteral("font-size: 13px; color: %1;").arg(palette.labelTertiary));
    hl->addWidget(m_chevron);
    root->addWidget(hdr);

    m_summaryLbl = new QLabel();
    m_summaryLbl->setWordWrap(true);
    m_summaryLbl->setStyleSheet(QStringLiteral("font-size: 12.5px; color: %1;").arg(palette.labelSecondary));
    QString previewTxt = record.characterReply;
    previewTxt.replace(QLatin1Char('\n'), QLatin1Char(' '));
    previewTxt = previewTxt.trimmed();
    if (previewTxt.size() > 95) previewTxt = previewTxt.left(95) + QStringLiteral("…");
    if (!previewTxt.isEmpty()) {
        m_summaryLbl->setText(QStringLiteral("「%1」：%2").arg(record.characterName, previewTxt));
    }
    m_summaryLbl->setVisible(!m_expanded && !previewTxt.isEmpty());
    root->addWidget(m_summaryLbl);

    m_detailBox = new QWidget();
    auto *dl = new QVBoxLayout(m_detailBox);
    dl->setContentsMargins(0, 2, 0, 0);
    dl->setSpacing(6);

    if (!record.injectedKnowledge.trimmed().isEmpty()) {
        auto *kbox = makeStyledBox(
            QStringLiteral("injectedKnowBox"),
            QStringLiteral("background: %1; border-radius: 9px; border: none;").arg(palette.brandSoft));
        auto *kl = new QVBoxLayout(kbox);
        kl->setContentsMargins(9, 7, 9, 7);
        kl->setSpacing(3);
        auto *kh = new QLabel(QStringLiteral("主会话选择性透传的知识与背景："));
        kh->setStyleSheet(QStringLiteral("font-size: 11px; font-weight: 700; color: %1;").arg(palette.brandText));
        auto *kb = new QLabel(record.injectedKnowledge);
        kb->setWordWrap(true);
        kb->setTextInteractionFlags(Qt::TextSelectableByMouse);
        kb->setStyleSheet(QStringLiteral("font-size: 12px; color: %1;").arg(palette.labelSecondary));
        kl->addWidget(kh);
        kl->addWidget(kb);
        dl->addWidget(kbox);
    }

    if (!record.promptToCharacter.trimmed().isEmpty()) {
        auto *pl = new QLabel(QStringLiteral("情境提问：") + record.promptToCharacter);
        pl->setWordWrap(true);
        pl->setTextInteractionFlags(Qt::TextSelectableByMouse);
        pl->setStyleSheet(QStringLiteral("font-size: 11.5px; color: %1;").arg(palette.labelTertiary));
        dl->addWidget(pl);
    }

    if (!record.characterReply.trimmed().isEmpty()) {
        auto *rbox = makeStyledBox(
            QStringLiteral("charReplyBox"),
            QStringLiteral("background: %1; border: 1px solid %2; border-radius: 9px;").arg(palette.cardBg, palette.controlBorder));
        auto *rl = new QVBoxLayout(rbox);
        rl->setContentsMargins(10, 8, 10, 8);
        rl->setSpacing(6);
        auto *rh = new QLabel(QStringLiteral("「%1」原始回复：").arg(record.characterName));
        rh->setStyleSheet(QStringLiteral("font-size: 11.5px; font-weight: 700; color: %1;").arg(palette.labelPrimary));
        auto *rb = new QLabel(record.characterReply);
        rb->setWordWrap(true);
        rb->setTextInteractionFlags(Qt::TextSelectableByMouse);
        rb->setStyleSheet(QStringLiteral("font-size: 13px; color: %1;").arg(palette.labelPrimary));
        rl->addWidget(rh);
        rl->addWidget(rb);

        if (!isLive && record.status == CharacterCallStatus::Done) {
            auto *btnRow = new QHBoxLayout();
            btnRow->addStretch();
            auto *btnEx = new QPushButton(isExtracting ? QStringLiteral("整理入库中…") : QStringLiteral("✨ 提炼进角色记忆"));
            btnEx->setProperty("variant", QStringLiteral("soft"));
            btnEx->setEnabled(!isExtracting);
            connect(btnEx, &QPushButton::clicked, this, [this, onExtractMemory]() { onExtractMemory(m_record); });
            btnRow->addWidget(btnEx);
            rl->addLayout(btnRow);
        }
        dl->addWidget(rbox);
    }

    m_detailBox->setVisible(m_expanded);
    root->addWidget(m_detailBox);
}

void CharacterInvocationCardWidget::toggleExpand() {
    m_expanded = !m_expanded;
    m_chevron->setText(m_expanded ? QStringLiteral("▴") : QStringLiteral("▾"));
    m_detailBox->setVisible(m_expanded);
    m_summaryLbl->setVisible(!m_expanded && !m_summaryLbl->text().isEmpty());
}

// ============================================================================
// AssistantMessageWidget
// ============================================================================

AssistantMessageWidget::AssistantMessageWidget(
    const ChatMessage &message,
    const QList<CharacterInvocationRecord> &invocations,
    const NuwaPalette &palette,
    const QString &extractingCharId,
    const std::function<void(const CharacterInvocationRecord &)> &onExtractMemory,
    const std::function<void(const QString &)> &onCopyText,
    QWidget *parent)
    : QWidget(parent)
    , m_message(message)
    , m_palette(palette)
    , m_onExtractMemory(onExtractMemory)
    , m_onCopyText(onCopyText)
    , m_thinkingExpanded(message.status == QLatin1String("streaming")) {
    auto *root = new QVBoxLayout(this);
    root->setContentsMargins(0, 6, 0, 12);
    root->setSpacing(8);

    m_thinkingFrame = makeStyledBox(
        QStringLiteral("thinkingPanel"),
        QStringLiteral("background: %1; border: 1px solid %2; border-radius: 12px;").arg(palette.cardSubtle, palette.controlBorder));
    auto *tl = new QVBoxLayout(m_thinkingFrame);
    tl->setContentsMargins(11, 8, 11, 8);
    tl->setSpacing(5);
    m_thinkHdrBtn = new QPushButton(QStringLiteral("✨ 思考中…"));
    m_thinkHdrBtn->setProperty("variant", QStringLiteral("ghost"));
    m_thinkHdrBtn->setStyleSheet(QStringLiteral("text-align: left; font-size: 12.5px; font-weight: 600; color: %1; padding: 2px 0;").arg(palette.brandText));
    connect(m_thinkHdrBtn, &QPushButton::clicked, this, [this]() {
        m_thinkingExpanded = !m_thinkingExpanded;
        m_thinkBody->setVisible(m_thinkingExpanded);
        updateThinkHeader();
    });
    tl->addWidget(m_thinkHdrBtn);
    m_thinkBody = new MessageTextLabel();
    m_thinkBody->setStyleSheet(QStringLiteral("font-size: 12px; color: %1;").arg(palette.labelSecondary));
    tl->addWidget(m_thinkBody);
    root->addWidget(m_thinkingFrame);

    m_invocationsContainer = new QWidget();
    m_invocationsLayout = new QVBoxLayout(m_invocationsContainer);
    m_invocationsLayout->setContentsMargins(0, 0, 0, 0);
    m_invocationsLayout->setSpacing(8);
    root->addWidget(m_invocationsContainer);

    m_waitingLbl = new QLabel(QStringLiteral("✨ 思考与调度中…"));
    m_waitingLbl->setStyleSheet(QStringLiteral("font-size: 13.5px; color: %1;").arg(palette.labelSecondary));
    root->addWidget(m_waitingLbl);

    m_answerLbl = new MessageTextLabel();
    m_answerLbl->setStyleSheet(QStringLiteral("font-size: 14.5px; color: %1;").arg(palette.labelPrimary));
    root->addWidget(m_answerLbl);

    m_errorLbl = new MessageTextLabel();
    m_errorLbl->setStyleSheet(
        QStringLiteral("background: %1; color: %2; border: 1px solid %2; border-radius: 10px; padding: 8px 10px; font-size: 12.5px;")
            .arg(palette.errorSoft, palette.error));
    root->addWidget(m_errorLbl);

    m_actionBar = new QWidget();
    auto *al = new QHBoxLayout(m_actionBar);
    al->setContentsMargins(0, 0, 0, 0);
    auto *btnCopy = new QPushButton(QStringLiteral("📋 复制正文"));
    btnCopy->setProperty("variant", QStringLiteral("ghost"));
    btnCopy->setStyleSheet(QStringLiteral("font-size: 11.5px; color: %1; padding: 3px 8px;").arg(palette.labelTertiary));
    connect(btnCopy, &QPushButton::clicked, this, [this]() { m_onCopyText(m_message.content); });
    al->addWidget(btnCopy);
    al->addStretch();
    root->addWidget(m_actionBar);

    updateContent(message, invocations, extractingCharId);
}

void AssistantMessageWidget::updateThinkHeader() {
    const QString arrow = m_thinkingExpanded ? QStringLiteral("▴") : QStringLiteral("▾");
    if (m_message.status == QLatin1String("streaming") && m_message.content.isEmpty()) {
        m_thinkHdrBtn->setText(QStringLiteral("✨ 思考中… ") + arrow);
    } else if (m_message.thinkingSeconds.has_value()) {
        m_thinkHdrBtn->setText(QStringLiteral("✨ 已思考（用时 %1 秒） %2").arg(m_message.thinkingSeconds.value(), 0, 'f', 1).arg(arrow));
    } else {
        m_thinkHdrBtn->setText(QStringLiteral("✨ 思考过程 ") + arrow);
    }
}

void AssistantMessageWidget::updateContent(
    const ChatMessage &message,
    const QList<CharacterInvocationRecord> &invocations,
    const QString &extractingCharId) {
    m_message = message;
    const bool hasThinking = !QStringView(message.reasoning).trimmed().isEmpty();
    m_thinkingFrame->setVisible(hasThinking);
    if (hasThinking) {
        updateThinkHeader();
        m_thinkBody->setMessage(message.reasoning);
        m_thinkBody->setVisible(m_thinkingExpanded);
    }

    updateInvocations(invocations, extractingCharId);

    const bool hasAnswer = !QStringView(message.content).trimmed().isEmpty();
    m_answerLbl->setVisible(hasAnswer);
    if (hasAnswer) {
        m_answerLbl->setMessage(message.content, &m_palette);
    }

    const bool hasErr = !QStringView(message.errorMessage).trimmed().isEmpty();
    const bool stopped = message.status == QLatin1String("stopped");
    m_errorLbl->setVisible(hasErr || stopped);
    if (stopped) {
        m_errorLbl->setMessage(QStringLiteral("生成已停止，本轮未纳入后续请求"));
    } else if (hasErr) {
        m_errorLbl->setMessage(QStringLiteral("请求异常：") + message.errorMessage);
    }

    const bool isWaiting = message.status == QLatin1String("streaming") && !hasAnswer && !hasThinking && invocations.isEmpty();
    m_waitingLbl->setVisible(isWaiting);
    m_actionBar->setVisible(message.status != QLatin1String("streaming") && hasAnswer);
}

void AssistantMessageWidget::updateInvocations(
    const QList<CharacterInvocationRecord> &invocations, const QString &extractingCharId) {
    clearLayout(m_invocationsLayout);
    m_invocationsContainer->setVisible(!invocations.isEmpty());
    for (const auto &rec : invocations) {
        auto *card = new CharacterInvocationCardWidget(
            rec, m_palette, extractingCharId, m_onExtractMemory, rec.status == CharacterCallStatus::Streaming);
        m_invocationsLayout->addWidget(card);
    }
}

void AssistantMessageWidget::expandFirstInvocationForPreview() {
    if (m_invocationsLayout && m_invocationsLayout->count() > 0) {
        if (auto *card = qobject_cast<CharacterInvocationCardWidget *>(m_invocationsLayout->itemAt(0)->widget())) {
            card->toggleExpand();
        }
    }
}

// ============================================================================
// NuwaMainWindow
// ============================================================================

NuwaMainWindow::NuwaMainWindow(const QString &dataDir, QWidget *parent, QNetworkAccessManager *network,
                               std::unique_ptr<DataDirLock> writerLock)
    : QMainWindow(parent)
    , m_dataDir(dataDir)
    , m_writerLock(acquireOrAdoptWriterLock(dataDir, std::move(writerLock)))
    , m_chatDb(dataDir)
    , m_knowledgeDb(QDir(dataDir).filePath(QStringLiteral("nuwa_knowledge.db")))
    , m_nam(network ? network : new QNetworkAccessManager(this))
    , m_settings(m_chatDb.loadSettings())
    , m_palette(getPalette(m_settings.darkMode)) {
    setWindowTitle(QStringLiteral("Nuwa PC · 角色卡与创作空间验证端 (Qt 6 C++)"));
    resize(1260, 820);
    setMinimumSize(940, 640);

    m_historyWorkers.setMaxThreadCount(1);
    m_searchTimer.setSingleShot(true);
    m_indexTimer.setSingleShot(true);
    connect(&m_searchTimer, &QTimer::timeout, this, &NuwaMainWindow::scheduleHistorySearch);
    connect(&m_indexTimer, &QTimer::timeout, this, [this]() {
        if (!hasWriterLock()) return;
        m_historyWorkers.start([this, dir = m_dataDir, generation = m_historyGeneration.load()] {
            updateHistoryIndex(dir, [this, generation] { return generation != m_historyGeneration; });
        });
    });
    loadChatHistory();
    loadStudioState();
    buildUi();
    refreshStorageHint();
    applyTheme();
    refreshAllUi();
}

NuwaMainWindow::~NuwaMainWindow() {
    stopActiveTurn();
    cancelMemoryExtraction();
    ++m_historyGeneration;
    m_historyWorkers.clear();
    m_historyWorkers.waitForDone();
}

void NuwaMainWindow::closeEvent(QCloseEvent *event) {
    stopActiveTurn();
    if (!retryPendingSessionWrites()
        && QMessageBox::warning(this, QStringLiteral("对话尚未保存"),
               QStringLiteral("本轮结果仅保留在内存里。关闭将丢失这些内容，取消后可重试保存。"),
               QMessageBox::Cancel | QMessageBox::Discard, QMessageBox::Cancel) != QMessageBox::Discard) {
        event->ignore();
        return;
    }
    QMainWindow::closeEvent(event);
}

bool NuwaMainWindow::confirmWrite(bool saved) {
    if (saved) return true;
    const auto message = QStringLiteral("更改未保存，请检查本地存储后重试");
    if (auto *dialog = QApplication::activeModalWidget()) {
        QMessageBox::warning(dialog, QStringLiteral("保存失败"), message);
    } else {
        showToast(message);
    }
    return false;
}

bool NuwaMainWindow::retryPendingSessionWrites() {
    if (m_pendingSessionWrites.isEmpty()) return true;
    for (auto &session : m_sessions) {
        const auto pending = m_pendingSessionWrites.constFind(session.id);
        if (pending == m_pendingSessionWrites.cend()) continue;
        if (m_chatDb.saveSession(session, std::nullopt, pending.value(), ChatDatabase::WriteScope::ChangedSuffix)) {
            m_pendingSessionWrites.remove(session.id);
        }
    }
    refreshStorageHint();
    if (!m_pendingSessionWrites.isEmpty()) {
        showToast(m_chatDb.sessionWriteConflict() ? QStringLiteral("原对话已更改或删除，请另存本轮")
                                                  : QStringLiteral("本轮未保存，可在输入框下方重试保存"));
        return false;
    }
    return true;
}

// Explicit recovery never overwrites the changed conversation or sends a request.
// Preserve only this user/assistant pair and its invocation records, with fresh IDs.
void NuwaMainWindow::savePendingTurnAsNew() {
    const auto *session = activeSession();
    if (!session || session->messages.size() < 2 || !m_pendingSessionWrites.contains(session->id)) return;
    const auto &messages = session->messages;
    ChatSession copy;
    copy.title = session->title + QStringLiteral("（另存本轮）");
    copy.messages = {messages.at(messages.size() - 2), messages.constLast()};
    if (copy.messages.first().role != QLatin1String("user") || copy.messages.last().role != QLatin1String("assistant")) return;
    copy.messages.first().id = newId();
    copy.messages.last().id = newId();
    auto binding = m_studioState.activeBinding(session->id);
    if (binding) binding->sessionId = copy.id;
    auto calls = m_pendingSessionWrites.value(session->id);
    for (auto &call : calls) {
        call.id = newId();
        call.sessionId = copy.id;
        call.assistantMessageId = copy.messages.constLast().id;
    }
    if (!m_chatDb.saveSession(copy, binding, calls)) {
        showToast(QStringLiteral("另存失败，本轮仍在内存中。请检查本地存储后重试"));
        return;
    }
    m_pendingSessionWrites.remove(session->id);
    m_sessions = {copy};
    m_activeSessionId = copy.id;
    m_transcriptOffset = 0;
    m_studioState.bindingsBySessionId.clear();
    if (binding) m_studioState.bindingsBySessionId.insert(copy.id, *binding);
    m_studioState.invocationsByMessageId.clear();
    if (!calls.isEmpty()) m_studioState.invocationsByMessageId.insert(copy.messages.constLast().id, calls);
    m_historyCursors.clear();
    refreshStorageHint();
    refreshAllUi();
    showToast(QStringLiteral("已将本轮另存为新对话"));
}

void NuwaMainWindow::refreshStorageHint() {
    if (!m_composerHintLbl) return;
    if (!m_pendingSessionWrites.isEmpty()) {
        const auto reason = m_chatDb.sessionWriteConflict() ? QStringLiteral("原对话已更改或删除")
                                                             : QStringLiteral("回复仅保留在内存");
        m_composerHintLbl->setText(reason + QStringLiteral(" · <a href=\"retry\">重试保存</a> · "
                                                          "<a href=\"recover\">另存本轮为新对话</a>"));
    } else if (m_chatDb.settingsReadFailed() || m_chatDb.historyReadFailed() || m_knowledgeDb.characterReadFailed()) {
        m_composerHintLbl->setText(QStringLiteral("本地数据读取失败 · <a href=\"reload\">重试读取</a>"));
    } else if (m_chatDb.sessionWriteConflict() && !m_activeSessionId.isEmpty()) {
        m_composerHintLbl->setText(QStringLiteral("对话已更改或删除 · <a href=\"refresh\">重新读取</a> · "
                                                 "<a href=\"new\">新建对话</a>"));
    } else {
        m_composerHintLbl->setText(QStringLiteral("本回答由 AI 生成，内容仅供参考"));
    }
}

bool NuwaMainWindow::loadChatHistory(const QString &sessionId) {
    std::optional<SessionCreationBinding> binding;
    auto session = m_chatDb.loadSession(sessionId, binding);
    if (m_chatDb.historyReadFailed() || (!session && !sessionId.isEmpty())) return false;
    m_sessions.clear();
    m_transcriptOffset = 0;
    m_studioState.bindingsBySessionId.clear();
    if (session) {
        if (hasWriterLock() && (!m_activeTurn || !m_activeTurn->isRunning())) {
            m_chatDb.recoverInterruptedStreaming(*session, *m_writerLock);
        }
        m_sessions.append(std::move(*session));
        if (binding) m_studioState.bindingsBySessionId.insert(binding->sessionId, *binding);
    }
    return true;
}

void NuwaMainWindow::loadStudioState() {
    const auto characters = m_knowledgeDb.loadAllCharacters();
    refreshStorageHint();
    if (m_knowledgeDb.characterReadFailed()) return;
    m_studioState.characters = characters;
    m_studioState.creationGroups = m_knowledgeDb.loadAllCreationGroups();
    m_studioState.worldbookByGroupId = m_knowledgeDb.loadAllWorldbookByGroup();
    if (!m_studioState.creationGroups.isEmpty() && m_expandedGroupIds.isEmpty()) {
        m_expandedGroupIds.insert(m_studioState.creationGroups.first().id);
    }
}

ChatSession *NuwaMainWindow::activeSession() {
    if (m_activeSessionId.isEmpty()) return nullptr;
    for (auto &s : m_sessions) {
        if (s.id == m_activeSessionId) return &s;
    }
    return nullptr;
}

void NuwaMainWindow::buildUi() {
    auto *central = new QWidget(this);
    setCentralWidget(central);
    auto *mainLay = new QHBoxLayout(central);
    mainLay->setContentsMargins(0, 0, 0, 0);
    mainLay->setSpacing(0);

    m_splitter = new QSplitter(Qt::Horizontal);
    m_splitter->setHandleWidth(1);
    mainLay->addWidget(m_splitter);

    // --- LEFT SIDEBAR (Minimalist flat 3-section list: 角色 / 项目 / 聊天) ---
    m_sidebar = new QFrame();
    m_sidebar->setObjectName(QStringLiteral("nuwaSidebar"));
    m_sidebar->setMinimumWidth(248);
    m_sidebar->setMaximumWidth(340);
    auto *sl = new QVBoxLayout(m_sidebar);
    sl->setContentsMargins(14, 12, 14, 12);
    sl->setSpacing(10);

    // Top minimal icon row: Sidebar collapse + Search toggle
    auto *utilRow = new QHBoxLayout();
    utilRow->setSpacing(6);
    m_btnCollapse = new QPushButton();
    m_btnCollapse->setProperty("variant", QStringLiteral("ghost"));
    m_btnCollapse->setFixedSize(32, 32);
    m_btnCollapse->setIconSize(QSize(20, 20));
    m_btnCollapse->setCursor(Qt::PointingHandCursor);
    m_btnCollapse->setToolTip(QStringLiteral("收起侧边栏"));
    m_btnCollapse->setStyleSheet(QStringLiteral("padding: 0; border-radius: 8px;"));
    connect(m_btnCollapse, &QPushButton::clicked, this, [this]() {
        m_sidebarVisible = false;
        m_sidebar->setVisible(false);
    });
    m_btnSearchToggle = new QPushButton();
    m_btnSearchToggle->setProperty("variant", QStringLiteral("ghost"));
    m_btnSearchToggle->setFixedSize(32, 32);
    m_btnSearchToggle->setIconSize(QSize(19, 19));
    m_btnSearchToggle->setCursor(Qt::PointingHandCursor);
    m_btnSearchToggle->setToolTip(QStringLiteral("搜索聊天"));
    m_btnSearchToggle->setStyleSheet(QStringLiteral("padding: 0; border-radius: 8px;"));
    connect(m_btnSearchToggle, &QPushButton::clicked, this, [this]() {
        m_searchVisible = !m_searchVisible;
        m_inSearch->setVisible(m_searchVisible);
        if (m_searchVisible) {
            m_inSearch->setFocus();
        } else {
            m_inSearch->clear();
        }
    });
    utilRow->addWidget(m_btnCollapse);
    utilRow->addWidget(m_btnSearchToggle);
    utilRow->addStretch();
    sl->addLayout(utilRow);

    // Full-width elevated white pill: "⊕ 新建聊天"
    m_btnNewChatPill = new QPushButton(QStringLiteral(" 新建聊天"));
    m_btnNewChatPill->setObjectName(QStringLiteral("newChatPillBtn"));
    m_btnNewChatPill->setIconSize(QSize(20, 20));
    m_btnNewChatPill->setCursor(Qt::PointingHandCursor);
    m_btnNewChatPill->setFixedHeight(40);
    connect(m_btnNewChatPill, &QPushButton::clicked, this, &NuwaMainWindow::startNormalNewChat);
    sl->addWidget(m_btnNewChatPill);

    // Collapsible inline search input
    m_inSearch = new QLineEdit();
    m_inSearch->setPlaceholderText(QStringLiteral("搜索角色、项目或聊天…"));
    m_inSearch->setVisible(false);
    connect(m_inSearch, &QLineEdit::textChanged, this, [this](const QString &t) {
        m_searchQuery = t.trimmed();
        m_historyCursors.remove(QString());
        refreshSidebar();
    });
    sl->addWidget(m_inSearch);

    auto *sideScroll = new QScrollArea();
    sideScroll->setWidgetResizable(true);
    sideScroll->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    auto *sideContent = new QWidget();
    m_sideLayout = new QVBoxLayout(sideContent);
    m_sideLayout->setContentsMargins(0, 2, 2, 12);
    m_sideLayout->setSpacing(2);
    sideScroll->setWidget(sideContent);
    sl->addWidget(sideScroll, 1);

    m_sideFooter = new QFrame();
    m_sideFooter->setObjectName(QStringLiteral("sideFooter"));
    auto *fl = new QHBoxLayout(m_sideFooter);
    fl->setContentsMargins(6, 6, 4, 2);
    fl->setSpacing(6);
    m_modelStatusLbl = new QLabel();
    fl->addWidget(m_modelStatusLbl, 1);
    m_btnTheme = new QPushButton();
    m_btnTheme->setProperty("variant", QStringLiteral("ghost"));
    m_btnTheme->setFixedSize(28, 28);
    m_btnTheme->setIconSize(QSize(17, 17));
    m_btnTheme->setCursor(Qt::PointingHandCursor);
    m_btnTheme->setToolTip(QStringLiteral("切换浅色 / 深色模式"));
    m_btnTheme->setStyleSheet(QStringLiteral("padding: 0; border-radius: 7px;"));
    connect(m_btnTheme, &QPushButton::clicked, this, &NuwaMainWindow::toggleTheme);
    m_btnSettings = new QPushButton();
    m_btnSettings->setProperty("variant", QStringLiteral("ghost"));
    m_btnSettings->setFixedSize(28, 28);
    m_btnSettings->setIconSize(QSize(17, 17));
    m_btnSettings->setCursor(Qt::PointingHandCursor);
    m_btnSettings->setToolTip(QStringLiteral("设置与模型通道"));
    m_btnSettings->setStyleSheet(QStringLiteral("padding: 0; border-radius: 7px;"));
    connect(m_btnSettings, &QPushButton::clicked, this, &NuwaMainWindow::openSettingsDialog);
    fl->addWidget(m_btnTheme);
    fl->addWidget(m_btnSettings);
    sl->addWidget(m_sideFooter);

    m_splitter->addWidget(m_sidebar);

    // --- RIGHT MAIN CHAT AREA ---
    m_chatPane = new QFrame();
    m_chatPane->setObjectName(QStringLiteral("chatPane"));
    auto *cl = new QVBoxLayout(m_chatPane);
    cl->setContentsMargins(0, 0, 0, 0);
    cl->setSpacing(0);

    m_topBar = new QFrame();
    m_topBar->setObjectName(QStringLiteral("topBar"));
    m_topBar->setFixedHeight(56);
    auto *tbl = new QHBoxLayout(m_topBar);
    tbl->setContentsMargins(16, 8, 16, 8);
    tbl->setSpacing(10);

    auto *btnToggleSide = new QPushButton(QStringLiteral("☰"));
    btnToggleSide->setProperty("variant", QStringLiteral("pill"));
    btnToggleSide->setFixedSize(36, 34);
    connect(btnToggleSide, &QPushButton::clicked, this, [this]() {
        m_sidebarVisible = !m_sidebarVisible;
        m_sidebar->setVisible(m_sidebarVisible);
    });
    tbl->addWidget(btnToggleSide);

    m_headerTitleLbl = new QLabel(QStringLiteral("新对话"));
    m_headerTitleLbl->setStyleSheet(QStringLiteral("font-size: 15.5px; font-weight: 700;"));
    tbl->addWidget(m_headerTitleLbl);

    m_headerModeBadge = new QLabel();
    m_headerModeBadge->setVisible(false);
    tbl->addWidget(m_headerModeBadge);
    tbl->addStretch();

    m_topCapsule = new QFrame();
    m_topCapsule->setObjectName(QStringLiteral("topCapsule"));
    auto *capL = new QHBoxLayout(m_topCapsule);
    capL->setContentsMargins(6, 3, 6, 3);
    capL->setSpacing(4);
    auto *btnCapStudio = new QPushButton(QStringLiteral("🎭 角色卡"));
    btnCapStudio->setProperty("variant", QStringLiteral("ghost"));
    connect(btnCapStudio, &QPushButton::clicked, this, [this]() { openCharacterStudio(); });
    auto *btnCapNew = new QPushButton(QStringLiteral("＋ 新对话"));
    btnCapNew->setProperty("variant", QStringLiteral("ghost"));
    connect(btnCapNew, &QPushButton::clicked, this, &NuwaMainWindow::startNormalNewChat);
    capL->addWidget(btnCapStudio);
    capL->addWidget(btnCapNew);
    tbl->addWidget(m_topCapsule);
    cl->addWidget(m_topBar);

    // Transcript Scroll Area
    m_chatScroll = new QScrollArea();
    m_chatScroll->setWidgetResizable(true);
    m_chatScroll->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    auto *scrollInner = new QWidget();
    auto *outerScrollL = new QHBoxLayout(scrollInner);
    outerScrollL->setContentsMargins(20, 12, 20, 16);
    outerScrollL->addStretch(1);

    auto *transcriptCol = new QWidget();
    transcriptCol->setMaximumWidth(780);
    transcriptCol->setMinimumWidth(460);
    transcriptCol->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Preferred);
    m_transcriptLayout = new QVBoxLayout(transcriptCol);
    m_transcriptLayout->setContentsMargins(0, 0, 0, 0);
    m_transcriptLayout->setSpacing(8);
    outerScrollL->addWidget(transcriptCol, 8);
    outerScrollL->addStretch(1);
    m_chatScroll->setWidget(scrollInner);
    cl->addWidget(m_chatScroll, 1);

    // Bottom Composer Area
    auto *composerWrap = new QWidget();
    auto *cwl = new QHBoxLayout(composerWrap);
    cwl->setContentsMargins(20, 6, 20, 16);
    cwl->addStretch(1);

    auto *composerCol = new QWidget();
    composerCol->setMaximumWidth(780);
    composerCol->setMinimumWidth(460);
    composerCol->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Preferred);
    auto *ccl = new QVBoxLayout(composerCol);
    ccl->setContentsMargins(0, 0, 0, 0);
    ccl->setSpacing(6);

    m_roleBarWidget = new QWidget();
    m_roleBarLayout = new QHBoxLayout(m_roleBarWidget);
    m_roleBarLayout->setContentsMargins(2, 0, 2, 0);
    m_roleBarLayout->setSpacing(6);
    m_roleBarWidget->setVisible(false);
    ccl->addWidget(m_roleBarWidget);

    m_composerCard = new QFrame();
    m_composerCard->setObjectName(QStringLiteral("composerCard"));
    auto *cardL = new QVBoxLayout(m_composerCard);
    cardL->setContentsMargins(14, 10, 12, 10);
    cardL->setSpacing(8);

    m_inComposer = new ComposerTextEdit();
    m_inComposer->setPlaceholderText(QStringLiteral("发消息…（Enter 发送，Shift+Enter 换行）"));
    m_inComposer->setFixedHeight(74);
    m_inComposer->setStyleSheet(QStringLiteral("border: none; background: transparent; padding: 2px; font-size: 14px;"));
    connect(m_inComposer, &ComposerTextEdit::submitRequested, this, &NuwaMainWindow::sendMessage);
    cardL->addWidget(m_inComposer);

    auto *toolsRow = new QHBoxLayout();
    toolsRow->setSpacing(8);
    m_btnThinking = new QPushButton(QStringLiteral("⚛️ 深度思考"));
    m_btnThinking->setCheckable(true);
    m_btnThinking->setChecked(m_settings.thinkingEnabled);
    m_btnThinking->setProperty("variant", QStringLiteral("chip"));
    connect(m_btnThinking, &QPushButton::toggled, this, [this](bool on) {
        AppSettings applied;
        if (!confirmWrite(m_chatDb.updateSettings(
                [on](AppSettings &latest) { latest.thinkingEnabled = on; }, &applied))) {
            const QSignalBlocker blocker(m_btnThinking);
            m_btnThinking->setChecked(m_settings.thinkingEnabled);
            refreshStorageHint();
            return;
        }
        applyLoadedSettings(applied);
    });
    toolsRow->addWidget(m_btnThinking);

    m_composerHintLbl = new QLabel(QStringLiteral("本回答由 AI 生成，内容仅供参考"));
    connect(m_composerHintLbl, &QLabel::linkActivated, this, [this](const QString &action) {
        if (action == QLatin1String("recover")) { savePendingTurnAsNew(); return; }
        if (action == QLatin1String("refresh")) { selectSession(m_activeSessionId); return; }
        if (action == QLatin1String("new")) { startNormalNewChat(); return; }
        if (action == QLatin1String("reload")) {
            if (m_chatDb.settingsReadFailed()) {
                const auto settings = m_chatDb.loadSettings();
                if (!m_chatDb.settingsReadFailed()) {
                    applyLoadedSettings(settings);
                }
            }
            if (m_chatDb.historyReadFailed()) loadChatHistory(m_activeSessionId);
            if (m_knowledgeDb.characterReadFailed()) loadStudioState();
            refreshStorageHint();
            refreshAllUi();
            return;
        }
        if (retryPendingSessionWrites()) showToast(QStringLiteral("已保存对话"));
    });
    toolsRow->addWidget(m_composerHintLbl);
    toolsRow->addStretch();

    m_btnSend = new QPushButton(QStringLiteral("↑ 发送"));
    m_btnSend->setProperty("variant", QStringLiteral("primary"));
    m_btnSend->setMinimumWidth(78);
    connect(m_btnSend, &QPushButton::clicked, this, [this]() {
        if (m_activeTurn && m_activeTurn->isRunning()) stopActiveTurn();
        else sendMessage();
    });
    toolsRow->addWidget(m_btnSend);
    cardL->addLayout(toolsRow);

    ccl->addWidget(m_composerCard);
    cwl->addWidget(composerCol, 8);
    cwl->addStretch(1);
    cl->addWidget(composerWrap);

    m_splitter->addWidget(m_chatPane);
    m_splitter->setSizes({276, 984});

    m_toastLbl = new QLabel(this);
    m_toastLbl->setVisible(false);
    m_toastLbl->setAlignment(Qt::AlignCenter);
    m_toastTimer = new QTimer(this);
    m_toastTimer->setSingleShot(true);
    connect(m_toastTimer, &QTimer::timeout, this, &NuwaMainWindow::hideToast);
}

void NuwaMainWindow::applyTheme() {
    m_palette = getPalette(m_settings.darkMode);
    const auto &p = m_palette;
    setStyleSheet(buildAppStylesheet(p));
    m_sidebar->setStyleSheet(QStringLiteral("#nuwaSidebar { background: %1; border-right: 1px solid %2; }").arg(p.sidebarFill, p.rowDivider));
    m_btnCollapse->setIcon(makeSidebarToggleIcon(p.labelSecondary));
    m_btnSearchToggle->setIcon(makeSearchIcon(p.labelSecondary));
    m_btnNewChatPill->setIcon(makeBluePlusIcon(p.brand));
    m_btnNewChatPill->setStyleSheet(
        QStringLiteral("#newChatPillBtn { background: %1; color: %2; border: 1px solid %3; border-radius: 20px; "
                       "padding: 0 14px; text-align: left; font-size: 13.5px; font-weight: 500; }"
                       "#newChatPillBtn:hover { border-color: %4; background: %5; }")
            .arg(p.cardBg, p.labelPrimary, p.controlBorder, p.brandBorder, p.isDark ? QStringLiteral("#2A2C33") : QStringLiteral("#FDFEFF")));
    m_sideFooter->setStyleSheet(QStringLiteral("#sideFooter { background: transparent; border-top: 1px solid %1; }").arg(p.rowDivider));
    m_chatPane->setStyleSheet(QStringLiteral("#chatPane { background: %1; }").arg(p.chatBg));
    m_topBar->setStyleSheet(QStringLiteral("#topBar { background: %1; border-bottom: 1px solid %2; }").arg(p.chatBg, p.rowDivider));
    m_topCapsule->setStyleSheet(QStringLiteral("#topCapsule { background: %1; border: 1px solid %2; border-radius: 18px; }").arg(p.cardBg, p.controlBorder));
    m_composerCard->setStyleSheet(QStringLiteral("#composerCard { background: %1; border: 1.2px solid %2; border-radius: 20px; }").arg(p.cardBg, p.controlBorder));
    m_composerHintLbl->setStyleSheet(QStringLiteral("font-size: 11px; color: %1;").arg(p.labelCaption));
    m_modelStatusLbl->setStyleSheet(QStringLiteral("font-size: 11.5px; color: %1;").arg(p.labelSecondary));
    m_btnTheme->setIcon(makeThemeIcon(p.labelSecondary, m_settings.darkMode));
    m_btnSettings->setIcon(makeGearIcon(p.labelSecondary));
    m_toastLbl->setStyleSheet(
        QStringLiteral("background: #2C2C2E; color: #FFFFFF; border-radius: 16px; padding: 8px 16px; font-size: 12.5px; font-weight: 600;"));
}

void NuwaMainWindow::applyLoadedSettings(const AppSettings &applied, bool forceRefreshUi) {
    const bool channelChanged = !m_settings.sameChannel(applied);
    const bool themeChanged = m_settings.darkMode != applied.darkMode;
    const bool modelChanged = m_settings.effectiveModel() != applied.effectiveModel()
        || m_settings.requestIssue() != applied.requestIssue();
    if (channelChanged) {
        stopActiveTurn();
        cancelMemoryExtraction();
    }
    m_settings = applied;
    if (m_btnThinking) {
        const QSignalBlocker blocker(m_btnThinking);
        m_btnThinking->setChecked(m_settings.thinkingEnabled);
    }
    if (themeChanged) {
        applyTheme();
    }
    if (themeChanged || forceRefreshUi) {
        refreshAllUi();
    } else if ((channelChanged || modelChanged) && m_modelStatusLbl) {
        const QString modelLbl = m_settings.isRankAiPreset()
            ? QStringLiteral("RankAI 个人通道 · ") + m_settings.effectiveModel()
            : apiProtocolLabel(m_settings.apiProtocol) + QStringLiteral(" · ") + m_settings.effectiveModel();
        m_modelStatusLbl->setText(m_settings.requestIssue().isEmpty() ? modelLbl : QStringLiteral("请在设置中配置个人通道"));
    }
}

void NuwaMainWindow::showToast(const QString &text) {
    m_toastLbl->setText(text);
    m_toastLbl->adjustSize();
    const int w = std::max(180, m_toastLbl->width() + 24);
    const int h = std::max(34, m_toastLbl->height() + 8);
    m_toastLbl->setGeometry((width() - w) / 2, 68, w, h);
    m_toastLbl->raise();
    m_toastLbl->setVisible(true);
    m_toastTimer->start(2800);
}

void NuwaMainWindow::hideToast() {
    m_toastLbl->setVisible(false);
}

void NuwaMainWindow::resizeEvent(QResizeEvent *event) {
    QMainWindow::resizeEvent(event);
    if (m_toastLbl && m_toastLbl->isVisible()) {
        m_toastLbl->move((width() - m_toastLbl->width()) / 2, 68);
    }
}

void NuwaMainWindow::refreshAllUi(const HistoryHit &hit) {
    const QString modelLbl = m_settings.isRankAiPreset()
        ? QStringLiteral("RankAI 个人通道 · ") + m_settings.effectiveModel()
        : apiProtocolLabel(m_settings.apiProtocol) + QStringLiteral(" · ") + m_settings.effectiveModel();
    m_modelStatusLbl->setText(m_settings.requestIssue().isEmpty() ? modelLbl : QStringLiteral("请在设置中配置个人通道"));
    // Selecting a displayed result does not need another full-text query.
    refreshSidebar(!hit.query.isEmpty() && hit.query == m_searchQuery && !m_inSearch->property("historyBusy").toBool());
    refreshHeaderAndRoleBar();
    refreshTranscript(hit);
    syncSendButton();
}

QWidget *NuwaMainWindow::buildFlatSectionHeader(const QString &title) {
    auto *lbl = new QLabel(title);
    lbl->setStyleSheet(
        QStringLiteral("font-size: 12px; font-weight: 500; color: %1; padding: 14px 8px 4px 8px;")
            .arg(m_palette.labelTertiary));
    return lbl;
}

std::optional<HistoryCursor> NuwaMainWindow::historyCursor(const QString &groupId) const {
    const auto it = m_historyCursors.constFind(groupId);
    if (it == m_historyCursors.cend() || it->isEmpty()) return {};
    return it->last();
}

void NuwaMainWindow::scheduleHistorySearch() {
    // Even a collapsed list can scan many rows when most sessions belong to a project.
    // Resolve every visible section on the same serial worker, never on the UI thread.
    QMap<QString, std::optional<HistoryCursor>> sections;
    sections.insert(QString(), historyCursor({}));
    for (const auto &group : std::as_const(m_studioState.creationGroups)) {
        if (m_expandedGroupIds.contains(group.id) && group.name.toLower().contains(m_searchQuery.toLower()))
            sections.insert(group.id, historyCursor(group.id));
    }
    const int limit = m_searchQuery.isEmpty() && !m_chatsExpanded ? 5 : 32;
    m_historyWorkers.start([this, dir = m_dataDir, query = m_searchQuery, sections, limit,
                            generation = m_historyGeneration.load()] {
        const auto stale = [this, generation] { return generation != m_historyGeneration; };
        QMap<QString, HistoryPage> pages;
        for (auto it = sections.cbegin(); it != sections.cend(); ++it) {
            if (stale()) return;
            const bool group = !it.key().isEmpty();
            pages.insert(it.key(), readHistoryPage(dir, group ? QString() : query, it.key(),
                                                   it.value(), group ? 16 : limit, stale));
        }
        if (stale()) return;
        QMetaObject::invokeMethod(this, [this, generation, pages = std::move(pages)] {
            if (generation != m_historyGeneration) return;
            m_historyPages = pages;
            m_inSearch->setProperty("historyBusy", false);
            refreshSidebar(true);
        }, Qt::QueuedConnection);
    });
}

void NuwaMainWindow::appendHistoryPage(const HistoryPage &page, const QString &groupId) {
    const bool group = !groupId.isEmpty();
    const auto addButton = [this](const QString &text, const QString &name, auto action) {
        auto *button = new QPushButton(text);
        button->setObjectName(name);
        button->setProperty("variant", QStringLiteral("ghost"));
        button->setCursor(Qt::PointingHandCursor);
        connect(button, &QPushButton::clicked, this, action);
        m_sideLayout->addWidget(button);
    };
    if (!page.ok) {
        addButton(QStringLiteral("读取聊天失败，点击重试"), QStringLiteral("historyRetry"), [this] { refreshSidebar(); });
        return;
    }
    const bool previous = historyCursor(groupId).has_value();
    if (page.rows.isEmpty() && !group) {
        auto *empty = new QLabel(m_searchQuery.isEmpty() ? QStringLiteral("暂无聊天记录") : QStringLiteral("未找到匹配聊天"));
        empty->setStyleSheet(QStringLiteral("font-size: 12.5px; color: %1; padding: 6px 10px;").arg(m_palette.labelCaption));
        m_sideLayout->addWidget(empty);
    }
    if (previous) {
        addButton(QStringLiteral("上一页"), QStringLiteral("historyPrevious"), [this, groupId] {
            if (historyCursor(groupId)) m_historyCursors[groupId].removeLast();
            refreshSidebar();
        });
    }
    for (const auto &row : page.rows) {
        const auto prefix = group && row.binding && row.binding->mode != SessionRoleMode::CharacterChat
            ? QStringLiteral("✍️ ") : QString();
        m_sideLayout->addWidget(buildSidebarSessionRow(row, group, prefix));
    }
    const bool ordinary = !group && m_searchQuery.isEmpty();
    if (page.more && (!ordinary || m_chatsExpanded)) {
        addButton(QStringLiteral("下一页"), QStringLiteral("historyNext"),
                  [this, groupId, cursor = page.rows.last().cursor] {
            m_historyCursors[groupId].append(cursor);
            refreshSidebar();
        });
    }
    if (ordinary && (page.more || m_chatsExpanded)) {
        addButton(m_chatsExpanded ? QStringLiteral("收起") : QStringLiteral("展开"), QStringLiteral("historyToggle"),
                  [this] {
            m_chatsExpanded = !m_chatsExpanded;
            m_historyCursors.remove(QString());
            refreshSidebar();
        });
    }
}

void NuwaMainWindow::refreshSidebar(bool reuseSearch) {
    if (!reuseSearch) {
        ++m_historyGeneration;
        m_historyWorkers.clear();
        m_searchTimer.stop();
        m_inSearch->setProperty("historyBusy", true);
        if (m_searchQuery.isEmpty()) scheduleHistorySearch();
        else m_searchTimer.start(75);
        m_indexTimer.start(350);
    }
    clearLayout(m_sideLayout);
    const auto &p = m_palette;
    const auto &st = m_studioState;
    const QString q = m_searchQuery.toLower();
    const auto activeBind = st.activeBinding(m_activeSessionId);

    // =========================================================================
    // 1. 角色 (Flat vertical list matching reference's "机器人" section)
    // =========================================================================
    QList<CharacterCard> filteredChars;
    for (const auto &c : st.characters) {
        if (!q.isEmpty() && !c.name.toLower().contains(q) && !c.aliases.join(QLatin1Char(' ')).toLower().contains(q)) {
            continue;
        }
        filteredChars.append(c);
    }

    m_sideLayout->addWidget(buildFlatSectionHeader(QStringLiteral("角色")));

    const int maxCollapsedChars = 3;
    const int shownCharCount = (m_charactersExpanded || !q.isEmpty())
        ? filteredChars.size()
        : std::min<int>(maxCollapsedChars, filteredChars.size());

    for (int i = 0; i < shownCharCount; ++i) {
        const auto &card = filteredChars[i];
        const bool isActiveChar = activeBind.has_value()
            && activeBind->mode == SessionRoleMode::CharacterChat
            && activeBind->characterId == card.id;
        m_sideLayout->addWidget(buildCharacterListRow(card, isActiveChar));
    }

    if (q.isEmpty() && filteredChars.size() > maxCollapsedChars) {
        auto *expBtn = new QPushButton(m_charactersExpanded ? QStringLiteral("收起") : QStringLiteral("展开"));
        expBtn->setProperty("variant", QStringLiteral("ghost"));
        expBtn->setCursor(Qt::PointingHandCursor);
        expBtn->setStyleSheet(
            QStringLiteral("text-align: left; padding: 6px 8px 6px 40px; font-size: 13px; color: %1; border: none;")
                .arg(p.labelTertiary));
        connect(expBtn, &QPushButton::clicked, this, [this]() {
            m_charactersExpanded = !m_charactersExpanded;
            refreshSidebar();
        });
        m_sideLayout->addWidget(expBtn);
    }

    if (q.isEmpty()) {
        auto *btnNewChar = new QPushButton(QStringLiteral("  新角色"));
        btnNewChar->setIcon(makeThinPlusIcon(p.labelSecondary));
        btnNewChar->setIconSize(QSize(15, 15));
        btnNewChar->setProperty("variant", QStringLiteral("ghost"));
        btnNewChar->setCursor(Qt::PointingHandCursor);
        btnNewChar->setStyleSheet(
            QStringLiteral("text-align: left; padding: 7px 10px; font-size: 13.5px; color: %1; border-radius: 10px;")
                .arg(p.labelSecondary));
        connect(btnNewChar, &QPushButton::clicked, this, [this]() { openCharacterStudio(std::nullopt, true); });
        m_sideLayout->addWidget(btnNewChar);
    }

    // =========================================================================
    // 2. 项目 (Flat vertical list matching reference's "项目" + "+ 新项目")
    // =========================================================================
    m_sideLayout->addWidget(buildFlatSectionHeader(QStringLiteral("项目")));

    if (q.isEmpty()) {
        auto *btnNewProj = new QPushButton(QStringLiteral("  新项目"));
        btnNewProj->setIcon(makeThinPlusIcon(p.labelSecondary));
        btnNewProj->setIconSize(QSize(15, 15));
        btnNewProj->setProperty("variant", QStringLiteral("ghost"));
        btnNewProj->setCursor(Qt::PointingHandCursor);
        btnNewProj->setStyleSheet(
            QStringLiteral("text-align: left; padding: 7px 10px; font-size: 13.5px; color: %1; border-radius: 10px;")
                .arg(p.labelPrimary));
        connect(btnNewProj, &QPushButton::clicked, this, [this]() { openCreationGroupDialog(std::nullopt); });
        m_sideLayout->addWidget(btnNewProj);
    }

    for (const auto &group : st.creationGroups) {
        if (!q.isEmpty() && !group.name.toLower().contains(q)) continue;
        m_sideLayout->addWidget(buildProjectListRow(group));

        if (m_expandedGroupIds.contains(group.id)) {
            if (reuseSearch) appendHistoryPage(m_historyPages.value(group.id), group.id);

            // Minimal indented quick actions inside expanded project
            const int loreCnt = st.worldbookByGroupId.value(group.id).size();
            auto *actWrap = new QWidget();
            auto *al = new QHBoxLayout(actWrap);
            al->setContentsMargins(30, 2, 6, 4);
            al->setSpacing(6);
            auto *bNewInProj = new QPushButton(QStringLiteral("+ 新建"));
            bNewInProj->setProperty("variant", QStringLiteral("ghost"));
            bNewInProj->setCursor(Qt::PointingHandCursor);
            bNewInProj->setStyleSheet(QStringLiteral("font-size: 11.5px; color: %1; padding: 3px 6px;").arg(p.brandText));
            connect(bNewInProj, &QPushButton::clicked, this, [this, group]() { openNewInGroupDialog(group); });

            auto *bWb = new QPushButton(QStringLiteral("世界书(%1) / 实测").arg(loreCnt));
            bWb->setProperty("variant", QStringLiteral("ghost"));
            bWb->setCursor(Qt::PointingHandCursor);
            bWb->setStyleSheet(QStringLiteral("font-size: 11.5px; color: %1; padding: 3px 6px;").arg(p.labelTertiary));
            connect(bWb, &QPushButton::clicked, this, [this, group]() { openCreationGroupDialog(group); });
            al->addWidget(bNewInProj);
            al->addWidget(bWb);
            al->addStretch();
            m_sideLayout->addWidget(actWrap);
        }
    }

    if (q.isEmpty() && st.characters.isEmpty() && st.creationGroups.isEmpty()) {
        auto *btnDemo = new QPushButton(QStringLiteral("✨   载入示例项目（长安夜雨）"));
        btnDemo->setProperty("variant", QStringLiteral("ghost"));
        btnDemo->setCursor(Qt::PointingHandCursor);
        btnDemo->setStyleSheet(
            QStringLiteral("text-align: left; padding: 7px 10px; font-size: 13px; font-weight: 600; color: %1; border-radius: 10px;")
                .arg(p.brandText));
        connect(btnDemo, &QPushButton::clicked, this, &NuwaMainWindow::seedDemoProject);
        m_sideLayout->addWidget(btnDemo);
    }

    // =========================================================================
    // 3. 聊天 (Clean flat text list matching reference's "聊天" + "展开")
    // =========================================================================
    m_sideLayout->addWidget(buildFlatSectionHeader(q.isEmpty() ? QStringLiteral("聊天") : QStringLiteral("搜索结果")));

    if (reuseSearch) {
        appendHistoryPage(m_historyPages.value(QString()), {});
    } else {
        m_sideLayout->addWidget(new QLabel(q.isEmpty() ? QStringLiteral("正在读取聊天…") : QStringLiteral("正在搜索聊天…")));
    }

    m_sideLayout->addStretch();
}

QWidget *NuwaMainWindow::buildCharacterListRow(const CharacterCard &card, bool isActive) {
    const auto &p = m_palette;
    auto *row = new ClickableWidget();
    row->setObjectName(QStringLiteral("flatCharRow"));
    const QString hoverBg = p.isDark ? QStringLiteral("#1D1F26") : QStringLiteral("#EEF1F6");
    row->setStyleSheet(
        QStringLiteral("#flatCharRow { background: %1; border-radius: 10px; }"
                       "#flatCharRow:hover { background: %2; }")
            .arg(isActive ? p.sidebarActive : QStringLiteral("transparent"), isActive ? p.sidebarActive : hoverBg));
    connect(row, &ClickableWidget::clicked, this, [this, cid = card.id]() { startCharacterSession(cid, {}); });

    auto *rl = new QHBoxLayout(row);
    rl->setContentsMargins(8, 6, 6, 6);
    rl->setSpacing(10);
    rl->addWidget(new CharacterAvatarWidget(card.name, card.avatarPreset, card.avatarUri, 24));

    QString display = card.name;
    if (!card.aliases.isEmpty() && card.aliases.first().size() <= 6) {
        display += QStringLiteral(" · ") + card.aliases.first();
    }
    auto *lbl = new QLabel(display);
    lbl->setStyleSheet(
        QStringLiteral("font-size: 13.5px; font-weight: %1; color: %2;")
            .arg(isActive ? QStringLiteral("600") : QStringLiteral("400"), p.labelPrimary));
    rl->addWidget(lbl, 1);

    if (isActive) {
        auto *dot = new QLabel(QStringLiteral("●"));
        dot->setStyleSheet(QStringLiteral("font-size: 9px; color: %1;").arg(p.brand));
        rl->addWidget(dot);
    }

    auto *more = new QPushButton();
    more->setIcon(makeMoreDotsIcon(p.labelTertiary));
    more->setIconSize(QSize(14, 14));
    more->setProperty("variant", QStringLiteral("ghost"));
    more->setFixedSize(24, 24);
    more->setStyleSheet(QStringLiteral("padding: 0; border-radius: 6px;"));
    connect(more, &QPushButton::clicked, this, [this, card, more]() { showCharacterRowMenu(card, more); });
    rl->addWidget(more);
    return row;
}

QWidget *NuwaMainWindow::buildProjectListRow(const CreationGroup &group) {
    const auto &p = m_palette;
    const bool isOpen = m_expandedGroupIds.contains(group.id);
    const QString hoverBg = p.isDark ? QStringLiteral("#1D1F26") : QStringLiteral("#EEF1F6");

    auto *row = new ClickableWidget();
    row->setObjectName(QStringLiteral("flatProjRow"));
    row->setStyleSheet(
        QStringLiteral("#flatProjRow { background: transparent; border-radius: 10px; }"
                       "#flatProjRow:hover { background: %1; }")
            .arg(hoverBg));
    connect(row, &ClickableWidget::clicked, this, [this, gid = group.id]() {
        if (m_expandedGroupIds.contains(gid)) m_expandedGroupIds.remove(gid);
        else m_expandedGroupIds.insert(gid);
        refreshSidebar();
    });

    auto *rl = new QHBoxLayout(row);
    rl->setContentsMargins(10, 7, 6, 7);
    rl->setSpacing(10);

    auto *icon = new QLabel();
    icon->setPixmap(makeFolderPixmap(p.labelSecondary, isOpen));
    icon->setFixedSize(16, 16);
    rl->addWidget(icon);

    auto *lbl = new QLabel(group.name);
    lbl->setStyleSheet(QStringLiteral("font-size: 13.5px; font-weight: 500; color: %1;").arg(p.labelPrimary));
    rl->addWidget(lbl, 1);

    auto *more = new QPushButton();
    more->setIcon(makeMoreDotsIcon(p.labelTertiary));
    more->setIconSize(QSize(14, 14));
    more->setProperty("variant", QStringLiteral("ghost"));
    more->setFixedSize(24, 24);
    more->setStyleSheet(QStringLiteral("padding: 0; border-radius: 6px;"));
    connect(more, &QPushButton::clicked, this, [this, group, more]() { showProjectRowMenu(group, more); });
    rl->addWidget(more);
    return row;
}

QFrame *NuwaMainWindow::buildSidebarSessionRow(const HistoryRow &session, bool indented, const QString &rolePrefix) {
    const auto &p = m_palette;
    const bool isSel = session.id == m_activeSessionId;
    const QString hoverBg = p.isDark ? QStringLiteral("#1D1F26") : QStringLiteral("#EEF1F6");

    auto *row = new ClickableWidget();
    row->setObjectName(QStringLiteral("ordinarySessRow"));
    row->setStyleSheet(
        QStringLiteral("#ordinarySessRow { background: %1; border-radius: 10px; }"
                       "#ordinarySessRow:hover { background: %2; }")
            .arg(isSel ? p.sidebarActive : QStringLiteral("transparent"), isSel ? p.sidebarActive : hoverBg));
    connect(row, &ClickableWidget::clicked, this,
            [this, sid = session.id, hit = session.hit]() { selectSession(sid, hit); });

    auto *rl = new QHBoxLayout(row);
    rl->setContentsMargins(indented ? 28 : 10, 7, 6, 7);
    rl->setSpacing(6);

    QString prefix = rolePrefix;
    if (prefix.isEmpty() && session.binding && session.binding->mode == SessionRoleMode::CharacterChat) {
        const auto c = m_studioState.characterById(session.binding->characterId);
        prefix = c.has_value() ? QStringLiteral("🎭 %1 · ").arg(c->name) : QStringLiteral("🎭 ");
    }

    QString titleText = prefix + (session.title.isEmpty() ? QStringLiteral("未命名对话") : session.title);
    if (titleText.size() > 18) titleText = titleText.left(18) + QStringLiteral("…");
    auto *lbl = new QLabel(titleText);
    lbl->setToolTip(session.title);
    lbl->setStyleSheet(
        QStringLiteral("font-size: %1px; font-weight: %2; color: %3;")
            .arg(indented ? 12.5 : 13.5, 0, 'f', 1)
            .arg(isSel ? QStringLiteral("600") : QStringLiteral("400"), p.labelPrimary));
    rl->addWidget(lbl, 1);

    auto *more = new QPushButton();
    more->setIcon(makeMoreDotsIcon(p.labelTertiary));
    more->setIconSize(QSize(14, 14));
    more->setProperty("variant", QStringLiteral("ghost"));
    more->setFixedSize(22, 22);
    more->setStyleSheet(QStringLiteral("padding: 0; border-radius: 6px;"));
    connect(more, &QPushButton::clicked, this, [this, sid = session.id, title = session.title, more]() { showSessionMenu(sid, title, more); });
    rl->addWidget(more);
    return row;
}

void NuwaMainWindow::showCharacterRowMenu(const CharacterCard &card, QWidget *anchor) {
    QMenu menu(this);
    QAction *aChat = menu.addAction(QStringLiteral("💬 开始角色对话"));
    QAction *aEdit = menu.addAction(QStringLiteral("⚙️ 配置角色卡与记忆"));
    QAction *aAll = menu.addAction(QStringLiteral("🎭 打开角色卡中心"));
    menu.addSeparator();
    QAction *aDel = menu.addAction(QStringLiteral("🗑 删除角色"));
    connect(aChat, &QAction::triggered, this, [this, cid = card.id]() { startCharacterSession(cid, {}); });
    connect(aEdit, &QAction::triggered, this, [this, card]() { openCharacterStudio(card); });
    connect(aAll, &QAction::triggered, this, [this]() { openCharacterStudio(); });
    connect(aDel, &QAction::triggered, this, [this, cid = card.id]() {
        if (QMessageBox::question(this, QStringLiteral("删除角色"), QStringLiteral("确定删除该角色卡及其全部角色记忆？")) == QMessageBox::Yes) {
            deleteCharacterCard(cid);
        }
    });
    menu.exec(anchor->mapToGlobal(anchor->rect().bottomRight()));
}

void NuwaMainWindow::showProjectRowMenu(const CreationGroup &group, QWidget *anchor) {
    QMenu menu(this);
    QAction *aNewSess = menu.addAction(QStringLiteral("✍️ 新建创作主会话"));
    QAction *aNewChoice = menu.addAction(QStringLiteral("🎭 新建角色对话 / 创建角色"));
    QAction *aWb = menu.addAction(QStringLiteral("📚 世界书与知识库实测"));
    menu.addSeparator();
    QAction *aDel = menu.addAction(QStringLiteral("🗑 删除项目"));
    connect(aNewSess, &QAction::triggered, this, [this, gid = group.id]() { startCreationSession(gid); });
    connect(aNewChoice, &QAction::triggered, this, [this, group]() { openNewInGroupDialog(group); });
    connect(aWb, &QAction::triggered, this, [this, group]() { openCreationGroupDialog(group); });
    connect(aDel, &QAction::triggered, this, [this, gid = group.id]() {
        if (QMessageBox::question(this, QStringLiteral("删除项目"), QStringLiteral("确定删除该项目及其全部世界书词条？")) == QMessageBox::Yes) {
            deleteCreationGroup(gid);
        }
    });
    menu.exec(anchor->mapToGlobal(anchor->rect().bottomRight()));
}

void NuwaMainWindow::showSessionMenu(const QString &sessionId, const QString &title, QWidget *anchor) {
    QMenu menu(this);
    QAction *actRename = menu.addAction(QStringLiteral("重命名"));
    QAction *actDel = menu.addAction(QStringLiteral("删除聊天"));
    connect(actRename, &QAction::triggered, this, [this, sessionId, title]() { renameSession(sessionId, title); });
    connect(actDel, &QAction::triggered, this, [this, sessionId]() { deleteSession(sessionId); });
    menu.exec(anchor->mapToGlobal(anchor->rect().bottomRight()));
}

void NuwaMainWindow::refreshHeaderAndRoleBar() {
    const auto &p = m_palette;
    const auto *sess = activeSession();
    const auto binding = m_studioState.activeBinding(m_activeSessionId);

    if (sess) {
        m_headerTitleLbl->setText(sess->title.isEmpty() ? QStringLiteral("新对话") : sess->title);
    } else if (binding.has_value() && binding->mode == SessionRoleMode::CharacterChat) {
        const auto c = m_studioState.characterById(binding->characterId);
        m_headerTitleLbl->setText(c.has_value() ? c->name : QStringLiteral("角色对话"));
    } else if (binding.has_value() && binding->mode == SessionRoleMode::CreationSession) {
        const auto g = m_studioState.groupById(binding->groupId);
        m_headerTitleLbl->setText(g.has_value() ? g->name : QStringLiteral("创作主会话"));
    } else {
        m_headerTitleLbl->setText(QStringLiteral("新对话"));
    }

    if (binding.has_value()) {
        m_headerModeBadge->setText(binding->mode == SessionRoleMode::CharacterChat
                                       ? QStringLiteral("🎭 角色扮演模式")
                                       : QStringLiteral("✍️ 创作主控 · 可调度角色接口"));
        m_headerModeBadge->setStyleSheet(
            QStringLiteral("background: %1; color: %2; font-size: 11.5px; font-weight: 700; padding: 3px 9px; border-radius: 10px;")
                .arg(p.brandSoft, p.brandText));
        m_headerModeBadge->setVisible(true);
    } else {
        m_headerModeBadge->setVisible(false);
    }

    clearLayout(m_roleBarLayout);
    if (!binding.has_value()) {
        m_roleBarWidget->setVisible(false);
        return;
    }

    const auto group = m_studioState.groupById(binding->groupId);
    const bool hasMsgs = sess && !sess->messages.isEmpty();

    if (binding->mode == SessionRoleMode::CharacterChat) {
        const auto charCard = m_studioState.characterById(binding->characterId);
        if (!charCard.has_value()) {
            m_roleBarWidget->setVisible(false);
            return;
        }
        m_roleBarWidget->setVisible(true);
        auto *pillC = new QPushButton(QStringLiteral("🎭 角色扮演 · %1  (记忆 %2)").arg(charCard->name).arg(charCard->memories.size()));
        pillC->setProperty("variant", QStringLiteral("pill"));
        connect(pillC, &QPushButton::clicked, this, [this, c = charCard.value()]() { openCharacterStudio(c); });
        m_roleBarLayout->addWidget(pillC);

        if (hasMsgs) {
            const bool isExt = m_studioState.extractingMemoryCharacterId == charCard->id;
            auto *pillEx = new QPushButton(isExt ? QStringLiteral("整理记忆中…") : QStringLiteral("✨ 提炼关键记忆"));
            pillEx->setProperty("variant", QStringLiteral("soft"));
            pillEx->setEnabled(!isExt);
            connect(pillEx, &QPushButton::clicked, this, [this, cid = charCard->id]() { extractCharacterMemories(cid); });
            m_roleBarLayout->addWidget(pillEx);
        }
        if (group.has_value()) {
            auto *pillG = new QPushButton(QStringLiteral("📖 ") + group->name);
            pillG->setProperty("variant", QStringLiteral("pill"));
            connect(pillG, &QPushButton::clicked, this, [this, g = group.value()]() { openCreationGroupDialog(g); });
            m_roleBarLayout->addWidget(pillG);
        }
        m_roleBarLayout->addStretch();
    } else {
        if (!group.has_value()) {
            m_roleBarWidget->setVisible(false);
            return;
        }
        m_roleBarWidget->setVisible(true);
        const int loreCnt = m_studioState.worldbookByGroupId.value(group->id).size();
        auto *pillWb = new QPushButton(QStringLiteral("📖 创作 · %1  (世界书 %2)").arg(group->name).arg(loreCnt));
        pillWb->setProperty("variant", QStringLiteral("soft"));
        connect(pillWb, &QPushButton::clicked, this, [this, g = group.value()]() { openCreationGroupDialog(g); });
        m_roleBarLayout->addWidget(pillWb);

        for (const auto &cid : group->characterIds) {
            const auto c = m_studioState.characterById(cid);
            if (!c.has_value()) continue;
            auto *pillM = new QPushButton(avatarPresetMeta(c->avatarPreset).emoji + QStringLiteral(" @") + c->name);
            pillM->setProperty("variant", QStringLiteral("pill"));
            connect(pillM, &QPushButton::clicked, this, [this, name = c->name]() { insertCharacterMention(name); });
            m_roleBarLayout->addWidget(pillM);
        }
        m_roleBarLayout->addStretch();
    }
}

void NuwaMainWindow::refreshTranscript(const HistoryHit &hit) {
    clearLayout(m_transcriptLayout);
    m_activeLiveWidget = nullptr;
    const auto *sess = activeSession();
    const auto binding = m_studioState.activeBinding(m_activeSessionId);

    if (!sess || sess->messages.isEmpty()) {
        m_transcriptLayout->addStretch(1);
        m_transcriptLayout->addWidget(buildWelcomeCard(binding));
        m_transcriptLayout->addStretch(1);
        return;
    }

    // The display window is independent of the complete model used for saving and replay.
    constexpr qsizetype pageSize = 64;
    qsizetype match = -1;
    if (!hit.messageId.isEmpty()) {
        // Recheck this one message, since the search and selection have separate snapshots.
        for (qsizetype i = 0; i < sess->messages.size(); ++i) {
            const auto &row = sess->messages.at(i);
            if (row.id != hit.messageId) continue;
            if (findMessageText(row.content, hit.query)) match = i;
            break;
        }
        if (match < 0) showToast(QStringLiteral("原匹配消息已变化，请重新搜索"));
        else m_transcriptOffset = (sess->messages.size() - match - 1) / pageSize * pageSize;
    }
    const auto end = sess->messages.size() - m_transcriptOffset;
    const auto begin = std::max<qsizetype>(0, end - pageSize);
    const auto pageButton = [this](const QString &name, const QString &title, qsizetype offset) {
        auto *button = new QPushButton(title);
        button->setObjectName(name);
        button->setProperty("variant", QStringLiteral("ghost"));
        connect(button, &QPushButton::clicked, this, [this, offset] {
            m_transcriptOffset = offset;
            refreshTranscript();
        });
        m_transcriptLayout->addWidget(button);
    };
    if (begin > 0) pageButton(QStringLiteral("transcriptOlder"), QStringLiteral("查看更早的消息"),
                              m_transcriptOffset + pageSize);
    for (auto i = begin; i < end; ++i) {
        const auto &msg = sess->messages.at(i);
        if (i == match) {
            auto *marker = new TranscriptSearchMarker(m_chatScroll);
            m_transcriptLayout->addWidget(marker);
            connect(marker, &QPushButton::clicked, this, [this, hit, i] {
                const auto *current = activeSession();
                if (!current || i >= current->messages.size() || current->messages.at(i).id != hit.messageId) return;
                showMessageText(this, current->messages.at(i).content, hit.query);
            });
        }
        if (msg.role == QLatin1String("user")) {
            m_transcriptLayout->addWidget(buildUserBubble(msg));
        } else {
            const auto invocations = m_studioState.invocationsByMessageId.value(msg.id);
            auto *w = new AssistantMessageWidget(
                msg,
                invocations,
                m_palette,
                m_studioState.extractingMemoryCharacterId,
                [this](const CharacterInvocationRecord &rec) {
                    const QString t = QStringLiteral("【情境】%1\n【%2回应】%3").arg(rec.promptToCharacter, rec.characterName, rec.characterReply);
                    extractCharacterMemories(rec.characterId, t);
                },
                [this](const QString &txt) {
                    QGuiApplication::clipboard()->setText(txt);
                    showToast(QStringLiteral("已复制到剪贴板"));
                });
            if (msg.id == m_activeLiveMsgId) {
                m_activeLiveWidget = w;
            }
            m_transcriptLayout->addWidget(w);
        }
    }
    if (m_transcriptOffset > 0) pageButton(QStringLiteral("transcriptNewer"), QStringLiteral("查看更新的消息"),
                                           m_transcriptOffset - pageSize);
    m_transcriptLayout->addStretch(1);
    if (match < 0) QTimer::singleShot(20, this, &NuwaMainWindow::scrollToBottom);
}

QWidget *NuwaMainWindow::buildWelcomeCard(const std::optional<SessionCreationBinding> &binding) {
    const auto &p = m_palette;
    auto *wrap = makeStyledBox(
        QStringLiteral("welcomeHeroCard"),
        QStringLiteral("background: %1; border: 1px solid %2; border-radius: 22px;").arg(p.cardSubtle, p.controlBorder));
    wrap->setMaximumWidth(560);
    auto *wl = new QVBoxLayout(wrap);
    wl->setContentsMargins(24, 24, 24, 24);
    wl->setSpacing(11);
    wl->setAlignment(Qt::AlignCenter);

    if (!binding.has_value()) {
        auto *t1 = new QLabel(QStringLiteral("✨ Nuwa · 角色与创作空间 Qt C++ 验证端"));
        t1->setAlignment(Qt::AlignCenter);
        t1->setStyleSheet(QStringLiteral("font-size: 20px; font-weight: 800; color: %1;").arg(p.labelPrimary));
        auto *t2 = new QLabel(QStringLiteral("左侧可直接一键载入《长安夜雨 · 诡案录》示例企划，验证本地 SQLite FTS4 知识库、角色视角信息迷雾与两段式导演角色接口调度。"));
        t2->setWordWrap(true);
        t2->setAlignment(Qt::AlignCenter);
        t2->setStyleSheet(QStringLiteral("font-size: 13px; color: %1;").arg(p.labelSecondary));
        wl->addWidget(t1);
        wl->addWidget(t2);
        if (m_studioState.creationGroups.isEmpty()) {
            auto *btnSeed = new QPushButton(QStringLiteral("✨ 一键载入《长安夜雨 · 诡案录》示例企划"));
            btnSeed->setProperty("variant", QStringLiteral("primary"));
            connect(btnSeed, &QPushButton::clicked, this, &NuwaMainWindow::seedDemoProject);
            wl->addWidget(btnSeed, 0, Qt::AlignCenter);
        } else {
            const auto g = m_studioState.creationGroups.first();
            auto *btnGo = new QPushButton(QStringLiteral("✍️ 立即开启「%1」创作主会话").arg(g.name));
            btnGo->setProperty("variant", QStringLiteral("primary"));
            connect(btnGo, &QPushButton::clicked, this, [this, gid = g.id]() { startCreationSession(gid); });
            wl->addWidget(btnGo, 0, Qt::AlignCenter);
        }
    } else if (binding->mode == SessionRoleMode::CharacterChat) {
        const auto c = m_studioState.characterById(binding->characterId);
        if (c.has_value()) {
            wl->addWidget(new CharacterAvatarWidget(c->name, c->avatarPreset, c->avatarUri, 64), 0, Qt::AlignCenter);
            auto *nl = new QLabel(c->name);
            nl->setStyleSheet(QStringLiteral("font-size: 20px; font-weight: 800; color: %1;").arg(p.labelPrimary));
            wl->addWidget(nl, 0, Qt::AlignCenter);
            auto *pers = new QLabel(c->personality);
            pers->setWordWrap(true);
            pers->setAlignment(Qt::AlignCenter);
            pers->setStyleSheet(QStringLiteral("font-size: 13px; color: %1;").arg(p.labelSecondary));
            wl->addWidget(pers);
            auto *pill = new QPushButton(QStringLiteral("已载入关键记忆 %1 条 · 查看角色卡").arg(c->memories.size()));
            pill->setProperty("variant", QStringLiteral("soft"));
            connect(pill, &QPushButton::clicked, this, [this, card = c.value()]() { openCharacterStudio(card); });
            wl->addWidget(pill, 0, Qt::AlignCenter);

            const QString sample = QStringLiteral("（推门走进屋内，目光落在你身上）这么晚了还没歇息，在想什么？");
            auto *chip = new QPushButton(sample);
            chip->setProperty("variant", QStringLiteral("pill"));
            connect(chip, &QPushButton::clicked, this, [this, sample]() {
                m_inComposer->setPlainText(sample);
                m_inComposer->setFocus();
            });
            wl->addWidget(chip);
        }
    } else {
        const auto g = m_studioState.groupById(binding->groupId);
        if (g.has_value()) {
            QList<CharacterCard> cast;
            for (const auto &cid : g->characterIds) {
                if (auto c = m_studioState.characterById(cid)) cast.append(c.value());
            }
            const int loreCnt = m_studioState.worldbookByGroupId.value(g->id).size();
            auto *ic = new QLabel(QStringLiteral("✨"));
            ic->setStyleSheet(QStringLiteral("font-size: 30px;"));
            wl->addWidget(ic, 0, Qt::AlignCenter);
            auto *gn = new QLabel(g->name);
            gn->setStyleSheet(QStringLiteral("font-size: 19px; font-weight: 800; color: %1;").arg(p.labelPrimary));
            wl->addWidget(gn, 0, Qt::AlignCenter);
            if (!g->description.isEmpty()) {
                auto *gd = new QLabel(g->description);
                gd->setWordWrap(true);
                gd->setAlignment(Qt::AlignCenter);
                gd->setStyleSheet(QStringLiteral("font-size: 12.5px; color: %1;").arg(p.labelSecondary));
                wl->addWidget(gd);
            }
            auto *pill = new QPushButton(QStringLiteral("世界书 %1 条 · 可调度角色接口 %2 位（点击配置世界书 / 实测沙箱）").arg(loreCnt).arg(cast.size()));
            pill->setProperty("variant", QStringLiteral("soft"));
            connect(pill, &QPushButton::clicked, this, [this, grp = g.value()]() { openCreationGroupDialog(grp); });
            wl->addWidget(pill, 0, Qt::AlignCenter);

            if (cast.size() >= 2) {
                const QString c1 = cast[0].name;
                const QString c2 = cast[1].name;
                const QString sample = QStringLiteral("夜雨入鬼市，写一段 @%1 带着残玉登门试探 @%2 昨夜黑衣人求药之事的对手戏，先调用两人角色接口获取真实反应。").arg(c1, c2);
                auto *chip = new QPushButton(QStringLiteral("🎬 一键实测多角色接口调度：@%1 试探 @%2").arg(c1, c2));
                chip->setProperty("variant", QStringLiteral("pill"));
                chip->setStyleSheet(
                    QStringLiteral("background: %1; border: 1px solid %2; border-radius: 12px; padding: 9px 14px; font-size: 12.5px; font-weight: 600; color: %3;")
                        .arg(p.cardBg, p.brandBorder, p.labelPrimary));
                connect(chip, &QPushButton::clicked, this, [this, sample]() {
                    m_inComposer->setPlainText(sample);
                    m_inComposer->setFocus();
                });
                wl->addWidget(chip);
            } else if (cast.size() == 1) {
                const QString c1 = cast[0].name;
                const QString sample = QStringLiteral("推进一段危机降临的剧情，调用 @%1 的角色对话接口看看TA在只知晓局部线索时的第一反应。").arg(c1);
                auto *chip = new QPushButton(QStringLiteral("🎬 一键实测调用 @%1 角色对话接口").arg(c1));
                chip->setProperty("variant", QStringLiteral("pill"));
                connect(chip, &QPushButton::clicked, this, [this, sample]() {
                    m_inComposer->setPlainText(sample);
                    m_inComposer->setFocus();
                });
                wl->addWidget(chip);
            }
        }
    }

    auto *holder = new QWidget();
    auto *hl = new QHBoxLayout(holder);
    hl->addStretch();
    hl->addWidget(wrap);
    hl->addStretch();
    return holder;
}

QWidget *NuwaMainWindow::buildUserBubble(const ChatMessage &msg) {
    auto *row = new QWidget();
    auto *rl = new QHBoxLayout(row);
    rl->setContentsMargins(0, 8, 0, 6);
    rl->addStretch(1);

    auto *bubble = makeStyledBox(
        QStringLiteral("userMsgBubble"),
        QStringLiteral("background: %1; border-radius: 18px; border: none;").arg(m_palette.bubbleFill));
    bubble->setMaximumWidth(580);
    auto *bl = new QVBoxLayout(bubble);
    bl->setContentsMargins(15, 10, 15, 10);
    auto *lbl = new MessageTextLabel();
    lbl->setMessage(msg.content);
    lbl->setStyleSheet(QStringLiteral("font-size: 14.5px; color: %1;").arg(m_palette.labelPrimary));
    bl->addWidget(lbl);
    rl->addWidget(bubble);
    return row;
}

void NuwaMainWindow::scrollToBottom() {
    auto *sb = m_chatScroll->verticalScrollBar();
    sb->setValue(sb->maximum());
}

void NuwaMainWindow::syncSendButton() {
    const bool busy = m_activeTurn && m_activeTurn->isRunning();
    m_btnSend->setText(busy ? QStringLiteral("■ 停止") : QStringLiteral("↑ 发送"));
    m_btnSend->setProperty("variant", busy ? QStringLiteral("danger") : QStringLiteral("primary"));
    m_btnSend->style()->unpolish(m_btnSend);
    m_btnSend->style()->polish(m_btnSend);
}

// ============================================================================
// Actions & Dialog Openers
// ============================================================================

void NuwaMainWindow::seedDemoProject() {
    const auto grp = m_knowledgeDb.seedDemoProject();
    if (!confirmWrite(!grp.id.isEmpty())) return;
    loadStudioState();
    m_expandedGroupIds.insert(grp.id);
    refreshAllUi();
    showToast(QStringLiteral("已载入示例创作分组%1（2 位角色 + 4 条分级世界书）").arg(grp.name));
}

void NuwaMainWindow::startNormalNewChat() {
    stopActiveTurn();
    if (!retryPendingSessionWrites()) return;
    m_activeSessionId.clear();
    refreshStorageHint();
    m_studioState.pendingNewSessionBinding.reset();
    refreshAllUi();
    m_inComposer->setFocus();
}

void NuwaMainWindow::startCharacterSession(const QString &characterId, const QString &groupId) {
    const auto c = m_studioState.characterById(characterId);
    if (!c.has_value()) return;
    stopActiveTurn();
    if (!retryPendingSessionWrites()) return;
    m_activeSessionId.clear();
    refreshStorageHint();
    SessionCreationBinding b;
    b.sessionId = QStringLiteral("__new__");
    b.mode = SessionRoleMode::CharacterChat;
    b.groupId = groupId;
    b.characterId = characterId;
    m_studioState.pendingNewSessionBinding = b;
    refreshAllUi();
    showToast(QStringLiteral("已进入角色「%1」对话模式").arg(c->name));
    m_inComposer->setFocus();
}

void NuwaMainWindow::startCreationSession(const QString &groupId) {
    const auto g = m_studioState.groupById(groupId);
    if (!g.has_value()) return;
    stopActiveTurn();
    if (!retryPendingSessionWrites()) return;
    m_activeSessionId.clear();
    refreshStorageHint();
    SessionCreationBinding b;
    b.sessionId = QStringLiteral("__new__");
    b.mode = SessionRoleMode::CreationSession;
    b.groupId = groupId;
    m_studioState.pendingNewSessionBinding = b;
    refreshAllUi();
    showToast(QStringLiteral("已新建「%1」创作主会话（支持调用角色接口）").arg(g->name));
    m_inComposer->setFocus();
}

void NuwaMainWindow::selectSession(const QString &sessionId, const HistoryHit &hit) {
    if (sessionId == m_activeSessionId && !m_chatDb.sessionWriteConflict()) {
        if (!hit.messageId.isEmpty()) refreshTranscript(hit);
        return;
    }
    stopActiveTurn();
    if (!retryPendingSessionWrites()) return;
    if (!loadChatHistory(sessionId)) {
        refreshStorageHint();
        showToast(QStringLiteral("无法打开这段聊天，当前内容已保留"));
        return;
    }
    refreshStorageHint();
    m_activeSessionId = sessionId;
    m_studioState.pendingNewSessionBinding.reset();
    m_studioState.invocationsByMessageId = m_knowledgeDb.loadCharacterCallsForSession(sessionId);
    refreshAllUi(hit);
}

void NuwaMainWindow::toggleTheme() {
    const bool nextDarkMode = !m_settings.darkMode;
    AppSettings applied;
    if (!confirmWrite(m_chatDb.updateSettings(
            [nextDarkMode](AppSettings &latest) { latest.darkMode = nextDarkMode; }, &applied))) {
        refreshStorageHint();
        return;
    }
    applyLoadedSettings(applied, true);
}

void NuwaMainWindow::openCharacterStudio(
    const std::optional<CharacterCard> &initialChar, bool createNew, const QString &attachGroupId) {
    const auto *sess = activeSession();
    auto *dlg = new CharacterStudioDialog(
        m_palette,
        [this]() -> const CreationStudioState & { return m_studioState; },
        m_chatDb.avatarsDir(),
        initialChar,
        createNew,
        attachGroupId,
        sess && !sess->messages.isEmpty(),
        [this](const CharacterCard &c, const QString &gid) { return saveCharacterCard(c, gid); },
        [this](const QString &cid) { return deleteCharacterCard(cid); },
        [this](const CharacterMemoryEntry &m) { return saveCharacterMemory(m); },
        [this](const QString &mid) { return deleteCharacterMemory(mid); },
        [this](const QString &cid) { extractCharacterMemories(cid); },
        [this](const QString &cid) { startCharacterSession(cid, {}); },
        this);
    m_openStudioDialog = dlg;
    dlg->exec();
    dlg->deleteLater();
}

void NuwaMainWindow::openCreationGroupDialog(const std::optional<CreationGroup> &group) {
    auto *dlg = new CreationGroupWorldbookDialog(
        m_palette,
        [this]() -> const CreationStudioState & { return m_studioState; },
        group,
        [this](const CreationGroup &g) { return saveCreationGroup(g); },
        [this](const QString &gid) { return deleteCreationGroup(gid); },
        [this](const WorldbookEntry &e) { return saveWorldbookEntry(e); },
        [this](const QString &eid) { return deleteWorldbookEntry(eid); },
        [this](const QString &gid) { openCharacterStudio(std::nullopt, true, gid); },
        [this](const QString &gid) { startCreationSession(gid); },
        [this](const QString &gid, const QString &q, const QString &cid) { return previewLocalKnowledge(gid, q, cid); },
        this);
    m_openWorldbookDialog = dlg;
    dlg->exec();
    dlg->deleteLater();
}

void NuwaMainWindow::openNewInGroupDialog(const CreationGroup &group) {
    QList<CharacterCard> inGroup;
    for (const auto &cid : group.characterIds) {
        if (auto c = m_studioState.characterById(cid)) inGroup.append(c.value());
    }
    NewInCreationGroupDialog dlg(
        m_palette,
        group,
        inGroup,
        m_studioState.characters,
        [this](const QString &gid) { startCreationSession(gid); },
        [this](const QString &cid, const QString &gid) { startCharacterSession(cid, gid); },
        [this](const QString &gid) { openCharacterStudio(std::nullopt, true, gid); },
        this);
    dlg.exec();
}

void NuwaMainWindow::openSettingsDialog() {
    if (m_chatDb.settingsReadFailed()) {
        showToast(QStringLiteral("设置读取失败，已保护原文件。请先重试读取"));
        return;
    }
    const AppSettings latest = m_chatDb.loadSettings();
    if (m_chatDb.settingsReadFailed()) {
        refreshStorageHint();
        showToast(QStringLiteral("设置读取失败，已保护原文件。请先重试读取"));
        return;
    }
    applyLoadedSettings(latest);
    const AppSettings base = m_settings;
    SettingsDialog dlg(
        m_palette,
        base,
        [this, base](const AppSettings &updated) {
            const bool channelEdited = updated.authMode != base.authMode
                || updated.apiProtocol != base.apiProtocol
                || updated.baseUrl != base.baseUrl
                || updated.apiModel != base.apiModel
                || updated.apiKey != base.apiKey
                || updated.rankAiApiKey != base.rankAiApiKey;
            AppSettings applied;
            if (!confirmWrite(m_chatDb.updateSettings(
                    [&](AppSettings &persisted) {
                        if (channelEdited) {
                            persisted.authMode = updated.authMode;
                            persisted.apiProtocol = updated.apiProtocol;
                            persisted.baseUrl = updated.baseUrl;
                            persisted.apiModel = updated.apiModel;
                            persisted.apiKey = updated.apiKey;
                            persisted.rankAiApiKey = updated.rankAiApiKey;
                            persisted.forgetInactiveCredential();
                        }
                        if (updated.systemPrompt != base.systemPrompt) persisted.systemPrompt = updated.systemPrompt;
                        if (updated.thinkingEnabled != base.thinkingEnabled) persisted.thinkingEnabled = updated.thinkingEnabled;
                        if (updated.darkMode != base.darkMode) persisted.darkMode = updated.darkMode;
                    },
                    &applied))) {
                refreshStorageHint();
                return false;
            }
            applyLoadedSettings(applied, true);
            showToast(QStringLiteral("设置已保存"));
            return true;
        },
        this);
    dlg.exec();
}

KnowledgeRetrievalResult NuwaMainWindow::previewLocalKnowledge(
    const QString &groupId, const QString &query, const QString &charId) {
    const auto entries = m_studioState.worldbookByGroupId.value(groupId);
    const auto character = m_studioState.characterById(charId);
    return m_knowledgeDb.retrieveKnowledge(query, {}, entries, character);
}

void NuwaMainWindow::expandFirstAssistantInvocation() {
    for (int i = 0; i < m_transcriptLayout->count(); ++i) {
        if (auto *aw = qobject_cast<AssistantMessageWidget *>(m_transcriptLayout->itemAt(i)->widget())) {
            aw->expandFirstInvocationForPreview();
            break;
        }
    }
}

bool NuwaMainWindow::saveCharacterCard(const CharacterCard &card, const QString &attachGroupId) {
    if (!confirmWrite(m_knowledgeDb.upsertCharacter(card, attachGroupId))) return false;
    if (m_studioState.extractingMemoryCharacterId == card.id) cancelMemoryExtraction();
    loadStudioState();
    refreshAllUi();
    if (m_openWorldbookDialog) m_openWorldbookDialog->refreshExternal();
    showToast(QStringLiteral("角色卡「%1」已保存").arg(card.name));
    return true;
}

bool NuwaMainWindow::deleteCharacterCard(const QString &characterId) {
    const auto existing = m_studioState.characterById(characterId);
    if (!confirmWrite(m_knowledgeDb.deleteCharacter(characterId))) return false;
    if (m_studioState.extractingMemoryCharacterId == characterId) cancelMemoryExtraction();
    loadStudioState();
    if (existing.has_value() && !existing->avatarUri.trimmed().isEmpty()) {
        const QString cleanAvatarsDir = QDir::cleanPath(QDir(m_chatDb.avatarsDir()).absolutePath());
        const QString cleanTargetParent = QDir::cleanPath(QFileInfo(existing->avatarUri).absolutePath());
        const bool stillReferenced = std::any_of(
            m_studioState.characters.cbegin(), m_studioState.characters.cend(),
            [&](const CharacterCard &c) { return c.avatarUri == existing->avatarUri; });
        if (cleanTargetParent == cleanAvatarsDir && !stillReferenced) {
            QFile::remove(existing->avatarUri);
        }
    }
    refreshAllUi();
    showToast(QStringLiteral("已删除角色卡"));
    return true;
}

bool NuwaMainWindow::saveCharacterMemory(const CharacterMemoryEntry &mem) {
    if (!confirmWrite(m_knowledgeDb.upsertCharacterMemory(mem))) return false;
    if (m_studioState.extractingMemoryCharacterId == mem.characterId) cancelMemoryExtraction();
    loadStudioState();
    refreshHeaderAndRoleBar();
    return true;
}

bool NuwaMainWindow::deleteCharacterMemory(const QString &memId) {
    if (!confirmWrite(m_knowledgeDb.deleteCharacterMemory(memId))) return false;
    if (m_memController && m_memController->includesMemory(memId)) cancelMemoryExtraction();
    loadStudioState();
    refreshHeaderAndRoleBar();
    return true;
}

bool NuwaMainWindow::saveCreationGroup(const CreationGroup &group) {
    if (!confirmWrite(m_knowledgeDb.upsertCreationGroup(group))) return false;
    loadStudioState();
    m_expandedGroupIds.insert(group.id);
    refreshAllUi();
    showToast(QStringLiteral("创作分组「%1」已保存").arg(group.name));
    return true;
}

bool NuwaMainWindow::deleteCreationGroup(const QString &groupId) {
    const bool bound = !m_activeSessionId.isEmpty()
        && m_studioState.bindingsBySessionId.value(m_activeSessionId).groupId == groupId;
    if (bound) {
        stopActiveTurn();
        if (!retryPendingSessionWrites()) return false;
    }
    if (!confirmWrite(m_knowledgeDb.deleteCreationGroup(groupId))) return false;
    if (bound && !loadChatHistory(m_activeSessionId)) refreshStorageHint();
    m_studioState.bindingsBySessionId.removeIf([&](const auto &it) { return it.value().groupId == groupId; });
    m_historyCursors.clear();
    loadStudioState();
    if (m_studioState.pendingNewSessionBinding.has_value()
        && m_studioState.pendingNewSessionBinding->groupId == groupId) {
        m_studioState.pendingNewSessionBinding.reset();
    }
    refreshAllUi();
    showToast(QStringLiteral("已删除创作分组"));
    return true;
}

bool NuwaMainWindow::saveWorldbookEntry(const WorldbookEntry &entry) {
    if (!confirmWrite(m_knowledgeDb.upsertWorldbookEntry(entry))) return false;
    loadStudioState();
    refreshSidebar();
    refreshHeaderAndRoleBar();
    showToast(QStringLiteral("世界书词条「%1」已保存").arg(entry.title));
    return true;
}

bool NuwaMainWindow::deleteWorldbookEntry(const QString &entryId) {
    if (!confirmWrite(m_knowledgeDb.deleteWorldbookEntry(entryId))) return false;
    loadStudioState();
    refreshSidebar();
    refreshHeaderAndRoleBar();
    return true;
}

void NuwaMainWindow::insertCharacterMention(const QString &characterName) {
    const QString cur = m_inComposer->toPlainText();
    if (cur.contains(QStringLiteral("@") + characterName)) {
        m_inComposer->setFocus();
        return;
    }
    const QString sep = (cur.isEmpty() || cur.endsWith(QLatin1Char(' ')) || cur.endsWith(QLatin1Char('\n')))
        ? QString()
        : QStringLiteral(" ");
    m_inComposer->setPlainText(cur + sep + QStringLiteral("@") + characterName + QLatin1Char(' '));
    m_inComposer->setFocus();
}

void NuwaMainWindow::renameSession(const QString &sessionId, QString title) {
    while (true) {
        bool ok = false;
        title = QInputDialog::getText(
            this, QStringLiteral("重命名对话"), QStringLiteral("新的对话标题："), QLineEdit::Normal, title, &ok).trimmed();
        if (!ok || title.isEmpty()) return;
        auto *resident = sessionId == m_activeSessionId ? activeSession() : nullptr;
        if (m_chatDb.renameSession(sessionId, title, resident)) break;
        if (m_chatDb.sessionWriteConflict()) {
            refreshStorageHint();
            refreshSidebar();
            showToast(QStringLiteral("原对话已更改或删除，标题未保存"));
            return;
        }
        QMessageBox::warning(this, QStringLiteral("保存失败"), QStringLiteral("标题未保存，请检查本地存储后重试"));
    }
    m_historyCursors.clear();
    refreshSidebar();
    refreshHeaderAndRoleBar();
}

void NuwaMainWindow::deleteSession(const QString &sessionId) {
    if (QMessageBox::question(this, QStringLiteral("删除对话"), QStringLiteral("确定删除该会话记录？")) != QMessageBox::Yes) {
        return;
    }
    if (m_activeSessionId == sessionId) stopActiveTurn();
    auto *resident = sessionId == m_activeSessionId ? activeSession() : nullptr;
    if (!m_chatDb.deleteSession(sessionId, true, resident)) {
        refreshStorageHint();
        refreshSidebar();
        showToast(m_chatDb.sessionWriteConflict() ? QStringLiteral("原对话已更改，请重新读取后再删除")
                                                  : QStringLiteral("未能删除对话，请检查本地存储后重试"));
        return;
    }
    if (m_memController && m_memController->sourceSessionId() == sessionId) cancelMemoryExtraction();
    if (m_activeSessionId == sessionId) m_activeSessionId.clear();
    m_sessions.removeIf([&](const ChatSession &s) { return s.id == sessionId; });
    if (m_pendingSessionWrites.remove(sessionId)) refreshStorageHint();
    m_studioState.bindingsBySessionId.remove(sessionId);
    m_historyCursors.clear();
    refreshAllUi();
}

void NuwaMainWindow::cancelMemoryExtraction() {
    if (!m_memController) return;
    m_memController->cancel();
    m_memController->deleteLater();
    m_memController = nullptr;
    m_studioState.extractingMemoryCharacterId.clear();
}

void NuwaMainWindow::extractCharacterMemories(const QString &characterId, const QString &transcriptOverride) {
    if (m_chatDb.settingsReadFailed() || m_knowledgeDb.characterReadFailed()) {
        showToast(QStringLiteral("本地数据读取失败，请先重试读取"));
        return;
    }
    const auto card = m_studioState.characterById(characterId);
    if (!card.has_value() || !m_studioState.extractingMemoryCharacterId.isEmpty()) return;
    const QString issue = m_settings.requestIssue();
    if (!issue.isEmpty()) {
        showToast(issue);
        return;
    }

    const auto *sess = activeSession();
    QString transcript = transcriptOverride.trimmed();
    if (transcript.isEmpty()) {
        if (!sess || sess->messages.isEmpty()) {
            showToast(QStringLiteral("当前对话暂无可提炼的互动内容"));
            return;
        }
        QStringList parts;
        const auto history = replayableHistory(sess->messages);
        if (history.isEmpty()) {
            showToast(QStringLiteral("当前对话暂无已完成的问答"));
            return;
        }
        const int start = std::max<int>(0, history.size() - 16);
        for (int i = start; i < history.size(); ++i) {
            const auto &m = history[i];
            if (m.content.trimmed().isEmpty()) continue;
            parts.append((m.role == QLatin1String("user") ? QStringLiteral("【用户/对手戏】\n") : QStringLiteral("【回复/剧情】\n"))
                         + m.content.trimmed());
        }
        transcript = parts.join(QStringLiteral("\n\n"));
    }

    const QString sourceId = sess ? sess->id : QString();
    const AppSettings channel = m_settings;
    QMessageBox confirm(QMessageBox::Question, QStringLiteral("确认提炼角色记忆"),
                        QStringLiteral("将把本次互动片段、角色设定摘要及已有记忆发送给 %1。"
                                       "本次提炼使用所选个人 API Key，可能产生额外费用。是否继续？")
                            .arg(QUrl(channel.effectiveBaseUrl()).host()),
                        QMessageBox::Yes | QMessageBox::No, this);
    confirm.setTextFormat(Qt::PlainText);
    confirm.setDefaultButton(QMessageBox::No);
    confirm.setObjectName(QStringLiteral("confirmMemoryExtraction"));
    if (confirm.exec() != QMessageBox::Yes) return;
    if (!m_settings.sameChannel(channel) || m_memController || m_activeSessionId != sourceId) {
        showToast(QStringLiteral("通道或会话已变更，请重新确认提炼"));
        return;
    }

    m_studioState.extractingMemoryCharacterId = characterId;
    refreshHeaderAndRoleBar();
    if (m_openStudioDialog) m_openStudioDialog->refreshExternal();

    auto *ctrl = new MemoryExtractController(
        m_nam, &m_knowledgeDb, channel, card.value(), transcript, sourceId, this);
    connect(ctrl, &MemoryExtractController::finishedExtract, this,
            [this, ctrl](const QString &cid, const QList<CharacterMemoryEntry> &extracted, const QString &err) {
                if (m_memController != ctrl) return;
                m_memController = nullptr;
                const auto c = m_studioState.characterById(cid);
                const QString cname = c.has_value() ? c->name : QStringLiteral("角色");
                m_studioState.extractingMemoryCharacterId.clear();
                loadStudioState();
                refreshHeaderAndRoleBar();
                refreshTranscript();
                if (m_openStudioDialog) m_openStudioDialog->refreshExternal();
                if (!err.isEmpty()) showToast(QStringLiteral("记忆提炼失败：") + err);
                else if (!extracted.isEmpty()) showToast(QStringLiteral("已为「%1」整理并新增 %2 条关键记忆").arg(cname).arg(extracted.size()));
                else showToast(QStringLiteral("未发现需要新增的不重复关键记忆"));
                ctrl->deleteLater();
            });
    m_memController = ctrl;
    ctrl->start();
}

void NuwaMainWindow::stopActiveTurn() {
    if (m_activeTurn && m_activeTurn->isRunning()) {
        m_activeTurn->cancel();
    }
}

void NuwaMainWindow::sendMessage() {
    if (m_activeTurn && m_activeTurn->isRunning()) return;
    const QString text = m_inComposer->toPlainText().trimmed();
    if (text.isEmpty()) return;
    if (m_chatDb.settingsReadFailed() || m_chatDb.historyReadFailed() || m_knowledgeDb.characterReadFailed()) {
        refreshStorageHint();
        showToast(QStringLiteral("本地数据读取失败，消息尚未发送。请先重试读取"));
        return;
    }
    const QString issue = m_settings.requestIssue();
    if (!issue.isEmpty()) {
        showToast(issue);
        return;
    }
    if (!retryPendingSessionWrites()) return;

    ChatSession *sess = activeSession();
    ChatSession next = sess ? *sess : ChatSession{};
    std::optional<SessionCreationBinding> newBinding;
    if (!sess) {
        QString title = text;
        title.replace(QLatin1Char('\n'), QLatin1Char(' '));
        next.title = title.trimmed().left(24);
        if (!next.title.isEmpty() && next.title.back().isHighSurrogate()) next.title.chop(1);
        if (next.title.isEmpty()) next.title = QStringLiteral("新对话");
        newBinding = m_studioState.pendingNewSessionBinding;
        if (newBinding) newBinding->sessionId = next.id;
    }

    const QList<ChatMessage> historySnapshot = next.messages;
    ChatMessage userMsg;
    userMsg.role = QStringLiteral("user");
    userMsg.content = text;
    userMsg.status = QStringLiteral("done");

    ChatMessage asstMsg;
    asstMsg.role = QStringLiteral("assistant");
    asstMsg.status = QStringLiteral("streaming");

    next.messages.append(userMsg);
    next.messages.append(asstMsg);
    next.updatedAt = nowMs();
    if (!m_chatDb.saveSession(next, newBinding, {}, ChatDatabase::WriteScope::ChangedSuffix)) {
        refreshStorageHint();
        if (m_chatDb.sessionWriteConflict()) refreshSidebar();
        showToast(m_chatDb.sessionWriteConflict() ? QStringLiteral("对话已更改或删除。草稿已保留，消息未发送")
                                                  : QStringLiteral("消息未保存，尚未发送。请检查本地存储后重试"));
        return;
    }
    if (m_memController && m_memController->sourceSessionId() == next.id) cancelMemoryExtraction();

    m_inComposer->clear();
    if (sess) {
        *sess = next;
    } else {
        m_sessions = {next};
        m_studioState.bindingsBySessionId.clear();
        m_studioState.invocationsByMessageId.clear();
        m_activeSessionId = next.id;
        sess = &m_sessions.first();
        if (newBinding) {
            m_studioState.bindingsBySessionId.insert(sess->id, *newBinding);
            m_studioState.pendingNewSessionBinding.reset();
            if (!newBinding->groupId.isEmpty()) m_expandedGroupIds.insert(newBinding->groupId);
        }
    }

    m_historyCursors.clear();
    m_transcriptOffset = 0;
    m_activeLiveMsgId = asstMsg.id;
    refreshAllUi();

    const auto binding = m_studioState.activeBinding(sess->id);
    const auto group = binding.has_value() ? m_studioState.groupById(binding->groupId) : std::nullopt;
    const auto character = binding.has_value() ? m_studioState.characterById(binding->characterId) : std::nullopt;
    QList<CharacterCard> cast;
    if (group.has_value()) {
        for (const auto &cid : group->characterIds) {
            if (auto c = m_studioState.characterById(cid)) cast.append(c.value());
        }
    }
    const auto groupLore = group.has_value() ? m_studioState.worldbookByGroupId.value(group->id) : QList<WorldbookEntry>{};

    auto *turn = new ChatTurnController(
        m_nam, &m_knowledgeDb, m_settings, sess->id, asstMsg.id, historySnapshot, text,
        binding, group, character, cast, groupLore, this);
    // Only the last placeholder belongs to this turn. A detached or late signal
    // cannot modify a different selection, even if an imported ID was reused.
    const auto currentReply = [this, turn, id = sess->id](const QString &msgId) -> ChatMessage * {
        auto *s = activeSession();
        if (turn != m_activeTurn || !s || s->id != id || s->messages.isEmpty()
            || s->messages.constLast().id != msgId) return nullptr;
        return &s->messages.last();
    };
    connect(turn, &ChatTurnController::liveUpdated, this,
            [this, currentReply](const QString &msgId, const QString &content, const QString &reasoning, bool hasSec, double sec) {
                auto *m = currentReply(msgId);
                if (!m) return;
                m->content = content;
                m->reasoning = reasoning;
                if (hasSec) m->thinkingSeconds = sec;
                if (m_activeLiveWidget && m_activeLiveMsgId == msgId) {
                    m_activeLiveWidget->updateContent(
                        *m, m_studioState.invocationsByMessageId.value(msgId), m_studioState.extractingMemoryCharacterId);
                    QTimer::singleShot(0, this, &NuwaMainWindow::scrollToBottom);
                }
            });
    connect(turn, &ChatTurnController::invocationsUpdated, this,
            [this, currentReply](const QString &msgId, const QList<CharacterInvocationRecord> &records) {
                auto *m = currentReply(msgId);
                if (!m) return;
                m_studioState.invocationsByMessageId.insert(msgId, records);
                if (m_activeLiveWidget && m_activeLiveMsgId == msgId) {
                    m_activeLiveWidget->updateContent(*m, records, m_studioState.extractingMemoryCharacterId);
                    QTimer::singleShot(0, this, &NuwaMainWindow::scrollToBottom);
                }
            });
    connect(turn, &ChatTurnController::finishedTurn, this,
            [this, turn, currentReply](const QString &msgId, const QString &content, const QString &reasoning,
                         bool hasSec, double sec, const QString &status, const QString &err) {
                turn->deleteLater();
                if (turn != m_activeTurn) return;
                if (auto *m = currentReply(msgId)) {
                    m->content = content;
                    if (!reasoning.isEmpty()) m->reasoning = reasoning;
                    if (hasSec) m->thinkingSeconds = sec;
                    m->status = status;
                    m->errorMessage = err;
                    activeSession()->updatedAt = nowMs();
                    m_pendingSessionWrites.insert(m_activeSessionId, m_studioState.invocationsByMessageId.value(msgId));
                    retryPendingSessionWrites();
                }
                m_activeTurn = nullptr;
                m_activeLiveMsgId.clear();
                m_activeLiveWidget = nullptr;
                refreshAllUi();
                if (m_pendingSessionWrites.isEmpty() && !err.isEmpty())
                    showToast(QStringLiteral("请求失败：") + err.left(60));
            });
    m_activeTurn = turn;
    turn->start();
    syncSendButton();
}

} // namespace Nuwa
