/**
 * 模块职责：查询并拉起 Nuwa 应用隐私政策页面，优先读取 AppGallery 托管的官方隐私声明链接，侧载或元数据缺失时回退至内置华为云托管协议地址。
 * 调用链与依赖：上游由引导页（`NativeOnboarding`）与设置关于页隐私政策入口调用；下游依赖 `@kit.AppGalleryKit`（`privacyManager`）、`@kit.ArkTS`（`url`）及 `UIAbilityContext.openLink`。
 * 核心约束：
 * 1. 从 `privacyManager` 动态读取到的托管 URL 必须成功解析且协议严格为 `'https:'` 才允许覆盖内置默认地址。
 * 2. 侧载调试包可能缺少 AppGallery 隐私管理元数据，异常必须静默捕获并回退至 `HOSTED_PRIVACY_POLICY_URL`，通过 `appLinkingOnly: false` 唤起系统浏览器。
 */
import { common } from '@kit.AbilityKit';
import { privacyManager } from '@kit.AppGalleryKit';
import { url } from '@kit.ArkTS';

const HOSTED_PRIVACY_POLICY_URL =
  'https://agreement-drcn.hispace.dbankcloud.cn/index.html?lang=zh&agreementId=2086009982511225600';

/** 解析当前安装包生效的 HTTPS 隐私政策链接并通过系统浏览器打开。 */
export async function openNuwaPrivacyPolicy(context: common.UIAbilityContext): Promise<void> {
  let policyUrl = HOSTED_PRIVACY_POLICY_URL;
  try {
    const policy = privacyManager.getAppPrivacyMgmtInfo().privacyInfo.find(
      (link) => link.type === privacyManager.AppPrivacyLinkType.PRIVACY_STATEMENT_LINK
    );
    if (policy?.url) {
      const managedUrl = url.URL.parseURL(policy.url);
      if (managedUrl.protocol === 'https:') {
        policyUrl = managedUrl.href;
      }
    }
  } catch {
    // Sideloaded builds can lack AppGallery privacy metadata.
  }
  await context.openLink(policyUrl, { appLinkingOnly: false });
}
