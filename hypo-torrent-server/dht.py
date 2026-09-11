"""Minimal BitTorrent DHT (BEP 5) — enough for magnet peer discovery.

Pure stdlib asyncio. Not a full Kademlia store; supports:
  - bootstrap, ping, find_node, get_peers (iterative lookup)
  - announce_peer is accepted from remote (no-op store) so other clients work
"""
from __future__ import annotations

import asyncio
import os
import random
import socket
import struct

import bencode

BOOTSTRAP = [
    ("router.bittorrent.com", 6881),
    ("dht.transmissionbt.com", 6881),
    ("router.utorrent.com", 6881),
]

TID_LEN = 2


def _xor(a: bytes, b: bytes) -> int:
    return int.from_bytes(bytes(x ^ y for x, y in zip(a, b)), "big")


def _compact_nodes_decode(blob: bytes) -> list[tuple[bytes, str, int]]:
    out = []
    for i in range(0, len(blob) - 25, 26):
        nid = blob[i:i + 20]
        ip = socket.inet_ntoa(blob[i + 20:i + 24])
        port = struct.unpack(">H", blob[i + 24:i + 26])[0]
        if port:
            out.append((nid, ip, port))
    return out


def _compact_nodes_encode(nodes) -> bytes:
    out = b""
    for nid, ip, port in nodes:
        try:
            out += nid + socket.inet_aton(ip) + struct.pack(">H", port)
        except OSError:
            continue
    return out


def _compact_peers_decode(blob: bytes) -> list[tuple[str, int]]:
    out = []
    for i in range(0, len(blob) - 5, 6):
        out.append((socket.inet_ntoa(blob[i:i + 4]), struct.unpack(">H", blob[i + 4:i + 6])[0]))
    return out


class _Protocol(asyncio.DatagramProtocol):
    def __init__(self, node: "DHTNode"):
        self.node = node

    def datagram_received(self, data: bytes, addr):
        asyncio.ensure_future(self.node._on_msg(data, addr))

    def error_received(self, exc):
        pass


