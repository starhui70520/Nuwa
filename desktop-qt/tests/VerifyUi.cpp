/**
 * @file VerifyUi.cpp
 * @brief Nuwa Qt 桌面端核心创作场景自动化界面渲染与视觉回归截图生成程序。
 *
 * 模块职责：
 * - 在独立临时数据目录中启动 `NuwaMainWindow`，预置多条普通历史会话与《长安夜雨 · 诡案录》示例创作企划。
 * - 等待后台侧边栏分页查询稳定后，依次抓取并导出三张核心状态截图：
 *   1. `cpp_1_creation_welcome.png`：三段式侧边栏 + 创作主会话欢迎卡片与快捷指令。
 *   2. `cpp_2_director_chat.png`：含深度思考折叠框、双子角色调用展开详情卡片及 Markdown 排版的导演多角色协同对话视图。
 *   3. `cpp_3_worldbook_sandbox.png`：苏晚晴局部视角下的三层本地知识召回与信息迷雾机密拦截沙箱弹窗。
 *
 * 调用链与依赖：
 * - 上游：桌面端 UI 冒烟验证目标手动或 CI 无头环境运行（支持命令行首参指定截图输出目录）。
 * - 下游：`MainWindow.h`、`Dialogs.h`。
 *
 * 核心约束：若后台侧边栏历史加载在 5 秒内未就绪或渲染行数不足，返回非零退出码 (`2` / `3`) 阻断假绿。
 */
#include "Dialogs.h"
#include "MainWindow.h"

#include <QApplication>
#include <QDir>
#include <QFont>
#include <QElapsedTimer>
#include <QThread>
#include <QTemporaryDir>
#include <iostream>

using namespace Nuwa;

