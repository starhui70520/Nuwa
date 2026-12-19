/**
 * @file TestCore.cpp
 * @brief 角色创作编排纯函数 (`CharacterCreationService`) 与本地三层知识检索/信息迷雾隔离 (`KnowledgeDatabase`) 单元测试。
 *
 * 模块职责：
 * - 验证多段 `<call_character>` XML 解析、开场白提取、流式未闭合标签前缀遮蔽及超长尾随续写切分判定 (`shouldCutoverToCharacterExecution`)。
 * - 验证演员表精确名/别名/包含匹配与记忆提炼 Markdown JSON 清洗去重。
 * - 基于《长安夜雨 · 诡案录》种子数据，验证导演全局视角、沈清河局部机密视角与苏晚晴受限视角下的 FTS4 记忆唤醒及 `blockedSecretTitles` 信息迷雾屏蔽准确性。
 *
 * 调用链与依赖：
 * - 上游：CTest / QtTest 测试运行器执行 `TestCore`。
 * - 下游：`AiOrchestrator.h`、`KnowledgeDatabase.h`、`Models.h`。
 *
 * 核心约束：所有数据库实例均创建在 `QTemporaryDir` 一次性临时目录内，测试结束自动清理。
 */
#include "AiOrchestrator.h"
#include "Dialogs.h"
#include "KnowledgeDatabase.h"
#include "Models.h"
#include "Theme.h"

#include <QDir>
#include <QScrollArea>
#include <QTemporaryDir>
#include <QtTest/QtTest>

using namespace Nuwa;

/** 角色编排协议解析与三层本地知识引擎核心逻辑测试套件。 */
class TestCore : public QObject {
    Q_OBJECT
private slots:
    void testExtractCharacterCallsMultiAndPreText() {
        const QString raw = QStringLiteral(
            "夜雨敲打着客栈窗棂，烛火微晃。\n"
            "<call_character name=\"沈清河\">\n"
            "<knowledge>客栈二楼出现半枚玄铁鱼符，死者无外伤。</knowledge>\n"
            "<prompt>苏晚晴把玄铁鱼符推到你面前，问你认不认识此物，你如何回应？</prompt>\n"
            "</call_character>\n"
            "<call_character name=\"苏晚晴\">\n"
            "<knowledge>你刚在暗格里搜出玄铁鱼符，怀疑与不良帅旧部有关。</knowledge>\n"
            "<prompt>盯着沈清河的神色变化，追问一句。</prompt>\n"
            "</call_character>");
        const auto res = CharacterCreationService::extractCharacterCalls(raw);
        QCOMPARE(res.first, QStringLiteral("夜雨敲打着客栈窗棂，烛火微晃。"));
        QCOMPARE(res.second.size(), 2);
        QCOMPARE(res.second[0].characterName, QStringLiteral("沈清河"));
        QCOMPARE(res.second[0].injectedKnowledge, QStringLiteral("客栈二楼出现半枚玄铁鱼符，死者无外伤。"));
        QVERIFY(res.second[0].promptToCharacter.contains(QStringLiteral("玄铁鱼符")));
        QCOMPARE(res.second[1].characterName, QStringLiteral("苏晚晴"));
    }

    void testVisibleDirectorStreamPrefix() {
        QCOMPARE(CharacterCreationService::visibleDirectorStreamPrefix(QStringLiteral("风雪渐急。<call_char")),
                 QStringLiteral("风雪渐急。"));
        QCOMPARE(CharacterCreationService::visibleDirectorStreamPrefix(QStringLiteral("风雪渐急。<")),
                 QStringLiteral("风雪渐急。"));
        QCOMPARE(CharacterCreationService::visibleDirectorStreamPrefix(
                     QStringLiteral("风雪渐急。\n<call_character name=\"沈清河\"><prompt>你好</prompt>")),
                 QStringLiteral("风雪渐急。"));
        QCOMPARE(CharacterCreationService::visibleDirectorStreamPrefix(QStringLiteral("战力评估 a < b 成立")),
                 QStringLiteral("战力评估 a < b 成立"));
    }

