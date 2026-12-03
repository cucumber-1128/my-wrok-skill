"""Read Enterprise WeChat (Tencent Docs) documents via the logged-in Chrome.

Uses bsk (browser-skill) to drive the user's already-logged-in Chrome:
export the document from the page, then parse the exported file locally.

Usage:
  python wxdoc.py list [--days N] [--search 关键词]
  python wxdoc.py export "<url or title keyword>" [--type xlsx|csv|zip|png]
  python wxdoc.py read "<url or title keyword>" [--sheet 名称] [--max-rows N]
  python wxdoc.py sheets "<url or title keyword>"
"""
import argparse
import glob
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
from datetime import datetime, timedelta

if sys.platform == "win32" and hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

BASE = os.path.dirname(os.path.abspath(__file__))
DATA = os.environ.get("WXWORK_DEC_DIR") or os.path.join(BASE, "data")


def downloads_dir():
    out = subprocess.run(
        ["powershell", "-NoProfile", "-Command",
         "(Get-ItemProperty 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\User Shell Folders').'{374DE290-123F-4565-9164-39C4925E467B}'"],
        capture_output=True, text=True,
    ).stdout.strip()
    return out or os.path.join(os.path.expanduser("~"), "Downloads")


def run_bsk(*args, timeout=180):
    r = subprocess.run(["bsk", *args], capture_output=True, encoding="utf-8",
                       errors="replace", timeout=timeout)
    return (r.stdout or "") + (r.stderr or "")


def parse_refs(text):
    refs = []
    for line in text.splitlines():
        m = re.search(r'@(\w+)\s+(\w+)\s+"([^"]*)"', line)
        if m:
            refs.append((m.group(1), m.group(2), m.group(3)))
    return refs


def find_ref(refs, wanted, kind=None):
    for ref, k, t in refs:
        if t == wanted and (kind is None or k == kind):
            return ref
    for ref, k, t in refs:
        if wanted in t and (kind is None or k == kind):
            return ref
    return None


def check_captcha(text):
    if "tcaptcha" in text or "安全验证" in text or "拖动下方滑块" in text:
        raise RuntimeError(
            "腾讯文档弹出了滑块验证。请在 Chrome 里手动完成验证；"
            "如果验证图片加载失败，等 10-30 分钟后再试。同一登录态不需要重新扫码。")


def step_click(ref):
    out = run_bsk("step", "--action", "click", "--params", json.dumps({"ref": ref}))
    if '"ok": true' in out:
        return out
    if "target_detached" in out:
        time.sleep(2)
        out2 = run_bsk("sync")
        refs = parse_refs(out2)
        out = run_bsk("step", "--action", "click", "--params", json.dumps({"ref": ref}))
        if '"ok": true' in out:
            return out
    raise RuntimeError(f"点击 {ref} 失败：{out[:500]}")
    return out


def lookup_doc(query):
    """Resolve a URL or a title keyword to a document URL."""
    if query.startswith("http"):
        return query
    path = os.path.join(DATA, "tencent_doc_list.db")
    if not os.path.exists(path):
        raise RuntimeError("缺少 tencent_doc_list.db，先运行 refresh.py")
    con = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    rows = con.execute(
        "select title, open_by_url, doc_mail_url from tencent_doc_recent_view_list_v11"
    ).fetchall()
    con.close()
    hits = [r for r in rows if query.lower() in (r[0] or "").lower()]
    if not hits:
        raise RuntimeError(f"没有找到标题包含“{query}”的文档，用 list 查看。")
    hits.sort(key=lambda r: len(r[0] or ""))
    title = hits[0][0]
    if len(hits) > 1:
        print(f"匹配到 {len(hits)} 个文档，取“{title}”：")
        for r in hits[:8]:
            print("  " + (r[0] or ""))
    return hits[0][1] or hits[0][2]


