package com.getcapacitor.myapp;

import static org.junit.Assert.*;

import org.junit.Test;

/**
 * 模块职责：Android 本地 JVM 单元测试模板，用于在宿主机开发环境中验证基础 JUnit4 测试管线可执行。
 * 调用链与依赖：由 Gradle test 任务在宿主机 JVM 上直接运行，仅依赖 org.junit 断言库，不依赖 Android 框架。
 * 核心约束：运行于纯 JVM 环境，不可直接调用未 Mock 的 Android SDK 类。
 */
public class ExampleUnitTest {

    /**
     * 基础算术冒烟断言，验证本地 JUnit 运行器正常工作。
     *
     * @throws Exception 断言或运行异常时抛出
     */
    @Test
    public void addition_isCorrect() throws Exception {
        assertEquals(4, 2 + 2);
    }
}
