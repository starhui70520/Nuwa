/**
 * @file Models.h
 * @brief Nuwa Qt 桌面端核心领域数据模型、供应商协议枚举与全局默认配置定义。
 *
 * 模块职责：
 * - 定义多模型协议 (`ApiProtocol`: OpenAI / Anthropic / Gemini)、鉴权通道 (`AuthMode`)、供应商预设 (`ProviderPreset`) 与应用设置 (`AppSettings`)。
 * - 定义角色创作工坊领域模型：角色卡 (`CharacterCard`)、角色记忆 (`CharacterMemoryEntry`)、世界书设定 (`WorldbookEntry`)、创作群组 (`CreationGroup`)、会话角色绑定 (`SessionCreationBinding`)、子角色调用记录 (`CharacterInvocationRecord`) 及知识检索结果 (`KnowledgeRetrievalResult`)。
 * - 定义聊天消息 (`ChatMessage`)、会话实体 (`ChatSession`) 及工坊运行时聚合状态 (`CreationStudioState`)。
 *
 * 调用链与依赖：
 * - 上游：被 `desktop-qt/src/` 下几乎所有 UI、编排器与持久化模块及 `desktop-qt/tests/` 测试套件包含。
 * - 下游：仅依赖 Qt Core 基础容器 (`QString`, `QJsonObject`, `QUuid`, `QUrl`, `QDateTime`) 与 C++ 标准库。
 *
 * 核心约束：
 * - 值语义结构体跨线程拷贝安全（依赖 Qt 隐式共享 COW）。
 * - `AppSettings::toJson` 只输出非敏感配置，`apiKey` 与 `rankAiApiKey` 绝不进入普通 JSON；激活通道的凭据由 `ChatDatabase` 通过 `CredentialProtector` 加密后写入受保护字段。
 * - `AppSettings::fromJson` 兼容旧版明文配置：当存在自定义 `api_key` 但缺失 `base_url` 时强制清空 `baseUrl`，防止旧版个人密钥被误发往默认新端点导致凭据泄露。
 */
#pragma once

#include <QDateTime>
#include <QJsonObject>
#include <QList>
#include <QMap>
#include <QSet>
#include <QString>
#include <QStringList>
#include <QUuid>
#include <QUrl>
#include <optional>
#include <memory>

