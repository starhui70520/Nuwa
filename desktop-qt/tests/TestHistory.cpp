/**
 * @file TestHistory.cpp
 * @brief 侧边栏游标分页、SQLite FTS5 UTF-16 短语加速索引、跨窗口乐观锁冲突恢复与超长消息分段阅读器单元测试。
 *
 * 模块职责：
 * - 验证普通会话与稠密/稀疏创作项目分页游标稳定性、FTS5 建索引前后对 CJK/Emoji/通配符/重音/大写展开 (`İ`)/内嵌 NUL 的 100% 字面一致性，以及 `reasoning`/`errorMessage` 绝不被检索暴露。
 * - 验证索引回填中断、部分索引表/触发器丢失、外部同名异构表冲突 (`collision`) 及超过 `4 MiB` 超长会话 (`dirty = 2`) 下的安全自动降级与自愈。
 * - 验证 `ChatRevision` 乐观并发控制：任何外部字段篡改、序号跳变、绑定变更或会话删除均精确触发 `sessionWriteConflict()`，且主窗口支持不重发请求的“另存本轮为新对话” (`recover`) 无损恢复。
 * - 验证启动预取 `64` 条 / `512 KiB` 预算门控、`ChangedSuffix` 增量后缀写优化、`MessageTextLabel` 代理对安全分页阅读器及侧边栏搜索命中自动滚动定位。
 *
 * 调用链与依赖：
 * - 上游：CTest / QtTest 测试运行器执行 `TestHistory`。
 * - 下游：`TestSupport.h`、`History.h`、`MessageText.h`、`MainWindow.h`。
 *
 * 核心约束：所有破坏性 SQL 测试后均通过 `PRAGMA quick_check` 或精确计数断言验证数据库物理与逻辑完整性。
 */
#include "TestSupport.h"
#include "MessageText.h"
#include <QScrollBar>
#include <QSpinBox>

/** 聊天历史分页检索、FTS5 索引自愈、乐观并发写冲突与长文本视口综合测试套件。 */
class TestHistory : public QObject {
    Q_OBJECT
    static QLabel *hintWith(NuwaMainWindow &window, const QString &action) {
        const auto link = QStringLiteral("href=\"%1\"").arg(action);
        for (auto *label : window.findChildren<QLabel *>()) {
            if (label->text().contains(link)) return label;
        }
        return nullptr;
    }

private slots:
    void historyPagesAreBoundedAndStable() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe sql(temp.filePath("nuwa_chat.db"));
        sql.sql("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<340) "
                "INSERT INTO sessions SELECT printf('s%03d',i),'shared',i,22 FROM n");
        sql.sql("INSERT INTO messages(id,session_id,seq,role,content,created_at) "
                "SELECT 'u'||id,id,0,'user','shared',created_at FROM sessions");
        sql.sql("INSERT INTO messages(id,session_id,seq,role,content,created_at) "
                "SELECT 'a'||id,id,1,'assistant','shared',created_at FROM sessions");
        SessionCreationBinding link;
        link.sessionId = "s003";
        link.groupId = "project";
        QVERIFY(studio.saveSessionBinding(link));
        QVERIFY(!readHistoryPage(temp.path(), {}, {}, {}, 0).ok);
        QVERIFY(!readHistoryPage(temp.path(), {}, {}, {}, 101).ok);
        const auto group = readHistoryPage(temp.path(), {}, "project", {}, 5);
        QVERIFY(group.ok && !group.more);
        QCOMPARE(group.rows.size(), 1);
        QCOMPARE(group.rows.first().binding->sessionId, "s003");

        auto page = readHistoryPage(temp.path(), {}, {}, {}, 5);
        QVERIFY(page.ok && page.more);
        QCOMPARE(page.rows.size(), 5);
        QCOMPARE(page.rows.last().id, "s006");
        const auto cursor = page.rows.last().cursor;
        QVERIFY(chat.deleteSession("s006"));
        sql.sql("INSERT INTO sessions VALUES('new','shared',1,23)");
        page = readHistoryPage(temp.path(), {}, {}, cursor, 5);
        QCOMPARE(page.rows.first().id, "s007");

