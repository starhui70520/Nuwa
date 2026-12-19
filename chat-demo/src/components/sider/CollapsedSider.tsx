/**
 * @file CollapsedSider.tsx
 * @description 桌面端侧边栏收起态左上角快捷悬浮按钮组（模块职责：当左侧边栏折叠隐藏时，在工作区左上角提供「展开侧边栏」与「新建对话」两个高频操作入口）。
 *
 * 调用链与组件层级：
 * - 上游调用方：应用主布局（桌面端且 `siderCollapsed === true` 时挂载）。
 * - 下游依赖：`setSiderCollapsed`（`services/settings.js`）、`newChat`（`services/chat/store.js`）、`IconButton` 与 `icons`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 两个按钮均通过 `IconButton` 的 `tooltip` 属性自动生成悬停提示与无障碍 `aria-label`。
 */
import { IconPanelLeftOutline16, NewChatIcon } from '../base/icons.js'
import { useTranslate } from '../../i18n/index.js'
import { setSiderCollapsed } from '../../services/settings.js'
import { newChat } from '../../services/chat/store.js'
import { IconButton } from '../base/IconButton.js'
import styles from './Sider.module.css'

/** 收起后左上角的按钮组 */
export const CollapsedSider = () => {
  const t = useTranslate()
  return (
    <div className={styles.collapsed}>
      <div className={styles.collapsedGroup}>
        <IconButton
          size="m"
          tone="primary"
          icon={<IconPanelLeftOutline16 />}
          tooltip={t('expandSiderbarButton')}
          onClick={() => setSiderCollapsed(false)}
        />
        <IconButton
          size="m"
          tone="primary"
          icon={<NewChatIcon />}
          tooltip={t('newChat')}
          onClick={() => {
            newChat()
          }}
        />
      </div>
    </div>
  )
}
