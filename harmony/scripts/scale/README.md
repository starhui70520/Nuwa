# 鸿蒙历史记录回归

[大库验证结果](RESULTS.zh-CN.md) 包含各档实测、工作室重复导入、故障恢复和仍待验证的边界。

从 `harmony` 目录运行。宿主测试需要 Node.js 24、已安装的鸿蒙 SDK 和指向 SDK 的 `DEVECO_SDK_HOME`。也可用 `ARK_TYPESCRIPT` 指向 SDK 随附的 TypeScript 模块。

## 宿主回归

```powershell
node --test scripts/history-search-test.cjs scripts/governance-test.cjs
$env:NUWA_CATALOG_SIZE = '100000'
node --max-old-space-size=256 --test --test-name-pattern='large catalog:' scripts/governance-test.cjs
$env:NUWA_CATALOG_SIZE = '300000'
node --max-old-space-size=512 --test --test-name-pattern='large catalog:' scripts/governance-test.cjs
$env:NUWA_CATALOG_SAVE = '1'
node --max-old-space-size=512 --test --test-name-pattern 'large catalog:' scripts/governance-test.cjs
Remove-Item Env:NUWA_CATALOG_SAVE
Remove-Item Env:NUWA_CATALOG_SIZE
```

第一条命令以真实 SQLite FTS4 执行索引建表、查询、增量更新、迁移和回滚。故障用例模拟索引失败、正文读失败、跨代快照、批量落盘时的延迟重命名和取消。大目录用例在内存文件系统中生成一份真实格式的 `index.json`，用产品的存储模块读取并校验摘要、快照校验值、前 120 个条目和末尾标题。该用例只生成元数据。设置 `NUWA_CATALOG_SAVE=1` 后还会验证更改已选会话、原子发布新目录及所有记录的逐字节一致性。Node 的老生代上限和进程 RSS 均不能代表设备可用内存。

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

将示例地址和 2 核、2,048 MiB 参数换为目标模拟器的实际配置。部分模拟器会将偏低的内存设置回退到 4 GiB。指定这两个可选参数后，运行器在强停前核对设备实际 CPU 数量和 MemTotal，内存允许 10% 的内核保留偏差。先保持测试模拟器亮屏且已解锁。每次运行都会强停并重启测试包，保留原有测试数据。运行器检查设备版本、包名、进程和输出断言，失败时返回非零退出码。旧进程如果未能及时停止，运行器只对原进程号重试一次。连续两次未查到测试进程才能启动新样本，进程号改变或持续超时都会中止。脚本不会控制正式包或清空应用数据。

- `seed` 从已有数量递增写到目标数量。分别用 1,000、3,000 个会话，每个 100 条消息，形成 10 万、30 万条真实测试消息。数据在设备内确定性生成，包含高频词、相隔的词片段、全角字符、英文中缀和 emoji。支持 20、100 个会话的快速冒烟测试。
- `resume` 在已有相同数量的会话上补建索引。用于验证中途强停后的续建。
- `read` 跳过写入和索引构建，只重开已有数据。建议连续运行三次并报告各次数据，区分进程重启和系统重启。系统文件缓存可能仍然有效。
- `listing` 单独生成 10 万或 30 万个会话摘要，调用实际分组、标题筛选和分页函数。此模式不会生成对应数量的正文文件。
- `firstMs` 在查询行中表示首次发布命中集合的时间，`ms` 包含首屏最多 60 个正文预览，第二页单列。列表行的 `firstMs` 是分组完成后生成第一页的耗时。PSS 在各阶段记录，心跳为 50 ms 定时器的观测间隔。以上数据不包含整页 ArkUI 渲染、端到端触摸延迟或真实手机的帧率。

## 密集落盘会话和客户端侧栏

实测聊天界面之前，在准备构建模板时按照 CI 步骤运行 `node scripts/stage-legacy-migration.mjs`，确认模板的 `entry/src/main/resources/rawfile/web/` 下有 `index.html` 和 `legacy-migration.js`。首次冷启允许迁移检查正常完成，随后单独记录其余冷启。缺失这两个文件时，旧版迁移检查可能反复启动 WebView，隔离脚本会提示。请保留这种情况的失败记录并与正常构建分开统计。测试包和正式入口都将系统低内存通知传给相同的清理函数。