        QVERIFY(updateHistoryIndex(temp.path()));
        QSet<QString> visited;
        std::optional<HistoryCursor> after;
        do {
            page = readHistoryPage(temp.path(), "shared", {}, after, 17);
            QVERIFY(page.ok && page.rows.size() <= 17 && !page.rows.isEmpty());
            for (const auto &row : page.rows) {
                QVERIFY(!visited.contains(row.id));
                visited.insert(row.id);
            }
            after = page.rows.last().cursor;
        } while (page.more);
        QCOMPARE(visited.size(), 340);
        QVERIFY(visited.contains("s003") && visited.contains("new") && !visited.contains("s006"));
    }

    void projectPagesReachOldRowsAfterDenseRecentMatches() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe sql(temp.filePath("nuwa_chat.db")), knowledge(temp.filePath("nuwa_knowledge.db"));
        sql.sql("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<600) "
                "INSERT INTO sessions SELECT printf('s%03d',i),'topic',i,i FROM n");
        knowledge.sql("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<600) "
                      "INSERT INTO session_creation_bindings(session_id,mode,group_id,created_at) "
                      "SELECT printf('s%03d',i),'creation','project',i FROM n WHERE i>520 OR i<=6");
        std::optional<HistoryCursor> cursor;
        QList<qint64> visited;
        while (true) {
            const auto page = readHistoryPage(temp.path(), {}, "project", cursor, 17);
            QVERIFY(page.ok && !page.rows.isEmpty() && page.rows.size() <= 17);
            for (const auto &row : page.rows) visited.append(row.cursor.updatedAt);
            QVERIFY(visited.size() <= 86);
            if (!page.more) break;
            cursor = page.rows.constLast().cursor;
        }
        QList<qint64> expected;
        for (int i = 600; i > 520; --i) expected.append(i);
        for (int i = 6; i > 0; --i) expected.append(i);
        QCOMPARE(visited, expected);
    }

    void historySearchIsLiteralBeforeAndAfterIndexing() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        ChatSession session;
        session.title = QStringLiteral("Éclair 演示");
        session.messages = {message("user", QStringLiteral("🌷月港孤帆 A%_! \"OR\" 邻接甲")),
                            message("assistant", QStringLiteral("乙 RARENW 落雪"))};
        session.messages.last().reasoning = "private-reasoning";
        session.messages.last().errorMessage = "hidden-error";
        QVERIFY(chat.saveSession(session));
        for (int pass = 0; pass < 2; ++pass) {
            if (pass) QVERIFY(updateHistoryIndex(temp.path()));
            for (const QString &query : QStringList{"éCLAIR", "  港  ", "月港", "🌷月", "%_!", "\"OR\"", "rareNW", "落雪"}) {
                auto page = readHistoryPage(temp.path(), query, {}, {}, 5);
                QVERIFY(page.ok);
                QCOMPARE(page.indexed, pass != 0);
                QCOMPARE(page.rows.size(), 1);
                QCOMPARE(page.rows.first().id, session.id);
            }
            for (const QString &query : QStringList{"甲乙", "private-reasoning", "hidden-error", "A%Z!", "absent"}) {
                const auto page = readHistoryPage(temp.path(), query, {}, {}, 5);
                QVERIFY(page.ok && page.rows.isEmpty());
            }
        }
        Probe sql(temp.filePath("nuwa_chat.db"));
        sql.sql("DROP TABLE history_fts_v1");
        session.title = "after-drop";
        QVERIFY(chat.saveSession(session));
        const auto fallback = readHistoryPage(temp.path(), "after-drop", {}, {}, 5);
        QVERIFY(fallback.ok && !fallback.indexed);
        QCOMPARE(fallback.rows.size(), 1);
        QVERIFY(!readHistoryPage(temp.path(), "after-drop", {}, {}, 5, [] { return true; }).ok);
    }

    void historyIndexTracksCommitsAndRollbacks() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        ChatSession session;
        session.id = "known";
        session.title = "old-title";
        session.messages = {message("user", "old-body"), message("assistant", "reply")};
        SessionCreationBinding link;
        link.sessionId = session.id;
        link.groupId = "project";
        QVERIFY(chat.saveSession(session, link));
        QVERIFY(updateHistoryIndex(temp.path()));
        Probe sql(temp.filePath("nuwa_chat.db"));
        Probe knowledge(temp.filePath("nuwa_knowledge.db"));
        auto hits = [&](const QString &term) {
            const auto page = readHistoryPage(temp.path(), term, {}, {}, 5);
            return page.ok && page.indexed ? int(page.rows.size()) : -1;
        };
        QCOMPARE(hits("old-body"), 1);
        session.title = "new-title";
        session.messages.first().content = "new-body";
        sql.sql("CREATE TRIGGER fail_message BEFORE INSERT ON messages WHEN NEW.seq=1 "
                "BEGIN SELECT RAISE(ABORT,'rejected'); END");
        QVERIFY(!chat.saveSession(session));
        QCOMPARE(sql.sql("SELECT dirty FROM history_refs_v1"), "0");
        QCOMPARE(hits("old-title"), 1);
        QCOMPARE(hits("new-body"), 0);
        sql.sql("DROP TRIGGER fail_message");
        QVERIFY(chat.saveSession(session));
        QCOMPARE(sql.sql("SELECT dirty FROM history_refs_v1"), "1");
        QCOMPARE(hits("old-body"), 0);
        QCOMPARE(hits("new-body"), 1);
        sql.sql("CREATE TRIGGER fail_index BEFORE UPDATE ON history_refs_v1 WHEN NEW.dirty=0 "
                "BEGIN SELECT RAISE(IGNORE); END");
        QVERIFY(!updateHistoryIndex(temp.path()));
        QCOMPARE(sql.sql("SELECT dirty FROM history_refs_v1"), "1");
        QCOMPARE(hits("new-body"), 1);
        sql.sql("DROP TRIGGER fail_index");
        QVERIFY(updateHistoryIndex(temp.path()));
        QCOMPARE(hits("new-body"), 1);
        QVERIFY(chat.renameSession(session.id, "rename"));
        QCOMPARE(hits("rename"), 1);
        QCOMPARE(hits("new-title"), 0);
        QVERIFY(updateHistoryIndex(temp.path()));
        knowledge.sql("CREATE TRIGGER fail_binding BEFORE DELETE ON session_creation_bindings "
                      "BEGIN SELECT RAISE(ABORT,'rejected'); END");
        QVERIFY(!chat.deleteSession(session.id, true));
        QCOMPARE(sql.sql("SELECT dirty FROM history_refs_v1"), "0");
        QCOMPARE(hits("rename"), 1);
        QCOMPARE(knowledge.sql("SELECT count(*) FROM session_creation_bindings"), "1");
        knowledge.sql("DROP TRIGGER fail_binding");
        QVERIFY(chat.deleteSession(session.id, true));
        QCOMPARE(hits("new-body"), 0);
        QVERIFY(updateHistoryIndex(temp.path()));
        QCOMPARE(sql.sql("SELECT count(*) FROM history_refs_v1"), "0");
        QCOMPARE(knowledge.sql("SELECT count(*) FROM session_creation_bindings"), "0");
        QVERIFY(!chat.saveSession(session)); // A stale copy cannot resurrect a deleted ID.
        QVERIFY(chat.sessionWriteConflict());
        ChatSession replacement;
        replacement.id = session.id;
        replacement.messages = session.messages;
        QVERIFY(chat.saveSession(replacement));
        QVERIFY(updateHistoryIndex(temp.path()));
        QCOMPARE(hits("rename"), 0);
        QCOMPARE(hits("new-body"), 1);
    }

    void interruptedBackfillAndImportedRowsStaySearchable() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe sql(temp.filePath("nuwa_chat.db"));
        sql.sql("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<2400) "
                "INSERT INTO sessions SELECT printf('s%04d',i),printf('item%04d',i),i,i FROM n");
        int checks = 0;
        QVERIFY(!updateHistoryIndex(temp.path(), [&] { return ++checks > 2; }));
        QCOMPARE(sql.sql("SELECT last_row FROM history_scan_v1"), "1024");
        const auto fallback = readHistoryPage(temp.path(), "item2176", {}, {}, 4);
        QVERIFY(fallback.ok && !fallback.indexed && fallback.rows.size() == 1);
        sql.sql("UPDATE sessions SET title='imported-title' WHERE id='s0001'");
        sql.sql("INSERT INTO messages(id,session_id,seq,role,content,created_at) "
                "VALUES('u','s2400',0,'user','imported-content',4)");
        checks = 0;
        QVERIFY(!updateHistoryIndex(temp.path(), [&] { return ++checks > 20; }));
        QCOMPARE(sql.sql("SELECT count(*) FROM history_refs_v1 WHERE dirty=0"), "0");
        QVERIFY(updateHistoryIndex(temp.path()));
        const auto indexed = readHistoryPage(temp.path(), "imported-", {}, {}, 5);
        QVERIFY(indexed.ok && indexed.indexed);
        QCOMPARE(indexed.rows.size(), 2);
        sql.sql("UPDATE messages SET session_id='s0002',content='moved-content' WHERE id='u'");
        QCOMPARE(readHistoryPage(temp.path(), "moved-content", {}, {}, 5).rows.first().id, "s0002");
        QVERIFY(updateHistoryIndex(temp.path()));
        QCOMPARE(readHistoryPage(temp.path(), "imported-content", {}, {}, 5).rows.size(), 0);
        QCOMPARE(readHistoryPage(temp.path(), "moved-content", {}, {}, 5).rows.first().id, "s0002");
    }

    void longConversationNeverBecomesATruncatedSnapshot() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        ChatSession s;
        s.id = "large";
        for (int i = 0; i < 66; ++i) s.messages.append(message("user", QString::number(i)));
        s.messages.last().content = QString(900000, QLatin1Char('x')) + QStringLiteral("tail-hit");
        QVERIFY(chat.saveSession(s));
        std::optional<SessionCreationBinding> link;
        QVERIFY(!chat.loadSession({}, link));
        QVERIFY(!chat.historyReadFailed());
        const auto complete = chat.loadSession(s.id, link);
        QVERIFY(complete);
        QCOMPARE(complete->messages.size(), 66);
        QVERIFY(complete->messages.last().content.endsWith("tail-hit"));
        QVERIFY(updateHistoryIndex(temp.path()));
        Probe sql(temp.filePath("nuwa_chat.db"));
        QCOMPARE(sql.sql("SELECT dirty FROM history_refs_v1"), "2");
        QCOMPARE(readHistoryPage(temp.path(), "tail-hit", {}, {}, 4).rows.size(), 1);
        s.messages.last().content = "short-again";
        QVERIFY(chat.saveSession(s));
        QVERIFY(updateHistoryIndex(temp.path()));
        QCOMPARE(sql.sql("SELECT dirty FROM history_refs_v1"), "0");
        QCOMPARE(readHistoryPage(temp.path(), "tail-hit", {}, {}, 4).rows.size(), 0);
        QCOMPARE(readHistoryPage(temp.path(), "short-again", {}, {}, 4).rows.size(), 1);
    }

    void historyWindowPaginatesAndRejectsStaleSearch() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe sql(temp.filePath("nuwa_chat.db"));
        sql.sql("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<110) "
                "INSERT INTO sessions SELECT printf('s%03d',i),printf('topic%03d',i),i,i FROM n");
        QVERIFY(updateHistoryIndex(temp.path()));
        Replay net;
        {
            NuwaMainWindow window(temp.path(), nullptr, &net);
            window.show();
            auto rows = [&] { return window.findChildren<QFrame *>("ordinarySessRow"); };
            QTRY_COMPARE_WITH_TIMEOUT(rows().size(), 5, 3000);
            auto *toggle = window.findChild<QPushButton *>("historyToggle");
            QVERIFY(toggle);
            toggle->click();
            QTRY_COMPARE_WITH_TIMEOUT(rows().size(), 32, 3000);
            auto *next = window.findChild<QPushButton *>("historyNext");
            QVERIFY(next);
            next->click();
            QTRY_COMPARE_WITH_TIMEOUT(rows().size(), 32, 3000);
            QVERIFY(window.findChild<QPushButton *>("historyPrevious"));
            window.findChild<QPushButton *>("historyPrevious")->click();
            auto *search = window.findChild<QLineEdit *>();
            QVERIFY(search);
            search->setText("topic");
            QTRY_VERIFY_WITH_TIMEOUT(!search->property("historyBusy").toBool(), 3000);
            QCOMPARE(rows().size(), 32);
            search->setText("topic005");
            search->setText("topic006");
            search->setText("topic007");
            QTRY_VERIFY_WITH_TIMEOUT(!search->property("historyBusy").toBool(), 3000);
            QCOMPARE(rows().size(), 1);
            QCOMPARE(rows().first()->findChild<QLabel *>()->toolTip(), "topic007");
            search->setText("absent");
            search->clear();
            QTRY_COMPARE_WITH_TIMEOUT(rows().size(), 32, 3000);
            search->setText("topic");
            QTest::qWait(85);
        }
        QVERIFY(net.requests.isEmpty());
        QCOMPARE(sql.sql("PRAGMA quick_check"), "ok");
    }

    void selectionRequiresFullSnapshotAndKeepsUnloadedHistory() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        QVERIFY(chat.saveSettings(offline()));
        ChatSession older;
        older.id = "older";
        older.updatedAt = 1;
        older.messages = {message("user", "question"), message("assistant", "answer")};
        ChatSession recent;
        recent.id = "recent";
        recent.updatedAt = 99;
        recent.messages = {message("user", "untouched"), message("assistant", "unchanged")};
        QVERIFY(chat.saveSession(older));
        QVERIFY(chat.saveSession(recent));
        QVERIFY(updateHistoryIndex(temp.path()));
        Replay net;
        net.responses = {{openText + done}};
        NuwaMainWindow window(temp.path(), nullptr, &net);
        window.selectSession(recent.id);
        Probe sql(temp.filePath("nuwa_chat.db"));
        sql.sql("ALTER TABLE messages RENAME COLUMN reasoning TO missing");
        window.selectSession(older.id);
        QVERIFY(window.chatDb().historyReadFailed());
        QCOMPARE(window.sessions().first().id, recent.id);
        auto *composer = window.findChild<ComposerTextEdit *>();
        QVERIFY(composer);
        composer->setPlainText("new input");
        composer->submitRequested();
        QCOMPARE(composer->toPlainText(), "new input");
        QVERIFY(net.requests.isEmpty());
        sql.sql("ALTER TABLE messages RENAME COLUMN missing TO reasoning");
        window.selectSession(older.id);
        QVERIFY(!window.chatDb().historyReadFailed());
        QCOMPARE(window.sessions().size(), 1);
        QCOMPARE(window.sessions().first().messages.size(), 2);
        composer->submitRequested();
        QTRY_COMPARE_WITH_TIMEOUT(window.sessions().first().messages.last().status, "done", 2000);
        QCOMPARE(net.requests.size(), 1);
        QVERIFY(net.requests.first().contains("answer"));
        QCOMPARE(sql.sql("SELECT count(*) FROM messages WHERE session_id='older'"), "4");
        QCOMPARE(sql.sql("SELECT content FROM messages WHERE session_id='recent' AND seq=1"), "unchanged");
        QCOMPARE(readHistoryPage(temp.path(), "new input", {}, {}, 5).rows.size(), 1);
    }

    void searchUsesOneReadSnapshotDuringConcurrentEdit() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe outside(temp.filePath("nuwa_chat.db"));
        ChatSession s;
        s.messages = {message("user", "before-change")};
        QVERIFY(chat.saveSession(s));
        QVERIFY(updateHistoryIndex(temp.path()));
        int checks = 0;
        bool writerRefusedDuringSnapshot = false;
        const auto page = readHistoryPage(temp.path(), "before-change", {}, {}, 5, [&] {
            // Rollback-journal databases (required for cross-database atomic commits) hold a SHARED lock for the
            // read snapshot, so a competing writer without a wait budget is refused instead of changing rows mid-scan.
            if (++checks == 2) writerRefusedDuringSnapshot = outside.rejected("UPDATE messages SET content='after-change'");
            return false;
        });
        QVERIFY(checks >= 2 && page.ok && page.indexed);
        QCOMPARE(page.rows.size(), 1);
        QVERIFY(writerRefusedDuringSnapshot);
        // Once the snapshot ends, the pending edit commits and later reads observe only the new text.
        outside.sql("UPDATE messages SET content='after-change'");
        QCOMPARE(readHistoryPage(temp.path(), "before-change", {}, {}, 5).rows.size(), 0);
        QCOMPARE(readHistoryPage(temp.path(), "after-change", {}, {}, 5).rows.size(), 1);
    }

    void mixedUnicodeResultsEqualSourceTextBeforeAndAfterIndexing() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        const QStringList pieces{"North", "港", "Éclair", "A%_!", "   ", "🌷", "落雪", "Σ", "İ", "ß",
                                 QString(QChar(0)), "X\\Y", "OR", "́", "한글", "Z", "123", "near", "中文"};
        QRandomGenerator random(8123);
        const auto string = [&](int length) {
            QString text;
            for (int i = 0; i < length; ++i) text += pieces.at(random.bounded(int(pieces.size())));
            return text;
        };
        QList<ChatSession> sessions;
        for (int i = 0; i < 85; ++i) {
            ChatSession s;
            s.id = QString::number(i);
            s.title = string(3);
            s.updatedAt = 1000 - i;
            s.messages = {message("user", string(8)), message("assistant", string(8))};
            s.messages.last().reasoning = "not-searchable";
            QVERIFY(chat.saveSession(s));
            sessions.append(s);
        }
        auto queries = pieces;
        queries.removeAll("   ");
        queries << "  éCLAIR " << "RTH" << "🌷落" << "i̇" << "not-searchable" << QString(300, QChar('z'));
        for (int pass = 0; pass < 4; ++pass) {
            if (pass == 1 || pass == 3) QVERIFY(updateHistoryIndex(temp.path()));
            if (pass == 2) {
                for (int i = 0; i < sessions.size(); i += 7) {
                    auto &s = sessions[i];
                    s.title = string(3);
                    s.messages.last().content = string(10);
                    QVERIFY(chat.saveSession(s));
                }
            }
            for (const auto &query : queries) {
                const auto term = query.trimmed().toLower();
                QStringList expected, actual;
                for (const auto &s : std::as_const(sessions)) {
                    if (s.title.toLower().contains(term) || s.messages.first().content.toLower().contains(term)
                        || s.messages.last().content.toLower().contains(term)) expected.append(s.id);
                }
                std::optional<HistoryCursor> cursor;
                while (true) {
                    const auto page = readHistoryPage(temp.path(), query, {}, cursor, 13);
                    QVERIFY(page.ok);
                    for (const auto &row : page.rows) actual.append(row.id);
                    QVERIFY(actual.size() <= sessions.size());
                    if (!page.more) break;
                    cursor = page.rows.constLast().cursor;
                }
                QCOMPARE(actual, expected);
            }
        }
    }

    void firstWriteAfterPartialIndexLossIsSafe() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe sql(temp.filePath("nuwa_chat.db"));
        ChatSession s;
        s.id = "edited";
        s.messages = {message("user", "first")};
        QVERIFY(chat.saveSession(s));
        ChatSession other;
        other.id = "untouched";
        other.messages = {message("user", "stable")};
        QVERIFY(chat.saveSession(other));
        QVERIFY(updateHistoryIndex(temp.path()));
        int version = 0;
        for (const auto &damage : QStringList{"DROP TABLE history_refs_v1", "DROP TRIGGER hs_mu",
                 "DROP TABLE history_scan_v1", "DROP TABLE history_fts_v1", "DROP INDEX hs_pending",
                 "DROP INDEX hs_oversize"}) {
            sql.sql(damage);
            if (!version) QCOMPARE(sql.sql("SELECT count(*) FROM sqlite_master WHERE type='trigger' AND name GLOB 'hs_*'"), "6");
            const auto text = QString("changed-%1").arg(++version);
            s.messages.first().content = text;
            ChatDatabase reopened(temp.path());
            QVERIFY(reopened.saveSession(s));
            auto page = readHistoryPage(temp.path(), text, {}, {}, 5);
            QVERIFY(page.ok && !page.indexed);
            QCOMPARE(page.rows.size(), 1);
            QCOMPARE(page.rows.first().id, "edited");
            QVERIFY(updateHistoryIndex(temp.path()));
            page = readHistoryPage(temp.path(), text, {}, {}, 5);
            QVERIFY(page.ok && page.indexed);
            QCOMPARE(page.rows.size(), 1);
            QCOMPARE(readHistoryPage(temp.path(), "stable", {}, {}, 5).rows.size(), 1);
            QCOMPARE(sql.sql("SELECT count(*) FROM history_refs_v1 WHERE dirty=0"), "2");
        }
        sql.sql("DROP TRIGGER hs_mu");
        sql.sql("UPDATE messages SET content='while-detached' WHERE session_id='untouched'");
        QVERIFY(updateHistoryIndex(temp.path()));
        const auto restored = readHistoryPage(temp.path(), "while-detached", {}, {}, 5);
        QVERIFY(restored.ok && restored.indexed);
        QCOMPARE(restored.rows.size(), 1);
        QCOMPARE(restored.rows.first().id, "untouched");
        sql.sql("DROP TABLE history_refs_v1");
        QVERIFY(chat.renameSession(s.id, "renamed", &s));
        QVERIFY(updateHistoryIndex(temp.path()));
        sql.sql("DROP TABLE history_refs_v1");
        QVERIFY(chat.deleteSession(s.id, true, &s));
        QVERIFY(updateHistoryIndex(temp.path()));
        QCOMPARE(sql.sql("SELECT count(*) FROM messages"), "1");
        QCOMPARE(sql.sql("SELECT content FROM messages"), "while-detached");
        QCOMPARE(sql.sql("PRAGMA quick_check"), "ok");
    }

    void conflictingSchemaIsPreserved() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe sql(temp.filePath("nuwa_chat.db"));
        ChatSession s;
        s.messages = {message("user", "original")};
        QVERIFY(chat.saveSession(s));
        QVERIFY(updateHistoryIndex(temp.path()));
        sql.sql("DROP TABLE history_refs_v1");
        sql.sql("CREATE TABLE history_refs_v1(note TEXT NOT NULL)");
        sql.sql("INSERT INTO history_refs_v1 VALUES('owned-by-someone-else')");
        sql.sql("DROP TRIGGER hs_mi");
        sql.sql("CREATE TRIGGER hs_mi AFTER INSERT ON messages BEGIN "
                "INSERT INTO history_refs_v1 VALUES('foreign-trigger-fired'); END");
        s.messages.first().content = "new-data";
        QVERIFY(chat.saveSession(s));
        QVERIFY(!updateHistoryIndex(temp.path()));
        const auto page = readHistoryPage(temp.path(), "new-data", {}, {}, 4);
        QVERIFY(page.ok && !page.indexed);
        QCOMPARE(page.rows.size(), 1);
        QCOMPARE(sql.sql("SELECT group_concat(note) FROM history_refs_v1"), "owned-by-someone-else,foreign-trigger-fired");
        QCOMPARE(sql.sql("SELECT count(*) FROM sqlite_master WHERE type='trigger' AND name='hs_mi'"), "1");
    }

    void ignoredSeedDoesNotPublishAnIncompleteIndex() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe sql(temp.filePath("nuwa_chat.db"));
        sql.sql("INSERT INTO sessions VALUES('missed','seed-hit',1,1)");
        int checks = 0;
        QVERIFY(!updateHistoryIndex(temp.path(), [&] { return ++checks > 1; }));
        sql.sql("CREATE TRIGGER skip_seed BEFORE INSERT ON history_refs_v1 BEGIN SELECT RAISE(IGNORE); END");
        QVERIFY(!updateHistoryIndex(temp.path()));
        QCOMPARE(sql.sql("SELECT count(*) FROM history_scan_v1 WHERE last_row IS NULL"), "1");
        auto page = readHistoryPage(temp.path(), "seed-hit", {}, {}, 5);
        QVERIFY(page.ok && !page.indexed);
        QCOMPARE(page.rows.size(), 1);
        sql.sql("DROP TRIGGER skip_seed");
        QVERIFY(updateHistoryIndex(temp.path()));
        page = readHistoryPage(temp.path(), "seed-hit", {}, {}, 5);
        QVERIFY(page.ok && page.indexed);
        QCOMPARE(page.rows.size(), 1);
    }

    void narrowResultsPageAndCancelWhileReadingBodies() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe sql(temp.filePath("nuwa_chat.db"));
        sql.sql("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<70) "
                "INSERT INTO sessions SELECT printf('s%03d',i),'topic',i,1 FROM n");
        sql.sql("WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM n WHERE i<20) "
                "INSERT INTO messages(id,session_id,seq,role,content,created_at) "
                "SELECT id||i,id,i,'user',CASE WHEN i=20 THEN 'literal%_needle' ELSE 'other' END,i FROM sessions,n");
        QVERIFY(updateHistoryIndex(temp.path()));
        int checks = 0;
        QVERIFY(!readHistoryPage(temp.path(), "%_needle", {}, {}, 32, [&] { return ++checks > 8; }).ok);
        std::optional<HistoryCursor> cursor;
        for (int pageNumber = 0; pageNumber < 3; ++pageNumber) {
            const auto page = readHistoryPage(temp.path(), "%_needle", {}, cursor, 32);
            QVERIFY(page.ok && page.indexed);
            QCOMPARE(page.rows.size(), pageNumber == 2 ? 6 : 32);
            QCOMPARE(page.more, pageNumber != 2);
            QCOMPARE(page.rows.first().id, QString("s%1").arg(32 * pageNumber + 1, 3, 10, QLatin1Char('0')));
            cursor = page.rows.constLast().cursor;
        }
        sql.sql("UPDATE messages SET content='edited' WHERE session_id='s001' AND seq=20");
        const auto changed = readHistoryPage(temp.path(), "%_needle", {}, {}, 1);
        QVERIFY(changed.ok && changed.indexed && changed.more);
        QCOMPARE(changed.rows.first().id, "s002");
    }

    void staleSnapshotsNeverReplaceImportedRows() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase first(temp.path()), second(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe sql(temp.filePath("nuwa_chat.db"));
        Probe knowledge(temp.filePath("nuwa_knowledge.db"));
        ChatSession initial;
        initial.id = "shared";
        initial.title = "fixed";
        initial.messages = {message("user", "q"), message("assistant", "a")};
        SessionCreationBinding binding;
        binding.sessionId = initial.id;
        binding.groupId = "original";
        QVERIFY(first.saveSession(initial, binding));
        auto originalCopy = initial;
        std::optional<SessionCreationBinding> loadedBinding;
        for (const auto &change : QStringList{
                 "UPDATE messages SET content='changed' WHERE role='user'",
                 "UPDATE messages SET reasoning='thought' WHERE role='assistant'",
                 "UPDATE messages SET thinking_seconds=0 WHERE role='assistant'",
                 "UPDATE messages SET status='stopped' WHERE role='assistant'",
                 "UPDATE messages SET error_message='diagnostic' WHERE role='assistant'",
                 "UPDATE messages SET created_at=created_at+1 WHERE role='assistant'",
                 "UPDATE messages SET id='imported' WHERE role='assistant'",
                 "UPDATE messages SET seq=19 WHERE role='assistant'",
                 "UPDATE sessions SET created_at=created_at+1",
                 "UPDATE sessions SET title='imported-title'"}) {
            auto stale = first.loadSession(initial.id, loadedBinding);
            QVERIFY(stale && loadedBinding);
            sql.sql(change);
            stale->messages.append(message("user", "lost update"));
            QVERIFY(!first.saveSession(*stale));
            QVERIFY(first.sessionWriteConflict());
            QCOMPARE(sql.sql("SELECT count(*) FROM messages"), "2");
            QCOMPARE(sql.sql("SELECT updated_at FROM sessions"), QString::number(initial.updatedAt));
        }
        auto current = second.loadSession(initial.id, loadedBinding);
        QVERIFY(current && loadedBinding);
        QVERIFY(!first.saveSession(originalCopy));
        knowledge.sql("UPDATE session_creation_bindings SET group_id='external'");
        QVERIFY(!second.saveSession(*current));
        QVERIFY(second.sessionWriteConflict());
        QCOMPARE(knowledge.sql("SELECT group_id FROM session_creation_bindings"), "external");
        knowledge.sql("UPDATE session_creation_bindings SET mode='creation'");
        current = second.loadSession(initial.id, loadedBinding);
        QVERIFY(current && loadedBinding);
        QCOMPARE(loadedBinding->mode, SessionRoleMode::CreationSession);
        knowledge.sql("UPDATE session_creation_bindings SET mode='creation_session'");
        QVERIFY(!second.saveSession(*current));
        QVERIFY(second.sessionWriteConflict());
        current = second.loadSession(initial.id, loadedBinding);
        QVERIFY(current);
        QVERIFY(second.renameSession(initial.id, "renamed", &*current));
        QCOMPARE(current->updatedAt, sql.sql("SELECT updated_at FROM sessions").toLongLong());
        current->messages.append(message("user", "new"));
        QVERIFY(second.saveSession(*current));
        auto all = first.loadAllSessions();
        QVERIFY(!all.isEmpty());
        current->messages.last().content = "remote";
        QVERIFY(second.saveSession(*current));
        QVERIFY(!first.saveSession(all.first()));
        QVERIFY(!first.renameSession(initial.id, "stale", &all.first()));
        QVERIFY(!first.deleteSession(initial.id, true, &all.first()));
        QCOMPARE(sql.sql("SELECT content FROM messages WHERE seq=2"), "remote");
        QVERIFY(second.deleteSession(initial.id, true));
        QVERIFY(!first.saveSession(all.first()));
        QVERIFY(first.sessionWriteConflict());
        QCOMPARE(sql.sql("SELECT count(*) FROM sessions"), "0");
        QCOMPARE(sql.sql("SELECT count(*) FROM messages"), "0");
        QCOMPARE(knowledge.sql("SELECT count(*) FROM session_creation_bindings"), "0");
    }

    void insertOnlyIdentityAndCallCollisionsRollBack() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe sql(temp.filePath("nuwa_chat.db"));
        ChatSession a;
        a.id = "same";
        a.title = "original";
        a.messages = {message("user", "q"), message("assistant", "a")};
        CharacterInvocationRecord record;
        record.id = "reserved";
        record.sessionId = a.id;
        record.assistantMessageId = a.messages.last().id;
        record.characterId = "card";
        record.characterName = "name";
        QVERIFY(chat.saveSession(a, {}, {record}));
        ChatSession b;
        b.id = a.id;
        b.title = "attempted overwrite";
        QVERIFY(!chat.saveSession(b));
        QVERIFY(chat.sessionWriteConflict());
        b.id = "another";
        b.messages = a.messages;
        QVERIFY(!chat.saveSession(b));
        for (auto &m : b.messages) m.id = newId();
        record.sessionId = b.id;
        record.assistantMessageId = b.messages.last().id;
        QVERIFY(!chat.saveSession(b, {}, {record}));
        QCOMPARE(sql.sql("SELECT count(*) FROM sessions"), "1");
        QCOMPARE(sql.sql("SELECT title FROM sessions"), "original");
        QCOMPARE(studio.loadCharacterCallsForSession(a.id).size(), 1);
        QVERIFY(studio.loadCharacterCallsForSession(b.id).isEmpty());
        record.id = newId();
        QVERIFY(chat.saveSession(b, {}, {record}));
        QCOMPARE(sql.sql("SELECT count(*) FROM sessions"), "2");
    }

    void ignoredDirtyMarkersAbortSourceWrites() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe sql(temp.filePath("nuwa_chat.db"));
        ChatSession s;
        s.title = "old";
        s.messages = {message("user", "old-body")};
        QVERIFY(chat.saveSession(s));
        QVERIFY(updateHistoryIndex(temp.path()));
        sql.sql("CREATE TRIGGER ignore_mark BEFORE UPDATE ON history_refs_v1 WHEN NEW.dirty=1 "
                "BEGIN SELECT RAISE(IGNORE); END");
        s.messages.first().content = "changed-body";
        QVERIFY(!chat.saveSession(s));
        QVERIFY(!chat.sessionWriteConflict());
        QVERIFY(!chat.renameSession(s.id, "new"));
        QVERIFY(!chat.deleteSession(s.id, true));
        QVERIFY(sql.rejected("UPDATE messages SET content='external-write'"));
        QCOMPARE(sql.sql("SELECT title FROM sessions"), "old");
        QCOMPARE(sql.sql("SELECT content FROM messages"), "old-body");
        QCOMPARE(sql.sql("SELECT dirty FROM history_refs_v1"), "0");
        sql.sql("DROP TRIGGER ignore_mark");
        QVERIFY(chat.saveSession(s));
        QCOMPARE(sql.sql("SELECT dirty FROM history_refs_v1"), "1");
        QVERIFY(updateHistoryIndex(temp.path()));
        sql.sql("CREATE TRIGGER ignore_new BEFORE INSERT ON history_refs_v1 "
                "WHEN NEW.session_id='new' BEGIN SELECT RAISE(IGNORE); END");
        ChatSession fresh;
        fresh.id = "new";
        QVERIFY(!chat.saveSession(fresh));
        QCOMPARE(sql.sql("SELECT count(*) FROM sessions"), "1");
        sql.sql("DROP TRIGGER ignore_new");
        QVERIFY(chat.saveSession(fresh));
        QCOMPARE(sql.sql("SELECT count(*) FROM history_refs_v1 WHERE dirty=1"), "1");
    }

    void ignoredDeletesLeaveNoOrphans() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe sql(temp.filePath("nuwa_chat.db")), knowledge(temp.filePath("nuwa_knowledge.db"));
        ChatSession s;
        s.messages = {message("user", "q"), message("assistant", "a")};
        SessionCreationBinding link;
        link.sessionId = s.id;
        link.groupId = "project";
        CharacterInvocationRecord record;
        record.sessionId = s.id;
        record.assistantMessageId = s.messages.last().id;
        record.characterId = "card";
        record.characterName = "name";
        QVERIFY(chat.saveSession(s, link, {record}));
        QVERIFY(updateHistoryIndex(temp.path()));
        for (const QString &table : QStringList{"messages", "sessions", "session_creation_bindings", "message_character_calls"}) {
            const bool attached = table != "messages" && table != "sessions";
            auto &probe = attached ? knowledge : sql;
            const auto when = table == "messages" ? " WHEN OLD.seq=1" : "";
            probe.sql("CREATE TRIGGER ignore_delete BEFORE DELETE ON " + table + when +
                      " BEGIN SELECT RAISE(IGNORE); END");
            QVERIFY(!chat.deleteSession(s.id, true));
            if (attached) QVERIFY(!studio.deleteSessionBindings({s.id}));
            if (table == "messages") {
                auto edit = s;
                edit.messages.clear();
                QVERIFY(!chat.saveSession(edit));
            }
            QCOMPARE(sql.sql("SELECT count(*) FROM sessions"), "1");
            QCOMPARE(sql.sql("SELECT count(*) FROM messages"), "2");
            QCOMPARE(sql.sql("SELECT dirty FROM history_refs_v1"), "0");
            QCOMPARE(knowledge.sql("SELECT count(*) FROM session_creation_bindings"), "1");
            QCOMPARE(knowledge.sql("SELECT count(*) FROM message_character_calls"), "1");
            probe.sql("DROP TRIGGER ignore_delete");
        }
        QVERIFY(chat.deleteSession(s.id, true));
        QVERIFY(updateHistoryIndex(temp.path()));
        QCOMPARE(sql.sql("SELECT count(*) FROM sessions"), "0");
        QCOMPARE(sql.sql("SELECT count(*) FROM messages"), "0");
        QCOMPARE(sql.sql("SELECT count(*) FROM history_refs_v1"), "0");
        QCOMPARE(knowledge.sql("SELECT count(*) FROM session_creation_bindings"), "0");
        QCOMPARE(knowledge.sql("SELECT count(*) FROM message_character_calls"), "0");
    }

    void twoWindowsConflictBeforeSendKeepsDraft() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase db(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        QVERIFY(db.saveSettings(offline()));
        ChatSession s;
        s.messages = {message("user", "first"), message("assistant", "initial-answer")};
        QVERIFY(db.saveSession(s));
        QVERIFY(updateHistoryIndex(temp.path()));
        Replay one, two;
        one.responses = {{openEvent("external-answer") + done}};
        two.responses = {{openText + done}};
        NuwaMainWindow writer(temp.path(), nullptr, &one), stale(temp.path(), nullptr, &two);
        writer.selectSession(s.id);
        stale.selectSession(s.id);
        auto *a = writer.findChild<ComposerTextEdit *>();
        auto *b = stale.findChild<ComposerTextEdit *>();
        QVERIFY(a && b);
        a->setPlainText("another window");
        a->submitRequested();
        QTRY_COMPARE_WITH_TIMEOUT(writer.sessions().first().messages.last().status, "done", 3000);
        b->setPlainText("  local draft  ");
        b->submitRequested();
        QVERIFY(stale.chatDb().sessionWriteConflict());
        QCOMPARE(b->toPlainText(), "  local draft  ");
        QVERIFY(two.requests.isEmpty());
        auto persisted = db.loadAllSessions();
        QCOMPARE(persisted.first().messages.size(), 4);
        QCOMPARE(persisted.first().messages.constLast().content, "external-answer");
        auto *hint = hintWith(stale, "refresh");
        QVERIFY(hint);
        hint->linkActivated("refresh");
        QCOMPARE(b->toPlainText(), "  local draft  ");
        QCOMPARE(stale.sessions().first().messages.size(), 4);
        b->submitRequested();
        QTRY_COMPARE_WITH_TIMEOUT(stale.sessions().first().messages.last().status, "done", 3000);
        QCOMPARE(two.requests.size(), 1);
        QVERIFY(two.requests.first().contains("external-answer"));
        QCOMPARE(db.loadAllSessions().first().messages.size(), 6);
        QVERIFY(db.deleteSession(s.id, true));
        b->setPlainText("unsent");
        b->submitRequested();
        QCOMPARE(two.requests.size(), 1);
        QCOMPARE(b->toPlainText(), "unsent");
        QVERIFY(stale.chatDb().sessionWriteConflict());
        QVERIFY(db.loadAllSessions().isEmpty());
    }

    void midTurnConflictCanSaveCopyWithoutResending_data() {
        QTest::addColumn<bool>("removed");
        QTest::newRow("body-changed") << false;
        QTest::newRow("session-deleted") << true;
    }

    void midTurnConflictCanSaveCopyWithoutResending() {
        QFETCH(bool, removed);
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase db(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe sql(temp.filePath("nuwa_chat.db"));
        QVERIFY(db.saveSettings(offline()));
        CreationGroup group;
        group.name = "project";
        QVERIFY(studio.upsertCreationGroup(group));
        ChatSession s;
        s.id = "source";
        s.messages = {message("user", "private-earlier"), message("assistant", "before")};
        SessionCreationBinding binding;
        binding.sessionId = s.id;
        binding.groupId = group.id;
        QVERIFY(db.saveSession(s, binding));
        QVERIFY(updateHistoryIndex(temp.path()));
        Replay net;
        net.responses = {{openText + done}};
        NuwaMainWindow window(temp.path(), nullptr, &net);
        window.selectSession(s.id);
        auto *composer = window.findChild<ComposerTextEdit *>();
        QVERIFY(composer);
        composer->setPlainText("latest question");
        composer->submitRequested();
        QCOMPARE(net.requests.size(), 1);
        const auto placeholder = window.sessions().first().messages.constLast();
        QCOMPARE(placeholder.status, "streaming");
        auto *turn = window.findChild<ChatTurnController *>();
        QVERIFY(turn);
        CharacterInvocationRecord call;
        call.sessionId = s.id;
        call.assistantMessageId = placeholder.id;
        call.characterId = "card";
        call.characterName = "name";
        call.characterReply = "preserve-call";
        turn->invocationsUpdated(placeholder.id, {call});
        if (removed) QVERIFY(db.deleteSession(s.id, true));
        else sql.sql("UPDATE messages SET content='externally-edited' WHERE seq=0");
        QTRY_COMPARE_WITH_TIMEOUT(window.sessions().first().messages.last().status, "done", 3000);
        QVERIFY(window.chatDb().sessionWriteConflict());
        QCOMPARE(window.sessions().first().messages.last().content, "reply");
        composer->setPlainText("new draft");
        auto *hint = hintWith(window, "recover");
        QVERIFY(hint);
        hint->linkActivated("retry");
        QVERIFY(window.chatDb().sessionWriteConflict());
        window.startNormalNewChat();
        QCOMPARE(net.requests.size(), 1);
        QCOMPARE(sql.sql("SELECT count(*) FROM sessions"), removed ? "0" : "1");
        sql.sql("CREATE TRIGGER block_recovery BEFORE INSERT ON sessions BEGIN SELECT RAISE(IGNORE); END");
        hint->linkActivated("recover");
        QCOMPARE(sql.sql("SELECT count(*) FROM sessions"), removed ? "0" : "1");
        QCOMPARE(window.sessions().first().id, "source");
        sql.sql("DROP TRIGGER block_recovery");
        hint->linkActivated("recover");
        QCOMPARE(net.requests.size(), 1);
        QCOMPARE(composer->toPlainText(), "new draft");
        const auto copy = window.sessions().first();
        QVERIFY(copy.id != s.id && copy.messages.constLast().id != placeholder.id);
        QCOMPARE(copy.messages.size(), 2);
        QCOMPARE(copy.messages.first().content, "latest question");
        QCOMPARE(copy.messages.last().content, "reply");
        QCOMPARE(sql.sql("SELECT count(*) FROM sessions"), removed ? "1" : "2");
        QCOMPARE(sql.sql("SELECT count(*) FROM messages WHERE session_id='source'"), removed ? "0" : "4");
        if (!removed) {
            QCOMPARE(sql.sql("SELECT content FROM messages WHERE session_id='source' AND seq=0"), "externally-edited");
            QCOMPARE(sql.sql("SELECT status FROM messages WHERE session_id='source' AND seq=3"), "streaming");
        }
        QCOMPARE(studio.loadAllSessionBindings().value(copy.id).groupId, group.id);
        const auto records = studio.loadCharacterCallsForSession(copy.id).value(copy.messages.constLast().id);
        QCOMPARE(records.size(), 1);
        QVERIFY(records.first().id != call.id);
        QCOMPARE(records.first().characterReply, "preserve-call");
        QVERIFY(!hintWith(window, "recover"));
    }

    void byteBudgetSkipsOversizedStartupOnly() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        ChatSession s;
        std::optional<SessionCreationBinding> binding;
        for (int i = 0; i < 64; ++i) s.messages.append(message("assistant", "short"));
        QVERIFY(chat.saveSession(s));
        const auto small = chat.loadSession({}, binding);
        QVERIFY(small && small->messages.size() == 64);
        for (auto *field : {&s.messages.last().reasoning, &s.messages.last().content,
                            &s.messages.last().errorMessage, &s.title}) {
            const auto saved = *field;
            *field = QString(180000, QChar(0x6708)); // 540,000 bytes in the UTF-8 database.
            QVERIFY(chat.saveSession(s));
            QVERIFY(!chat.loadSession({}, binding));
            QVERIFY(!chat.historyReadFailed());
            const auto full = chat.loadSession(s.id, binding);
            QVERIFY(full);
            QCOMPARE(full->messages.size(), 64);
            QCOMPARE(full->messages.last().reasoning, s.messages.last().reasoning);
            QCOMPARE(full->messages.last().content, s.messages.last().content);
            QCOMPARE(full->messages.last().errorMessage, s.messages.last().errorMessage);
            QCOMPARE(full->title, s.title);
            *field = saved;
        }
        s.messages.append(message("user", "65th"));
        QVERIFY(chat.saveSession(s));
        QVERIFY(!chat.loadSession({}, binding));
        QVERIFY(!chat.historyReadFailed());
    }

    void suffixWriteChecksOldRowsAndRollsBackIgnoredDelete() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        Probe sql(temp.filePath("nuwa_chat.db"));
        ChatSession s;
        s.messages = {message("user", "earlier"), message("assistant", "reply"),
                      message("user", "question"), message("assistant", {}, "streaming")};
        QVERIFY(chat.saveSession(s));
        QVERIFY(updateHistoryIndex(temp.path()));
        auto save = [&] { return chat.saveSession(s, {}, {}, ChatDatabase::WriteScope::ChangedSuffix); };
        sql.sql("CREATE TRIGGER reject_suffix BEFORE DELETE ON messages WHEN OLD.seq=3 "
                "BEGIN SELECT RAISE(IGNORE); END");
        s.messages.last().status = "done";
        s.messages.last().content = "final";
        QVERIFY(!save());
        QCOMPARE(sql.sql("SELECT status FROM messages WHERE seq=3"), "streaming");
        QCOMPARE(sql.sql("SELECT dirty FROM history_refs_v1"), "0");
        sql.sql("DROP TRIGGER reject_suffix");
        QVERIFY(save());
        sql.sql("UPDATE messages SET content='changed-at-source' WHERE seq=0");
        s.messages.append(message("user", "draft"));
        QVERIFY(!save());
        QVERIFY(chat.sessionWriteConflict());
        QCOMPARE(sql.sql("SELECT count(*) FROM messages"), "4");
        QCOMPARE(sql.sql("SELECT content FROM messages WHERE seq=0"), "changed-at-source");
        sql.sql("UPDATE messages SET seq=-1 WHERE seq=0");
        std::optional<SessionCreationBinding> binding;
        const auto imported = chat.loadSession(s.id, binding);
        QVERIFY(imported);
        s = *imported;
        s.messages.append(message("user", "after refresh"));
        QVERIFY(save());
        QCOMPARE(sql.sql("SELECT min(seq)||'/'||max(seq)||'/'||count(*) FROM messages"), "0/4/5");
    }

    void titleLengthDoesNotSplitEmojiOrCauseFalseConflict() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase db(temp.path());
        QVERIFY(db.saveSettings(offline()));
        Replay net;
        net.responses = {{openText + done}};
        NuwaMainWindow window(temp.path(), nullptr, &net);
        auto *composer = window.findChild<ComposerTextEdit *>();
        QVERIFY(composer);
        composer->setPlainText(QString(23, QChar('a')) + QStringLiteral("🌷"));
        composer->submitRequested();
        QTRY_COMPARE_WITH_TIMEOUT(window.sessions().first().messages.last().status, "done", 3000);
        QVERIFY(!window.chatDb().sessionWriteConflict());
        const auto saved = db.loadAllSessions();
        QCOMPARE(saved.size(), 1);
        QCOMPARE(saved.first().title, QString(23, QChar('a')));
        QCOMPARE(saved.first().messages.last().content, "reply");
    }

    void longTextPagesPreserveEveryCharacterAcrossSurrogateBoundaries() {
        QWidget host;
        MessageTextLabel label(&host);
        QString text = QStringLiteral("<tag>") + QString(8186, QChar('a')) + QStringLiteral("🌷")
            + QString(18000, QChar(0x6708)) + QStringLiteral("final-marker");
        label.setMessage(text);
        QVERIFY(label.text().size() < 1200);
        QVERIFY(label.text().contains("&lt;tag&gt;"));
        QVERIFY(label.text().contains("href=\"full\""));
        label.linkActivated("full");
        auto *body = host.findChild<QPlainTextEdit *>("messageTextPage");
        auto *number = host.findChild<QSpinBox *>("messagePageNumber");
        QVERIFY(body && body->isReadOnly() && number);
        label.setMessage("short", &getPalette(false)); // Reader keeps the snapshot it opened.
        QCOMPARE(label.textFormat(), Qt::RichText);
        QVERIFY(!label.text().contains("href=\"full\""));
        QString joined;
        for (int page = 1; page <= number->maximum(); ++page) {
            number->setValue(page);
            const auto part = body->toPlainText();
            QVERIFY(!part.isEmpty() && part.size() <= 8193);
            QVERIFY(!part.front().isLowSurrogate() && !part.back().isHighSurrogate());
            joined += part;
        }
        QCOMPARE(joined, text);
        auto *query = host.findChild<QLineEdit *>("messageFind");
        QVERIFY(query);
        number->setValue(1);
        query->setText("FINAL-MARKER");
        query->returnPressed();
        QCOMPARE(number->value(), number->maximum());
        QCOMPARE(body->textCursor().selectedText(), "final-marker");
        query->setText(QStringLiteral("🌷"));
        query->returnPressed();
        QCOMPARE(number->value(), 2);
        QCOMPARE(body->textCursor().selectedText(), QStringLiteral("🌷"));
        body->window()->close();
    }

    void longMessagePreviewKeepsSearchReplayAndStorageComplete() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        QVERIFY(chat.saveSettings(offline()));
        ChatSession s;
        s.messages = {message("user", QString(100000, QChar('x')) + "input-last"),
                      message("assistant", QString(100000, QChar('y')) + "answer-last")};
        s.messages.last().reasoning = QString(200000, QChar('r')) + "reason-last";
        QVERIFY(chat.saveSession(s));
        QVERIFY(updateHistoryIndex(temp.path()));
        QCOMPARE(readHistoryPage(temp.path(), "input-last", {}, {}, 5).rows.size(), 1);
        QCOMPARE(readHistoryPage(temp.path(), "reason-last", {}, {}, 5).rows.size(), 0);
        Replay net;
        net.responses = {{openText + done}};
        NuwaMainWindow window(temp.path(), nullptr, &net);
        window.selectSession(s.id);
        QCOMPARE(window.findChildren<QLabel *>("longMessagePreview").size(), 3);
        auto *composer = window.findChild<ComposerTextEdit *>();
        QVERIFY(composer);
        composer->setPlainText("continue");
        composer->submitRequested();
        QTRY_COMPARE_WITH_TIMEOUT(window.sessions().first().messages.last().status, "done", 3000);
        QCOMPARE(net.requests.size(), 1);
        QVERIFY(net.requests.first().contains("input-last"));
        QVERIFY(net.requests.first().contains("answer-last"));
        QVERIFY(!net.requests.first().contains("reason-last"));
        const auto saved = chat.loadAllSessions().first();
        QCOMPARE(saved.messages.size(), 4);
        QVERIFY(saved.messages.at(0) == s.messages.at(0));
        QVERIFY(saved.messages.at(1) == s.messages.at(1));
    }

    void readerMatchesSidebarAcrossPagesAndLowercaseExpansions() {
        const auto text = QString(8191, QChar('x')) + QStringLiteral("İstanbul · İSTANBUL");
        const auto needle = QStringLiteral("i̇ST");
        auto hit = findMessageText(text, needle);
        QVERIFY(hit);
        QCOMPARE(text.mid(hit->begin, hit->end - hit->begin), QStringLiteral("İst"));
        hit = findMessageText(text, needle, hit->end);
        QVERIFY(hit);
        QCOMPARE(text.mid(hit->begin, hit->end - hit->begin), QStringLiteral("İST"));
        QVERIFY(!findMessageText(text, needle, hit->end));
        QVERIFY(!findMessageText(text, {}));
    }

    void sidebarSearchRevealsOlderBodyHitAndFindsItsTail() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        QVERIFY(chat.saveSettings(offline()));
        ChatSession s;
        s.title = "searchable title";
        for (int i = 0; i < 90; ++i) {
            s.messages.append(message("user", QString::number(i)));
            s.messages.append(message("assistant", "ordinary reply"));
        }
        const auto body = QString(50000, QChar('Z')) + "needle-tail";
        s.messages[21].content = body;
        QVERIFY(chat.saveSession(s));
        const auto term = QStringLiteral("NEEDLE-TAIL");
        const auto fallback = readHistoryPage(temp.path(), term, {}, {}, 5);
        QCOMPARE(fallback.rows.size(), 1);
        QCOMPARE(fallback.rows.first().hit.messageId, s.messages.at(21).id);
        QVERIFY(updateHistoryIndex(temp.path()));
        const auto indexed = readHistoryPage(temp.path(), term, {}, {}, 5);
        QCOMPARE(indexed.rows.size(), 1);
        QCOMPARE(indexed.rows.first().hit.messageId, s.messages.at(21).id);
        const auto title = readHistoryPage(temp.path(), "searchable", {}, {}, 5);
        QCOMPARE(title.rows.size(), 1);
        QVERIFY(title.rows.first().hit.messageId.isEmpty());
        Replay net;
        NuwaMainWindow window(temp.path(), nullptr, &net);
        window.resize(1080, 760);
        window.show();
        auto *search = window.findChild<QLineEdit *>();
        QVERIFY(search);
        search->show();
        search->setText(term);
        QTRY_VERIFY_WITH_TIMEOUT(!search->property("historyBusy").toBool(), 3000);
        auto *row = window.findChild<ClickableWidget *>("ordinarySessRow");
        QVERIFY(row);
        row->clicked();
        QVERIFY(!search->property("historyBusy").toBool());
        auto *hit = window.findChild<QPushButton *>("transcriptHit");
        QVERIFY(hit);
        QVERIFY(window.findChild<QPushButton *>("transcriptNewer"));
        QScrollArea *transcript = nullptr;
        const auto areas = window.findChildren<QScrollArea *>();
        for (auto *area : areas) if (area->isAncestorOf(hit)) transcript = area;
        QVERIFY(transcript);
        auto *bar = transcript->verticalScrollBar();
        // Let queued work accumulate, as on a busy desktop. A newly created
        // widget can report itself visible before the scroll range is known.
        QTest::qSleep(40);
        QTRY_VERIFY_WITH_TIMEOUT(bar->maximum() > transcript->height(), 3000);
        const auto onScreen = [&] {
            const auto top = hit->mapTo(transcript->viewport(), QPoint()).y();
            return top >= 0 && top + hit->height() <= transcript->viewport()->height()
                && !hit->visibleRegion().isEmpty();
        };
        QTRY_VERIFY_WITH_TIMEOUT(bar->value() > 0 && onScreen(), 3000);
        hit->click();
        auto *document = window.findChild<QPlainTextEdit *>("messageTextPage");
        QVERIFY(document);
        QCOMPARE(document->textCursor().selectedText(), "needle-tail");
        document->window()->close();
        const auto previousMaximum = bar->maximum();
        bar->triggerAction(QAbstractSlider::SliderToMaximum);
        window.resize(1080, 860);
        QTRY_VERIFY_WITH_TIMEOUT(bar->maximum() < previousMaximum, 3000);
        QTest::qWait(50);
        QVERIFY(!onScreen());
        QCOMPARE(bar->value(), bar->maximum());
        window.findChild<QPushButton *>("transcriptNewer")->click();
        QVERIFY(!window.findChild<QPushButton *>("transcriptHit"));
        window.selectSession(s.id, indexed.rows.first().hit);
        hit = window.findChild<QPushButton *>("transcriptHit");
        QVERIFY(hit);
        // The area can survive a detached page while alignment is queued.
        auto *content = transcript->takeWidget();
        QVERIFY(content);
        QTest::qWait(25);
        transcript->setWidget(content);
        QTRY_VERIFY_WITH_TIMEOUT(onScreen(), 3000);
        QCOMPARE(window.sessions().first().messages.size(), 180);
        QVERIFY(window.sessions().first().messages.at(21).content == body);
        window.selectSession(s.id, {s.messages.at(21).id, "obsolete"});
        QVERIFY(!window.findChild<QPushButton *>("transcriptHit"));
        QVERIFY(net.requests.isEmpty());
    }

    void transcriptPagingDoesNotTruncateReplayOrSave() {
        QTemporaryDir temp;
        QVERIFY(temp.isValid());
        ChatDatabase chat(temp.path());
        KnowledgeDatabase studio(temp.filePath("nuwa_knowledge.db"));
        QVERIFY(chat.saveSettings(offline()));
        ChatSession s;
        for (int i = 0; i < 65; ++i) {
            s.messages.append(message("user", QString("question-%1-end").arg(i)));
            s.messages.append(message("assistant", QString("answer-%1-end").arg(i)));
        }
        QVERIFY(chat.saveSession(s));
        QVERIFY(updateHistoryIndex(temp.path()));
        Probe audit(temp.filePath("nuwa_chat.db"));
        audit.sql("CREATE TABLE touched(op TEXT,seq INTEGER)");
        audit.sql("CREATE TRIGGER count_insert AFTER INSERT ON messages BEGIN "
                  "INSERT INTO touched VALUES('insert',NEW.seq); END");
        audit.sql("CREATE TRIGGER count_delete AFTER DELETE ON messages BEGIN "
                  "INSERT INTO touched VALUES('delete',OLD.seq); END");
        Replay net;
        net.responses = {{openText + done}};
        NuwaMainWindow window(temp.path(), nullptr, &net);
        QVERIFY(window.sessions().isEmpty());
        window.selectSession(s.id);
        auto shown = [&] { return window.findChildren<AssistantMessageWidget *>().size()
                               + window.findChildren<QFrame *>("userMsgBubble").size(); };
        QCOMPARE(window.sessions().first().messages.size(), 130);
        QCOMPARE(shown(), 64);
        QVERIFY(!window.findChild<QPushButton *>("transcriptNewer"));
        for (int i = 0; i < 2; ++i) {
            auto *older = window.findChild<QPushButton *>("transcriptOlder");
            QVERIFY(older);
            older->click();
            QCOMPARE(shown(), i == 0 ? 64 : 2);
        }
        QVERIFY(!window.findChild<QPushButton *>("transcriptOlder"));
        auto *newer = window.findChild<QPushButton *>("transcriptNewer");
        QVERIFY(newer);
        newer->click();
        QCOMPARE(shown(), 64);
        auto *composer = window.findChild<ComposerTextEdit *>();
        QVERIFY(composer);
        composer->setPlainText("next question");
        composer->submitRequested();
        QTRY_COMPARE_WITH_TIMEOUT(window.sessions().first().messages.last().status, "done", 3000);
        QCOMPARE(net.requests.size(), 1);
        QVERIFY(net.requests.first().contains("question-0-end"));
        QVERIFY(net.requests.first().contains("answer-64-end"));
        QCOMPARE(shown(), 64);
        QVERIFY(!window.findChild<QPushButton *>("transcriptNewer"));
        QCOMPARE(window.sessions().first().messages.size(), 132);
        const auto saved = chat.loadAllSessions().first();
        QCOMPARE(saved.messages.size(), 132);
        QCOMPARE(saved.messages.first().content, "question-0-end");
        QCOMPARE(saved.messages.last().content, "reply");
        QCOMPARE(audit.sql("SELECT count(*) FROM touched WHERE seq<130"), "0");
        QCOMPARE(audit.sql("SELECT count(*) FROM touched WHERE op='insert'"), "3");
        QCOMPARE(audit.sql("SELECT count(*) FROM touched WHERE op='delete'"), "1");
    }
};

QTEST_MAIN(TestHistory)
#include "TestHistory.moc"
