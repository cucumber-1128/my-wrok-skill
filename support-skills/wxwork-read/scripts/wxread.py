"""Read decrypted Enterprise WeChat (WXWork 5.x) messages.

Usage:
  python wxread.py list [--days N] [--limit N]
  python wxread.py read "<conversation name or id>" [--hours N] [--limit N] [--since "YYYY-MM-DD HH:MM"]
  python wxread.py search "<keyword>" [--days N] [--conv "<conversation>"] [--limit N]
  python wxread.py members "<conversation name or id>"

Data dir: <script dir>/data (decrypted DBs), or WXWORK_DEC_DIR env var.
"""
import argparse
import json
import os
import re
import sqlite3
import sys
from datetime import datetime, timedelta

if sys.platform == "win32" and hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

BASE = os.path.dirname(os.path.abspath(__file__))
DATA = os.environ.get("WXWORK_DEC_DIR") or os.path.join(BASE, "data")

MSG_TYPES = {
    0: "文本", 2: "文本", 4: "图片", 7: "语音", 13: "链接", 14: "图片",
    15: "文件", 20: "视频", 22: "视频", 23: "视频", 29: "图片", 31: "文章",
    38: "应用", 40: "通话", 80: "告警", 101: "文件", 123: "图片", 145: "审批",
    503: "状态", 570: "文档", 579: "文件", 580: "会议", 1001: "群名变更",
    1002: "系统", 1011: "会议", 1018: "通话", 1022: "系统", 1073: "系统",
}
TEXT_TYPES = {0, 2}


def connect(name):
    path = os.path.join(DATA, name)
    if not os.path.exists(path):
        sys.exit(f"缺少解密数据库: {path}\n先运行 refresh.py 更新。")
    con = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=5)
    return con


def _read_varint(data, pos):
    value = 0
    shift = 0
    while pos < len(data) and shift < 64:
        b = data[pos]
        pos += 1
        value |= (b & 0x7F) << shift
        if not (b & 0x80):
            return value, pos
        shift += 7
    raise ValueError("bad varint")


def _clean_text(text):
    text = "".join(
        ch if ch in "\n\t" or (ch.isprintable() and ch not in "\x0b\x0c") else " "
        for ch in text
    )
    text = re.sub(r"[ \t]+", " ", text)
    text = re.sub(r"\n{3,}", "\n\n", text)
    return text.strip()


def _looks_like_plain_text(data, text):
    if not text:
        return False
    control = sum(1 for b in data if b < 32 and b not in (9, 10, 13))
    if control / max(len(data), 1) > 0.08:
        return False
    printable = sum(1 for ch in text if ch.isprintable() or ch in "\n\t")
    return printable / max(len(text), 1) > 0.9


def _decode_text_segment(segment):
    if not segment or b"\x00" in segment:
        return None
    try:
        text = segment.decode("utf-8")
    except UnicodeDecodeError:
        return None
    text = _clean_text(text)
    if len(text) < 2 or re.fullmatch(r"[0-9a-fA-F]{32,}", text):
        return None
    printable = sum(1 for ch in text if ch.isprintable() or ch in "\n\t")
    if printable / max(len(text), 1) < 0.9:
        return None
    return text


def _iter_fields(data):
    """Yield (field_no, wire_type, value) for one protobuf message level."""
    pos = 0
    while pos < len(data):
        tag, pos = _read_varint(data, pos)
        if tag == 0:
            return
        no, wire = tag >> 3, tag & 7
        if wire == 0:
            value, pos = _read_varint(data, pos)
            yield no, wire, value
        elif wire == 1:
            yield no, wire, data[pos:pos + 8]
            pos += 8
        elif wire == 2:
            length, pos = _read_varint(data, pos)
            if length < 0 or pos + length > len(data):
                return
            yield no, wire, data[pos:pos + length]
            pos += length
        elif wire == 5:
            yield no, wire, data[pos:pos + 4]
            pos += 4
        else:
            return


