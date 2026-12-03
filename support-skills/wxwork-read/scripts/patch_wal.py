"""Patch decrypted WXWork DB with its .db-wal frames (wxSQLite3 AES-128)."""
import argparse
import json
import os
import shutil
import struct
import sys

if sys.platform == "win32" and hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from wxwork_crypto import decrypt_wxsqlite3_aes128_page, PAGE_SZ

WAL_HEADER_SZ = 32
WAL_FRAME_HEADER_SZ = 24


def load_keys(keys_file):
    with open(keys_file, encoding="utf-8") as f:
        raw = json.load(f)
    out = {}
    for rel, info in raw.items():
        if rel.startswith("_"):
            continue
        key_hex = info.get("enc_key") if isinstance(info, dict) else info
        if key_hex and len(key_hex) == 32:
            out[rel.replace("\\", "/")] = bytes.fromhex(key_hex)
    return out


def patch_wal(wal_path, db_out, raw_key):
    if not os.path.exists(wal_path) or not os.path.exists(db_out):
        return 0
    if os.path.getsize(wal_path) <= WAL_HEADER_SZ:
        return 0
    patched = 0
    size = os.path.getsize(wal_path)
    with open(wal_path, "rb") as wf, open(db_out, "r+b") as df:
        hdr = wf.read(WAL_HEADER_SZ)
        if len(hdr) < WAL_HEADER_SZ:
            return 0
        psz = struct.unpack(">I", hdr[8:12])[0]
        if psz != PAGE_SZ:
            raise ValueError(f"unexpected wal page size {psz}")
        salt1, salt2 = struct.unpack(">I", hdr[16:20])[0], struct.unpack(">I", hdr[20:24])[0]
        frame_size = WAL_FRAME_HEADER_SZ + PAGE_SZ
        while wf.tell() + frame_size <= size:
            fh = wf.read(WAL_FRAME_HEADER_SZ)
            page_no = struct.unpack(">I", fh[0:4])[0]
            fs1, fs2 = struct.unpack(">I", fh[8:12])[0], struct.unpack(">I", fh[12:16])[0]
            enc = wf.read(PAGE_SZ)
            if len(enc) < PAGE_SZ:
                break
            if page_no <= 0 or fs1 != salt1 or fs2 != salt2:
                continue
            df.seek((page_no - 1) * PAGE_SZ)
            df.write(decrypt_wxsqlite3_aes128_page(raw_key, enc, page_no))
            patched += 1
    return patched


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--src-dir", required=True, help="WXWork Data dir (with -wal files)")
    ap.add_argument("--dec-dir", required=True, help="decrypted output dir")
    ap.add_argument("--keys", required=True, help="wxwork_keys.json")
    ap.add_argument("--only", nargs="*", help="db basenames to patch, default all")
    args = ap.parse_args()

    keys = load_keys(args.keys)
    total = 0
    for root, _, files in os.walk(args.src_dir):
        for name in files:
            if not name.endswith(".db-wal"):
                continue
            db_name = name[:-4]
            if args.only and db_name not in args.only:
                continue
            rel = os.path.relpath(os.path.join(root, db_name), args.src_dir).replace("\\", "/")
            key = keys.get(rel) or keys.get(db_name)
            if not key:
                print(f"SKIP {rel}: no key")
                continue
            out = os.path.join(args.dec_dir, rel)
            if not os.path.exists(out):
                print(f"SKIP {rel}: decrypted db missing")
                continue
            n = patch_wal(os.path.join(root, name), out, key)
            total += n
            print(f"WAL {rel}: {n} frames")
    print(f"total {total} frames patched")


if __name__ == "__main__":
    main()