namespace Nuwa {

/** 返回当前 UTC 毫秒级 Unix 时间戳。 */
inline qint64 nowMs() {
    return QDateTime::currentMSecsSinceEpoch();
}

/** 生成不带花括号的随机 UUID v4 字符串主键。 */
inline QString newId() {
    return QUuid::createUuid().toString(QUuid::WithoutBraces);
}

/** 全局默认 API 端点、默认模型名与初始系统提示词常量。 */
namespace Defaults {
inline const QString DeepSeekOrigin = QStringLiteral("https://api.deepseek.com");
inline const QString RankAiBaseUrl = QStringLiteral("https://api.rankai.rankchord.com/v1");
inline const QString RankAiModel = QStringLiteral("deepseek-v4.1-flash");
inline const QString DefaultAnthropicModel = QStringLiteral("deepseek-flash");
inline const QString DefaultOpenAiBaseUrl = QStringLiteral("https://api.deepseek.com/v1");
inline const QString DefaultOpenAiModel = QStringLiteral("deepseek-chat");
inline const QString DefaultGeminiBaseUrl = QStringLiteral("https://generativelanguage.googleapis.com");
inline const QString DefaultGeminiModel = QStringLiteral("gemini-flash-latest");
inline const QString DefaultSystemPrompt = QStringLiteral("该助手为DeepSeek，由深度求索公司创造。");
} // namespace Defaults

/** 大语言模型在线接口协议族。 */
enum class ApiProtocol { OpenAI, Anthropic, Gemini };

inline QString apiProtocolKey(ApiProtocol p) {
    switch (p) {
    case ApiProtocol::OpenAI: return QStringLiteral("openai");
    case ApiProtocol::Anthropic: return QStringLiteral("anthropic");
    case ApiProtocol::Gemini: return QStringLiteral("gemini");
    }
    return QStringLiteral("openai");
}

inline QString apiProtocolLabel(ApiProtocol p) {
    switch (p) {
    case ApiProtocol::OpenAI: return QStringLiteral("OpenAI 兼容");
    case ApiProtocol::Anthropic: return QStringLiteral("Anthropic 兼容");
    case ApiProtocol::Gemini: return QStringLiteral("Google Gemini");
    }
    return QStringLiteral("OpenAI 兼容");
}

inline ApiProtocol apiProtocolFromKey(const QString &k) {
    if (k == QLatin1String("anthropic")) return ApiProtocol::Anthropic;
    if (k == QLatin1String("gemini")) return ApiProtocol::Gemini;
    return ApiProtocol::OpenAI;
}

/**
 * 鉴权通道模式：保留序列化兼容键名 `rankai-free` 与 `api-key`。
 * 桌面端原型不支持网页登录会话，RankAI 通道同样需要用户填写个人 API Key。
 */
// Preserve the serialized legacy mode. This desktop prototype has no login
// session or compression operation. RankAI requests require a personal key.
enum class AuthMode { RankAiFree, ApiKey };

inline QString authModeKey(AuthMode m) {
    return m == AuthMode::ApiKey ? QStringLiteral("api-key") : QStringLiteral("rankai-free");
}

inline QString authModeLabel(AuthMode m) {
    return m == AuthMode::ApiKey
        ? QStringLiteral("自定义 API Key")
        : QStringLiteral("RankAI 个人 API Key");
}

inline AuthMode authModeFromKey(const QString &k) {
    return k == QLatin1String("api-key") ? AuthMode::ApiKey : AuthMode::RankAiFree;
}

/** 模型服务商快速填充预设项。 */
struct ProviderPreset {
    QString id;
    QString label;
    ApiProtocol protocol;
    QString baseUrl;
    QString model;
};

inline QList<ProviderPreset> providerPresets() {
    return {
        {QStringLiteral("rankai"), QStringLiteral("RankAI 个人通道 (deepseek-v4.1-flash)"), ApiProtocol::OpenAI, Defaults::RankAiBaseUrl, Defaults::RankAiModel},
        {QStringLiteral("deepseek-openai"), QStringLiteral("DeepSeek 官方 (OpenAI 兼容)"), ApiProtocol::OpenAI, QStringLiteral("https://api.deepseek.com/v1"), QStringLiteral("deepseek-chat")},
        {QStringLiteral("deepseek-anthropic"), QStringLiteral("DeepSeek 官方 (Anthropic)"), ApiProtocol::Anthropic, QStringLiteral("https://api.deepseek.com/anthropic"), QStringLiteral("deepseek-flash")},
        {QStringLiteral("openai"), QStringLiteral("OpenAI 兼容中转"), ApiProtocol::OpenAI, QStringLiteral("https://api.openai.com/v1"), QStringLiteral("gpt-4o-mini")},
        {QStringLiteral("anthropic"), QStringLiteral("Anthropic 官方"), ApiProtocol::Anthropic, QStringLiteral("https://api.anthropic.com"), QStringLiteral("claude-sonnet-4-20250514")},
        {QStringLiteral("gemini"), QStringLiteral("Google Gemini 官方"), ApiProtocol::Gemini, Defaults::DefaultGeminiBaseUrl, Defaults::DefaultGeminiModel},
    };
}

/**
 * 桌面端全局配置与有效请求路由解析器。
 * 封装通道隔离校验 (`requestIssue`)、DeepSeek 深度思考模型自动切换 (`deepseek-chat` -> `deepseek-reasoner`) 及 JSON 序列化。
 */
struct AppSettings {
    AuthMode authMode = AuthMode::RankAiFree;
    ApiProtocol apiProtocol = ApiProtocol::OpenAI;
    QString baseUrl = Defaults::DefaultOpenAiBaseUrl;
    QString apiKey;
    QString apiModel = Defaults::DefaultOpenAiModel;
    QString rankAiApiKey;
    QString systemPrompt = Defaults::DefaultSystemPrompt;
    bool thinkingEnabled = false;
    bool darkMode = false;

    bool isRankAiPreset() const { return authMode == AuthMode::RankAiFree; }

    ApiProtocol effectiveProtocol() const {
        return isRankAiPreset() ? ApiProtocol::OpenAI : apiProtocol;
    }

