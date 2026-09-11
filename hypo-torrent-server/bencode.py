"""Bencode codec — pure stdlib, works on any arch (incl. aarch64)."""
from __future__ import annotations


def encode(value) -> bytes:
    if isinstance(value, int):
        return b"i" + str(value).encode() + b"e"
    if isinstance(value, bytes):
        return str(len(value)).encode() + b":" + value
    if isinstance(value, str):
        b = value.encode("utf-8")
        return str(len(b)).encode() + b":" + b
    if isinstance(value, list):
        return b"l" + b"".join(encode(v) for v in value) + b"e"
    if isinstance(value, dict):
        items = sorted(value.items(), key=lambda kv: kv[0] if isinstance(kv[0], bytes) else str(kv[0]).encode())
        out = b"d"
        for k, v in items:
            out += encode(k) + encode(v)
        return out + b"e"
    raise TypeError(f"cannot bencode {type(value)}")


def decode(data: bytes):
    val, pos = _decode(data, 0)
    # ignore trailing bytes (some trackers pad)
    return val


def _decode(data: bytes, pos: int):
    if pos >= len(data):
        raise ValueError("unexpected end of bencoded data")
    c = data[pos:pos + 1]
    if c == b"i":
        end = data.index(b"e", pos)
        return int(data[pos + 1:end]), end + 1
    if c == b"l":
        pos += 1
        out = []
        while data[pos:pos + 1] != b"e":
            v, pos = _decode(data, pos)
            out.append(v)
        return out, pos + 1
    if c == b"d":
        pos += 1
        out = {}
        while data[pos:pos + 1] != b"e":
            k, pos = _decode(data, pos)
            v, pos = _decode(data, pos)
            out[k] = v
        return out, pos + 1
    if c.isdigit():
        colon = data.index(b":", pos)
        length = int(data[pos:colon])
        start = colon + 1
        end = start + length
        if end > len(data):
            raise ValueError("bencode string overruns buffer")
        return data[start:end], end
    raise ValueError(f"invalid bencode prefix {c!r} at {pos}")