用同样的构建步骤在另一个新目录中执行 `node scripts/scale/stage-dense.mjs $stage $preparedBuildTemplate`，再将隔离测试包装到同一台专用模拟器。包名与上面的基准相同，两种测试入口每次只装一种。密集测试改用独立的会话目录、旧版快照路径和搜索库。正式应用和先前的 3,000 × 100 条基准数据都不参与构造样本。该测试包编译了产品的 `pages/NativeChat` 页面，禁用网络权限，启动 UI 时会将测试包内的连接指向回环地址。

```powershell
$artifacts = Join-Path $env:TEMP ('nuwa-dense-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $artifacts | Out-Null
foreach ($count in @(30000, 100000, 300000)) {
  foreach ($mode in @('dense-seed', 'dense-index', 'dense-read', 'dense-read')) {
    node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode $mode --sessions $count
    if ($LASTEXITCODE -ne 0) { throw "$mode failed at $count sessions" }
  }
  node scripts/scale/check-ui.mjs --device $device --cpus 2 --ram-mib 2048 --sessions $count --out (Join-Path $artifacts "$count")
  if ($LASTEXITCODE -ne 0) { throw "UI failed at $count sessions" }
}
```

- 先确认测试镜像有足够的容量和 inode，每个会话均有独立快照。建议从 1,000 个会话试跑。只可按数量递增追加，降档需另用空白测试镜像。每次启动都会核对机型、存储和数据量。完整大样本的落盘和建索引可能各需数十分钟。
- `dense-seed` 对每个会话生成一问一答，按每批不超过 10,000 个会话调用产品存储模块，同步文件并提交目录后再释放消息体。中断后用同一目标重试。检查点之前已提交的条目不会重新生成。
- `dense-index` 从真实文件回填搜索索引，复用产品回填路径，测试时将批次休眠缩至 1 ms。逐条比较索引修订值与会话快照摘要，记录新增数量。可中断并重启续建。
- `dense-read` 强停重开，读取落盘目录并校验首页、标题、早中晚三处会话，检索标题、稀有正文、高频正文和无命中词。校验全量命中顺序、前两页预览、目标消息与对话内容。各阶段时长、50 ms 心跳最大间隔、PSS 和 Ark 堆为应用内采样值。
- `check-ui.mjs` 调用 `dense-ui` 重开实际客户端页面，使用鸿蒙 uitest 验证侧栏、标题检索、正文检索和点击后显示的问答。请保持模拟器解锁、前台且无人操作。每轮输出目录须为仓外新路径。保存截图、组件树、进程日志和含自动化轮询开销的观察时间。操作只适用于中文、竖屏和默认字号。默认使用模拟器内置输入法。计时包含 HDC 与 UI 树读取开销，请与模块计时分开解读。

新模拟器的首次输入法弹窗可能中止键盘注入。要独立验证应用，可以在生成隔离副本时向 `stage-dense.mjs`、`stage-interaction.mjs` 或 `stage-studio.mjs` 的两个目录参数之后追加 `--external-keyboard`。该选项只在测试包的侧栏输入框附加一个 1 vp 高的自定义键盘，继续由 HDC 向原生输入框输入字符。无需授权、启用或更改系统输入法。该模式不覆盖输入法弹层、候选词和软键盘避让，结果应与系统输入法分列。

## 大库归档、恢复与重开

只用上面生成的无附件、一问一答密集样本。导出和恢复共用测试包，构建入口分开，恢复目标须选择新的独立目录。保留首次导出的文件和原始测试库。执行前用 `hdc -t $device shell "df -k /data; df -i /data"` 确认空间和 inode 足够，30 万会话的还原至少还会新增 30 万个文件，需为文件系统块、索引、临时项及系统运行留出余量。

1. 按前面的隔离构建步骤，将生成测试副本的命令替换为 `node scripts/scale/stage-archive.mjs $stage $preparedBuildTemplate source`。安装后执行下列命令。需先已有不少于目标数量的密集会话，脚本只导出最前面的指定数量，不会覆盖同名 ZIP。以下示例使用 PowerShell。

```powershell
$count = 30000
node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode dense-export --sessions $count
if ($LASTEXITCODE -ne 0) { throw 'Archive export failed' }
```

2. 选择另一个构建目录，使用 `node scripts/scale/stage-archive.mjs $stage $preparedBuildTemplate restore-a1` 生成恢复包。每个新目标使用独立的 `restore-` 名称，后跟 1 到 16 个小写字母或数字。安装时保留测试包数据。已存在的源会话、旧快照、附件目录和索引库均与目标隔离。3 万、10 万、30 万会话的大包均可按以下顺序运行。

