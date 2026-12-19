# AGENTS.md

本仓库工作指南。改代码前读「硬约束」与「边界」，改完按「验证」自证，别交"看起来能用"的东西。

## 项目

Windows 游戏性能采集工具：**零注入**（PresentMon ETW，不注入 DLL、不挂覆盖层），因此不触发反作弊
与 DLSS 驱动门禁；单机可用（只依赖系统 WebView2 + 可选 `nvidia-smi`）。

```
PerfCapture.exe(launcher.cs) → src\PerfCapture.ps1 → 按序 dot-source src\app\*
   00-Prelude(DPI/程序集) 05-Paths 10-Bootstrap(提权→单实例→依赖) 15-Logging 20-Settings
   30-Tools 40-Bridge 50-Host(窗口+WebView2) 60-Capture(采集/导出) 90-Main(主循环)
   └ src\engine\Measure-GamePerf.ps1   采集引擎（可单跑）
```

主界面是 `ShowDialog` 模态窗口。桥接：ui→host `ready|refreshProcs|saveSettings|openReports|export|exportHtml|exportPng|start|stop`；
host→ui `init|procs|status|progress|log|report|busy|theme|exportable|pngDone|error`。

## 目录

```
src/app\        宿主（编号递增；新逻辑进对应文件，必要时在入口登记）
src/engine\     采集引擎
ui\             index.html + css(tokens/layout/components/terminal/report/updates/survey) + js(无 ES module；页面数据放 *-data.js)
assets\ lib\ tools\ runtime\webview2(可选)  deps\ deps-inbox\  tests\  build\  dist\  reports\(不打包)
build\          pack.ps1 · launcher.cs · setup-core.cs · setup-ui.cs · setup-dpi.manifest
内部资料\       规划书 / 诊断 / 调研 / 对话记录（内部资料，本地保留，永不上传；已整目录 gitignore）
```

> 引擎动态加载：`bgproc.ps1`、`limit-rules.ps1`、`net-rules.ps1`、`quality-rules.ps1`、`stutter-context.ps1`
> 不在宿主入口 `src\PerfCapture.ps1` 登记，而是由 `src\engine\Measure-GamePerf.ps1` 运行前按名 dot-source
> （缺文件则对应能力降级为 N/A）。它们是引擎侧模块，不是死文件，新逻辑改动不要误删。

## 内部资料（规划书等，永不上传）

