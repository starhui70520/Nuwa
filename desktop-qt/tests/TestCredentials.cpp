/**
 * @file TestCredentials.cpp
 * @brief 桌面端 API 密钥凭据隔离、多协议鉴权头路由与未配置拦截安全单元测试。
 *
 * 模块职责：
 * - 使用内存网络探针 `ChannelProbe` 核验 OpenAI (`Authorization: Bearer`)、Anthropic (`x-api-key`) 与 Gemini (`x-goog-api-key`) 鉴权头互斥性、同源重定向策略及密钥绝不拼入 URL 或请求体。
 * - 验证未配置凭据、空白/非法 Base URL 或缺失端点的历史遗留 Key 在发起请求前即被阻断，且绝不清空输入框草稿。
 * - 验证 `SettingsDialog` 在切换预设、修改 Base URL 或变更协议时立即清空自定义 API Key，防止凭据跨服务商残留泄露；同时验证切回 RankAI 预设时完整保留未激活的自定义通道配置。
 *
 * 调用链与依赖：
 * - 上游：CTest / QtTest 测试运行器执行 `TestCredentials`。
 * - 下游：`TestSupport.h`、`Dialogs.h`、`MainWindow.h`、`AiOrchestrator.h`。
 *
 * 核心约束：测试仅记录布尔校验位与调用计数，绝不在断言日志中打印合成凭据明文。
 */
#include "TestSupport.h"
#include "Dialogs.h"
#include "CredentialProtector.h"

namespace {
/** 拦截并核验协议请求头、目标源站、同源重定向属性及密钥零泄露约束的内存网络探针。 */
// The probe only returns in-memory replies. Record pass/fail flags, never credential values.
class ChannelProbe final : public QNetworkAccessManager {
public:
    AppSettings selected;
    Response response{{}, 503};
    int calls = 0;
    bool matched = true;

protected:
    QNetworkReply *createRequest(Operation operation, const QNetworkRequest &request, QIODevice *body) override {
        ++calls;
        const QUrl target(selected.effectiveBaseUrl());
        const QByteArray secret = selected.effectiveSecret().toUtf8();
        const auto sent = request.url();
        const auto protocol = selected.effectiveProtocol();
        const QByteArray content = body ? body->readAll() : QByteArray{};
        matched &= operation == PostOperation && !secret.isEmpty() && !content.isEmpty()
            && !content.contains(secret) && !sent.toEncoded().contains(secret)
            && sent.host() == target.host() && sent.port() == target.port() && sent.scheme() == target.scheme()
            && request.attribute(QNetworkRequest::RedirectPolicyAttribute).toInt() == QNetworkRequest::SameOriginRedirectPolicy;
        const auto document = QJsonDocument::fromJson(content).object();
        if (protocol == ApiProtocol::Gemini) {
            matched &= sent.path().contains("/models/" + selected.effectiveModel(false) + ":streamGenerateContent");
        } else {
            matched &= document.value("model").toString() == selected.effectiveModel(false);
        }
        const QByteArray auth = request.rawHeader("Authorization");
        const QByteArray anthropic = request.rawHeader("x-api-key");
        const QByteArray gemini = request.rawHeader("x-goog-api-key");
        if (protocol == ApiProtocol::OpenAI) {
            matched &= auth == "Bearer " + secret && anthropic.isEmpty() && gemini.isEmpty();
        } else if (protocol == ApiProtocol::Anthropic) {
            matched &= auth.isEmpty() && anthropic == secret && gemini.isEmpty();
        } else {
            matched &= auth.isEmpty() && anthropic.isEmpty() && gemini == secret;
        }
        return new MemoryReply(request, response, this);
    }
};

AppSettings personalChannels(ApiProtocol protocol = ApiProtocol::OpenAI) {
    auto settings = offline(protocol);
    settings.apiKey = newId();
    settings.rankAiApiKey = newId();
    return settings;
}
}

