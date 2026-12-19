/**
 * @file History.h
 * @brief 侧边栏聊天历史游标分页查询、跨库绑定关联与后台 FTS5 增量索引构建接口声明。
 *
 * 模块职责：
 * - 定义与完整 `ChatSession` 严格隔离的轻量侧边栏视图类型（`HistoryCursor`、`HistoryHit`、`HistoryRow`、`HistoryPage`），杜绝将分页摘要误传给 `saveSession()` 导致消息被清空。
 * - 声明支持任意线程调用的只读分页检索函数 `readHistoryPage` 与后台增量 FTS5 索引维护函数 `updateHistoryIndex`。
 *
 * 调用链与依赖：
 * - 上游：`MainWindow` 侧边栏异步后台任务及 `TestHistory` 大规模并发/退化测试。
 * - 下游：`Models.h`、`DatabaseInternal.h` 以及本地 SQLite 库文件 (`nuwa_chat.db` 与 `nuwa_knowledge.db`)。
 *
 * 核心约束：
 * - 线程安全：每次调用在当前线程独立创建并销毁匿名 `QSqlDatabase` 连接，不共享任何全局连接或 UI 状态。
 * - 优雅退化：`history_fts_v1` 仅为纯加速器；当 FTS5 不可用、回填未完成、存在外部同名表冲突或单会话超长 (`dirty = 2`) 时，自动在同一事务快照内回退校验原始表行，保证零漏检与零幻读。
 */
#pragma once

#include "Models.h"
#include <functional>
#include <optional>

namespace Nuwa {

/** 侧边栏稳定降序分页复合游标 `(updatedAt, rowId)`。 */
// Sidebar data is deliberately not a ChatSession. A page must never be passed to saveSession().
struct HistoryCursor {
    qint64 updatedAt;
    qint64 rowId;
};

/** 搜索命中定位信息（首个命中消息 ID 与原始搜索词；标题直接命中时 `messageId` 为空）。 */
struct HistoryHit {
    QString messageId;
    QString query;
};

/** 侧边栏单行会话摘要记录。 */
struct HistoryRow {
    QString id;
    QString title;
    HistoryCursor cursor;
    std::optional<SessionCreationBinding> binding;
    HistoryHit hit;
};

/** 单页历史查询结果（含是否还有下一页 `more`、事务成功标志 `ok` 与是否走 FTS5 索引路径 `indexed`）。 */
struct HistoryPage {
    QList<HistoryRow> rows;
    bool more = false;
    bool ok = false;
    bool indexed = false;
};

/** 协作式取消谓词，供后台检索或索引线程在长扫描中途快速响应新一代请求并中止旧事务。 */
using HistoryCancelled = std::function<bool()>;
/**
 * 在只读快照事务中按 `(updated_at DESC, rowid ASC)` 读取一页会话历史，支持关键词全文检索与创作群组过滤 (`groupId`)。
 * `limit` 合法区间为 `[1, 100]`。
 */
HistoryPage readHistoryPage(const QString &directory, const QString &query, const QString &groupId,
                            std::optional<HistoryCursor> after, int limit,
                            const HistoryCancelled &cancelled = {});
/**
 * 安装触发器并分批回填/刷新 `nuwa_chat.db` 内的 FTS5 UTF-16 十六进制短语索引。
 */
// Accelerator only. An absent, incomplete or unsupported index falls back to reading source rows.
bool updateHistoryIndex(const QString &directory, const HistoryCancelled &cancelled = {});

} // namespace Nuwa
