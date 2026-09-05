#!/data/data/com.termux/files/usr/bin/bash
#
# web-server.sh — manage an nginx static file server on Termux
#
# Usage:
#   ./web-server.sh install            install nginx + termux-api
#   ./web-server.sh start              start server (idempotent)
#   ./web-server.sh stop               stop server
#   ./web-server.sh restart
#   ./web-server.sh status
#   ./web-server.sh logs               tail server log
#   ./web-server.sh tunnel             start cloudflared tunnel to localhost:$PORT
#   ./web-server.sh tunnel-stop
#
# Config via env vars (all optional):
#   PORT      default 8080
#   DOCROOT   default $HOME/public
#   BIND      default 127.0.0.1 (use 0.0.0.0 to expose on LAN)

set -euo pipefail

PORT="${PORT:-8080}"
DOCROOT="${DOCROOT:-$HOME/public}"
BIND="${BIND:-127.0.0.1}"

STATE_DIR="$HOME/.web-server"
RUN_DIR="$STATE_DIR/run"
LOG_DIR="$STATE_DIR/logs"
NGINX_CONF="$STATE_DIR/nginx.conf"
PIDFILE="$RUN_DIR/nginx.pid"
LOGFILE="$LOG_DIR/nginx.log"
TUNNEL_PIDFILE="$RUN_DIR/cloudflared.pid"
TUNNEL_LOGFILE="$LOG_DIR/cloudflared.log"

log()  { printf '[web-server] %s\n' "$*" >&2; }
die()  { log "ERROR: $*"; exit 1; }

need_bin() {
    command -v "$1" >/dev/null 2>&1 || die "'$1' not found. Run: $0 install"
}

