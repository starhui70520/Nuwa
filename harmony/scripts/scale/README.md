# 鸿蒙历史记录回归

从 `harmony` 目录运行。宿主测试需要 Node.js 24、已安装的鸿蒙 SDK 和指向 SDK 的 `DEVECO_SDK_HOME`。也可用 `ARK_TYPESCRIPT` 指向 SDK 随附的 TypeScript 模块。

## 宿主回归

```powershell
node --test scripts/history-search-test.cjs scripts/governance-test.cjs
$env:NUWA_CATALOG_SIZE = '100000'
node --max-old-space-size=256 --test --test-name-pattern='large catalog:' scripts/governance-test.cjs
$env:NUWA_CATALOG_SIZE = '300000'
node --max-old-space-size=512 --test --test-name-pattern='large catalog:' scripts/governance-test.cjs
Remove-Item Env:NUWA_CATALOG_SIZE
```

第一条命令以真实 SQLite FTS4 执行索引建表、查询、增量更新、迁移和回滚。故障用例模拟索引失败、正文读失败、跨代快照、批量落盘时的延迟重命名和取消。大目录用例在内存文件系统中生成一份真实格式的 `index.json`，用产品的存储模块读取并校验摘要、快照校验值、前 120 个条目和末尾标题。该用例只生成元数据。Node 的老生代上限和进程 RSS 均不能代表设备可用内存。

## 隔离模拟器构建

只在专用本地鸿蒙模拟器中运行。准备含工程所需本地依赖、生成资源及可用 CMake 依赖目录的构建模板。模板可以是经项目构建流程准备好的 `harmony` 副本。第二个参数可省略，此时使用当前工程作为模板。新目录必须位于代码仓库和模板目录外，父目录需要已存在。每次验证新的源码版本时重新选择一个新目录。

```powershell
$stage = Join-Path $env:TEMP ('nuwa-scale-' + [guid]::NewGuid().ToString('N'))
node scripts/scale/stage.mjs $stage $preparedBuildTemplate
if ($LASTEXITCODE -ne 0) { throw 'Staging failed' }
Push-Location -LiteralPath $stage
try {
  ohpm install
  if ($LASTEXITCODE -ne 0) { throw 'Local dependency installation failed' }
  hvigorw --mode module -p product=default -p module=entry@default -p buildMode=debug assembleHap --no-daemon
  if ($LASTEXITCODE -ne 0) { throw 'HAP build failed' }
} finally {
  Pop-Location
}
```

按本地工具链的常规方式为新目录配置 hvigor 和 hvigor-ohos-plugin。离线构建可沿用模板中指向本地 libavif、AOM 的 CMake 参数。测试包使用 `com.rankchord.nuwascale`、专用页面和应用沙箱，移除正式签名、网络权限和其他业务入口。仅将新目录生成的无签名测试包安装到允许调试的专用模拟器。

```powershell
hdc list targets -v
$device = '127.0.0.1:5555'
$hap = Join-Path $stage 'entry/build/default/outputs/default/entry-default-unsigned.hap'
hdc -t $device install -r $hap
node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode seed --sessions 1000
node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode seed --sessions 3000
node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode read --sessions 3000
node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode listing --sessions 100000
node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode listing --sessions 300000
```

将示例地址和 2 核、2,048 MiB 参数换为目标模拟器的实际配置。部分模拟器会将偏低的内存设置回退到 4 GiB。指定这两个可选参数后，运行器在强停前核对设备实际 CPU 数量和 MemTotal，内存允许 10% 的内核保留偏差。先保持测试模拟器亮屏且已解锁。每次运行都会强停并重启测试包，保留原有测试数据。运行器检查设备版本、包名、进程和输出断言，失败时返回非零退出码。脚本不会控制正式包或清空应用数据。

- `seed` 从已有数量递增写到目标数量。分别用 1,000、3,000 个会话，每个 100 条消息，形成 10 万、30 万条真实测试消息。数据在设备内确定性生成，包含高频词、相隔的词片段、全角字符、英文中缀和 emoji。支持 20、100 个会话的快速冒烟测试。
- `resume` 在已有相同数量的会话上补建索引。用于验证中途强停后的续建。
- `read` 跳过写入和索引构建，只重开已有数据。建议连续运行三次并报告各次数据，区分进程重启和系统重启。系统文件缓存可能仍然有效。
- `listing` 单独生成 10 万或 30 万个会话摘要，调用实际分组、标题筛选和分页函数。此模式不会生成对应数量的正文文件。
- `firstMs` 在查询行中表示首次发布命中集合的时间，`ms` 包含首屏最多 60 个正文预览，第二页单列。列表行的 `firstMs` 是分组完成后生成第一页的耗时。PSS 在各阶段记录，心跳为 50 ms 定时器的观测间隔。以上数据不包含整页 ArkUI 渲染、端到端触摸延迟或真实手机的帧率。
