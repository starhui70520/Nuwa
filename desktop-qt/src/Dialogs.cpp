/**
 * @file Dialogs.cpp
 * @brief Nuwa Qt 桌面端分组新建、角色卡中心、世界书沙箱与通道设置对话框实现。
 *
 * 模块职责：
 * - 实现 `NewInCreationGroupDialog`、`CharacterStudioDialog`、`CreationGroupWorldbookDialog` 与 `SettingsDialog` 的布局构建、表单校验与状态联动。
 * - 支持新建角色尚未落盘前的本地草稿记忆暂存 (`m_localNewMemories`)，以及已有角色记忆变更的即时回调落盘与外部异步提炼刷新 (`refreshExternal`)。
 * - 实现知识库沙箱实时预览：在导演全局视角与各登场角色局部视角间即时切换，可视化展示常驻层、Lorebook 触发层、FTS4+IDF 唤醒层与信息迷雾拦截清单。
 *
 * 调用链与依赖：
 * - 上游：`MainWindow.cpp` 打开并注入状态读取器与持久化回调闭包。
 * - 下游：`Theme.h` 样式辅助函数及 Qt Widgets (`QFileDialog`, `QMessageBox`, `QStackedWidget`)。
 *
 * 核心约束：
 * - 所有持久化回调返回 `false` 时保留当前编辑态不关闭弹窗，避免本地存储异常时丢失用户输入草稿。
 * - `SettingsDialog::applyPreset` 填充表单后立即将预设下拉框重置为 `-1`，避免后续手动修改接口参数时残留误导性的预设选中态。
 */
#include "Dialogs.h"

#include <QDir>
#include <QFile>
#include <QFileDialog>
#include <QFileInfo>
#include <QGridLayout>
#include <QHBoxLayout>
#include <QMessageBox>
#include <QScrollArea>

