/**
 * @file DragMask.tsx
 * @description 全局文件拖拽上传监听钩子与全屏引导遮罩组件（模块职责：监听文档级文件拖入手势，过滤备份归档包拖拽冲突，并在拖入普通附件时渲染全屏上传配额提示层）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`ChatInput.tsx` 调用 `useFileDrop` 并在激活态下挂载 `<DragMask />`。
 * - 下游依赖：`isArchiveDrag`（区分聊天备份归档拖拽导入）、`attachments.ts`（读取不同渠道的文件数量与体积上限）与 `createPortal`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 浏览器在跨子元素移动指针时会成对派发 `dragenter` / `dragleave`，`useFileDrop` 通过对称过滤与 `depth` 引用计数消除内部抖动，并在窗口失焦、`dragend`、`drop`、`Escape` 取消或页面切后台时立即归零防遮罩残留。
 * - 根据当前服务是否启用 RankAI 文件策略（`usesRankAIFilePolicy()`）动态切换支持的文件数量与单文件 MiB 限制文案。
 */
import { isArchiveDrag } from '../../services/chat/fileDrop.js'
import { useEffect, useRef, useState } from 'react'
import { createPortal } from 'react-dom'
import { useTranslate } from '../../i18n/index.js'
import {
  MAX_COUNT,
  MAX_SIZE_MB,
  MAX_USER_DATA_SIZE_MB,
  RANKAI_DOCUMENT_MIB,
  RANKAI_IMAGE_MIB,
  usesRankAIFilePolicy,
} from '../../services/attachments.js'
import styles from './DragMask.module.css'

/** 检测拖拽事件的数据载荷中是否包含本地文件项 */
const hasFiles = (event: DragEvent) => event.dataTransfer?.types.includes('Files') ?? false

/**
 * 拖拽上传：页面任意位置拖入文件即显示全屏遮罩，松手后交给 onDrop。
 */
export const useFileDrop = (onDrop: (files: File[]) => void) => {
  const [dragging, setDragging] = useState(false)
  const onDropRef = useRef(onDrop)
  onDropRef.current = onDrop
  useEffect(() => {
    // dragenter / dragleave 会在子元素间反复触发，用对称过滤与计数判断是否真正离开页面
    let depth = 0
    const isAttachmentDrag = (event: DragEvent) =>
      hasFiles(event) && !isArchiveDrag(event.dataTransfer)
    const reset = () => {
      depth = 0
      setDragging(false)
    }
    const enter = (event: DragEvent) => {
      if (isAttachmentDrag(event)) {
        depth += 1
        setDragging(true)
      }
    }
    const leave = (event: DragEvent) => {
      const leftViewport =
        event.relatedTarget === null &&
        (event.clientX <= 0 ||
          event.clientY <= 0 ||
          event.clientX >= window.innerWidth ||
          event.clientY >= window.innerHeight)
      if (leftViewport) {
        reset()
        return
      }
      if (!isAttachmentDrag(event)) {
        return
      }
      depth = Math.max(0, depth - 1)
      if (depth === 0) {
        setDragging(false)
      }
    }
    const over = (event: DragEvent) => {
      if (hasFiles(event)) {
        event.preventDefault()
      }
    }
    const drop = (event: DragEvent) => {
      const fileDrag = hasFiles(event)
      reset()
      if (!fileDrag) {
        return
      }
      event.preventDefault()
      if (!isArchiveDrag(event.dataTransfer)) {
        onDropRef.current(Array.from(event.dataTransfer?.files ?? []))
      }
    }
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape' && depth > 0) {
        reset()
      }
    }
    const onVisibilityChange = () => {
      if (document.hidden) {
        reset()
      }
    }
    document.addEventListener('dragenter', enter)
    document.addEventListener('dragleave', leave)
    document.addEventListener('dragover', over)
    document.addEventListener('drop', drop)
    document.addEventListener('visibilitychange', onVisibilityChange)
    window.addEventListener('dragend', reset)
    window.addEventListener('blur', reset)
    window.addEventListener('keydown', onKeyDown, true)
    return () => {
      document.removeEventListener('dragenter', enter)
      document.removeEventListener('dragleave', leave)
      document.removeEventListener('dragover', over)
      document.removeEventListener('drop', drop)
      document.removeEventListener('visibilitychange', onVisibilityChange)
      window.removeEventListener('dragend', reset)
      window.removeEventListener('blur', reset)
      window.removeEventListener('keydown', onKeyDown, true)
    }
  }, [])
  return dragging
}