def _body_text(seg):
    """Extract the visible body from a text block payload."""
    if not seg:
        return ""
    try:
        fields = list(_iter_fields(seg))
    except Exception:
        fields = []
    if fields:
        no, wire, value = fields[0]
        if no == 1 and wire == 2:
            text = _decode_text_segment(value)
            if text:
                return text
        if no == 1 and wire == 0 and len(fields) > 1:
            no2, wire2, value2 = fields[1]
            if no2 == 1 and wire2 == 2:
                text = _decode_text_segment(value2)
                if text:
                    return text
    if seg.startswith(b"\n"):
        try:
            length, pos = _read_varint(seg, 1)
            text = _decode_text_segment(seg[pos:pos + length])
            if text:
                return text
        except Exception:
            pass
    return ""


def tidy_quote(text):
    """Turn `"quoted"\n------\n` blocks into a readable [引用] line."""
    m = re.match(r'^"(.+?)"\n-{3,}[ \t]*\n?(.*)$', text, re.S)
    if not m:
        return text
    quoted = re.sub(r"\s+", " ", m.group(1)).strip()
    rest = m.group(2).strip()
    out = f"[引用] {quoted}"
    if rest:
        out += f"\n{rest}"
    return out


def decode_message(raw):
    """Decode a WXWork text message: take block 1 (body), skip quote/@ blocks."""
    if raw is None:
        return ""
    if isinstance(raw, str):
        return _clean_text(raw)
    data = bytes(raw)
    if not data:
        return ""
    try:
        top = list(_iter_fields(data))
    except Exception:
        top = []
    for no, wire, block in top:
        if no != 1 or wire != 2:
            continue
        try:
            inner = list(_iter_fields(block))
        except Exception:
            continue
        if not inner:
            continue
        kind_no, kind_wire, kind_value = inner[0]
        if kind_no != 1 or kind_wire != 0 or kind_value != 0 or len(inner) < 2:
            continue  # quote / mention block
        _, w2, f2 = inner[1]
        if w2 != 2:
            continue
        text = _body_text(f2)
        if text:
            return tidy_quote(text)
        return "[引用消息]"
    return decode_content(data)


def _parse_protobuf_strings(data, depth=0):
    if depth > 4 or not data:
        return []
    pos = 0
    out = []
    fields = 0
    try:
        while pos < len(data):
            tag, pos = _read_varint(data, pos)
            if tag == 0:
                return []
            wire = tag & 7
            fields += 1
            if wire == 0:
                _, pos = _read_varint(data, pos)
            elif wire == 1:
                pos += 8
            elif wire == 5:
                pos += 4
            elif wire == 2:
                length, pos = _read_varint(data, pos)
                if length < 0 or pos + length > len(data):
                    return []
                segment = data[pos:pos + length]
                pos += length
                text = _decode_text_segment(segment)
                if text:
                    out.append(text)
                else:
                    out.extend(_parse_protobuf_strings(segment, depth + 1))
            else:
                return []
    except Exception:
        return []
    return out if fields else []


def decode_content(raw):
    if raw is None:
        return ""
    if isinstance(raw, str):
        return _clean_text(raw)
    data = bytes(raw)
    if not data:
        return ""
    try:
        plain = data.decode("utf-8")
        if _looks_like_plain_text(data, plain):
            return _clean_text(plain)
    except UnicodeDecodeError:
        pass
    texts = []
    seen = set()
    for value in _parse_protobuf_strings(data):
        value = _clean_text(value)
        if value and value not in seen:
            seen.add(value)
            texts.append(value)
    return "\n".join(texts[:12])


def fmt_ts(ts):
    try:
        ts = int(ts or 0)
    except (TypeError, ValueError):
        ts = 0
    if ts <= 0:
        return ""
    if ts > 20_000_000_000:
        ts = ts / 1000
    return datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M:%S")


def short_ts(ts):
    try:
        ts = int(ts or 0)
    except (TypeError, ValueError):
        return ""
    return datetime.fromtimestamp(ts).strftime("%m-%d %H:%M")


def display_text(content_type, raw):
    ctype = int(content_type or 0)
    if ctype in TEXT_TYPES:
        return decode_message(raw)
    text = decode_content(raw)
    label = MSG_TYPES.get(ctype, f"类型{content_type}")
    first = text.split("\n")[0][:160] if text else ""
    if "tpdownloadmedia" in first or "mmhead" in first or first.startswith("http"):
        first = "（微信附件，需在客户端查看）" if ctype in (4, 14, 15, 101) else first[:80]
    return f"[{label}] {first}".strip()


