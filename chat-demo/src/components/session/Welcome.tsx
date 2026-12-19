/**
 * @file Welcome.tsx
 * @description 新建对话空白欢迎页组件（模块职责：在尚未创建或未选中任何历史会话时展示移动端顶栏、品牌 Logo 问候语以及绑定 `sessionId={null}` 草稿槽位的 `ChatInput`）。
 *
 * 调用链与组件层级：
 * - 上游调用方：应用主工作区（当 `activeId === null` 时渲染）。
 * - 下游依赖：`MobileHeader`、`ChatInput`、`useIsMobile` 与 `useTranslate`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 响应式布局：桌面端将问候语与输入框整体垂直居中呈现；移动端顶部渲染 `MobileHeader` 并将输入框沉底贴合软键盘区。
 */
import logoUrl from '../../assets/logo.png'
import { useIsMobile } from '../../app/viewport.js'
import { useTranslate } from '../../i18n/index.js'
import { ChatInput } from '../chatInput/ChatInput.js'
import { MobileHeader } from './MobileHeader.js'
import styles from './Welcome.module.css'

/** 新对话：Nuwa Logo + 问候语 + 输入框。桌面端居中；移动端输入框吸底 */
export const Welcome = () => {
  const t = useTranslate()
  const isMobile = useIsMobile()

  return (
    <div className={styles.container}>
      {isMobile ? <MobileHeader /> : null}
      <div className={styles.welcome}>
        <div className={styles.greeting}>
          <img src={logoUrl} alt="Nuwa" className={styles.welcomeLogo} />
          <span>{t('welcomeMessageChat250808')}</span>
        </div>
        <ChatInput sessionId={null} />
      </div>
    </div>
  )
}
