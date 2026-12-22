package com.sakurasep.kaneopilot

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** `attention-list.manual` as the phone receives it: read-only rows, with nothing decided here. */
class ManualTrackTest {
    private fun row(kind: String, vararg fields: Pair<String, Any?>) =
        json("manual_id" to "man_$kind", "kind" to kind, "label" to "标签", "project_name" to "Harbor", *fields)

    private fun inbox(vararg rows: JSONObject) = json("items" to JSONArray(),
        "manual" to json("items" to JSONArray(rows.toList()), "counts" to json("trials_recent" to 1)))

    @Test fun groupIsAbsentWithoutItemsOrFromAnOlderCore() {
        assertNull(manualTrack(JSONObject("""{"items":[]}""")))
        assertNull(manualTrack(JSONObject("""{"items":[],"manual":null}""")))
        assertNull(manualTrack(inbox()))
    }

    @Test fun rowsKeepTheCoreOrderAndOldWorkIsFolded() {
        val track = manualTrack(inbox(row("planned"), row("plan_done"), row("package"), row("trial"), row("leftover")))!!
        assertEquals(listOf("planned", "plan_done", "package"), track.todo.map { it.text("kind") })
        assertEquals(listOf("trial"), track.trials.map { it.text("kind") })
        assertEquals(listOf("leftover"), track.leftovers.map { it.text("kind") })
        assertEquals(1, track.recentTrials)
    }

    @Test fun textComesFromTheCoreAndMissingTriageIsNotGuessed() {
        assertEquals("Harbor · 等待 3 天 · 指定模型 sonnet", manualMeta(row("package", "days" to 3, "model" to "sonnet")))
        assertEquals("Harbor · 今天", manualMeta(row("package", "days" to 0)))
        assertEquals("Harbor", manualMeta(row("leftover", "days" to null, "model" to null)))
        assertEquals("看画板，定稿或写修改意见", manualDetail(row("package", "next" to "看画板，定稿或写修改意见")))
        assertEquals("严格质量 · 完整档", manualDetail(row("trial", "next" to null, "lane" to "strict", "plan_tier" to "full")))
        assertEquals("未分流", manualDetail(row("trial", "next" to null, "lane" to null, "plan_tier" to null)))
        assertEquals("", manualDetail(row("plan_done", "next" to null)))
    }

    @Test fun badgeSeparatesYourDecisionsFromWorkToHandOut() {
        assertEquals(StatusTone.Warning, manualStatusStyle(row("package", "prompt" to null)).tone)
        assertEquals(StatusTone.Info, manualStatusStyle(row("planned", "prompt" to "开工")).tone)
        assertEquals(StatusTone.Neutral, manualStatusStyle(row("trial")).tone)
        assertEquals(StatusStyle("标签", StatusIcon.Idle, StatusTone.Neutral), manualStatusStyle(row("leftover")))
    }
}
