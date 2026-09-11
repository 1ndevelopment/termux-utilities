"""HTTP + UDP tracker clients. Pure stdlib (urllib + asyncio datagrams)."""
from __future__ import annotations

import asyncio
import random
import socket
import struct
import urllib.parse
import urllib.request

import bencode


def parse_compact_peers(blob: bytes) -> list[tuple[str, int]]:
    peers = []
    for i in range(0, len(blob) - 5, 6):
        ip = socket.inet_ntoa(blob[i:i + 4])
        port = struct.unpack(">H", blob[i + 4:i + 6])[0]
        if port:
            peers.append((ip, port))
    return peers


def parse_compact_peers6(blob: bytes) -> list[tuple[str, int]]:
    peers = []
    for i in range(0, len(blob) - 17, 18):
        ip = socket.inet_ntop(socket.AF_INET6, blob[i:i + 16])
        port = struct.unpack(">H", blob[i + 16:i + 18])[0]
        if port:
            peers.append((ip, port))
    return peers


def http_announce(url: str, *, info_hash: bytes, peer_id: bytes, port: int,
                  uploaded: int, downloaded: int, left: int,
                  event: str = "", numwant: int = 50, timeout: int = 15) -> dict:
    """Blocking HTTP announce (run in executor). Returns {peers, interval, ...}."""
    params = {
        "info_hash": info_hash,  # must be url-encoded raw bytes
        "peer_id": peer_id,
        "port": str(port),
        "uploaded": str(uploaded),
        "downloaded": str(downloaded),
        "left": str(left),
        "compact": "1",
        "numwant": str(numwant),
    }
    if event:
        params["event"] = event
    # urllib can't encode raw bytes directly; build query manually
    q = (
        "info_hash=" + urllib.parse.quote_from_bytes(info_hash)
        + "&peer_id=" + urllib.parse.quote_from_bytes(peer_id)
        + f"&port={port}&uploaded={uploaded}&downloaded={downloaded}"
        + f"&left={left}&compact=1&numwant={numwant}"
        + (f"&event={event}" if event else "")
    )
    sep = "&" if "?" in url else "?"
    full = url + sep + q
    req = urllib.request.Request(full, headers={"User-Agent": "hypo/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        data = resp.read()
    d = bencode.decode(data)
    if b"failure reason" in d:
        raise RuntimeError(d[b"failure reason"].decode("utf-8", "replace"))
    peers: list[tuple[str, int]] = []
    p = d.get(b"peers")
    if isinstance(p, bytes):
        peers = parse_compact_peers(p)
    elif isinstance(p, list):
        for e in p:
            try:
                ip = e.get(b"ip", b"").decode("utf-8", "replace")
                port_ = int(e.get(b"port", 0))
                if ip and port_:
                    peers.append((ip, port_))
            except Exception:
                pass
    p6 = d.get(b"peers6")
    if isinstance(p6, bytes):
        peers += parse_compact_peers6(p6)
    return {"peers": peers, "interval": int(d.get(b"interval", 1800)),
            "seeders": d.get(b"complete"), "leechers": d.get(b"incomplete")}


# ---------------- UDP tracker (BEP 15) ----------------

_UDP_CONNECTIONS: dict[str, tuple[int, float]] = {}  # (host,port) -> (conn_id, ts)
import time as _time


async def udp_announce(host: str, port: int, *, info_hash: bytes, peer_id: bytes,
                       listen_port: int, uploaded: int, downloaded: int, left: int,
                       event: int = 0, numwant: int = 50) -> list[tuple[str, int]]:
    """Async UDP announce. event: 0 none, 1 completed, 2 started, 3 stopped."""
    loop = asyncio.get_running_loop()

    def _exchange() -> list[tuple[str, int]]:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.settimeout(8)
        try:
            # connect
            trans = random.randrange(1, 1 << 31)
            s.sendto(struct.pack(">QII", 0x41727101980, 0, trans), (host, port))
            data, _ = s.recvfrom(2048)
            if len(data) < 16:
                raise RuntimeError("bad udp connect reply")
            action, trans2, conn_id = struct.unpack(">IIQ", data[:16])
            if action != 0 or trans2 != trans:
                raise RuntimeError("bad udp connect transaction")
            # announce
            trans = random.randrange(1, 1 << 31)
            req = struct.pack(">QII", conn_id, 1, trans) + info_hash + peer_id
            req += struct.pack(">QQQIIIIH", downloaded, left, uploaded, event, 0, 0, numwant, listen_port or 6881)
            s.sendto(req, (host, port))
            data, _ = s.recvfrom(4096)
            if len(data) < 20:
                raise RuntimeError("bad udp announce reply")
            action, trans2, interval, leechers, seeders = struct.unpack(">IIIII", data[:20])
            if action != 1:
                raise RuntimeError("udp tracker error: " + data[8:][:200].decode("utf-8", "replace"))
            peers = []
            off = 20
            while off + 6 <= len(data):
                peers.append((socket.inet_ntoa(data[off:off + 4]),
                              struct.unpack(">H", data[off + 4:off + 6])[0]))
                off += 6
            return peers
        finally:
            s.close()

    return await loop.run_in_executor(None, _exchange)


def split_udp_url(url: str) -> tuple[str, int]:
    u = urllib.parse.urlparse(url)
    return u.hostname or "", u.port or 80
