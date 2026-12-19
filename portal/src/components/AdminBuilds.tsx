/**
 * 模块职责：管理后台“应用分发管理”标签页，提供 Android / HarmonyOS 安装包上传发布（含实时百分比进度条）、iOS / HarmonyOS 应用商店外部跳转配置、历史构建上下架与设为 `Latest` 操作，以及撤回版本的安装包延迟清理重试。
 * 调用链与依赖：依赖 `src/adminApi.ts`（`adminRequest`、`sendBuild`、`takeFile`）、`useAdminActions.ts` 与 `src/utils.ts`；由 `AdminConsole.tsx` 挂载渲染。
 * 核心约束：
 *   1. 大文件上传进度与取消：安装包上传通过 `sendBuild`（XHR）承载以提供 `uploadProgress` 实时反馈，并接入 `useAdminActions` 的 `AbortSignal` 确保会话失效或登出时立即断开连接。
 *   2. 延迟清理可恢复交互：当删除版本返回 HTTP 202 `cleanupPending` 或清单中存在 `pendingWithdrawals` 时，界面显式渲染按版本 ID 幂等重试 `DELETE` 的清理入口。
 */
import { useEffect, useState, type FormEvent } from 'react';
import type { AdminReleasesResponse, HarmonyStatus, IosStatus, Platform, ReleaseItem } from '../types';
import { adminRequest, sendBuild, takeFile } from '../adminApi';
import { formatBytes, formatDate, getPlatformLabel } from '../utils';
import { useAdminActions, type AdminActions } from './useAdminActions';

/** 应用分发管理面板组件属性 */
interface BuildProps extends AdminActions {
  data: AdminReleasesResponse | null;
  loading: boolean;
}