/** API 凭据生命周期隔离、路由校验与手动记忆提炼入库契约测试套件。 */
class TestCredentials final : public QObject {
    Q_OBJECT
private slots:
    void unconfiguredDesktopDoesNotCreateARequestOrConsumeDraft() {
        QTemporaryDir temporary;
        QVERIFY(temporary.isValid());
        ChannelProbe probe;
        NuwaMainWindow window(temporary.path(), nullptr, &probe);
        auto *composer = window.findChild<ComposerTextEdit *>();
        QVERIFY(composer);
        composer->setPlainText("private draft");
        composer->submitRequested();
        QCOMPARE(probe.calls, 0);
        QCOMPARE(composer->toPlainText(), "private draft");
        QVERIFY(window.sessions().isEmpty());
        QVERIFY(window.studioState().extractingMemoryCharacterId.isEmpty());
    }

    void absentCredentialIsBlockedBeforeChatOrExtraction() {
        for (const auto mode : {AuthMode::RankAiFree, AuthMode::ApiKey}) {
            AppSettings settings = personalChannels();
            settings.authMode = mode;
            if (mode == AuthMode::RankAiFree) settings.rankAiApiKey.clear();
            else settings.apiKey.clear();
            QVERIFY(!settings.hasActiveCredential());
            QVERIFY(settings.requestIssue().contains("RankChord"));
            ChannelProbe probe;
            ChatTurnController chat(&probe, nullptr, settings, "s", "m", {}, "text",
                                    std::nullopt, std::nullopt, std::nullopt, {}, {});
            QSignalSpy finished(&chat, &ChatTurnController::finishedTurn);
            chat.start();
            QCOMPARE(finished.size(), 1);
            QCOMPARE(finished.first().at(5).toString(), "error");
            QVERIFY(finished.first().at(6).toString().contains("RankChord"));
            MemoryExtractController extract(&probe, nullptr, settings, CharacterCard{}, "private", "s");
            QSignalSpy result(&extract, &MemoryExtractController::finishedExtract);
            extract.start();
            QCOMPARE(result.size(), 1);
            QVERIFY(result.first().at(2).toString().contains("RankChord"));
            QCOMPARE(probe.calls, 0);
        }
    }