- 所有规划书、诊断报告、调研笔记、交接文档与内部对话记录统一放在 `内部资料\`。
  **该目录已整目录 gitignore，只留本地，永不进 GitHub 仓库、不随任何推送外传**；
  新增文档直接放进该目录即可，不必再逐文件加忽略规则。
- 当前索引（2026-12-18 归档）：
  - 规划书：`下载链路优化规划书.md`、`网络诊断功能规划.md`、`扩展中心规划书.md`、
    `流量监控功能规划.md`、`系统日志检查功能规划.md`、`浮窗透明度规划.md`、
    `后续功能规划与优先级.md`、`spec.md`、`tasks.md`
  - 规则与现状：`数据源与平台覆盖规则.md`、`暂不可用与所需工具.md`、`项目现状与交接.md`
  - 诊断与记录：`网络板块五项诊断与方案.md`、`应用用量诊断与报告对比建议.md`、`对话1.txt`、`对话2.txt`、`对话3.txt`
- 代码注释或文档引用内部资料时写 `内部资料\<文件名>`，不要假设它仍在仓库根目录。
- 例外：`数据源与平台覆盖规则.md` 虽存放在该目录，`build\pack.ps1` 在本地存在时会复制一份到发布产物
  根目录（面向用户的规则说明）；它不列为打包必需文件，新克隆仓库没有内部资料目录时不阻塞打包。

## 硬约束（违反即坏）

1. **默认零注入**：基础发行版不加任何注入型覆盖层，**不打包 RTSS 安装包**，也不在用户未点击时静默安装/启动；需要更强能力时由「扩展中心」opt-in 提供，用户一键后软件内静默下载安装到用户目录。
   是否注入是面向用户是否有利的权衡，不是开发者的红线；默认态与基础能力不受扩展影响。
   **每个扩展必须可随时一键关闭、关闭即完全消除影响（无需卸载）**；对 RTSS 等扩展客观陈述兼容性，
   不做劝退式强提示。
2. 含中文的 `.ps1` 必须 **UTF-8 with BOM**；Write 类工具写完必须补：
   `[IO.File]::WriteAllText($p,$t,(New-Object Text.UTF8Encoding($true)))`
3. **DPI 只换算一次**：进程已 PerMonitorV2 感知 → 字号只用 pt（不再乘 `DpiScale`）、
   WinForms 窗体 `AutoScaleMode=None` + 手工 scale、独立 exe 必须 `/win32manifest:build\setup-dpi.manifest`。
4. UI 字体只用 `assets\方正兰亭圆_GBK_中粗.ttf`，`font-weight` 只用 400；排版可学 TextAxis，字体配色不搬。
5. 不做两套发行版；WebView2 依赖系统，只有用户自己放 `runtime\webview2\` 才内置。
6. 用户数据在 `%LOCALAPPDATA%\PerfCapture`，装在 `%LOCALAPPDATA%\Programs\PerfCapture`；卸载不删数据。
7. `reports\` 绝不打进产物；采集验证统一 30 秒。

## 风格

- PowerShell `动词-名词`；**dot-source 三条铁律**：子文件不用 `$PSScriptRoot`（用 `$script:Root`）、
  提权重启用 `$script:EntryPath`、顶层不用 `return`（用 `exit`）。
- C# 只用 C# 5 语法（无插值 / `?.` / `nameof`），依赖仅 System.Windows.Forms / Drawing / IO.Compression。
- JS 不用 ES module，`<script>` 顺序加载；文案走 `ui/js/i18n.js`（zh-CN / en-US / ja-JP），不写死中文。
- CSS 走 `tokens.css` 变量，两套主题同时成立；滚动条自绘（8px / 圆角 4px），不显示系统滚动条。

## 样式与版式（改 UI 的硬要求）

- **只认 tokens**：颜色、圆角、阴影、间距一律用 `ui/css/tokens.css` 的变量，组件里不写死色值；
  亮/暗两套主题必须同时成立（`data-theme`），不接受"只在一种主题下好看"。
- **字体**：`assets\方正兰亭圆_GBK_中粗.ttf`，`font-weight` 只用 **400**（该字面没有粗体）。
- **字号**（rem，基准 16px）：页标题 1.05、条目/卡片标题 0.95–1、正文 0.74–0.76、
  辅助说明 0.66–0.69、小标签与徽标 0.62–0.66。
- **圆角（2.2.27 统一定规，所有板块一律照做）**：板块级大容器用 `--card-radius`
  = `14px 0 14px 0`（**左上/右下圆角、左下/右上尖角**）；按钮与筛选 chip 8px、
  药丸与徽标 99px、小标签 4–5px；滚动条自绘 **8px 宽 / 4px 圆角**，不出现系统滚动条。
  详见下方「盒模型与下拉菜单统一规范」。
- **卡片**：`background: var(--card)` + `1px solid var(--line)` + `box-shadow: var(--card-edge)`；
  hover 换成 `--line-strong` + `--shadow-hover`；强调只用 `--accent` / `--accent-soft`。
- **空状态**：`var(--tile)` 底 + `1px dashed var(--line-strong)` + 居中，主文用 muted、副文用 faint
  （问卷页是样板；实时监控页的「—」占位用虚线轨道 + faint 文字，同一个思路）。
- **板块节奏**照 TextAxis（页头 / 工具栏 / 主区 / 列表），**字体与配色不搬**；图标用内联 SVG stroke，
  不引图标字体、不引第三方 UI 库。
- 新页面/新板块的样式写进自己的 css 并在 `index.html` 按顺序加载；并列的工具行可以共用一组选择器
  （见 `updates.css` 的 `.updates-areas, .updates-filters`）。

### 盒模型与下拉菜单统一规范（2026-11-30 · 用户硬性要求，默认全板块适用）

**盒模型**（用户 2.2.27 定规，性能采集与设置板块为标准样板）：
- 所有**板块级大容器**（页头、卡片、合计格、面板、口径块、扩展卡、问卷卡、实时列等）
  一律用 `tokens.css` 的 `--card-radius` = `14px 0 14px 0`，即**左上/右下圆角、左下/右上尖角**；
  阴影一律用 `--card-edge`（柔和阴影 + 底部一道硬边）。**禁止**再用全圆角 `14px` / `12px`
  做板块级容器；不得在组件里写死这两个值，只引用变量。
- 例外（保持全圆角，不受本条约束）：空状态虚线框、日历浮层、弹窗本体、药丸/徽标、
  按钮与 chip 等小组件。
- 新增板块时先确认它是"板块级容器"还是"内部小组件"，按上表选圆角；拿不准就照性能采集
  `采集设置`卡片的写法。

**下拉菜单 / 折叠**（同样以性能采集「采集设置」为唯一标准，用户点名要求全板块统一）：
- DOM 结构固定：`<section class="card" data-collapse="唯一键">` →
  `<h2 class="card-title">标题 + <button class="card-toggle">（内联 SVG 箭头）</h2>` →
  `<div class="card-body"><div class="card-body-inner">…内容…</div></div>`。
- **必须点击标题右侧的箭头按钮才展开/收起**；不允许整块标题可点、文字按钮（"展开设置"）、
  也不允许原生 `<details>/<summary>` 做板块折叠。
- 动画统一用 `grid-template-rows: 1fr → 0fr`（`components.css` 的 `.card-body`），
  **0.26s cubic-bezier(0.4,0,0.2,1)**；标题下边距与箭头旋转必须用**同一条曲线与时长**，
  否则 margin 瞬间跳变会造成顿挫；配合 inner 的 opacity 淡入淡出。
- 默认态由 DOM 上 `.card-toggle` 的 `aria-expanded` 决定（首次访问）；
  `collapse.js` 以对象格式把用户每次展开/收起写进 `localStorage`（键 `perf.collapsed`），
  有记录时以用户选择为准，无记录时回落 DOM 默认。旧数组格式自动迁移。
  新增卡片只需写 `data-collapse` + `aria-expanded`，不另写驱动代码。
- 交互细节：设置区内容在卡片正文里**左对齐**，不要用 `justify-content: space-between`
  把勾选框与说明推到两端；热键设置区不缩进、不居中。

**内容可读性**（用户 2.2.27 提出）：更新公告的内容正文（`.update-copy`）在半透明卡片上
用 `--text-strong` 保证对比度；**只改内容区**，筛选条与导航区文字不动。

**浮窗透明度不变量**（用户 2.2.30 提出 · 2.2.28 实现）：浮窗背景不透明度与文字透明度必须解耦。
绘制走分层窗口逐像素 Alpha（`UpdateLayeredWindow` + 32bpp ARGB），背景按 `overlay.opacity`
带 alpha，**文字像素恒 alpha=255**；禁止退回整窗 `Form.Opacity`（会拖淡文字）。
WinForms Label 只作布局/命中源，分层模式下字色置透明避免重影。
能力探测失败时回退旧路径是允许的，但必须保留回退分支，且纯透明度改动只重绘不重建窗口。
改动此区域必须跑三个探针：`tests\probe-overlay-alpha.ps1`（契约）、
`tests\probe-overlay-alpha-pixels.ps1`（位图像素）、
`tests\probe-overlay-alpha-screen.ps1`（**真实屏幕合成**：走生产 Show-Overlay，
从屏幕截图读文字亮度，断言 0/30/60/100 四档透明度下文字亮度极差 ≤30）。
**教训**：只验位图像素不够——2.2.28 首次实现位图 alpha 全对，但因 WinForms 的
Opacity/TransparencyKey 留下的 LWA 标志未清，`UpdateLayeredWindow` 返回 87 静默回退整窗 Opacity，
用户肉眼验收失败。启用分层必须先撤销再重设 `WS_EX_LAYERED` 清掉 LWA 标志，
并把 `Form.Opacity` 归 1；handle 未创建时主动 `CreateHandle()`；Show 后强制 `Set-OverlayVisuals`。

## 发布决策（硬规则）

- **是否发布由用户决定**。新版本一旦对外（tag、GitHub Release、`updates` 分支、`latest.json`、镜像同步），
  就再也收不回来 —— 所以这些动作**必须先得到用户明确同意**。
- **内容已改好 ≠ 要发布**。仓库里攒了新版本、`updates\*.json` 与签名都生成好了、冒烟也全过，
  **都不构成发布理由**；每一版都要**用户单独点头**，一次同意只对那一版有效，不能沿用上一次。
- 准备就绪后智能体应当**停下来问**：「是否发布 vX.Y.Z？」，并列出待执行动作
  （打 tag / 发 Release / push `updates` 分支 / 推送清单），等用户答复再动。
- 智能体只负责：跑冒烟与打包、生成 `updates\*.json` 与签名、准备好待执行的命令；
  **不自行 push tag、不自行发 Release、不自行推 `updates` 分支**。
- 检查更新的自动行为：**每次启动最多检查一次**；没发现新版本就**停止本次会话的自动检查**
  （下次启动恢复）；发现新版本提示后同样不再重复检查，直到用户操作或重启。
- **`dist\` 只放最近 3 个发布版本的安装包**（2026-11-22 定规）。一个版本的四类产物
  （`PerfCapture-<v>\` 展开目录、`PerfCapture-<v>.zip`、`PerfCapture-Setup-<v>.exe`、
  `PerfCapture-Update-<v>.zip`）同进同出；
  第 4 个版本发布后，更早的版本从 `dist\` 清掉——需要回滚时按 tag 重新打包，或从 GitHub Release 取。
  由 `build\pack.ps1` 在打包末尾调用 `build\prune-dist.ps1 -Apply -Keep 3` 自动执行
  （可手动预览：不加 `-Apply` 只打印计划）。排序按**版本号**，不看时间戳；
  仓库里 `git add -f` 跟踪的 Setup exe 与之一致：只跟踪这 3 个，被清掉的那个随下次提交一并删除。
  注意这是**本地产物**规则，与 `updates` 分支保留 2 个版本（`push-updates.ps1 -KeepVersions`）相互独立。

## 版本号规则（务必照做）

`主.次.修补` 三段分别是什么、谁能动：

| 位 | 何时 +1 | 谁决定 |
|---|---|---|
| 主（数字 1） | 只有**大更新**才动 | **用户通知**，智能体不自行改 |
| 次（数字 2） | 加入**小型新功能**之后 | **用户通知**，智能体不自行改 |
| 修补（数字 3） | **每轮对话 +1**（修订、优化、补文档等不引入新内容的工作） | 智能体自动 +1 |

- **默认只动第三位**。前两位没有用户明确通知就保持不动，哪怕这轮确实加了功能。
- 三段都是十进制数字：`1.3.10` 合法且大于 `1.3.9`（不是 1.3.1.0）。
- 更新公告右侧的版本线只显示「主.次」，所以只有用户升第二位时才会多出一条线。
- 发版四处同步（冒烟钉住）：`VERSION`、`ui\index.html` 两处、`CHANGELOG.md` 顶部新段、
  `ui\js\updates-data.js` 数组最前一条 + `PerfUpdateVersions`。
- 反面教训：1.4.0 / 1.4.1 是智能体擅自升了第二位，已按本条合并回 **1.3 线**
  （1.3.8 / 1.3.9 / 1.3.10），别再犯。

## 仓库与交付（GitHub）

- `.gitignore` 已排除 `dist\`、`reports\`、`PerfCapture.settings.json`、`build\payload.zip`、日志与临时文件；
  **产物与个人数据不进仓库**。
- 二进制随仓库：`lib\`（WebView2 .NET 组件）、`tools\presentmon.exe`（MIT）、`assets\`（字体/图标）；
  替换时留意许可，并同步 `deps\deps.json` 的说明。
- 提交前跑 `tests\smoke.ps1` 与 `build\pack.ps1`（打包脚本的绝对路径审计会拦住个人路径泄漏）。
- 版本标签用 `v<完整版本号>`（如 `v1.3.10`），与 `VERSION` 文件一致。
- 检查更新的发布链路：`build\pack.ps1` 生成 `updates\*.json` 与签名 → `build\push-updates.ps1`
  把安装包与清单推到 **`updates` 分支**（jsDelivr / raw 都从这条分支取）→ 需要 Release 时再 `gh release create`。
  `push-updates.ps1` **不带 `-Yes` 只打印计划**，分支上只留最近 2 个版本的资产。
- **更新下载链路已按《内部资料\下载链路优化规划书.md》优化（B1/B2/B3/B5 = 2.2.41–2.2.44，B6 = 2.2.45，提交 `7209b9f`；B4 分段并发按条件未做）**：
  worker 两级实测选源（并发首字节 → 前 3 名各取样 ≤128 KB / 2 s，按预计总耗时排序）、
  代理/直连按 URL 并行竞速、6 s 窗口 <64 KB/s 慢源中途切换、206 续写校验 `Content-Range`、
  `setup` 与 `wrapper` 资产同池；探测零落盘，`.part.meta` 续传身份与 24 h 残留清理，看门狗 60 s。
  失败态 UI 展示每源 host / 路由 / 状态 / 首字节耗时 / 取样速率，并提供复制诊断信息与下载链接。
  `SampleBytes=0` 可关闭取样回退首字节排序，`SwitchWindowSec` 放大可关闭中途切换（回滚开关）。
- **Gitee 镜像（B6，默认关闭）**：`gitee.json` 的 `enabled=false`、`repoSlug=""`；开启后才在 `pack.ps1` /
  `70-Updates.ps1` 追加镜像附件与清单源（`gitee.com` 已在白名单，不新增域名）。
  `build\push-gitee.ps1` 默认预览、`-Apply` 才上传并逐字节校验，令牌只从环境变量 `GITEE_TOKEN` 读。
  未上传 Gitee；发布镜像需用户单独同意。
- `updates` 分支里的清单要 `.gitattributes: * -text`（关闭换行转换）：签名按**字节**算，
  LF→CRLF 会让验签失败；脚本提交前会自证分支 blob 字节与本地一致。
- **jsDelivr 不发 `.exe`**（实测 403 Forbidden，`.zip` 与 `.json` 正常 200）：清单里 `.exe` 的
  下载源必须从 `raw.githubusercontent.com` 起排，`pack.ps1` 已按类型生成，冒烟也钉住了。
- **推完必须整分支 purge jsDelivr**（`https://purge.jsdelivr.net/gh/<owner>/<repo>@main` 与 `@updates`）：
  只清单个文件会留下「清单已换新、`.sig` 还是旧」的错配，客户端验签必失败；
  `raw.githubusercontent.com` 另有约 3~5 分钟缓存，发布后立刻验证要等它过期。

