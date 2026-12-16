package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import org.junit.Assert.*
import org.junit.Test

class MemoryAccessTest {
    private val self = AppSettings(authMode = AuthMode.API_KEY, apiKey = "local-test",
        apiBaseUrl = "http://localhost:11434/v1", apiModel = "sample")

    @Test fun noImplicitThirdPartyOrChargePermission() {
        val other = self.copy(authMode = AuthMode.DEEPSEEK_ACCOUNT, dshToken = "self-test")
        for (s in listOf(self, other, self.copy(authMode = AuthMode.RANKAI_FREE))) {
            assertFalse(MemoryAccess.allowsSummary(s.copy(autoCompactEnabled = true)))
            assertFalse(MemoryAccess.allowsExtraction(s))
        }
        val managed = self.copy(authMode = AuthMode.RANKAI_FREE, rcAccessToken = "test", rcUser = RankChordAccountUser("a"))
        assertTrue(MemoryAccess.allowsSummary(managed))
        assertFalse(MemoryAccess.allowsExtraction(managed))
        val granted = MemoryAccess.setExtraction(managed, true)
        assertFalse(MemoryAccess.allowsExtraction(granted.copy(rcUser = RankChordAccountUser("b"))))
        assertTrue(MemoryAccess.allowsExtraction(granted.copy(rcAccessToken = "new")))
    }

    @Test fun scopedGrantsAreIndependentRevocableAndNeverFollowAnEditedChannel() {
        val agreed = MemoryAccess.setSummary(self, true)
        assertTrue(MemoryAccess.allowsSummary(agreed))
        assertFalse(MemoryAccess.allowsExtraction(agreed))
        assertFalse(MemoryAccess.allowsSummary(MemoryAccess.setSummary(agreed, false)))
        assertFalse(MemoryAccess.allowsSummary(agreed.copy(apiBaseUrl = "https://other.test")))
        assertFalse(MemoryAccess.allowsSummary(agreed.copy(apiModel = "other")))
        assertFalse(MemoryAccess.allowsSummary(agreed.copy(apiKey = "other")))
        assertFalse(agreed.sponsoredSummaryScope.contains(self.apiKey))
    }

    @Test fun noStaleDoubleOrWrongConversationApprovals() {
        val approval = MemoryApproval()
        var calls = 0
        fun request(): MemoryApproval.Request {
            approval.request(MemoryApproval.Operation.SUMMARY, "a", self) { calls++ }
            return approval.pending.value!!
        }
        approval.respond(request(), true, "b", self)
        approval.respond(request(), true, "a", self.copy(apiModel = "other"))
        approval.respond(request(), false, "a", self)
        val stale = request()
        approval.reset()
        val valid = request()
        approval.respond(stale, true, "a", self)
        assertEquals(0, calls)
        repeat(2) { approval.respond(valid, true, "a", self) }
        assertEquals(1, calls)
        assertNull(approval.pending.value)
    }

    @Test fun releasingPinAfterNavigationOrDeleteCannotEraseAnotherOwner() {
        val sessions = BackgroundSessions()
        val a = ChatSession(id = "a")
        val summary = sessions.pin(a)
        val extraction = sessions.pin(a)
        sessions.update(a.copy(title = "saved"))
        summary()
        summary()
        assertEquals("saved", sessions["a"]?.title)
        sessions.forget("a")
        assertNull(sessions["a"])
        val replacement = sessions.pin(a.copy(title = "new"))
        extraction()
        assertEquals("new", sessions["a"]?.title)
        replacement()
        assertNull(sessions["a"])
    }
}
