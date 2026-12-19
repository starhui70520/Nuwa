/**
 * @file MessageText.cpp
 * @brief 超长消息代理对安全切分、零整包重分配全文检索、分段阅读弹窗与有界富文本标签实现。
 *
 * 模块职责：
 * - 实现 UTF-16 高低代理对保护函数 `boundary`，确保任意 `8192` 单元分页与 `512` 单元预览绝不截断 Emoji 或生僻汉字。
 * - 实现 `findMessageText`（兼容大小写长度变化的字符级偏移回溯）、`showMessageText`（自动处理 `\r\n` 到 `QTextDocument` 换行偏移折算及跨段匹配提示）与 `MessageTextLabel`。
 *
 * 调用链与依赖：
 * - 上游：`MainWindow` 消息流渲染与历史搜索命中定位、`TestHistory` 单元测试。
 * - 下游：`Theme.h` 与 Qt Widgets / Gui 剪贴板及快捷键组件。
 *
 * 核心约束：`showMessageText` 按值捕获 `text` 快照，即使底层会话切换或流式消息控件销毁，已打开的阅读器依然安全可用。
 */
#include "MessageText.h"
#include "Theme.h"

#include <QClipboard>
#include <QDialog>
#include <QGuiApplication>
#include <QHBoxLayout>
#include <QLineEdit>
#include <QPlainTextEdit>
#include <QPushButton>
#include <QShortcut>
#include <QSpinBox>
#include <QVBoxLayout>
#include <algorithm>

