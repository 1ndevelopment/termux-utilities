"""BitTorrent peer wire protocol (BEP 3) + ut_metadata (BEP 9) extension.
Pure stdlib asyncio. Handles both download and upload on one connection.
"""
from __future__ import annotations

import asyncio
import hashlib
import struct
import time

import bencode

PSTR = b"BitTorrent protocol"
BLOCK = 16384
EXT_HANDSHAKE_ID = 0

# message ids
CHOKE, UNCHOKE, INTERESTED, NOT_INTERESTED, HAVE, BITFIELD, REQUEST, PIECE, CANCEL, EXTENDED = 0, 1, 2, 3, 4, 5, 6, 7, 8, 20


def build_handshake(info_hash: bytes, peer_id: bytes, extension: bool = True) -> bytes:
    reserved = bytearray(8)
    if extension:
        reserved[5] |= 0x10
    return struct.pack(">B", 19) + PSTR + bytes(reserved) + info_hash + peer_id


async def _read_exact(reader: asyncio.StreamReader, n: int) -> bytes:
    data = b""
    while len(data) < n:
        chunk = await reader.read(n - len(data))
        if not chunk:
            raise ConnectionError("peer closed")
        data += chunk
    return data


async def read_handshake(reader: asyncio.StreamReader) -> tuple[bytes, bytes, bytes]:
    hdr = await _read_exact(reader, 1)
    pstrlen = hdr[0]
    rest = await _read_exact(reader, pstrlen + 8 + 20 + 20)
    pstr = rest[:pstrlen]
    reserved = rest[pstrlen:pstrlen + 8]
    info_hash = rest[pstrlen + 8:pstrlen + 28]
    peer_id = rest[pstrlen + 28:pstrlen + 48]
    return pstr, reserved, info_hash, peer_id


def pack_message(msg_id: int, payload: bytes = b"") -> bytes:
    return struct.pack(">I", 1 + len(payload)) + struct.pack(">B", msg_id) + payload


def pack_request(piece: int, begin: int, length: int) -> bytes:
    return pack_message(REQUEST, struct.pack(">III", piece, begin, length))


def pack_piece(piece: int, begin: int, data: bytes) -> bytes:
    return pack_message(PIECE, struct.pack(">II", piece, begin) + data)


def pack_have(piece: int) -> bytes:
    return pack_message(HAVE, struct.pack(">I", piece))


def pack_bitfield(raw: bytes) -> bytes:
    return pack_message(BITFIELD, raw)


def pack_extended(ext_id: int, payload: bytes) -> bytes:
    return pack_message(EXTENDED, struct.pack(">B", ext_id) + payload)