def export(url, kind):
    start = time.time()
    out = run_bsk("open", url)
    if out.lstrip().startswith("error"):
        run_bsk("close")
        out = run_bsk("open", url)
    time.sleep(5)
    out = run_bsk("sync")
    check_captcha(out)
    refs = parse_refs(out)
    for _ in range(40):
        refs = parse_refs(out)
        if find_ref(refs, "企业微信扫码登录") or find_ref(refs, "企业身份登录"):
            raise RuntimeError("文档登录态已失效，请先在 Chrome 里扫码登录 doc.weixin.qq.com。")
        if find_ref(refs, "按钮:文件操作") or find_ref(refs, "file"):
            break
        time.sleep(1.5)
        out = run_bsk("sync")
    ref = find_ref(refs, "按钮:文件操作") or find_ref(refs, "file")
    if not ref:
        raise RuntimeError("页面上没找到文件菜单，可能不是文档页面或加载未完成。")
    step_click(ref)

    out = run_bsk("sync")
    check_captcha(out)
    refs = parse_refs(out)
    ref = find_ref(refs, "导出", kind="menuitem") or find_ref(refs, "导出为", kind="menuitem")
    if not ref:
        raise RuntimeError("没有找到“导出”菜单。")
    step_click(ref)

    out = run_bsk("sync")
    refs = parse_refs(out)
    wanted = {
        "xlsx": "本地Excel表格 (.xlsx)",
        "zip": "本地Excel表格和图片 (.zip)",
        "csv": "本地CSV文件 (.csv, 当前工作表)",
        "png": "图片 (.png)",
        "docx": "本地Word文档(.docx)",
        "pdf": "PDF",
    }[kind]
    ref = find_ref(refs, wanted, kind="menuitem")
    if not ref:
        raise RuntimeError(f"没有找到导出项“{wanted}”，当前可用：" +
                           ", ".join(t for _, k, t in refs if k == "menuitem"))
    step_click(ref)

    check = run_bsk("sync")
    check_captcha(check)

    dl = downloads_dir()
    ext = "." + kind
    for _ in range(120):
        time.sleep(1)
        files = [p for p in glob.glob(os.path.join(dl, "*" + ext))
                 if os.path.getmtime(p) >= start - 2]
        if files:
            files.sort(key=os.path.getmtime, reverse=True)
            p = files[0]
            s1 = os.path.getsize(p)
            time.sleep(2)
            if os.path.getsize(p) == s1:
                docs_dir = os.path.join(BASE, "docs")
                os.makedirs(docs_dir, exist_ok=True)
                stem = os.path.splitext(os.path.basename(p))[0]
                dest = os.path.join(docs_dir, f"{stem}_{time.strftime('%Y%m%d_%H%M%S')}{ext}")
                for _ in range(10):
                    try:
                        os.replace(p, dest)
                        print(f"已导出: {dest}")
                        return dest
                    except OSError:
                        time.sleep(1)
                print(f"已导出: {p}")
                return p
    raise RuntimeError(f"等待下载超时，检查 {dl} 下是否有文件。")


def guess_kind(url):
    if "/doc/" in url or "/txdoc/word" in url or "/document/" in url:
        return "docx"
    if "/slide/" in url or "/txdoc/ppt" in url:
        return "pdf"
    return "xlsx"


def read_docx(path, max_paragraphs=400):
    from docx import Document
    doc = Document(path)
    out = []
    for para in doc.paragraphs:
        t = para.text.strip()
        if t:
            out.append(t)
        if len(out) >= max_paragraphs:
            break
    for i, table in enumerate(doc.tables):
        if len(out) >= max_paragraphs:
            break
        out.append(f"[表格 {i + 1}]")
        for row in table.rows[:60]:
            cells = [c.text.strip().replace("\n", " ") for c in row.cells]
            while cells and cells[-1] == "":
                cells.pop()
            if any(cells):
                out.append("\t".join(cells))
    return "\n".join(out)


def load_workbook(path):
    from python_calamine import CalamineWorkbook
    wb = CalamineWorkbook.from_path(path)
    return wb