int main(int argc, char *argv[]) {
    QApplication app(argc, argv);
    app.setStyle(QStringLiteral("Fusion"));
    app.setFont(QFont(QStringLiteral("Microsoft YaHei UI"), 10));

    const QString outDir = argc > 1
        ? QString::fromLocal8Bit(argv[1])
        : QDir::temp().filePath(QStringLiteral("nuwa_cpp_ui_shots"));
    QDir().mkpath(outDir);

    QTemporaryDir tmp;
    NuwaMainWindow win(tmp.path());
    win.resize(1260, 820);
    win.show();
    app.processEvents();
    const auto waitForHistory = [&] {
        auto *search = win.findChild<QLineEdit *>();
        if (!search) return false;
        QElapsedTimer timer;
        timer.start();
        while (search->property("historyBusy").toBool() && timer.elapsed() < 5000) {
            app.processEvents();
            QThread::msleep(1);
        }
        app.processEvents();
        return !search->property("historyBusy").toBool()
            && win.findChildren<QFrame *>("ordinarySessRow").size() >= 5;
    };

    // Seed a few normal chats so all 3 sections (角色 / 项目 / 聊天) are visible in screenshot
    for (const QString &t : {
             QStringLiteral("输出1000字古风悬疑大纲"),
             QStringLiteral("盛唐坊市宵禁历史考据"),
             QStringLiteral("人物对话张力润色建议"),
             QStringLiteral("多角色视角冲突拆解笔记"),
             QStringLiteral("长篇连载伏笔回收清单"),
             QStringLiteral("世界书关键词触发调优讨论"),
         }) {
        ChatSession normal;
        normal.title = t;
        win.sessions().append(normal);
        win.chatDb().saveSession(normal);
    }

    // 1. Seed demo & Creation Welcome
    win.seedDemoProject();
    const auto grp = win.studioState().creationGroups.first();
    win.startCreationSession(grp.id);
    win.hideToast();
    if (!waitForHistory()) return 2;
    win.grab().save(QDir(outDir).filePath(QStringLiteral("cpp_1_creation_welcome.png")));

    // 2. Director multi-character orchestration turn
    ChatSession sess;
    sess.id = QStringLiteral("demo_s1");
    sess.title = QStringLiteral("夜雨入鬼市试探苏晚晴");
    ChatMessage uMsg;
    uMsg.role = QStringLiteral("user");
    uMsg.content = QStringLiteral("夜雨入鬼市，写一段 @沈清河 带着残玉登门试探 @苏晚晴 昨夜黑衣人求药之事的对手戏，先调用两人角色接口获取真实反应。");
    ChatMessage aMsg;
    aMsg.id = QStringLiteral("demo_a1");
    aMsg.role = QStringLiteral("assistant");
    aMsg.reasoning = QStringLiteral("分析当前场景：沈清河握有青鸾残玉，且知晓药庐外有内卫暗哨（苏晚晴不知）；苏晚晴昨夜见过黑衣哑仆求购寒鸦散解药。绝不可透传礼部尚书裴寂的导演机密。");
    aMsg.thinkingSeconds = 2.4;
    aMsg.content = QStringLiteral(
        "### 鬼市药庐 · 檐下雨声\n\n"
        "西市地下青灯摇曳，湿冷的雨气顺着石阶灌入药庐。**沈清河**收伞立于槛外，拇指无意识地摩挲着腰间横刀刀柄，将半块刻有「青鸾」暗纹的残玉推至柜台。\n\n"
        "> 「苏姑娘好记性，雪蟾散的账本帅记着。只是昨夜来买药引的那位黑衣哑仆，留下的铜绿宫钱，怕比三瓶药贵重得多。」\n\n"
        "**苏晚晴**慢条斯理地拨了拨铜秤上的戥星，唇角笑意愈发温婉，眼底却亮得像淬了薄霜：「沈大人好大的威风，进了鬼市还拿官府那套审人？小女子开门做买卖，只认银子不认人——大人若真想打听旧案，先把上回赊的雪蟾散结了再说。」");
    sess.messages = {uMsg, aMsg};
    win.sessions().prepend(sess);
    win.chatDb().saveSession(sess);

    SessionCreationBinding binding;
    binding.sessionId = sess.id;
    binding.mode = SessionRoleMode::CreationSession;
    binding.groupId = grp.id;
    win.knowledgeDb().saveSessionBinding(binding);
    win.mutableStudioState().bindingsBySessionId.insert(sess.id, binding);

    CharacterInvocationRecord r1;
    r1.sessionId = sess.id;
    r1.assistantMessageId = aMsg.id;
    r1.characterId = QStringLiteral("demo_char_shen_qinghe");
    r1.characterName = QStringLiteral("沈清河");
    r1.avatarPreset = CharacterAvatarPreset::InkSword;
    r1.injectedKnowledge = QStringLiteral("戌时宵禁后的西市鬼市药庐内，青灯微晃。你带着三日前截获的青鸾残玉上门，怀疑昨夜有人来药庐求购奇毒解药。");
    r1.promptToCharacter = QStringLiteral("推门见到正在拨弄草药的苏晚晴，你如何既试探昨夜黑衣人之事，又避免在暗哨眼皮底下暴露太液池旧案？");
    r1.characterReply = QStringLiteral("（收伞立于门槛外，拇指轻轻摩挲着腰间横刀刀柄，目光扫过窗缝外潮湿的巷影，声音低沉而克制）「苏姑娘，雪蟾散的账改日一并奉还。只是昨夜亥时，似有位不爱开口的客人来讨过寒鸦散的药引——这半块残玉，你应当认得。」");
    r1.recalledMemoriesUsed = 2;
    r1.triggeredLoreTitles = {QStringLiteral("永夜宵禁与鬼市规矩"), QStringLiteral("青鸾残玉与寒鸦散"), QStringLiteral("沈清河的密信（仅沈清河知情）")};
    r1.status = CharacterCallStatus::Done;
    r1.elapsedMs = 1680;
    r1.seqOrder = 0;

    CharacterInvocationRecord r2;
    r2.sessionId = sess.id;
    r2.assistantMessageId = aMsg.id;
    r2.characterId = QStringLiteral("demo_char_su_wanqing");
    r2.characterName = QStringLiteral("苏晚晴");
    r2.avatarPreset = CharacterAvatarPreset::JadeHerb;
    r2.injectedKnowledge = QStringLiteral("沈清河踏着夜雨走进鬼市药庐，拿出半块青鸾残玉，旁敲侧击问起昨夜黑衣哑仆求购寒鸦散解药之事。");
    r2.promptToCharacter = QStringLiteral("面对沈清河的试探，你会如何接招？记得顺便敲打他还清上次赊账。");
    r2.characterReply = QStringLiteral("（慢条斯理放下铜戥，笑眯眯抬眼望他，越是警觉笑得越甜）「哎呀，沈大人大驾光临，小女子还当您是来结那三瓶上品雪蟾散的银子呢。鬼市有鬼市的规矩，进门不问客商出身——大人若想拿半块破石头套小女子的话，这买卖可不划算。」");
    r2.recalledMemoriesUsed = 2;
    r2.triggeredLoreTitles = {QStringLiteral("永夜宵禁与鬼市规矩"), QStringLiteral("青鸾残玉与寒鸦散")};
    r2.status = CharacterCallStatus::Done;
    r2.elapsedMs = 1420;
    r2.seqOrder = 1;

    win.knowledgeDb().upsertCharacterCall(r1);
    win.knowledgeDb().upsertCharacterCall(r2);
    win.selectSession(sess.id);
    win.hideToast();
    if (!waitForHistory()) return 3;
    win.expandFirstAssistantInvocation();
    app.processEvents();
    win.grab().save(QDir(outDir).filePath(QStringLiteral("cpp_2_director_chat.png")));

    // 3. Worldbook Sandbox (Su perspective -> Information Fog)
    CreationGroupWorldbookDialog wbDlg(
        win.currentPalette(),
        [&]() -> const CreationStudioState & { return win.studioState(); },
        grp,
        [](const CreationGroup &) { return true; },
        [](const QString &) { return true; },
        [](const WorldbookEntry &) { return true; },
        [](const QString &) { return true; },
        [](const QString &) {},
        [](const QString &) {},
        [&](const QString &gid, const QString &q, const QString &cid) { return win.previewLocalKnowledge(gid, q, cid); },
        &win);
    wbDlg.switchTab(2);
    wbDlg.setSandboxPerspective(QStringLiteral("demo_char_su_wanqing"));
    wbDlg.show();
    app.processEvents();
    wbDlg.grab().save(QDir(outDir).filePath(QStringLiteral("cpp_3_worldbook_sandbox.png")));
    wbDlg.close();

    win.close();
    std::cout << "CPP_UI_SHOTS_OK: " << outDir.toStdString() << std::endl;
    return 0;
}
