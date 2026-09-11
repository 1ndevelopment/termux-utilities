"""Session: multi-torrent manager, tracker/DHT announce loops, peer fan-out."""
from __future__ import annotations

import asyncio
import base64
import json
import os
import random
import time
import urllib.parse
import urllib.request

import bencode
import dht as dht_mod
import peer as peer_mod
import piece_manager as pm_mod
import torrent as torrent_mod
import tracker as tracker_mod

BLOCK = 16384
MAX_PEERS_PER_TORRENT = 40


def gen_peer_id() -> bytes:
    return b"-HY1000-" + os.urandom(12)


class TorrentHandle:
    def __init__(self, session: "TorrentSession", *, info_hash: bytes, name: str,
                 trackers: list[str], info_dict=None, meta=None, paused: bool = False):
        self.session = session
        self.info_hash = info_hash
        self.info_hash_hex = info_hash.hex()
        self.name = name
        self.trackers = list(trackers)
        self.info_dict = info_dict
        self.meta = meta  # normalized metainfo or None (magnet)
        self.piece_manager: pm_mod.PieceManager | None = None
        self.metadata_size: int | None = None
        if meta:
            self.metadata_size = len(bencode.encode(meta["info"]))
            self.piece_manager = pm_mod.PieceManager(session.download_dir, meta)
            self.piece_manager.ensure_files()
        self.num_pieces = meta["num_pieces"] if meta else 0
        self.peers: set[peer_mod.PeerConnection] = set()
        self.availability: list[int] = []
        self.buffers: dict[int, bytearray] = {}
        self.buf_got: dict[int, set[int]] = {}  # piece -> set of begin offsets received
        self.requested: set[tuple[int, int, int]] = set()
        self.running = not paused
        self.paused = paused
        self.complete = False
        self.downloaded = 0
        self.uploaded = 0
        self.down_rate = 0.0
        self.up_rate = 0.0
        self._last_down = 0
        self._last_up = 0
        self._last_tick = time.monotonic()
        self.status = "paused" if paused else ("metadata" if meta is None else "downloading")
        self.error: str | None = None
        self.added_at = time.time()
        self._tasks: list[asyncio.Task] = []
        self._lock = asyncio.Lock()
        self._known_peers: list[tuple[str, int]] = []
        self._peer_lock = asyncio.Lock()

    # ---------- lifecycle ----------
    def start_tasks(self):
        if self._tasks:
            return
        loop = asyncio.get_running_loop()
        self._tasks = [
            loop.create_task(self._tracker_loop(), name=f"tracker-{self.info_hash_hex[:8]}"),
            loop.create_task(self._peer_connect_loop(), name=f"peers-{self.info_hash_hex[:8]}"),
            loop.create_task(self._speed_loop(), name=f"speed-{self.info_hash_hex[:8]}"),
        ]
        if self.meta is None:
            self._tasks.append(loop.create_task(self._metadata_loop(), name=f"meta-{self.info_hash_hex[:8]}"))
        else:
            self._tasks.append(loop.create_task(self._verify_on_start(), name=f"scan-{self.info_hash_hex[:8]}"))

    async def stop_tasks(self):
        for t in self._tasks:
            t.cancel()
        if self._tasks:
            await asyncio.gather(*self._tasks, return_exceptions=True)
        self._tasks = []
        for p in list(self.peers):
            await p.close()

    async def _verify_on_start(self):
        try:
            if self.piece_manager:
                n = await self.piece_manager.scan_existing()
                if self.piece_manager.num_pieces and n == self.piece_manager.num_pieces:
                    self.complete = True
                    if self.running:
                        self.status = "seeding"
        except Exception as e:
            self.error = f"scan: {e}"

    # ---------- metadata (magnet) ----------
    async def _metadata_loop(self):
        # wait for DHT peers, then try fetch_metadata from each
        tries = 0
        while self.running and self.meta is None and tries < 60:
            tries += 1
            peers = list(self._known_peers)
            if not peers and self.session.dht and self.session.dht.running:
                try:
                    peers = await asyncio.wait_for(
                        self.session.dht.get_peers(self.info_hash, 20, 15), 20)
                    for p in peers:
                        await self.add_peer_addr(*p)
                except Exception:
                    pass
            # also announce to trackers (magnet trackers may give peers)
            await self._announce_once(event="started")
            peers = list(self._known_peers)[:15]
            random.shuffle(peers)
            for ip, port in peers:
                if self.meta is not None:
                    break
                try:
                    info = await asyncio.wait_for(
                        peer_mod.fetch_metadata(ip, port, self.info_hash, self.session.peer_id), 25)
                    await self._adopt_info(info)
                    break
                except Exception:
                    continue
            if self.meta is None:
                await asyncio.sleep(5)
        if self.meta is None and self.running:
            self.error = "metadata timeout: no peers responded (DHT/trackers unreachable?)"
            self.status = "metadata"

    async def _adopt_info(self, info: dict):
        raw_info = dict(info)
        ih = torrent_mod.info_hash(raw_info)
        if ih != self.info_hash:
            raise ValueError("metadata infohash mismatch")
        name = raw_info.get(b"name", self.name.encode()).decode("utf-8", "replace")
        pl = int(raw_info.get(b"piece length", 0))
        blob = raw_info.get(b"pieces", b"")
        hashes = [blob[i:i + 20] for i in range(0, len(blob), 20)]
        files, total = [], 0
        if b"files" in raw_info:
            for f in raw_info[b"files"]:
                parts = [p.decode("utf-8", "replace") for p in f[b"path"]]
                ln = int(f[b"length"])
                files.append({"path": parts, "length": ln})
                total += ln
        else:
            ln = int(raw_info.get(b"length", 0))
            files = [{"path": [name], "length": ln}]
            total = ln
        self.meta = {"info": raw_info, "info_hash": self.info_hash,
                     "info_hash_hex": self.info_hash_hex, "name": name,
                     "piece_length": pl, "piece_hashes": hashes,
                     "num_pieces": len(hashes), "files": files,
                     "total_length": total, "trackers": self.trackers, "raw": {b"info": raw_info}}
        self.info_dict = raw_info
        self.name = name
        self.num_pieces = len(hashes)
        self.metadata_size = len(bencode.encode(raw_info))
        self.piece_manager = pm_mod.PieceManager(self.session.download_dir, self.meta)
        self.piece_manager.ensure_files()
        self.status = "downloading"
        self.session.save_state()
        # persist .torrent for resume
        try:
            self.session.persist_torrent_file(self.info_hash_hex, {b"info": raw_info})
        except Exception:
            pass
        asyncio.get_running_loop().create_task(self._verify_on_start())

    # ---------- trackers ----------
    async def _tracker_loop(self):
        await asyncio.sleep(random.uniform(0.5, 2.0))
        await self._announce_once(event="started")
        while self.running:
            try:
                interval = await self._announce_once()
            except Exception as e:
                self.error = f"tracker: {e}"
                interval = 60
            await asyncio.sleep(max(20, min(interval, 1800)))

    async def _announce_once(self, event: str = "") -> int:
        if not self.running or self.paused:
            return 60
        pm = self.piece_manager
        downloaded = pm.downloaded if pm else 0
        total = self.meta["total_length"] if self.meta else 0
        left = max(0, total - downloaded)
        uploaded = self.uploaded
        interval = 120
        got_any = False
        for url in self.trackers[:12]:
            try:
                if url.startswith(("http://", "https://")):
                    res = await asyncio.get_running_loop().run_in_executor(
                        None, lambda u=url: tracker_mod.http_announce(
                            u, info_hash=self.info_hash, peer_id=self.session.peer_id,
                            port=self.session.listen_port, uploaded=uploaded,
                            downloaded=downloaded, left=left,
                            event=event if not got_any else ""))
                    for p in res["peers"]:
                        await self.add_peer_addr(*p)
                    interval = min(interval, res.get("interval", 120))
                    got_any = True
                elif url.startswith("udp://"):
                    host, port = tracker_mod.split_udp_url(url)
                    peers = await asyncio.wait_for(tracker_mod.udp_announce(
                        host, port, info_hash=self.info_hash, peer_id=self.session.peer_id,
                        listen_port=self.session.listen_port, uploaded=uploaded,
                        downloaded=downloaded, left=left,
                        event={"": 0, "started": 2, "completed": 1, "stopped": 3}.get(event, 0)), 12)
                    for p in peers:
                        await self.add_peer_addr(*p)
                    got_any = True
            except Exception:
                continue
        # DHT supplement (also for non-magnet: more peers)
        if self.session.dht and self.session.dht.running and (not got_any or len(self._known_peers) < 20):
            try:
                peers = await asyncio.wait_for(self.session.dht.get_peers(self.info_hash, 30, 12), 15)
                for p in peers:
                    await self.add_peer_addr(*p)
            except Exception:
                pass
        return interval

    async def add_peer_addr(self, ip: str, port: int):
        if not port or ip in ("0.0.0.0", "127.0.0.1") and False:
            pass
        async with self._peer_lock:
            if (ip, port) in self._known_peers:
                return
            # ignore our own listen port on localhost-ish? keep simple: allow
            self._known_peers.append((ip, port))
            if len(self._known_peers) > 300:
                self._known_peers = self._known_peers[-300:]

    # ---------- peer fan-out ----------
    async def _peer_connect_loop(self):
        while self.running:
            try:
                if not self.paused and self.meta is not None:
                    live = len(self.peers)
                    if live < min(MAX_PEERS_PER_TORRENT, 12):
                        async with self._peer_lock:
                            cands = [a for a in self._known_peers
                                     if not any(p.ip == a[0] and p.port == a[1] for p in self.peers)]
                        random.shuffle(cands)
                        for ip, port in cands[:8 - 0]:
                            if len(self.peers) >= MAX_PEERS_PER_TORRENT:
                                break
                            conn = peer_mod.PeerConnection(self, ip, port)
                            self.peers.add(conn)
                            asyncio.ensure_future(conn.run_outgoing())
                # prune dead
                for p in [x for x in self.peers if x.closed]:
                    self.peers.discard(p)
            except Exception:
                pass
            await asyncio.sleep(4)

    def remove_peer(self, conn):
        self.peers.discard(conn)
        for k in [k for k in self.requested if True]:
            pass  # requested blocks expire via timeout in next_blocks

    def on_peer_have(self, conn, idx: int):
        if self.num_pieces and 0 <= idx < self.num_pieces:
            if conn.peer_bitfield is None:
                conn.peer_bitfield = [False] * self.num_pieces
            if idx < len(conn.peer_bitfield):
                conn.peer_bitfield[idx] = True

    def on_peer_bitfield(self, conn):
        pass

    def is_complete(self) -> bool:
        return bool(self.complete)

    def next_blocks(self, conn, n: int) -> list[tuple[int, int, int]]:
        """Rarest-first piece pick among pieces the peer has and we need."""
        pm = self.piece_manager
        if not pm or self.paused or not self.running or self.complete:
            return []
        bf = conn.peer_bitfield
        # if peer never sent bitfield, assume it might have everything (try anyway)
        cands = []
        # count availability for rarity
        for i in range(self.num_pieces):
            if pm.have_list[i]:
                continue
            if bf is not None and i < len(bf) and not bf[i]:
                continue
            cands.append(i)
        if not cands:
            return []
        # rarity: count # peers having each
        def rarity(i: int) -> int:
            c = 0
            for p in self.peers:
                if p.peer_bitfield and i < len(p.peer_bitfield) and p.peer_bitfield[i]:
                    c += 1
            return c
        cands.sort(key=rarity)
        out = []
        now = time.monotonic()
        for piece in cands[:8]:
            size = pm.piece_size(piece)
            off = 0
            while off < size and len(out) < n:
                ln = min(BLOCK, size - off)
                key = (piece, off, ln)
                # skip if already buffered or inflight recently
                got = self.buf_got.get(piece, set())
                if off not in got and key not in self.requested:
                    # also skip if any live peer already has it inflight? allow duplicates rarely
                    out.append(key)
                    self.requested.add(key)
                off += ln
            if len(out) >= n:
                break
        # expire old requested (older than 20s handled lazily: clear all periodically)
        if len(self.requested) > 2000:
            self.requested.clear()
        return out

    async def on_block(self, conn, piece: int, begin: int, data: bytes):
        pm = self.piece_manager
        if not pm or piece >= self.num_pieces:
            return
        if pm.have_list[piece]:
            return
        size = pm.piece_size(piece)
        if begin + len(data) > size:
            return
        buf = self.buffers.get(piece)
        if buf is None:
            buf = bytearray(size)
            self.buffers[piece] = buf
            self.buf_got[piece] = set()
        buf[begin:begin + len(data)] = data
        self.buf_got[piece].add(begin)
        self.downloaded += len(data)
        # check complete: all block offsets present
        offs = set(range(0, size, BLOCK))
        # last block begin may differ; compute expected begins
        exp = set()
        o = 0
        while o < size:
            exp.add(o)
            o += min(BLOCK, size - o)
        if exp.issubset(self.buf_got[piece]):
            payload = bytes(buf)
            ok = await pm.verify_and_write_piece(piece, payload)
            self.buffers.pop(piece, None)
            self.buf_got.pop(piece, None)
            # clear requested for this piece
            self.requested = {k for k in self.requested if k[0] != piece}
            if ok:
                for p in list(self.peers):
                    asyncio.ensure_future(p.send_have(piece))
                if all(pm.have_list):
                    self.complete = True
                    if self.running:
                        self.status = "seeding"
                    await self._announce_once(event="completed")
                    self.session.save_state()
            else:
                self.error = f"piece {piece} hash mismatch (bad peer data, retrying)"

    async def serve_request(self, conn, piece: int, begin: int, length: int):
        pm = self.piece_manager
        if not pm or self.paused:
            return
        if piece >= self.num_pieces or length > 256 * 1024 or length <= 0:
            return
        if not pm.have_list[piece]:
            return
        if begin + length > pm.piece_size(piece):
            return
        try:
            data = await pm.async_read_block(piece, begin, length)
            await conn.send_piece(piece, begin, data)
            self.uploaded += len(data)
        except Exception:
            pass

    async def _speed_loop(self):
        self._last_tick = time.monotonic()
        base_down = self.downloaded
        base_up = self.uploaded
        while self.running:
            await asyncio.sleep(2)
            now = time.monotonic()
            dt = max(0.5, now - self._last_tick)
            self.down_rate = (self.downloaded - base_down) / dt
            self.up_rate = (self.uploaded - base_up) / dt
            base_down, base_up, self._last_tick = self.downloaded, self.uploaded, now
            if self.meta and not self.complete and self.piece_manager:
                total = self.meta["total_length"] or 1
                if self.piece_manager.downloaded >= total and total > 0:
                    self.complete = True
                    self.status = "seeding"

    def to_dict(self) -> dict:
        pm = self.piece_manager
        total = self.meta["total_length"] if self.meta else 0
        done = pm.downloaded if pm else 0
        return {
            "info_hash": self.info_hash_hex,
            "name": self.name,
            "status": self.status if self.running else "paused",
            "paused": self.paused,
            "complete": self.complete,
            "size": total,
            "downloaded": done,
            "uploaded": self.uploaded,
            "progress": (done / total) if total else 0.0,
            "down_rate": round(self.down_rate, 1),
            "up_rate": round(self.up_rate, 1),
            "peers": len([p for p in self.peers if not p.closed]),
            "known_peers": len(self._known_peers),
            "pieces": self.num_pieces,
            "have": sum(1 for h in (pm.have_list if pm else []) if h),
            "trackers": self.trackers,
            "error": self.error,
            "is_magnet": self.meta is None,
        }