```powershell
foreach ($mode in @('dense-restore', 'dense-verify')) {
  node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode $mode --sessions $count
  if ($LASTEXITCODE -ne 0) { throw "$mode failed at $count conversations" }
}
```

3. 中断测试需使用另一个未占用的恢复目标，首次运行 `dense-restore`，等待打印 `staging rows=` 且尚未发布。确认前台是指定测试包，另一个终端执行 `hdc -t $device shell "aa force-stop com.rankchord.nuwascale"`。原运行器应报告进程中止。随后运行 `dense-empty` 检查重开仍为空，并在同一目标上重新执行恢复与逐条验证。发布后再次运行 `dense-restore` 会阻止覆盖。
4. `dense-verify` 在进程重启后检查大包合并被拒绝，校验每个会话 ID、标题、两条原始消息和顺序。若专用镜像允许读取测试沙箱，可以将模拟器测试包文件目录内的 `scale-dense-30000.zip` 拷贝到仓外，单独用 `python -X utf8 scripts/scale/verify-archive.py $archive --sessions 30000` 检查 ZIP 项、清单、正文、CRC、父子关系和 SHA-256。30 万时同时检查 ZIP64 结束记录。脚本仅适用于这些合成数据。
5. 记录首屏和完整结果时，`check-ui.mjs` 的 `titlepin` 与 `jump` 分别记录首次看到匹配标题和最新正文的时间。对应的 `titlepin-complete` 与 `jump-complete` 从首批截图保存后开始，等待搜索提示消失且正确结果仍可见。系统输入法若弹出首次使用提示，请在专用模拟器中取消并退出该提示。脚本不会授权或接受条款。记录有无弹层及处理时间，所有 UI 计时都含轮询与系统弹层开销，和 `dense-read` 的应用内部计时分开解读。
6. 逐次核对应用进程与系统错误日志。即使 50 ms 心跳在推进，也可能遇到主线程无法处理界面事件。发现 `THREAD_BLOCK`、进程重启或持续超时时，保留原始系统记录和对应进程号。失败用例与重试结果应分别统计。

## 独立写入与中断故障测试

使用全新的目标名构建 `node scripts/scale/stage-archive.mjs $stage $preparedBuildTemplate trial-a1`，安装产生的隔离 HAP。测试固定为 1,000 个合成会话，目录、搜索库、附件和备份原件与其他基准分开。每次重跑换一个未使用的 `trial-` 名称。

```powershell
foreach ($mode in @('dense-mutation-hold', 'dense-mutate', 'dense-mutation-verify')) {
  node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode $mode --sessions 1000
  if ($LASTEXITCODE -ne 0) { throw "$mode failed" }
}
```

- 第一步写入 24 份快照和 2 份合成原件，校验文件数量并保留 90 秒的中断窗口。运行器读到 `interrupt-window` 立即返回。第二步运行器开头的强停即为预期中断，应在窗口内执行。
- 第二步先验证重开时未发布的快照和原件均已清理。随后恢复完整样本，在原子切换前注入版本失效，验证原索引逐字节不变、临时快照全部回收，再成功停用 1,000 段压缩记忆。一次删除两个会话后，保留仍被引用的原件并只回收独占文件。
- 第三步再次重启进程，核对留下的 998 个会话、1,996 条消息、所有记忆状态及共享原件字节。设备故障测试使用固定的四字节数据作为原件，验证文件所有权和事务恢复，不评估图片解码质量。

## 选中会话的原子切换

使用仓外新目录运行 `node scripts/scale/stage-archive.mjs $stage $preparedBuildTemplate switch-a1`。每次使用新的 `switch-` 名称。仅此隔离包会在已落盘的临时索引通过 SHA-256 校验后暂停 90 秒，保留唯一发布点之前的状态。

```powershell
foreach ($mode in @('dense-selection-hold', 'dense-selection-retry', 'dense-selection-verify')) {
  node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode $mode --sessions 1000
  if ($LASTEXITCODE -ne 0) { throw "$mode failed" }
}
```

