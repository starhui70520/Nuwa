/**
 * @file CredentialProtector.cpp
 * @brief 桌面端凭据保护器的平台实现：Windows DPAPI 当前用户加密与其他平台的安全不可用降级。
 *
 * 模块职责：
 * - Windows：使用 `CryptProtectData` 以当前用户作用域加密 UTF-8 密钥，附加应用固定熵值并禁止 UI 提示；令牌格式为 `dpapi:` 加 Base64 密文。
 * - 非 Windows：`isAvailable()` 返回 `false`，`protect` / `unprotect` 全部安全失败，由 `ChatDatabase` 拒绝将密钥以明文写入磁盘。
 *
 * 调用链与依赖：
 * - 上游：`systemCredentialProtector()` 由 `ChatDatabase` 设置读写路径调用。
 * - 下游：Qt Core (`QByteArray`, `QString`)；Windows 下链接系统 `crypt32`。
 *
 * 核心约束：
 * - 绝不把原始明文拼入令牌；局部明文/解密缓冲区在离开作用域前用 `SecureZeroMemory` 清零；
 *   解密失败立即清空输出；不跨用户共享密钥（未使用 `CRYPTPROTECT_LOCAL_MACHINE`）。
 */
#include "CredentialProtector.h"

#include <QByteArray>
#include <QStringConverter>

#ifdef Q_OS_WIN
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <wincrypt.h>
#endif

namespace Nuwa {
namespace {

// DPAPI 的附加熵仅用于应用域隔离，不是密钥本身；真正的用户隔离由 Windows 当前用户 DPAPI 主密钥完成。
const char kCredentialEntropy[] = "NuwaPC.CredentialProtector.v1";

/** 擦除临时明文/解密字节缓冲区，避免其随堆复用滞留于进程内存。 */
inline void wipeBytes(QByteArray &bytes) {
    if (bytes.isEmpty()) return;
#ifdef Q_OS_WIN
    SecureZeroMemory(bytes.data(), static_cast<SIZE_T>(bytes.size()));
#else
    volatile char *data = bytes.data();
    for (qsizetype i = 0; i < bytes.size(); ++i) data[i] = 0;
#endif
}

#ifdef Q_OS_WIN
/** Windows 当前用户作用域的 DPAPI 保护器实现。 */
class WindowsDpapiCredentialProtector final : public CredentialProtector {
public:
    QString backendId() const override {
        return QStringLiteral("windows-dpapi-v1");
    }

    bool isAvailable() const override {
        return true;
    }

    QString protect(const QString &plain) override {
        if (plain.isEmpty()) return {};
        QByteArray bytes = plain.toUtf8();
        if (bytes.isEmpty()) {
            wipeBytes(bytes);
            return {};
        }
        DATA_BLOB input{};
        input.cbData = static_cast<DWORD>(bytes.size());
        input.pbData = reinterpret_cast<BYTE *>(bytes.data());
        DATA_BLOB entropy{};
        entropy.cbData = static_cast<DWORD>(sizeof(kCredentialEntropy) - 1);
        entropy.pbData = reinterpret_cast<BYTE *>(const_cast<char *>(kCredentialEntropy));
        DATA_BLOB output{};
        if (!CryptProtectData(&input, L"Nuwa PC API credential", &entropy, nullptr, nullptr,
                              CRYPTPROTECT_UI_FORBIDDEN, &output)) {
            wipeBytes(bytes);
            return {};
        }
        const QByteArray cipher(reinterpret_cast<const char *>(output.pbData), static_cast<int>(output.cbData));
        if (output.pbData) {
            SecureZeroMemory(output.pbData, output.cbData);
            LocalFree(output.pbData);
        }
        wipeBytes(bytes);
        if (cipher.isEmpty()) return {};
        return QStringLiteral("dpapi:") + QString::fromLatin1(cipher.toBase64());
    }

    bool unprotect(const QString &token, QString &plain) override {
        plain.clear();
        const QString prefix = QStringLiteral("dpapi:");
        if (!token.startsWith(prefix)) return false;
        const QByteArray cipher = QByteArray::fromBase64(
            token.mid(prefix.size()).toLatin1(), QByteArray::AbortOnBase64DecodingErrors);
        if (cipher.isEmpty()) return false;
        DATA_BLOB input{};
        input.cbData = static_cast<DWORD>(cipher.size());
        input.pbData = reinterpret_cast<BYTE *>(const_cast<char *>(cipher.constData()));
        DATA_BLOB entropy{};
        entropy.cbData = static_cast<DWORD>(sizeof(kCredentialEntropy) - 1);
        entropy.pbData = reinterpret_cast<BYTE *>(const_cast<char *>(kCredentialEntropy));
        DATA_BLOB output{};
        if (!CryptUnprotectData(&input, nullptr, &entropy, nullptr, nullptr,
                                CRYPTPROTECT_UI_FORBIDDEN, &output)) {
            return false;
        }
        QByteArray bytes(reinterpret_cast<const char *>(output.pbData), static_cast<int>(output.cbData));
        if (output.pbData) {
            SecureZeroMemory(output.pbData, output.cbData);
            LocalFree(output.pbData);
        }
        if (bytes.isEmpty()) return false;
        // Strict UTF-8 decode rejects corrupted plaintext without keeping a second Unicode copy around on failure.
        QStringDecoder decoder(QStringDecoder::Utf8);
        QString decoded = decoder.decode(bytes);
        const bool valid = !decoder.hasError() && !decoded.isEmpty();
        wipeBytes(bytes);
        if (!valid) {
            decoded.clear();
            return false;
        }
        plain = std::move(decoded);
        return true;
    }
};
#else
/** 缺少系统凭据保护能力时的安全降级实现：明确不可用并拒绝一切加解密。 */
class UnavailableCredentialProtector final : public CredentialProtector {
public:
    QString backendId() const override {
        return QStringLiteral("unavailable");
    }

    bool isAvailable() const override {
        return false;
    }

    QString protect(const QString &) override {
        return {};
    }

    bool unprotect(const QString &, QString &plain) override {
        plain.clear();
        return false;
    }
};
#endif

} // namespace

CredentialProtector &systemCredentialProtector() {
#ifdef Q_OS_WIN
    static WindowsDpapiCredentialProtector protector;
#else
    static UnavailableCredentialProtector protector;
#endif
    return protector;
}

} // namespace Nuwa