    void legacyPlaintextIsMigratedEncryptedAndInactiveChannelRetired() {
        QTemporaryDir temporary;
        QVERIFY(temporary.isValid());
        const QString personal = newId();
        const QString other = newId();
        const QJsonObject old{
            {"auth_mode", "rankai-free"}, {"api_protocol", "anthropic"}, {"rankai_api_key", personal},
            {"api_key", other}, {"api_model", "historical-model"}, {"base_url", "https://offline.invalid"},
            {"thinking_enabled", true}, {"dark_mode", true}, {"system_prompt", "historical-system"},
        };
        QFile file(temporary.filePath("settings.json"));
        QVERIFY(file.open(QIODevice::WriteOnly));
        const auto data = QJsonDocument(old).toJson();
        QCOMPARE(file.write(data), data.size());
        file.close();
        ChatDatabase db(temporary.path());
        auto loaded = db.loadSettings();
        QVERIFY(!db.settingsReadFailed());
        QVERIFY(loaded.isRankAiPreset());
        QVERIFY(loaded.effectiveSecret() == personal);
        QVERIFY(loaded.apiKey.isEmpty()); // Inactive legacy channel credential is retired, never carried forward.
        QCOMPARE(loaded.effectiveBaseUrl(), Defaults::RankAiBaseUrl);
        QCOMPARE(loaded.systemPrompt, "historical-system");
        QVERIFY(loaded.thinkingEnabled && loaded.darkMode);
        // Loading legacy plaintext must atomically rewrite the file as protected data without either legacy key.
        const auto diskBytes = [&] {
            QFile stored(temporary.filePath("settings.json"));
            return stored.open(QIODevice::ReadOnly) ? stored.readAll() : QByteArray{};
        };
        const QByteArray migrated = diskBytes();
        QVERIFY(!migrated.isEmpty());
        QVERIFY(!migrated.contains(personal.toUtf8()));
        QVERIFY(!migrated.contains(other.toUtf8()));
        QVERIFY(!migrated.contains("\"api_key\""));
        QVERIFY(!migrated.contains("\"rankai_api_key\""));
        QVERIFY(migrated.contains("\"protected_rankai_api_key\""));
        QVERIFY(migrated.contains("dpapi:"));
        const auto migratedObject = QJsonDocument::fromJson(migrated).object();
        QVERIFY(migratedObject.value("protected_rankai_api_key").isString());
        QVERIFY(!migratedObject.contains("protected_api_key"));

        const QString freshCustom = newId();
        loaded.authMode = AuthMode::ApiKey;
        loaded.apiKey = freshCustom;
        QVERIFY(db.saveSettings(loaded));
        const QByteArray switched = diskBytes();
        QVERIFY(!switched.contains(personal.toUtf8())); // Old RankAI key is gone after switching channels.
        QVERIFY(!switched.contains(other.toUtf8()));
        QVERIFY(!switched.contains(freshCustom.toUtf8()));
        QVERIFY(!switched.contains("\"api_key\""));
        QVERIFY(!switched.contains("\"rankai_api_key\""));
        const auto switchedObject = QJsonDocument::fromJson(switched).object();
        QVERIFY(switchedObject.value("protected_api_key").isString());
        QVERIFY(switchedObject.value("protected_api_key").toString().startsWith("dpapi:"));
        QVERIFY(!switchedObject.contains("protected_rankai_api_key"));

        const auto restored = db.loadSettings();
        QVERIFY(!db.settingsReadFailed());
        QVERIFY(restored.effectiveSecret() == freshCustom);
        QVERIFY(restored.apiKey == freshCustom);
        QVERIFY(restored.rankAiApiKey.isEmpty());
        QCOMPARE(restored.effectiveProtocol(), ApiProtocol::Anthropic);
        QCOMPARE(restored.effectiveModel(), "historical-model");
        QCOMPARE(restored.effectiveBaseUrl(), "https://offline.invalid");
    }

    void protectedCredentialRoundTripsForBothChannelsWithoutPlaintextOnDisk() {
        for (int choice = 0; choice < 2; ++choice) {
            QTemporaryDir temporary;
            QVERIFY(temporary.isValid());
            auto settings = personalChannels(choice == 0 ? ApiProtocol::OpenAI : ApiProtocol::Gemini);
            settings.authMode = choice == 0 ? AuthMode::RankAiFree : AuthMode::ApiKey;
            const QString activeSecret = settings.effectiveSecret();
            const QString inactiveSecret = settings.isRankAiPreset() ? settings.apiKey : settings.rankAiApiKey;
            QVERIFY(!activeSecret.isEmpty() && !inactiveSecret.isEmpty() && activeSecret != inactiveSecret);
            ChatDatabase writer(temporary.path());
            QVERIFY(writer.saveSettings(settings));
            QFile stored(temporary.filePath("settings.json"));
            QVERIFY(stored.open(QIODevice::ReadOnly));
            const QByteArray bytes = stored.readAll();
            stored.close();
            QVERIFY(!bytes.contains(activeSecret.toUtf8()));
            QVERIFY(!bytes.contains(inactiveSecret.toUtf8()));
            QVERIFY(bytes.contains("dpapi:"));
            const auto object = QJsonDocument::fromJson(bytes).object();
            QVERIFY(!object.contains("api_key"));
            QVERIFY(!object.contains("rankai_api_key"));
            const QString activeField = settings.isRankAiPreset() ? "protected_rankai_api_key" : "protected_api_key";
            const QString retiredField = settings.isRankAiPreset() ? "protected_api_key" : "protected_rankai_api_key";
            QVERIFY(object.value(activeField).isString());
            QVERIFY(object.value(activeField).toString().startsWith("dpapi:"));
            QVERIFY(!object.contains(retiredField));

            ChatDatabase reader(temporary.path());
            const auto loaded = reader.loadSettings();
            QVERIFY(!reader.settingsReadFailed());
            QCOMPARE(loaded.authMode, settings.authMode);
            QCOMPARE(loaded.effectiveSecret(), activeSecret);
            QVERIFY(loaded.effectiveSecret() != inactiveSecret);
            if (settings.isRankAiPreset()) QVERIFY(loaded.apiKey.isEmpty());
            else QVERIFY(loaded.rankAiApiKey.isEmpty());
            QCOMPARE(loaded.effectiveProtocol(), settings.effectiveProtocol());
            QCOMPARE(loaded.effectiveBaseUrl(), settings.effectiveBaseUrl());
        }
    }