第一步生成 1,000 个带长标题的合成会话，初始选中 d-0，在 d-999 的新索引完成写入和校验后、原子替换前暂停。第二步在窗口内强停并重启，验证初始目录没有改变、临时索引文件已回收，再正式切换到 d-999。第三步再次重启，验证读取到 d-999，最后切回 d-0。每一步都逐条核验 1,000 条标题与 2,000 条问答。三步使用独立目录及附属文件，均不操作正式包或密集测试主库。

## 大库交互与首屏实测

先完成 30 万个密集会话的写入与索引回填，保留同一测试应用的数据。在仓外新目录运行 `node scripts/scale/stage-interaction.mjs $stage $preparedBuildTemplate`，按上述隔离包方式构建和覆盖安装。脚本只给复制出来的 `com.rankchord.nuwascale` 页面、查询和存储模块加入计时和输入驱动，不修改产品源文件。交互用例采用窄屏布局，需要可见宽度小于 768 vp。使用启动参数与系统实际规格匹配的独立模拟器，设备标识必须是指定的回环 HDC 端口。

```powershell
node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode dense-interaction --sessions 300000
if ($LASTEXITCODE -ne 0) { throw 'In-app interaction failed' }

node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode dense-typing --sessions 300000
if ($LASTEXITCODE -ne 0) { throw 'In-app typing failed' }

node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode dense-switch --sessions 300000
if ($LASTEXITCODE -ne 0) { throw 'Overlapping selections failed' }

node scripts/scale/check-ui.mjs --device $device --cpus 2 --ram-mib 2048 --sessions 300000 --out $freshOutput
if ($LASTEXITCODE -ne 0) { throw 'Gesture check failed' }

node scripts/scale/check-ui.mjs --device $device --cpus 2 --ram-mib 2048 --sessions 300000 --tap-preview --out $freshTapOutput
if ($LASTEXITCODE -ne 0) { throw 'Early tap failed' }

node scripts/scale/check-ui.mjs --device $device --cpus 2 --ram-mib 2048 --sessions 300000 --tap-complete --out $freshCompleteOutput
if ($LASTEXITCODE -ne 0) { throw 'Completed tap failed' }
```

- `dense-interaction` 在真实页面调用与输入框相同的查询方法，观察 30 万条命中，核对初始顺序和前两页 120 条正文，再取消进行中的查询并快速更换关键词。独立验证完整扫描结束前打开最新会话，关闭侧栏时挂起检索，重开后恢复原词，再进入最早的会话。该项覆盖页面控制器，系统输入法及实际手势另测。
- `dense-typing` 在实际页面依次输入“青”“青石”“青石街”。逐词校验 30 万条结果的会话顺序、消息 ID 和前 120 条的命中高亮。再于检索中快速连续输入三次，确保最新高亮、点击目标、重开恢复词和最后一条正文正确。第一词在重启后的进程中搜索，后两词复用该进程已核验的索引。计时不含自动化校验全量 ID 的开销。
- `dense-switch` 从同一已显示的首批结果取前两个 ID。第一个答复刚高亮且存档仍在进行时，立刻调用页面的切换方法打开第二个答复。核对接收操作、两次高亮、两次存档完成的时间和先后顺序，要求没有回退到完整保存，最后打开最早的会话。所有时间均相对第一次打开动作，未计入再次手势打开侧栏的时长。检查 `selection short=true` 是否存在，以及 `nextBlink` 是否早于 `firstSaved`。用 `nextBlink - nextRequested` 计算第二次请求到进入正确答复的等待时间。
- `check-ui.mjs` 使用真实 HDC 点击、键盘输入、页面树和截图。额外的 `--tap-preview` 用例要求点击最新命中的那一刻搜索仍未结束，核对界面中的实际问答，等待选择事务提交后重启，再查最早的正文并等待选中状态提交。点击晚到也按失败报告。提前点击时并行执行前置截图和第二次前台与坐标核对，二者成功后才点击。
- `--tap-complete` 在搜索仍在进行时记录第一个正文命中的边界，完整搜索后要求该命中仍在原位。再次验证前台和坐标，点击最初记录的位置，检查应用收到点击时搜索已完成，最后核对实际打开的消息、持久化和重开。三次运行分别传入不同的仓外新目录，检查 `ui-results.json`、`tap-results.json`、`complete-results.json` 及三类查询对应的日志。弹窗、输入法和自动化采样本身可能占用较长时间。
- 隔离包 `NuwaDense` 日志中，`phase=input`、`rows`、`render`、`done` 分别代表归一化输入变更、首批数据发布、此后首次 ArkUI 帧空闲回调、当前查询完整发布。`since` 是同次输入以来的毫秒数。帧回调只表明渲染机会，屏幕内容单独由 UI 树和截图复核。页面在系统弹层出现时可能暂停并在恢复后重调度，不能把同一输入的所有 `scheduled` 记录当作多个查询。
- 大库当前优先核对最近 12 条短会话。若前方有不能快速核实的记录，则停止这次预读，保留完整检索。没有可用预览时先展示至多 12 条明确标记的标题匹配，后续按 ID 去重，继续保留其他正文与标题结果。最终每页 60 行，索引未覆盖的部分会重新核验原文。
- 纯选中操作保留会话顺序和每一份原始快照。大目录的原始字节在复制时核对摘要，临时文件同步后重新读取核对，再替换同目录的 `index.json`。尚未完成发布时退出，保留上一次选中位置。首次选中操作开始后，仅允许一个前台短正文读取与它重叠。短正文需满足不超过 8 条消息且总计不超过 64 KiB。内容写入、删除、显式重载、后台查询和长正文继续按队列执行。