namespace Nuwa {

namespace {
/** 判断给定头像路径是否属于受管的 `character_avatars/` 目录，防止误删用户电脑上的原始图片文件。 */
bool isManagedAvatarFile(const QString &avatarsDir, const QString &filePath) {
    if (avatarsDir.trimmed().isEmpty() || filePath.trimmed().isEmpty()) return false;
    const QString managedRoot = QDir::cleanPath(QDir(avatarsDir).absolutePath());
    const QString fileParent = QDir::cleanPath(QFileInfo(filePath).absolutePath());
    return !managedRoot.isEmpty() && managedRoot == fileParent;
}

/** 若受管旧头像文件不再被其他角色卡引用则从磁盘回收，消除换图或删卡产生的孤儿文件。 */
void removeUnreferencedManagedAvatar(const QString &avatarsDir, const QString &avatarUri,
                                     const QList<CharacterCard> &characters, const QString &ignoreCharacterId = {}) {
    if (!isManagedAvatarFile(avatarsDir, avatarUri)) return;
    for (const auto &c : characters) {
        if (c.id != ignoreCharacterId && c.avatarUri == avatarUri) return;
    }
    QFile::remove(avatarUri);
}
} // namespace

// ============================================================================
// 1. NewInCreationGroupDialog
// ============================================================================

NewInCreationGroupDialog::NewInCreationGroupDialog(
    const NuwaPalette &palette,
    const CreationGroup &group,
    const QList<CharacterCard> &charactersInGroup,
    const QList<CharacterCard> &allCharacters,
    const std::function<void(const QString &)> &onStartCreationSession,
    const std::function<void(const QString &, const QString &)> &onStartCharacterChat,
    const std::function<void(const QString &)> &onCreateNewCharForGroup,
    QWidget *parent)
    : QDialog(parent) {
    setWindowTitle(QStringLiteral("在「%1」中新建").arg(group.name));
    setMinimumWidth(460);
    setMaximumHeight(640);

    const auto &candidates = charactersInGroup.isEmpty() ? allCharacters : charactersInGroup;

    auto *root = new QVBoxLayout(this);
    root->setContentsMargins(18, 16, 18, 14);
    root->setSpacing(12);

    auto *title = new QLabel(QStringLiteral("在「%1」中新建").arg(group.name));
    title->setStyleSheet(QStringLiteral("font-size: 17px; font-weight: 700; color: %1;").arg(palette.labelPrimary));
    root->addWidget(title);

    // Option A: Main Creation Session
    auto *optA = makeStyledBox(
        QStringLiteral("optACard"),
        QStringLiteral("background: %1; border: 1.2px solid %2; border-radius: 14px;").arg(palette.brandSoft, palette.brandBorder));
    auto *aLay = new QVBoxLayout(optA);
    aLay->setContentsMargins(14, 12, 14, 12);
    aLay->setSpacing(5);
    auto *aHdr = new QLabel(QStringLiteral("✍️  新建创作主会话（可调用角色接口）"));
    aHdr->setStyleSheet(QStringLiteral("font-size: 14.5px; font-weight: 700; color: %1;").arg(palette.labelPrimary));
    auto *aDesc = new QLabel(QStringLiteral("挂载本分组世界书定义；会话 Agent 可选择性向角色透传背景知识、调用角色对话接口并整合输出正文。"));
    aDesc->setWordWrap(true);
    aDesc->setStyleSheet(QStringLiteral("font-size: 12px; color: %1;").arg(palette.labelSecondary));
    auto *aBtn = new QPushButton(QStringLiteral("立即新建创作主会话"));
    aBtn->setProperty("variant", QStringLiteral("primary"));
    connect(aBtn, &QPushButton::clicked, this, [this, gid = group.id, onStartCreationSession]() {
        accept();
        onStartCreationSession(gid);
    });
    aLay->addWidget(aHdr);
    aLay->addWidget(aDesc);
    aLay->addWidget(aBtn, 0, Qt::AlignRight);
    root->addWidget(optA);

    // Option B: Character 1v1 Chat / New Character
    auto *optB = makeStyledBox(
        QStringLiteral("optBCard"),
        QStringLiteral("background: %1; border: 1px solid %2; border-radius: 14px;").arg(palette.cardSubtle, palette.controlBorder));
    auto *bLay = new QVBoxLayout(optB);
    bLay->setContentsMargins(14, 12, 14, 12);
    bLay->setSpacing(8);

    auto *bHdrRow = new QHBoxLayout();
    auto *bTitle = new QLabel(QStringLiteral("🎭  角色（配置角色卡 / 1v1 角色对话）"));
    bTitle->setStyleSheet(QStringLiteral("font-size: 14px; font-weight: 700; color: %1;").arg(palette.labelPrimary));
    auto *bNew = new QPushButton(QStringLiteral("+ 创建新角色"));
    bNew->setProperty("variant", QStringLiteral("soft"));
    connect(bNew, &QPushButton::clicked, this, [this, gid = group.id, onCreateNewCharForGroup]() {
        accept();
        onCreateNewCharForGroup(gid);
    });
    bHdrRow->addWidget(bTitle);
    bHdrRow->addStretch();
    bHdrRow->addWidget(bNew);
    bLay->addLayout(bHdrRow);

    if (candidates.isEmpty()) {
        auto *empty = new QLabel(QStringLiteral("当前暂无角色卡，点击右上「+ 创建新角色」立即定义。"));
        empty->setStyleSheet(QStringLiteral("font-size: 12px; color: %1;").arg(palette.labelTertiary));
        bLay->addWidget(empty);
    } else {
        auto *candScroll = new QScrollArea();
        candScroll->setObjectName(QStringLiteral("newInGroupCharScroll"));
        candScroll->setWidgetResizable(true);
        candScroll->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
        candScroll->setMinimumHeight(std::min<int>(260, int(candidates.size()) * 56));
        auto *candContainer = new QWidget();
        auto *candLay = new QVBoxLayout(candContainer);
        candLay->setContentsMargins(0, 0, 4, 0);
        candLay->setSpacing(8);
        for (const auto &c : candidates) {
            auto *rowCard = makeStyledBox(
                QStringLiteral("candRowCard"),
                QStringLiteral("background: %1; border: 1px solid %2; border-radius: 10px;").arg(palette.cardBg, palette.controlBorder));
            auto *rl = new QHBoxLayout(rowCard);
            rl->setContentsMargins(10, 7, 10, 7);
            rl->setSpacing(10);
            rl->addWidget(new CharacterAvatarWidget(c.name, c.avatarPreset, c.avatarUri, 32));
            auto *info = new QVBoxLayout();
            info->setSpacing(1);
            auto *nl = new QLabel(c.name);
            nl->setStyleSheet(QStringLiteral("font-size: 13.5px; font-weight: 700; color: %1;").arg(palette.labelPrimary));
            auto *pl = new QLabel(c.personality.left(46) + (c.personality.size() > 46 ? QStringLiteral("…") : QString()));
            pl->setStyleSheet(QStringLiteral("font-size: 11.5px; color: %1;").arg(palette.labelSecondary));
            info->addWidget(nl);
            info->addWidget(pl);
            rl->addLayout(info, 1);

            auto *chatBtn = new QPushButton(QStringLiteral("直聊"));
            chatBtn->setProperty("variant", QStringLiteral("soft"));
            connect(chatBtn, &QPushButton::clicked, this, [this, cid = c.id, gid = group.id, onStartCharacterChat]() {
                accept();
                onStartCharacterChat(cid, gid);
            });
            rl->addWidget(chatBtn);
            candLay->addWidget(rowCard);
        }
        candLay->addStretch();
        candScroll->setWidget(candContainer);
        bLay->addWidget(candScroll, 1);
    }
    root->addWidget(optB, 1);

    auto *closeRow = new QHBoxLayout();
    closeRow->addStretch();
    auto *closeBtn = new QPushButton(QStringLiteral("关闭"));
    closeBtn->setProperty("variant", QStringLiteral("ghost"));
    connect(closeBtn, &QPushButton::clicked, this, &QDialog::reject);
    closeRow->addWidget(closeBtn);
    root->addLayout(closeRow);
}

// ============================================================================
// 2. CharacterStudioDialog
// ============================================================================

CharacterStudioDialog::CharacterStudioDialog(
    const NuwaPalette &palette,
    const std::function<const CreationStudioState &()> &getState,
    const QString &avatarsDir,
    const std::optional<CharacterCard> &initialCharacter,
    bool createNewImmediately,
    const QString &attachToGroupId,
    bool hasActiveSessionMessages,
    const std::function<bool(const CharacterCard &, const QString &)> &onSaveCharacter,
    const std::function<bool(const QString &)> &onDeleteCharacter,
    const std::function<bool(const CharacterMemoryEntry &)> &onSaveMemory,
    const std::function<bool(const QString &)> &onDeleteMemory,
    const std::function<void(const QString &)> &onExtractMemories,
    const std::function<void(const QString &)> &onStartChat,
    QWidget *parent)
    : QDialog(parent)
    , m_palette(palette)
    , m_getState(getState)
    , m_avatarsDir(avatarsDir)
    , m_attachGroupId(attachToGroupId)
    , m_hasActiveSessionMessages(hasActiveSessionMessages)
    , m_closeOnBack(initialCharacter.has_value() || createNewImmediately)
    , m_onSaveCharacter(onSaveCharacter)
    , m_onDeleteCharacter(onDeleteCharacter)
    , m_onSaveMemory(onSaveMemory)
    , m_onDeleteMemory(onDeleteMemory)
    , m_onExtractMemories(onExtractMemories)
    , m_onStartChat(onStartChat) {
    setWindowTitle(QStringLiteral("独立角色卡中心"));
    resize(680, 740);
    setObjectName(QStringLiteral("charStudioDlg"));
    setStyleSheet(QStringLiteral("#charStudioDlg { background: %1; }").arg(palette.sheetBg));

    auto *root = new QVBoxLayout(this);
    root->setContentsMargins(16, 14, 16, 14);
    m_stack = new QStackedWidget(this);
    root->addWidget(m_stack);

    m_rosterPage = new QWidget();
    buildRosterPage();
    m_stack->addWidget(m_rosterPage);

    m_editorPage = new QWidget();
    buildEditorPage();
    m_stack->addWidget(m_editorPage);

    if (initialCharacter.has_value()) {
        openEditor(initialCharacter);
    } else if (createNewImmediately) {
        openEditor(std::nullopt);
    } else {
        refreshRoster();
        m_stack->setCurrentIndex(0);
    }
}

void CharacterStudioDialog::refreshExternal() {
    if (m_stack->currentIndex() == 0) {
        refreshRoster();
    } else if (!m_editingCardId.isEmpty() && !m_isNewCard) {
        refreshMemoryList();
    }
}

void CharacterStudioDialog::buildRosterPage() {
    auto *lay = new QVBoxLayout(m_rosterPage);
    lay->setContentsMargins(0, 0, 0, 0);
    lay->setSpacing(10);

    auto *hdr = new QHBoxLayout();
    auto *tcol = new QVBoxLayout();
    tcol->setSpacing(2);
    auto *t1 = new QLabel(QStringLiteral("独立角色卡中心"));
    t1->setStyleSheet(QStringLiteral("font-size: 18px; font-weight: 700; color: %1;").arg(m_palette.labelPrimary));
    auto *t2 = new QLabel(QStringLiteral("配置角色性格、头像、设定与长期关键记忆"));
    t2->setStyleSheet(QStringLiteral("font-size: 12.5px; color: %1;").arg(m_palette.labelSecondary));
    tcol->addWidget(t1);
    tcol->addWidget(t2);
    hdr->addLayout(tcol, 1);

    auto *btnNew = new QPushButton(QStringLiteral("+ 新建角色"));
    btnNew->setProperty("variant", QStringLiteral("primary"));
    connect(btnNew, &QPushButton::clicked, this, [this]() { openEditor(std::nullopt); });
    hdr->addWidget(btnNew);
    lay->addLayout(hdr);

    auto *scroll = new QScrollArea();
    scroll->setWidgetResizable(true);
    auto *cont = new QWidget();
    m_rosterLayout = new QVBoxLayout(cont);
    m_rosterLayout->setContentsMargins(0, 0, 4, 12);
    m_rosterLayout->setSpacing(10);
    scroll->setWidget(cont);
    lay->addWidget(scroll, 1);
}

void CharacterStudioDialog::refreshRoster() {
    clearLayout(m_rosterLayout);
    const auto &chars = m_getState().characters;
    if (chars.isEmpty()) {
        auto *empty = new QLabel(QStringLiteral("暂无角色卡，点击右上角「+ 新建角色」创建第一位角色。"));
        empty->setAlignment(Qt::AlignCenter);
        empty->setStyleSheet(QStringLiteral("font-size: 14px; color: %1; padding: 40px;").arg(m_palette.labelTertiary));
        m_rosterLayout->addWidget(empty);
        m_rosterLayout->addStretch();
        return;
    }

    for (const auto &card : chars) {
        auto *frame = makeStyledBox(
            QStringLiteral("rosterCard"),
            QStringLiteral("background: %1; border: 1px solid %2; border-radius: 16px;").arg(m_palette.cardBg, m_palette.controlBorder));
        auto *fl = new QVBoxLayout(frame);
        fl->setContentsMargins(14, 12, 14, 12);
        fl->setSpacing(7);

        auto *top = new QHBoxLayout();
        top->setSpacing(10);
        top->addWidget(new CharacterAvatarWidget(card.name, card.avatarPreset, card.avatarUri, 44));
        auto *mid = new QVBoxLayout();
        mid->setSpacing(2);
        const QString aliasStr = card.aliases.isEmpty()
            ? QString()
            : QStringLiteral("  ") + card.aliases.mid(0, 3).join(QStringLiteral(" / "));
        auto *nameLbl = new QLabel(
            QStringLiteral("<b>%1</b><span style='color:%2;font-size:11.5px;'>%3</span>")
                .arg(card.name.toHtmlEscaped(), m_palette.labelTertiary, aliasStr.toHtmlEscaped()));
        nameLbl->setStyleSheet(QStringLiteral("font-size: 15.5px; color: %1;").arg(m_palette.labelPrimary));
        auto *memLbl = new QLabel(
            QStringLiteral("关键记忆 %1 条（常驻 %2 条）").arg(card.memories.size()).arg(card.pinnedMemoryCount()));
        memLbl->setStyleSheet(QStringLiteral("font-size: 12px; color: %1;").arg(m_palette.brandText));
        mid->addWidget(nameLbl);
        mid->addWidget(memLbl);
        top->addLayout(mid, 1);

        auto *btnEdit = new QPushButton(QStringLiteral("配置/记忆"));
        btnEdit->setProperty("variant", QStringLiteral("pill"));
        connect(btnEdit, &QPushButton::clicked, this, [this, card]() { openEditor(card); });
        auto *btnChat = new QPushButton(QStringLiteral("对话"));
        btnChat->setProperty("variant", QStringLiteral("primary"));
        connect(btnChat, &QPushButton::clicked, this, [this, cid = card.id]() {
            accept();
            m_onStartChat(cid);
        });
        top->addWidget(btnEdit);
        top->addWidget(btnChat);
        fl->addLayout(top);

        auto *pers = new QLabel(QStringLiteral("性格：") + card.personality);
        pers->setWordWrap(true);
        pers->setStyleSheet(QStringLiteral("font-size: 12.5px; color: %1;").arg(m_palette.labelSecondary));
        auto *persona = new QLabel(QStringLiteral("设定：") + card.persona);
        persona->setWordWrap(true);
        persona->setStyleSheet(QStringLiteral("font-size: 12px; color: %1;").arg(m_palette.labelTertiary));
        fl->addWidget(pers);
        fl->addWidget(persona);
        m_rosterLayout->addWidget(frame);
    }
    m_rosterLayout->addStretch();
}

void CharacterStudioDialog::buildEditorPage() {
    auto *lay = new QVBoxLayout(m_editorPage);
    lay->setContentsMargins(0, 0, 0, 0);
    lay->setSpacing(10);

    auto *top = new QHBoxLayout();
    auto *btnBack = new QPushButton(QStringLiteral("← 返回列表"));
    btnBack->setProperty("variant", QStringLiteral("ghost"));
    connect(btnBack, &QPushButton::clicked, this, [this]() {
        if (m_closeOnBack) reject();
        else {
            refreshRoster();
            m_stack->setCurrentIndex(0);
        }
    });
    m_edTitle = new QLabel(QStringLiteral("编辑角色卡"));
    m_edTitle->setStyleSheet(QStringLiteral("font-size: 16px; font-weight: 700; color: %1;").arg(m_palette.labelPrimary));
    m_btnDelChar = new QPushButton(QStringLiteral("删除"));
    m_btnDelChar->setProperty("variant", QStringLiteral("danger"));
    connect(m_btnDelChar, &QPushButton::clicked, this, &CharacterStudioDialog::handleDeleteCharacter);
    auto *btnSave = new QPushButton(QStringLiteral("保存角色"));
    btnSave->setProperty("variant", QStringLiteral("primary"));
    connect(btnSave, &QPushButton::clicked, this, &CharacterStudioDialog::handleSaveCharacter);
    top->addWidget(btnBack);
    top->addStretch();
    top->addWidget(m_edTitle);
    top->addStretch();
    top->addWidget(m_btnDelChar);
    top->addWidget(btnSave);
    lay->addLayout(top);

    auto *scroll = new QScrollArea();
    scroll->setWidgetResizable(true);
    auto *body = new QWidget();
    auto *bl = new QVBoxLayout(body);
    bl->setContentsMargins(0, 0, 6, 16);
    bl->setSpacing(11);

    // Avatar Card
    auto *avBox = makeStyledBox(
        QStringLiteral("avatarCard"),
        QStringLiteral("background: %1; border: 1px solid %2; border-radius: 14px;").arg(m_palette.cardBg, m_palette.controlBorder));
    auto *avl = new QVBoxLayout(avBox);
    avl->setContentsMargins(12, 12, 12, 12);
    avl->setSpacing(10);

    auto *avTop = new QHBoxLayout();
    m_avatarPreview = new CharacterAvatarWidget(QStringLiteral("角"), CharacterAvatarPreset::InkSword, {}, 56);
    avTop->addWidget(m_avatarPreview);
    auto *avBtns = new QVBoxLayout();
    auto *avLbl = new QLabel(QStringLiteral("角色头像"));
    avLbl->setStyleSheet(QStringLiteral("font-size: 13.5px; font-weight: 700; color: %1;").arg(m_palette.labelPrimary));
    avBtns->addWidget(avLbl);
    auto *avBtnRow = new QHBoxLayout();
    auto *btnPick = new QPushButton(QStringLiteral("🖼️ 从电脑选图"));
    btnPick->setProperty("variant", QStringLiteral("soft"));
    connect(btnPick, &QPushButton::clicked, this, &CharacterStudioDialog::pickAvatarFile);
    m_btnResetAv = new QPushButton(QStringLiteral("恢复预设徽章"));
    m_btnResetAv->setProperty("variant", QStringLiteral("pill"));
    connect(m_btnResetAv, &QPushButton::clicked, this, [this]() {
        m_draftAvatarUri.clear();
        syncAvatarUi();
    });
    avBtnRow->addWidget(btnPick);
    avBtnRow->addWidget(m_btnResetAv);
    avBtnRow->addStretch();
    avBtns->addLayout(avBtnRow);
    avTop->addLayout(avBtns, 1);
    avl->addLayout(avTop);

    auto *presetGrid = new QGridLayout();
    presetGrid->setSpacing(6);
    const auto &presets = allAvatarPresets();
    for (int i = 0; i < presets.size(); ++i) {
        const auto &meta = presets[i];
        auto *b = new QPushButton(meta.emoji + QLatin1Char(' ') + meta.labelZh);
        b->setCheckable(true);
        b->setProperty("variant", QStringLiteral("chip"));
        connect(b, &QPushButton::clicked, this, [this, pr = meta.preset]() {
            m_draftAvatarUri.clear();
            m_draftPreset = pr;
            syncAvatarUi();
        });
        m_presetBtns.insert(meta.preset, b);
        presetGrid->addWidget(b, i / 4, i % 4);
    }
    avl->addLayout(presetGrid);
    bl->addWidget(avBox);

    bl->addWidget(new QLabel(QStringLiteral("角色名称（必填）")));
    m_inName = new QLineEdit();
    m_inName->setPlaceholderText(QStringLiteral("例如：沈清河"));
    bl->addWidget(m_inName);

    bl->addWidget(new QLabel(QStringLiteral("别名 / 触发称呼（选填，顿号分隔）")));
    m_inAliases = new QLineEdit();
    m_inAliases->setPlaceholderText(QStringLiteral("例如：沈帅、沈大人、不良帅"));
    bl->addWidget(m_inAliases);

    bl->addWidget(new QLabel(QStringLiteral("角色性格（性格特征、说话语气、口癖习惯）")));
    m_inPersonality = new QTextEdit();
    m_inPersonality->setPlaceholderText(QStringLiteral("描述角色的性格底色、说话长短节奏、标志性小动作或口头禅…"));
    m_inPersonality->setFixedHeight(84);
    bl->addWidget(m_inPersonality);

    bl->addWidget(new QLabel(QStringLiteral("角色设定（身世背景、能力定位、行为底线）")));
    m_inPersona = new QTextEdit();
    m_inPersona->setPlaceholderText(QStringLiteral("描述角色的身份来历、人际关系与核心行为动机…"));
    m_inPersona->setFixedHeight(92);
    bl->addWidget(m_inPersona);

    // Memories Section
    auto *memBox = makeStyledBox(
        QStringLiteral("memSectionCard"),
        QStringLiteral("background: %1; border: 1px solid %2; border-radius: 14px;").arg(m_palette.cardBg, m_palette.controlBorder));
    auto *ml = new QVBoxLayout(memBox);
    ml->setContentsMargins(12, 12, 12, 12);
    ml->setSpacing(8);

    auto *mhdr = new QHBoxLayout();
    auto *mcol = new QVBoxLayout();
    m_memHeaderLbl = new QLabel(QStringLiteral("角色记忆（0 条）"));
    m_memHeaderLbl->setStyleSheet(QStringLiteral("font-size: 14.5px; font-weight: 700; color: %1;").arg(m_palette.labelPrimary));
    auto *msub = new QLabel(QStringLiteral("常驻记忆每次必带；普通记忆由本地 FTS4 引擎按需检索唤醒"));
    msub->setStyleSheet(QStringLiteral("font-size: 11.5px; color: %1;").arg(m_palette.labelSecondary));
    mcol->addWidget(m_memHeaderLbl);
    mcol->addWidget(msub);
    mhdr->addLayout(mcol, 1);

    m_btnExtractMem = new QPushButton(QStringLiteral("✨ 从当前会话提炼"));
    m_btnExtractMem->setProperty("variant", QStringLiteral("primary"));
    connect(m_btnExtractMem, &QPushButton::clicked, this, [this]() {
        if (!m_editingCardId.isEmpty() && !m_isNewCard) {
            m_onExtractMemories(m_editingCardId);
            refreshMemoryList();
        }
    });
    mhdr->addWidget(m_btnExtractMem);
    ml->addLayout(mhdr);

    auto *addBox = makeStyledBox(
        QStringLiteral("addMemCard"),
        QStringLiteral("background: %1; border: 1px solid %2; border-radius: 10px;").arg(m_palette.cardSubtle, m_palette.controlBorder));
    auto *addL = new QVBoxLayout(addBox);
    addL->setContentsMargins(10, 8, 10, 8);
    addL->setSpacing(6);
    m_inMemContent = new QTextEdit();
    m_inMemContent->setPlaceholderText(QStringLiteral("新增角色关键记忆，例如：曾答应在长安雪夜与主角共饮梨花白…"));
    m_inMemContent->setFixedHeight(60);
    addL->addWidget(m_inMemContent);

    auto *kwRow = new QHBoxLayout();
    m_inMemKws = new QLineEdit();
    m_inMemKws->setPlaceholderText(QStringLiteral("检索关键词（顿号分隔）"));
    m_chkMemPinned = new QCheckBox(QStringLiteral("常驻核心"));
    auto *btnAddMem = new QPushButton(QStringLiteral("添加记忆"));
    btnAddMem->setProperty("variant", QStringLiteral("primary"));
    connect(btnAddMem, &QPushButton::clicked, this, &CharacterStudioDialog::handleAddMemory);
    kwRow->addWidget(m_inMemKws, 1);
    kwRow->addWidget(m_chkMemPinned);
    kwRow->addWidget(btnAddMem);
    addL->addLayout(kwRow);
    ml->addWidget(addBox);

    m_memListLayout = new QVBoxLayout();
    m_memListLayout->setSpacing(6);
    ml->addLayout(m_memListLayout);
    bl->addWidget(memBox);

    scroll->setWidget(body);
    lay->addWidget(scroll, 1);
}

void CharacterStudioDialog::openEditor(const std::optional<CharacterCard> &card) {
    m_isNewCard = !card.has_value();
    if (!card.has_value()) {
        m_editingCardId = newId();
        m_edTitle->setText(QStringLiteral("创建角色卡"));
        m_btnDelChar->setVisible(false);
        m_draftPreset = CharacterAvatarPreset::InkSword;
        m_draftAvatarUri.clear();
        m_inName->clear();
        m_inAliases->clear();
        m_inPersonality->clear();
        m_inPersona->clear();
        m_localNewMemories.clear();
    } else {
        m_editingCardId = card->id;
        m_edTitle->setText(QStringLiteral("编辑角色卡 · %1").arg(card->name));
        m_btnDelChar->setVisible(true);
        m_draftPreset = card->avatarPreset;
        m_draftAvatarUri = card->avatarUri;
        m_inName->setText(card->name);
        m_inAliases->setText(card->aliases.join(QStringLiteral("、")));
        m_inPersonality->setPlainText(card->personality);
        m_inPersona->setPlainText(card->persona);
        m_localNewMemories = card->memories;
    }
    syncAvatarUi();
    refreshMemoryList();
    m_stack->setCurrentIndex(1);
}

void CharacterStudioDialog::syncAvatarUi() {
    m_avatarPreview->setAvatar(m_inName->text().trimmed().isEmpty() ? QStringLiteral("角") : m_inName->text().trimmed(),
                               m_draftPreset, m_draftAvatarUri);
    m_btnResetAv->setVisible(!m_draftAvatarUri.isEmpty());
    for (auto it = m_presetBtns.begin(); it != m_presetBtns.end(); ++it) {
        it.value()->setChecked(m_draftAvatarUri.isEmpty() && it.key() == m_draftPreset);
    }
}

bool CharacterStudioDialog::selectAvatarFile(const QString &sourcePath) {
    if (sourcePath.trimmed().isEmpty()) return false;
    const QFileInfo info(sourcePath);
    if (!info.exists() || !info.isFile() || !info.isReadable()) {
        QMessageBox::warning(this, QStringLiteral("导入失败"), QStringLiteral("无法读取所选图片文件。"));
        return false;
    }
    m_draftAvatarUri = info.absoluteFilePath();
    syncAvatarUi();
    return true;
}

void CharacterStudioDialog::pickAvatarFile() {
    const QString src = QFileDialog::getOpenFileName(
        this, QStringLiteral("选择角色头像图片"), {}, QStringLiteral("图片 (*.png *.jpg *.jpeg *.webp *.bmp)"));
    if (src.isEmpty()) return;
    selectAvatarFile(src);
}

QList<CharacterMemoryEntry> CharacterStudioDialog::displayedMemories() const {
    if (m_isNewCard) return m_localNewMemories;
    const auto live = m_getState().characterById(m_editingCardId);
    return live.has_value() ? live->memories : m_localNewMemories;
}

void CharacterStudioDialog::refreshMemoryList() {
    clearLayout(m_memListLayout);
    const auto mems = displayedMemories();
    m_memHeaderLbl->setText(QStringLiteral("角色记忆（%1 条）").arg(mems.size()));
    const bool extracting = m_getState().extractingMemoryCharacterId == m_editingCardId;
    m_btnExtractMem->setVisible(!m_isNewCard && m_hasActiveSessionMessages);
    m_btnExtractMem->setEnabled(!extracting);
    m_btnExtractMem->setText(extracting ? QStringLiteral("提炼中…") : QStringLiteral("✨ 从当前会话提炼"));

    for (const auto &mem : mems) {
        auto *item = makeStyledBox(
            QStringLiteral("memItemCard"),
            QStringLiteral("background: %1; border: 1px solid %2; border-radius: 10px;").arg(m_palette.cardSubtle, m_palette.controlBorder));
        auto *il = new QVBoxLayout(item);
        il->setContentsMargins(10, 8, 10, 8);
        il->setSpacing(4);

        auto *top = new QHBoxLayout();
        auto *pinBtn = new QPushButton(mem.isPinned ? QStringLiteral("📌 常驻核心记忆") : QStringLiteral("🔎 FTS4 按需唤醒记忆"));
        pinBtn->setProperty("variant", mem.isPinned ? QStringLiteral("soft") : QStringLiteral("ghost"));
        connect(pinBtn, &QPushButton::clicked, this, [this, mem]() { toggleMemoryPin(mem); });
        top->addWidget(pinBtn);
        top->addStretch();

        auto *editBtn = new QPushButton(QStringLiteral("编辑"));
        editBtn->setProperty("variant", QStringLiteral("ghost"));
        connect(editBtn, &QPushButton::clicked, this, [this, mem]() { editMemoryDialog(mem); });
        auto *delBtn = new QPushButton(QStringLiteral("删除"));
        delBtn->setProperty("variant", QStringLiteral("ghost"));
        delBtn->setStyleSheet(QStringLiteral("color: %1;").arg(m_palette.error));
        connect(delBtn, &QPushButton::clicked, this, [this, mid = mem.id]() { deleteMemory(mid); });
        top->addWidget(editBtn);
        top->addWidget(delBtn);
        il->addLayout(top);

        auto *body = new QLabel(mem.content);
        body->setWordWrap(true);
        body->setStyleSheet(QStringLiteral("font-size: 13px; color: %1;").arg(m_palette.labelPrimary));
        il->addWidget(body);

        if (!mem.keywords.isEmpty()) {
            auto *kw = new QLabel(QStringLiteral("关键词：") + mem.keywords.join(QStringLiteral(" · ")));
            kw->setStyleSheet(QStringLiteral("font-size: 11px; color: %1;").arg(m_palette.labelTertiary));
            il->addWidget(kw);
        }
        m_memListLayout->addWidget(item);
    }
}

void CharacterStudioDialog::handleAddMemory() {
    const QString content = m_inMemContent->toPlainText().trimmed();
    if (content.isEmpty() || m_editingCardId.isEmpty()) return;
    CharacterMemoryEntry entry;
    entry.characterId = m_editingCardId;
    entry.content = content;
    entry.keywords = splitTags(m_inMemKws->text());
    entry.isPinned = m_chkMemPinned->isChecked();
    if (m_isNewCard) {
        m_localNewMemories.prepend(entry);
    } else {
        if (!m_onSaveMemory(entry)) return;
    }
    m_inMemContent->clear();
    m_inMemKws->clear();
    refreshMemoryList();
}

void CharacterStudioDialog::toggleMemoryPin(const CharacterMemoryEntry &mem) {
    CharacterMemoryEntry updated = mem;
    updated.isPinned = !mem.isPinned;
    updated.updatedAt = nowMs();
    if (m_isNewCard) {
        for (auto &m : m_localNewMemories) {
            if (m.id == mem.id) m = updated;
        }
    } else {
        if (!m_onSaveMemory(updated)) return;
    }
    refreshMemoryList();
}

void CharacterStudioDialog::editMemoryDialog(const CharacterMemoryEntry &mem) {
    QDialog dlg(this);
    dlg.setWindowTitle(QStringLiteral("修改角色记忆"));
    dlg.setMinimumWidth(420);
    auto *l = new QVBoxLayout(&dlg);
    l->addWidget(new QLabel(QStringLiteral("记忆内容")));
    auto *edC = new QTextEdit(mem.content);
    edC->setFixedHeight(90);
    l->addWidget(edC);
    l->addWidget(new QLabel(QStringLiteral("关键词（顿号分隔）")));
    auto *edK = new QLineEdit(mem.keywords.join(QStringLiteral("、")));
    l->addWidget(edK);
    auto *btns = new QHBoxLayout();
    btns->addStretch();
    auto *bCancel = new QPushButton(QStringLiteral("取消"));
    connect(bCancel, &QPushButton::clicked, &dlg, &QDialog::reject);
    auto *bOk = new QPushButton(QStringLiteral("保存"));
    bOk->setProperty("variant", QStringLiteral("primary"));
    btns->addWidget(bCancel);
    btns->addWidget(bOk);
    l->addLayout(btns);

    connect(bOk, &QPushButton::clicked, &dlg, [this, mem, edC, edK, &dlg]() {
        const QString txt = edC->toPlainText().trimmed();
        if (txt.isEmpty()) return;
        CharacterMemoryEntry updated = mem;
        updated.content = txt;
        updated.keywords = splitTags(edK->text());
        updated.updatedAt = nowMs();
        if (m_isNewCard) {
            for (auto &m : m_localNewMemories) {
                if (m.id == updated.id) m = updated;
            }
        } else {
            if (!m_onSaveMemory(updated)) return;
        }
        dlg.accept();
    });
    if (dlg.exec() == QDialog::Accepted) refreshMemoryList();
}

void CharacterStudioDialog::deleteMemory(const QString &mid) {
    if (m_isNewCard) {
        m_localNewMemories.removeIf([&](const CharacterMemoryEntry &m) { return m.id == mid; });
    } else {
        if (!m_onDeleteMemory(mid)) return;
    }
    refreshMemoryList();
}

void CharacterStudioDialog::handleDeleteCharacter() {
    if (m_editingCardId.isEmpty()) return;
    if (QMessageBox::question(this, QStringLiteral("删除角色"), QStringLiteral("确定删除该角色卡及其全部角色记忆？"))
        != QMessageBox::Yes) {
        return;
    }
    const auto existing = m_getState().characterById(m_editingCardId);
    const QString deletedId = m_editingCardId;
    if (!m_onDeleteCharacter(deletedId)) return;
    if (existing.has_value() && !existing->avatarUri.isEmpty()) {
        removeUnreferencedManagedAvatar(m_avatarsDir, existing->avatarUri, m_getState().characters, deletedId);
    }
    if (m_closeOnBack) accept();
    else {
        refreshRoster();
        m_stack->setCurrentIndex(0);
    }
}

void CharacterStudioDialog::handleSaveCharacter() {
    const QString name = m_inName->text().trimmed();
    if (name.isEmpty()) {
        QMessageBox::information(this, QStringLiteral("提示"), QStringLiteral("请先填写角色名称。"));
        return;
    }
    const auto existing = m_getState().characterById(m_editingCardId);
    QString finalAvatarUri = m_draftAvatarUri.trimmed();
    QString newlyCopiedAvatar;
    if (!finalAvatarUri.isEmpty() && !isManagedAvatarFile(m_avatarsDir, finalAvatarUri)) {
        QDir().mkpath(m_avatarsDir);
        const QFileInfo srcInfo(finalAvatarUri);
        const QString ext = srcInfo.suffix().isEmpty() ? QStringLiteral("jpg") : srcInfo.suffix();
        const QString dest = QDir(m_avatarsDir).filePath(QStringLiteral("char_%1.%2").arg(newId(), ext));
        if (!QFile::copy(finalAvatarUri, dest)) {
            QMessageBox::warning(this, QStringLiteral("导入失败"), QStringLiteral("无法复制所选图片文件。"));
            return;
        }
        newlyCopiedAvatar = dest;
        finalAvatarUri = dest;
    }

    CharacterCard card;
    card.id = m_editingCardId.isEmpty() ? newId() : m_editingCardId;
    card.name = name;
    card.aliases = splitTags(m_inAliases->text());
    card.avatarPreset = m_draftPreset;
    card.avatarUri = finalAvatarUri;
    card.personality = m_inPersonality->toPlainText().trimmed();
    card.persona = m_inPersona->toPlainText().trimmed();
    card.memories = displayedMemories();
    card.createdAt = existing.has_value() ? existing->createdAt : nowMs();
    card.updatedAt = nowMs();

    if (!m_onSaveCharacter(card, m_attachGroupId)) {
        if (!newlyCopiedAvatar.isEmpty()) {
            QFile::remove(newlyCopiedAvatar);
        }
        return;
    }
    m_draftAvatarUri = finalAvatarUri;
    if (existing.has_value() && !existing->avatarUri.isEmpty() && existing->avatarUri != finalAvatarUri) {
        removeUnreferencedManagedAvatar(m_avatarsDir, existing->avatarUri, m_getState().characters, card.id);
    }
    if (m_closeOnBack) accept();
    else {
        refreshRoster();
        m_stack->setCurrentIndex(0);
    }
}

// ============================================================================
// 3. CreationGroupWorldbookDialog (3 Tabs + Live FTS4 Sandbox)
// ============================================================================

CreationGroupWorldbookDialog::CreationGroupWorldbookDialog(
    const NuwaPalette &palette,
    const std::function<const CreationStudioState &()> &getState,
    const std::optional<CreationGroup> &initialGroup,
    const std::function<bool(const CreationGroup &)> &onSaveGroup,
    const std::function<bool(const QString &)> &onDeleteGroup,
    const std::function<bool(const WorldbookEntry &)> &onSaveWorldbookEntry,
    const std::function<bool(const QString &)> &onDeleteWorldbookEntry,
    const std::function<void(const QString &)> &onCreateCharForGroup,
    const std::function<void(const QString &)> &onStartCreationSession,
    const std::function<KnowledgeRetrievalResult(const QString &, const QString &, const QString &)> &onPreviewKnowledge,
    QWidget *parent)
    : QDialog(parent)
    , m_palette(palette)
    , m_getState(getState)
    , m_onSaveGroup(onSaveGroup)
    , m_onDeleteGroup(onDeleteGroup)
    , m_onSaveWorldbookEntry(onSaveWorldbookEntry)
    , m_onDeleteWorldbookEntry(onDeleteWorldbookEntry)
    , m_onCreateCharForGroup(onCreateCharForGroup)
    , m_onStartCreationSession(onStartCreationSession)
    , m_onPreviewKnowledge(onPreviewKnowledge)
    , m_isNewGroup(!initialGroup.has_value())
    , m_groupId(initialGroup.has_value() ? initialGroup->id : newId()) {
    if (initialGroup.has_value()) {
        for (const auto &cid : initialGroup->characterIds) m_selectedCharIds.insert(cid);
    } else {
        for (const auto &c : getState().characters) m_selectedCharIds.insert(c.id);
    }

    setWindowTitle(initialGroup.has_value() ? initialGroup->name : QStringLiteral("新建「创作」会话分组"));
    resize(740, 760);
    setObjectName(QStringLiteral("wbDialog"));
    setStyleSheet(QStringLiteral("#wbDialog { background: %1; }").arg(palette.sheetBg));

    auto *root = new QVBoxLayout(this);
    root->setContentsMargins(16, 14, 16, 14);
    root->setSpacing(10);

    auto *hdr = new QHBoxLayout();
    auto *tcol = new QVBoxLayout();
    m_hdrTitle = new QLabel(initialGroup.has_value() ? initialGroup->name : QStringLiteral("新建「创作」会话分组"));
    m_hdrTitle->setStyleSheet(QStringLiteral("font-size: 17.5px; font-weight: 700; color: %1;").arg(palette.labelPrimary));
    auto *t2 = new QLabel(QStringLiteral("配置世界书定义、登场角色与视角隔离权限"));
    t2->setStyleSheet(QStringLiteral("font-size: 12px; color: %1;").arg(palette.labelSecondary));
    tcol->addWidget(m_hdrTitle);
    tcol->addWidget(t2);
    hdr->addLayout(tcol, 1);

    m_btnDelGroup = new QPushButton(QStringLiteral("删除分组"));
    m_btnDelGroup->setProperty("variant", QStringLiteral("danger"));
    connect(m_btnDelGroup, &QPushButton::clicked, this, [this]() {
        if (QMessageBox::question(this, QStringLiteral("删除创作分组"), QStringLiteral("确定删除该创作分组及其全部世界书词条？"))
            == QMessageBox::Yes) {
            if (!m_onDeleteGroup(m_groupId)) return;
            accept();
        }
    });
    m_btnStartSession = new QPushButton(QStringLiteral("✍️ 开启创作会话"));
    m_btnStartSession->setProperty("variant", QStringLiteral("primary"));
    connect(m_btnStartSession, &QPushButton::clicked, this, [this]() {
        accept();
        m_onStartCreationSession(m_groupId);
    });
    hdr->addWidget(m_btnDelGroup);
    hdr->addWidget(m_btnStartSession);
    root->addLayout(hdr);

    m_tabBar = makeStyledBox(QStringLiteral("wbTabBar"), QStringLiteral("background: %1; border-radius: 12px;").arg(palette.controlFill));
    auto *tlay = new QHBoxLayout(m_tabBar);
    tlay->setContentsMargins(3, 3, 3, 3);
    tlay->setSpacing(4);
    const QStringList labels = {QStringLiteral("创作分组与角色"), QStringLiteral("世界书 (0)"), QStringLiteral("🔬 知识库引擎实测")};
    for (int i = 0; i < labels.size(); ++i) {
        auto *b = new QPushButton(labels[i]);
        b->setCheckable(true);
        b->setProperty("variant", QStringLiteral("chip"));
        connect(b, &QPushButton::clicked, this, [this, i]() { switchTab(i); });
        tlay->addWidget(b, 1);
        m_tabBtns.append(b);
    }
    root->addWidget(m_tabBar);

    m_pages = new QStackedWidget();
    root->addWidget(m_pages, 1);

    m_tabGroup = new QWidget();
    buildGroupTab(initialGroup);
    m_pages->addWidget(m_tabGroup);

    m_tabWorldbook = new QStackedWidget();
    buildWorldbookListPage();
    buildWorldbookEditorPage();
    m_pages->addWidget(m_tabWorldbook);

    m_tabSandbox = new QWidget();
    buildSandboxTab();
    m_pages->addWidget(m_tabSandbox);

    syncHeaderAndTabs();
    switchTab(m_isNewGroup ? 0 : 1);
}

void CreationGroupWorldbookDialog::refreshExternal() {
    const auto live = m_getState().groupById(m_groupId);
    if (live.has_value()) {
        m_selectedCharIds.clear();
        for (const auto &cid : live->characterIds) m_selectedCharIds.insert(cid);
    }
    syncHeaderAndTabs();
    refreshCastPicker();
    refreshWorldbookList();
    if (m_pages->currentIndex() == 2) {
        refreshSandboxPerspectives();
        refreshSandbox();
    }
}

void CreationGroupWorldbookDialog::syncHeaderAndTabs() {
    const auto live = m_getState().groupById(m_groupId);
    const auto entries = m_getState().worldbookByGroupId.value(m_groupId);
    m_btnDelGroup->setVisible(live.has_value());
    m_btnStartSession->setVisible(live.has_value());
    m_tabBar->setVisible(live.has_value());
    m_tabBtns[1]->setText(QStringLiteral("世界书 (%1)").arg(entries.size()));
    if (live.has_value()) {
        m_hdrTitle->setText(live->name);
        setWindowTitle(live->name);
    }
}

void CreationGroupWorldbookDialog::switchTab(int idx) {
    for (int i = 0; i < m_tabBtns.size(); ++i) m_tabBtns[i]->setChecked(i == idx);
    m_pages->setCurrentIndex(idx);
    if (idx == 0) {
        refreshCastPicker();
    } else if (idx == 1) {
        m_tabWorldbook->setCurrentIndex(0);
        refreshWorldbookList();
    } else if (idx == 2) {
        refreshSandboxPerspectives();
        refreshSandbox();
    }
}

void CreationGroupWorldbookDialog::buildGroupTab(const std::optional<CreationGroup> &initialGroup) {
    auto *lay = new QVBoxLayout(m_tabGroup);
    lay->setContentsMargins(0, 4, 0, 0);
    auto *scroll = new QScrollArea();
    scroll->setWidgetResizable(true);
    auto *body = new QWidget();
    auto *bl = new QVBoxLayout(body);
    bl->setContentsMargins(0, 0, 6, 12);
    bl->setSpacing(10);

    bl->addWidget(new QLabel(QStringLiteral("创作分组名称（必填）")));
    m_inGroupName = new QLineEdit(initialGroup.has_value() ? initialGroup->name : QString());
    m_inGroupName->setPlaceholderText(QStringLiteral("例如：《长安夜雨 · 诡案录》"));
    bl->addWidget(m_inGroupName);

    bl->addWidget(new QLabel(QStringLiteral("世界观基调 / 创作企划简介")));
    m_inGroupDesc = new QTextEdit(initialGroup.has_value() ? initialGroup->description : QString());
    m_inGroupDesc->setPlaceholderText(QStringLiteral("简述故事时代背景、核心冲突或文风基调…"));
    m_inGroupDesc->setFixedHeight(80);
    bl->addWidget(m_inGroupDesc);

    auto *castHdr = new QHBoxLayout();
    auto *clbl = new QLabel(QStringLiteral("挂载至本创作分组的角色接口"));
    clbl->setStyleSheet(QStringLiteral("font-size: 14px; font-weight: 700; color: %1;").arg(m_palette.labelPrimary));
    auto *btnNewChar = new QPushButton(QStringLiteral("+ 新建角色卡"));
    btnNewChar->setProperty("variant", QStringLiteral("soft"));
    connect(btnNewChar, &QPushButton::clicked, this, [this]() {
        if (!m_getState().groupById(m_groupId).has_value() && !saveGroupNow()) return;
        m_onCreateCharForGroup(m_groupId);
    });
    castHdr->addWidget(clbl);
    castHdr->addStretch();
    castHdr->addWidget(btnNewChar);
    bl->addLayout(castHdr);

    m_castPickerLayout = new QVBoxLayout();
    m_castPickerLayout->setSpacing(6);
    bl->addLayout(m_castPickerLayout);

    m_btnSaveGroup = new QPushButton(m_isNewGroup ? QStringLiteral("创建创作分组并进入世界书配置") : QStringLiteral("保存分组设置"));
    m_btnSaveGroup->setProperty("variant", QStringLiteral("primary"));
    connect(m_btnSaveGroup, &QPushButton::clicked, this, [this]() {
        const bool wasNew = !m_getState().groupById(m_groupId).has_value();
        if (saveGroupNow() && wasNew) switchTab(1);
    });
    bl->addWidget(m_btnSaveGroup);
    bl->addStretch();

    scroll->setWidget(body);
    lay->addWidget(scroll);
}

void CreationGroupWorldbookDialog::refreshCastPicker() {
    clearLayout(m_castPickerLayout);
    const auto &chars = m_getState().characters;
    if (chars.isEmpty()) {
        auto *lbl = new QLabel(QStringLiteral("暂无角色卡，保存分组后可随时新建角色并挂载。"));
        lbl->setStyleSheet(QStringLiteral("font-size: 12.5px; color: %1;").arg(m_palette.labelTertiary));
        m_castPickerLayout->addWidget(lbl);
        return;
    }

    for (const auto &c : chars) {
        const bool checked = m_selectedCharIds.contains(c.id);
        auto *row = makeStyledBox(
            QStringLiteral("castPickerCard"),
            QStringLiteral("background: %1; border: 1px solid %2; border-radius: 12px;")
                .arg(checked ? m_palette.brandSoft : m_palette.cardBg, checked ? m_palette.brand : m_palette.controlBorder));
        auto *rl = new QHBoxLayout(row);
        rl->setContentsMargins(10, 8, 10, 8);
        rl->setSpacing(10);
        auto *chk = new QCheckBox();
        chk->setChecked(checked);
        connect(chk, &QCheckBox::toggled, this, [this, cid = c.id](bool on) {
            if (on) m_selectedCharIds.insert(cid);
            else m_selectedCharIds.remove(cid);
            refreshCastPicker();
        });
        rl->addWidget(chk);
        rl->addWidget(new CharacterAvatarWidget(c.name, c.avatarPreset, c.avatarUri, 34));
        auto *info = new QVBoxLayout();
        auto *nl = new QLabel(c.name);
        nl->setStyleSheet(QStringLiteral("font-size: 13.5px; font-weight: 700; color: %1;").arg(m_palette.labelPrimary));
        auto *pl = new QLabel(c.personality.left(55) + (c.personality.size() > 55 ? QStringLiteral("…") : QString()));
        pl->setStyleSheet(QStringLiteral("font-size: 12px; color: %1;").arg(m_palette.labelSecondary));
        info->addWidget(nl);
        info->addWidget(pl);
        rl->addLayout(info, 1);
        m_castPickerLayout->addWidget(row);
    }
}

bool CreationGroupWorldbookDialog::saveGroupNow() {
    const QString name = m_inGroupName->text().trimmed();
    if (name.isEmpty()) {
        QMessageBox::information(this, QStringLiteral("提示"), QStringLiteral("请先填写创作分组名称。"));
        return false;
    }
    const auto live = m_getState().groupById(m_groupId);
    CreationGroup group;
    group.id = m_groupId;
    group.name = name;
    group.description = m_inGroupDesc->toPlainText().trimmed();
    group.characterIds = QStringList(m_selectedCharIds.begin(), m_selectedCharIds.end());
    group.createdAt = live.has_value() ? live->createdAt : nowMs();
    group.updatedAt = nowMs();
    if (!m_onSaveGroup(group)) return false;
    syncHeaderAndTabs();
    m_btnSaveGroup->setText(QStringLiteral("保存分组设置"));
    return true;
}

void CreationGroupWorldbookDialog::buildWorldbookListPage() {
    auto *page = new QWidget();
    auto *lay = new QVBoxLayout(page);
    lay->setContentsMargins(0, 4, 0, 0);
    lay->setSpacing(8);

    auto *bar = new QHBoxLayout();
    m_wbCountLbl = new QLabel(QStringLiteral("共 0 条设定（已接入本地 FTS4 倒排索引）"));
    m_wbCountLbl->setStyleSheet(QStringLiteral("font-size: 12.5px; color: %1;").arg(m_palette.labelSecondary));
    auto *btnAdd = new QPushButton(QStringLiteral("+ 新增词条"));
    btnAdd->setProperty("variant", QStringLiteral("primary"));
    connect(btnAdd, &QPushButton::clicked, this, [this]() { openLoreEditor(std::nullopt); });
    bar->addWidget(m_wbCountLbl);
    bar->addStretch();
    bar->addWidget(btnAdd);
    lay->addLayout(bar);

    auto *scroll = new QScrollArea();
    scroll->setWidgetResizable(true);
    auto *cont = new QWidget();
    m_wbListLayout = new QVBoxLayout(cont);
    m_wbListLayout->setContentsMargins(0, 0, 6, 12);
    m_wbListLayout->setSpacing(8);
    scroll->setWidget(cont);
    lay->addWidget(scroll, 1);
    m_tabWorldbook->addWidget(page);
}

void CreationGroupWorldbookDialog::refreshWorldbookList() {
    clearLayout(m_wbListLayout);
    const auto entries = m_getState().worldbookByGroupId.value(m_groupId);
    m_wbCountLbl->setText(QStringLiteral("共 %1 条设定（已接入本地 FTS4 倒排索引）").arg(entries.size()));
    m_tabBtns[1]->setText(QStringLiteral("世界书 (%1)").arg(entries.size()));

    if (entries.isEmpty()) {
        auto *lbl = new QLabel(QStringLiteral("暂无世界书词条，点击右上角「+ 新增词条」编写世界观法则、关键道具或导演伏笔。"));
        lbl->setAlignment(Qt::AlignCenter);
        lbl->setStyleSheet(QStringLiteral("color: %1; padding: 36px;").arg(m_palette.labelTertiary));
        m_wbListLayout->addWidget(lbl);
        m_wbListLayout->addStretch();
        return;
    }

    for (const auto &entry : entries) {
        auto *card = makeStyledBox(
            QStringLiteral("loreEntryCard"),
            QStringLiteral("background: %1; border: 1px solid %2; border-radius: 14px;").arg(m_palette.cardBg, m_palette.controlBorder));
        auto *cl = new QVBoxLayout(card);
        cl->setContentsMargins(12, 10, 12, 10);
        cl->setSpacing(5);

        auto *top = new QHBoxLayout();
        auto *cat = new QLabel(entry.category);
        cat->setStyleSheet(
            QStringLiteral("background: %1; color: %2; font-size: 11px; font-weight: 700; padding: 2px 7px; border-radius: 6px;")
                .arg(m_palette.brandSoft, m_palette.brandText));
        auto *title = new QLabel(entry.title);
        title->setStyleSheet(QStringLiteral("font-size: 14px; font-weight: 700; color: %1;").arg(m_palette.labelPrimary));
        top->addWidget(cat);
        top->addWidget(title, 1);

        auto *btnEdit = new QPushButton(QStringLiteral("编辑"));
        btnEdit->setProperty("variant", QStringLiteral("ghost"));
        connect(btnEdit, &QPushButton::clicked, this, [this, entry]() { openLoreEditor(entry); });
        auto *btnDel = new QPushButton(QStringLiteral("删除"));
        btnDel->setProperty("variant", QStringLiteral("ghost"));
        btnDel->setStyleSheet(QStringLiteral("color: %1;").arg(m_palette.error));
        connect(btnDel, &QPushButton::clicked, this, [this, eid = entry.id]() {
            if (!m_onDeleteWorldbookEntry(eid)) return;
            refreshWorldbookList();
        });
        top->addWidget(btnEdit);
        top->addWidget(btnDel);
        cl->addLayout(top);

        QString metaTxt = loreActivationLabel(entry.activationMode) + QStringLiteral(" · ") + loreVisibilityLabel(entry.visibilityScope);
        if (!entry.keywords.isEmpty()) metaTxt += QStringLiteral(" · 触发词：") + entry.keywords.join(QStringLiteral("、"));
        auto *meta = new QLabel(metaTxt);
        meta->setWordWrap(true);
        meta->setStyleSheet(QStringLiteral("font-size: 11.5px; color: %1;").arg(m_palette.labelTertiary));
        auto *body = new QLabel(entry.content);
        body->setWordWrap(true);
        body->setStyleSheet(QStringLiteral("font-size: 12.5px; color: %1;").arg(m_palette.labelSecondary));
        cl->addWidget(meta);
        cl->addWidget(body);
        m_wbListLayout->addWidget(card);
    }
    m_wbListLayout->addStretch();
}

void CreationGroupWorldbookDialog::buildWorldbookEditorPage() {
    auto *page = new QWidget();
    auto *lay = new QVBoxLayout(page);
    lay->setContentsMargins(0, 4, 0, 0);
    lay->setSpacing(8);

    auto *bar = new QHBoxLayout();
    auto *btnCancel = new QPushButton(QStringLiteral("取消"));
    btnCancel->setProperty("variant", QStringLiteral("ghost"));
    connect(btnCancel, &QPushButton::clicked, this, [this]() { m_tabWorldbook->setCurrentIndex(0); });
    m_loreEdTitle = new QLabel(QStringLiteral("新增世界书设定"));
    m_loreEdTitle->setStyleSheet(QStringLiteral("font-size: 15px; font-weight: 700; color: %1;").arg(m_palette.labelPrimary));
    auto *btnSave = new QPushButton(QStringLiteral("保存词条"));
    btnSave->setProperty("variant", QStringLiteral("primary"));
    connect(btnSave, &QPushButton::clicked, this, &CreationGroupWorldbookDialog::saveLoreEditor);
    bar->addWidget(btnCancel);
    bar->addStretch();
    bar->addWidget(m_loreEdTitle);
    bar->addStretch();
    bar->addWidget(btnSave);
    lay->addLayout(bar);

    auto *scroll = new QScrollArea();
    scroll->setWidgetResizable(true);
    auto *body = new QWidget();
    auto *bl = new QVBoxLayout(body);
    bl->setContentsMargins(0, 0, 6, 12);
    bl->setSpacing(10);

    auto *r1 = new QHBoxLayout();
    m_inLoreTitle = new QLineEdit();
    m_inLoreTitle->setPlaceholderText(QStringLiteral("词条标题"));
    m_inLoreCat = new QLineEdit(QStringLiteral("设定"));
    m_inLoreCat->setPlaceholderText(QStringLiteral("分类"));
    r1->addWidget(m_inLoreTitle, 2);
    r1->addWidget(m_inLoreCat, 1);
    bl->addLayout(r1);

    bl->addWidget(new QLabel(QStringLiteral("触发与装载策略")));
    auto *actGrp = new QButtonGroup(this);
    auto *actRow = new QHBoxLayout();
    for (auto mode : {LoreActivationMode::Always, LoreActivationMode::Keyword, LoreActivationMode::ManualOnly}) {
        auto *b = new QPushButton(loreActivationLabel(mode));
        b->setCheckable(true);
        b->setProperty("variant", QStringLiteral("chip"));
        b->setToolTip(loreActivationDesc(mode));
        actGrp->addButton(b);
        m_actBtns.insert(mode, b);
        connect(b, &QPushButton::clicked, this, &CreationGroupWorldbookDialog::syncLoreEditorVisibility);
        actRow->addWidget(b);
    }
    bl->addLayout(actRow);

    m_lblLoreKws = new QLabel(QStringLiteral("触发关键词 / 别名（顿号分隔）"));
    m_inLoreKws = new QLineEdit();
    m_inLoreKws->setPlaceholderText(QStringLiteral("例如：青鸾、残玉、大明宫地库"));
    bl->addWidget(m_lblLoreKws);
    bl->addWidget(m_inLoreKws);

    bl->addWidget(new QLabel(QStringLiteral("角色知情权限（信息迷雾隔离）")));
    auto *visGrp = new QButtonGroup(this);
    auto *visRow = new QHBoxLayout();
    for (auto scope : {LoreVisibilityScope::AllCharacters, LoreVisibilityScope::SpecificCharacters, LoreVisibilityScope::DirectorOnly}) {
        auto *b = new QPushButton(loreVisibilityLabel(scope));
        b->setCheckable(true);
        b->setProperty("variant", QStringLiteral("chip"));
        b->setToolTip(loreVisibilityDesc(scope));
        visGrp->addButton(b);
        m_visBtns.insert(scope, b);
        connect(b, &QPushButton::clicked, this, &CreationGroupWorldbookDialog::syncLoreEditorVisibility);
        visRow->addWidget(b);
    }
    bl->addLayout(visRow);

    m_allowedCharsContainer = new QWidget();
    m_allowedCharsLayout = new QHBoxLayout(m_allowedCharsContainer);
    m_allowedCharsLayout->setContentsMargins(0, 0, 0, 0);
    bl->addWidget(m_allowedCharsContainer);

    bl->addWidget(new QLabel(QStringLiteral("世界书设定正文")));
    m_inLoreContent = new QTextEdit();
    m_inLoreContent->setPlaceholderText(QStringLiteral("输入该设定的具体规则、背景渊源或隐藏伏笔…"));
    m_inLoreContent->setMinimumHeight(140);
    bl->addWidget(m_inLoreContent);
    bl->addStretch();

    scroll->setWidget(body);
    lay->addWidget(scroll, 1);
    m_tabWorldbook->addWidget(page);
}

void CreationGroupWorldbookDialog::openLoreEditor(const std::optional<WorldbookEntry> &entry) {
    m_editingLore = entry;
    m_loreEdTitle->setText(entry.has_value() ? QStringLiteral("编辑世界书设定") : QStringLiteral("新增世界书设定"));
    m_inLoreTitle->setText(entry.has_value() ? entry->title : QString());
    m_inLoreCat->setText(entry.has_value() ? entry->category : QStringLiteral("设定"));
    m_inLoreKws->setText(entry.has_value() ? entry->keywords.join(QStringLiteral("、")) : QString());
    m_inLoreContent->setPlainText(entry.has_value() ? entry->content : QString());

    m_actBtns[entry.has_value() ? entry->activationMode : LoreActivationMode::Keyword]->setChecked(true);
    m_visBtns[entry.has_value() ? entry->visibilityScope : LoreVisibilityScope::AllCharacters]->setChecked(true);

    clearLayout(m_allowedCharsLayout);
    m_allowedCharChecks.clear();
    QSet<QString> allowed;
    if (entry.has_value()) {
        for (const auto &cid : entry->allowedCharacterIds) allowed.insert(cid);
    }
    for (const auto &c : m_getState().characters) {
        auto *chk = new QCheckBox(c.name);
        chk->setChecked(allowed.contains(c.id));
        m_allowedCharChecks.insert(c.id, chk);
        m_allowedCharsLayout->addWidget(chk);
    }
    m_allowedCharsLayout->addStretch();

    syncLoreEditorVisibility();
    m_tabWorldbook->setCurrentIndex(1);
}

LoreActivationMode CreationGroupWorldbookDialog::selectedActivationMode() const {
    for (auto it = m_actBtns.begin(); it != m_actBtns.end(); ++it) {
        if (it.value()->isChecked()) return it.key();
    }
    return LoreActivationMode::Keyword;
}

LoreVisibilityScope CreationGroupWorldbookDialog::selectedVisibilityScope() const {
    for (auto it = m_visBtns.begin(); it != m_visBtns.end(); ++it) {
        if (it.value()->isChecked()) return it.key();
    }
    return LoreVisibilityScope::AllCharacters;
}

void CreationGroupWorldbookDialog::syncLoreEditorVisibility() {
    const bool showKws = selectedActivationMode() != LoreActivationMode::Always;
    m_lblLoreKws->setVisible(showKws);
    m_inLoreKws->setVisible(showKws);
    m_allowedCharsContainer->setVisible(selectedVisibilityScope() == LoreVisibilityScope::SpecificCharacters);
}

void CreationGroupWorldbookDialog::saveLoreEditor() {
    const QString title = m_inLoreTitle->text().trimmed();
    const QString content = m_inLoreContent->toPlainText().trimmed();
    if (title.isEmpty() || content.isEmpty()) {
        QMessageBox::information(this, QStringLiteral("提示"), QStringLiteral("请填写词条标题与设定正文。"));
        return;
    }
    QStringList allowed;
    for (auto it = m_allowedCharChecks.begin(); it != m_allowedCharChecks.end(); ++it) {
        if (it.value()->isChecked()) allowed.append(it.key());
    }
    WorldbookEntry entry;
    entry.id = m_editingLore.has_value() ? m_editingLore->id : newId();
    entry.groupId = m_groupId;
    entry.title = title;
    entry.category = m_inLoreCat->text().trimmed().isEmpty() ? QStringLiteral("设定") : m_inLoreCat->text().trimmed();
    entry.content = content;
    entry.keywords = splitTags(m_inLoreKws->text());
    entry.activationMode = selectedActivationMode();
    entry.visibilityScope = selectedVisibilityScope();
    entry.allowedCharacterIds = allowed;
    entry.priority = m_editingLore.has_value() ? m_editingLore->priority : 70;
    entry.enabled = m_editingLore.has_value() ? m_editingLore->enabled : true;
    entry.createdAt = m_editingLore.has_value() ? m_editingLore->createdAt : nowMs();
    entry.updatedAt = nowMs();

    if (!m_onSaveWorldbookEntry(entry)) return;
    m_tabWorldbook->setCurrentIndex(0);
    refreshWorldbookList();
}

void CreationGroupWorldbookDialog::buildSandboxTab() {
    auto *lay = new QVBoxLayout(m_tabSandbox);
    lay->setContentsMargins(0, 4, 0, 0);
    lay->setSpacing(10);

    auto *intro = new QLabel(
        QStringLiteral("输入任意剧情句子，切换不同角色视角，实时检验本地轻量知识库（常驻 + Lorebook 规则 + SQLite FTS4）的召回结果与机密隔离："));
    intro->setWordWrap(true);
    intro->setStyleSheet(QStringLiteral("font-size: 12.5px; color: %1;").arg(m_palette.labelSecondary));
    lay->addWidget(intro);

    m_inSandboxQuery = new QTextEdit(QStringLiteral("苏晚晴提起昨夜黑衣哑仆求购寒鸦散解药，沈清河是否收到过密信？太液池真凶是谁？"));
    m_inSandboxQuery->setFixedHeight(74);
    connect(m_inSandboxQuery, &QTextEdit::textChanged, this, &CreationGroupWorldbookDialog::refreshSandbox);
    lay->addWidget(m_inSandboxQuery);

    auto *plbl = new QLabel(QStringLiteral("检视视角切换："));
    plbl->setStyleSheet(QStringLiteral("font-size: 12.5px; font-weight: 700; color: %1;").arg(m_palette.labelPrimary));
    lay->addWidget(plbl);

    m_sandboxPerspRow = new QHBoxLayout();
    m_sandboxPerspRow->setSpacing(6);
    lay->addLayout(m_sandboxPerspRow);

    auto *scroll = new QScrollArea();
    scroll->setWidgetResizable(true);
    auto *cont = new QWidget();
    m_sandboxResultsLayout = new QVBoxLayout(cont);
    m_sandboxResultsLayout->setContentsMargins(0, 0, 6, 12);
    m_sandboxResultsLayout->setSpacing(8);
    scroll->setWidget(cont);
    lay->addWidget(scroll, 1);
}

void CreationGroupWorldbookDialog::refreshSandboxPerspectives() {
    clearLayout(m_sandboxPerspRow);
    auto *bDir = new QPushButton(QStringLiteral("🎬 主会话(导演全局视角)"));
    bDir->setCheckable(true);
    bDir->setChecked(m_sandboxCharId.isEmpty());
    bDir->setProperty("variant", QStringLiteral("chip"));
    connect(bDir, &QPushButton::clicked, this, [this]() { setSandboxPerspective({}); });
    m_sandboxPerspRow->addWidget(bDir);

    for (const auto &c : m_getState().characters) {
        if (!m_selectedCharIds.contains(c.id)) continue;
        auto *b = new QPushButton(QStringLiteral("🎭 %1视角").arg(c.name));
        b->setCheckable(true);
        b->setChecked(m_sandboxCharId == c.id);
        b->setProperty("variant", QStringLiteral("chip"));
        connect(b, &QPushButton::clicked, this, [this, cid = c.id]() { setSandboxPerspective(cid); });
        m_sandboxPerspRow->addWidget(b);
    }
    m_sandboxPerspRow->addStretch();
}

void CreationGroupWorldbookDialog::setSandboxPerspective(const QString &characterId) {
    m_sandboxCharId = characterId;
    refreshSandboxPerspectives();
    refreshSandbox();
}

void CreationGroupWorldbookDialog::refreshSandbox() {
    clearLayout(m_sandboxResultsLayout);
    const auto res = m_onPreviewKnowledge(m_groupId, m_inSandboxQuery->toPlainText(), m_sandboxCharId);

    QStringList b1;
    for (const auto &e : res.pinnedLore) b1.append(QStringLiteral("【世界书】%1：%2").arg(e.title, e.content));
    for (const auto &m : res.pinnedMemories) b1.append(QStringLiteral("【角色常驻记忆】%1").arg(m.content));
    addBucketCard(
        QStringLiteral("① 常驻核心层（Prefix Cache 固定命中：%1 项）").arg(b1.size()),
        b1, m_palette.brand, m_palette.brandSoft);

    QStringList b2;
    for (const auto &e : res.triggeredLore) b2.append(QStringLiteral("【%1】%2：%3").arg(e.category, e.title, e.content));
    addBucketCard(
        QStringLiteral("② Lorebook 规则与关联触发（%1 项）").arg(b2.size()),
        b2, m_palette.teal, m_palette.tealSoft);

    QStringList b3;
    for (const auto &e : res.ftsRecalledLore) b3.append(QStringLiteral("【世界书检索】%1：%2").arg(e.title, e.content));
    for (const auto &m : res.recalledMemories) b3.append(QStringLiteral("【角色记忆唤醒】%1").arg(m.content));
    addBucketCard(
        QStringLiteral("③ SQLite FTS4 + IDF 检索唤醒（%1 项）").arg(b3.size()),
        b3, m_palette.purple, m_palette.purpleSoft);

    if (!res.blockedSecretTitles.isEmpty()) {
        QStringList b4;
        for (const auto &t : res.blockedSecretTitles) {
            b4.append(QStringLiteral("已对当前角色屏蔽：《%1》（防上帝视角串戏）").arg(t));
        }
        addBucketCard(
            QStringLiteral("🔒 信息迷雾已拦截（该角色无权获知的机密：%1 项）").arg(b4.size()),
            b4, m_palette.error, m_palette.errorSoft);
    }
    m_sandboxResultsLayout->addStretch();
}

void CreationGroupWorldbookDialog::addBucketCard(
    const QString &title, const QStringList &items, const QString &accent, const QString &bg) {
    auto *box = makeStyledBox(
        QStringLiteral("sandboxBucketCard"),
        QStringLiteral("background: %1; border: 1px solid %2; border-radius: 12px;").arg(bg, accent));
    auto *bl = new QVBoxLayout(box);
    bl->setContentsMargins(12, 10, 12, 10);
    bl->setSpacing(5);

    auto *tl = new QLabel(title);
    tl->setStyleSheet(QStringLiteral("font-size: 12.5px; font-weight: 700; color: %1;").arg(m_palette.labelPrimary));
    bl->addWidget(tl);

    if (items.isEmpty()) {
        auto *empty = new QLabel(QStringLiteral("（本层未触发条目）"));
        empty->setStyleSheet(QStringLiteral("font-size: 11.5px; color: %1;").arg(m_palette.labelTertiary));
        bl->addWidget(empty);
    } else {
        for (const auto &line : items) {
            auto *il = new QLabel(QStringLiteral("• ") + line);
            il->setWordWrap(true);
            il->setStyleSheet(QStringLiteral("font-size: 12px; color: %1;").arg(m_palette.labelSecondary));
            bl->addWidget(il);
        }
    }
    m_sandboxResultsLayout->addWidget(box);
}

// ============================================================================
// 4. SettingsDialog
// ============================================================================

SettingsDialog::SettingsDialog(
    const NuwaPalette &palette,
    const AppSettings &settings,
    const std::function<bool(const AppSettings &)> &onSave,
    QWidget *parent)
    : QDialog(parent), m_settings(settings), m_onSave(onSave) {
    setWindowTitle(QStringLiteral("Nuwa 设置与模型通道"));
    resize(540, 625);

    auto *lay = new QVBoxLayout(this);
    lay->setContentsMargins(18, 16, 18, 14);
    lay->setSpacing(10);

    auto *t = new QLabel(QStringLiteral("模型接口与外观设置"));
    t->setStyleSheet(QStringLiteral("font-size: 17px; font-weight: 700; color: %1;").arg(palette.labelPrimary));
    lay->addWidget(t);

    auto *notice = new QLabel(QStringLiteral(
        "免费聊天需要登录 RankChord。桌面原型暂不支持登录，可使用个人 RankAI 或其他自配 API Key，费用由所选服务商收取。"));
    notice->setWordWrap(true);
    lay->addWidget(notice);

    lay->addWidget(new QLabel(QStringLiteral("快速预设通道")));
    m_presetCombo = new QComboBox();
    m_presetCombo->setObjectName(QStringLiteral("providerPreset"));
    for (const auto &pr : providerPresets()) m_presetCombo->addItem(pr.label, pr.id);
    m_presetCombo->setPlaceholderText(QStringLiteral("选择预设以填写接口和模型"));
    m_presetCombo->setCurrentIndex(-1);
    connect(m_presetCombo, QOverload<int>::of(&QComboBox::currentIndexChanged), this, &SettingsDialog::applyPreset);
    lay->addWidget(m_presetCombo);

    lay->addWidget(new QLabel(QStringLiteral("鉴权方式")));
    m_authCombo = new QComboBox();
    m_authCombo->setObjectName(QStringLiteral("channelAuth"));
    m_authCombo->addItem(authModeLabel(AuthMode::RankAiFree), authModeKey(AuthMode::RankAiFree));
    m_authCombo->addItem(authModeLabel(AuthMode::ApiKey), authModeKey(AuthMode::ApiKey));
    m_authCombo->setCurrentIndex(settings.authMode == AuthMode::RankAiFree ? 0 : 1);
    connect(m_authCombo, QOverload<int>::of(&QComboBox::currentIndexChanged), this, &SettingsDialog::syncCustomFields);
    lay->addWidget(m_authCombo);

    m_rankAiBox = new QWidget();
    auto *rankAiLayout = new QVBoxLayout(m_rankAiBox);
    rankAiLayout->setContentsMargins(0, 0, 0, 0);
    rankAiLayout->addWidget(new QLabel(QStringLiteral("个人 RankAI API Key")));
    m_inRankAiKey = new QLineEdit(settings.rankAiApiKey);
    m_inRankAiKey->setObjectName(QStringLiteral("rankAiPersonalKey"));
    m_inRankAiKey->setEchoMode(QLineEdit::Password);
    m_inRankAiKey->setPlaceholderText(QStringLiteral("仅用于 RankAI 个人通道"));
    rankAiLayout->addWidget(m_inRankAiKey);
    lay->addWidget(m_rankAiBox);

    m_customBox = new QWidget();
    auto *cl = new QVBoxLayout(m_customBox);
    cl->setContentsMargins(0, 0, 0, 0);
    cl->setSpacing(8);

    cl->addWidget(new QLabel(QStringLiteral("接口协议")));
    m_protoCombo = new QComboBox();
    m_protoCombo->setObjectName(QStringLiteral("channelProtocol"));
    for (auto proto : {ApiProtocol::OpenAI, ApiProtocol::Anthropic, ApiProtocol::Gemini}) {
        m_protoCombo->addItem(apiProtocolLabel(proto), apiProtocolKey(proto));
    }
    m_protoCombo->setCurrentIndex(static_cast<int>(settings.apiProtocol));
    cl->addWidget(m_protoCombo);

    cl->addWidget(new QLabel(QStringLiteral("Base URL")));
    m_inBaseUrl = new QLineEdit(settings.baseUrl);
    m_inBaseUrl->setObjectName(QStringLiteral("channelBaseUrl"));
    cl->addWidget(m_inBaseUrl);

    cl->addWidget(new QLabel(QStringLiteral("API Key")));
    m_inApiKey = new QLineEdit(settings.apiKey);
    m_inApiKey->setObjectName(QStringLiteral("channelPersonalKey"));
    m_inApiKey->setEchoMode(QLineEdit::Password);
    m_inApiKey->setPlaceholderText(QStringLiteral("更改接口地址或协议后，请重新填写密钥"));
    // Do not carry credentials between providers, including via manual edits.
    connect(m_inBaseUrl, &QLineEdit::textChanged, m_inApiKey, &QLineEdit::clear);
    connect(m_protoCombo, QOverload<int>::of(&QComboBox::currentIndexChanged), m_inApiKey, &QLineEdit::clear);
    cl->addWidget(m_inApiKey);

    cl->addWidget(new QLabel(QStringLiteral("模型名称")));
    m_inModel = new QLineEdit(settings.apiModel);
    cl->addWidget(m_inModel);
    lay->addWidget(m_customBox);

    lay->addWidget(new QLabel(QStringLiteral("全局系统提示词（普通会话与导演基座）")));
    m_inSys = new QTextEdit(settings.systemPrompt);
    m_inSys->setFixedHeight(74);
    lay->addWidget(m_inSys);

    auto *optRow = new QHBoxLayout();
    m_chkThinking = new QCheckBox(QStringLiteral("默认开启深度思考"));
    m_chkThinking->setChecked(settings.thinkingEnabled);
    m_chkDark = new QCheckBox(QStringLiteral("深色模式"));
    m_chkDark->setChecked(settings.darkMode);
    optRow->addWidget(m_chkThinking);
    optRow->addWidget(m_chkDark);
    optRow->addStretch();
    lay->addLayout(optRow);

    lay->addStretch();
    auto *btnRow = new QHBoxLayout();
    btnRow->addStretch();
    auto *bCancel = new QPushButton(QStringLiteral("取消"));
    bCancel->setProperty("variant", QStringLiteral("ghost"));
    connect(bCancel, &QPushButton::clicked, this, &QDialog::reject);
    auto *bSave = new QPushButton(QStringLiteral("保存并应用"));
    bSave->setObjectName(QStringLiteral("saveProviderSettings"));
    bSave->setProperty("variant", QStringLiteral("primary"));
    connect(bSave, &QPushButton::clicked, this, &SettingsDialog::handleSave);
    btnRow->addWidget(bCancel);
    btnRow->addWidget(bSave);
    lay->addLayout(btnRow);

    syncCustomFields();
}

void SettingsDialog::applyPreset(int idx) {
    const auto presets = providerPresets();
    if (idx < 0 || idx >= presets.size()) return;
    const auto &pr = presets[idx];
    if (pr.id == QLatin1String("rankai")) {
        m_authCombo->setCurrentIndex(0);
    } else {
        m_authCombo->setCurrentIndex(1);
        m_protoCombo->setCurrentIndex(static_cast<int>(pr.protocol));
        m_inBaseUrl->setText(pr.baseUrl);
        m_inModel->setText(pr.model);
    }
    syncCustomFields();
    // A preset fills the form once. Manual changes must not leave a stale provider selected.
    m_presetCombo->setCurrentIndex(-1);
}

void SettingsDialog::syncCustomFields() {
    const bool custom = m_authCombo->currentData().toString() == authModeKey(AuthMode::ApiKey);
    m_customBox->setVisible(custom);
    m_rankAiBox->setVisible(!custom);
}

void SettingsDialog::handleSave() {
    AppSettings updated = m_settings;
    updated.authMode = authModeFromKey(m_authCombo->currentData().toString());
    if (updated.isRankAiPreset()) {
        updated.rankAiApiKey = m_inRankAiKey->text().trimmed();
    } else {
        updated.apiProtocol = apiProtocolFromKey(m_protoCombo->currentData().toString());
        updated.baseUrl = m_inBaseUrl->text().trimmed();
        updated.apiKey = m_inApiKey->text().trimmed();
        updated.apiModel = m_inModel->text().trimmed();
    }
    updated.systemPrompt = m_inSys->toPlainText().trimmed();
    updated.thinkingEnabled = m_chkThinking->isChecked();
    updated.darkMode = m_chkDark->isChecked();
    if (!m_onSave(updated)) return;
    accept();
}

} // namespace Nuwa