## 边界

- 基础发行版不做注入方案、读写游戏内存、自动装驱动级组件；需要此类能力时走「扩展中心」，由用户 opt-in 自选
  （理念见下节「扩展中心」，尚未实现）。实时监控（1.5.0 批次 A）已上线进度条视图，
  只读系统遥测；1.5.0 批次 B 已加三种视图（进度条/曲线/混合）与浮窗（普通置顶窗口，非注入，独占全屏不可见）。
  CPU 温度／风扇等传感器组件由用户自行选择，不默认捆绑；实时 FPS 待批次 C。
- 不在没要求时动无关区域，不"顺手重构"。
- 不做自动点击 / 键鼠模拟的测试；安装向导点击流程由人走查。

## 扩展中心（理念，规划中尚未实现）

- **0 注入从「开发者硬约束」降为「面向用户的权衡」**：默认态零注入不变（不装扩展时行为与现版一致），
  但要更强能力时不再重复造轮子，改由扩展中心提供 opt-in 扩展，**是否注入由用户选择**。
  判断某项能力的去留：能否解决用户真实需求、收益是否大于风险，而非只用"是否注入"一刀切。
- **边界不变**：基础能力（FPS / 帧时间 / 1% Low / 报告）在零扩展下必须完整可用；默认安装包不捆绑注入组件、
  不静默装驱动；用户一键安装时只走软件内静默下载（带固定版本 + SHA-256 + 签名校验），安装器仅弹一次 UAC。
  托管扩展不设 Windows 开机自启，由 PerfCapture 启动时按需拉起；本机预装的同类软件一律无视，不探测/不复用/不结束。
  扩展须隔离进程运行、带来源标记、失败状态细分（未安装 / 未启用 / 不支持 / 读取失败 / 权限不足），
  不得统一写成「暂不可用」，不得用旧值冒充，不得放假开关；供应任一步失败必须回滚。
