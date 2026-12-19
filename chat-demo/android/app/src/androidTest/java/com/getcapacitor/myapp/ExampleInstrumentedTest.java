package com.getcapacitor.myapp;

import static org.junit.Assert.*;

import android.content.Context;
import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.platform.app.InstrumentationRegistry;
import org.junit.Test;
import org.junit.runner.RunWith;

/**
 * 模块职责：Android 设备端 Instrumentation 测试模板，用于校验测试目标的应用上下文（TargetContext）可用性。
 * 调用链与依赖：由 AndroidJUnit4 运行器在真机或模拟器上拉起，依赖 AndroidX Test InstrumentationRegistry。
 * 核心约束：仅执行沙盒上下文校验，不得在测试中发起真实外部网络请求；注意模板默认包名需与实际 applicationId 对齐。
 */
@RunWith(AndroidJUnit4.class)
public class ExampleInstrumentedTest {

    /**
     * 校验被测应用的 Context 包名是否符合预期。
     *
     * @throws Exception 当获取目标上下文失败时抛出异常
     */
    @Test
    public void useAppContext() throws Exception {
        // Context of the app under test.
        Context appContext = InstrumentationRegistry.getInstrumentation().getTargetContext();

        assertEquals("com.rankchord.nuwa", appContext.getPackageName());
    }
}
