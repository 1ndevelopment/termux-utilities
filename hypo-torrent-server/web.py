"""HTTP + REST server (ThreadingHTTPServer, stdlib only) + embedded Web GUI."""
from __future__ import annotations

import asyncio
import json
import mimetypes
import os
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

def _parse_multipart(body: bytes, content_type: str) -> dict[str, bytes]:
    """Minimal multipart/form-data parser (stdlib only, replaces removed cgi)."""
    import re
    m = re.search(r'boundary=([^;]+)', content_type)
    if not m:
        return {}
    boundary = m.group(1).strip().strip('"').encode()
    parts: dict[str, bytes] = {}
    for chunk in body.split(b"--" + boundary):
        if b"\r\n\r\n" not in chunk:
            continue
        head, payload = chunk.split(b"\r\n\r\n", 1)
        if payload.endswith(b"\r\n"):
            payload = payload[:-2]
        if payload.endswith(b"--"):
            payload = payload[:-2].rstrip(b"\r\n")
        hm = re.search(br'name="([^"]+)"', head)
        if hm:
            parts[hm.group(1).decode("utf-8", "replace")] = payload
    return parts


_HERE = os.path.dirname(os.path.abspath(__file__))


def _load_index() -> bytes:
    p = os.path.join(_HERE, "index.html")
    try:
        with open(p, "rb") as f:
            return f.read()
    except OSError:
        return b"<h1>hypo</h1><p>index.html missing</p>"


INDEX = _load_index()


class Handler(BaseHTTPRequestHandler):
    session = None       # TorrentSession
    loop: asyncio.AbstractEventLoop | None = None

    def log_message(self, fmt, *args):
        pass  # quiet; change to print for debugging

    # ---------- helpers ----------
    def _json(self, obj, code: int = 200):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _run(self, coro, timeout: float = 60):
        fut = asyncio.run_coroutine_threadsafe(coro, self.loop)
        return fut.result(timeout)

    def _body_json(self) -> dict:
        n = int(self.headers.get("Content-Length", 0) or 0)
        raw = self.rfile.read(n) if n else b""
        ctype = self.headers.get("Content-Type", "")
        if "application/json" in ctype:
            try:
                return json.loads(raw.decode())
            except Exception:
                return {}
        return {"_raw": raw, "_ctype": ctype}

    # ---------- routes ----------
    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        path, qs = u.path, urllib.parse.parse_qs(u.query)
        if path in ("/", "/index.html"):
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(INDEX)))
            self.end_headers()
            self.wfile.write(INDEX)
        elif path == "/api/torrents":
            self._json(self.session.summary())
        elif path == "/api/health":
            self._json({"ok": True})
        elif path == "/api/files":
            ih = (qs.get("ih") or [""])[0]
            h = self.session.handles.get(ih)
            if not h or not h.meta:
                return self._json({"error": "unknown torrent / metadata not ready yet"}, 404)
            files = []
            for i, f in enumerate(h.meta["files"]):
                files.append({"index": i, "path": "/".join(f["path"]), "length": f["length"]})
            self._json({"name": h.name, "files": files})
        elif path == "/download":
            ih = (qs.get("ih") or [""])[0]
            idx = int((qs.get("idx") or ["0"])[0])
            h = self.session.handles.get(ih)
            if not h or not h.piece_manager:
                self.send_error(404, "torrent not ready")
                return
            fm = h.piece_manager.file_map
            if not (0 <= idx < len(fm)):
                self.send_error(404, "bad file index")
                return
            fpath = fm[idx][0]
            if not os.path.exists(fpath):
                self.send_error(404, "file not downloaded yet")
                return
            size = os.path.getsize(fpath)
            # Range support (single range)
            rng = self.headers.get("Range")
            start, end = 0, size - 1
            code = 200
            if rng and rng.startswith("bytes="):
                try:
                    spec = rng[6:].split("-")
                    start = int(spec[0]) if spec[0] else 0
                    end = int(spec[1]) if spec[1] else size - 1
                    code = 206
                except ValueError:
                    pass
            length = max(0, end - start + 1)
            ctype = mimetypes.guess_type(fpath)[0] or "application/octet-stream"
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(length))
            if code == 206:
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
            self.send_header("Content-Disposition", f'attachment; filename="{os.path.basename(fpath)}"')
            self.end_headers()
            if self.command == "GET":
                with open(fpath, "rb") as f:
                    f.seek(start)
                    remaining = length
                    while remaining > 0:
                        chunk = f.read(min(1024 * 256, remaining))
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        remaining -= len(chunk)
        else:
            self.send_error(404, "not found")

    do_HEAD = do_GET

    def do_POST(self):
        u = urllib.parse.urlparse(self.path)
        path = u.path
        if path == "/api/add":
            ctype = self.headers.get("Content-Type", "")
            try:
                if "multipart/form-data" in ctype:
                    n = int(self.headers.get("Content-Length", 0) or 0)
                    raw = self.rfile.read(n) if n else b""
                    form = _parse_multipart(raw, ctype)
                    if "file" not in form:
                        return self._json({"error": "missing 'file' field"}, 400)
                    h = self._run(self.session.add_torrent_bytes(bytes(form["file"])))
                    return self._json({"ok": True, "info_hash": h.info_hash_hex, "name": h.name})
                body = self._body_json()
                if body.get("magnet"):
                    h = self._run(self.session.add_magnet(body["magnet"]))
                    return self._json({"ok": True, "info_hash": h.info_hash_hex, "name": h.name})
                if body.get("url"):
                    h = self._run(self.session.add_torrent_url(body["url"]))
                    return self._json({"ok": True, "info_hash": h.info_hash_hex, "name": h.name})
                if body.get("torrent_base64"):
                    import base64
                    h = self._run(self.session.add_torrent_bytes(base64.b64decode(body["torrent_base64"])))
                    return self._json({"ok": True, "info_hash": h.info_hash_hex, "name": h.name})
                return self._json({"error": "provide magnet | url | torrent_base64 | multipart file"}, 400)
            except Exception as e:
                return self._json({"error": str(e)}, 400)
        if path == "/api/action":
            body = self._body_json()
            ih, act = body.get("info_hash", ""), body.get("action", "")
            h = self.session.handles.get(ih)
            if not h:
                return self._json({"error": "unknown info_hash"}, 404)
            try:
                if act == "pause":
                    self._run(self.session.set_paused(ih, True))
                elif act == "resume":
                    self._run(self.session.set_paused(ih, False))
                elif act == "remove":
                    self._run(self.session.remove(ih, False))
                elif act == "remove_data":
                    self._run(self.session.remove(ih, True))
                else:
                    return self._json({"error": "action must be pause|resume|remove|remove_data"}, 400)
                return self._json({"ok": True})
            except Exception as e:
                return self._json({"error": str(e)}, 500)
        return self.send_error(404, "not found")


def serve(session, loop, host: str, port: int) -> ThreadingHTTPServer:
    Handler.session = session
    Handler.loop = loop
    # reload embedded page (picks up edits without restart of module)
    global INDEX
    INDEX = _load_index()
    srv = ThreadingHTTPServer((host, port), Handler)
    return srv
