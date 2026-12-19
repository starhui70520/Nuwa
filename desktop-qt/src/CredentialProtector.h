/**
 * @file CredentialProtector.h
 * @brief 桌面端 API 密钥落盘保护的职责抽象与平台默认实现入口。
 *
 * 模块职责：
 * - 定义 `CredentialProtector`：把明文个人 API Key 加密为不透明令牌，并在读取时还原；失败时不得回退为明文或部分明文。
 * - 提供 `systemCredentialProtector()`：Windows 使用当前用户作用域的 DPAPI（`CryptProtectData` / `CryptUnprotectData`）；其他平台返回不可用保护器，由持久化层安全降级为拒绝写入密钥。
 *
 * 调用链与依赖：
 * - 上游：`ChatDatabase` 读写 `settings.json` 时调用；测试可继承本接口注入内存保护器验证集成逻辑。
 * - 下游：Qt Core 字符串/字节容器；Windows 平台额外依赖系统 Crypt32，不引入任何第三方依赖。
 *
 * 核心约束：
 * - `protect` 对空明文返回空令牌；`unprotect` 对伪造、损坏、跨用户或跨后端令牌返回 `false` 并清空输出。
 * - `backendId` 会写入配置文件，用于确保只有对应后端才尝试解密，不能包含用户密钥信息。
 */
#pragma once

#include <QString>

namespace Nuwa {

/** 凭据静态保护器抽象：加解密均由平台安全能力或测试替身实现。 */
class CredentialProtector {
public:
    virtual ~CredentialProtector() = default;

    /** 返回稳定的后端标识（例如 Windows DPAPI），写入配置用于校验解密后端。 */
    virtual QString backendId() const = 0;

    /** 当前平台与进程上下文是否具备安全保护能力；不可用时调用方不得明文落盘。 */
    virtual bool isAvailable() const = 0;

    /** 将非空明文保护为不含原始明文的令牌，失败返回空字符串。 */
    virtual QString protect(const QString &plain) = 0;

    /** 还原令牌；任何校验或解密失败都返回 false 且不留下部分明文。 */
    virtual bool unprotect(const QString &token, QString &plain) = 0;
};

/** 返回当前平台的系统凭据保护器（进程级单例，无状态可重入）。 */
CredentialProtector &systemCredentialProtector();

} // namespace Nuwa
