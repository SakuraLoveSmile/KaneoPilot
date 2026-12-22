package com.sakurasep.kaneopilot

import org.json.JSONObject

/**
 * 「手动开发」分组（契约「手动开发」，protocol §5.35.5）：`attention-list.manual` 的只读内容。
 * 标签、句子和顺序由核心给；这里只分出折叠，并挑徽标颜色。
 */
class ManualTrack(items: List<JSONObject>, val recentTrials: Int) {
    val trials = items.filter { it.text("kind") == "trial" }
    val leftovers = items.filter { it.text("kind") == "leftover" }
    /** 等你处理：计划下一项、做完的计划、设计包。 */
    val todo = items.filter { it.text("kind") != "trial" && it.text("kind") != "leftover" }
}

/** 没配置、没有事项，或旧核心没有这一段时为 null，整组不显示。 */
internal fun manualTrack(inbox: JSONObject): ManualTrack? {
    val manual = inbox.optJSONObject("manual") ?: return null
    val items = manual.rows("items").ifEmpty { return null }
    return ManualTrack(items, manual.optJSONObject("counts")?.intOrNull("trials_recent") ?: 0)
}

/** 等你判断的用警示色，有提示词可派的用进行色，折叠里的旧账用中性色。 */
internal fun manualStatusStyle(item: JSONObject): StatusStyle {
    val label = item.text("label")
    return when {
        item.text("kind") == "trial" -> StatusStyle(label, StatusIcon.Review, StatusTone.Neutral)
        item.text("kind") == "leftover" -> StatusStyle(label, StatusIcon.Idle, StatusTone.Neutral)
        item.text("prompt").isBlank() -> StatusStyle(label, StatusIcon.Alert, StatusTone.Warning)
        else -> StatusStyle(label, StatusIcon.Queued, StatusTone.Info)
    }
}

/** 第一行徽标之后：项目 · 等待天数 · 指定模型。 */
internal fun manualMeta(item: JSONObject): String = listOfNotNull(
    item.text("project_name").ifBlank { null },
    item.intOrNull("days")?.let { if (it > 0) "等待 $it 天" else "今天" },
    item.text("model").ifBlank { null }?.let { "指定模型 $it" },
).joinToString(" · ")

/** 第三行：下一步整句。待体验没有下一步，写质量通道与计划档；记录里没写就是「未分流」，不推断。 */
internal fun manualDetail(item: JSONObject): String = item.text("next").ifBlank {
    if (item.text("kind") != "trial") "" else listOfNotNull(
        when (item.text("lane")) { "strict" -> "严格质量"; "lean" -> "最小修复"; else -> null },
        when (item.text("plan_tier")) { "full" -> "完整档"; "light" -> "轻量档"; else -> null },
    ).joinToString(" · ").ifBlank { "未分流" }
}