- **关闭优先于卸载**：每个扩展必须可随时一键关闭、关闭即刻完全消除影响（进程退出 / 撤销注入与 OSD / 断开 IPC /
  回退零注入基线），无需卸载或重启本工具；不得做"点了关闭仍在后台注入"的假开关。
- **RTSS 客观定性**：RTSS 功能强大、主流，帧数据准确，是亚秒级 FPS 优选源；仅极少数游戏（如终末地）误判关 DLSS，
  绝大多数游戏正常。文档与 UI 客观陈述兼容性并提供关闭兜底，不因少数案例否定其价值、不做劝退式强提示。
- **亚秒级 FPS 走扩展**：自研 ETW 消费者**不做**（2026-11-22 决定，连"备选扩展"形态也不保留），
  改由扩展中心的高频帧数据源提供（<100 ms）；只读取第三方已暴露的数据，不自己造事件消费者。
  同一次采集只能有一个数据源；扩展数据源与 PresentMon 的 ETW 会话互斥。
- 完整设计、UI 落地清单、实施批次、待写入措辞见 `内部资料\扩展中心规划书.md`（内部文档，永不上 GitHub）。
  批次 A（本文档修订）已完成；UI 与宿主实现为后续批次，未落盘代码。

## 验证

1. `tests\smoke.ps1` **源与 dist 各跑一次**，全绿。
2. `build\pack.ps1`：必需文件、绝对路径审计、体积都要过。
3. UI 改动用真 WebView2 探针（offscreen 表单 + `CreateAsync`）跑断言；CDP 必须泵消息等待
   （`while(-not $t.IsCompleted){DoEvents(); Sleep 25}`），**不能 `.Result`**。
