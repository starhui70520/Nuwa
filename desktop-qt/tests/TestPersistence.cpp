/**
 * @file TestPersistence.cpp
 * @brief 聊天与工坊 SQLite 事务原子回滚、损坏保护、多协议 SSE 异常流解析及草稿零丢失持久化单元测试。
 *
 * 模块职责：
 * - 验证空字符串非 `NULL` 往返、触发器 `RAISE(ABORT)` / `RAISE(IGNORE)` 与延迟外键失败下的跨库（`nuwa_chat.db` + `nuwa_knowledge.db`）原子回滚。
 * - 验证表/列缺失或 `settings.json` 截断损坏时的只读保护锁（拒绝用默认配置或空列表覆盖原数据，并在修复后通过 `reload` 无损恢复且保留输入框草稿）。
 * - 数据驱动验证 OpenAI / Anthropic / Gemini 三大协议在正常结束、空正文、无结束标记 EOF、服务端错误事件、非法 JSON 类型、超长截断、工具调用拒绝及 OpenAI `thinking` 422 降级重试下的状态机行为。
 * - 验证导演多阶段失败收敛、未知角色拦截、会话推进自动取消挂起记忆提炼、落盘失败保留内存结果与关闭窗口拦截 (`closeEvent`)。
 *
 * 调用链与依赖：
 * - 上游：CTest / QtTest 测试运行器执行 `TestPersistence`。
 * - 下游：`TestSupport.h`、`MainWindow.h`、`KnowledgeDatabase.h`、`AiOrchestrator.h`。
 *
 * 核心约束：全程使用临时目录与内存 `Replay` 网络桩，无外部 I/O 副作用。
 */
#include "TestSupport.h"
#include <QMessageBox>
#include <QSysInfo>

