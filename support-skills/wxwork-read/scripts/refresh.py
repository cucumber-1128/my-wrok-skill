"""Refresh decrypted WXWork data: extract keys, decrypt DBs, patch WAL.

Usage:
  python refresh.py            # normal: re-extract keys only if they no longer verify
  python refresh.py --keys     # force re-extract keys from WXWork.exe memory
"""
import argparse
import json
import os
import subprocess
import sys
import time

if sys.platform == "win32" and hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")

BASE = os.path.dirname(os.path.abspath(__file__))
CONFIG = os.path.join(BASE, "config.json")

DEFAULTS = {
    "wxwork_keys_file": "data/wxwork_keys.json",
    "wxwork_decrypted_dir": "data",
    "wxwork_export_dir": "export",
    "wxwork_process": "WXWork.exe",
}


def _detect_db_dir():
    # 多账号时自动选最近活跃的（即当前登录的那个），避免一次刷新卡在输入上
    os.environ.setdefault("WXWORK_AUTO_SELECT_DB", "1")
    from find_wxwork_keys import auto_detect_wxwork_db_dir
    return auto_detect_wxwork_db_dir()


def load_config():
    """读配置；数据目录没配或已失效时自动探测并写回 config.json。"""
    cfg = {}
    if os.path.exists(CONFIG):
        with open(CONFIG, encoding="utf-8") as f:
            cfg = json.load(f)
    cfg = {**DEFAULTS, **cfg}

    db_dir = cfg.get("wxwork_db_dir", "")
    if not db_dir or not os.path.isdir(db_dir):
        detected = _detect_db_dir()
        if not detected:
            sys.exit(
                "没有找到企业微信数据目录。\n"
                "请确认企业微信已登录运行，或手动在 config.json 里填 wxwork_db_dir，"
                "例如 C:\\Users\\<你>\\Documents\\WXWork\\<账号ID>\\Data"
            )
        print(f"[+] 自动检测到企业微信数据目录: {detected}")
        cfg["wxwork_db_dir"] = detected
        with open(CONFIG, "w", encoding="utf-8") as f:
            json.dump(cfg, f, indent=4, ensure_ascii=False)
    return cfg


def find_key(keys, db_name):
    for k, v in keys.items():
        if k.replace("\\", "/").endswith(db_name) and not k.startswith("_"):
            return v.get("enc_key") if isinstance(v, dict) else v
    return None


def keys_valid(cfg):
    keys_file = os.path.join(BASE, cfg.get("wxwork_keys_file", "data/wxwork_keys.json"))
    if not os.path.exists(keys_file):
        return False
    with open(keys_file, encoding="utf-8") as f:
        keys = json.load(f)
    db_dir = cfg.get("wxwork_db_dir") or ""
    try:
        from wxwork_crypto import verify_wxsqlite3_aes128_key
        with open(os.path.join(db_dir, "message.db"), "rb") as f:
            page1 = f.read(4096)
        key = find_key(keys, "message.db")
        return bool(key) and verify_wxsqlite3_aes128_key(bytes.fromhex(key), page1)
    except Exception:
        return False


def run(script, *args):
    print(f"\n>>> {script} {' '.join(args)}".rstrip())
    env = dict(os.environ, WECHAT_DECRYPT_APP_DIR=BASE, WECHAT_DECRYPT_NONINTERACTIVE="1")
    r = subprocess.run([sys.executable, os.path.join(BASE, script), *args], env=env)
    if r.returncode != 0:
        sys.exit(f"{script} 失败，退出码 {r.returncode}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keys", action="store_true", help="强制重新提取密钥")
    args = ap.parse_args()
    cfg = load_config()
    if not os.path.isdir(cfg["wxwork_db_dir"]):
        sys.exit(f"数据目录不存在: {cfg['wxwork_db_dir']}")
    os.makedirs(os.path.join(BASE, cfg.get("wxwork_decrypted_dir", "data")), exist_ok=True)
    t0 = time.time()
    if args.keys or not keys_valid(cfg):
        run("find_wxwork_keys.py")
    else:
        print("[+] 现有密钥仍然有效，跳过内存扫描")
    run("decrypt_wxwork_db.py")
    run("patch_wal.py", "--src-dir", cfg["wxwork_db_dir"],
        "--dec-dir", os.path.join(BASE, cfg.get("wxwork_decrypted_dir", "data")),
        "--keys", os.path.join(BASE, cfg.get("wxwork_keys_file", "data/wxwork_keys.json")))
    print(f"\n[+] 完成，用时 {time.time() - t0:.1f}s")


if __name__ == "__main__":
    main()