    void tamperedOrMalformedProtectedSettingsFailClosed() {
        QTemporaryDir temporary;
        QVERIFY(temporary.isValid());
        auto settings = personalChannels();
        const QString secret = settings.apiKey;
        ChatDatabase writer(temporary.path());
        QVERIFY(writer.saveSettings(settings));
        QFile stored(temporary.filePath("settings.json"));
        QVERIFY(stored.open(QIODevice::ReadOnly));
        const QByteArray valid = stored.readAll();
        stored.close();
        auto object = QJsonDocument::fromJson(valid).object();
        const QString field = "protected_api_key";
        QVERIFY(object.value(field).isString());

        // 1. A single flipped ciphertext character must be rejected, clear output and protect the file from overwrite.
        QString tampered = object.value(field).toString();
        const int position = tampered.size() - 3;
        tampered[position] = tampered.at(position) == QLatin1Char('A') ? QLatin1Char('B') : QLatin1Char('A');
        auto badObject = object;
        badObject.insert(field, tampered);
        const QByteArray badBytes = QJsonDocument(badObject).toJson();
        QVERIFY(stored.open(QIODevice::WriteOnly | QIODevice::Truncate));
        QCOMPARE(stored.write(badBytes), badBytes.size());
        stored.close();
        ChatDatabase reader(temporary.path());
        const auto rejected = reader.loadSettings();
        QVERIFY(reader.settingsReadFailed());
        QVERIFY(rejected.effectiveSecret().isEmpty());
        QVERIFY(!reader.saveSettings(offline()));
        QVERIFY(stored.open(QIODevice::ReadOnly));
        QCOMPARE(stored.readAll(), badBytes);
        stored.close();

        // 2. Malformed protected values, mixed generations and missing keys must fail closed without rewriting.
        for (const QJsonObject &malformed : {
                 QJsonObject{{field, false}},
                 QJsonObject{{field, 17}},
                 QJsonObject{{field, ""}},
                 QJsonObject{{"protected_rankai_api_key", 42}},
                 QJsonObject{{field, tampered}, {"protected_rankai_api_key", tampered}},
                 QJsonObject{{"api_key", secret}, {field, object.value(field)}},
             }) {
            QJsonObject merged = object;
            for (auto it = malformed.constBegin(); it != malformed.constEnd(); ++it) merged.insert(it.key(), it.value());
            QByteArray bad = QJsonDocument(merged).toJson();
            QVERIFY(stored.open(QIODevice::WriteOnly | QIODevice::Truncate));
            QCOMPARE(stored.write(bad), bad.size());
            stored.close();
            ChatDatabase malformedReader(temporary.path());
            const auto loaded = malformedReader.loadSettings();
            QVERIFY(malformedReader.settingsReadFailed());
            QVERIFY(loaded.effectiveSecret().isEmpty());
            QVERIFY(!malformedReader.saveSettings(offline()));
            QVERIFY(stored.open(QIODevice::ReadOnly));
            QCOMPARE(stored.readAll(), bad);
            stored.close();
        }

        // 3. Restoring the valid ciphertext makes the file readable again.
        QVERIFY(stored.open(QIODevice::WriteOnly | QIODevice::Truncate));
        QCOMPARE(stored.write(valid), valid.size());
        stored.close();
        QVERIFY(reader.loadSettings().effectiveSecret() == secret);
        QVERIFY(!reader.settingsReadFailed());
    }