4. 导出长图 / 提示窗 / 安装向导这类"看起来能用"的，必须回读像素与尺寸自证（1px 探针线是否仍占 1 列、
   文字是否溢出、颜色是否落在 tokens 里）。

## 数据口径与用户硬性规范（历次明确要求汇总 · 2026-11-30 落盘）

以下均为用户在不同批次反复强调、必须无条件遵守的口径；新增功能若违反，视为不合格：

1. **读不到就标 N/A + 原因，不许用 0 或空数组冒充"没问题"**（口径铁律）。
   `ok=false` 时只给 reason 与空 items；"查询失败"与"查成功但没有匹配事件"必须分开。
2. **不估算、不折算、不造假**：区间统计只累加有明细的天；整月可用月汇总精确补齐，
   其余标 `partial` 并如实提示，不按天数折算。传感器缺失就留空，不给离谱值。
3. **不把"同时发生"说成"因果"**：事件/指标同时出现只写"可能相关"，不写因果结论。
4. **隐私红线**：不记录远程 IP / 域名 / 端口明细；应用用量只落 PID→exe 路径与字节，不上传。
   进程网络采集项默认关，必须显式开启。
5. **默认态零变化**：新增可选项的默认状态由用户明确指定（当前：`netBackground=true`、`netAppUsage=true`，
   其余进程网络采集项等默认关），一旦关闭，行为必须与上一版完全一致；
   不允许"假开关"（点了关仍在跑）。
