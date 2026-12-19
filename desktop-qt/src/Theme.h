/**
 * @file Theme.h
 * @brief Nuwa Qt 桌面端明暗双色主题调色板、全局 QSS 生成器、轻量 Markdown 转 HTML 及通用自定义小部件声明。
 *
 * 模块职责：
 * - 定义语义化颜色令牌 `NuwaPalette` 及明暗主题获取接口 `getPalette`。
 * - 提供全局样式表构建 (`buildAppStylesheet`)、轻量级受控 Markdown 渲染 (`markdownToHtml`)、多分隔符标签切分 (`splitTags`) 与布局递归清理 (`clearLayout`)。
 * - 提供圆形角色头像绘制组件 `CharacterAvatarWidget` 与可点击容器卡片 `ClickableWidget`。
 *
 * 调用链与依赖：
 * - 上游：`MainWindow`、`Dialogs`、`MessageText` 等所有界面层组件调用。
 * - 下游：依赖 `Models.h` 与 Qt Widgets (`QWidget`, `QFrame`, `QLayout`, `QPixmap`)。
 *
 * 核心约束：所有 UI 组件必须在 Qt 主线程（GUI 线程）创建、更新与销毁；`clearLayout` 对子控件使用 `deleteLater()` 避免在事件回调栈内悬垂析构。
 */
#pragma once

#include "Models.h"
#include <QFrame>
#include <QLayout>
#include <QPixmap>
#include <QString>
#include <QWidget>

namespace Nuwa {

/** 明暗双主题语义化颜色令牌集合（HEX 字符串）。 */
struct NuwaPalette {
    bool isDark;
    QString brand;
    QString brandText;
    QString brandSoft;
    QString brandBorder;
    QString bgBase;
    QString chatBg;
    QString sidebarFill;
    QString sidebarActive;
    QString drawerCard;
    QString sheetBg;
    QString cardBg;
    QString cardSubtle;
    QString bubbleFill;
    QString labelPrimary;
    QString labelSecondary;
    QString labelTertiary;
    QString labelCaption;
    QString controlFill;
    QString controlBorder;
    QString rowDivider;
    QString codeBg;
    QString codeBorder;
    QString error;
    QString errorSoft;
    QString teal;
    QString tealSoft;
    QString purple;
    QString purpleSoft;
};

/** 获取浅色或深色静态单例调色板引用。 */
const NuwaPalette &getPalette(bool darkMode);
/** 基于给定调色板替换占位符生成应用全局 Qt Style Sheet。 */
QString buildAppStylesheet(const NuwaPalette &p);
/** 将受支持的 Markdown 子集（围栏代码块、标题、引用、无序列表、行内代码与粗斜体）安全转义并转换为内联样式 HTML。 */
QString markdownToHtml(const QString &mdText, const NuwaPalette &p);
/** 按顿号、中英文逗号、斜杠、竖线与空白字符切分并去空标签列表。 */
QStringList splitTags(const QString &raw);
/** 递归摘除布局内所有子控件与子布局并安全调度 `deleteLater()`。 */
void clearLayout(QLayout *layout);
/** 创建带指定 `objectName` 与 `#objectName { ... }` 作用域样式的 `QFrame` 容器。 */
QFrame *makeStyledBox(const QString &objectName, const QString &cssBody, QWidget *parent = nullptr);

/**
 * 圆形裁剪角色头像控件：优先渲染本地自定义图片 `avatarUri`，缺省或加载失败时绘制预设线性渐变与 Emoji/首字徽标。
 */
class CharacterAvatarWidget : public QWidget {
    Q_OBJECT
public:
    explicit CharacterAvatarWidget(
        const QString &name,
        CharacterAvatarPreset preset = CharacterAvatarPreset::InkSword,
        const QString &avatarUri = {},
        int sizePx = 32,
        QWidget *parent = nullptr);

    void setAvatar(const QString &name, CharacterAvatarPreset preset, const QString &avatarUri);

protected:
    void paintEvent(QPaintEvent *event) override;

private:
    void loadPixmap();

    QString m_name;
    CharacterAvatarPreset m_preset = CharacterAvatarPreset::InkSword;
    QString m_avatarUri;
    QPixmap m_pixmap;
};

/** 支持鼠标左键点击信号与手型光标的通用 `QFrame` 卡片基类。 */
class ClickableWidget : public QFrame {
    Q_OBJECT
public:
    explicit ClickableWidget(QWidget *parent = nullptr) : QFrame(parent) {
        setCursor(Qt::PointingHandCursor);
    }
signals:
    void clicked();
protected:
    void mousePressEvent(QMouseEvent *event) override;
};

} // namespace Nuwa
