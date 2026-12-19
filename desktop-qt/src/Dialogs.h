/**
 * @file Dialogs.h
 * @brief Nuwa Qt 桌面端四大核心业务模态对话框声明（分组新建向导、独立角色卡中心、世界书与检索沙箱、全局通道设置）。
 *
 * 模块职责：
 * - `NewInCreationGroupDialog`：在指定创作企划下快速分流新建“导演创作主会话”、开启“1v1 角色直聊”或“为分组创建新角色”。
 * - `CharacterStudioDialog`：角色名册浏览与角色卡全字段编辑器（自定义图片/渐变头像、性格人设、常驻/按需记忆增删改及一键从会话提炼记忆）。
 * - `CreationGroupWorldbookDialog`：三标签页创作企划工作台（分组与登场角色勾选、世界书触发策略与信息迷雾权限编辑、多视角三层本地知识检索实时沙箱）。
 * - `SettingsDialog`：模型供应商预设填充、RankAI 个人通道与自定义 OpenAI/Anthropic/Gemini API Key 隔离配置、系统提示词及深色/深度思考开关。
 *
 * 调用链与依赖：
 * - 上游：`MainWindow` 响应用户菜单/按钮交互弹出模态对话框，并通过回调闭包同步持久化结果；`TestCredentials` / `VerifyUi` 测试套件直接验证。
 * - 下游：`Models.h`、`Theme.h` 及 Qt Widgets 对话框与表单控件。
 *
 * 核心安全约束：`SettingsDialog` 在用户手动或通过预设变更 `Base URL` 或 `接口协议` 时立即自动清空已输入的自定义 `API Key`，防止凭据跨服务商误发泄露。
 */
#pragma once

#include "Models.h"
#include "Theme.h"
#include <QButtonGroup>
#include <QCheckBox>
#include <QComboBox>
#include <QDialog>
#include <QLabel>
#include <QLineEdit>
#include <QMap>
#include <QPushButton>
#include <QStackedWidget>
#include <QTextEdit>
#include <QVBoxLayout>
#include <functional>

namespace Nuwa {

/** 创作分组内新建会话或关联角色的快捷入口弹窗。 */
class NewInCreationGroupDialog : public QDialog {
    Q_OBJECT
public:
    NewInCreationGroupDialog(
        const NuwaPalette &palette,
        const CreationGroup &group,
        const QList<CharacterCard> &charactersInGroup,
        const QList<CharacterCard> &allCharacters,
        const std::function<void(const QString &)> &onStartCreationSession,
        const std::function<void(const QString &, const QString &)> &onStartCharacterChat,
        const std::function<void(const QString &)> &onCreateNewCharForGroup,
        QWidget *parent = nullptr);
};

/** 独立角色卡名册、角色设定与长期记忆管理对话框（含列表页与编辑页双栈视图）。 */
class CharacterStudioDialog : public QDialog {
    Q_OBJECT
public:
    CharacterStudioDialog(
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
        QWidget *parent = nullptr);

    void refreshExternal();
    /** 选择本地角色头像草稿路径（仅校验可读并更新预览，延迟至角色保存提交时才复制到正式 `character_avatars/` 目录）。 */
    bool selectAvatarFile(const QString &sourcePath);

private:
    void buildRosterPage();
    void refreshRoster();
    void buildEditorPage();
    void openEditor(const std::optional<CharacterCard> &card);
    void syncAvatarUi();
    void pickAvatarFile();
    QList<CharacterMemoryEntry> displayedMemories() const;
    void refreshMemoryList();
    void handleAddMemory();
    void toggleMemoryPin(const CharacterMemoryEntry &mem);
    void editMemoryDialog(const CharacterMemoryEntry &mem);
    void deleteMemory(const QString &mid);
    void handleSaveCharacter();
    void handleDeleteCharacter();

    NuwaPalette m_palette;
    std::function<const CreationStudioState &()> m_getState;
    QString m_avatarsDir;
    QString m_attachGroupId;
    bool m_hasActiveSessionMessages = false;
    bool m_closeOnBack = false;
    std::function<bool(const CharacterCard &, const QString &)> m_onSaveCharacter;
    std::function<bool(const QString &)> m_onDeleteCharacter;
    std::function<bool(const CharacterMemoryEntry &)> m_onSaveMemory;
    std::function<bool(const QString &)> m_onDeleteMemory;
    std::function<void(const QString &)> m_onExtractMemories;
    std::function<void(const QString &)> m_onStartChat;

    QStackedWidget *m_stack = nullptr;
    QWidget *m_rosterPage = nullptr;
    QVBoxLayout *m_rosterLayout = nullptr;
    QWidget *m_editorPage = nullptr;

    QString m_editingCardId;
    bool m_isNewCard = false;
    CharacterAvatarPreset m_draftPreset = CharacterAvatarPreset::InkSword;
    QString m_draftAvatarUri;
    QList<CharacterMemoryEntry> m_localNewMemories;