class Store:
    def __init__(self):
        self.session = connect("session.db")
        self.message = connect("message.db")
        self.user = connect("user.db")
        self._names = {}
        self._conv_users = {}

    def close(self):
        for con in (self.session, self.message, self.user):
            con.close()

    def display_name(self, uid):
        uid = int(uid)
        if uid not in self._names:
            row = self.user.execute("select name, real_name from user_table where id=?", (uid,)).fetchone()
            self._names[uid] = (row[0] or row[1]) if row else None
        return self._names[uid]

    def conversations(self, days=None):
        sql = "select id, name, roomname_remark, last_message_time from conversation_table"
        rows = self.session.execute(sql).fetchall()
        out = []
        cutoff = 0
        if days:
            cutoff = (datetime.now() - timedelta(days=days)).timestamp()
        for cid, name, remark, last in rows:
            if cutoff and (last or 0) < cutoff:
                continue
            out.append({
                "id": cid,
                "name": name or remark or cid,
                "remark": remark or "",
                "last": last or 0,
            })
        out.sort(key=lambda c: c["last"], reverse=True)
        return out

    def resolve(self, query):
        query = query.strip()
        convs = self.conversations()
        exact = [c for c in convs if c["id"] == query]
        if exact:
            return exact[0]
        q = query.lower()
        hits = [c for c in convs if q in (c["name"] or "").lower() or q in (c["remark"] or "").lower()]
        if not hits:
            return None
        if len(hits) == 1:
            return hits[0]
        hits.sort(key=lambda c: c["last"], reverse=True)
        print(f"“{query}”匹配到 {len(hits)} 个会话，按最近活跃取第一个：")
        for c in hits[:8]:
            print(f"  {c['id']}\t{c['name']}")
        return hits[0]

    def conv_nicknames(self, conv_id):
        if conv_id not in self._conv_users:
            rows = self.session.execute(
                "select user_id, nick_name from conversation_user_table where conversation_id=?",
                (conv_id,),
            ).fetchall()
            self._conv_users[conv_id] = {int(u): (n or "") for u, n in rows}
        return self._conv_users[conv_id]

    def sender_label(self, conv_id, uid):
        nick = self.conv_nicknames(conv_id).get(int(uid), "")
        name = self.display_name(uid)
        return nick or name or str(uid)

    def messages(self, conv_id, since_ts=0, limit=300, keyword=None, asc=True):
        sql = (
            "select message_id, sender_id, content_type, send_time, content "
            "from message_table where conversation_id=? and send_time>=? "
        )
        params = [conv_id, int(since_ts)]
        sql += "order by send_time desc, message_id desc"
        rows = self.message.execute(sql, params).fetchall()
        out = []
        for mid, sender, ctype, ts, content in rows:
            text = display_text(ctype, content)
            if keyword and keyword.lower() not in text.lower():
                continue
            out.append({
                "id": mid, "sender_id": int(sender or 0), "type": int(ctype or 0),
                "time": int(ts or 0), "text": text,
            })
            if len(out) >= limit:
                break
        if asc:
            out.reverse()
        return out


def cmd_list(store, args):
    convs = store.conversations(days=args.days)[: args.limit]
    print(f"最近 {len(convs)} 个会话：")
    for c in convs:
        kind = "群聊" if c["id"].startswith("R:") else ("单聊" if c["id"].startswith("S:") else "其他")
        print(f"{short_ts(c['last'])}\t{kind}\t{c['name']}\t{c['id']}")


def cmd_read(store, args):
    conv = store.resolve(args.conversation)
    if not conv:
        sys.exit(f"没有找到匹配“{args.conversation}”的会话，用 list 查看。")
    if args.since:
        since = datetime.strptime(args.since, "%Y-%m-%d %H:%M").timestamp()
    else:
        since = (datetime.now() - timedelta(hours=args.hours)).timestamp()
    msgs = store.messages(conv["id"], since_ts=since, limit=args.limit)
    print(f"# {conv['name']} ({conv['id']}) 共 {len(msgs)} 条")
    for m in msgs:
        who = store.sender_label(conv["id"], m["sender_id"])
        print(f"[{short_ts(m['time'])}] {who}: {m['text']}")