    void savingChannelSwitchThroughDialogRetiresTheOldKeyOnDisk() {
        QTemporaryDir temporary;
        QVERIFY(temporary.isValid());
        const auto original = personalChannels(ApiProtocol::Gemini);
        ChatDatabase db(temporary.path());
        QVERIFY(db.saveSettings(original));
        bool persisted = false;
        AppSettings callbackValue;
        SettingsDialog dialog(getPalette(false), original, [&](const AppSettings &updated) {
            callbackValue = updated;
            persisted = db.saveSettings(updated);
            return persisted;
        });
        auto *presets = dialog.findChild<QComboBox *>("providerPreset");
        auto *button = dialog.findChild<QPushButton *>("saveProviderSettings");
        QVERIFY(presets && button);
        presets->setCurrentIndex(presets->findData("rankai"));
        button->click();
        QVERIFY(persisted);
        // The dialog keeps the in-memory profile switchable, while persistence retires the custom key.
        QVERIFY(callbackValue.isRankAiPreset());
        QVERIFY(callbackValue.effectiveSecret() == original.rankAiApiKey);
        QVERIFY(callbackValue.apiKey == original.apiKey);
        QFile stored(temporary.filePath("settings.json"));
        QVERIFY(stored.open(QIODevice::ReadOnly));
        const QByteArray bytes = stored.readAll();
        stored.close();
        QVERIFY(!bytes.contains(original.apiKey.toUtf8()));
        QVERIFY(!bytes.contains(original.rankAiApiKey.toUtf8()));
        QVERIFY(bytes.contains("dpapi:"));
        QVERIFY(!bytes.contains("protected_api_key"));
        QVERIFY(bytes.contains("protected_rankai_api_key"));
        const auto restored = db.loadSettings();
        QVERIFY(!db.settingsReadFailed());
        QVERIFY(restored.isRankAiPreset());
        QVERIFY(restored.effectiveSecret() == original.rankAiApiKey);
        QVERIFY(restored.apiKey.isEmpty());
    }

    void credentialProtectorRejectsForgedAndCorruptedTokens() {
        auto &protector = systemCredentialProtector();
        const QString plain = newId();
#ifdef Q_OS_WIN
        QVERIFY(protector.isAvailable());
        QCOMPARE(protector.backendId(), QStringLiteral("windows-dpapi-v1"));
        const QString token = protector.protect(plain);
        QVERIFY(!token.isEmpty());
        QVERIFY(token.startsWith("dpapi:"));
        QVERIFY(!token.contains(plain));
        QString restored = QStringLiteral("sentinel");
        QVERIFY(protector.unprotect(token, restored));
        QVERIFY(restored == plain);
        QVERIFY(protector.protect(QString()).isEmpty());
        QString forged = token;
        const int position = forged.size() - 3;
        forged[position] = forged.at(position) == QLatin1Char('A') ? QLatin1Char('B') : QLatin1Char('A');
        restored = QStringLiteral("sentinel");
        QVERIFY(!protector.unprotect(forged, restored));
        QVERIFY(restored.isEmpty());
        for (const QString &bad : {QStringLiteral("dpapi:"), QStringLiteral("dpapi:AAAA"), QStringLiteral("plain"),
                                   QStringLiteral("dpapi:") + QString(64, QLatin1Char('A'))}) {
            restored = QStringLiteral("sentinel");
            QVERIFY(!protector.unprotect(bad, restored));
            QVERIFY(restored.isEmpty());
        }
#else
        QVERIFY(!protector.isAvailable());
        QVERIFY(protector.protect(plain).isEmpty());
        QString restored = QStringLiteral("sentinel");
        QVERIFY(!protector.unprotect(QStringLiteral("dpapi:AAAA"), restored));
        QVERIFY(restored.isEmpty());
#endif
    }

