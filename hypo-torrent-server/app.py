#!/usr/bin/env python3
"""hypo — minimal BitTorrent server with Web GUI. Pure stdlib, aarch64-ready.

Run:
    python3 app.py --port 8080 --download-dir ~/downloads --state-dir ~/.hypo
Then open http://<host>:8080/

No third-party dependencies. Works on aarch64 Linux / Termux / Raspberry Pi.
"""
from __future__ import annotations

import argparse
import asyncio
import os
import sys
import threading

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import session as session_mod
import web as web_mod


def parse_args(argv=None):
    p = argparse.ArgumentParser(description="hypo torrent server (pure stdlib)")
    p.add_argument("--host", default="0.0.0.0")
    p.add_argument("--port", type=int, default=8080, help="web GUI port")
    p.add_argument("--download-dir", default=os.path.expanduser("~/hypo-downloads"))
    p.add_argument("--state-dir", default=os.path.expanduser("~/.hypo"))
    p.add_argument("--peer-port", type=int, default=6881, help="BitTorrent listen port")
    p.add_argument("--dht-port", type=int, default=6882, help="DHT UDP port")
    return p.parse_args(argv)


def main(argv=None) -> int:
    args = parse_args(argv)
    loop = asyncio.new_event_loop()

    sess = session_mod.TorrentSession(
        download_dir=args.download_dir, state_dir=args.state_dir,
        listen_port=args.peer_port, dht_port=args.dht_port)

    def _runner():
        asyncio.set_event_loop(loop)
        loop.run_until_complete(sess.start())
        loop.run_forever()

    t = threading.Thread(target=_runner, daemon=True, name="torrent-loop")
    t.start()

    # wait until session loaded
    import time
    for _ in range(100):
        if loop.is_running():
            break
        time.sleep(0.05)

    srv = web_mod.serve(sess, loop, args.host, args.port)
    print(f"hypo web GUI  ->  http://{args.host}:{args.port}/", flush=True)
    print(f"downloads     ->  {os.path.abspath(args.download_dir)}", flush=True)
    print(f"state         ->  {os.path.abspath(args.state_dir)}", flush=True)
    print(f"peer listen   ->  :{args.peer_port}   dht -> :{args.dht_port}", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        print("\nshutting down…")
    finally:
        try:
            fut = asyncio.run_coroutine_threadsafe(sess.stop(), loop)
            fut.result(10)
        except Exception:
            pass
        loop.call_soon_threadsafe(loop.stop)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
