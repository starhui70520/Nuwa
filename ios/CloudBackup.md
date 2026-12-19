# iOS 备份配置与验收

默认工程保留原有 App Group，不声明尚未获授权的 iCloud 容器。设置中的自动备份会显示当前版本不可用。用户仍可从“导出历史对话”选择“保存完整备份到文件”。

## 配置已获授权的版本

1. 在 Apple Developer 为主应用的 App ID 启用 iCloud Documents，并关联团队拥有的容器。刷新主应用的签名配置，保留与分享扩展共用的 App Group。
2. 在 ios 目录执行 `xcodegen generate`。为生成工程中的 **Nuwa 主应用目标**设置 `NUWA_ICLOUD_CONTAINER_IDENTIFIER`，值为团队已授权的完整 iCloud 容器标识。
3. 将该主应用目标的 `CODE_SIGN_ENTITLEMENTS` 指向 `Nuwa/CloudBackup.entitlements`。仅对获授权的构建配置生效。分享扩展继续使用自己的 entitlements，避免在全工程命令行覆盖该设置。
4. 如果重新生成工程，重新应用以上目标配置，或在团队签名配置中持久化它们。核对签名后的应用包含 App Group、CloudDocuments、iCloud 与 ubiquity 容器授权，且主应用 Info.plist 中的 `NuwaICloudContainerIdentifier` 与签名使用的容器一致。

## 设备验收

- 使用测试设备和非敏感样本登录 iCloud，开启 iCloud 云盘。在应用内开启自动备份，验证 `Documents/deepseek_data-latest.zip` 可由另一台已同步设备打开。写入本地容器并不表示服务器已经完成同步。
- 关闭备份后再切入前台，确认不会发起新写入。测试签名缺失、未登录与容器不可访问时，检查开关与错误提示，确认失败不会被记录为成功。
- 自动备份与普通分享保持原有数据范围。需要随包保留本地文档及完整记忆元数据时，显式保存完整备份。该 ZIP 可能包含私人对话和附件，应由用户选取可信保存位置。只有元数据的旧附件不能凭空恢复原件。

可参考 [Apple 的容器定位说明](https://developer.apple.com/documentation/foundation/filemanager/url(forubiquitycontaineridentifier:)) 和 [Apple 的 iCloud 配置说明](https://developer.apple.com/documentation/xcode/configuring-icloud-services)。