    void switchedEndpointsDoNotReuseCredentialsAndCancelKeepsPreferences() {
        const auto original = personalChannels();
        bool saved = false;
        SettingsDialog dialog(getPalette(false), original, [&](const AppSettings &) { saved = true; return true; });
        auto *presets = dialog.findChild<QComboBox *>("providerPreset");
        auto *base = dialog.findChild<QLineEdit *>("channelBaseUrl");
        auto *protocol = dialog.findChild<QComboBox *>("channelProtocol");
        auto *custom = dialog.findChild<QLineEdit *>("channelPersonalKey");
        auto *personal = dialog.findChild<QLineEdit *>("rankAiPersonalKey");
        QVERIFY(presets && base && protocol && custom && personal);
        QVERIFY(custom->text() == original.apiKey && personal->text() == original.rankAiApiKey);
        QCOMPARE(custom->echoMode(), QLineEdit::Password);
        QCOMPARE(personal->echoMode(), QLineEdit::Password);
        presets->setCurrentIndex(presets->findData("anthropic"));
        QVERIFY(custom->text().isEmpty());
        QVERIFY(personal->text() == original.rankAiApiKey);
        custom->setText(newId());
        base->setText("https://changed.invalid");
        QVERIFY(custom->text().isEmpty());
        custom->setText(newId());
        protocol->setCurrentIndex(static_cast<int>(ApiProtocol::Gemini));
        QVERIFY(custom->text().isEmpty());
        dialog.reject();
        QVERIFY(!saved);
    }

    void switchingToRankAiKeepsTheInactiveCustomProfile() {
        const auto original = personalChannels(ApiProtocol::Gemini);
        AppSettings saved;
        SettingsDialog dialog(getPalette(false), original, [&](const AppSettings &updated) {
            saved = updated;
            return true;
        });
        auto *presets = dialog.findChild<QComboBox *>("providerPreset");
        auto *button = dialog.findChild<QPushButton *>("saveProviderSettings");
        QVERIFY(presets && button);
        presets->setCurrentIndex(presets->findData("rankai"));
        button->click();
        QVERIFY(saved.isRankAiPreset() && !saved.sameChannel(original));
        QVERIFY(saved.effectiveSecret() == original.rankAiApiKey);
        QVERIFY(saved.apiKey == original.apiKey);
        QCOMPARE(saved.baseUrl, original.baseUrl);
        QCOMPARE(saved.apiProtocol, original.apiProtocol);
        QCOMPARE(saved.apiModel, original.apiModel);
    }

    void historicalKeyWithoutAnAddressDoesNotAdoptTheDefaultProvider() {
        const QString saved = newId();
        const auto historical = AppSettings::fromJson(QJsonObject{
            {"auth_mode", "api-key"}, {"api_protocol", "gemini"}, {"api_key", saved},
        });
        QVERIFY(historical.apiKey == saved);
        QVERIFY(historical.effectiveBaseUrl().isEmpty());
        QVERIFY(!historical.requestIssue().isEmpty());
        QVERIFY(!AppSettings{}.baseUrl.isEmpty());
        ChannelProbe probe;
        ChatTurnController chat(&probe, nullptr, historical, "s", "m", {}, "text",
                                std::nullopt, std::nullopt, std::nullopt, {}, {});
        chat.start();
        QVERIFY(!chat.isRunning());
        QCOMPARE(probe.calls, 0);
    }

    void noFallbackWhenTheSelectedRouteIsBlankOrInvalid() {
        for (const QString base : {QString(), QString("invalid")}) {
            auto settings = personalChannels();
            settings.baseUrl = base;
            QVERIFY(!settings.requestIssue().isEmpty());
            ChannelProbe probe;
            MemoryExtractController extract(&probe, nullptr, settings, CharacterCard{}, "private", "s");
            QSignalSpy result(&extract, &MemoryExtractController::finishedExtract);
            extract.start();
            QCOMPARE(result.size(), 1);
            QCOMPARE(probe.calls, 0);
        }
    }