/** 拖拽遮罩，挂到 body 上盖住整个页面 */
export const DragMask = () => createPortal(<DragMaskContent />, document.body)

/** 全屏拖拽遮罩内部内容视图（含矢量插画与文件体积配额说明） */
const DragMaskContent = () => {
  const t = useTranslate()
  return (
    <div className={styles.mask}>
      <div className={styles.wrap}>
        <UploadIcon />
        <div className={styles.title}>{t('dragFileToUpload')}</div>
        <div className={styles.desc}>
          {t(usesRankAIFilePolicy() ? 'dragRankAIFiles' : 'dragFileDesc', {
            count: MAX_COUNT,
            size: MAX_SIZE_MB,
            text: MAX_USER_DATA_SIZE_MB,
            docs: RANKAI_DOCUMENT_MIB,
            image: RANKAI_IMAGE_MIB,
          })}
        </div>
      </div>
    </div>
  )
}

/** 拖拽上传遮罩中心装饰性多卡片插画 SVG */
const UploadIcon = () => {
  return (
    <svg
      width="115"
      height="84"
      viewBox="0 0 115 84"
      fill="none"
      xmlns="http://www.w3.org/2000/svg"
    >
      <g clipPath="url(#uploadIconClipPath)">
        <rect
          y="17.0742"
          width="44.1832"
          height="43.6431"
          rx="12"
          transform="rotate(-22.7338 0 17.0742)"
          fill="#9CE5ED"
        />
        <rect
          x="73.4043"
          y="8.54297"
          width="43.7267"
          height="50.5284"
          rx="8"
          transform="rotate(17.403 73.4043 8.54297)"
          fill="#679EFE"
        />
        <rect
          x="73.4043"
          y="8.54297"
          width="43.7267"
          height="50.5284"
          rx="8"
          transform="rotate(17.403 73.4043 8.54297)"
          fill="#679EFE"
        />
        <path
          d="M30.4917 28.1369L40.8865 33.4564L37.2232 34.9524L29.5302 31.0159L26.7919 39.2122L23.1285 40.7082L26.8287 29.6338L16.8967 24.5516L20.5601 23.0556L27.7902 26.7549L30.3639 19.052L34.0273 17.556L30.4917 28.1369Z"
          fill="white"
        />
        <path d="M77.5088 26.3047L101.057 33.7966" stroke="white" strokeWidth="3" />
        <path d="M72.2646 42.7871L86.3938 47.2823" stroke="white" strokeWidth="3" />
        <path d="M74.8867 34.5469L98.4353 42.0388" stroke="white" strokeWidth="3" />
        <rect
          x="31.583"
          y="38.6641"
          width="44.9157"
          height="44.3666"
          rx="12"
          transform="rotate(-0.134233 31.583 38.6641)"
          fill="#3964FE"
        />
        <path
          d="M38.9521 73.0337C39.6129 71.7086 41.7113 66.0937 43.5113 61.1663C44.1607 59.3885 46.7484 59.3923 47.4591 61.1465C48.9728 64.8828 50.7969 68.6922 51.9988 69.1925C54.2946 70.1482 57.9854 59.3573 68.0064 70.1801"
          stroke="white"
          strokeWidth="3"
        />
        <circle
          cx="60.6157"
          cy="52.247"
          r="4.38794"
          transform="rotate(22.5996 60.6157 52.247)"
          fill="white"
        />
      </g>
      <defs>
        <clipPath id="uploadIconClipPath">
          <rect width="115" height="84" fill="white" />
        </clipPath>
      </defs>
    </svg>
  )
}