    QString effectiveBaseUrl() const {
        if (isRankAiPreset()) return Defaults::RankAiBaseUrl;
        return baseUrl.trimmed();
    }

    QString effectiveSecret() const {
        return (isRankAiPreset() ? rankAiApiKey : apiKey).trimmed();
    }

    static QString missingCredentialHint() {
        return QStringLiteral("免费聊天需登录 RankChord。桌面原型暂不支持登录，请在设置中填写个人 API Key。");
    }

    QString requestIssue() const {
        if (effectiveSecret().isEmpty()) return missingCredentialHint();
        if (!isRankAiPreset() && baseUrl.trimmed().isEmpty()) {
            return QStringLiteral("请在设置中填写此 API Key 对应的接口地址。");
        }
        const QUrl route(effectiveBaseUrl(), QUrl::StrictMode);
        if (!route.isValid() || route.host().isEmpty() || !route.userInfo().isEmpty()
            || (route.scheme() != QLatin1String("https") && route.scheme() != QLatin1String("http"))) {
            return QStringLiteral("请检查个人通道的接口地址。");
        }
        if (route.scheme() == QLatin1String("http")) {
            // 个人 API Key 绝不可经明文 HTTP 发往局域网/公网；仅为本机 Ollama 等回环服务保留 HTTP。
            QString host = route.host().toLower();
            if (host.endsWith(QLatin1Char('.'))) host.chop(1);
            bool ipv4Loopback = false;
            if (host.startsWith(QLatin1String("127."))) {
                const QStringList parts = host.split(QLatin1Char('.'));
                if (parts.size() == 4) {
                    ipv4Loopback = true;
                    for (const QString &part : parts) {
                        bool ok = false;
                        const uint value = part.toUInt(&ok);
                        if (!ok || value > 255 || part.isEmpty()) {
                            ipv4Loopback = false;
                            break;
                        }
                    }
                }
            }
            const bool loopback = host == QLatin1String("localhost") || host == QLatin1String("::1")
                || host == QLatin1String("[::1]") || ipv4Loopback;
            if (!loopback) return QStringLiteral("明文 HTTP 仅允许连接本机回环地址；远程网关必须使用 HTTPS。");
        }
        return {};
    }

    bool sameChannel(const AppSettings &other) const {
        return authMode == other.authMode && effectiveProtocol() == other.effectiveProtocol()
            && effectiveBaseUrl() == other.effectiveBaseUrl() && effectiveSecret() == other.effectiveSecret();
    }

    QString effectiveModel(std::optional<bool> thinkingOverride = std::nullopt) const {
        const bool useThink = thinkingOverride.value_or(thinkingEnabled);
        if (isRankAiPreset()) return Defaults::RankAiModel;
        const QString raw = apiModel.trimmed();
        if (apiProtocol == ApiProtocol::OpenAI && useThink
            && effectiveBaseUrl().toLower().contains(QStringLiteral("api.deepseek.com"))
            && (raw.isEmpty() || raw == QLatin1String("deepseek-chat"))) {
            return QStringLiteral("deepseek-reasoner");
        }
        if (!raw.isEmpty()) return raw;
        if (apiProtocol == ApiProtocol::Gemini) return Defaults::DefaultGeminiModel;
        if (apiProtocol == ApiProtocol::Anthropic) return Defaults::DefaultAnthropicModel;
        return Defaults::DefaultOpenAiModel;
    }

    bool hasActiveCredential() const { return !effectiveSecret().isEmpty(); }

    /** 清除未激活通道的密钥；通道切换、加载与落盘前调用，避免旧通道有效 Key 残留。 */
    void forgetInactiveCredential() {
        if (isRankAiPreset()) {
            apiKey.clear();
        } else {
            rankAiApiKey.clear();
        }
    }

    /** 仅序列化非敏感配置；个人 API Key 由持久化层结合 `CredentialProtector` 单独保护，绝不输出明文。 */
    QJsonObject toJson() const {
        return QJsonObject{
            {QStringLiteral("auth_mode"), authModeKey(authMode)},
            {QStringLiteral("api_protocol"), apiProtocolKey(apiProtocol)},
            {QStringLiteral("base_url"), baseUrl},
            {QStringLiteral("api_model"), apiModel},
            {QStringLiteral("system_prompt"), systemPrompt},
            {QStringLiteral("thinking_enabled"), thinkingEnabled},
            {QStringLiteral("dark_mode"), darkMode},
        };
    }