    void chatAndMemoryUseTheSelectedProviderExactlyOnceOnFailure() {
        for (int choice = 0; choice < 4; ++choice) {
            auto settings = personalChannels(ApiProtocol(choice % 3));
            if (choice == 3) settings.authMode = AuthMode::RankAiFree;
            ChannelProbe probe;
            probe.selected = settings;
            ChatTurnController chat(&probe, nullptr, settings, "s", "m", {}, "text",
                                    std::nullopt, std::nullopt, std::nullopt, {}, {});
            QSignalSpy finished(&chat, &ChatTurnController::finishedTurn);
            chat.start();
            QTRY_COMPARE_WITH_TIMEOUT(finished.size(), 1, 2000);
            QCOMPARE(finished.first().at(5).toString(), "error");
            QCOMPARE(probe.calls, 1);
            QVERIFY(probe.matched);
            MemoryExtractController extract(&probe, nullptr, settings, CharacterCard{}, "private", "s");
            QSignalSpy result(&extract, &MemoryExtractController::finishedExtract);
            extract.start();
            QTRY_COMPARE_WITH_TIMEOUT(result.size(), 1, 2000);
            QVERIFY(!result.first().at(2).toString().isEmpty());
            QCOMPARE(probe.calls, 2);
            QVERIFY(probe.matched);
        }
    }

    void completedManualExtractionStoresOnlyTheRequestedCharacterMemory() {
        QTemporaryDir temporary;
        QVERIFY(temporary.isValid());
        KnowledgeDatabase db(temporary.filePath("nuwa_knowledge.db"));
        CharacterCard card;
        card.name = "Ada";
        QVERIFY(db.upsertCharacter(card));
        const auto settings = personalChannels();
        ChannelProbe probe;
        probe.selected = settings;
        probe.response = {openEvent("[{\"content\":\"remember this event\",\"keywords\":[\"event\"]}]") + done};
        MemoryExtractController extract(&probe, &db, settings, card, "private", "s");
        QSignalSpy result(&extract, &MemoryExtractController::finishedExtract);
        extract.start();
        QTRY_COMPARE_WITH_TIMEOUT(result.size(), 1, 2000);
        QVERIFY(result.first().at(2).toString().isEmpty());
        QCOMPARE(probe.calls, 1);
        QVERIFY(probe.matched);
        const auto cards = db.loadAllCharacters();
        QCOMPARE(cards.size(), 1);
        QCOMPARE(cards.first().memories.size(), 1);
        QCOMPARE(cards.first().memories.first().characterId, card.id);
        QCOMPARE(cards.first().memories.first().sourceSessionId, "s");
    }

    /** 验证远程明文 HTTP 网关被拒绝，仅本机回环地址与 HTTPS 可承载个人 API Key。 */
    void plaintextHttpCredentialsStayOnLoopback() {
        auto remote = personalChannels();
        remote.baseUrl = QStringLiteral("http://10.0.0.5:8080/v1");
        QVERIFY(!remote.requestIssue().isEmpty());
        auto loopback = personalChannels();
        loopback.baseUrl = QStringLiteral("http://127.0.0.1:11434/v1");
        QVERIFY(loopback.requestIssue().isEmpty());
        auto localhost = personalChannels();
        localhost.baseUrl = QStringLiteral("http://localhost:11434/v1");
        QVERIFY(localhost.requestIssue().isEmpty());
        auto secure = personalChannels();
        secure.baseUrl = QStringLiteral("https://gateway.example/v1");
        QVERIFY(secure.requestIssue().isEmpty());
    }