class TorrentSession:
    def __init__(self, download_dir: str, state_dir: str, listen_port: int = 6881,
                 dht_port: int = 6882):
        self.download_dir = os.path.abspath(download_dir)
        self.state_dir = os.path.abspath(state_dir)
        self.listen_port = listen_port
        self.dht_port = dht_port
        self.peer_id = gen_peer_id()
        self.handles: dict[str, TorrentHandle] = {}
        self.dht = dht_mod.DHTNode(dht_port)
        self._server: asyncio.AbstractServer | None = None
        os.makedirs(self.download_dir, exist_ok=True)
        os.makedirs(os.path.join(self.state_dir, "torrents"), exist_ok=True)

    async def start(self):
        try:
            self._server = await asyncio.start_server(self._on_incoming, "0.0.0.0", self.listen_port)
        except OSError:
            self._server = None
        try:
            await self.dht.start(self.dht_port)
        except Exception:
            pass
        self.load_state()
        for h in self.handles.values():
            if h.running:
                h.start_tasks()

    async def stop(self):
        for h in self.handles.values():
            await h.stop_tasks()
        if self._server:
            self._server.close()
            try:
                await self._server.wait_closed()
            except Exception:
                pass
        await self.dht.stop()

    async def _on_incoming(self, reader, writer):
        try:
            _p, _rsv, ih, _rpid = await asyncio.wait_for(peer_mod.read_handshake(reader), 10)
        except Exception:
            try:
                writer.close()
            except Exception:
                pass
            return
        h = self.handles.get(ih.hex())
        if not h or not h.running or h.paused or h.meta is None:
            try:
                writer.close()
            except Exception:
                pass
            return
        try:
            peername = writer.get_extra_info("peername")
            ip, port = peername[0], peername[1]
        except Exception:
            ip, port = "?", 0
        conn = peer_mod.PeerConnection(h, ip, port, incoming=(reader, writer))
        h.peers.add(conn)
        await conn.run_outgoing()

    # ---------- add/remove ----------
    async def add_magnet(self, uri: str) -> TorrentHandle:
        m = torrent_mod.parse_magnet(uri)
        key = m["info_hash_hex"]
        if key in self.handles:
            return self.handles[key]
        h = TorrentHandle(self, info_hash=m["info_hash"], name=m["name"],
                          trackers=m["trackers"])
        self.handles[key] = h
        h.start_tasks()
        self.save_state()
        return h

    async def add_torrent_bytes(self, data: bytes) -> TorrentHandle:
        meta = torrent_mod.parse_torrent_file(data)
        key = meta["info_hash_hex"]
        if key in self.handles:
            return self.handles[key]
        h = TorrentHandle(self, info_hash=meta["info_hash"], name=meta["name"],
                          trackers=meta["trackers"], info_dict=meta["info"], meta=meta)
        self.handles[key] = h
        h.start_tasks()
        self.persist_torrent_file(key, {b"info": meta["info"]})
        self.save_state()
        return h

    async def add_torrent_url(self, url: str) -> TorrentHandle:
        def _dl():
            req = urllib.request.Request(url, headers={"User-Agent": "hypo/1.0"})
            with urllib.request.urlopen(req, timeout=30) as r:
                return r.read()
        data = await asyncio.get_running_loop().run_in_executor(None, _dl)
        return await self.add_torrent_bytes(data)

    async def remove(self, key: str, delete_files: bool = False):
        h = self.handles.pop(key, None)
        if not h:
            return
        await h.stop_tasks()
        try:
            os.remove(os.path.join(self.state_dir, "torrents", key + ".torrent"))
        except OSError:
            pass
        if delete_files and h.piece_manager:
            for path, _, _ in h.piece_manager.file_map:
                try:
                    os.remove(path)
                except OSError:
                    pass
        self.save_state()

    async def set_paused(self, key: str, paused: bool):
        h = self.handles.get(key)
        if not h:
            return
        h.paused = paused
        h.running = not paused
        h.status = "paused" if paused else ("downloading" if not h.complete else "seeding")
        if paused:
            await h.stop_tasks()
            for p in list(h.peers):
                await p.close()
        else:
            h._tasks = []
            h.start_tasks()
        self.save_state()

    # ---------- persistence ----------
    def state_path(self) -> str:
        return os.path.join(self.state_dir, "session.json")

    def persist_torrent_file(self, key: str, root: dict):
        p = os.path.join(self.state_dir, "torrents", key + ".torrent")
        with open(p, "wb") as f:
            f.write(bencode.encode(root))

    def save_state(self):
        try:
            items = []
            for key, h in self.handles.items():
                items.append({"info_hash": key, "name": h.name, "trackers": h.trackers,
                              "paused": h.paused, "magnet": h.meta is None,
                              "magnet_uri": ("magnet:?xt=urn:btih:" + key) if h.meta is None else None})
            with open(self.state_path(), "w") as f:
                json.dump({"items": items}, f)
        except Exception:
            pass

    def load_state(self):
        try:
            with open(self.state_path()) as f:
                st = json.load(f)
        except (OSError, ValueError):
            return
        for it in st.get("items", []):
            try:
                key = it["info_hash"]
                tp = os.path.join(self.state_dir, "torrents", key + ".torrent")
                if os.path.exists(tp):
                    with open(tp, "rb") as f:
                        data = f.read()
                    meta = torrent_mod.parse_torrent_file(data)
                    h = TorrentHandle(self, info_hash=meta["info_hash"], name=meta["name"],
                                      trackers=meta["trackers"] or it.get("trackers", []),
                                      info_dict=meta["info"], meta=meta,
                                      paused=it.get("paused", False))
                    self.handles[key] = h
                elif it.get("magnet"):
                    uri = it.get("magnet_uri") or ("magnet:?xt=urn:btih:" + key)
                    m = torrent_mod.parse_magnet(uri)
                    h = TorrentHandle(self, info_hash=m["info_hash"], name=it.get("name", m["name"]),
                                      trackers=it.get("trackers", []), paused=it.get("paused", False))
                    self.handles[key] = h
            except Exception:
                continue

    def summary(self) -> dict:
        return {"peer_id": self.peer_id.hex(), "torrents": [h.to_dict() for h in self.handles.values()],
                "listen_port": self.listen_port, "dht_port": self.dht_port,
                "download_dir": self.download_dir}
