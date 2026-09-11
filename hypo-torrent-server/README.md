# hypo — pure-stdlib torrent server (aarch64)

Runs on any aarch64 Linux (servers, Raspberry Pi, Termux on Android) with only Python 3.9+.

## Run

```bash
python3 app.py --port 8080 --download-dir ~/hypo-downloads --state-dir ~/.hypo
# open http://<host>:8080/
```

Termux:

```bash
pkg install python
python3 app.py --port 8080 --download-dir ~/storage/downloads/hypo --state-dir ~/.hypo
```

No `pip install` needed — zero third-party dependencies, so there is nothing to
compile for aarch64.

## Features (v1)

- `.torrent` (single + multi file), magnet links, `.torrent` URLs
- HTTP + UDP trackers, DHT (`get_peers`) for magnet resolution
- `ut_metadata` fetch to turn magnets into downloadable torrents
- rarest-first download, pipelined requests, SHA1 verification, resume scan
- seeding / upload (serves pieces, unchokes peers, announces `completed`)
- Web GUI (single file, no build step) + REST API
- file download from browser (`/download?ih=…&idx=…` with Range support)
- pause / resume / remove, JSON persistence in `state-dir`

## REST

- `GET /api/torrents` → `{torrents:[…], listen_port, dht_port, download_dir}`
- `POST /api/add` → `{magnet}` | `{url}` | `{torrent_base64}` | multipart `file`
- `POST /api/action` → `{info_hash, action: pause|resume|remove|remove_data}`
- `GET /api/files?ih=` → file list
- `GET /download?ih=&idx=` → file bytes

## Layout

| file | purpose |
|---|---|
| `app.py` | entry point (async engine thread + web server) |
| `web.py` / `index.html` | REST + GUI |
| `session.py` | multi-torrent manager, announce loops |
| `peer.py` | wire protocol + metadata extension |
| `piece_manager.py` | disk layout + verification |
| `tracker.py` | HTTP/UDP trackers |
| `dht.py` | minimal DHT for magnets |
| `torrent.py` / `bencode.py` | parsing |

## Notes / limits

- IPv4-focused (IPv6 peers parsed where offered); DHT uses IPv4 bootstrap.
- Private / ratio enforcement, encryption (MSE), uTP, webseeds, sequential
  streaming are out of scope for v1 — contributions welcome.
- Speeds shown are session-EWMA over 2 s windows.