    /**
     * 兼容旧版明文配置以及新版非敏感字段；旧字段 `api_key` / `rankai_api_key` 仅在迁移读取时使用，
     * 新版受保护凭据字段由 `ChatDatabase` 解密后再覆盖到当前激活通道。
     */
    static AppSettings fromJson(const QJsonObject &obj) {
        AppSettings s;
        s.authMode = authModeFromKey(obj.value(QStringLiteral("auth_mode")).toString());
        s.apiProtocol = apiProtocolFromKey(obj.value(QStringLiteral("api_protocol")).toString());
        if (obj.contains(QStringLiteral("base_url"))) s.baseUrl = obj.value(QStringLiteral("base_url")).toString();
        if (obj.contains(QStringLiteral("api_key"))) s.apiKey = obj.value(QStringLiteral("api_key")).toString();
        // A legacy personal key without an endpoint cannot safely inherit the new-profile URL.
        if (!s.apiKey.trimmed().isEmpty() && !obj.contains(QStringLiteral("base_url"))) s.baseUrl.clear();
        if (obj.contains(QStringLiteral("api_model"))) s.apiModel = obj.value(QStringLiteral("api_model")).toString();
        if (obj.contains(QStringLiteral("rankai_api_key"))) s.rankAiApiKey = obj.value(QStringLiteral("rankai_api_key")).toString();
        if (obj.contains(QStringLiteral("system_prompt"))) s.systemPrompt = obj.value(QStringLiteral("system_prompt")).toString();
        s.thinkingEnabled = obj.value(QStringLiteral("thinking_enabled")).toBool(false);
        s.darkMode = obj.value(QStringLiteral("dark_mode")).toBool(false);
        return s;
    }
};

/** 角色卡内置渐变头像预设枚举。 */
enum class CharacterAvatarPreset {
    InkSword,
    JadeHerb,
    CrimsonCrown,
    MoonScholar,
    CyberNeon,
    AmberDetective,
    SakuraMuse,
    StarOracle
};

struct AvatarPresetMeta {
    CharacterAvatarPreset preset;
    QString key;
    QString emoji;
    QString startHex;
    QString endHex;
    QString labelZh;
};

inline const QList<AvatarPresetMeta> &allAvatarPresets() {
    static const QList<AvatarPresetMeta> list = {
        {CharacterAvatarPreset::InkSword, QStringLiteral("ink_sword"), QStringLiteral("🗡️"), QStringLiteral("#1E293B"), QStringLiteral("#334155"), QStringLiteral("玄墨侠影")},
        {CharacterAvatarPreset::JadeHerb, QStringLiteral("jade_herb"), QStringLiteral("🌿"), QStringLiteral("#0F766E"), QStringLiteral("#14B8A6"), QStringLiteral("青囊药香")},
        {CharacterAvatarPreset::CrimsonCrown, QStringLiteral("crimson_crown"), QStringLiteral("🔥"), QStringLiteral("#991B1B"), QStringLiteral("#DC2626"), QStringLiteral("赤焰长歌")},
        {CharacterAvatarPreset::MoonScholar, QStringLiteral("moon_scholar"), QStringLiteral("🌙"), QStringLiteral("#312E81"), QStringLiteral("#6366F1"), QStringLiteral("月华清辉")},
        {CharacterAvatarPreset::CyberNeon, QStringLiteral("cyber_neon"), QStringLiteral("⚡"), QStringLiteral("#1D4ED8"), QStringLiteral("#06B6D4"), QStringLiteral("霓虹骇客")},
        {CharacterAvatarPreset::AmberDetective, QStringLiteral("amber_detective"), QStringLiteral("🕵️"), QStringLiteral("#92400E"), QStringLiteral("#D97706"), QStringLiteral("迷雾探案")},
        {CharacterAvatarPreset::SakuraMuse, QStringLiteral("sakura_muse"), QStringLiteral("🌸"), QStringLiteral("#9D174D"), QStringLiteral("#EC4899"), QStringLiteral("落樱幻梦")},
        {CharacterAvatarPreset::StarOracle, QStringLiteral("star_oracle"), QStringLiteral("✨"), QStringLiteral("#4C1D95"), QStringLiteral("#8B5CF6"), QStringLiteral("星穹秘语")},
    };
    return list;
}

inline AvatarPresetMeta avatarPresetMeta(CharacterAvatarPreset preset) {
    for (const auto &m : allAvatarPresets()) {
        if (m.preset == preset) return m;
    }
    return allAvatarPresets().first();
}

inline CharacterAvatarPreset avatarPresetFromKey(const QString &key) {
    for (const auto &m : allAvatarPresets()) {
        if (m.key == key) return m.preset;
    }
    return CharacterAvatarPreset::InkSword;
}

/** 角色单条长期记忆或剧情摘录条目（支持常驻置顶与关键词 FTS 召回）。 */
struct CharacterMemoryEntry {
    QString id = newId();
    QString characterId;
    QString content;
    QStringList keywords;
    bool isPinned = false;
    QString sourceSessionId;
    qint64 createdAt = nowMs();
    qint64 updatedAt = nowMs();
};

/** 角色设定卡实体（含名称、别名、性格、人设详述及关联记忆列表）。 */
struct CharacterCard {
    QString id = newId();
    QString name;
    QStringList aliases;
    CharacterAvatarPreset avatarPreset = CharacterAvatarPreset::InkSword;
    QString avatarUri;
    QString personality;
    QString persona;
    QList<CharacterMemoryEntry> memories;
    qint64 createdAt = nowMs();
    qint64 updatedAt = nowMs();