class DHTNode:
    def __init__(self, port: int = 0):
        self.id = os.urandom(20)
        self.port = port
        self.transport: asyncio.DatagramTransport | None = None
        self._pending: dict[bytes, asyncio.Future] = {}
        self.nodes: list[tuple[bytes, str, int]] = []  # (id, ip, port)
        self._seen_addr: set[tuple[str, int]] = set()
        self.running = False

    # ---------- lifecycle ----------
    async def start(self, port: int = 0):
        if self.running:
            return
        loop = asyncio.get_running_loop()
        p = port or self.port or 0
        self.transport, _ = await loop.create_datagram_endpoint(
            lambda: _Protocol(self), local_addr=("0.0.0.0", p))
        try:
            self.port = self.transport.get_extra_info("sockname")[1]
        except Exception:
            pass
        self.running = True
        asyncio.ensure_future(self._bootstrap())

    async def stop(self):
        self.running = False
        if self.transport:
            try:
                self.transport.close()
            except Exception:
                pass
            self.transport = None

    def _tid(self) -> bytes:
        while True:
            t = os.urandom(TID_LEN)
            if t not in self._pending:
                return t

    def _send(self, msg: dict, addr):
        if self.transport:
            try:
                self.transport.sendto(bencode.encode(msg), addr)
            except Exception:
                pass

    def _add_node(self, nid: bytes, ip: str, port: int):
        if len(nid) != 20 or port in (0,) or ip.startswith("0."):
            return
        if (ip, port) in self._seen_addr and len(self.nodes) > 50:
            pass
        # dedupe by addr
        for i, (e_id, e_ip, e_port) in enumerate(self.nodes):
            if e_ip == ip and e_port == port:
                self.nodes[i] = (nid, ip, port)
                return
        self.nodes.append((nid, ip, port))
        self._seen_addr.add((ip, port))
        if len(self.nodes) > 600:
            # drop far nodes randomly-ish (keep first 600)
            self.nodes = self.nodes[-600:]

    # ---------- incoming ----------
    async def _on_msg(self, data: bytes, addr):
        try:
            msg = bencode.decode(data)
        except Exception:
            return
        try:
            if msg.get(b"y") == b"r":  # response
                t = msg.get(b"t")
                fut = self._pending.pop(t, None)
                if fut and not fut.done():
                    fut.set_result((msg.get(b"r", {}), addr))
                r = msg.get(b"r", {})
                if b"nodes" in r:
                    for nid, ip, port in _compact_nodes_decode(r[b"nodes"]):
                        self._add_node(nid, ip, port)
                return
            if msg.get(b"y") == b"e":
                t = msg.get(b"t")
                fut = self._pending.pop(t, None)
                if fut and not fut.done():
                    fut.set_exception(RuntimeError(str(msg.get(b"e"))))
                return
            if msg.get(b"y") == b"q":  # query from remote
                q = msg.get(b"q")
                a = msg.get(b"a", {})
                t = msg.get(b"t", b"xx")
                rid = a.get(b"id", os.urandom(20))
                if isinstance(rid, bytes) and len(rid) == 20:
                    try:
                        self._add_node(rid, addr[0], addr[1])
                    except Exception:
                        pass
                if q == b"ping":
                    self._send({b"t": t, b"y": b"r", b"r": {b"id": self.id}}, addr)
                elif q in (b"find_node", b"get_peers"):
                    target = a.get(b"target", a.get(b"info_hash", b"\x00" * 20))
                    closest = sorted(self.nodes, key=lambda n: _xor(n[0], target))[:8]
                    resp = {b"id": self.id, b"nodes": _compact_nodes_encode(closest), b"token": b"hypo"}
                    self._send({b"t": t, b"y": b"r", b"r": resp}, addr)
                elif q == b"announce_peer":
                    self._send({b"t": t, b"y": b"r", b"r": {b"id": self.id}}, addr)
        except Exception:
            pass

    async def _query(self, nid_target: bytes, q: bytes, args: dict, addr, timeout: float = 4.0):
        if not self.transport:
            raise RuntimeError("dht not started")
        t = self._tid()
        fut: asyncio.Future = asyncio.get_running_loop().create_future()
        self._pending[t] = fut
        self._send({b"t": t, b"y": b"q", b"q": q, b"a": args}, addr)
        try:
            return await asyncio.wait_for(fut, timeout)
        finally:
            self._pending.pop(t, None)

    async def _bootstrap(self):
        # resolve + ping bootstrap nodes, then find_node on self
        loop = asyncio.get_running_loop()
        for host, port in BOOTSTRAP:
            try:
                try:
                    infos = await asyncio.wait_for(loop.getaddrinfo(
                        host, port, family=socket.AF_INET, type=socket.SOCK_DGRAM), 6)
                except Exception:
                    continue
                for res in infos:
                    ip = res[4][0]
                    try:
                        r, _ = await self._query(self.id, b"ping", {b"id": self.id}, (ip, port), timeout=4)
                        self._add_node(r.get(b"id", os.urandom(20)) if isinstance(r, dict) else os.urandom(20), ip, port)
                    except Exception:
                        pass
                    break
            except Exception:
                pass
        # populate via find_node
        for _ in range(2):
            if not self.nodes:
                await asyncio.sleep(2)
                continue
            tgt = os.urandom(20)
            for nid, ip, port in list(self.nodes)[:8]:
                try:
                    r, _ = await self._query(tgt, b"find_node",
                                             {b"id": self.id, b"target": tgt}, (ip, port), timeout=4)
                    for nn in _compact_nodes_decode(r.get(b"nodes", b"")):
                        self._add_node(*nn)
                except Exception:
                    pass

    async def get_peers(self, info_hash: bytes, max_peers: int = 50, timeout: float = 25.0) -> list[tuple[str, int]]:
        """Iterative get_peers lookup. Returns [(ip, port)]."""
        if not self.running:
            await self.start(self.port)
        deadline = asyncio.get_running_loop().time() + timeout
        queried: set[tuple[str, int]] = set()
        found: list[tuple[str, int]] = []
        candidates = sorted(self.nodes, key=lambda n: _xor(n[0], info_hash))

        async def _ask(nid, ip, port):
            try:
                r, _ = await self._query(info_hash, b"get_peers",
                                         {b"id": self.id, b"info_hash": info_hash}, (ip, port), timeout=4)
                peers = []
                if b"values" in r and isinstance(r[b"values"], list):
                    for v in r[b"values"]:
                        if isinstance(v, bytes) and len(v) == 6:
                            peers.append((socket.inet_ntoa(v[:4]), struct.unpack(">H", v[4:])[0]))
                for nn in _compact_nodes_decode(r.get(b"nodes", b"")):
                    self._add_node(*nn)
                return peers, sorted(self.nodes, key=lambda n: _xor(n[0], info_hash))
            except Exception:
                return [], []

        # seed with bootstrap if empty
        if not candidates:
            await asyncio.sleep(3)
            candidates = sorted(self.nodes, key=lambda n: _xor(n[0], info_hash))
        alpha = 4
        while asyncio.get_running_loop().time() < deadline and len(found) < max_peers:
            batch = [c for c in candidates if (c[1], c[2]) not in queried][:alpha]
            if not batch:
                break
            for _, ip, port in batch:
                queried.add((ip, port))
            results = await asyncio.gather(*[_ask(nid, ip, port) for nid, ip, port in batch])
            for peers, _ in results:
                for p in peers:
                    if p not in found and p[1]:
                        found.append(p)
                        if len(found) >= max_peers:
                            return found
            candidates = sorted(self.nodes, key=lambda n: _xor(n[0], info_hash))
            if not candidates:
                break
            await asyncio.sleep(0.1)
        return found
