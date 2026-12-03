---
name: wxwork-read
description: 读取本机企业微信 5.x 的聊天记录（群聊、单聊、历史消息），联调时直接拿到群里说的接口、字段、报错和排期，不用手动复制粘贴；也能导出企业微信文档。用户说「看下企微群里怎么说的」「读一下企业微信聊天记录」「查一下某条消息」「读一下企微文档」时使用。仅 Windows 本机、企业微信已登录并运行时可用。
---

# 企业微信聊天记录读取

企业微信把聊天记录存在加密 SQLite 里，密钥在运行中的 `WXWork.exe` 进程内存中。这套脚本从内存取出密钥，解密一份只读副本到 `scripts/data/`，再按会话或关键词查询。原数据库只读不写，不影响企业微信本身。

脚本都在本技能的 `scripts/` 目录，下文用 `scripts/` 指代该目录的绝对路径。

## 先刷新

企业微信必须已登录并保持运行：

```bash
python scripts/refresh.py
```

正常约 15 秒。企业微信重启过或提示密钥失效时加 `--keys`，会重新扫描进程内存，约 1.5 分钟。首次运行自动探测数据目录（读注册表 `DataLocationPath`，回退到 `文档\WXWork`）并写入 `scripts/config.json`；多个账号时选最近活跃的那个。

报 `WXWork.exe 未运行` 时，让用户先打开并登录企业微信。

## 查询

```bash
# 最近的会话
python scripts/wxread.py list --limit 30

# 读某个群或单聊，群名写一部分即可
python scripts/wxread.py read "群名关键词" --hours 24
python scripts/wxread.py read "群名" --since "2026-12-03 09:00" --limit 500

# 按关键词搜（默认 7 天，可限定会话）
python scripts/wxread.py search "字段名称" --days 7
python scripts/wxread.py search "报错" --days 2 --conv "保利生产"

# 群成员
python scripts/wxread.py members "群名关键词"
```

输出格式 `[12-03 15:11] 发送人: 内容`。图片和文件只给名称（`[图片] 文件名`），内容要在企微客户端里看。群名模糊匹配到多个时，工具列出候选并取最近活跃的；不确定就先 `list` 看准确名字。

## 企业微信文档

文档正文在服务端，本地只有标题、链接和修改时间。读取靠用户已登录的 Chrome（bsk 驱动），扫一次码长期复用。

```bash
python scripts/wxdoc.py status          # 登录态失效时才需要用户扫码
python scripts/wxdoc.py list --days 7
python scripts/wxdoc.py read "文档标题" --sheet "工作表名" --max-rows 100
python scripts/wxdoc.py sheets "文档标题"
python scripts/wxdoc.py export "文档标题" --type docx
```

表格导出 xlsx、文档导出 docx，解析后输出纯文本，导出文件归档在 `scripts/docs/`。导出偶尔触发腾讯文档的滑块验证：提示用户在浏览器里拖滑块，然后重跑，不要反复重试。没有 `bsk` 时这部分不可用，不影响聊天记录。

## 注意

- 聊天记录属私人数据：只为回应用户当前问题读取，不要把导出内容写进业务仓库、提交到 git 或发给外部服务。
- 读不到刚发的消息，先重跑 `refresh.py`：企业微信用 WAL 增量写盘，旧快照不含最近几分钟。
- 企业微信大版本升级后如果解密失败，是工具与新版内存结构不匹配，需要更新脚本，不要反复重试。