    void testShouldCutoverToCharacterExecution() {
        QVERIFY(!CharacterCreationService::shouldCutoverToCharacterExecution(
            QStringLiteral("<call_character name=\"沈清河\"><prompt>问话</prompt></call_character>\n<call_char")));
        QVERIFY(CharacterCreationService::shouldCutoverToCharacterExecution(
            QStringLiteral("<call_character name=\"沈清河\"><prompt>问话</prompt></call_character>\n"
                           "沈清河微微眯起眼，正欲开口替自己辩解几句，忽然听见楼下传来脚步声……")));
    }

    void testMatchCharacterInCast() {
        CharacterCard c1;
        c1.id = QStringLiteral("c1");
        c1.name = QStringLiteral("沈清河");
        c1.aliases = {QStringLiteral("沈少卿"), QStringLiteral("清河")};
        CharacterCard c2;
        c2.id = QStringLiteral("c2");
        c2.name = QStringLiteral("苏晚晴");
        c2.aliases = {QStringLiteral("苏捕头")};
        const QList<CharacterCard> cast = {c1, c2};

        const auto m1 = CharacterCreationService::matchCharacterInCast(QStringLiteral("「沈少卿」"), cast);
        QVERIFY(m1.has_value());
        QCOMPARE(m1->id, QStringLiteral("c1"));
        const auto m2 = CharacterCreationService::matchCharacterInCast(QStringLiteral("苏晚晴"), cast);
        QVERIFY(m2.has_value());
        QCOMPARE(m2->id, QStringLiteral("c2"));
        QVERIFY(!CharacterCreationService::matchCharacterInCast(QStringLiteral("无名路人"), cast).has_value());
    }

    void testParseExtractedMemoriesJson() {
        const QString raw = QStringLiteral(
            "```json\n"
            "[\n"
            "  {\"content\": \"与苏晚晴约定三日后在怀远坊暗桩汇合\", \"keywords\": [\"怀远坊\", \"苏晚晴\"], \"pinned\": true},\n"
            "  {\"content\": \"已知旧记忆条目\", \"keywords\": [\"旧记忆\"], \"pinned\": false}\n"
            "]\n"
            "```");
        const auto parsed = CharacterCreationService::parseExtractedMemoriesJson(
            raw, QStringLiteral("c_shen"), {QStringLiteral("已知旧记忆条目")}, QStringLiteral("s_123"));
        QCOMPARE(parsed.size(), 1);
        QCOMPARE(parsed[0].content, QStringLiteral("与苏晚晴约定三日后在怀远坊暗桩汇合"));
        QCOMPARE(parsed[0].keywords, QStringList({QStringLiteral("怀远坊"), QStringLiteral("苏晚晴")}));
        QVERIFY(parsed[0].isPinned);
    }

