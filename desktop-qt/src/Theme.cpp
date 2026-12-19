/**
 * @file Theme.cpp
 * @brief Nuwa Qt 桌面端主题样式、轻量 Markdown 渲染引擎与通用视觉小部件实现。
 *
 * 模块职责：
 * - 实现 `getPalette`、`buildAppStylesheet`、`splitTags`、`clearLayout`、`makeStyledBox`、`markdownToHtml`。
 * - 实现 `CharacterAvatarWidget` 抗锯齿圆形裁剪绘制与 `ClickableWidget` 左键点击事件转发。
 *
 * 调用链与依赖：
 * - 上游：`MainWindow`、`Dialogs`、`MessageText` 及 UI 验证程序 `VerifyUi` 调用。
 * - 下游：Qt GUI / Widgets (`QPainter`, `QPainterPath`, `QLinearGradient`, `QRegularExpression`)。
 *
 * 核心约束：
 * - `markdownToHtml` 对所有非语法载荷先执行 `toHtmlEscaped()`，防止模型输出恶意 HTML/富文本标签污染 `QLabel` 渲染树。
 */
#include "Theme.h"

#include <QFileInfo>
#include <QFont>
#include <QLinearGradient>
#include <QMouseEvent>
#include <QPainter>
#include <QPainterPath>
#include <QPen>
#include <QRegularExpression>
#include <algorithm>