namespace Nuwa {
namespace {
constexpr qsizetype chunk = 8192;
/** 将偏移量回调至合法的 UTF-16 码点起始位置，防止从高低代理对中间切开。 */
qsizetype boundary(const QString &text, qsizetype offset) {
    if (offset >= text.size()) return text.size();
    if (offset > 0 && text.at(offset).isLowSurrogate() && text.at(offset - 1).isHighSurrogate()) --offset;
    return offset;
}
} // namespace

// Match the sidebar's lowercased literal without allocating a lowercase copy
// of a whole long message. Overlap slices so a match can cross a page boundary.
std::optional<TextMatch> findMessageText(const QString &text, const QString &query, qsizetype from) {
    if (query.isEmpty() || from < 0) return {};
    const auto term = query.toLower();
    while (from < text.size()) {
        const auto end = boundary(text, from + std::max(chunk, term.size()));
        const auto source = QStringView(text).mid(from, boundary(text, end + term.size()) - from);
        const auto lower = source.toString().toLower();
        const auto pos = lower.indexOf(term);
        if (pos >= 0) {
            const auto limit = pos + term.size();
            if (lower.size() == source.size()) return TextMatch{from + pos, from + limit};
            // A lowercase expansion, e.g. dotted capital I, changes UTF-16 offsets.
            qsizetype normalized = 0, first = -1;
            for (qsizetype i = 0; i < source.size(); ++i) {
                normalized += QString(source.at(i)).toLower().size();
                if (first < 0 && normalized > pos) first = i;
                if (normalized >= limit) return TextMatch{from + first, from + i + 1};
            }
        }
        from = end;
    }
    return {};
}

void showMessageText(QWidget *parent, const QString &text, const QString &initialQuery) {
    auto *dialog = new QDialog(parent);
    dialog->setAttribute(Qt::WA_DeleteOnClose);
    dialog->setWindowTitle(QStringLiteral("长消息 · 纯文本"));
    dialog->resize(740, 540);
    auto *layout = new QVBoxLayout(dialog);
    auto *search = new QHBoxLayout();
    auto *query = new QLineEdit();
    query->setObjectName(QStringLiteral("messageFind"));
    query->setPlaceholderText(QStringLiteral("在全文中查找"));
    auto *find = new QPushButton(QStringLiteral("查找下一个"));
    auto *result = new QLabel();
    search->addWidget(query, 1);
    search->addWidget(find);
    search->addWidget(result);
    layout->addLayout(search);
    auto *body = new QPlainTextEdit();
    body->setObjectName(QStringLiteral("messageTextPage"));
    body->setReadOnly(true);
    body->setWordWrapMode(QTextOption::WrapAtWordBoundaryOrAnywhere);
    layout->addWidget(body);
    auto *controls = new QHBoxLayout();
    layout->addLayout(controls);
    auto *previous = new QPushButton(QStringLiteral("上一段"));
    auto *next = new QPushButton(QStringLiteral("下一段"));
    auto *copy = new QPushButton(QStringLiteral("复制全文"));
    auto *close = new QPushButton(QStringLiteral("关闭"));
    auto *page = new QSpinBox();
    page->setObjectName(QStringLiteral("messagePageNumber"));
    page->setKeyboardTracking(false);
    page->setRange(1, int((text.size() + chunk - 1) / chunk));
    page->setSuffix(QStringLiteral(" / %1").arg(page->maximum()));
    controls->addWidget(previous);
    controls->addWidget(page);
    controls->addWidget(next);
    controls->addStretch();
    controls->addWidget(copy);
    controls->addWidget(close);
    // Capture a snapshot. The live message widget may disappear while this dialog is open.
    const auto render = [=](int number) {
        const auto start = boundary(text, (number - 1) * chunk);
        body->setPlainText(text.mid(start, boundary(text, number * chunk) - start));
        previous->setEnabled(number > 1);
        next->setEnabled(number < page->maximum());
    };
    for (auto *button : {previous, next, find, close, copy}) button->setAutoDefault(false);
    QObject::connect(new QShortcut(QKeySequence::Find, dialog), &QShortcut::activated, dialog, [query] {
        query->setFocus();
        query->selectAll();
    });
    QObject::connect(query, &QLineEdit::returnPressed, find, &QPushButton::click);
    QObject::connect(find, &QPushButton::clicked, dialog, [=, last = QString(), from = qsizetype(0)]() mutable {
        const auto term = query->text();
        result->clear();
        if (term.isEmpty()) return;
        if (term != last) { last = term; from = 0; }
        auto match = findMessageText(text, term, from);
        if (!match && from) match = findMessageText(text, term);
        if (!match) { result->setText(QStringLiteral("没有匹配项")); return; }
        const auto pos = match->begin;
        from = match->end;
        int number = int(pos / chunk) + 1;
        if (pos >= boundary(text, number * chunk)) ++number;
        page->setValue(number);
        const auto start = boundary(text, (number - 1) * chunk);
        const auto prefix = text.mid(start, pos - start);
        const auto local = int(prefix.size() - prefix.count(QStringLiteral("\r\n")));
        const int end = body->document()->characterCount() - 1;
        auto cursor = body->textCursor();
        cursor.setPosition(std::min(local, end));
        cursor.setPosition(int(std::min<qsizetype>(local + match->end - pos, end)), QTextCursor::KeepAnchor);
        body->setTextCursor(cursor);
        body->ensureCursorVisible();
        if (from > boundary(text, number * chunk)) result->setText(QStringLiteral("匹配跨段"));
    });
    QObject::connect(page, &QSpinBox::valueChanged, dialog, render);
    QObject::connect(previous, &QPushButton::clicked, page, &QSpinBox::stepDown);
    QObject::connect(next, &QPushButton::clicked, page, &QSpinBox::stepUp);
    QObject::connect(close, &QPushButton::clicked, dialog, &QDialog::close);
    QObject::connect(copy, &QPushButton::clicked, dialog, [copy, text] {
        QGuiApplication::clipboard()->setText(text);
        copy->setText(QStringLiteral("已复制全文"));
    });
    render(1);
    dialog->open();
    if (!initialQuery.isEmpty()) {
        query->setText(initialQuery);
        find->click();
    }
}

MessageTextLabel::MessageTextLabel(QWidget *parent) : QLabel(parent) {
    setWordWrap(true);
    connect(this, &QLabel::linkActivated, this, [this](const QString &link) {
        if (link == QLatin1String("full") && !m_fullText.isEmpty()) showMessageText(window(), m_fullText);
    });
}

void MessageTextLabel::setMessage(const QString &text, const NuwaPalette *markdown) {
    if (text.size() <= 2 * chunk) {
        m_fullText.clear();
        setObjectName(QString());
        setTextFormat(markdown ? Qt::RichText : Qt::PlainText);
        setOpenExternalLinks(markdown != nullptr);
        setTextInteractionFlags(Qt::TextSelectableByMouse);
        setText(markdown ? markdownToHtml(text, *markdown) : text);
        return;
    }
    constexpr qsizetype preview = 512;
    const bool samePrefix = m_fullText.size() >= preview
        && QStringView(m_fullText).left(preview) == QStringView(text).left(preview);
    m_fullText = text;
    if (samePrefix) return;
    setObjectName(QStringLiteral("longMessagePreview"));
    setTextFormat(Qt::RichText);
    setOpenExternalLinks(false);
    setTextInteractionFlags(Qt::TextSelectableByMouse | Qt::LinksAccessibleByMouse | Qt::LinksAccessibleByKeyboard);
    // Long runs without spaces cannot be wrapped by a rich-text QLabel.
    auto head = fontMetrics().elidedText(text.left(boundary(text, preview)).simplified(), Qt::ElideRight, 360);
    if (!head.endsWith(QChar(0x2026))) head += QChar(0x2026);
    setText(head.toHtmlEscaped() + QStringLiteral("<br><a href=\"full\">查看全文（分段阅读）</a>"));
}
} // namespace Nuwa
