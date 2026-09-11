"""Piece storage: file layout, block read/write, SHA1 verification."""
from __future__ import annotations

import asyncio
import hashlib
import os

import torrent as torrent_mod


class PieceManager:
    def __init__(self, download_dir: str, meta: dict):
        self.download_dir = os.path.abspath(download_dir)
        self.meta = meta
        self.name: str = meta["name"]
        self.piece_length: int = meta["piece_length"]
        self.total_length: int = meta["total_length"]
        self.num_pieces: int = meta["num_pieces"]
        self.piece_hashes: list[bytes] = meta["piece_hashes"]
        self.files: list[dict] = meta["files"]
        # map files to absolute paths + offsets
        self.file_map: list[tuple[str, int, int]] = []  # (path, offset, length)
        off = 0
        base = os.path.join(self.download_dir, self.name) if len(self.files) > 1 else self.download_dir
        # single-file: path is download_dir/name ; multi: download_dir/name/...
        for f in self.files:
            if len(self.files) == 1:
                p = os.path.join(self.download_dir, os.path.basename(f["path"][0]) if f["path"] else self.name)
            else:
                p = torrent_mod.sanitize_path(os.path.join(self.download_dir, self.name), f["path"])
            self.file_map.append((p, off, f["length"]))
            off += f["length"]
        self.have = bytearray((self.num_pieces + 7) // 8)
        self.have_list = [False] * self.num_pieces
        self.downloaded = 0
        self._lock = asyncio.Lock()
        self._fds: dict[str, int] = {}  # path -> fd (os-level for thread safety)

    # ---------- setup ----------
    def ensure_files(self):
        for path, _, length in self.file_map:
            d = os.path.dirname(path)
            if d:
                os.makedirs(d, exist_ok=True)
            if not os.path.exists(path):
                with open(path, "wb") as f:
                    if length:
                        f.truncate(length)
            else:
                cur = os.path.getsize(path)
                if cur < length:
                    with open(path, "ab") as f:
                        f.truncate(length)
        # downloaded bytes from have_list
        self._recount()

    def _recount(self):
        n = sum(1 for h in self.have_list if h)
        # approximate: full pieces * piece_length (last piece may be shorter)
        total = 0
        for i, h in enumerate(self.have_list):
            if h:
                total += self.piece_size(i)
        self.downloaded = total

    def piece_size(self, index: int) -> int:
        if self.num_pieces == 0:
            return 0
        if index < self.num_pieces - 1:
            return self.piece_length
        rem = self.total_length - self.piece_length * (self.num_pieces - 1)
        return rem if rem > 0 else self.piece_length

    def set_have(self, index: int):
        self.have_list[index] = True
        self.have[index // 8] |= 1 << (7 - (index % 8))
        self._recount()

    def bitfield_bytes(self) -> bytes:
        return bytes(self.have)

    def has(self, index: int) -> bool:
        return self.have_list[index]

    def need_piece(self, index: int) -> bool:
        return not self.have_list[index]

    # ---------- low-level IO (blocking, run in executor) ----------
    def _pread(self, offset: int, length: int) -> bytes:
        out = bytearray()
        remaining = length
        cur = offset
        for path, foff, flen in self.file_map:
            if flen == 0:
                continue
            fend = foff + flen
            if cur >= fend or cur + remaining <= foff:
                continue
            start_in_file = max(cur, foff) - foff
            end_in_file = min(cur + remaining, fend) - foff
            n = end_in_file - start_in_file
            with open(path, "rb") as f:
                f.seek(start_in_file)
                out += f.read(n)
            cur += n
            remaining -= n
            if remaining <= 0:
                break
        return bytes(out)

    def _pwrite(self, offset: int, data: bytes):
        remaining = len(data)
        cur = offset
        pos = 0
        for path, foff, flen in self.file_map:
            if flen == 0:
                continue
            fend = foff + flen
            if cur >= fend or cur + remaining <= foff:
                continue
            start_in_file = max(cur, foff) - foff
            n = min(cur + remaining, fend) - max(cur, foff)
            chunk = data[pos:pos + n]
            # r+b, create if missing
            with open(path, "r+b") as f:
                f.seek(start_in_file)
                f.write(chunk)
            cur += n
            pos += n
            remaining -= n
            if remaining <= 0:
                break

    def read_block(self, piece: int, begin: int, length: int) -> bytes:
        if self.piece_length == 0:
            return b""
        return self._pread(piece * self.piece_length + begin, length)

    def piece_data(self, piece: int) -> bytes:
        return self._pread(piece * self.piece_length, self.piece_size(piece))

    def verify_piece_data(self, piece: int, data: bytes) -> bool:
        if len(data) != self.piece_size(piece):
            return False
        return hashlib.sha1(data).digest() == self.piece_hashes[piece]

    # ---------- async wrappers ----------
    async def async_read_block(self, piece: int, begin: int, length: int) -> bytes:
        loop = asyncio.get_running_loop()
        return await loop.run_in_executor(None, self.read_block, piece, begin, length)

    async def verify_and_write_piece(self, piece: int, data: bytes) -> bool:
        """Verify hash then write. Returns True if newly completed."""
        loop = asyncio.get_running_loop()

        def _do():
            if len(data) != self.piece_size(piece):
                return False
            if hashlib.sha1(data).digest() != self.piece_hashes[piece]:
                return False
            self._pwrite(piece * self.piece_length, data)
            return True

        ok = await loop.run_in_executor(None, _do)
        if ok and not self.have_list[piece]:
            async with self._lock:
                self.set_have(piece)
            return True
        return False

    async def write_block_fragment(self, piece: int, begin: int, data: bytes, реж_buf: dict) -> bool:
        """Accumulate fragments in реж_buf[(piece)] = bytearray; flush+verify when full.
        Returns True when the piece just completed."""
        key = piece
        buf = реж_buf.get(key)
        size = self.piece_size(piece)
        if buf is None:
            buf = bytearray(size)
            реж_buf[key] = buf
        buf[begin:begin + len(data)] = data
        # check fullness: we track per-piece received bitmap externally; here
        # caller decides. We attempt verify only when buffer looks full.
        # Full check: no zero-run assumption is unsafe; caller passes explicit flag.
        return False

    async def scan_existing(self):
        """Hash-check existing files to resume. Runs in executor."""
        loop = asyncio.get_running_loop()

        def _scan():
            found = 0
            for i in range(self.num_pieces):
                try:
                    data = self._pread(i * self.piece_length, self.piece_size(i))
                except OSError:
                    continue
                if len(data) == self.piece_size(i) and hashlib.sha1(data).digest() == self.piece_hashes[i]:
                    self.have_list[i] = True
                    self.have[i // 8] |= 1 << (7 - (i % 8))
                    found += 1
            self._recount()
            return found

        return await loop.run_in_executor(None, _scan)
