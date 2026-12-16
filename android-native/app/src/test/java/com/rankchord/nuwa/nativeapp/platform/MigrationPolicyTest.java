package com.rankchord.nuwa.nativeapp.platform;

import static org.junit.Assert.*;

import org.junit.Test;

public class MigrationPolicyTest {
    @Test public void authorizedChatDocumentAndKnownServiceOriginsHaveSeparateRoles() {
        String page = MigrationPolicy.HOME;
        String download = "https://files.deepseek.com/export.zip";
        String blob = "blob:" + page + "example";
        assertTrue(MigrationPolicy.chatPage("https://chat.deepseek.com:443/account"));
        assertTrue(MigrationPolicy.serviceUrl(download));
        assertFalse(MigrationPolicy.chatPage(download));
        assertTrue(MigrationPolicy.permitsDownload(page, true, download, -1));
        assertTrue(MigrationPolicy.permitsDownload(page, true, blob, 100));
        assertFalse(MigrationPolicy.permitsDownload(page, false, download, 100));
        assertFalse(MigrationPolicy.permitsDownload(download, true, blob, 100));
        for (String other : new String[] {null, "", "https://example.test/", "http://chat.deepseek.com/",
                "https://chat.deepseek.com:8443/", "about:blank"}) {
            assertFalse(MigrationPolicy.serviceUrl(other));
            assertFalse(MigrationPolicy.permitsDownload(other, true, download, 100));
            assertFalse(MigrationPolicy.permitsDownload(page, true, other, 100));
        }
        assertFalse(MigrationPolicy.permitsBlob("blob:https://example.test/export"));
    }

    @Test public void sizeAndSpaceBoundariesUseLongArithmeticAndExactOffsets() {
        long limit = MigrationPolicy.MAX_BYTES;
        long reserve = MigrationPolicy.RESERVED_BYTES;
        assertEquals(8L << 30, limit);
        assertEquals(128L << 20, reserve);
        assertEquals(0, MigrationPolicy.budget(reserve));
        assertEquals(1, MigrationPolicy.budget(reserve + 1));
        assertEquals(limit, MigrationPolicy.budget(Long.MAX_VALUE));
        assertTrue(MigrationPolicy.validSize(limit));
        assertFalse(MigrationPolicy.validSize(limit + 1));
        assertFalse(MigrationPolicy.validSize(21));
        assertTrue(MigrationPolicy.acceptsChunk(limit - 3, limit, limit, 4));
        assertTrue(MigrationPolicy.acceptsChunk(0, MigrationPolicy.CHUNK_BYTES, limit,
            MigrationPolicy.MAX_ENCODED_CHARS));
        assertFalse(MigrationPolicy.acceptsChunk(0, MigrationPolicy.CHUNK_BYTES + 1, limit,
            MigrationPolicy.MAX_ENCODED_CHARS));
        assertFalse(MigrationPolicy.acceptsChunk(4, 4, limit, 0));
        assertFalse(MigrationPolicy.acceptsChunk(4, 7, limit, 12));
        assertFalse(MigrationPolicy.acceptsChunk(1, Long.MAX_VALUE, limit, 4));
    }
}
