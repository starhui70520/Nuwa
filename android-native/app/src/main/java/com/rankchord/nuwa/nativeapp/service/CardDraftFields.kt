package com.rankchord.nuwa.nativeapp.service

/**
 * 模块职责：角色卡编辑器异步导入/识图回填时的字段级防覆盖合并快照。
 * 调用链与依赖：由角色创建/编辑表单状态持有；消费 [ImportedCharacterDraft] 解析结果。
 * 核心约束与容错边界：文件解析或 AI 识图耗时较长，期间用户可能已手动输入部分字段；[fillUnchanged] 逐字段比对当前值 `now` 与任务发起瞬间快照 `start`，仅在用户未改动该字段且导入值非空时才自动回填，绝不覆盖用户手写内容。
 */
internal data class CardDraftFields(
    val name: String,
    val aliases: String,
    val persona: String,
    val greeting: String,
) {
    /** 仅对自异步任务启动基线 [start] 以来未被用户编辑修改过的字段填入 [result] 中的非空白解析值。 */
    fun fillUnchanged(start: CardDraftFields, result: ImportedCharacterDraft): CardDraftFields {
        fun fill(now: String, was: String, incoming: String): String =
            if (now == was && incoming.isNotBlank()) incoming else now
        return CardDraftFields(
            fill(name, start.name, result.name),
            fill(aliases, start.aliases, result.aliases.joinToString("、")),
            fill(persona, start.persona, result.persona),
            fill(greeting, start.greeting, result.openingGreeting),
        )
    }
}
