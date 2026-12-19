/**
 * @file MessageText.h
 * @brief 超长消息有界富文本预览标签、跨分段大小写不敏感检索与纯文本分段阅读器接口声明。
 *
 * 模块职责：
 * - 为聊天流提供长度受控的消息渲染控件 `MessageTextLabel`：对超过 `16 KiB` UTF-16 代码单元的超长消息自动折叠为前 512 字符单行摘要 + “查看全文（分段阅读）”入口，避免 `QLabel` 富文本排版卡死主线程。
 * - 提供流式重叠切片检索 `findMessageText` 与按 `8 KiB` 分页的独立全文阅读/查找弹窗 `showMessageText`。
 *
 * 调用链与依赖：
 * - 上游：`MainWindow.cpp` 消息气泡构建与全文检索跳转调用，`TestHistory.cpp` 边界测试调用。
 * - 下游：`Theme.h` (`markdownToHtml`) 与 Qt Widgets (`QLabel`, `QDialog`, `QPlainTextEdit`)。
 *
 * 核心约束：所有切片边界均对齐 UTF-16 代理对 (`surrogate pair`)，且在存在 Unicode 小写展开（如 `İ`）时精确反算原始 UTF-16 偏移。
 */
#pragma once

#include <QLabel>
#include <optional>

namespace Nuwa {
struct NuwaPalette;
/** 原文 UTF-16 半开区间匹配范围 `[begin, end)`。 */
struct TextMatch { qsizetype begin, end; };
/** 在不分配整篇小写副本的前提下，以重叠分块方式在 `text` 中从 `from` 起查找 `query` 的字面匹配区间。 */
std::optional<TextMatch> findMessageText(const QString &text, const QString &query, qsizetype from = 0);
/** 打开非模态（`WA_DeleteOnClose`）长消息纯文本分段阅读与全文查找对话框，持有文本独立快照。 */
void showMessageText(QWidget *parent, const QString &text, const QString &query = {});

/**
 * 有界开销的消息文本展示标签：
 * `<= 16384` UTF-16 单元时直接渲染纯文本或 Markdown；超出时仅首次或前缀变化时重绘省略预览，并缓存完整原文供弹窗随时查阅。
 */
// Keep expensive rich-text layout bounded. The complete source remains available
// even if a live answer grows or the surrounding transcript changes pages.
class MessageTextLabel final : public QLabel {
public:
    explicit MessageTextLabel(QWidget *parent = nullptr);
    void setMessage(const QString &text, const NuwaPalette *markdown = nullptr);
private:
    QString m_fullText;
};
} // namespace Nuwa