    void testSqliteFts4RetrievalAndInformationFog() {
        QTemporaryDir tmp;
        QVERIFY(tmp.isValid());
        KnowledgeDatabase db(QDir(tmp.path()).filePath(QStringLiteral("nuwa_knowledge.db")));
        const auto grp = db.seedDemoProject();
        const auto charsList = db.loadAllCharacters();
        QMap<QString, CharacterCard> chars;
        for (const auto &c : charsList) chars.insert(c.id, c);
        const auto lore = db.loadAllWorldbookByGroup().value(grp.id);
        const QString query = QStringLiteral("苏晚晴提起昨夜黑衣哑仆求购寒鸦散解药，沈清河是否收到过密信？太液池真凶是谁？");

        const auto dirRes = db.retrieveKnowledge(query, {}, lore, std::nullopt);
        const auto dirTitles = dirRes.allMatchedLoreTitles();
        QVERIFY(dirTitles.contains(QStringLiteral("永夜宵禁与鬼市规矩")));
        QVERIFY(dirTitles.contains(QStringLiteral("幕后真相伏笔（仅主会话导演可见）")));
        QVERIFY(dirTitles.contains(QStringLiteral("沈清河的密信（仅沈清河知情）")));
        QVERIFY(dirRes.blockedSecretTitles.isEmpty());

        const auto shenRes = db.retrieveKnowledge(query, {}, lore, chars.value(QStringLiteral("demo_char_shen_qinghe")));
        const auto shenTitles = shenRes.allMatchedLoreTitles();
        QVERIFY(shenTitles.contains(QStringLiteral("沈清河的密信（仅沈清河知情）")));
        QVERIFY(!shenTitles.contains(QStringLiteral("幕后真相伏笔（仅主会话导演可见）")));
        QVERIFY(shenRes.blockedSecretTitles.contains(QStringLiteral("幕后真相伏笔（仅主会话导演可见）")));

        const auto suRes = db.retrieveKnowledge(query, {}, lore, chars.value(QStringLiteral("demo_char_su_wanqing")));
        const auto suTitles = suRes.allMatchedLoreTitles();
        QVERIFY(!suTitles.contains(QStringLiteral("沈清河的密信（仅沈清河知情）")));
        QVERIFY(!suTitles.contains(QStringLiteral("幕后真相伏笔（仅主会话导演可见）")));
        QVERIFY(suRes.blockedSecretTitles.contains(QStringLiteral("沈清河的密信（仅沈清河知情）")));
        QVERIFY(suRes.blockedSecretTitles.contains(QStringLiteral("幕后真相伏笔（仅主会话导演可见）")));
        bool recalledHanya = false;
        for (const auto &m : suRes.recalledMemories) {
            if (m.content.contains(QStringLiteral("寒鸦散"))) recalledHanya = true;
        }
        QVERIFY(recalledHanya);
    }

    void testMultiProjectFtsOwnerPushdownNoStarvation() {
        QTemporaryDir tmp;
        QVERIFY(tmp.isValid());
        KnowledgeDatabase db(QDir(tmp.path()).filePath(QStringLiteral("nuwa_knowledge.db")));

        CreationGroup targetGroup;
        targetGroup.id = QStringLiteral("grp_target");
        targetGroup.name = QStringLiteral("主企划");
        QVERIFY(db.upsertCreationGroup(targetGroup));

        // 3 manual-only lore entries in targetGroup: n=3, df=1 -> raw IDF = ln(4.5/1.5)+0.6 = 1.6986 (< 1.8 threshold),
        // requiring FTS4 boost (1.6986 * 1.2 = 2.0383 >= 1.8) to be recalled.
        for (int i = 0; i < 3; ++i) {
            WorldbookEntry e;
            e.id = QStringLiteral("target_lore_%1").arg(i);
            e.groupId = targetGroup.id;
            e.title = i == 0 ? QStringLiteral("古卷残篇甲") : QStringLiteral("普通条目%1").arg(i);
            e.content = i == 0 ? QStringLiteral("此处记载了星渊秘辛的唯一线索。") : QStringLiteral("寻常市井风物志记载。");
            e.activationMode = LoreActivationMode::ManualOnly;
            QVERIFY(db.upsertWorldbookEntry(e));
        }

        CharacterCard targetChar;
        targetChar.id = QStringLiteral("char_target");
        targetChar.name = QStringLiteral("林月");
        for (int i = 0; i < 3; ++i) {
            CharacterMemoryEntry m;
            m.id = QStringLiteral("target_mem_%1").arg(i);
            m.characterId = targetChar.id;
            m.content = i == 0 ? QStringLiteral("曾与师父在星渊裂谷立下誓约。") : QStringLiteral("日常剑术修行记录。");
            m.isPinned = false;
            targetChar.memories.append(m);
        }
        QVERIFY(db.upsertCharacter(targetChar, targetGroup.id));

        // Insert > 64 newer FTS documents in another project and another character sharing the token "星渊".
        CreationGroup noiseGroup;
        noiseGroup.id = QStringLiteral("grp_noise");
        noiseGroup.name = QStringLiteral("干扰企划");
        QVERIFY(db.upsertCreationGroup(noiseGroup));
        for (int i = 0; i < 72; ++i) {
            WorldbookEntry noise;
            noise.id = QStringLiteral("noise_lore_%1").arg(i);
            noise.groupId = noiseGroup.id;
            noise.title = QStringLiteral("干扰设定%1").arg(i);
            noise.content = QStringLiteral("星渊高频干扰设定文本编号%1").arg(i);
            noise.activationMode = LoreActivationMode::ManualOnly;
            QVERIFY(db.upsertWorldbookEntry(noise));
        }

        CharacterCard noiseChar;
        noiseChar.id = QStringLiteral("char_noise");
        noiseChar.name = QStringLiteral("路人");
        for (int i = 0; i < 72; ++i) {
            CharacterMemoryEntry nm;
            nm.id = QStringLiteral("noise_mem_%1").arg(i);
            nm.characterId = noiseChar.id;
            nm.content = QStringLiteral("星渊高频干扰角色记忆编号%1").arg(i);
            nm.isPinned = false;
            noiseChar.memories.append(nm);
        }
        QVERIFY(db.upsertCharacter(noiseChar));

        const auto targetLore = db.loadAllWorldbookByGroup().value(targetGroup.id);
        const auto dirRes = db.retrieveKnowledge(QStringLiteral("星渊"), {}, targetLore, std::nullopt);
        QCOMPARE(dirRes.ftsRecalledLore.size(), 1);
        QCOMPARE(dirRes.ftsRecalledLore.first().id, QStringLiteral("target_lore_0"));

        const auto loadedTargetChar = [&]() -> CharacterCard {
            for (const auto &c : db.loadAllCharacters()) {
                if (c.id == targetChar.id) return c;
            }
            return {};
        }();
        const auto charRes = db.retrieveKnowledge(QStringLiteral("星渊"), {}, targetLore, loadedTargetChar);
        QCOMPARE(charRes.recalledMemories.size(), 1);
        QCOMPARE(charRes.recalledMemories.first().id, QStringLiteral("target_mem_0"));
    }