    /** FIX-27: 旧窗口切主题/思考开关时必须重读最新持久化设置并仅修补变更字段，绝不复活已清除或已切换的旧密钥。 */
    void preferenceTogglesDoNotResurrectClearedCredentials() {
        QTemporaryDir temporary;
        QVERIFY(temporary.isValid());
        auto initial = personalChannels(ApiProtocol::OpenAI);
        initial.authMode = AuthMode::ApiKey;
        initial.rankAiApiKey.clear();
        initial.darkMode = false;
        initial.thinkingEnabled = false;
        const QString retiredCustomKey = initial.apiKey;
        {
            ChatDatabase seed(temporary.path());
            QVERIFY(seed.saveSettings(initial));
        }

        ChannelProbe probeOwner, probeStale;
        {
            NuwaMainWindow owner(temporary.path(), nullptr, &probeOwner);
            NuwaMainWindow stale(temporary.path(), nullptr, &probeStale);
            QVERIFY(owner.hasWriterLock());
            QVERIFY(!stale.hasWriterLock());

            // Instance A clears the custom credential on disk.
            AppSettings cleared = owner.chatDb().loadSettings();
            QCOMPARE(cleared.effectiveSecret(), retiredCustomKey);
            cleared.apiKey.clear();
            QVERIFY(owner.chatDb().saveSettings(cleared));

            // Stale window still held retiredCustomKey in memory; toggling theme and thinking must NOT resurrect it.
            stale.toggleTheme();
            QPushButton *thinkingBtn = nullptr;
            for (auto *btn : stale.findChildren<QPushButton *>()) {
                if (btn->isCheckable() && btn->text().contains(QStringLiteral("深度思考"))) {
                    thinkingBtn = btn;
                    break;
                }
            }
            QVERIFY(thinkingBtn != nullptr);
            thinkingBtn->click();

            QFile stored(temporary.filePath(QStringLiteral("settings.json")));
            QVERIFY(stored.open(QIODevice::ReadOnly));
            const QByteArray bytes = stored.readAll();
            stored.close();
            QVERIFY(!bytes.contains(retiredCustomKey.toUtf8()));
            const auto obj = QJsonDocument::fromJson(bytes).object();
            QCOMPARE(obj.value(QStringLiteral("dark_mode")).toBool(), true);
            QCOMPARE(obj.value(QStringLiteral("thinking_enabled")).toBool(), true);
            QVERIFY(!obj.contains(QStringLiteral("protected_api_key")));
            QVERIFY(!obj.contains(QStringLiteral("protected_rankai_api_key")));
            QVERIFY(!obj.contains(QStringLiteral("api_key")));
            QVERIFY(!obj.contains(QStringLiteral("rankai_api_key")));

            ChatDatabase check(temporary.path());
            const auto reloaded = check.loadSettings();
            QVERIFY(!check.settingsReadFailed());
            QVERIFY(reloaded.darkMode);
            QVERIFY(reloaded.thinkingEnabled);
            QVERIFY(reloaded.effectiveSecret().isEmpty());

            // Stale window's live settings were refreshed too, so sending cannot reuse the retired key.
            auto *composer = stale.findChild<ComposerTextEdit *>();
            QVERIFY(composer != nullptr);
            composer->setPlainText(QStringLiteral("must not send after credential cleared"));
            composer->submitRequested();
            QCOMPARE(probeStale.calls, 0);
        }

        // Switching from custom API Key to RankAI channel must likewise survive a stale window's theme toggle.
        {
            ChatDatabase seed(temporary.path());
            QVERIFY(seed.saveSettings(initial));
        }
        {
            NuwaMainWindow owner(temporary.path(), nullptr, &probeOwner);
            NuwaMainWindow stale(temporary.path(), nullptr, &probeStale);
            AppSettings switched = owner.chatDb().loadSettings();
            const QString freshRankAiKey = newId();
            switched.authMode = AuthMode::RankAiFree;
            switched.rankAiApiKey = freshRankAiKey;
            switched.apiKey.clear();
            switched.darkMode = false;
            QVERIFY(owner.chatDb().saveSettings(switched));

            stale.toggleTheme();

            ChatDatabase check(temporary.path());
            const auto reloaded = check.loadSettings();
            QVERIFY(!check.settingsReadFailed());
            QVERIFY(reloaded.isRankAiPreset());
            QCOMPARE(reloaded.effectiveSecret(), freshRankAiKey);
            QVERIFY(reloaded.apiKey.isEmpty());
            QVERIFY(reloaded.darkMode);
        }
    }
};

QTEST_MAIN(TestCredentials)
#include "TestCredentials.moc"
