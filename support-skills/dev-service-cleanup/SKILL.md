---
name: dev-service-cleanup
description: 清理电脑上忘关的开发服务（Windows，Claude Code、Codex、DSH 等所有 agent 通用）。扫描本机所有 dev server（vite/next/umi/webpack、Spring Boot、uvicorn/django 等）、watch 进程、Gradle 守护进程、自动化浏览器、孤儿 MCP 服务、闲置的 agent 会话、WSL/docker，按「有没有连接、CPU 忙不忙、代码多久没改、启动它的终端或 agent 还在不在、IDE 是否开着这个项目」判断能不能关：一定没用的直接关，拿不准的列给用户确认后再关。用户说「电脑好卡/内存满了/内存爆了/风扇狂转/看看我开了哪些服务/把没用的服务关了/清理下后台/node 进程太多/java 进程吃内存/哪个进程占内存」时使用，即使没提「服务」二字也用本技能。只想查某个端口被谁占用、要关掉某一个指定进程时不必走完整流程。
---

# 清理忘关的开发服务

用户并行开很多项目，前后端服务起了就忘关，内存越积越多。本技能：扫一遍 → 一定没用的直接关 → 拿不准的问用户 → 确认后关 → 报告释放了多少内存。

## 1. 扫描

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "<技能目录>\scripts\devsvc.ps1"
```

把 `<技能目录>` 换成本技能的安装路径；`pwsh` 和 Windows 自带的 `powershell` 都能跑，Git Bash 里用正斜杠或 `$USERPROFILE` 展开均可。约 5–10 秒，输出 JSON：

- `memory`：内存总量、空闲、占用百分比。
- `items[]`：每个服务一条（按进程树合并，`npm run dev` 和它拉起的 vite、esbuild 算一个）。关键字段：`verdict`（`kill` 可直接关 / `ask` 问用户 / `keep` 在用）、`reasons`（判定理由，英文，转述成中文）、`label`、`project`、`ports`、`memMB`、`lastEditH`（代码多少小时没改）、`ageH`（运行了多久）、`owner`（谁启动的；`orphan` 表示启动它的终端或 agent 已经退出）、`conns`/`connFrom`（当前谁连着它）、`ideWindow`、`id`（关闭时用）。
- `otherMemory`：非开发类的内存大户（微信、浏览器等），只做说明，**不关**。

阈值可调：`-ActiveHours 2`（多久内改过代码算在开发）、`-StaleHours 24`（多久没改算放弃）、`-OrphanStaleHours 6`（启动方已退出时的放宽阈值）、`-YoungHours 1`（刚启动多久内不碰）。

## 2. 判定规则（向用户解释时用）

| 判定 | 条件 |
|---|---|
| 在用 `keep` | 有连接（浏览器开着页面的热更新连接、前端代理连着后端）、最近几分钟有请求、CPU 在忙、2 小时内改过代码、启动不到 1 小时、端口写在正在开发的项目的代理配置里、是本会话自己起的 |
| 一定没用 `kill` | 没连接、CPU 闲，并且满足其一：代码 24 小时没改；启动它的终端或 agent 已退出且代码 6 小时没改；所属 agent 会话已退出的孤儿 MCP；闲着的 Gradle/Kotlin 守护进程（下次构建会自动再起）；启动方已退出的无头自动化浏览器 |
| 拿不准 `ask` | 代码 2–24 小时没改；IDE 窗口正开着这个项目；另有 agent 会话开在这个项目上；带调试参数；开机自启；数据库和中间件；看得见窗口的自动化浏览器；闲置的 agent 会话；WSL、docker 容器；`selftest-gateway`（`multi-app-gateway.mjs` / `local-demo-gateway` / `lan-demo-gateway` / `mux-proxy.mjs` 自测反向代理网关，可能正共享给后端或待复测） |

一句话类比给用户：dev server 就像没关的浏览器标签，挂着不用也一直占内存；有没有「连接」就是看还有没有页面在用它。

## 3. 直接关 kill 条

先扫一眼每条 kill：`label`、`project`、`cmd` 看着确实是开发服务才关；像用户自己常驻的小工具（代理、隧道、机器人）及 `selftest-gateway`（脚本已硬编码绝不自动 `kill`，进入 `ask` 时会连同 `/__selftest/health` 挂载信息与端口一起呈现给用户确认）。然后：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "<技能目录>\scripts\devsvc.ps1" -Stop "<id1>,<id2>"
```

`id` 形如 `pid@启动时间`，脚本会核对进程还是原来那个、不属于当前会话、不是终端/IDE/应用本体，再连同子进程一起关，返回每条结果和释放的内存。距离扫描超过 10 分钟就先重扫。

## 4. 问 ask 条

一次问完，不要一条一条来回。每条给出：服务、项目、端口、代码多久没改、运行了多久、占多少内存、拿不准的原因，再加一列「建议」（你的判断：倾向关 / 倾向留，一句理由）。

- 能用多选提问工具且不超过 4 条：用它，选项写「关掉 xx（项目名·端口）」。
- 否则出编号表，请用户回「全关」「1,3,5」或「都不关」。
- **agent 会话**合成一行说：「N 个会话闲置，共占约 X G（最久 X 小时没用）」，列出各自目录和闲置时长（`lastUsedH` 取自会话记录里最后一条消息的时间）。每个 Claude 桌面会话连同它的 MCP 服务约 1 G。不要杀会话进程：Claude 桌面会话请用户在侧边栏归档，归档会结束会话进程；手里有会话管理工具（`list_sessions` / `archive_session`）时，按「目录 + 最后活动时间」对上会话标题再列给用户，确认后代为归档。终端里的 CLI 会话请用户自己退出。用户明确说「直接杀」才用 `-Stop`。
- **数据库/中间件**（redis、mysql、postgres、nacos 等）：强杀可能要在下次启动时做恢复，优先优雅关闭（如 `redis-cli -p <端口> shutdown`），或请用户自己关；用户说可以强杀再 `-Stop`。
- **WSL**：`-Stop wsl` 等于 `wsl --shutdown`，里面的 docker 和服务会全部停掉，问的时候说清楚。docker 容器用 `-Stop docker:<容器名>`。

用户确认后按第 3 步关，关完再扫一次，用新的 `memory` 报告前后对比。

## 5. 汇报格式

```
内存：已用 82%（空闲 7.1G）→ 关完已用 64%（空闲 14.3G）

已关闭 3 个，释放约 1.9G：
- vite · D:\work\saas-monorepo · 5173 · 代码 3 天没动，启动它的终端已关
- 孤儿 MCP × 6（会话已退出）

需要你确认：
| # | 服务 | 项目 | 端口 | 代码多久没改 | 运行了 | 内存 | 拿不准的原因 | 建议 |

另有 4 个在用，没动：xx（浏览器开着）、xx（20 分钟前改过）……
```

`keep` 条不逐条展开，一行带过。`otherMemory` 里如果有特别大的非开发程序，提一句就行。

## 注意

- 只关扫描结果里的条目；扫描没列出的进程（微信、浏览器、代理隧道等）一律不碰。
- 每次扫描都会把「是否活跃」记到 `%LOCALAPPDATA%\dev-service-cleanup\activity.json`，一天里多扫几次，「观察了 X 小时从没活跃过」这类判断就越准。
- 脚本只支持 Windows。在 macOS/Linux 上用 `lsof -iTCP -sTCP:LISTEN -P` 和 `ps -o pid,lstart,command` 按同样的规则手工判断。
