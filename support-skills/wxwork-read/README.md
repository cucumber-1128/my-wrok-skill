# 企业微信聊天记录读取

联调时不用再手动复制群里的消息：脚本从本机企业微信取出聊天记录，按会话或关键词查询。也支持导出企业微信文档。

原数据库只读不写，不影响企业微信本身。解密结果和密钥只留在本机 `scripts/data/`，不随仓库分发。

## 环境要求

- Windows，企业微信 5.x 已登录并保持运行
- Python 3.10 以上
- `pycryptodome`（解密必需）；`python-calamine`、`python-docx` 只读文档时才需要
- 读企业微信文档另需 `bsk` 和一个已登录 `doc.weixin.qq.com` 的 Chrome

## 安装

把 `wxwork-read` 整个目录复制到宿主的技能根，例如 Claude Code：

```powershell
$dest = Join-Path $HOME '.claude/skills'
Copy-Item -LiteralPath .\support-skills\wxwork-read -Destination $dest -Recurse
```

然后安装依赖，进入技能目录双击 `scripts\install.bat`，或执行：

```bash
python -m pip install pycryptodome python-calamine python-docx
```

## 第一次运行

企业微信登录后，在技能目录执行：

```bash
python scripts/refresh.py
```

首次要从内存扫描密钥，约 1~2 分钟；之后每次 15 秒左右。脚本自动找到数据目录并写入 `scripts/config.json`。随后 `python scripts/wxread.py list` 能看到会话列表就说明通了。

数据目录探测失败时，手动把路径填到 `scripts/config.json` 的 `wxwork_db_dir`，格式 `C:\Users\<用户>\Documents\WXWork\<账号ID>\Data`。

## 常用命令

```bash
python scripts/wxread.py list --limit 30
python scripts/wxread.py read "群名关键词" --hours 24
python scripts/wxread.py search "关键词" --days 7
python scripts/wxread.py members "群名关键词"
python scripts/wxdoc.py read "文档标题" --sheet "工作表名"
```

## 常见问题

- **密钥失效或扫描不到**：企业微信重启会换密钥，重跑 `python scripts/refresh.py`，需要时加 `--keys`。
- **读不到刚发的消息**：重跑 `refresh.py`，WAL 里的新消息还没合并。
- **提示没有数据目录**：确认企业微信正在运行；自定义过存储位置时检查注册表 `HKCU\Software\Tencent\WXWork` 的 `DataLocationPath`，或直接手填 `config.json`。

## 来源

密钥扫描和解密部分取自 [Bryan-Cyf/WeChatDaily](https://github.com/Bryan-Cyf/WeChatDaily/tree/master/tools/wechat-decrypt)（上游 `ylytdeng/wechat-decrypt` 已被 DMCA 下架），针对企业微信 5.x 适配；WAL 合并与查询 CLI 为本仓库新增。