6. **用户数据不丢**：配置只做补缺迁移，不覆盖用户值；坏文件先改名留档再按空处理，
   绝不用空表覆盖历史；删除报告走回收站。
7. **每次改配置都要走完四段**：默认值 → 校验 → 白名单 → 老配置补缺，缺一段即不算完成。
   新增桥接命令必须同时改 `60-Capture.ps1` 的 `KnownCommands` 白名单与分发分支。
8. **发布前必须逐版单独征得用户同意**（见"发布决策"），智能体不得自行 push/tag/发 Release。
   一次同意只对该版有效。
9. **网络口径**：实时速率 = 网卡计数器差分；今日/区间/历史图按物理接口按日累计；
   连接视图只给快照不计字节；按进程统计与 L1 不同源，不相加、不互推，界面须带来源徽标。
10. **采集与实时互斥**：PresentMon ETW 会话全局唯一，同时只能一个消费者；
    同一次采集只能有一个帧数据源，不得混用，报告元数据须标注来源。
11. **提权链路**：先提权再抢单实例锁；引擎需提权才能跑，未提权时靠"源码抽真实块 + 合成数据"自证，
    不伪造引擎数值。
12. **验证纪律**：源与 dist 各跑一次冒烟；UI 改动必须真 WebView2 断言（不只看 `hidden`，
    要看 `getComputedStyle().display`）；新增带 `hidden` 的类选择器必须同步补 `[hidden]` 规则。

## 回滚

按批次回滚（一批一个版本号，锚点 1.1）：