    void testCrlfCodeFenceAndScrollableGroupDialog() {
        const auto pal = getPalette(false);
        const QString lfMd = QStringLiteral("```cpp\nint x = 42;\nreturn x;\n```\n### 标题\n正文 `inline` **加粗**");
        const QString crlfMd = QStringLiteral("```cpp \r\nint x = 42;\r\nreturn x;\r\n```\r\n### 标题\r\n正文 `inline` **加粗**");
        const QString lfHtml = markdownToHtml(lfMd, pal);
        const QString crlfHtml = markdownToHtml(crlfMd, pal);
        QVERIFY(crlfHtml.contains(QStringLiteral("<pre")));
        QVERIFY(crlfHtml.contains(QStringLiteral("int x = 42;\nreturn x;")));
        QCOMPARE(crlfHtml, lfHtml);

        CreationGroup group;
        group.id = QStringLiteral("g1");
        group.name = QStringLiteral("群像企划");
        QList<CharacterCard> manyChars;
        for (int i = 0; i < 12; ++i) {
            CharacterCard c;
            c.id = QStringLiteral("c_%1").arg(i);
            c.name = QStringLiteral("角色%1").arg(i);
            c.personality = QStringLiteral("沉稳敏锐");
            manyChars.append(c);
            group.characterIds.append(c.id);
        }
        NewInCreationGroupDialog dlg(
            pal, group, manyChars, manyChars,
            [](const QString &) {}, [](const QString &, const QString &) {}, [](const QString &) {});
        auto *scroll = dlg.findChild<QScrollArea *>(QStringLiteral("newInGroupCharScroll"));
        QVERIFY(scroll != nullptr);
        QVERIFY(scroll->widgetResizable());
        QCOMPARE(dlg.maximumHeight(), 640);
    }
};

QTEST_MAIN(TestCore)
#include "TestCore.moc"