def cmd_search(store, args):
    since = (datetime.now() - timedelta(days=args.days)).timestamp()
    convs = store.conversations()
    if args.conv:
        target = store.resolve(args.conv)
        if not target:
            sys.exit(f"没有找到匹配“{args.conv}”的会话。")
        convs = [target]
    hits = 0
    for conv in convs:
        if (conv["last"] or 0) < since:
            continue
        msgs = store.messages(conv["id"], since_ts=since, limit=20000, keyword=args.keyword)
        for m in msgs:
            who = store.sender_label(conv["id"], m["sender_id"])
            print(f"[{short_ts(m['time'])}] {conv['name']} / {who}: {m['text']}")
            hits += 1
            if hits >= args.limit:
                print(f"（已到上限 {args.limit} 条）")
                return
    if not hits:
        print(f"最近 {args.days} 天没有匹配“{args.keyword}”的消息。")


def cmd_docs(store, args):
    import sqlite3 as _sql
    path = os.path.join(DATA, "tencent_doc_list.db")
    if not os.path.exists(path):
        sys.exit("缺少 tencent_doc_list.db，先运行 refresh.py")
    con = _sql.connect(f"file:{path}?mode=ro", uri=True)
    cutoff = (datetime.now() - timedelta(days=args.days)).timestamp() if args.days else 0
    rows = con.execute(
        "select title, modify_time, open_by_url, doc_mail_url from tencent_doc_recent_view_list_v11"
    ).fetchall()
    con.close()
    items = []
    for title, mt, url, mail in rows:
        if cutoff and (mt or 0) < cutoff:
            continue
        if args.search and args.search.lower() not in (title or "").lower():
            continue
        link = url or mail or ""
        kind = "表格"
        if "/word/" in link or "txdoc/word" in link:
            kind = "文档"
        elif "/smartsheet/" in link:
            kind = "智能表格"
        elif "/slide/" in link or "txdoc/ppt" in link:
            kind = "幻灯片"
        items.append((mt or 0, title, kind, link))
    items.sort(reverse=True)
    print(f"共 {len(items)} 个文档：")
    for mt, title, kind, link in items[: args.limit]:
        print(f"{short_ts(mt)}	{kind}	{title}	{link}")


def cmd_members(store, args):
    conv = store.resolve(args.conversation)
    if not conv:
        sys.exit(f"没有找到匹配“{args.conversation}”的会话。")
    names = []
    for uid in store.conv_nicknames(conv["id"]):
        names.append(store.sender_label(conv["id"], uid))
    print(f"{conv['name']}: " + "、".join(sorted(set(names))))


def main():
    ap = argparse.ArgumentParser(description="Read Enterprise WeChat messages")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("list", help="列出会话")
    p.add_argument("--days", type=int, default=None)
    p.add_argument("--limit", type=int, default=40)
    p.set_defaults(func=cmd_list)

    p = sub.add_parser("read", help="读某个会话")
    p.add_argument("conversation")
    p.add_argument("--hours", type=float, default=24)
    p.add_argument("--since", help='"YYYY-MM-DD HH:MM"')
    p.add_argument("--limit", type=int, default=300)
    p.set_defaults(func=cmd_read)

    p = sub.add_parser("search", help="按关键词搜消息")
    p.add_argument("keyword")
    p.add_argument("--days", type=int, default=7)
    p.add_argument("--conv", help="限定会话名")
    p.add_argument("--limit", type=int, default=60)
    p.set_defaults(func=cmd_search)

    p = sub.add_parser("docs", help="列出企业微信文档")
    p.add_argument("--days", type=int, default=None)
    p.add_argument("--limit", type=int, default=50)
    p.add_argument("--search", help="按标题关键词过滤")
    p.set_defaults(func=cmd_docs)

    p = sub.add_parser("members", help="列出会话成员")
    p.add_argument("conversation")
    p.set_defaults(func=cmd_members)

    args = ap.parse_args()
    store = Store()
    try:
        args.func(store, args)
    finally:
        store.close()


if __name__ == "__main__":
    main()
