# 按需安装的配套技能

| 用在什么时候 | 选哪个 |
|---|---|
| 已经定位问题，要把证据交给后端、产品或测试 | [handoff-doc](handoff-doc/SKILL.md)：按接收人的下一步整理请求样例、待决项或复测步骤 |
| 准备打开业务页面复现或验收，需要确定工具和登录方式 | [browser-routing](browser-routing/SKILL.md)：按项目要求、会话和环境选浏览器；不包含浏览器客户端或登录脚本 |
| 修改采用本套约定的达梦项目表结构 | [sql-rule](sql-rule/SKILL.md)：核对 DDL 的字段单位、主键、索引、注释和审计列 |
| 需求或缺陷改完了，要按验收标准在真机上逐条验 | [selftest](selftest/SKILL.md)：起环境、造数据、五态验证、发现问题的分流处理，最后出自测报告 |
| 联调时想直接查企业微信里的群消息、单聊和文档 | [wxwork-read](wxwork-read/SKILL.md)：从本机企业微信取聊天记录，按会话或关键词查，免去手动复制 |
| 电脑卡、内存被忘关的开发服务吃掉 | [dev-service-cleanup](dev-service-cleanup/SKILL.md)：扫描本机的 dev server、watch、守护进程和闲置会话，按活跃度判断能不能关，确认后关闭并报告释放的内存 |

`handoff-doc`、`browser-routing`、`selftest` 是需求与缺陷闭环可调用的配套能力；`sql-rule` 只用于相应数据库项目。交接和 SQL 检查可以离线使用。`selftest` 不附带启动脚本、账号或凭据，需要项目自己的自测工具包，见它的说明。`wxwork-read` 仅 Windows 本机可用，需要企业微信已登录运行，脚本和隐私说明见[它的安装说明](wxwork-read/README.md)。需要生成产品 Excel 时准备本机电子表格工具；浏览器验收另需项目认可的浏览器连接及环境权限。

从**仓库根目录**在 PowerShell 运行以下示例；只装需要的名字。目标填当前宿主的技能根（例如 Claude Code 的 `~/.claude/skills`，或 Codex 的 `$CODEX_HOME/skills`）。

```powershell
$dest = Join-Path $HOME '.claude/skills'
New-Item -ItemType Directory -Force -Path $dest | Out-Null
foreach ($name in 'handoff-doc', 'browser-routing', 'sql-rule', 'selftest', 'wxwork-read', 'dev-service-cleanup') {
    $target = Join-Path $dest $name
    if (Test-Path -LiteralPath $target) { Write-Warning "已有安装，跳过：$target"; continue }
    Copy-Item -LiteralPath (Join-Path 'support-skills' $name) -Destination $target -Recurse
}
```
