/**
 * 模块职责：统一管理控制台的鉴权门卫组件（对应 `/admin` 路由），负责管理员口令登录表单、内存态会话令牌持有、401 会话过期回退以及主动登出撤销（`keepalive: true`）。
 * 调用链与依赖：依赖 `src/adminApi.ts` 与 `AdminConsole.tsx`；由 `App.tsx` 在 `/admin` 路由下挂载。
 * 核心约束：
 *   1. 令牌绝不落盘防 XSS 持久化窃取：会话 `token` 仅保存在当前页面 React 内存态中，并在首次挂载时主动清除历史遗留的 `localStorage['nuwa_portal_admin_token']`。
 *   2. 登出异步竞态保护：通过递增 `revision.current` 世代号区分登出后的新登录周期；仅当登出请求报错时仍停留在同一世代才提示“未能确认服务器已撤销会话”。
 */
import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { AdminError, adminMessage, adminRequest } from '../adminApi';
import { AdminConsole } from './AdminConsole';

/** 管理后台门卫容器组件属性 */
interface AdminPanelProps {
  onDataChanged: () => void;
}

/** 管理后台密码认证门卫与已登录控制台切换组件 */
export function AdminPanel({ onDataChanged }: AdminPanelProps) {
  const [token, setToken] = useState('');
  const [password, setPassword] = useState('');
  const [authError, setAuthError] = useState<string | null>(null);
  const [loggingIn, setLoggingIn] = useState(false);
  const active = useRef<AbortController | null>(null);
  const revision = useRef(0);
  useEffect(() => {
    try { localStorage.removeItem('nuwa_portal_admin_token'); } catch { /* storage may be disabled */ }
    return () => {
      revision.current++;
      active.current?.abort();
    };
  }, []);

  /** 提交管理密码调用 `/api/admin/login` 换取内存态会话令牌，认证成功后立即清空密码框内存状态 */
  const handleLogin = async (event: FormEvent) => {
    event.preventDefault();
    if (active.current) return;
    const controller = new AbortController();
    active.current = controller;
    revision.current++;
    setLoggingIn(true);
    setAuthError(null);
    try {
      const json = await adminRequest<{ token: string }>('login', '', {
        method: 'POST', signal: controller.signal, field: 'token', body: { password }
      });
      if (controller.signal.aborted) return;
      if (typeof json.token !== 'string') throw new AdminError(200, '登录响应无效，请重试。');
      setToken(json.token);
      setPassword('');
    } catch (error) {
      if (!controller.signal.aborted) {
        setAuthError(error instanceof AdminError && error.status === 401 ? '管理密码错误。' : adminMessage(error));
      }
    } finally {
      if (!controller.signal.aborted) {
        active.current = null;
        setLoggingIn(false);
      }
    }
  };

  const onUnauthorized = useCallback(() => {
    revision.current++;
    setToken('');
    setAuthError('会话已过期，请重新输入管理密码。');
  }, []);

  /** 立即清空本地内存令牌退回登录界面，并通过 `keepalive` 异步通知服务端销毁对应会话摘要 */
  const handleLogout = () => {
    const logout = ++revision.current;
    setToken('');
    setAuthError(null);
    void adminRequest('logout', token, { method: 'POST', keepalive: true }).catch(() => {
      if (logout === revision.current) setAuthError('本机已退出，暂时未能确认服务器已撤销会话。');
    });
  };

  if (!token) {
    return (
      <div className="site-container py-[96px] max-[680px]:py-[56px]">
        <div className="max-w-[440px] mx-auto">
          <p className="eyebrow">UNIFIED CONSOLE</p>
          <h1 className="mt-3 text-[36px] font-medium tracking-[-1px] leading-[1.1] text-[#18181b]">
            管理员验证
          </h1>
          <p className="mt-3 text-[14px] text-[#5d6168]">
            登录后可统一管理 Nuwa 客户端安装包（MinIO 存储）以及 RankChord 官网研究文章。
          </p>

          <form
            onSubmit={handleLogin}
            className="mt-8 rounded-[18px] border border-[#e8e8e8] bg-white p-7 space-y-5"
          >
            <div>
              <label className="block text-[13px] font-medium text-[#18181b] mb-2">
                管理密码 (ADMIN_PASSWORD)
              </label>
              <input
                type="password"
                value={password}
                onChange={(e) => setPassword(e.target.value)}
                placeholder="请输入管理密码"
                required
                className="w-full h-[44px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3.5 text-[14px] text-[#18181b] outline-none transition-colors"
              />
            </div>

            {authError && <p className="text-[13px] text-[#d83a36]">{authError}</p>}

            <button type="submit" disabled={loggingIn} className="rc-pill-dark w-full">
              {loggingIn ? '验证中…' : '进入统一控制台'}
            </button>
          </form>
        </div>
      </div>
    );
  }

  return (
    <AdminConsole
      token={token} onDataChanged={onDataChanged} onUnauthorized={onUnauthorized} onLogout={handleLogout}
    />
  );
}