    int pinnedMemoryCount() const {
        int cnt = 0;
        for (const auto &m : memories) {
            if (m.isPinned) ++cnt;
        }
        return cnt;
    }
};

/** 世界书设定条目的注入触发模式（常驻 / 关键词与检索触发 / 仅导演主会话按需调取）。 */
enum class LoreActivationMode { Always, Keyword, ManualOnly };

inline QString loreActivationKey(LoreActivationMode m) {
    switch (m) {
    case LoreActivationMode::Always: return QStringLiteral("always");
    case LoreActivationMode::Keyword: return QStringLiteral("keyword");
    case LoreActivationMode::ManualOnly: return QStringLiteral("manual");
    }
    return QStringLiteral("keyword");
}

inline QString loreActivationLabel(LoreActivationMode m) {
    switch (m) {
    case LoreActivationMode::Always: return QStringLiteral("常驻生效");
    case LoreActivationMode::Keyword: return QStringLiteral("关键词/检索触发");
    case LoreActivationMode::ManualOnly: return QStringLiteral("仅主控按需调取");
    }
    return QStringLiteral("关键词/检索触发");
}

inline QString loreActivationDesc(LoreActivationMode m) {
    switch (m) {
    case LoreActivationMode::Always: return QStringLiteral("作为底层法则固定注入（高缓存命中）");
    case LoreActivationMode::Keyword: return QStringLiteral("命中触发词或本地 FTS4 知识检索时动态载入");
    case LoreActivationMode::ManualOnly: return QStringLiteral("不自动触发，仅供创作主会话按需抽取");
    }
    return {};
}

inline LoreActivationMode loreActivationFromKey(const QString &k) {
    if (k == QLatin1String("always")) return LoreActivationMode::Always;
    if (k == QLatin1String("manual")) return LoreActivationMode::ManualOnly;
    return LoreActivationMode::Keyword;
}

/** 世界书设定条目的信息迷雾可见域（全员知晓 / 指定角色知晓 / 仅导演主会话机密）。 */
enum class LoreVisibilityScope { AllCharacters, SpecificCharacters, DirectorOnly };

inline QString loreVisibilityKey(LoreVisibilityScope s) {
    switch (s) {
    case LoreVisibilityScope::AllCharacters: return QStringLiteral("all");
    case LoreVisibilityScope::SpecificCharacters: return QStringLiteral("specific");
    case LoreVisibilityScope::DirectorOnly: return QStringLiteral("director");
    }
    return QStringLiteral("all");
}

inline QString loreVisibilityLabel(LoreVisibilityScope s) {
    switch (s) {
    case LoreVisibilityScope::AllCharacters: return QStringLiteral("全员知晓");
    case LoreVisibilityScope::SpecificCharacters: return QStringLiteral("指定角色知晓");
    case LoreVisibilityScope::DirectorOnly: return QStringLiteral("仅主会话(导演)机密");
    }
    return QStringLiteral("全员知晓");
}

inline QString loreVisibilityDesc(LoreVisibilityScope s) {
    switch (s) {
    case LoreVisibilityScope::AllCharacters: return QStringLiteral("主会话与所有登场角色均可见");
    case LoreVisibilityScope::SpecificCharacters: return QStringLiteral("仅勾选的知情角色与主会话可见（防其他角色串戏）");
    case LoreVisibilityScope::DirectorOnly: return QStringLiteral("隐藏伏笔/幕后真相，角色接口不可直接窥探");
    }
    return {};
}

inline LoreVisibilityScope loreVisibilityFromKey(const QString &k) {
    if (k == QLatin1String("specific")) return LoreVisibilityScope::SpecificCharacters;
    if (k == QLatin1String("director")) return LoreVisibilityScope::DirectorOnly;
    return LoreVisibilityScope::AllCharacters;
}

/** 世界书单条设定实体，提供 `isVisibleToCharacter` 角色视角防串戏判定。 */
struct WorldbookEntry {
    QString id = newId();
    QString groupId;
    QString title;
    QString category = QStringLiteral("设定");
    QString content;
    QStringList keywords;
    LoreActivationMode activationMode = LoreActivationMode::Keyword;
    LoreVisibilityScope visibilityScope = LoreVisibilityScope::AllCharacters;
    QStringList allowedCharacterIds;
    int priority = 50;
    bool enabled = true;
    qint64 createdAt = nowMs();
    qint64 updatedAt = nowMs();