## 工作室会话的大规模分组与检索

宿主回归使用生产工作室解析与分组函数、测试内存文件系统及真实页面控制器。宿主内存数据不代表设备占用。

```powershell
$env:NUWA_BINDING_SIZE='300000'
try {
  node --max-old-space-size=512 --test --test-name-pattern='large studio:' scripts/governance-test.cjs
  if ($LASTEXITCODE -ne 0) { throw 'Studio grouping failed' }
} finally {
  Remove-Item Env:NUWA_BINDING_SIZE -ErrorAction SilentlyContinue
}
```

设备测试要求先在独立的无网络模拟器包中建好 30 万个密集会话及全文索引，使用该测试镜像的冷关机副本，不操作个人设备。用新仓外目录运行 `node scripts/scale/stage-studio.mjs $stage $preparedBuildTemplate`，按上述流程构建并覆盖安装测试包。工作室使用独立目录 `scale-studio-membership`。首次仅运行一次 `dense-studio-seed`，已存在文件会阻止重建。以后从第二步开始复跑。

```powershell
foreach ($mode in @('dense-studio-seed', 'dense-studio-read', 'dense-studio-search')) {
  node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode $mode --sessions 300000
  if ($LASTEXITCODE -ne 0) { throw "$mode failed" }
}
```

- 27 万个工作室绑定中有 240 个角色会话和 269,760 个章节，另有 30,000 个普通会话。180 个项目中，最大项目有 135,000 章。每次冷启动核对所有会话的分组归属、去重及项目内顺序，测量 64 次命中或未命中的绑定查找及 3 次相同目录刷新。
- 检索使用真实页面控制器。先取消高频词查询，验证单条标题命中不会展开同组的 135,000 章。再次检索高频词，核对 299,760 个可搜索会话及每个章节的消息 ID，项目和章节分别翻页，检查普通首屏和分组的显示顺序。最后从项目正文命中跳转至最早回复，等待选中状态落盘。
- 排查旧版连续查找导致的卡顿时，可在 `stage-studio.mjs` 两个目录参数之后单独追加 `--sample-lookups`。每次查找后记录耗时并暂停 16 ms，64 次查找与断言保持不变。这一组只用于识别单次查找的代价，不替代默认的连续压力测试。
- 若要单独复核大关联数组解析期间的响应，在同一位置单独追加 `--sample-parser`。隔离包每 32 ms 记录一次事件循环心跳，在解码之后、校验之前追加末次采样，输出解析耗时、采样次数和最大间隔。它不测绘制帧率或完整冷启动，不应与包含内存采样开销的探针直接比较。
- 若要复核启动后立即保存，单独指定 `--startup-save` 生成另一测试包。它将工作室改到 `scale-studio-startup` 专用目录。首次只执行一次 `dense-studio-seed`，随后两次 `dense-studio-read` 必须各自启动新进程。第一次载入后立即修改合成角色并提交，第二次重开应读到标记并恢复原值。日志中的 `startupReopened` 应依次为 `false`、`true`。核对最初和最终 `studio-state.json` 的 SHA-256 一致、中间不同。这组 `studio disk` 包含保存时间，不能混入纯读取统计。
- 完成后可使用新的外部输出目录，运行 `node scripts/scale/check-ui.mjs --device $device --cpus 2 --ram-mib 2048 --sessions 300000 --studio --out $freshStudioOutput`，从实际页面树验证角色列表、稀有标题、混合命中时按需展开项目、正文跳转及存档。首次系统输入法提示可能遮挡测试应用，脚本仅在测试应用处于前台且目标稳定后点击，不接受系统弹窗。如果刚运行了 `--startup-save`，请先重新安装默认工作室测试包或 `--external-keyboard` 包，回到常规工作室样本。
- 工作室读入依然受 32 MiB 文件保护。测试输入为本地绑定，不代表重复导入或远端分叉合并的开销。使用 HDC 验证点击时应单独记录输入法和系统弹窗时间。