/** 客户端安装包发布、应用商店跳转配置与归档构建列表管理组件 */
export function AdminBuilds(props: BuildProps) {
  const { token, data, loading } = props;
  const { run, busy } = useAdminActions(props);
  const uploading = busy.has('upload');
  const savingIos = busy.has('ios');
  const savingHarmony = busy.has('harmony');
  // App upload form state
  const [platform, setPlatform] = useState<Platform>('android');
  const [version, setVersion] = useState('0.1.1');
  const [versionCode, setVersionCode] = useState('10001');
  const [changelog, setChangelog] = useState('');
  const [isLatest, setIsLatest] = useState(true);
  const [file, setFile] = useState<File | null>(null);
  const [uploadProgress, setUploadProgress] = useState(0);
  const [uploadError, setUploadError] = useState<string | null>(null);

  // iOS & HarmonyOS store config state
  const [iosStatus, setIosStatus] = useState<IosStatus>('coming_soon');
  const [iosUrl, setIosUrl] = useState('');
  const [iosNote, setIosNote] = useState('');

  const [harmonyStatus, setHarmonyStatus] = useState<HarmonyStatus>('coming_soon');
  const [harmonyUrl, setHarmonyUrl] = useState('');
  const [harmonyNote, setHarmonyNote] = useState('');

  const ios = data?.ios;
  const harmony = data?.harmony;
  useEffect(() => {
    if (!ios) return;
    setIosStatus(ios.status);
    setIosUrl(ios.url || '');
    setIosNote(ios.note || '');
  }, [ios?.status, ios?.url, ios?.note]);
  useEffect(() => {
    if (!harmony) return;
    setHarmonyStatus(harmony.status);
    setHarmonyUrl(harmony.url || '');
    setHarmonyNote(harmony.note || '');
  }, [harmony?.status, harmony?.url, harmony?.note]);

  /** 校验表单并启动带进度回调的 Multipart 安装包上传与发布流程 */
  const handleUpload = (e: FormEvent) => {
    e.preventDefault();
    if (!file) {
      setUploadError('请先选择要上传的安装包文件（.apk / .hap / .app）');
      return;
    }
    setUploadProgress(0);
    setUploadError(null);

    const formData = new FormData();
    formData.append('platform', platform);
    formData.append('version', version.trim());
    formData.append('versionCode', versionCode.trim());
    formData.append('changelog', changelog.trim());
    formData.append('isLatest', String(isLatest));
    formData.append('published', 'true');
    formData.append('file', file);

    void run('upload', {
      request: (signal) => sendBuild(token, formData, signal, setUploadProgress),
      success: () => {
        setFile(null);
        setChangelog('');
        setUploadProgress(100);
        return '新版本已上传至存储并完成发布。';
      },
      error: setUploadError
    });
  };

  const handlePatchRelease = (id: string, body: Record<string, unknown>) => run('build-' + id, {
    request: (signal) => adminRequest('releases/' + encodeURIComponent(id), token, {
      method: 'PATCH', body, field: 'release', signal
    }),
    success: () => '版本信息已更新。'
  });

  /** 二次确认后撤回指定版本并请求清理底层无引用安装包文件 */
  const handleDeleteRelease = (item: ReleaseItem) => {
    const label = getPlatformLabel(item.platform) + ' v' + item.version + ' (' + item.fileName + ')';
    if (!window.confirm('确认撤回 ' + label + ' 并清理不再使用的安装包？')) return;
    void run('build-' + item.id, {
      request: (signal) => adminRequest('releases/' + encodeURIComponent(item.id), token, {
        method: 'DELETE', field: 'ok', signal
      }),
      success: () => '已删除版本 v' + item.version + '。',
      pendingCleanup: () => '版本 v' + item.version + ' 已撤回，安装包清理尚未完成。可稍后重试清理。'
    });
  };

  /** 针对已撤回但底层对象尚未物理移除的版本幂等重新触发清理 */
  const retryCleanup = (id: string) => run('build-' + id, {
    request: (signal) => adminRequest('releases/' + encodeURIComponent(id), token, {
      method: 'DELETE', field: 'ok', signal
    }),
    success: () => '安装包清理已完成。',
    pendingCleanup: () => '安装包清理尚未完成，请检查存储连接、版本引用和文件校验值。'
  });

  const saveStore = (name: 'ios' | 'harmony', status: string, url: string, note: string) =>
    run(name, {
      request: (signal) => adminRequest(name, token, {
        method: 'PUT', field: name, signal, body: { status, url: url.trim(), note: note.trim() }
      }),
      success: () => name === 'ios' ? 'iOS 商店跳转配置已更新。' : 'HarmonyOS 应用市场跳转配置已更新。'
    });
  const handleSaveIos = (event: FormEvent) => {
    event.preventDefault();
    void saveStore('ios', iosStatus, iosUrl, iosNote);
  };
  const handleSaveHarmony = (event: FormEvent) => {
    event.preventDefault();
    void saveStore('harmony', harmonyStatus, harmonyUrl, harmonyNote);
  };

  return (
    <div className="space-y-10">
      {data?.pendingWithdrawals?.map((id) => (
        <button key={id} type="button" className="rc-text-link"
          disabled={busy.has('build-' + id)} onClick={() => retryCleanup(id)}>
          重试清理已撤回的安装包（{id}）
        </button>
      ))}
      <div className="grid grid-cols-1 min-[1041px]:grid-cols-[minmax(0,1.45fr)_minmax(320px,0.85fr)] gap-[28px]">
        <form
          onSubmit={handleUpload}
          className="rounded-[18px] border border-[#e8e8e8] bg-white p-[28px] space-y-5"
        >
          <div>
            <p className="eyebrow">NEW BUILD</p>
            <h2 className="mt-2 text-[23px] font-medium text-[#18181b]">上传并发布安装包</h2>
          </div>

          <div className="grid grid-cols-1 sm:grid-cols-3 gap-4">
            <div>
              <label className="block text-[12px] text-[#686d74] mb-1.5">目标平台</label>
              <select
                value={platform}
                onChange={(e) => setPlatform(e.target.value as Platform)}
                className="w-full h-[42px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 text-[14px] text-[#18181b] outline-none"
              >
                <option value="android">Android (.apk)</option>
                <option value="harmony">HarmonyOS (.hap / .app)</option>
              </select>
            </div>

            <div>
              <label className="block text-[12px] text-[#686d74] mb-1.5">版本号</label>
              <input
                type="text"
                value={version}
                onChange={(e) => setVersion(e.target.value)}
                placeholder="0.1.2"
                required
                className="w-full h-[42px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 font-mono text-[14px] text-[#18181b] outline-none"
              />
            </div>

            <div>
              <label className="block text-[12px] text-[#686d74] mb-1.5">构建号</label>
              <input
                type="number"
                value={versionCode}
                onChange={(e) => setVersionCode(e.target.value)}
                placeholder="10002"
                required
                className="w-full h-[42px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 font-mono text-[14px] text-[#18181b] outline-none"
              />
            </div>
          </div>

          <div>
            <label className="block text-[12px] text-[#686d74] mb-1.5">更新说明 (Changelog)</label>
            <textarea
              rows={3}
              value={changelog}
              onChange={(e) => setChangelog(e.target.value)}
              placeholder="简述本次构建的核心变更与修复…"
              className="w-full rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] p-3 text-[14px] text-[#18181b] outline-none"
            />
          </div>

          <div>
            <label className="block text-[12px] text-[#686d74] mb-1.5">构建产物文件</label>
            <label className="flex flex-col items-center justify-center rounded-[12px] border border-[#e8e8e8] hover:border-[#18181b] bg-[#f6f6f6]/60 px-4 py-7 text-center transition-colors cursor-pointer">
              <span className="text-[14px] font-medium text-[#18181b]">
                {file
                  ? `${file.name} (${formatBytes(file.size)})`
                  : '点击选择安装包文件 (.apk / .hap / .app / .zip)'}
              </span>
              <span className="mt-1 text-[12px] text-[#686d74]">
                单文件上限 500 MB · 上传后自动计算 SHA-256
              </span>
              <input
                type="file"
                accept=".apk,.hap,.app,.zip"
                className="hidden"
                disabled={uploading}
                onChange={(event) => {
                  const chosen = takeFile(event.currentTarget);
                  if (chosen) {
                    setFile(chosen);
                    setUploadError(null);
                  }
                }}
              />
            </label>
          </div>

          <label className="inline-flex items-center gap-2 text-[13px] text-[#5d6168] cursor-pointer">
            <input
              type="checkbox"
              checked={isLatest}
              onChange={(e) => setIsLatest(e.target.checked)}
              className="accent-[#18181b]"
            />
            <span>将该版本标记为对应平台的最新推荐版本 (Latest)</span>
          </label>

          {uploading && (
            <div className="space-y-1.5">
              <div className="flex justify-between text-[12px] text-[#686d74]">
                <span>正在上传至存储桶…</span>
                <span className="font-mono text-[#18181b]">{uploadProgress}%</span>
              </div>
              <div className="h-[3px] w-full rounded-full bg-[#e8e8e8] overflow-hidden">
                <div
                  className="h-full bg-[#18181b] transition-all"
                  style={{ width: `${uploadProgress}%` }}
                />
              </div>
            </div>
          )}

          {uploadError && <p className="text-[13px] text-[#d83a36]">{uploadError}</p>}

          <div className="pt-1">
            <button type="submit" disabled={uploading} className="rc-pill-dark min-w-[174px]">
              {uploading ? '正在上传…' : '上传并发布'}
            </button>
          </div>
        </form>

        <div className="space-y-6">
          <form
            onSubmit={handleSaveHarmony}
            className="rounded-[18px] border border-[#e8e8e8] bg-white p-[24px] space-y-4"
          >
            <div>
              <p className="eyebrow">HARMONYOS STORE</p>
              <h2 className="mt-1.5 text-[20px] font-medium text-[#18181b]">鸿蒙应用市场跳转</h2>
            </div>

            <div>
              <label className="block text-[12px] text-[#686d74] mb-1.5">上架状态</label>
              <select
                value={harmonyStatus}
                onChange={(e) => setHarmonyStatus(e.target.value as HarmonyStatus)}
                className="w-full h-[40px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 text-[13px] text-[#18181b] outline-none"
              >
                <option value="coming_soon">准备中 / 即将上架</option>
                <option value="appgallery">已上架华为应用市场</option>
              </select>
            </div>

            <div>
              <label className="block text-[12px] text-[#686d74] mb-1.5">应用市场链接</label>
              <input
                type="url"
                value={harmonyUrl}
                onChange={(e) => setHarmonyUrl(e.target.value)}
                placeholder="https://appgallery.huawei.com/..."
                className="w-full h-[40px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 font-mono text-[12px] text-[#18181b] outline-none"
              />
            </div>

            <div>
              <label className="block text-[12px] text-[#686d74] mb-1.5">说明文案</label>
              <textarea
                rows={2}
                value={harmonyNote}
                onChange={(e) => setHarmonyNote(e.target.value)}
                className="w-full rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] p-2.5 text-[13px] text-[#18181b] outline-none"
              />
            </div>

            <button type="submit" disabled={!data || savingHarmony} className="rc-pill-outline w-full !min-h-[40px]">
              {savingHarmony ? '保存中…' : '保存鸿蒙配置'}
            </button>
          </form>

          <form
            onSubmit={handleSaveIos}
            className="rounded-[18px] border border-[#e8e8e8] bg-white p-[24px] space-y-4"
          >
            <div>
              <p className="eyebrow">IOS STORE</p>
              <h2 className="mt-1.5 text-[20px] font-medium text-[#18181b]">iOS 商店跳转</h2>
            </div>

            <div>
              <label className="block text-[12px] text-[#686d74] mb-1.5">分发状态</label>
              <select
                value={iosStatus}
                onChange={(e) => setIosStatus(e.target.value as IosStatus)}
                className="w-full h-[40px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 text-[13px] text-[#18181b] outline-none"
              >
                <option value="coming_soon">准备中 / 即将上架</option>
                <option value="testflight">TestFlight 公测跳转</option>
                <option value="appstore">App Store 正式版跳转</option>
              </select>
            </div>

            <div>
              <label className="block text-[12px] text-[#686d74] mb-1.5">跳转目标 URL</label>
              <input
                type="url"
                value={iosUrl}
                onChange={(e) => setIosUrl(e.target.value)}
                placeholder="https://apps.apple.com/..."
                className="w-full h-[40px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 font-mono text-[12px] text-[#18181b] outline-none"
              />
            </div>

            <div>
              <label className="block text-[12px] text-[#686d74] mb-1.5">说明文案</label>
              <textarea
                rows={2}
                value={iosNote}
                onChange={(e) => setIosNote(e.target.value)}
                className="w-full rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] p-2.5 text-[13px] text-[#18181b] outline-none"
              />
            </div>

            <button type="submit" disabled={!data || savingIos} className="rc-pill-outline w-full !min-h-[40px]">
              {savingIos ? '保存中…' : '保存 iOS 配置'}
            </button>
          </form>
        </div>
      </div>

      <div className="pt-4">
        <div className="mb-5">
          <p className="eyebrow">ARCHIVE</p>
          <h2 className="mt-2 text-[26px] font-medium text-[#18181b]">已归档构建列表</h2>
        </div>

        {loading ? (
          <p className="border-t border-[#e8e8e8] py-8 text-[14px] text-[#686d74]">正在加载…</p>
        ) : !data?.releases.length ? (
          <p className="border-t border-b border-[#e8e8e8] py-8 text-[14px] text-[#686d74]">
            暂无已上传的版本记录。
          </p>
        ) : (
          <div className="overflow-x-auto border-t border-b border-[#e8e8e8]">
            <table className="w-full text-left text-[13px]">
              <thead className="border-b border-[#e8e8e8] text-[#686d74]">
                <tr>
                  <th className="py-3.5 pr-4 font-medium">平台</th>
                  <th className="py-3.5 pr-4 font-medium">版本号</th>
                  <th className="py-3.5 pr-4 font-medium">文件与大小</th>
                  <th className="py-3.5 pr-4 font-medium">下载次数</th>
                  <th className="py-3.5 pr-4 font-medium">发布时间</th>
                  <th className="py-3.5 text-right font-medium">操作</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-[#e8e8e8]">
                {data.releases.map((item) => (
                  <tr key={item.id}>
                    <td className="py-4 pr-4 font-medium text-[#18181b]">
                      {getPlatformLabel(item.platform)}
                    </td>
                    <td className="py-4 pr-4 font-mono text-[#18181b]">
                      <span>
                        v{item.version} ({item.versionCode})
                      </span>
                      {item.isLatest && <span className="ml-2 rc-tag-dark">Latest</span>}
                      {!item.published && <span className="ml-2 rc-tag">已下架</span>}
                    </td>
                    <td className="py-4 pr-4 font-mono text-[#5d6168]">
                      {item.fileName} · {formatBytes(item.fileSize)}
                    </td>
                    <td className="py-4 pr-4 font-mono text-[#18181b]">{item.downloads}</td>
                    <td className="py-4 pr-4 font-mono text-[#686d74]">
                      {formatDate(item.createdAt)}
                    </td>
                    <td className="py-4 text-right">
                      <div className="inline-flex items-center gap-3 text-[13px]">
                        {item.published && !item.isLatest && (
                          <button
                            type="button"
                            disabled={busy.has('build-' + item.id)}
                            onClick={() => handlePatchRelease(item.id, { isLatest: true })}
                            className="text-[#18181b] hover:opacity-55 cursor-pointer"
                          >
                            设为最新
                          </button>
                        )}
                        <button
                          type="button"
                          disabled={busy.has('build-' + item.id)}
                          onClick={() =>
                            handlePatchRelease(item.id, { published: !item.published })
                          }
                          className="text-[#5d6168] hover:text-[#18181b] cursor-pointer"
                        >
                          {item.published ? '下架' : '上架'}
                        </button>
                        <button
                          type="button"
                          disabled={busy.has('build-' + item.id)}
                          onClick={() => handleDeleteRelease(item)}
                          className="text-[#d83a36] hover:opacity-65 cursor-pointer"
                        >
                          删除
                        </button>
                      </div>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>
    </div>
  );
}