    bool isVisibleToCharacter(const QString &characterId) const {
        switch (visibilityScope) {
        case LoreVisibilityScope::AllCharacters: return true;
        case LoreVisibilityScope::SpecificCharacters: return allowedCharacterIds.contains(characterId);
        case LoreVisibilityScope::DirectorOnly: return false;
        }
        return false;
    }
};

/** 创作群组（世界观项目容器），聚合一组登场角色与专属世界书条目。 */
struct CreationGroup {
    QString id = newId();
    QString name;
    QString description;
    QStringList characterIds;
    qint64 createdAt = nowMs();
    qint64 updatedAt = nowMs();
};

/** 会话运行模式：1v1 角色直聊 (`CharacterChat`) 或多角色导演编排创作 (`CreationSession`)。 */
enum class SessionRoleMode { CharacterChat, CreationSession };

inline QString sessionRoleModeKey(SessionRoleMode m) {
    return m == SessionRoleMode::CharacterChat
        ? QStringLiteral("character_chat")
        : QStringLiteral("creation_session");
}

inline SessionRoleMode sessionRoleModeFromKey(const QString &k) {
    return k == QLatin1String("character_chat")
        ? SessionRoleMode::CharacterChat
        : SessionRoleMode::CreationSession;
}

/** 聊天会话与创作群组/单角色的持久化绑定关系。 */
struct SessionCreationBinding {
    bool operator==(const SessionCreationBinding &) const = default;
    QString sessionId;
    SessionRoleMode mode = SessionRoleMode::CreationSession;
    QString groupId;
    QString characterId;
    qint64 createdAt = nowMs();
};

/** 创作主会话中子角色代理调用的生命周期状态。 */
enum class CharacterCallStatus { Streaming, Done, Error };

inline QString callStatusKey(CharacterCallStatus s) {
    switch (s) {
    case CharacterCallStatus::Streaming: return QStringLiteral("streaming");
    case CharacterCallStatus::Done: return QStringLiteral("done");
    case CharacterCallStatus::Error: return QStringLiteral("error");
    }
    return QStringLiteral("done");
}

inline CharacterCallStatus callStatusFromKey(const QString &k) {
    if (k == QLatin1String("streaming")) return CharacterCallStatus::Streaming;
    if (k == QLatin1String("error")) return CharacterCallStatus::Error;
    return CharacterCallStatus::Done;
}

/** 单次 `@[角色名]` 子代理演绎调用的完整审计快照（含注入知识、提问指令、角色回复与耗时）。 */
struct CharacterInvocationRecord {
    QString id = newId();
    QString sessionId;
    QString assistantMessageId;
    QString characterId;
    QString characterName;
    CharacterAvatarPreset avatarPreset = CharacterAvatarPreset::InkSword;
    QString avatarUri;
    QString injectedKnowledge;
    QString promptToCharacter;
    QString characterReply;
    int recalledMemoriesUsed = 0;
    QStringList triggeredLoreTitles;
    CharacterCallStatus status = CharacterCallStatus::Streaming;
    std::optional<qint64> elapsedMs;
    int seqOrder = 0;
    qint64 createdAt = nowMs();
};

/** 三层知识引擎（常驻设定 + 关键词触发 + FTS4 检索 + 角色记忆）召回结果与机密拦截清单。 */
struct KnowledgeRetrievalResult {
    QList<WorldbookEntry> pinnedLore;
    QList<WorldbookEntry> triggeredLore;
    QList<WorldbookEntry> ftsRecalledLore;
    QList<CharacterMemoryEntry> pinnedMemories;
    QList<CharacterMemoryEntry> recalledMemories;
    QStringList blockedSecretTitles;