1. 程序：换回 `dist\PerfCapture-<上一版>\`，或跑上一版安装包覆盖安装。
2. 卸载：`uninstall.exe /U /S` 只删程序与快捷方式，不动 `%LOCALAPPDATA%\PerfCapture`。
3. 数据：配置只做**补缺迁移**（不覆盖用户值），降级不用改数据；要清空就删配置文件与 `reports\`。
4. 代码：按批次文件清单回退，`VERSION` / `CHANGELOG.md` / `updates-data.js` 一起退。回滚后重跑冒烟与探针。

## 坑

- **`Add-Type` 编译的类型只在该 runspace 可见**：每轮新建 runspace 采样会让 `[PcMetrics]` 解析失败 →
  重新编译 → 静态状态归零、PDH 查询泄漏（表现为「频率永远读不到」+ 退出时 0xC0000005）。
  采样器必须**常驻一个 runspace**循环采样，结果用 `ConcurrentQueue` 回传给宿主计时器。
- **`PdhEnumObjectItemsW` 的长度单位是 WCHAR 个数**：`AllocHGlobal(isz)` 只给了一半字节，
  PDH 写入越界 → 堆损坏（0xC0000374，点开实时监控就闪退）。必须 `isz * 2`。
- 停止常驻采样线程要**协作式**：先置停止标志让循环自己 `break`，再 `EndInvoke`/`Dispose`；
  直接 `PS.Stop()` 可能打断原生调用，留下坏状态。


- `$env:TEMP` 可能是 8.3 短名（`YOUSOU~1`），路径比较前用 `[IO.Path]::GetFullPath()` 归一。
- PowerShell 单引号多行字符串里出现 `'` 会提前终止（`.querySelector('.x')` 改双引号）。
- **CDP 不能在 `WebMessageReceived` 回调里调**（必超时）→ `Queue-Export` + `Form.BeginInvoke`。
- 主界面是模态：`Visible=false`（`Hide()`/`SW_HIDE`）会让主循环结束、程序退出；最小化会让 CDP 挂住。
  藏窗口**只能用 `Opacity = 0`**。
- `ZipFile` 目录项可能用反斜杠，判断目录要 `entry.FullName.Replace('\\','/')`。
- 单实例：**先提权再抢锁**；`AbandonedMutexException` 的语义是"锁归你"，必须当作拿到。
- 导出长图的图表位图取**原 canvas**（`cloneNode` 不带位图）；拖动分割用按下时的尺寸做基准。
- **PresentMon 的 ETW 会话是全局互斥的**：实时监控（增量 tail）与正式采集不能并存；
  Start-Capture 里必须先停实时采样，否则引擎会先杀进程再抢会话，实时值会变成一串假的 0。
- PresentMon v2 的 CSV 列名是 FrameTime / CPUStartTime / DisplayedTime / SyncInterval / PresentFlags / AllowsTearing；
  **重复帧 = 两帧 DisplayedTime 相同**（同一上屏时刻），不要拿 PresentFlags 猜。
- 
vidia-smi --query-gpu= 只要有**一个**字段名不被识别就整条查询失败（例：clocks_throttle_reasons.display_clock_setting）。
  字段表必须实测，且写成「扩展查询失败 → 退回基础三项」，否则老驱动上连温度都采不到。
- Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor 单次约 0.28 s（33 实例），**不能 1 Hz**；
  现在 2 秒一采、中间秒沿用上一次的值。
- 实时 FPS 的取窗口规则：**只有这一轮真的解析出帧才结账并重启计时**；连续 2 秒无新帧才报 0。
  否则生产者一次写一批会让读数在 0 与真值之间交替。
- 1% Low 的「按秒口径」要求整秒桶 ≥5 个（10 秒采集只有 8 个桶），少于 5 就如实留空而不是给个离谱值。
- 未提权时**引擎跑不了**（Start-Process -Verb RunAs 只弹 UAC），所以引擎数值靠「从源码抽真实代码块 + 合成数据」
  自证（b40/b41/b42 模式），界面靠真 WebView2（#preview 是报告容器，不是 #reportBox）。
- Start-Job 会把参数**序列化成副本**（ConcurrentQueue / 共享 stop 标志都传不进去）；
  要共享就用 [PowerShell]::Create() + AddParameter（模块本身也是这么做的）。
- cmd 脚本里 `echo 1,2,3>>file` 的 3>> 会被当成**句柄 3 重定向**，一行都不写；写成 `echo 1,2,3 >>file`。
- **扩展数据源与 PresentMon 的 ETW 会话互斥**：启用扩展高频帧源后，实时监控不再起 PresentMon burst；
  同一次采集只能有一个数据源，不得混用，报告元数据须标注来源。