/** SQLite 跨库事务持久性、读失败写保护与多协议流式会话状态机测试套件。 */
class TestPersistence : public QObject {
    Q_OBJECT
private slots:
    void nullTextRoundTrip() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatSession session;
        session.messages = {message("user", "question"), message("assistant", {}, "streaming")};
        for (const QString status : {"streaming", "done", "thinking", "stopped", "error"}) {
            auto &answer = session.messages.last();
            answer.status = status == "thinking" ? "done" : status;
            answer.content = status == "streaming" ? QString() : QStringLiteral("partial or complete");
            answer.reasoning = status == "thinking" ? QStringLiteral("thought") : QString();
            answer.thinkingSeconds = status == "thinking" ? std::optional<double>(1.5) : std::nullopt;
            answer.errorMessage = status == "error" ? QStringLiteral("interrupted") : QString();
            { ChatDatabase db(temp.path()); QVERIFY(db.saveSession(session)); }
            ChatDatabase reopened(temp.path());
            const auto sessions = reopened.loadAllSessions();
            QCOMPARE(sessions.size(), 1);
            const auto &messages = sessions.first().messages;
            QCOMPARE(messages.size(), 2);
            QCOMPARE(messages.first().id, session.messages.first().id);
            QCOMPARE(messages.last().id, answer.id);
            QCOMPARE(messages.last().status, answer.status);
            QCOMPARE(messages.last().content, answer.content);
            QCOMPARE(messages.last().reasoning, answer.reasoning);
            QVERIFY(messages.last().thinkingSeconds == answer.thinkingSeconds);
            QCOMPARE(messages.last().errorMessage, answer.errorMessage);
            Probe p(temp.filePath("nuwa_chat.db"));
            QCOMPARE(p.sql("SELECT count(*) FROM messages WHERE typeof(content)='text' AND typeof(reasoning)='text' AND typeof(error_message)='text'"), "2");
        }
    }

    void rollbackJournalFullSyncIsConfiguredAndLegacyWalConverts() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        const QString chatPath = temp.filePath("nuwa_chat.db");
        const QString studioPath = temp.filePath("nuwa_knowledge.db");
        // Simulate databases left in WAL mode by an older build; both are empty files until reopened.
        {
            Probe legacyChat(chatPath);
            QCOMPARE(legacyChat.sql("PRAGMA journal_mode=WAL").toLower(), "wal");
        }
        {
            Probe legacyStudio(studioPath);
            QCOMPARE(legacyStudio.sql("PRAGMA journal_mode=WAL").toLower(), "wal");
        }

        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(studioPath);
        bool verifiedChat = false, verifiedStudio = false;
        for (const auto &name : QSqlDatabase::connectionNames()) {
            QSqlDatabase connection = QSqlDatabase::database(name, false);
            if (!connection.isOpen()) continue;
            const QFileInfo file(connection.databaseName());
            if (file != QFileInfo(chatPath) && file != QFileInfo(studioPath)) continue;
            QSqlQuery q(connection);
            QVERIFY(q.exec("PRAGMA journal_mode") && q.next());
            QCOMPARE(q.value(0).toString().toLower(), QStringLiteral("delete"));
            q.finish();
            QVERIFY(q.exec("PRAGMA synchronous") && q.next());
            QCOMPARE(q.value(0).toInt(), 2); // FULL: rollback journals are synced before database pages change.
            q.finish();
            if (file == QFileInfo(chatPath)) verifiedChat = true;
            else verifiedStudio = true;
        }
        QVERIFY(verifiedChat && verifiedStudio);
        QVERIFY(!QFileInfo::exists(chatPath + "-wal"));
        QVERIFY(!QFileInfo::exists(studioPath + "-wal"));

        // The converted databases still support normal single-database and cross-database transactions.
        ChatSession session;
        session.messages = {message("user", "question"), message("assistant", "answer")};
        SessionCreationBinding binding;
        binding.sessionId = session.id;
        binding.mode = SessionRoleMode::CreationSession;
        binding.groupId = "group";
        QVERIFY(chat.saveSession(session, binding));
        Probe studioCheck(studioPath);
        QCOMPARE(studioCheck.sql("PRAGMA journal_mode").toLower(), QStringLiteral("delete"));
        QCOMPARE(studioCheck.sql("SELECT count(*) FROM session_creation_bindings WHERE session_id='" + session.id + "'"), "1");
        QCOMPARE(chat.loadAllSessions().size(), 1);
        QVERIFY(studio.loadAllCharacters().isEmpty()); // Read path over the converted database succeeds.
    }

    void crossDatabaseWriteFailsClosedWhileStudioRemainsWal() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        const QString studioPath = temp.filePath("nuwa_knowledge.db");
        { KnowledgeDatabase studio(studioPath); }
        ChatSession session;
        session.id = "must-rollback";
        session.messages = {message("user", "question"), message("assistant", "answer")};
        SessionCreationBinding binding;
        binding.sessionId = session.id;
        binding.mode = SessionRoleMode::CreationSession;
        binding.groupId = "group";
        {
            Probe raw(studioPath);
            QCOMPARE(raw.sql("PRAGMA journal_mode=WAL").toLower(), "wal");
            // Hold a read snapshot open so the attached database cannot be converted away from WAL for this write.
            raw.sql("BEGIN");
            QCOMPARE(raw.sql("SELECT count(*) FROM characters"), "0");
            QVERIFY(!chat.saveSession(session, binding));
            raw.sql("ROLLBACK");
        }

        // The main database write was rolled back with the refused cross-database transaction.
        {
            Probe chatCheck(temp.filePath("nuwa_chat.db"));
            QCOMPARE(chatCheck.sql("SELECT count(*) FROM sessions"), "0");
            QCOMPARE(chatCheck.sql("SELECT count(*) FROM messages"), "0");
        }
        // Once the blocker leaves, the legacy WAL studio database is converted and the same write commits atomically.
        QVERIFY(chat.saveSession(session, binding));
        Probe converted(studioPath);
        QCOMPARE(converted.sql("PRAGMA journal_mode").toLower(), QStringLiteral("delete"));
        Probe chatCheck(temp.filePath("nuwa_chat.db"));
        QCOMPARE(chatCheck.sql("SELECT count(*) FROM sessions WHERE id='must-rollback'"), "1");
        QCOMPARE(converted.sql("SELECT count(*) FROM session_creation_bindings WHERE session_id='must-rollback'"), "1");
        QCOMPARE(chatCheck.sql("PRAGMA quick_check"), "ok");
    }

    void chatRollbackAndRetry() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase db(temp.path());
        ChatSession s;
        s.title = "before";
        s.messages = {message("user", "first"), message("assistant", "reply")};
        QVERIFY(db.saveSession(s));
        Probe p(temp.filePath("nuwa_chat.db"));
        const auto state = [&] { return p.sql("SELECT title||'/'||(SELECT group_concat(seq) FROM "
                                                "(SELECT seq FROM messages ORDER BY seq)) FROM sessions"); };
        s.title = "after";
        s.messages << message("user", "next");
        for (const QString failure : {"RAISE(ABORT,'reject')", "RAISE(IGNORE)"}) {
            p.sql("CREATE TRIGGER reject BEFORE INSERT ON messages WHEN NEW.seq=1 BEGIN SELECT " + failure + "; END");
            QVERIFY(!db.saveSession(s));
            QCOMPARE(state(), "before/0,1");
            p.sql("DROP TRIGGER reject");
        }
        for (int i = 0; i < 4; ++i) {
            auto invalid = s;
            if (i == 0) invalid.messages.last().id.clear();
            if (i == 1) invalid.messages.last().role = "unknown";
            if (i == 2) invalid.messages.last().status = "unknown";
            if (i == 3) invalid.messages.last().id = invalid.messages.first().id;
            QVERIFY(!db.saveSession(invalid));
            QCOMPARE(state(), "before/0,1");
        }
        QVERIFY(db.saveSession(s));
        QCOMPARE(state(), "after/0,1,2");
        p.sql("CREATE TRIGGER reject BEFORE DELETE ON sessions BEGIN SELECT RAISE(ABORT,'reject'); END");
        QVERIFY(!db.deleteSession(s.id));
        QCOMPARE(state(), "after/0,1,2");
    }

    void failedReadsCannotReplaceHistoryOrMemories() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase db(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        ChatSession s;
        s.messages = {message("user", "first"), message("assistant", "reply"),
                      message("user", "next"), message("assistant", "second")};
        CharacterCard card;
        card.id = "card";
        card.name = "original";
        card.memories = {memory("first"), memory("second")};
        QVERIFY(db.saveSession(s));
        QVERIFY(studio.upsertCharacter(card));
        Probe chat(temp.filePath("nuwa_chat.db"));
        Probe knowledge(temp.filePath("nuwa_knowledge.db"));
        for (const QString table : {"messages", "sessions"}) {
            chat.sql("ALTER TABLE " + table + " RENAME TO missing");
            QVERIFY(db.loadAllSessions().isEmpty());
            QVERIFY(db.historyReadFailed());
            chat.sql("ALTER TABLE missing RENAME TO " + table);
            auto empty = s;
            empty.messages.clear();
            QVERIFY(!db.saveSession(empty));
            auto restored = db.loadAllSessions();
            QVERIFY(!db.historyReadFailed());
            QCOMPARE(restored.size(), 1);
            QCOMPARE(restored.first().messages.size(), 4);
            QCOMPARE(restored.first().messages.last().content, "second");
            QVERIFY(db.saveSession(restored.first()));
        }
        for (const QString table : {"character_memories", "characters"}) {
            knowledge.sql("ALTER TABLE " + table + " RENAME TO missing");
            QVERIFY(studio.loadAllCharacters().isEmpty());
            QVERIFY(studio.characterReadFailed());
            knowledge.sql("ALTER TABLE missing RENAME TO " + table);
            auto empty = card;
            empty.name = "changed";
            empty.memories.clear();
            QVERIFY(!studio.upsertCharacter(empty));
            const auto restored = studio.loadAllCharacters();
            QVERIFY(!studio.characterReadFailed());
            QCOMPARE(restored.size(), 1);
            QCOMPARE(restored.first().memories.size(), 2);
            QCOMPARE(restored.first().name, "original");
            QVERIFY(studio.upsertCharacter(restored.first()));
            QCOMPARE(knowledge.sql("SELECT count(*) FROM knowledge_fts_docs WHERE active=1"), "2");
        }
    }

    void retryReadKeepsDraftAndRestoresCompleteRecords() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase db(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        ChatSession session;
        session.messages = {message("user", "first"), message("assistant", "reply")};
        CharacterCard card;
        card.id = "card";
        card.name = "name";
        card.memories = {memory("old")};
        QVERIFY(db.saveSession(session));
        QVERIFY(studio.upsertCharacter(card));
        Probe chat(temp.filePath("nuwa_chat.db"));
        Probe knowledge(temp.filePath("nuwa_knowledge.db"));
        chat.sql("ALTER TABLE messages RENAME COLUMN reasoning TO missing");
        knowledge.sql("ALTER TABLE character_memories RENAME COLUMN content TO missing");
        Replay net;
        NuwaMainWindow window(temp.path(), nullptr, &net);
        window.show();
        QVERIFY(window.sessions().isEmpty());
        QVERIFY(window.studioState().characters.isEmpty());
        auto *composer = window.findChild<ComposerTextEdit *>();
        QVERIFY(composer);
        composer->setPlainText("keep me");
        composer->submitRequested();
        QCOMPARE(composer->toPlainText(), "keep me");
        QVERIFY(net.requests.isEmpty());
        QLabel *retry = nullptr;
        for (auto *label : window.findChildren<QLabel *>()) {
            if (label->text().contains(QStringLiteral("href=\"reload\""))) retry = label;
        }
        QVERIFY(retry && retry->isVisible());
        chat.sql("ALTER TABLE messages RENAME COLUMN missing TO reasoning");
        knowledge.sql("ALTER TABLE character_memories RENAME COLUMN missing TO content");
        retry->linkActivated("reload");
        QCOMPARE(window.sessions().size(), 1);
        QCOMPARE(window.sessions().first().messages.size(), 2);
        QCOMPARE(window.studioState().characters.size(), 1);
        QCOMPARE(window.studioState().characters.first().memories.size(), 1);
        QCOMPARE(composer->toPlainText(), "keep me");
        QVERIFY(!retry->text().contains(QStringLiteral("重试读取")));
        QVERIFY(net.requests.isEmpty());
    }

    void damagedSettingsDoNotOverwriteOrUseDefaultRoute() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase db(temp.path());
        QVERIFY(db.saveSettings(offline()));
        QFile file(temp.filePath("settings.json"));
        QVERIFY(file.open(QIODevice::ReadOnly));
        const auto valid = file.readAll();
        file.close();
        for (const QByteArray &bad : {valid.left(valid.size() / 2),
                                      QByteArray(R"({"auth_mode":"unknown","api_key":"synthetic"})"),
                                      QByteArray(R"({"auth_mode":"api-key","api_key":false})")}) {
            QVERIFY(file.open(QIODevice::WriteOnly | QIODevice::Truncate));
            QCOMPARE(file.write(bad), bad.size());
            file.close();
            Replay net;
            NuwaMainWindow window(temp.path(), nullptr, &net);
            QVERIFY(window.chatDb().settingsReadFailed());
            window.toggleTheme();
            QVERIFY(file.open(QIODevice::ReadOnly));
            QCOMPARE(file.readAll(), bad);
            file.close();
            auto *composer = window.findChild<ComposerTextEdit *>();
            QVERIFY(composer);
            composer->setPlainText("keep this here");
            composer->submitRequested();
            QVERIFY(net.requests.isEmpty());
            QCOMPARE(composer->toPlainText(), "keep this here");
            QVERIFY(file.open(QIODevice::WriteOnly | QIODevice::Truncate));
            QCOMPARE(file.write(valid), valid.size());
            file.close();
            for (auto *label : window.findChildren<QLabel *>()) {
                if (label->text().contains(QStringLiteral("重试读取"))) label->linkActivated("reload");
            }
            QVERIFY(!window.chatDb().settingsReadFailed());
            net.responses = {{openText + done}};
            composer->submitRequested();
            QCOMPARE(net.requests.size(), 1);
            QVERIFY(net.requests.first().contains("offline-model"));
            QTRY_COMPARE_WITH_TIMEOUT(window.sessions().first().messages.last().status, "done", 2000);
        }
    }

    void transactionBeginAndCommitFailures() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase db(temp.path());
        ChatSession s;
        s.messages = {message("user", "q"), message("assistant", "a")};
        QVERIFY(db.saveSession(s));
        QSqlDatabase connection;
        for (const auto &name : QSqlDatabase::connectionNames()) {
            const auto candidate = QSqlDatabase::database(name);
            if (candidate.databaseName() == temp.filePath("nuwa_chat.db")) connection = candidate;
        }
        QVERIFY(connection.isOpen());
        QVERIFY(connection.transaction());
        s.title = "changed";
        QVERIFY(!db.saveSession(s));
        QVERIFY(connection.rollback());
        QSqlQuery setup(connection);
        QVERIFY(setup.exec("PRAGMA foreign_keys=ON"));
        Probe p(temp.filePath("nuwa_chat.db"));
        p.sql("CREATE TABLE parent(id INTEGER PRIMARY KEY)");
        p.sql("CREATE TABLE child(id INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED)");
        p.sql("CREATE TRIGGER deferred AFTER INSERT ON messages BEGIN INSERT INTO child VALUES(7); END");
        QVERIFY(!db.saveSession(s));
        QCOMPARE(p.sql("SELECT count(*) FROM child"), "0");
        QVERIFY(p.sql("SELECT title FROM sessions") != s.title);
        p.sql("DROP TRIGGER deferred");
        QVERIFY(db.saveSession(s));
        QCOMPARE(p.sql("SELECT title FROM sessions"), s.title);
    }

    void characterAndIndexRollback() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        const auto path = temp.filePath("nuwa_knowledge.db");
        KnowledgeDatabase db(path);
        CharacterCard card;
        card.id = "card";
        card.name = "before";
        card.memories = {memory("old")};
        QVERIFY(db.upsertCharacter(card));
        Probe p(path);
        const auto state = [&] { return p.sql(
            "SELECT name||'/'||(SELECT group_concat(id) FROM (SELECT id FROM character_memories ORDER BY id))"
            "||'/'||(SELECT group_concat(entity_id) FROM (SELECT entity_id FROM knowledge_fts_docs "
            "WHERE active=1 ORDER BY entity_id)) FROM characters"); };
        QCOMPARE(state(), "before/old/old");
        card.name = "after";
        card.memories = {memory("a"), memory("b")};
        for (const QString target : {"INSERT ON character_memories WHEN NEW.id='b'",
                                     "INSERT ON knowledge_fts_docs WHEN NEW.entity_id='b'",
                                     "UPDATE ON knowledge_fts_docs WHEN NEW.active=0"}) {
            p.sql("CREATE TRIGGER reject BEFORE " + target + " BEGIN SELECT RAISE(ABORT,'reject'); END");
            QVERIFY(!db.upsertCharacter(card));
            QCOMPARE(state(), "before/old/old");
            p.sql("DROP TRIGGER reject");
        }
        p.sql("CREATE TRIGGER reject BEFORE UPDATE ON knowledge_fts_docs BEGIN SELECT RAISE(IGNORE); END");
        QVERIFY(!db.upsertCharacter(card));
        QCOMPARE(state(), "before/old/old");
        p.sql("DROP TRIGGER reject");
        p.sql("CREATE TRIGGER reject BEFORE INSERT ON character_memories WHEN NEW.id='b' BEGIN SELECT RAISE(ABORT,'reject'); END");
        QVERIFY(!db.upsertCharacterMemories(card.memories));
        QCOMPARE(state(), "before/old/old");
        p.sql("DROP TRIGGER reject");
        QVERIFY(db.upsertCharacter(card));
        QCOMPARE(state(), "after/a,b/a,b");
        p.sql("DROP TABLE knowledge_fts");
        card.name = "invalid";
        QVERIFY(!db.upsertCharacter(card));
        QCOMPARE(state(), "after/a,b/a,b");
    }

    void membershipAndWorldbookRollback() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        const auto path = temp.filePath("nuwa_knowledge.db");
        KnowledgeDatabase db(path);
        Probe p(path);
        p.sql("CREATE TRIGGER reject BEFORE INSERT ON worldbook_entries BEGIN SELECT RAISE(ABORT,'reject'); END");
        QVERIFY(db.seedDemoProject().id.isEmpty());
        QCOMPARE(p.sql("SELECT count(*) FROM characters"), "0");
        QCOMPARE(p.sql("SELECT count(*) FROM knowledge_fts_docs"), "0");
        p.sql("DROP TRIGGER reject");
        CreationGroup group;
        group.name = "group";
        QVERIFY(db.upsertCreationGroup(group));
        CharacterCard card;
        card.name = "name";
        p.sql("CREATE TRIGGER reject BEFORE UPDATE ON creation_groups BEGIN SELECT RAISE(ABORT,'reject'); END");
        QVERIFY(!db.upsertCharacter(card, group.id));
        QVERIFY(db.loadAllCharacters().isEmpty());
        WorldbookEntry lore;
        lore.groupId = group.id;
        lore.title = "entry";
        lore.content = "details";
        QVERIFY(!db.upsertWorldbookEntry(lore));
        QVERIFY(db.loadAllWorldbookByGroup().isEmpty());
        QCOMPARE(p.sql("SELECT count(*) FROM knowledge_fts_docs"), "0");
        p.sql("DROP TRIGGER reject");
        QVERIFY(db.upsertCharacter(card, group.id));
        QVERIFY(db.upsertWorldbookEntry(lore));
        p.sql("CREATE TRIGGER reject BEFORE UPDATE ON creation_groups BEGIN SELECT RAISE(ABORT,'reject'); END");
        QVERIFY(!db.deleteCharacter(card.id));
        QCOMPARE(db.loadAllCharacters().size(), 1);
        QVERIFY(db.loadAllCreationGroups().first().characterIds.contains(card.id));
        p.sql("DROP TRIGGER reject");
        QVERIFY(db.deleteCharacter(card.id));
        QVERIFY(db.loadAllCreationGroups().first().characterIds.isEmpty());
        p.sql("CREATE TRIGGER reject BEFORE DELETE ON creation_groups BEGIN SELECT RAISE(ABORT,'reject'); END");
        QVERIFY(!db.deleteCreationGroup(group.id));
        QCOMPARE(p.sql("SELECT count(*) FROM knowledge_fts_docs WHERE active=1"), "1");
        QCOMPARE(db.loadAllWorldbookByGroup().value(group.id).size(), 1);
    }

    void sessionBindingAndCallsRollback() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        const auto path = temp.filePath("nuwa_knowledge.db");
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(path);
        Probe p(path);
        ChatSession s;
        s.messages = {message("user", "q"), message("assistant", {}, "streaming")};
        SessionCreationBinding binding;
        binding.sessionId = s.id;
        binding.groupId = "group";
        p.sql("CREATE TRIGGER reject BEFORE INSERT ON session_creation_bindings BEGIN SELECT RAISE(ABORT,'reject'); END");
        QVERIFY(!chat.saveSession(s, binding));
        QVERIFY(chat.loadAllSessions().isEmpty());
        p.sql("DROP TRIGGER reject");
        QVERIFY(chat.saveSession(s, binding));
        QVERIFY(studio.loadAllSessionBindings().contains(s.id));
        auto &answer = s.messages.last();
        answer.content = "final";
        answer.status = "done";
        CharacterInvocationRecord call;
        call.sessionId = s.id;
        call.assistantMessageId = answer.id;
        call.characterId = "character";
        call.characterName = "name";
        call.status = CharacterCallStatus::Done;
        p.sql("CREATE TRIGGER reject BEFORE INSERT ON message_character_calls BEGIN SELECT RAISE(ABORT,'reject'); END");
        QVERIFY(!chat.saveSession(s, std::nullopt, {call}));
        QCOMPARE(chat.loadAllSessions().first().messages.last().status, "streaming");
        p.sql("DROP TRIGGER reject");
        QVERIFY(chat.saveSession(s, std::nullopt, {call}));
        QCOMPARE(studio.loadCharacterCallsForSession(s.id).value(answer.id).size(), 1);
        p.sql("CREATE TRIGGER reject BEFORE DELETE ON message_character_calls BEGIN SELECT RAISE(ABORT,'reject'); END");
        QVERIFY(!chat.deleteSession(s.id, true));
        QCOMPARE(chat.loadAllSessions().first().messages.last().content, "final");
        QVERIFY(studio.loadAllSessionBindings().contains(s.id));
        p.sql("DROP TRIGGER reject");
        QVERIFY(chat.deleteSession(s.id, true));
        QVERIFY(chat.loadAllSessions().isEmpty());
        QVERIFY(studio.loadAllSessionBindings().isEmpty());
        QVERIFY(studio.loadCharacterCallsForSession(s.id).isEmpty());
    }

    void streams_data() {
        QTest::addColumn<int>("protocol");
        QTest::addColumn<QByteArray>("data");
        QTest::addColumn<QString>("status");
        QTest::addColumn<QString>("content");
        const auto row = [](const char *name, ApiProtocol protocol, const QByteArray &bytes, bool ok, const QString &answer) {
            QTest::newRow(name) << int(protocol) << bytes << QString(ok ? "done" : "error") << answer;
        };
        const QByteArray anthropicText = "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\n"
                                         "data: \"delta\":{\"type\":\"text_delta\",\"text\":\"reply\"}}\n\n";
        const QByteArray anthropicStop = "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
        const QByteArray geminiText = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"reply\"}]}}]}\n\n";
        const QByteArray geminiStop = "data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}";
        const auto ai = ApiProtocol::OpenAI;
        const auto claude = ApiProtocol::Anthropic;
        const auto gemini = ApiProtocol::Gemini;
        for (const auto protocol : {ai, claude, gemini}) {
            const auto text = protocol == ai ? openText : (protocol == claude ? anthropicText : geminiText);
            const auto stop = protocol == ai ? done : (protocol == claude ? anthropicStop : geminiStop);
            const auto name = apiProtocolKey(protocol).toLatin1();
            row(name + "-success", protocol, text + stop, true, "reply");
            row(name + "-empty", protocol, stop, false, {});
            row(name + "-eof", protocol, text, false, "reply");
            row(name + "-error", protocol, error, false, {});
            row(name + "-partial-error", protocol, text + error + stop, false, "reply");
            row(name + "-malformed", protocol, text + "data: {bad}\n\n" + stop, false, "reply");
            row(name + "-event-error", protocol, text + "event: error\ndata: {}\n\n" + stop, false, "reply");
        }
        row("openai-invalid-text", ai, openText + "data: {\"choices\":[{\"delta\":{\"content\":42}}]}\n\n" + done, false, "reply");
        row("openai-after-stop", ai, openText + done + openText, false, "reply");
        row("anthropic-invalid-text", claude, anthropicText + "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":42}}\n\n" + anthropicStop, false, "reply");
        row("gemini-invalid-text", gemini, geminiText + "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":42}]}}]}\n\n" + geminiStop, false, "reply");
        row("openai-reason", ai, openText + "data: {\"choices\":[{\"finish_reason\":\"stop\"}]}", true, "reply");
        row("openai-length", ai, openText + "data: {\"choices\":[{\"finish_reason\":\"length\"}]}\n\n" + done, false, "reply");
        row("openai-tool", ai, openText + "data: {\"choices\":[{\"finish_reason\":\"tool_calls\"}]}\n\n" + done, false, "reply");
        row("openai-thinking-only", ai, "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"h\"}}]}\n\n" + done, false, {});
        row("anthropic-length", claude, anthropicText + "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}\n\n" + anthropicStop, false, "reply");
        row("gemini-length", gemini, geminiText + "data: {\"candidates\":[{\"finishReason\":\"MAX_TOKENS\"}]}", false, "reply");
        row("gemini-safety", gemini, geminiText + "data: {\"candidates\":[{\"finishReason\":\"SAFETY\"}]}", false, "reply");
        row("openai-utf8", ai, openEvent(QStringLiteral("部分内容🌱")) + done, true, QStringLiteral("部分内容🌱"));
    }

    void streams() {
        QFETCH(int, protocol);
        QFETCH(QByteArray, data);
        QFETCH(QString, status);
        QFETCH(QString, content);
        Replay net;
        net.responses.append(Response{data});
        const QList<ChatMessage> history = {
            message("assistant", "reject-orphan"), message("user", "valid-question"), message("assistant", "valid-answer"),
            message("user", "reject-question"), message("assistant", "reject-answer", "error"),
            message("user", "reject-stopped"), message("assistant", "reject-partial", "stopped"),
            message("user", "reject-inflight"), message("assistant", "reject-stream", "streaming"),
            message("user", "reject-empty"), message("assistant", "  "), message("user", "reject-last")
        };
        ChatTurnController turn(&net, nullptr, offline(ApiProtocol(protocol)), "s", "m", history, "current",
                                std::nullopt, std::nullopt, std::nullopt, {}, {});
        QSignalSpy finished(&turn, &ChatTurnController::finishedTurn);
        turn.start();
        QTRY_COMPARE_WITH_TIMEOUT(finished.count(), 1, 2000);
        const auto args = finished.first();
        QCOMPARE(args.at(1).toString(), content);
        QCOMPARE(args.at(5).toString(), status);
        QCOMPARE(args.at(6).toString().isEmpty(), status == "done");
        QVERIFY(!args.at(6).toString().contains("private-marker"));
        QCOMPARE(net.requests.size(), 1);
        const auto &body = net.requests.first();
        QVERIFY(QJsonDocument::fromJson(body).isObject());
        QVERIFY(!body.contains("reject-"));
        QCOMPARE(body.count("valid-question"), 1);
        QCOMPARE(body.count("valid-answer"), 1);
        QCOMPARE(body.count("current"), 1);
    }

    void transportCancellationAndNoOutputReplay() {
        for (int scenario = 0; scenario < 4; ++scenario) {
            Replay net;
            auto settings = offline();
            settings.thinkingEnabled = true;
            settings.baseUrl = "https://rankai.rankchord.com.offline.invalid";
            if (scenario == 0) net.responses = {{openText, 200, true}};
            if (scenario == 1) net.responses = {{openText + done, 200, false, true}};
            if (scenario == 2) net.responses = {{openText + done, 422}};
            if (scenario == 3) net.responses = {{error, 422}, {openText + done}};
            ChatTurnController turn(&net, nullptr, settings, "s", "m", {}, "q", {}, {}, {}, {}, {});
            QSignalSpy finished(&turn, &ChatTurnController::finishedTurn);
            turn.start();
            if (scenario == 0) {
                QCoreApplication::processEvents();
                turn.cancel();
            }
            QTRY_COMPARE_WITH_TIMEOUT(finished.count(), 1, 2000);
            QCOMPARE(finished.first().at(1).toString(), "reply");
            QCOMPARE(finished.first().at(5).toString(), scenario == 0 ? "stopped" : scenario == 3 ? "done" : "error");
            QCOMPARE(net.requests.size(), scenario == 3 ? 2 : 1);
            if (scenario == 3) {
                QVERIFY(net.requests.first().contains("\"thinking\""));
                QVERIFY(!net.requests.last().contains("\"thinking\""));
            }
        }
    }

    void directorStages() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        KnowledgeDatabase db(temp.filePath("nuwa_knowledge.db"));
        CharacterCard card;
        card.name = "Ada";
        CreationGroup group;
        group.name = "project";
        group.characterIds = {card.id};
        SessionCreationBinding binding;
        binding.sessionId = "s";
        binding.groupId = group.id;
        const auto call = openEvent("intro<call_character name=\"Ada\"><prompt>question</prompt></call_character>extra text after the closed tag");
        for (int stage = 0; stage < 4; ++stage) {
            Replay net;
            net.responses = {{call + (stage == 0 ? error : done)}, {openEvent("actor") + (stage == 1 ? error : done)},
                             {openEvent("summary") + (stage == 2 ? error : done)}};
            ChatTurnController turn(&net, &db, offline(), "s", "m", {}, "q", binding, group, {}, {card}, {});
            QSignalSpy finished(&turn, &ChatTurnController::finishedTurn);
            turn.start();
            QTRY_COMPARE_WITH_TIMEOUT(finished.count(), 1, 2000);
            QCOMPARE(finished.first().at(5).toString(), stage == 3 ? "done" : "error");
            QCOMPARE(net.requests.size(), std::min(3, stage + 1));
            if (stage >= 2) QVERIFY(net.requests.last().contains("actor"));
        }
    }

    void unknownDirectorTargetDoesNotCallFirstCharacter() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        KnowledgeDatabase db(temp.filePath("nuwa_knowledge.db"));
        CharacterCard card;
        card.name = "Ada";
        CreationGroup group;
        group.name = "project";
        group.characterIds = {card.id};
        SessionCreationBinding binding;
        binding.sessionId = "s";
        binding.groupId = group.id;
        Replay net;
        net.responses = {{openEvent("intro<call_character name=\"Bob\"><prompt>private</prompt></call_character>") + done}};
        ChatTurnController turn(&net, &db, offline(), "s", "m", {}, "q", binding, group, {}, {card}, {});
        QSignalSpy finished(&turn, &ChatTurnController::finishedTurn);
        QSignalSpy calls(&turn, &ChatTurnController::invocationsUpdated);
        turn.start();
        QTRY_COMPARE_WITH_TIMEOUT(finished.count(), 1, 2000);
        QCOMPARE(finished.first().at(5).toString(), "error");
        QCOMPARE(net.requests.size(), 1);
        QCOMPARE(calls.count(), 0);
    }

    void advancingTheSourceCancelsPendingMemories() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase db(temp.path());
        QVERIFY(db.saveSettings(offline()));
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        CharacterCard card;
        card.id = "card";
        card.name = "Ada";
        card.memories = {memory("old")};
        QVERIFY(studio.upsertCharacter(card));
        ChatSession session;
        session.messages = {message("user", "old question"), message("assistant", "old answer")};
        SessionCreationBinding link;
        link.mode = SessionRoleMode::CharacterChat;
        link.sessionId = session.id;
        link.characterId = card.id;
        QVERIFY(db.saveSession(session, link));
        Replay net;
        net.responses = {{openEvent("[{\"content\":\"stale memory\"}]") + done}, {openText + done}};
        NuwaMainWindow window(temp.path(), nullptr, &net);
        window.selectSession(session.id);
        window.show();
        auto *composer = window.findChild<ComposerTextEdit *>();
        QVERIFY(composer);
        QPushButton *extract = nullptr;
        for (auto *button : window.findChildren<QPushButton *>()) {
            if (button->text().contains(QStringLiteral("提炼关键记忆"))) extract = button;
        }
        QVERIFY(extract);
        const auto approve = [&](QMessageBox::StandardButton choice) {
            bool correctPrompt = false;
            QObject lifetime;
            QTimer::singleShot(0, &lifetime, [&] {
                auto *confirm = qobject_cast<QMessageBox *>(QApplication::activeModalWidget());
                if (!confirm) return;
                correctPrompt = confirm->objectName() == "confirmMemoryExtraction"
                    && confirm->text().contains("offline.invalid")
                    && confirm->text().contains(QStringLiteral("额外费用"))
                    && confirm->defaultButton() == confirm->button(QMessageBox::No);
                confirm->done(choice);
            });
            extract->click();
            return correctPrompt;
        };
        QVERIFY(approve(QMessageBox::No));
        QVERIFY(net.requests.isEmpty());
        QVERIFY(window.studioState().extractingMemoryCharacterId.isEmpty());
        QVERIFY(approve(QMessageBox::Yes));
        QCOMPARE(net.requests.size(), 1);
        QCOMPARE(window.studioState().extractingMemoryCharacterId, card.id);
        composer->setPlainText("new situation");
        composer->submitRequested();
        QVERIFY(window.studioState().extractingMemoryCharacterId.isEmpty());
        QTRY_COMPARE_WITH_TIMEOUT(window.sessions().first().messages.last().status, "done", 2000);
        QCOMPARE(net.requests.size(), 2);
        QCOMPARE(studio.loadAllCharacters().first().memories.size(), 1);
        QCOMPARE(studio.loadAllCharacters().first().memories.first().id, "old");
    }

    void windowDraftRetryAndClose() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase db(temp.path());
        QVERIFY(db.saveSettings(offline()));
        Replay net;
        net.responses = {{openText + done}};
        NuwaMainWindow window(temp.path(), nullptr, &net);
        window.show();
        auto *composer = window.findChild<ComposerTextEdit *>();
        QVERIFY(composer);
        window.seedDemoProject();
        const auto group = window.studioState().creationGroups.value(0);
        QVERIFY(!group.name.isEmpty());
        window.startCreationSession(group.id);
        Probe p(temp.filePath("nuwa_chat.db"));
        p.sql("CREATE TRIGGER reject BEFORE INSERT ON messages WHEN NEW.seq=1 BEGIN SELECT RAISE(ABORT,'reject'); END");
        composer->setPlainText("  draft  ");
        composer->submitRequested();
        QCOMPARE(composer->toPlainText(), "  draft  ");
        QVERIFY(window.sessions().isEmpty());
        QVERIFY(window.studioState().pendingNewSessionBinding.has_value());
        QVERIFY(window.knowledgeDb().loadAllSessionBindings().isEmpty());
        QVERIFY(net.requests.isEmpty());
        p.sql("DROP TRIGGER reject");
        p.sql("CREATE TRIGGER reject BEFORE INSERT ON messages WHEN NEW.role='assistant' AND NEW.status='done' "
              "BEGIN SELECT RAISE(ABORT,'reject'); END");
        composer->submitRequested();
        QTRY_COMPARE_WITH_TIMEOUT(window.sessions().first().messages.last().status, "done", 2000);
        QCOMPARE(window.sessions().first().messages.last().content, "reply");
        QCOMPARE(net.requests.size(), 1);
        QCOMPARE(db.loadAllSessions().first().messages.last().status, "streaming");
        QLabel *retry = nullptr;
        for (auto *label : window.findChildren<QLabel *>()) {
            if (label->text().contains(QStringLiteral("href=\"retry\""))) retry = label;
        }
        QVERIFY(retry && retry->isVisible());
        composer->setPlainText("newer draft");
        composer->submitRequested();
        QCOMPARE(composer->toPlainText(), "newer draft");
        QCOMPARE(net.requests.size(), 1);
        QTimer::singleShot(0, &window, [] {
            if (auto *box = qobject_cast<QMessageBox *>(QApplication::activeModalWidget())) {
                box->done(QMessageBox::Cancel);
            }
        });
        QVERIFY(!window.close());
        QVERIFY(window.isVisible());
        p.sql("DROP TRIGGER reject");
        retry->linkActivated("retry");
        QCOMPARE(net.requests.size(), 1);
        QCOMPARE(composer->toPlainText(), "newer draft");
        QCOMPARE(db.loadAllSessions().first().messages.last().content, "reply");
        QVERIFY(!retry->text().contains(QStringLiteral("重试保存")));
        QVERIFY(window.close());
    }

    void stopAndRestart() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        { ChatDatabase db(temp.path()); QVERIFY(db.saveSettings(offline())); }
        Replay net;
        net.responses = {{openEvent("stopped-output"), 200, true}, {openText + done}};
        QString sessionId;
        {
            NuwaMainWindow window(temp.path(), nullptr, &net);
            auto *composer = window.findChild<ComposerTextEdit *>();
            QVERIFY(composer);
            composer->setPlainText("stopped-input");
            composer->submitRequested();
            QCoreApplication::processEvents();
            window.startNormalNewChat();
            sessionId = window.sessions().first().id;
        }
        NuwaMainWindow reopened(temp.path(), nullptr, &net);
        reopened.selectSession(sessionId);
        QCOMPARE(reopened.sessions().first().messages.last().content, "stopped-output");
        QCOMPARE(reopened.sessions().first().messages.last().status, "stopped");
        auto *composer = reopened.findChild<ComposerTextEdit *>();
        QVERIFY(composer);
        composer->setPlainText("new-input");
        composer->submitRequested();
        QTRY_COMPARE_WITH_TIMEOUT(reopened.sessions().first().messages.last().status, "done", 2000);
        QCOMPARE(net.requests.size(), 2);
        QVERIFY(!net.requests.last().contains("stopped-"));
        QVERIFY(net.requests.last().contains("new-input"));
        QCOMPARE(reopened.chatDb().loadAllSessions().first().messages.size(), 4);
    }

    void interruptedPlaceholderRecovery() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatSession session;
        session.messages = {message("user", "interrupted question"), message("assistant", {}, "streaming")};
        { ChatDatabase db(temp.path()); QVERIFY(db.saveSession(session)); }
        Replay net;
        NuwaMainWindow reopened(temp.path(), nullptr, &net);
        QCOMPARE(reopened.sessions().first().messages.last().status, "stopped");
        QCOMPARE(reopened.chatDb().loadAllSessions().first().messages.last().status, "stopped");
        QVERIFY(replayableHistory(reopened.sessions().first().messages).isEmpty());
        QVERIFY(net.requests.isEmpty());
    }

    void anthropicAndGeminiThinkingFallbackRetry() {
        const QByteArray anthropicOk =
            "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"claude-reply\"}}\n\n"
            "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
        const QByteArray geminiOk =
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"gemini-reply\"}]}}]}\n\n"
            "data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}\n\n";

        for (const auto protocol : {ApiProtocol::Anthropic, ApiProtocol::Gemini}) {
            for (const int rejectCode : {400, 422}) {
                Replay net;
                auto settings = offline(protocol);
                settings.thinkingEnabled = true;
                const QByteArray successPayload = (protocol == ApiProtocol::Anthropic) ? anthropicOk : geminiOk;
                const QString expectedReply = (protocol == ApiProtocol::Anthropic)
                    ? QStringLiteral("claude-reply")
                    : QStringLiteral("gemini-reply");
                net.responses = {{QByteArray("{\"error\":\"thinking unsupported\"}"), rejectCode}, {successPayload, 200}};

                ChatTurnController turn(&net, nullptr, settings, "s", "m", {}, "hello", {}, {}, {}, {}, {});
                QSignalSpy finished(&turn, &ChatTurnController::finishedTurn);
                turn.start();
                QTRY_COMPARE_WITH_TIMEOUT(finished.count(), 1, 2000);
                QCOMPARE(finished.first().at(5).toString(), QStringLiteral("done"));
                QCOMPARE(finished.first().at(1).toString(), expectedReply);
                QCOMPARE(net.requests.size(), 2);
                const QByteArray field = (protocol == ApiProtocol::Anthropic)
                    ? QByteArray("\"thinking\"")
                    : QByteArray("\"thinkingConfig\"");
                QVERIFY(net.requests.first().contains(field));
                QVERIFY(!net.requests.last().contains(field));
            }
        }
    }

    void busyTimeoutAttachedCallIdempotenceAndAvatarLifecycle() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());

        // 1. Portable vs AppLocalDataLocation dataDir resolution
        const QString fakeInstallDir = temp.filePath("program_files_app");
        const QString fakeLocalAppData = temp.filePath("local_app_data");
        QDir().mkpath(fakeInstallDir);
        QCOMPARE(resolveAppDataDir(fakeInstallDir, fakeLocalAppData), fakeLocalAppData);
        const QString portableDataDir = QDir(fakeInstallDir).filePath("data");
        QDir().mkpath(portableDataDir);
        QCOMPARE(resolveAppDataDir(fakeInstallDir, fakeLocalAppData), portableDataDir);

        // 2. ChatDatabase PRAGMA busy_timeout = 5000 & idempotent attached upsertCharacterCallInTx
        const QString dbRoot = temp.filePath("db_root");
        ChatDatabase chat(dbRoot);
        KnowledgeDatabase studio(QDir(dbRoot).filePath("nuwa_knowledge.db"));
        bool verifiedBusyTimeout = false;
        for (const auto &connName : QSqlDatabase::connectionNames()) {
            QSqlDatabase conn = QSqlDatabase::database(connName, false);
            if (conn.isOpen() && QFileInfo(conn.databaseName()) == QFileInfo(QDir(dbRoot).filePath("nuwa_chat.db"))) {
                QSqlQuery q(conn);
                QVERIFY(q.exec("PRAGMA busy_timeout") && q.next());
                QCOMPARE(q.value(0).toInt(), 5000);
                verifiedBusyTimeout = true;
            }
        }
        QVERIFY(verifiedBusyTimeout);

        ChatSession sess;
        sess.title = "director-session";
        sess.messages = {message("user", "act 1"), message("assistant", "scene 1", "done")};
        SessionCreationBinding bind;
        bind.sessionId = sess.id;
        bind.mode = SessionRoleMode::CreationSession;
        bind.groupId = "grp";
        CharacterInvocationRecord call;
        call.id = "call_fixed_id";
        call.sessionId = sess.id;
        call.assistantMessageId = sess.messages.last().id;
        call.characterId = "char_1";
        call.characterName = "沈清河";
        call.characterReply = "initial-reply";
        call.status = CharacterCallStatus::Done;
        QVERIFY(chat.saveSession(sess, bind, {call}));

        // Re-saving the same session with an existing CharacterInvocationRecord ID updates in place without UNIQUE rollback.
        sess.title = "director-session-updated";
        call.characterReply = "updated-reply";
        QVERIFY(chat.saveSession(sess, bind, {call}));
        const auto savedCalls = studio.loadCharacterCallsForSession(sess.id).value(sess.messages.last().id);
        QCOMPARE(savedCalls.size(), 1);
        QCOMPARE(savedCalls.first().characterReply, QStringLiteral("updated-reply"));

        // Cross-session collision on the same CharacterInvocationRecord ID must still fail and roll back.
        ChatSession otherSess;
        otherSess.messages = {message("user", "q"), message("assistant", "a", "done")};
        CharacterInvocationRecord colliding = call;
        colliding.sessionId = otherSess.id;
        colliding.assistantMessageId = otherSess.messages.last().id;
        QVERIFY(!chat.saveSession(otherSess, std::nullopt, {colliding}));

        // 3. Deferred avatar copy, failed-save cleanup, replacement cleanup, and delete cleanup
        const QString srcDir = temp.filePath("external_imgs");
        QDir().mkpath(srcDir);
        const QString srcImg1 = QDir(srcDir).filePath("src1.png");
        const QString srcImg2 = QDir(srcDir).filePath("src2.png");
        QPixmap px1(16, 16);
        px1.fill(Qt::red);
        QVERIFY(px1.save(srcImg1, "PNG"));
        QPixmap px2(16, 16);
        px2.fill(Qt::blue);
        QVERIFY(px2.save(srcImg2, "PNG"));

        const auto countManagedAvatars = [&]() {
            return QDir(chat.avatarsDir()).entryList(QDir::Files | QDir::NoDotAndDotDot).size();
        };
        QCOMPARE(countManagedAvatars(), 0);

        CreationStudioState state;
        const auto saveFn = [&](const CharacterCard &c, const QString &) {
            if (!studio.upsertCharacter(c)) return false;
            state.characters = studio.loadAllCharacters();
            return true;
        };
        const auto delFn = [&](const QString &cid) {
            if (!studio.deleteCharacter(cid)) return false;
            state.characters = studio.loadAllCharacters();
            return true;
        };

        // Selecting an avatar and rejecting the dialog leaves 0 files in character_avatars/.
        {
            CharacterStudioDialog cancelled(
                getPalette(false), [&]() -> const CreationStudioState & { return state; },
                chat.avatarsDir(), std::nullopt, true, {}, false, saveFn, delFn,
                [](const CharacterMemoryEntry &) { return true; }, [](const QString &) { return true; },
                [](const QString &) {}, [](const QString &) {});
            QVERIFY(cancelled.selectAvatarFile(srcImg1));
            QCOMPARE(countManagedAvatars(), 0);
            cancelled.reject();
            QCOMPARE(countManagedAvatars(), 0);
        }

        // Failed DB save removes newly copied avatar; succeeding save commits 1 file.
        {
            CharacterStudioDialog createDlg(
                getPalette(false), [&]() -> const CreationStudioState & { return state; },
                chat.avatarsDir(), std::nullopt, true, {}, false, saveFn, delFn,
                [](const CharacterMemoryEntry &) { return true; }, [](const QString &) { return true; },
                [](const QString &) {}, [](const QString &) {});
            QVERIFY(createDlg.selectAvatarFile(srcImg1));
            QLineEdit *nameField = nullptr;
            QPushButton *saveBtn = nullptr;
            for (auto *f : createDlg.findChildren<QLineEdit *>()) {
                if (f->placeholderText().contains(QStringLiteral("沈清河"))) nameField = f;
            }
            for (auto *b : createDlg.findChildren<QPushButton *>()) {
                if (b->text() == QStringLiteral("保存角色")) saveBtn = b;
            }
            QVERIFY(nameField && saveBtn);
            nameField->setText("阿青");

            Probe p(QDir(dbRoot).filePath("nuwa_knowledge.db"));
            p.sql("CREATE TRIGGER block_char BEFORE INSERT ON characters BEGIN SELECT RAISE(ABORT,'reject'); END");
            saveBtn->click();
            QCOMPARE(countManagedAvatars(), 0);
            p.sql("DROP TRIGGER block_char");

            saveBtn->click();
            QCOMPARE(createDlg.result(), int(QDialog::Accepted));
            QCOMPARE(countManagedAvatars(), 1);
            QVERIFY(QFileInfo::exists(srcImg1));
        }

        // Replacing the character's avatar removes the old managed file and keeps only the new one.
        QCOMPARE(state.characters.size(), 1);
        const QString firstManagedPath = state.characters.first().avatarUri;
        QVERIFY(QFileInfo::exists(firstManagedPath));
        {
            CharacterStudioDialog editDlg(
                getPalette(false), [&]() -> const CreationStudioState & { return state; },
                chat.avatarsDir(), state.characters.first(), false, {}, false, saveFn, delFn,
                [](const CharacterMemoryEntry &) { return true; }, [](const QString &) { return true; },
                [](const QString &) {}, [](const QString &) {});
            QVERIFY(editDlg.selectAvatarFile(srcImg2));
            QPushButton *saveBtn = nullptr;
            for (auto *b : editDlg.findChildren<QPushButton *>()) {
                if (b->text() == QStringLiteral("保存角色")) saveBtn = b;
            }
            QVERIFY(saveBtn);
            saveBtn->click();
            QCOMPARE(editDlg.result(), int(QDialog::Accepted));
        }
        QCOMPARE(countManagedAvatars(), 1);
        QVERIFY(!QFileInfo::exists(firstManagedPath));
        const QString secondManagedPath = state.characters.first().avatarUri;
        QVERIFY(QFileInfo::exists(secondManagedPath));

        // Deleting the character via NuwaMainWindow removes its managed avatar file as well.
        {
            Replay net;
            NuwaMainWindow win(dbRoot, nullptr, &net);
            QCOMPARE(win.studioState().characters.size(), 1);
            CharacterStudioDialog delDlg(
                getPalette(false), [&]() -> const CreationStudioState & { return state; },
                chat.avatarsDir(), state.characters.first(), false, {}, false, saveFn, delFn,
                [](const CharacterMemoryEntry &) { return true; }, [](const QString &) { return true; },
                [](const QString &) {}, [](const QString &) {});
            QPushButton *delBtn = nullptr;
            for (auto *b : delDlg.findChildren<QPushButton *>()) {
                if (b->text() == QStringLiteral("删除")) delBtn = b;
            }
            QVERIFY(delBtn);
            QTimer::singleShot(0, &delDlg, [] {
                if (auto *box = qobject_cast<QMessageBox *>(QApplication::activeModalWidget())) {
                    if (auto *yes = box->button(QMessageBox::Yes)) yes->click();
                }
            });
            delBtn->click();
        }
        QCOMPARE(countManagedAvatars(), 0);
        QVERIFY(!QFileInfo::exists(secondManagedPath));
        QVERIFY(QFileInfo::exists(srcImg2));
    }

    void editorKeepsFailedChanges() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        const auto path = temp.filePath("nuwa_knowledge.db");
        KnowledgeDatabase db(path);
        CharacterCard card;
        card.name = "before";
        QVERIFY(db.upsertCharacter(card));
        CreationStudioState state;
        state.characters = {card};
        CharacterStudioDialog editor(getPalette(false), [&]() -> const CreationStudioState & { return state; },
            temp.path(), card, false, {}, false,
            [&](const CharacterCard &c, const QString &) { return db.upsertCharacter(c); },
            [](const QString &) { return false; }, [](const CharacterMemoryEntry &) { return false; },
            [](const QString &) { return false; }, [](const QString &) {}, [](const QString &) {});
        editor.show();
        QLineEdit *name = nullptr;
        QPushButton *save = nullptr;
        for (auto *field : editor.findChildren<QLineEdit *>()) if (field->text() == "before") name = field;
        for (auto *button : editor.findChildren<QPushButton *>()) if (button->text() == QStringLiteral("保存角色")) save = button;
        QVERIFY(name && save);
        name->setText("after");
        Probe p(path);
        p.sql("CREATE TRIGGER reject BEFORE INSERT ON characters BEGIN SELECT RAISE(ABORT,'reject'); END");
        save->click();
        QVERIFY(editor.isVisible());
        QCOMPARE(name->text(), "after");
        QCOMPARE(db.loadAllCharacters().first().name, "before");
        p.sql("DROP TRIGGER reject");
        save->click();
        QCOMPARE(editor.result(), int(QDialog::Accepted));
        QCOMPARE(db.loadAllCharacters().first().name, "after");
    }

    /** FIX-27 & FIX-28: 验证数据目录单写锁排他性、崩溃陈旧锁回收，以及仅持锁写入者才可执行 streaming -> stopped 恢复。 */
    void singleWriterLockAndStreamingRecoveryOwnership() {
        // 1. Exclusive writer lock: live holder blocks second lock; normal release and dead-PID stale file both recover.
        {
            QTemporaryDir lockDir;
            QVERIFY(lockDir.isValid());
            DataDirLock first(lockDir.path());
            QVERIFY(first.tryAcquire(0));
            QVERIFY(first.isOwned());

            DataDirLock second(lockDir.path());
            QVERIFY(!second.tryAcquire(0));
            QVERIFY(!second.isOwned());
            QCOMPARE(second.error(), QLockFile::LockFailedError);
            qint64 ownerPid = 0;
            QString host;
            QString appName;
            QVERIFY(second.ownerInfo(&ownerPid, &host, &appName));
            QCOMPARE(ownerPid, QCoreApplication::applicationPid());

            first.release();
            QVERIFY(!first.isOwned());
            QVERIFY(second.tryAcquire(0));
            QVERIFY(second.isOwned());
            second.release();

            // Simulate a crashed process leaving a stale lock file with a non-existent PID.
            QFile staleLock(DataDirLock::lockFilePath(lockDir.path()));
            QVERIFY(staleLock.open(QIODevice::WriteOnly | QIODevice::Truncate));
            const QByteArray fakePayload = QByteArray("99999999\nNuwa PC\n") + QSysInfo::machineHostName().toUtf8() + "\n";
            QCOMPARE(staleLock.write(fakePayload), fakePayload.size());
            staleLock.close();

            DataDirLock recovered(lockDir.path());
            QVERIFY(recovered.tryAcquire(100));
            QVERIFY(recovered.isOwned());
            recovered.release();
        }

        // 2. Active streaming + non-writer observer must NOT mark streaming -> stopped; normal exit commits cleanly.
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        {
            ChatDatabase seed(temp.path());
            QVERIFY(seed.saveSettings(offline()));
        }
        QString sessionId;
        {
            Replay writerNet, observerNet;
            writerNet.responses = {{openEvent(QStringLiteral("still-generating")), 200, true}};
            NuwaMainWindow writer(temp.path(), nullptr, &writerNet);
            QVERIFY(writer.hasWriterLock());
            auto *composer = writer.findChild<ComposerTextEdit *>();
            QVERIFY(composer != nullptr);
            composer->setPlainText(QStringLiteral("live question"));
            composer->submitRequested();
            QCoreApplication::processEvents();
            QCOMPARE(writer.sessions().size(), 1);
            sessionId = writer.sessions().first().id;
            QCOMPARE(writer.sessions().first().messages.last().status, QStringLiteral("streaming"));

            {
                ChatDatabase inspect(temp.path());
                QCOMPARE(inspect.loadAllSessions().first().messages.last().status, QStringLiteral("streaming"));
            }

            // Second window against the same data dir does not own the writer lock and must not corrupt streaming state.
            NuwaMainWindow observer(temp.path(), nullptr, &observerNet);
            QVERIFY(!observer.hasWriterLock());
            observer.selectSession(sessionId);
            QCOMPARE(observer.sessions().size(), 1);
            QCOMPARE(observer.sessions().first().messages.last().status, QStringLiteral("streaming"));
            {
                ChatDatabase inspect(temp.path());
                QCOMPARE(inspect.loadAllSessions().first().messages.last().status, QStringLiteral("streaming"));
            }

            // Direct recovery call with an unowned lock or a lock for a different directory must also be refused.
            {
                DataDirLock unowned(temp.path());
                QVERIFY(!unowned.isOwned());
                ChatSession snapshot = observer.sessions().first();
                QVERIFY(!observer.chatDb().recoverInterruptedStreaming(snapshot, unowned));
                QCOMPARE(snapshot.messages.last().status, QStringLiteral("streaming"));

                QTemporaryDir otherDir;
                QVERIFY(otherDir.isValid());
                DataDirLock foreignLock(otherDir.path());
                QVERIFY(foreignLock.tryAcquire(0));
                QVERIFY(!observer.chatDb().recoverInterruptedStreaming(snapshot, foreignLock));
                QCOMPARE(snapshot.messages.last().status, QStringLiteral("streaming"));
            }

            // Normal exit: writer cancels cleanly and persists stopped without any write conflict.
            QVERIFY(writer.close());
            QVERIFY(!writer.chatDb().sessionWriteConflict());
        }
        {
            ChatDatabase inspect(temp.path());
            const auto afterNormalExit = inspect.loadAllSessions();
            QCOMPARE(afterNormalExit.size(), 1);
            QCOMPARE(afterNormalExit.first().messages.last().status, QStringLiteral("stopped"));
            QCOMPARE(afterNormalExit.first().messages.last().content, QStringLiteral("still-generating"));
        }

        // 3. Abnormal crash restart: streaming row left on disk + dead-PID lock file recovers to stopped once writer owns lock.
        QTemporaryDir crashDir;
        QVERIFY(crashDir.isValid());
        {
            ChatDatabase seed(crashDir.path());
            ChatSession interrupted;
            interrupted.messages = {message("user", "crashed turn"), message("assistant", {}, "streaming")};
            QVERIFY(seed.saveSession(interrupted));
        }
        {
            QFile staleLock(DataDirLock::lockFilePath(crashDir.path()));
            QVERIFY(staleLock.open(QIODevice::WriteOnly | QIODevice::Truncate));
            const QByteArray fakePayload = QByteArray("99999999\nNuwa PC\n") + QSysInfo::machineHostName().toUtf8() + "\n";
            QCOMPARE(staleLock.write(fakePayload), fakePayload.size());
            staleLock.close();
        }
        {
            Replay crashNet;
            NuwaMainWindow reopened(crashDir.path(), nullptr, &crashNet);
            QVERIFY(reopened.hasWriterLock());
            QCOMPARE(reopened.sessions().size(), 1);
            QCOMPARE(reopened.sessions().first().messages.last().status, QStringLiteral("stopped"));
            QCOMPARE(reopened.chatDb().loadAllSessions().first().messages.last().status, QStringLiteral("stopped"));
        }
    }
};

QTEST_MAIN(TestPersistence)
#include "TestPersistence.moc"
