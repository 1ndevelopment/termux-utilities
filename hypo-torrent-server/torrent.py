"""Torrent file / magnet parsing. Pure stdlib."""
from __future__ import annotations

import hashlib
import os
import urllib.parse

import bencode


def info_hash(info_dict: dict) -> bytes:
    return hashlib.sha1(bencode.encode(info_dict)).digest()


def parse_torrent_file(data: bytes) -> dict:
    """Return normalized metainfo dict."""
    root = bencode.decode(data)
    if b"info" not in root:
        raise ValueError("not a .torrent file: missing 'info'")
    info = root[b"info"]
    ih = info_hash(info)
    name = info.get(b"name", b"unnamed").decode("utf-8", "replace")
    piece_length = int(info.get(b"piece length", 0))
    pieces_blob = info.get(b"pieces", b"")
    if len(pieces_blob) % 20 != 0:
        raise ValueError("corrupt 'pieces' field")
    piece_hashes = [pieces_blob[i:i + 20] for i in range(0, len(pieces_blob), 20)]

    files: list[dict] = []
    total_length = 0
    if b"files" in info:  # multi-file
        for f in info[b"files"]:
            parts = [p.decode("utf-8", "replace") for p in f[b"path"]]
            length = int(f[b"length"])
            files.append({"path": parts, "length": length})
            total_length += length
    else:
        length = int(info.get(b"length", 0))
        files = [{"path": [name], "length": length}]
        total_length = length

    # trackers: announce + announce-list
    trackers: list[str] = []
    if b"announce" in root:
        try:
            trackers.append(root[b"announce"].decode("utf-8", "replace").strip())
        except Exception:
            pass
    al = root.get(b"announce-list")
    if isinstance(al, list):
        for tier in al:
            if isinstance(tier, list):
                for u in tier:
                    try:
                        s = u.decode("utf-8", "replace").strip()
                        if s and s not in trackers:
                            trackers.append(s)
                    except Exception:
                        pass
            elif isinstance(tier, bytes):
                s = tier.decode("utf-8", "replace").strip()
                if s and s not in trackers:
                    trackers.append(s)

    return {
        "info": info,
        "info_hash": ih,
        "info_hash_hex": ih.hex(),
        "name": name,
        "piece_length": piece_length,
        "piece_hashes": piece_hashes,
        "num_pieces": len(piece_hashes),
        "files": files,
        "total_length": total_length,
        "trackers": trackers,
        "raw": root,
    }


def parse_magnet(uri: str) -> dict:
    """Parse magnet:?xt=urn:btih:<hash>&dn=<name>&tr=<tracker>..."""
    if not uri.startswith("magnet:?"):
        raise ValueError("not a magnet link")
    qs = urllib.parse.parse_qs(urllib.parse.urlparse(uri).query, keep_blank_values=True)
    xts = qs.get("xt", [])
    ih = None
    for xt in xts:
        if xt.startswith("urn:btih:"):
            h = xt[len("urn:btih:"):]
            if len(h) == 40:  # hex
                ih = bytes.fromhex(h)
            elif len(h) == 32:  # base32
                import base64
                ih = base64.b32decode(h.upper())
            break
    if ih is None:
        raise ValueError("magnet missing urn:btih")
    name = (qs.get("dn", [""])[0] or f"magnet-{ih.hex()[:10]}")
    trackers = qs.get("tr", [])
    return {"info_hash": ih, "info_hash_hex": ih.hex(), "name": name, "trackers": trackers}


def sanitize_path(base: str, parts: list[str]) -> str:
    """Join path parts safely under base (prevent ../ escape)."""
    safe: list[str] = []
    for p in parts:
        p = p.replace("\x00", "_").strip()
        if p in ("", ".", ".."):
            p = "_"
        p = p.replace("/", "_").replace("\\", "_")
        safe.append(p)
    dest = os.path.normpath(os.path.join(base, *safe) if safe else base)
    base_abs = os.path.abspath(base)
    if not (os.path.abspath(dest) == base_abs or os.path.abspath(dest).startswith(base_abs + os.sep)):
        # fallback: flatten
        dest = os.path.join(base_abs, "_".join(safe)[-200:] or "file")
    return dest