namespace Nuwa {

const NuwaPalette &getPalette(bool darkMode) {
    static const NuwaPalette light = {
        false,
        QStringLiteral("#3964FE"), QStringLiteral("#3964FE"), QStringLiteral("#EAF0FF"), QStringLiteral("#B7C8FE"),
        QStringLiteral("#FFFFFF"), QStringLiteral("#FFFFFF"), QStringLiteral("#F8F9FB"), QStringLiteral("#E4EDFD"),
        QStringLiteral("#FFFFFF"), QStringLiteral("#F5F6F8"), QStringLiteral("#FFFFFF"), QStringLiteral("#F2F4F8"),
        QStringLiteral("#EDF3FE"), QStringLiteral("#0F1115"), QStringLiteral("#61666B"), QStringLiteral("#81858C"),
        QStringLiteral("#ADB2B8"), QStringLiteral("#F1F3F7"), QStringLiteral("#E2E5EC"), QStringLiteral("#ECEEF2"),
        QStringLiteral("#F5F7FA"), QStringLiteral("#E5E8EF"), QStringLiteral("#EC1313"), QStringLiteral("#FDECEC"),
        QStringLiteral("#0D9488"), QStringLiteral("#E6F7F5"), QStringLiteral("#7C3AED"), QStringLiteral("#F3EEFF"),
    };
    static const NuwaPalette dark = {
        true,
        QStringLiteral("#5686FE"), QStringLiteral("#679EFE"), QStringLiteral("#202B45"), QStringLiteral("#3E5C9E"),
        QStringLiteral("#151517"), QStringLiteral("#17171A"), QStringLiteral("#0F0F11"), QStringLiteral("#283144"),
        QStringLiteral("#1D1E22"), QStringLiteral("#141519"), QStringLiteral("#232429"), QStringLiteral("#1D1E23"),
        QStringLiteral("#2C2C2E"), QStringLiteral("#F9FAFB"), QStringLiteral("#CFD3D6"), QStringLiteral("#ADB2B8"),
        QStringLiteral("#81858C"), QStringLiteral("#26282E"), QStringLiteral("#343740"), QStringLiteral("#26282F"),
        QStringLiteral("#1C1D22"), QStringLiteral("#2E313A"), QStringLiteral("#F25A5A"), QStringLiteral("#361D20"),
        QStringLiteral("#2DD4BF"), QStringLiteral("#163331"), QStringLiteral("#A78BFA"), QStringLiteral("#28213D"),
    };
    return darkMode ? dark : light;
}

QString buildAppStylesheet(const NuwaPalette &p) {
    QString css = QStringLiteral(R"(
    QMainWindow, QDialog {
        background-color: @CHAT_BG@;
        color: @LBL1@;
        font-family: "Microsoft YaHei UI", "Segoe UI", "PingFang SC", sans-serif;
        font-size: 13px;
    }
    QWidget {
        color: @LBL1@;
        font-family: "Microsoft YaHei UI", "Segoe UI", "PingFang SC", sans-serif;
    }
    QScrollArea { border: none; background: transparent; }
    QScrollArea > QWidget > QWidget { background: transparent; }
    QScrollBar:vertical { background: transparent; width: 7px; margin: 2px 1px; }
    QScrollBar::handle:vertical { background: @CTRL_BORDER@; border-radius: 3px; min-height: 28px; }
    QScrollBar::handle:vertical:hover { background: @LBL_CAP@; }
    QScrollBar::add-line:vertical, QScrollBar::sub-line:vertical,
    QScrollBar::add-page:vertical, QScrollBar::sub-page:vertical { background: none; height: 0px; }
    QScrollBar:horizontal { background: transparent; height: 6px; margin: 1px 2px; }
    QScrollBar::handle:horizontal { background: @CTRL_BORDER@; border-radius: 3px; min-width: 24px; }
    QScrollBar::add-line:horizontal, QScrollBar::sub-line:horizontal,
    QScrollBar::add-page:horizontal, QScrollBar::sub-page:horizontal { background: none; width: 0px; }

    QLineEdit, QTextEdit, QPlainTextEdit, QComboBox {
        background-color: @CARD_BG@;
        color: @LBL1@;
        border: 1px solid @CTRL_BORDER@;
        border-radius: 10px;
        padding: 7px 10px;
        selection-background-color: @BRAND@;
        selection-color: #FFFFFF;
    }
    QLineEdit:focus, QTextEdit:focus, QPlainTextEdit:focus, QComboBox:focus {
        border: 1.5px solid @BRAND@;
    }
    QComboBox::drop-down { border: none; width: 24px; }
    QComboBox QAbstractItemView {
        background-color: @CARD_BG@;
        color: @LBL1@;
        border: 1px solid @CTRL_BORDER@;
        selection-background-color: @BRAND_SOFT@;
        selection-color: @BRAND_TEXT@;
    }

    QPushButton {
        background-color: @CTRL_FILL@;
        color: @LBL1@;
        border: 1px solid @CTRL_BORDER@;
        border-radius: 10px;
        padding: 6px 12px;
        font-weight: 500;
    }
    QPushButton:hover { border-color: @BRAND_BORDER@; }
    QPushButton[variant="primary"] {
        background-color: @BRAND@;
        color: #FFFFFF;
        border: 1px solid @BRAND@;
        border-radius: 15px;
        padding: 6px 14px;
        font-weight: 600;
    }
    QPushButton[variant="primary"]:hover { background-color: @BRAND_TEXT@; border-color: @BRAND_TEXT@; }
    QPushButton[variant="soft"] {
        background-color: @BRAND_SOFT@;
        color: @BRAND_TEXT@;
        border: 1px solid @BRAND_BORDER@;
        border-radius: 13px;
        padding: 4px 10px;
        font-weight: 600;
    }
    QPushButton[variant="pill"] {
        background-color: @CARD_BG@;
        color: @LBL2@;
        border: 1px solid @CTRL_BORDER@;
        border-radius: 13px;
        padding: 4px 10px;
    }
    QPushButton[variant="pill"]:hover { border-color: @BRAND_BORDER@; color: @LBL1@; }
    QPushButton[variant="chip"] {
        background-color: @CARD_BG@;
        color: @LBL2@;
        border: 1px solid @CTRL_BORDER@;
        border-radius: 12px;
        padding: 5px 11px;
        font-size: 12px;
    }
    QPushButton[variant="chip"]:checked {
        background-color: @BRAND_SOFT@;
        color: @BRAND_TEXT@;
        border: 1px solid @BRAND@;
        font-weight: 600;
    }
    QPushButton[variant="danger"] {
        background-color: @ERR_SOFT@;
        color: @ERR@;
        border: 1px solid @ERR@;
        border-radius: 13px;
        padding: 5px 11px;
        font-weight: 600;
    }
    QPushButton[variant="ghost"] {
        background: transparent;
        border: 1px solid transparent;
        color: @LBL2@;
        border-radius: 8px;
        padding: 4px 8px;
    }
    QPushButton[variant="ghost"]:hover { background-color: @CTRL_FILL@; color: @LBL1@; }

    QMenu {
        background-color: @CARD_BG@;
        color: @LBL1@;
        border: 1px solid @CTRL_BORDER@;
        border-radius: 10px;
        padding: 4px;
    }
    QMenu::item { padding: 6px 14px; border-radius: 6px; }
    QMenu::item:selected { background-color: @BRAND_SOFT@; color: @BRAND_TEXT@; }
    )");

    css.replace(QStringLiteral("@CHAT_BG@"), p.chatBg);
    css.replace(QStringLiteral("@LBL1@"), p.labelPrimary);
    css.replace(QStringLiteral("@LBL2@"), p.labelSecondary);
    css.replace(QStringLiteral("@LBL_CAP@"), p.labelCaption);
    css.replace(QStringLiteral("@CARD_BG@"), p.cardBg);
    css.replace(QStringLiteral("@CTRL_FILL@"), p.controlFill);
    css.replace(QStringLiteral("@CTRL_BORDER@"), p.controlBorder);
    css.replace(QStringLiteral("@BRAND@"), p.brand);
    css.replace(QStringLiteral("@BRAND_TEXT@"), p.brandText);
    css.replace(QStringLiteral("@BRAND_SOFT@"), p.brandSoft);
    css.replace(QStringLiteral("@BRAND_BORDER@"), p.brandBorder);
    css.replace(QStringLiteral("@ERR@"), p.error);
    css.replace(QStringLiteral("@ERR_SOFT@"), p.errorSoft);
    return css;
}

QStringList splitTags(const QString &raw) {
    static const QRegularExpression re(QStringLiteral("[、,，/｜|\\s]+"));
    const QStringList parts = raw.split(re, Qt::SkipEmptyParts);
    QStringList out;
    for (const auto &p : parts) {
        const QString t = p.trimmed();
        if (!t.isEmpty()) out.append(t);
    }
    return out;
}

void clearLayout(QLayout *layout) {
    if (!layout) return;
    while (QLayoutItem *item = layout->takeAt(0)) {
        if (QWidget *w = item->widget()) {
            w->hide();
            w->setParent(nullptr);
            w->deleteLater();
        } else if (QLayout *child = item->layout()) {
            clearLayout(child);
        }
        delete item;
    }
}

QFrame *makeStyledBox(const QString &objectName, const QString &cssBody, QWidget *parent) {
    auto *f = new QFrame(parent);
    f->setObjectName(objectName);
    f->setStyleSheet(QStringLiteral("#%1 { %2 }").arg(objectName, cssBody));
    return f;
}

QString markdownToHtml(const QString &mdText, const NuwaPalette &p) {
    if (mdText.isEmpty()) return {};

    static const QRegularExpression fenceRe(QStringLiteral("```([a-zA-Z0-9_+-]*)[ \\t]*\\r?\\n([\\s\\S]*?)```"));
    QStringList codeBlocks;
    QString text;
    qsizetype lastPos = 0;
    auto fm = fenceRe.globalMatch(mdText);
    while (fm.hasNext()) {
        auto m = fm.next();
        text += mdText.mid(lastPos, m.capturedStart() - lastPos);
        const QString lang = m.captured(1).trimmed().toHtmlEscaped();
        QString code = m.captured(2);
        code.replace(QStringLiteral("\r\n"), QStringLiteral("\n"));
        code.replace(QLatin1Char('\r'), QLatin1Char('\n'));
        while (code.endsWith(QLatin1Char('\n'))) code.chop(1);
        code = code.toHtmlEscaped();
        const QString header = lang.isEmpty()
            ? QString()
            : QStringLiteral("<div style=\"font-size:11px;color:%1;margin-bottom:4px;\">%2</div>").arg(p.labelTertiary, lang);
        const QString blockHtml = QStringLiteral(
            "<div style=\"background:%1;border:1px solid %2;border-radius:8px;padding:8px 10px;margin:6px 0;"
            "font-family:Consolas,monospace;font-size:12.5px;\">%3<pre style=\"margin:0;white-space:pre-wrap;\">%4</pre></div>")
            .arg(p.codeBg, p.codeBorder, header, code);
        text += QStringLiteral("\n@@CODEBLOCK_%1@@\n").arg(codeBlocks.size());
        codeBlocks.append(blockHtml);
        lastPos = m.capturedEnd();
    }
    text += mdText.mid(lastPos);
    text.replace(QStringLiteral("\r\n"), QStringLiteral("\n"));
    text.replace(QLatin1Char('\r'), QLatin1Char('\n'));

    auto formatInline = [&](const QString &rawLine) {
        QString esc = rawLine.toHtmlEscaped();
        static const QRegularExpression inlineCodeRe(QStringLiteral("`([^`\\r\\n]+)`"));
        esc.replace(inlineCodeRe,
                    QStringLiteral("<code style=\"background:%1;padding:1px 5px;border-radius:4px;font-family:Consolas,monospace;font-size:12.5px;\">\\1</code>")
                        .arg(p.codeBg));
        static const QRegularExpression boldRe(QStringLiteral("\\*\\*([^*]+)\\*\\*"));
        esc.replace(boldRe, QStringLiteral("<b>\\1</b>"));
        static const QRegularExpression italicRe(QStringLiteral("(?<!\\*)\\*([^*\\r\\n]+)\\*(?!\\*)"));
        esc.replace(italicRe, QStringLiteral("<i>\\1</i>"));
        return esc;
    };

    const QStringList lines = text.split(QLatin1Char('\n'));
    QStringList htmlParts;
    QStringList paraBuf;
    auto flushPara = [&]() {
        if (paraBuf.isEmpty()) return;
        QStringList formatted;
        for (const auto &l : paraBuf) formatted.append(formatInline(l));
        htmlParts.append(QStringLiteral("<p style=\"margin:0 0 8px 0;line-height:1.68;\">%1</p>").arg(formatted.join(QStringLiteral("<br/>"))));
        paraBuf.clear();
    };

    for (const auto &line : lines) {
        const QString st = line.trimmed();
        if (st.isEmpty()) {
            flushPara();
            continue;
        }
        if (st.startsWith(QStringLiteral("@@CODEBLOCK_")) && st.endsWith(QStringLiteral("@@"))) {
            flushPara();
            htmlParts.append(st);
            continue;
        }
        if (st.startsWith(QStringLiteral("### "))) {
            flushPara();
            htmlParts.append(QStringLiteral("<div style=\"font-size:14.5px;font-weight:700;margin:8px 0 4px 0;\">%1</div>").arg(formatInline(st.mid(4))));
            continue;
        }
        if (st.startsWith(QStringLiteral("## "))) {
            flushPara();
            htmlParts.append(QStringLiteral("<div style=\"font-size:15.5px;font-weight:700;margin:10px 0 5px 0;\">%1</div>").arg(formatInline(st.mid(3))));
            continue;
        }
        if (st.startsWith(QStringLiteral("# "))) {
            flushPara();
            htmlParts.append(QStringLiteral("<div style=\"font-size:17px;font-weight:700;margin:10px 0 6px 0;\">%1</div>").arg(formatInline(st.mid(2))));
            continue;
        }
        if (st.startsWith(QStringLiteral("> "))) {
            flushPara();
            htmlParts.append(
                QStringLiteral("<div style=\"border-left:3px solid %1;padding:3px 0 3px 10px;margin:4px 0 8px 0;color:%2;line-height:1.6;\">%3</div>")
                    .arg(p.brand, p.labelSecondary, formatInline(st.mid(2))));
            continue;
        }
        if (st.startsWith(QStringLiteral("- ")) || st.startsWith(QStringLiteral("* "))) {
            flushPara();
            htmlParts.append(QStringLiteral("<div style=\"margin:2px 0 4px 8px;line-height:1.64;\">• %1</div>").arg(formatInline(st.mid(2))));
            continue;
        }
        paraBuf.append(line);
    }
    flushPara();

    QString out = htmlParts.join(QString());
    for (int i = 0; i < codeBlocks.size(); ++i) {
        out.replace(QStringLiteral("@@CODEBLOCK_%1@@").arg(i), codeBlocks[i]);
    }
    return out;
}

// ============================================================================
// CharacterAvatarWidget
// ============================================================================

CharacterAvatarWidget::CharacterAvatarWidget(
    const QString &name, CharacterAvatarPreset preset, const QString &avatarUri, int sizePx, QWidget *parent)
    : QWidget(parent), m_name(name), m_preset(preset), m_avatarUri(avatarUri) {
    setFixedSize(sizePx, sizePx);
    loadPixmap();
}

void CharacterAvatarWidget::setAvatar(const QString &name, CharacterAvatarPreset preset, const QString &avatarUri) {
    m_name = name;
    m_preset = preset;
    m_avatarUri = avatarUri;
    loadPixmap();
    update();
}

void CharacterAvatarWidget::loadPixmap() {
    m_pixmap = QPixmap();
    if (!m_avatarUri.isEmpty() && QFileInfo::exists(m_avatarUri)) {
        m_pixmap.load(m_avatarUri);
    }
}

void CharacterAvatarWidget::paintEvent(QPaintEvent *) {
    QPainter painter(this);
    painter.setRenderHint(QPainter::Antialiasing);
    const QRectF rect(0.5, 0.5, width() - 1.0, height() - 1.0);
    QPainterPath path;
    path.addEllipse(rect);
    painter.setClipPath(path);

    if (!m_pixmap.isNull()) {
        const QPixmap scaled = m_pixmap.scaled(size(), Qt::KeepAspectRatioByExpanding, Qt::SmoothTransformation);
        const int x = (width() - scaled.width()) / 2;
        const int y = (height() - scaled.height()) / 2;
        painter.drawPixmap(x, y, scaled);
    } else {
        const auto meta = avatarPresetMeta(m_preset);
        QLinearGradient grad(0, 0, width(), height());
        grad.setColorAt(0.0, QColor(meta.startHex));
        grad.setColorAt(1.0, QColor(meta.endHex));
        painter.fillRect(rect, grad);
        QFont font(QStringLiteral("Segoe UI Emoji"), std::max(8, static_cast<int>(width() * 0.44)));
        painter.setFont(font);
        painter.setPen(Qt::white);
        const QString sym = !meta.emoji.isEmpty() ? meta.emoji : (m_name.isEmpty() ? QStringLiteral("角") : m_name.left(1));
        painter.drawText(rect, Qt::AlignCenter, sym);
    }

    painter.setClipping(false);
    painter.setPen(QPen(QColor(255, 255, 255, 65), 1.0));
    painter.drawEllipse(rect);
}

void ClickableWidget::mousePressEvent(QMouseEvent *event) {
    if (event->button() == Qt::LeftButton) {
        emit clicked();
    }
    QFrame::mousePressEvent(event);
}

} // namespace Nuwa