def parse_bitfield(payload: bytes, num_pieces: int) -> list[bool]:
    out = []
    for i in range(num_pieces):
        byte = payload[i // 8] if i // 8 < len(payload) else 0
        out.append(bool(byte & (1 << (7 - (i % 8)))))
    return out


# ---------------- metadata fetch (for magnets) ----------------

async def fetch_metadata(ip: str, port: int, info_hash: bytes, my_id: bytes,
                         timeout: float = 25.0) -> dict:
    """Connect to one peer, use ut_metadata to download the info dict."""
    reader, writer = await asyncio.wait_for(asyncio.open_connection(ip, port), timeout / 3)
    try:
        writer.write(build_handshake(info_hash, my_id, extension=True))
        await writer.drain()
        _pstr, reserved, r_ih, _rpid = await asyncio.wait_for(read_handshake(reader), timeout / 3)
        if r_ih != info_hash:
            raise ConnectionError("info_hash mismatch")
        supports_ext = (reserved[5] & 0x10) != 0

        ut_id = None
        meta_size = None

        async def send_ext_handshake():
            hs = {b"m": {b"ut_metadata": 3}, b"v": b"hypo/1.0"}
            writer.write(pack_extended(EXT_HANDSHAKE_ID, bencode.encode(hs)))
            await writer.drain()

        if supports_ext:
            await send_ext_handshake()

        # wait for extended handshake announcing ut_metadata
        metadata = None
        buf_size = None
        deadline = time.monotonic() + timeout

        async def read_msg():
            ln = await _read_exact(reader, 4)
            (length,) = struct.unpack(">I", ln)
            if length == 0:
                return None, b""
            body = await _read_exact(reader, length)
            return body[0], body[1:]

        # send our handshake first; then loop
        n_pieces = None
        collected: dict[int, bytes] = {}
        # request helper
        async def req_piece(i: int):
            d = {b"msg_type": 0, b"piece": i}
            writer.write(pack_extended(ut_id or 3, bencode.encode(d)))
            await writer.drain()

        # If peer never sends ext handshake, try assuming ut_metadata=3
        while time.monotonic() < deadline:
            try:
                mid, payload = await asyncio.wait_for(read_msg(), max(1.0, deadline - time.monotonic()))
            except asyncio.TimeoutError:
                break
            if mid is None:
                continue
            if mid == EXTENDED and payload:
                ext_id = payload[0]
                body = payload[1:]
                if ext_id == 0:
                    try:
                        d = bencode.decode(body)
                    except Exception:
                        continue
                    m = d.get(b"m", {})
                    if isinstance(m, dict) and b"ut_metadata" in m:
                        ut_id = int(m[b"ut_metadata"])
                    if b"metadata_size" in d:
                        meta_size = int(d[b"metadata_size"])
                        n_pieces = (meta_size + BLOCK - 1) // BLOCK
                        for i in range(n_pieces):
                            await req_piece(i)
                    # re-announce ours in case peer waited
                    continue
                elif ut_id is not None and ext_id == ut_id:
                    # split bencoded dict + trailing bytes
                    try:
                        d, pos = _split_bencode(body)
                    except Exception:
                        continue
                    mt = int(d.get(b"msg_type", -1))
                    if mt == 1:  # data
                        piece = int(d.get(b"piece", -1))
                        total = int(d.get(b"total_size", meta_size or 0))
                        # body[pos:] is metadata bytes
                        collected[piece] = body[pos:]
                        if meta_size is None and total:
                            meta_size = total
                            n_pieces = (meta_size + BLOCK - 1) // BLOCK
                        if n_pieces is not None and len(collected) >= n_pieces:
                            raw = b"".join(collected[i] for i in range(n_pieces))
                            if hashlib.sha1(raw).digest() == info_hash:
                                return bencode.decode(raw)
                            raise ValueError("metadata sha1 mismatch")
                    elif mt == 2:
                        pass
            elif mid == BITFIELD or mid == HAVE or mid == UNCHOKE:
                # peer is ready; if we know ut_id/size, ensure requests sent
                if ut_id is not None and meta_size is not None and not collected:
                    pass
            elif mid == CHOKE:
                pass
            # opportunistic: if we learned size but never requested (no ext hs yet)
            if ut_id is None and supports_ext is False:
                ut_id = 3
            if ut_id is not None and n_pieces is None and meta_size is None:
                # try blind request piece 0 to trigger data/reject revealing size
                pass
        raise TimeoutError("metadata fetch timed out")
    finally:
        try:
            writer.close()
            try:
                await writer.wait_closed()
            except Exception:
                pass
        except Exception:
            pass


def _split_bencode(data: bytes):
    """Decode one bencoded value, return (value, bytes_consumed)."""
    # reuse bencode._decode via re-implementation to get length
    from bencode import _decode as _dec
    v, pos = _dec(data, 0)
    return v, pos


# ---------------- live connection ----------------

class PeerConnection:
    """One TCP connection to a peer, serving one TorrentHandle.

    The handle drives piece selection via `handle.next_blocks(peer, n)`.
    Incoming PIECE data is forwarded to `handle.on_block(peer, piece, begin, data)`.
    Outgoing REQUESTs we serve from handle's piece manager if we have the piece.
    """

    def __init__(self, handle, ip: str, port: int, *, incoming: tuple | None = None):
        self.handle = handle
        self.ip = ip
        self.port = port
        self.incoming = incoming  # (reader, writer) if accepted connection
        self.reader: asyncio.StreamReader | None = None
        self.writer: asyncio.StreamWriter | None = None
        self.send_lock = asyncio.Lock()
        self.peer_choking = True
        self.peer_interested = False
        self.am_interested = False
        self.peer_bitfield: list[bool] | None = None
        self.peer_is_seed = False
        self.ut_id: int | None = None
        self.remote_id: bytes = b""
        self.inflight: dict[tuple[int, int, int], float] = {}
        self.closed = False
        self.last_active = time.monotonic()
        self.downloaded = 0
        self.uploaded = 0

    def addr(self):
        return f"{self.ip}:{self.port}"

    async def _send(self, data: bytes):
        if self.writer is None or self.closed:
            return
        async with self.send_lock:
            try:
                self.writer.write(data)
                await self.writer.drain()
            except Exception:
                self.closed = True
                raise

    async def run_outgoing(self):
        try:
            if self.incoming is None:
                self.reader, self.writer = await asyncio.wait_for(
                    asyncio.open_connection(self.ip, self.port), 10)
                await self._do_handshake_outgoing()
            else:
                self.reader, self.writer = self.incoming
                await self._do_handshake_incoming()
            await asyncio.gather(self._reader_loop(), self._request_loop())
        except (asyncio.CancelledError, Exception):
            pass
        finally:
            await self.close()

    async def _do_handshake_outgoing(self):
        h = self.handle
        await self._send(build_handshake(h.info_hash, h.session.peer_id, True))
        _p, reserved, r_ih, r_pid = await asyncio.wait_for(read_handshake(self.reader), 10)
        if r_ih != h.info_hash:
            raise ConnectionError("info_hash mismatch")
        self.remote_id = r_pid
        await self._post_handshake(reserved)

    async def _do_handshake_incoming(self):
        # server already read handshake; complete it
        h = self.handle
        await self._send(build_handshake(h.info_hash, h.session.peer_id, True))
        await self._post_handshake(b"\x00" * 5 + b"\x10\x00\x00")

    async def _post_handshake(self, reserved: bytes):
        h = self.handle
        # bitfield (omit if we have nothing)
        if h.piece_manager and any(h.piece_manager.have_list):
            await self._send(pack_bitfield(h.piece_manager.bitfield_bytes()))
        # extension handshake
        if reserved[5] & 0x10:
            hs = {b"m": {b"ut_metadata": 3}}
            if h.metadata_size:
                hs[b"metadata_size"] = h.metadata_size
            await self._send(pack_extended(0, bencode.encode(hs)))
        await self._send(pack_message(INTERESTED))
        self.am_interested = True
        # unchoke others quickly so they can download from us (we seed what we have)
        await self._send(pack_message(UNCHOKE))

    async def _reader_loop(self):
        h = self.handle
        assert self.reader is not None
        while not self.closed and h.running:
            ln = await _read_exact(self.reader, 4)
            (length,) = struct.unpack(">I", ln)
            if length == 0:
                continue  # keep-alive
            if length > 2 * 1024 * 1024:
                raise ConnectionError("message too large")
            body = await _read_exact(self.reader, length)
            mid = body[0]
            payload = body[1:]
            self.last_active = time.monotonic()
            if mid == CHOKE:
                self.peer_choking = True
            elif mid == UNCHOKE:
                self.peer_choking = False
            elif mid == INTERESTED:
                self.peer_interested = True
                # unchoke (simple: always unchoke, rely on request serving)
                await self._send(pack_message(UNCHOKE))
            elif mid == NOT_INTERESTED:
                self.peer_interested = False
            elif mid == HAVE:
                if len(payload) >= 4:
                    (idx,) = struct.unpack(">I", payload[:4])
                    h.on_peer_have(self, idx)
            elif mid == BITFIELD:
                if h.num_pieces:
                    self.peer_bitfield = parse_bitfield(payload, h.num_pieces)
                    self.peer_is_seed = all(self.peer_bitfield)
                    h.on_peer_bitfield(self)
            elif mid == REQUEST:
                if len(payload) >= 12:
                    piece, begin, length = struct.unpack(">III", payload[:12])
                    await h.serve_request(self, piece, begin, length)
            elif mid == PIECE:
                if len(payload) >= 8:
                    piece, begin = struct.unpack(">II", payload[:8])
                    data = payload[8:]
                    self.downloaded += len(data)
                    self.inflight.pop((piece, begin, len(data)), None)
                    await h.on_block(self, piece, begin, data)
            elif mid == CANCEL:
                pass
            elif mid == EXTENDED and payload:
                await self._on_extended(payload[0], payload[1:])

    async def _on_extended(self, ext_id: int, body: bytes):
        h = self.handle
        if ext_id == 0:
            try:
                d = bencode.decode(body)
            except Exception:
                return
            m = d.get(b"m", {})
            if isinstance(m, dict) and b"ut_metadata" in m:
                try:
                    self.ut_id = int(m[b"ut_metadata"])
                except Exception:
                    pass
        elif self.ut_id is not None and ext_id == self.ut_id:
            # metadata request from peer (we serve if we have info dict)
            try:
                d, pos = _split_bencode(body)
            except Exception:
                return
            try:
                mt = int(d.get(b"msg_type", -1))
            except Exception:
                return
            if mt == 0 and h.info_dict is not None:
                import bencode as _b
                raw = _b.encode(h.info_dict)
                piece = int(d.get(b"piece", 0))
                start = piece * BLOCK
                chunk = raw[start:start + BLOCK]
                resp = {b"msg_type": 1, b"piece": piece, b"total_size": len(raw)}
                await self._send(pack_extended(self.ut_id, _b.encode(resp) + chunk))

    async def _request_loop(self):
        h = self.handle
        while not self.closed and h.running:
            await asyncio.sleep(0.2)
            if self.peer_choking or h.is_complete():
                continue
            # drop stale inflight (>15s) so we retry
            now = time.monotonic()
            for k, t in list(self.inflight.items()):
                if now - t > 15:
                    self.inflight.pop(k, None)
            want = 5 - len(self.inflight)
            if want <= 0:
                continue
            blocks = h.next_blocks(self, want)
            for piece, begin, length in blocks:
                key = (piece, begin, length)
                if key in self.inflight:
                    continue
                try:
                    await self._send(pack_request(piece, begin, length))
                    self.inflight[key] = now
                except Exception:
                    return

    async def send_have(self, piece: int):
        try:
            await self._send(pack_have(piece))
        except Exception:
            pass

    async def send_piece(self, piece: int, begin: int, data: bytes):
        try:
            await self._send(pack_piece(piece, begin, data))
            self.uploaded += len(data)
        except Exception:
            pass

    async def close(self):
        self.closed = True
        try:
            if self.writer:
                self.writer.close()
                try:
                    await self.writer.wait_closed()
                except Exception:
                    pass
        except Exception:
            pass
        try:
            self.handle.remove_peer(self)
        except Exception:
            pass