## 工作室绑定导入和重复导入

常规回归核对创建时间缺失与零、相同时间的多个分叉、冲突时首条本地关联、未知字段和特殊 ID。另把同一份工作室 JSON 导入后存档、重开，再按相反顺序传入会话摘要，核对原有分叉的 ID 和绑定顺序。该项使用测试内存文件系统。

```powershell
node --test --test-name-pattern='studio import:' scripts/governance-test.cjs
if ($LASTEXITCODE -ne 0) { throw 'Studio replay failed' }
```

大档宿主测试每个规模和输入形态均启动新进程。先按下面的 512 MiB 运行，再把 `--max-old-space-size=512` 改为 `--max-old-space-size=384` 重跑。保留控制台输出的耗时、堆用量和进程累计峰值 RSS，后者包含编译器。宿主和模拟器采用相同的四种形态。给本地会话附加新绑定为 `local`，每个来源一个新分叉为 `single`，每个来源两个不同时间的分叉为 `twins`，所有分叉同一来源且时间各异为 `many`。

```powershell
$oldImportSize = $env:NUWA_STUDIO_IMPORT_SIZE
$oldImportShape = $env:NUWA_STUDIO_IMPORT_SHAPE
try {
  foreach ($size in @(30000, 100000, 270000)) {
    $env:NUWA_STUDIO_IMPORT_SIZE = [string]$size
    foreach ($shape in @('local', 'single', 'twins', 'many')) {
      $env:NUWA_STUDIO_IMPORT_SHAPE = $shape
      node --max-old-space-size=512 --test --test-name-pattern='large studio import:' scripts/governance-test.cjs
      if ($LASTEXITCODE -ne 0) { throw "Import failed at $size for $shape" }
    }
  }
} finally {
  $env:NUWA_STUDIO_IMPORT_SIZE = $oldImportSize
  $env:NUWA_STUDIO_IMPORT_SHAPE = $oldImportShape
}
```

模拟器须已有上一节生成的 30 万会话、60 万消息、27 万条本地关联和全文索引。使用新的仓外目录，运行 `node scripts/scale/stage-studio.mjs $stage $preparedBuildTemplate --sample-import`，按上述方法构建并覆盖安装隔离包。这一变体只接收下面四种压力测试模式，不能写入初始工作室数据。

```powershell
foreach ($shape in @('local', 'single', 'twins', 'many')) {
  node scripts/scale/run.mjs --device $device --cpus 2 --ram-mib 2048 --mode "dense-studio-import-$shape" --sessions 300000
  if ($LASTEXITCODE -ne 0) { throw "Device import failed for $shape" }
}
```

- 每个进程先读取已落盘的会话目录和工作室，用真实侧栏核对全部会话归属。保留这两份数据，再依次构造 100、1,000、3,000、30,000、100,000、270,000 条待导入绑定。分叉样本使用单独构造的等量会话元数据。本地样本使用常驻的 30 万条元数据。
- 每档核对首次映射、同包重放及每一条关联的归属和顺序。本地样本还把结果与已有 27 万条本地绑定合并，逐条确认原来的绑定保持不变。`phase=first`、`replay`、`collision` 对应这些操作。`ms` 仅计量同步匹配调用，`heapUsedKiB` 和 `pssKiB` 均为调用后采样，无法体现调用中间的精确峰值。
- 大档测试直接调用生产的工作室绑定匹配函数。它不读写聊天 ZIP，不提交新工作室，不计入文件选择、JSON 解析或保存时间，不能证明任意大包都符合 32 MiB 存储限制。测试结束后重新安装普通工作室隔离包，可复跑分组和检索。