is_pid_alive() {
    local pid="$1"
    [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

running_pid() {
    # prints pid if the process recorded in $1 is alive, else empty
    local pidfile="$1"
    [[ -f "$pidfile" ]] || return 0
    local pid
    pid="$(cat "$pidfile" 2>/dev/null || true)"
    if is_pid_alive "$pid"; then
        printf '%s' "$pid"
    else
        rm -f "$pidfile"
    fi
}

cmd_install() {
    pkg update -y
    pkg install -y nginx termux-api
    log "installed nginx + termux-api"
    log "cloudflared not in Termux repos; install manually if you want 'tunnel':"
    log "  see https://github.com/cloudflare/cloudflared/releases (aarch64 binary)"
}

gen_nginx_conf() {
    mkdir -p "$STATE_DIR" "$RUN_DIR" "$LOG_DIR" "$DOCROOT"
    if [[ ! -s "$DOCROOT/index.html" ]]; then
        cat > "$DOCROOT/index.html" <<'EOF'
<!doctype html><meta charset="utf-8">
<title>it works</title>
<p>Termux web-server.sh is serving this file.</p>
EOF
    fi

    local mime="$PREFIX/etc/nginx/mime.types"
    local types_line
    if [[ -f "$mime" ]]; then
        types_line="include $mime;"
    else
        types_line=$'types {\n    text/html html htm;\n    text/css css;\n    text/xml xml;\n    text/plain txt;\n    application/javascript js;\n    application/json json;\n    image/png png;\n    image/jpeg jpg jpeg;\n    image/svg+xml svg;\n}\n'
    fi

    cat > "$NGINX_CONF" <<EOF
worker_processes 1;
pid ${PIDFILE};
error_log ${LOG_DIR}/nginx-error.log;

events {
    worker_connections 512;
}

http {
    access_log ${LOG_DIR}/nginx-access.log;
    ${types_line}

    server {
        listen ${BIND}:${PORT};
        server_name _;
        root ${DOCROOT};
        index index.html;
        autoindex off;
    }
}
EOF
}

cmd_start() {
    need_bin nginx
    mkdir -p "$RUN_DIR" "$LOG_DIR"

    local existing
    existing="$(running_pid "$PIDFILE")"
    if [[ -n "$existing" ]]; then
        log "already running (pid $existing) on ${BIND}:${PORT}"
        return 0
    fi

    gen_nginx_conf

    # wake-lock is best-effort: don't fail startup if termux-api isn't installed
    if command -v termux-wake-lock >/dev/null 2>&1; then
        termux-wake-lock
        log "wake-lock acquired"
    else
        log "termux-wake-lock not found (install termux-api) — Android may kill this under memory pressure"
    fi

    nohup nginx -c "$NGINX_CONF" \
        >> "$LOGFILE" 2>&1 &
    local pid=$!
    disown "$pid"

    # verify it didn't die immediately (bad config, port in use, etc.)
    # nginx writes its pid (via the 'pid' directive) once it starts.
    sleep 0.5
    local spid
    spid="$(running_pid "$PIDFILE")"
    if [[ -z "$spid" ]]; then
        rm -f "$PIDFILE"
        if grep -qi 'address already in use' "$LOGFILE" "$LOG_DIR/nginx-error.log" 2>/dev/null; then
            die "port ${PORT} is already in use by another process — try: PORT=8081 $0 start"
        fi
        die "nginx exited immediately, check $LOGFILE"
    fi

    log "started (pid $spid), serving $DOCROOT on http://${BIND}:${PORT}"
}

cmd_stop() {
    local pid
    pid="$(running_pid "$PIDFILE")"
    if [[ -z "$pid" ]]; then
        log "not running"
    else
        kill "$pid"
        for _ in $(seq 1 20); do
            is_pid_alive "$pid" || break
            sleep 0.2
        done
        is_pid_alive "$pid" && kill -9 "$pid" 2>/dev/null || true
        rm -f "$PIDFILE"
        log "stopped (pid $pid)"
    fi

    if command -v termux-wake-unlock >/dev/null 2>&1; then
        termux-wake-unlock
    fi
}

cmd_restart() {
    cmd_stop
    cmd_start
}

cmd_status() {
    local pid
    pid="$(running_pid "$PIDFILE")"
    if [[ -n "$pid" ]]; then
        echo "running (pid $pid) — http://${BIND}:${PORT} -> ${DOCROOT}"
    else
        echo "stopped"
    fi

    local tpid
    tpid="$(running_pid "$TUNNEL_PIDFILE")"
    if [[ -n "$tpid" ]]; then
        echo "tunnel running (pid $tpid) — see: $0 logs-tunnel"
    fi
}

cmd_logs() {
    [[ -f "$LOGFILE" ]] || die "no log file yet — has the server been started?"
    tail -f "$LOGFILE"
}

cmd_tunnel() {
    need_bin cloudflared
    local existing
    existing="$(running_pid "$TUNNEL_PIDFILE")"
    if [[ -n "$existing" ]]; then
        log "tunnel already running (pid $existing)"
        return 0
    fi

    local server_pid
    server_pid="$(running_pid "$PIDFILE")"
    [[ -n "$server_pid" ]] || die "server isn't running — run '$0 start' first"

    mkdir -p "$RUN_DIR" "$LOG_DIR"
    nohup cloudflared tunnel --url "http://${BIND}:${PORT}" \
        >> "$TUNNEL_LOGFILE" 2>&1 &
    local pid=$!
    disown "$pid"
    echo "$pid" > "$TUNNEL_PIDFILE"

    log "tunnel starting (pid $pid) — watch for the public URL:"
    sleep 2
    grep -m1 'trycloudflare.com' "$TUNNEL_LOGFILE" || log "URL not printed yet, check: $0 logs-tunnel"
}

cmd_tunnel_stop() {
    local pid
    pid="$(running_pid "$TUNNEL_PIDFILE")"
    if [[ -z "$pid" ]]; then
        log "tunnel not running"
        return 0
    fi
    kill "$pid" 2>/dev/null || true
    rm -f "$TUNNEL_PIDFILE"
    log "tunnel stopped"
}

cmd_logs_tunnel() {
    [[ -f "$TUNNEL_LOGFILE" ]] || die "no tunnel log yet"
    tail -f "$TUNNEL_LOGFILE"
}

usage() {
    cat <<EOF
Usage: $0 {install|start|stop|restart|status|logs|tunnel|tunnel-stop|logs-tunnel}
EOF
}

main() {
    local cmd="${1:-}"
    case "$cmd" in
        install)      cmd_install ;;
        start)        cmd_start ;;
        stop)         cmd_stop ;;
        restart)      cmd_restart ;;
        status)       cmd_status ;;
        logs)         cmd_logs ;;
        tunnel)       cmd_tunnel ;;
        tunnel-stop)  cmd_tunnel_stop ;;
        logs-tunnel)  cmd_logs_tunnel ;;
        *)            usage; exit 1 ;;
    esac
}

main "$@"
