/**
 * 模块职责：定义存储子系统统一的受控异常类型、Node/S3 错误码提取器及元数据完整性断言工具。
 * 调用链与依赖：作为存储层最底层零依赖模块，被 `conditionalObjects.ts`、`privateStorage.ts`、`storageLocks.ts`、`storageBackend.ts`、`storageSchemas.ts` 及顶层错误处理中间件 `index.ts` 调用。
 * 核心约束：
 *   1. 错误信息脱敏：`StorageFailure` 仅携带有限枚举 `reason`（`configuration` / `unavailable` / `invalid-data` / `cleanup-pending`），绝不拼接底层路径、内网主机名或 S3 凭据诊断信息，防止通过 HTTP 503 响应泄露内部拓扑。
 *   2. Fail-Closed 失败封闭：`assertMetadata` 校验失败时立即抛出 `invalid-data`，阻止在元数据损坏或对象被篡改时继续执行覆盖写入或物理删除。
 */

/** 安全提取未知异常对象上的系统或 S3 SDK `code` 字符串（如 `ENOENT`、`NoSuchKey`、`PreconditionFailed`） */
export function errorCode(error: unknown): string | undefined {
  return (error as NodeJS.ErrnoException | undefined)?.code;
}

/**
 * 存储层受控异常类：封装配置错误、后端不可用、持久化数据校验失败及延迟清理挂起四种标准原因。
 */
export class StorageFailure extends Error {
  constructor(readonly reason: 'configuration' | 'unavailable' | 'invalid-data' | 'cleanup-pending') {
    super(reason);
    this.name = 'StorageFailure';
  }
}

/**
 * 元数据与安全不变量断言函数：条件不满足时立即抛出 `StorageFailure('invalid-data')` 终止当前读写或清理链路。
 */
export function assertMetadata(condition: unknown): asserts condition {
  if (!condition) throw new StorageFailure('invalid-data');
}
