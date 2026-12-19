package com.rankchord.nuwa.nativeapp.data

import android.app.Service
import android.content.Intent
import android.os.Binder
import android.os.IBinder
import android.os.Parcel
import android.os.Process
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.service.HistoryImportSource
import java.io.File
import java.util.UUID

/**
 * `scaleLab` 调试变体专用的跨进程强杀崩溃注入服务（配合 `ProcessRecoveryDeviceTest` 使用）。
 *
 * - **模块职责**：运行在独立子进程中接收主测试进程的 `FIRST_CALL_TRANSACTION` 单向 Binder 指令，在执行 131 条会话批量导入与 FTS 索引写入的三个精确持久化边界处刷盘写入进程号标记文件并立即调用 `Process.killProcess(Process.myPid())` 自杀，使子进程不经过栈展开、`SQLiteDatabase.close()` 或 `finally` 块直接终结，从而逼真模拟操作系统 OOM Killer 或断电强杀。
 * - **调用链与依赖**：仅编译进 `src/scaleLab/debug` 源集；上游由 `ProcessRecoveryDeviceTest.interrupt` 绑定并调用，下游操作子进程视角下的 [ChatDatabase]、[HistoryImportWriter] 与 [SearchIndexDatabase]。
 * - **核心约束**：
 *   1. 严格校验宿主包名为 `com.rankchord.nuwa.scalelab`、调用方 UID 与本进程相同且 PID 不同（确保真正在独立进程内自杀，绝不误杀测试运行器主进程）。
 *   2. 任何非预期异常必须写入 `-1:<pid>:<ExceptionName>` 标记后再自杀，防止主进程把代码异常误判为目标检查点强杀。
 */
class ImportRecoveryProcess : Service() {
    /** 返回一次性单向事务 Binder：解析随机数据库令牌与目标自杀阶段（1=主库提交前, 2=主库提交后, 3=FTS 落盘后确认前）并执行对应写入与强杀。 */
    override fun onBind(intent: Intent): IBinder = object : Binder() {
        override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
            if (code != FIRST_CALL_TRANSACTION) return super.onTransact(code, data, reply, flags)
            check(packageName == "com.rankchord.nuwa.scalelab")
            check(getCallingUid() == Process.myUid() && getCallingPid() != Process.myPid())
            val token = UUID.fromString(data.readString()).toString()
            val checkpoint = data.readInt()
            require(checkpoint in 1..3)
            val name = "process-recovery-$token"
            val marker = File(cacheDir, name)
            check(!marker.exists() && getDatabasePath("$name.db").isFile)
            fun interruptAt(stage: Int) {
                if (checkpoint != stage) return
                marker.outputStream().use {
                    it.write("$stage:${Process.myPid()}".toByteArray())
                    it.fd.sync()
                }
                Process.killProcess(Process.myPid())
                error("Writer unexpectedly survived a forced exit")
            }

            try {
                val records = (1..131).map { id ->
                    val key = "doc-$id"
                    val text = if (id == 131) "target phoenix" else "ordinary"
                    ChatSession(id = key, title = key, rootMessageId = "q-$id", createdAt = 1, updatedAt = 2,
                        messages = listOf(ChatMessage(id = "q-$id", role = "user", content = text, createdAt = 1)))
                }
                ChatDatabase(applicationContext, "$name.db").use { store ->
                    HistoryImportWriter(store).write(HistoryImportSource.of(records), null, emptySet(), {}) {
                        check(it.outcome.addedCount == 131 && store.catalog.count() == 132)
                        interruptAt(1)
                    }
                    interruptAt(2)
                    SearchIndexDatabase(applicationContext, "$name-index.db").use { index ->
                        index.indexSessionsIncremental(records, index.writeGeneration)
                        check(store.searchJournal.hasPending())
                        interruptAt(3)
                    }
                }
            } catch (error: Exception) {
                // Do not let the runner mistake an unexpected exception for the requested checkpoint.
                marker.writeText("-1:${Process.myPid()}:${error.javaClass.simpleName}")
                Process.killProcess(Process.myPid())
            }
            return true
        }
    }
}