    QLabel *m_edTitle = nullptr;
    QPushButton *m_btnDelChar = nullptr;
    CharacterAvatarWidget *m_avatarPreview = nullptr;
    QPushButton *m_btnResetAv = nullptr;
    QMap<CharacterAvatarPreset, QPushButton *> m_presetBtns;
    QLineEdit *m_inName = nullptr;
    QLineEdit *m_inAliases = nullptr;
    QTextEdit *m_inPersonality = nullptr;
    QTextEdit *m_inPersona = nullptr;
    QLabel *m_memHeaderLbl = nullptr;
    QPushButton *m_btnExtractMem = nullptr;
    QTextEdit *m_inMemContent = nullptr;
    QLineEdit *m_inMemKws = nullptr;
    QCheckBox *m_chkMemPinned = nullptr;
    QVBoxLayout *m_memListLayout = nullptr;
};

/** 创作分组配置、分级世界书编辑与本地 FTS4 视角隔离沙箱三合一对话框。 */
class CreationGroupWorldbookDialog : public QDialog {
    Q_OBJECT
public:
    CreationGroupWorldbookDialog(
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
        QWidget *parent = nullptr);

    void refreshExternal();
    void switchTab(int idx);
    void setSandboxPerspective(const QString &characterId);

private:
    void syncHeaderAndTabs();
    void buildGroupTab(const std::optional<CreationGroup> &initialGroup);
    void refreshCastPicker();
    bool saveGroupNow();
    void buildWorldbookListPage();
    void refreshWorldbookList();
    void buildWorldbookEditorPage();
    void openLoreEditor(const std::optional<WorldbookEntry> &entry);
    LoreActivationMode selectedActivationMode() const;
    LoreVisibilityScope selectedVisibilityScope() const;
    void syncLoreEditorVisibility();
    void saveLoreEditor();
    void buildSandboxTab();
    void refreshSandboxPerspectives();
    void refreshSandbox();
    void addBucketCard(const QString &title, const QStringList &items, const QString &accent, const QString &bg);

    NuwaPalette m_palette;
    std::function<const CreationStudioState &()> m_getState;
    std::function<bool(const CreationGroup &)> m_onSaveGroup;
    std::function<bool(const QString &)> m_onDeleteGroup;
    std::function<bool(const WorldbookEntry &)> m_onSaveWorldbookEntry;
    std::function<bool(const QString &)> m_onDeleteWorldbookEntry;
    std::function<void(const QString &)> m_onCreateCharForGroup;
    std::function<void(const QString &)> m_onStartCreationSession;
    std::function<KnowledgeRetrievalResult(const QString &, const QString &, const QString &)> m_onPreviewKnowledge;

    bool m_isNewGroup = false;
    QString m_groupId;
    QSet<QString> m_selectedCharIds;
    std::optional<WorldbookEntry> m_editingLore;
    QString m_sandboxCharId;

    QLabel *m_hdrTitle = nullptr;
    QPushButton *m_btnDelGroup = nullptr;
    QPushButton *m_btnStartSession = nullptr;
    QFrame *m_tabBar = nullptr;
    QList<QPushButton *> m_tabBtns;
    QStackedWidget *m_pages = nullptr;

    QWidget *m_tabGroup = nullptr;
    QLineEdit *m_inGroupName = nullptr;
    QTextEdit *m_inGroupDesc = nullptr;
    QVBoxLayout *m_castPickerLayout = nullptr;
    QPushButton *m_btnSaveGroup = nullptr;

    QStackedWidget *m_tabWorldbook = nullptr;
    QLabel *m_wbCountLbl = nullptr;
    QVBoxLayout *m_wbListLayout = nullptr;
    QLabel *m_loreEdTitle = nullptr;
    QLineEdit *m_inLoreTitle = nullptr;
    QLineEdit *m_inLoreCat = nullptr;
    QMap<LoreActivationMode, QPushButton *> m_actBtns;
    QLabel *m_lblLoreKws = nullptr;
    QLineEdit *m_inLoreKws = nullptr;
    QMap<LoreVisibilityScope, QPushButton *> m_visBtns;
    QWidget *m_allowedCharsContainer = nullptr;
    QHBoxLayout *m_allowedCharsLayout = nullptr;
    QMap<QString, QCheckBox *> m_allowedCharChecks;
    QTextEdit *m_inLoreContent = nullptr;

    QWidget *m_tabSandbox = nullptr;
    QTextEdit *m_inSandboxQuery = nullptr;
    QHBoxLayout *m_sandboxPerspRow = nullptr;
    QVBoxLayout *m_sandboxResultsLayout = nullptr;
};

/** 模型协议通道、API 密钥凭据隔离与界面偏好设置对话框。 */
class SettingsDialog : public QDialog {
    Q_OBJECT
public:
    SettingsDialog(
        const NuwaPalette &palette,
        const AppSettings &settings,
        const std::function<bool(const AppSettings &)> &onSave,
        QWidget *parent = nullptr);

private:
    void applyPreset(int idx);
    void syncCustomFields();
    void handleSave();

    AppSettings m_settings;
    std::function<bool(const AppSettings &)> m_onSave;
    QComboBox *m_presetCombo = nullptr;
    QComboBox *m_authCombo = nullptr;
    QWidget *m_rankAiBox = nullptr;
    QLineEdit *m_inRankAiKey = nullptr;
    QWidget *m_customBox = nullptr;
    QComboBox *m_protoCombo = nullptr;
    QLineEdit *m_inBaseUrl = nullptr;
    QLineEdit *m_inApiKey = nullptr;
    QLineEdit *m_inModel = nullptr;
    QTextEdit *m_inSys = nullptr;
    QCheckBox *m_chkThinking = nullptr;
    QCheckBox *m_chkDark = nullptr;
};

} // namespace Nuwa
