/**
 * @file BranchSwitcher.tsx
 * @description 对话树同级分支版本翻页器组件（模块职责：当用户编辑提问或重新生成回答产生多个兄弟分支时，展示 `当前序号 / 总版本数` 并支持前后切换激活分支）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`UserMessage.tsx` 与 `AssistantMessage.tsx` 底部操作区。
 * - 下游依赖：`IconButton`、`IconChevronRightOutline14`、`useTranslate` 及 `services/chat/branches.js` 类型定义。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 单版本（`ids.length <= 1`）时返回 `null` 不占布局空间。
 * - 视口锚定保护：点击切换前读取当前切换器 DOM 的 `getBoundingClientRect().top` 连同目标 `messageId` 回传 `MessageList`，同时挂载 `data-message-version` 属性供切换后精确补偿滚动高度，防止不同分支内容长短悬殊导致按钮跳出视口。
 */
import { useTranslate } from '../../i18n/index.js'
import { useRef, useState } from 'react'
import type { MessageVersions } from '../../services/chat/branches.js'
import { Button } from '../base/Button.js'
import { IconChevronRightOutline14, IconTrashOutline16 } from '../base/icons.js'
import { IconButton } from '../base/IconButton.js'
import { Menu, type MenuOption } from '../base/Menu.js'
import { Modal } from '../base/Modal.js'
import styles from './BranchSwitcher.module.css'

export type { MessageVersions } from '../../services/chat/branches.js'
/** 切换消息分支回调签名（携带切换前控件在视口中的纵向坐标 `anchorTop` 以供滚动锚定恢复） */
export type SelectMessageVersion = (messageId: string, anchorTop: number) => void

/** 消息多版本左右翻页与冗余分支清理组件 */
export const BranchSwitcher = ({
  versions,
  disabled,
  onSelect,
  onDeleteCurrent,
  onPruneOthers,
}: {
  versions: MessageVersions
  disabled: boolean
  onSelect: SelectMessageVersion
  onDeleteCurrent?: (messageId: string) => void
  onPruneOthers?: (messageId: string) => void
}) => {
  const t = useTranslate()
  const anchorRef = useRef<HTMLDivElement>(null)
  const [confirmMode, setConfirmMode] = useState<'current' | 'others' | null>(null)
  const { ids, index } = versions
  const currentId = ids[index]
  const otherCount = Math.max(1, ids.length - 1)
  const select = (messageId: string) => {
    if (anchorRef.current) {
      onSelect(messageId, anchorRef.current.getBoundingClientRect().top)
    }
  }
  if (ids.length <= 1) {
    return null
  }
  const canManage = Boolean(currentId && (onDeleteCurrent || onPruneOthers))
  const menuOptions: MenuOption[] = []
  if (onDeleteCurrent) {
    menuOptions.push({
      key: 'delete-current',
      label: t('branchDeleteCurrent'),
      icon: <IconTrashOutline16 />,
      danger: true,
      onSelect: () => setConfirmMode('current'),
    })
  }
  if (onPruneOthers) {
    menuOptions.push({
      key: 'prune-others',
      label: t('branchPruneOthers', { count: otherCount }),
      icon: <IconTrashOutline16 />,
      onSelect: () => setConfirmMode('others'),
    })
  }
  return (
    <>
      <div
        ref={anchorRef}
        className={styles.switcher}
        aria-label={t('messageVersions')}
        data-message-version={currentId}
      >
        <IconButton
          icon={<IconChevronRightOutline14 />}
          className={styles.previous}
          aria-label={t('previousVersion')}
          disabled={disabled || index <= 0}
          onClick={() => select(ids[index - 1])}
        />
        <span className={styles.count}>
          {index + 1} / {ids.length}
        </span>
        <IconButton
          icon={<IconChevronRightOutline14 />}
          aria-label={t('nextVersion')}
          disabled={disabled || index >= ids.length - 1}
          onClick={() => select(ids[index + 1])}
        />
        {canManage ? (
          <Menu options={menuOptions}>
            {({ toggle }) => (
              <IconButton
                icon={<IconTrashOutline16 />}
                aria-label={t('branchManage')}
                tooltip={t('branchManage')}
                tooltipPlacement="bottom"
                disabled={disabled}
                onClick={toggle}
              />
            )}
          </Menu>
        ) : null}
      </div>
      {confirmMode && currentId ? (
        <Modal
          title={t(
            confirmMode === 'current' ? 'branchDeleteCurrentTitle' : 'branchPruneOthersTitle'
          )}
          onClose={() => setConfirmMode(null)}
          footer={
            <>
              <Button variant="outlined" onClick={() => setConfirmMode(null)}>
                {t('cancel')}
              </Button>
              <Button
                variant="danger"
                onClick={() => {
                  const action = confirmMode
                  setConfirmMode(null)
                  if (action === 'current') {
                    onDeleteCurrent?.(currentId)
                  } else {
                    onPruneOthers?.(currentId)
                  }
                }}
              >
                {t('branchDeleteConfirm')}
              </Button>
            </>
          }
        >
          <p>
            {confirmMode === 'current'
              ? t('branchDeleteCurrentDesc')
              : t('branchPruneOthersDesc', { count: otherCount })}
          </p>
        </Modal>
      ) : null}
    </>
  )
}