def cmd_status(args):
    out = run_bsk("open", "https://doc.weixin.qq.com/")
    if out.lstrip().startswith("error"):
        run_bsk("close")
        out = run_bsk("open", "https://doc.weixin.qq.com/")
    time.sleep(4)
    out = run_bsk("sync")
    if "企业身份登录" in out or "扫码登录" in out or "请使用企业微信扫描" in out:
        print("未登录：请在 Chrome 页面里用企业微信扫码一次，之后会一直复用这个登录态。")
        sys.exit(1)
    print("登录态有效，不需要扫码。")


def cmd_list(args):
    path = os.path.join(DATA, "tencent_doc_list.db")
    if not os.path.exists(path):
        sys.exit("缺少 tencent_doc_list.db，先运行 refresh.py")
    con = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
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
        items.append((mt or 0, title or "", url or mail or ""))
    items.sort(reverse=True)
    print(f"共 {len(items)} 个文档：")
    for mt, title, link in items[: args.limit]:
        print(f"{datetime.fromtimestamp(mt).strftime('%m-%d %H:%M')}\t{title}\t{link}")


def cmd_export(args):
    url = lookup_doc(args.doc)
    kind = guess_kind(url) if args.type == "auto" else args.type
    export(url, kind)


def _print_sheet(rows, max_rows):
    for r in rows[:max_rows]:
        cells = ["" if c is None else str(c).replace("\n", " ") for c in r]
        while cells and cells[-1] == "":
            cells.pop()
        if any(cells):
            print("\t".join(cells))


def cmd_read(args):
    url = lookup_doc(args.doc)
    kind = guess_kind(url)
    p = export(url, kind)
    if kind == "docx":
        print(read_docx(p, args.max_rows))
        return
    if kind == "pdf":
        print("已导出 PDF，没有内置解析；用阅读器打开该文件。")
        return
    wb = load_workbook(p)
    names = wb.sheet_names
    if args.sheet:
        names = [n for n in names if args.sheet in n]
        if not names:
            sys.exit(f"没有名称包含“{args.sheet}”的工作表")
    for name in names:
        rows = wb.get_sheet_by_name(name).to_python()
        print(f"## {name}（{len(rows)} 行）")
        _print_sheet(rows, args.max_rows)
        print()


def cmd_sheets(args):
    url = lookup_doc(args.doc)
    p = export(url, "xlsx")
    wb = load_workbook(p)
    for name in wb.sheet_names:
        rows = wb.get_sheet_by_name(name).to_python()
        print(f"{name}\t{len(rows)} 行")


def main():
    ap = argparse.ArgumentParser(description="Read Tencent Docs / WeCom documents")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("status", help="检查文档登录态")
    p.set_defaults(func=cmd_status)

    p = sub.add_parser("list", help="列出最近文档")
    p.add_argument("--days", type=int, default=None)
    p.add_argument("--limit", type=int, default=40)
    p.add_argument("--search", help="标题关键词")
    p.set_defaults(func=cmd_list)

    p = sub.add_parser("export", help="导出文档到下载目录")
    p.add_argument("doc", help="链接或标题关键词")
    p.add_argument("--type", default="auto", choices=["auto", "xlsx", "csv", "zip", "png", "docx", "pdf"])
    p.set_defaults(func=cmd_export)

    p = sub.add_parser("read", help="读表格内容")
    p.add_argument("doc", help="链接或标题关键词")
    p.add_argument("--sheet", help="只看名称包含该词的工作表")
    p.add_argument("--max-rows", type=int, default=200)
    p.set_defaults(func=cmd_read)

    p = sub.add_parser("sheets", help="列出工作表")
    p.add_argument("doc")
    p.set_defaults(func=cmd_sheets)

    args = ap.parse_args()
    try:
        args.func(args)
    except RuntimeError as e:
        sys.exit(str(e))


if __name__ == "__main__":
    main()