    int totalHitCount() const {
        return pinnedLore.size() + triggeredLore.size() + ftsRecalledLore.size()
            + pinnedMemories.size() + recalledMemories.size();
    }

    QStringList allMatchedLoreTitles() const {
        QSet<QString> seen;
        QStringList out;
        auto addAll = [&](const QList<WorldbookEntry> &list) {
            for (const auto &e : list) {
                if (!seen.contains(e.title)) {
                    seen.insert(e.title);
                    out.append(e.title);
                }
            }
        };
        addAll(pinnedLore);
        addAll(triggeredLore);
        addAll(ftsRecalledLore);
        return out;
    }
};

/** 单条用户或助手聊天消息实体（含思考链内容、耗时与流式状态）。 */
struct ChatMessage {
    bool operator==(const ChatMessage &) const = default;
    QString id = newId();
    QString role; // "user" | "assistant"
    QString content;
    QString reasoning;
    std::optional<double> thinkingSeconds;
    QString status = QStringLiteral("done"); // "streaming" | "done" | "stopped" | "error"
    QString errorMessage;
    qint64 createdAt = nowMs();
};

struct ChatRevision;

/** 完整聊天会话实体，持有乐观并发控制修订快照指针 `revision` 以防跨窗口/旧快照覆盖。 */
struct ChatSession {
    QString id = newId();
    QString title = QStringLiteral("新对话");
    QList<ChatMessage> messages;
    qint64 createdAt = nowMs();
    qint64 updatedAt = nowMs();
    std::shared_ptr<const ChatRevision> revision = {};
};

/** 主窗口内存中的角色创作工坊只读查询与活动绑定聚合视图。 */
struct CreationStudioState {
    QList<CharacterCard> characters;
    QList<CreationGroup> creationGroups;
    QMap<QString, QList<WorldbookEntry>> worldbookByGroupId;
    QMap<QString, SessionCreationBinding> bindingsBySessionId;
    std::optional<SessionCreationBinding> pendingNewSessionBinding;
    QMap<QString, QList<CharacterInvocationRecord>> invocationsByMessageId;
    QString extractingMemoryCharacterId;

    std::optional<CharacterCard> characterById(const QString &cid) const {
        if (cid.isEmpty()) return std::nullopt;
        for (const auto &c : characters) {
            if (c.id == cid) return c;
        }
        return std::nullopt;
    }

    std::optional<CreationGroup> groupById(const QString &gid) const {
        if (gid.isEmpty()) return std::nullopt;
        for (const auto &g : creationGroups) {
            if (g.id == gid) return g;
        }
        return std::nullopt;
    }

    std::optional<SessionCreationBinding> activeBinding(const QString &activeSessionId) const {
        if (!activeSessionId.isEmpty()) {
            auto it = bindingsBySessionId.constFind(activeSessionId);
            if (it != bindingsBySessionId.constEnd()) return it.value();
            return std::nullopt;
        }
        return pendingNewSessionBinding;
    }
};

} // namespace Nuwa
