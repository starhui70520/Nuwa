package com.rankchord.nuwa.nativeapp.viewmodel

import kotlinx.coroutines.CancellationException

/**
 * 模块职责：角色工坊（Character Studio）数据库写事务与 UI 状态发布的两阶段边界协调函数。
 *
 * 状态流与事件调用链：
 * - 上游调用方：[ChatViewModel.editStudio]（角色卡、角色记忆、创作分组及世界书词条的增删改事务）。
 * - 下游依赖：依次驱动 SQLite 事务闭包 `transaction`、内存状态发布 `publish`、异常分流 `failed` 与弹窗收尾回调 `complete`。
 *
 * 事务幂等性核心约束：
 * - 使用 `committed` 布尔标记严格区分“SQLite 写事务本身失败”与“写事务已成功提交但后续 UI 刷新抛错”；
 *   一旦 `committed == true`，`complete(true)` 仍会通知编辑弹窗正常关闭并由 `failed(_, committed = true)` 触发异步重读目录，
 *   绝不让编辑表单停留在未提交态诱使用户二次点击造成重复插入。
 */
internal suspend fun <T> commitStudioEdit(
    transaction: suspend () -> T,
    publish: (T) -> Unit,
    failed: (Exception, committed: Boolean) -> Unit,
    complete: (Boolean) -> Unit,
) {
    var committed = false
    try {
        val result = transaction()
        committed = true
        publish(result)
    } catch (cancel: CancellationException) {
        throw cancel
    } catch (error: Exception) {
        failed(error, committed)
    } finally {
        complete(committed)
    }
}
