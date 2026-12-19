package com.rankchord.nuwa.nativeapp.platform;

import java.lang.reflect.Proxy;
import java.util.ArrayList;
import java.util.List;
import org.junit.Test;
import static org.junit.Assert.*;

/**
 * 应用内浏览器链接预热队列与小米 MiCT 反射回调代理单元测试。
 *
 * - 模块职责：验证 `BrowserWarmup` 的待确认 URL 队列管理、滑动窗口容量上限，以及动态代理回调
 *   `BrowserWarmup.authCallback` 对 `Object` 基础方法与认证结果回调的状态映射。
 * - 调用链与依赖：被 `InAppBrowserHelper` 调用以缓存待预热的搜索来源链接，并与 AndroidX Custom Tabs
 *   或小米 MiCT SDK 生命周期解耦。
 * - 核心约束：
 *   1. 未连接或浏览器拒绝接纳的 URL 必须保留在 `batch()` 中直至显式 `accepted(url)`；断开连接（`disconnected()`）后允许重新入队预热。
 *   2. 等待浏览器就绪期间仅保留最近 4 条 URL（超出时淘汰最早入队项），避免积压过期预热提示。
 *   3. 反射 `Proxy` 上的 `equals`、`hashCode`、`toString` 调用严禁误触发认证状态变更回调。
 */
public class BrowserWarmupTest {
    /** 模拟第三方浏览器 CustomTabs SDK 认证回调签名的测试接口。 */
    interface Listener {
        void onResult(int status);
        boolean onReady(boolean ready);
        void onSuccess();
        void onError();
    }

    /**
     * 验证未确认的 URL 在重复入队与断连时保持挂起，确认接纳后清空队列且在同连接期内去重，断连后可再次入队。
     */
    @Test public void unconnectedOrRefusedHintsRemainPendingUntilConfirmed() {
        BrowserWarmup state = new BrowserWarmup();
        String first = "https://example.org/one";
        assertTrue(state.enqueue(first));
        assertFalse(state.enqueue(first));
        assertEquals(first, state.batch().get(0));
        state.disconnected();
        assertEquals(first, state.batch().get(0));
        state.accepted(first);
        assertTrue(state.batch().isEmpty());
        assertFalse(state.enqueue(first));
        state.disconnected();
        assertTrue(state.enqueue(first));
    }

    /**
     * 验证浏览器未就绪时最多仅保留最近 4 个待预热 URL，较早入队的 URL 按 FIFO 顺序淘汰。
     */
    @Test public void retainsOnlyOneShortBatchWhileWaitingForTheBrowser() {
        BrowserWarmup state = new BrowserWarmup();
        for (int i = 0; i < 6; i++) state.enqueue("https://example.org/" + i);
        assertEquals(4, state.batch().size());
        assertEquals("https://example.org/2", state.batch().get(0));
    }

    /**
     * 验证反射 `InvocationHandler` 正确处理 `equals`/`hashCode`/`toString` 而不产生状态副作用，
     * 并准确将 `onResult(0)`、`onReady(true)`、`onSuccess()`/`onError()` 映射为布尔就绪事件。
     */
    @Test public void objectMethodsNeverChangeAuthenticationState() {
        List<Boolean> updates = new ArrayList<>();
        Listener listener = (Listener) Proxy.newProxyInstance(
            Listener.class.getClassLoader(), new Class<?>[] {Listener.class}, BrowserWarmup.authCallback(updates::add));
        assertTrue(listener.equals(listener));
        assertFalse(listener.equals(null));
        assertEquals(System.identityHashCode(listener), listener.hashCode());
        assertNotNull(listener.toString());
        assertTrue(updates.isEmpty());
        listener.onResult(0);
        listener.onResult(1);
        assertFalse(listener.onReady(true));
        listener.onError();
        listener.onSuccess();
        assertEquals(java.util.Arrays.asList(true, false, true, false, true), updates);
    }
}
