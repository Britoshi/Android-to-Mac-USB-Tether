#!/usr/bin/env bash
# usb-only.sh — route ALL Mac traffic through the phone over USB, with NO Wi-Fi.
#
# Why this exists: macOS's system SOCKS proxy can't give you a no-Wi-Fi setup —
# with no active interface the OS thinks it's offline and apps won't even try.
# This uses tun2socks (a virtual interface so macOS believes it's online and
# every app is captured) + a DNS shim (your usb-proxy is TCP-only, so DNS needs
# to be tunneled over TCP). The default route is flipped with a self-verify +
# auto-revert, so a failed attempt restores your hotspot instead of stranding you.
#
# Usage (must be root for tun/route/DNS):
#   sudo ./usb-only.sh test    # SAFE: prove the data path works, no routing change
#   sudo ./usb-only.sh up      # go live: flip everything, verify, auto-revert on fail
#   sudo ./usb-only.sh down    # restore hotspot routing + DNS
#   sudo ./usb-only.sh status  # show current state

set -uo pipefail

# ── config ───────────────────────────────────────────────────────────────────
SOCKS_HOST="127.0.0.1"; SOCKS_PORT="1080"
ADB_PORT="1080"
TUN="utun123"
TUN_IP="198.18.0.1"            # benchmark range, won't collide with real nets
DNS_SHIM_IP="127.0.0.1"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
case "$(uname -m)" in
    arm64)  T2S_ASSET="tun2socks-darwin-arm64" ;;
    x86_64) T2S_ASSET="tun2socks-darwin-amd64" ;;
    *)      T2S_ASSET="tun2socks-darwin-arm64" ;;
esac
T2S="$SCRIPT_DIR/bin/$T2S_ASSET"
SHIM="$SCRIPT_DIR/dns-shim.py"
STATE_DIR="/tmp/usb-only"
T2S_LOG="$STATE_DIR/tun2socks.log"
SHIM_LOG="$STATE_DIR/dns-shim.log"
PY="$(command -v python3)"

mkdir -p "$STATE_DIR"

die()  { echo "✗ $*" >&2; exit 1; }
info() { echo "→ $*"; }
ok()   { echo "✓ $*"; }

need_root() { [[ $EUID -eq 0 ]] || die "Run with sudo (needs tun/route/DNS access)."; }

# ── adb forward (the USB pipe to the phone proxy) ─────────────────────────────
ensure_forward() {
    command -v adb &>/dev/null || die "adb not found (brew install android-platform-tools)"
    local dev; dev=$(adb devices | awk 'NR>1 && $2=="device"{print $1; exit}')
    [[ -n "$dev" ]] || die "No authorized Android device over USB."
    adb -s "$dev" forward "tcp:$ADB_PORT" "tcp:$ADB_PORT" >/dev/null
    info "adb forward localhost:$ADB_PORT -> phone:$ADB_PORT (device $dev)"
}

# ── proxy liveness: real SOCKS fetch out through Verizon ──────────────────────
proxy_alive() {
    local ip
    ip=$(curl -s --max-time 10 --socks5-hostname "$SOCKS_HOST:$SOCKS_PORT" https://ifconfig.me 2>/dev/null)
    [[ -n "$ip" ]] && { echo "$ip"; return 0; }
    return 1
}

# ── tun2socks lifecycle ───────────────────────────────────────────────────────
ensure_tun2socks() {
    [[ -x "$T2S" ]] && return 0
    info "tun2socks not found — downloading $T2S_ASSET…"
    mkdir -p "$SCRIPT_DIR/bin"
    local ver url
    ver=$(curl -fsSL https://api.github.com/repos/xjasonlyu/tun2socks/releases/latest \
            | grep -o '"tag_name": *"[^"]*"' | cut -d'"' -f4)
    [[ -n "$ver" ]] || die "couldn't reach GitHub to fetch tun2socks (no internet?)"
    url="https://github.com/xjasonlyu/tun2socks/releases/download/${ver}/${T2S_ASSET}.zip"
    curl -fsSL "$url" -o "$STATE_DIR/t2s.zip" || die "tun2socks download failed: $url"
    unzip -o "$STATE_DIR/t2s.zip" -d "$SCRIPT_DIR/bin" >/dev/null || die "unzip failed"
    chmod +x "$T2S"
    ok "tun2socks $ver installed → bin/$T2S_ASSET"
}

start_tun2socks() {
    ensure_tun2socks
    pkill -f "tun2socks-darwin-" 2>/dev/null
    info "starting tun2socks on $TUN"
    "$T2S" -device "$TUN" -proxy "socks5://$SOCKS_HOST:$SOCKS_PORT" -loglevel warn \
        >"$T2S_LOG" 2>&1 &
    echo $! > "$STATE_DIR/tun2socks.pid"
    # wait for the interface to appear
    for _ in $(seq 1 20); do
        ifconfig "$TUN" &>/dev/null && break
        sleep 0.25
    done
    ifconfig "$TUN" &>/dev/null || { cat "$T2S_LOG"; die "tun2socks didn't create $TUN"; }
    ifconfig "$TUN" "$TUN_IP" "$TUN_IP" up
    ifconfig "$TUN" mtu 1400
    ok "tun2socks up, $TUN = $TUN_IP"
}

start_shim() {
    pkill -f "dns-shim.py" 2>/dev/null
    info "starting DNS shim on $DNS_SHIM_IP:53"
    "$PY" "$SHIM" "$DNS_SHIM_IP" "$SOCKS_HOST:$SOCKS_PORT" >"$SHIM_LOG" 2>&1 &
    echo $! > "$STATE_DIR/shim.pid"
    sleep 0.5
}

# ── SAFE test: route ONLY 1.1.1.1 through the tun, prove it relays ────────────
cmd_test() {
    need_root
    ensure_forward
    info "checking phone proxy is alive…"
    local vip; vip=$(proxy_alive) || die "proxy not answering — start usb-proxy on the phone."
    ok "proxy reachable, Verizon IP: $vip"

    start_tun2socks
    start_shim

    echo ""
    info "TEST A — route a single IP (1.1.1.1) through the tun (your hotspot is untouched)…"
    route -n add -host 1.1.1.1 -interface "$TUN" >/dev/null 2>&1
    local code
    code=$(curl -s --max-time 12 -o /dev/null -w "%{http_code}" http://1.1.1.1 2>/dev/null)
    route -n delete -host 1.1.1.1 >/dev/null 2>&1
    if [[ "$code" =~ ^(200|301|302|400|403)$ ]]; then
        ok "tun routing works (HTTP $code via tun2socks → USB → Verizon)"
    else
        echo "✗ tun routing FAILED (got '$code'). tun2socks log:"; tail -5 "$T2S_LOG"
    fi

    echo ""
    info "TEST B — resolve a hostname through the DNS shim…"
    local answer
    answer=$(dig +short +time=6 @"$DNS_SHIM_IP" example.com A 2>/dev/null | head -1)
    if [[ "$answer" =~ ^[0-9] ]]; then
        ok "DNS shim works (example.com → $answer over TCP-via-tunnel)"
    else
        echo "✗ DNS shim FAILED. shim log:"; tail -5 "$SHIM_LOG"
    fi

    echo ""
    info "leaving tun2socks + shim running so you can inspect. Run 'sudo ./usb-only.sh down' to stop."
}

# ── go live: flip default route + DNS, verify, auto-revert on failure ─────────
save_state() {
    route -n get default 2>/dev/null | awk '/gateway:/{print "GW="$2} /interface:/{print "IF="$2}' > "$STATE_DIR/route.bak"
    networksetup -getdnsservers Wi-Fi 2>/dev/null > "$STATE_DIR/dns.bak"
}

go_live() {
    # two-halves trick: override default without deleting it, easy revert
    route -n add -net 0.0.0.0/1   -interface "$TUN" >/dev/null 2>&1
    route -n add -net 128.0.0.0/1 -interface "$TUN" >/dev/null 2>&1
    networksetup -setdnsservers Wi-Fi "$DNS_SHIM_IP" 2>/dev/null
    printf "nameserver %s\n" "$DNS_SHIM_IP" > /etc/resolv.conf 2>/dev/null
    dscacheutil -flushcache 2>/dev/null; killall -HUP mDNSResponder 2>/dev/null
}

revert_live() {
    route -n delete -net 0.0.0.0/1   >/dev/null 2>&1
    route -n delete -net 128.0.0.0/1 >/dev/null 2>&1
    if grep -q "There aren't" "$STATE_DIR/dns.bak" 2>/dev/null; then
        networksetup -setdnsservers Wi-Fi empty 2>/dev/null
    else
        networksetup -setdnsservers Wi-Fi $(cat "$STATE_DIR/dns.bak" 2>/dev/null) 2>/dev/null
    fi
    dscacheutil -flushcache 2>/dev/null; killall -HUP mDNSResponder 2>/dev/null
}

cmd_up() {
    need_root
    ensure_forward
    info "checking phone proxy is alive…"
    local vip; vip=$(proxy_alive) || die "proxy not answering — start usb-proxy on the phone first."
    ok "proxy reachable, Verizon IP: $vip"

    # turn OFF the old system SOCKS proxy method to avoid double-proxying
    for svc in $(networksetup -listallnetworkservices 2>/dev/null | tail -n +2); do
        networksetup -setsocksfirewallproxystate "$svc" off 2>/dev/null || true
    done

    start_tun2socks
    start_shim
    save_state

    info "flipping default route + DNS onto the tunnel…"
    go_live

    info "verifying full path (DNS + routing) through USB…"
    sleep 1
    local out
    out=$(curl -s --max-time 15 https://ifconfig.me 2>/dev/null)
    if [[ "$out" =~ [0-9a-f:.] && -n "$out" ]]; then
        echo ""
        ok "LIVE. All Mac traffic now goes over USB → Verizon. Public IP: $out"
        echo "  Your hotspot is currently still ON but unused — you can turn Wi-Fi OFF now."
        echo "  When done:  sudo ./usb-only.sh down"
    else
        echo ""
        echo "✗ verification failed — auto-reverting to your hotspot so you stay online."
        revert_live
        echo "tun2socks log:"; tail -8 "$T2S_LOG"
        echo "shim log:";      tail -8 "$SHIM_LOG"
        die "did not go live (reverted, you're back on the hotspot)."
    fi
}

cmd_down() {
    need_root
    info "reverting routes + DNS…"
    revert_live
    info "stopping tun2socks + DNS shim…"
    pkill -f "tun2socks-darwin-" 2>/dev/null
    pkill -f "dns-shim.py" 2>/dev/null
    ifconfig "$TUN" down 2>/dev/null || true
    ok "restored. You're back on your normal connection."
}

cmd_status() {
    echo "── default route ──"; route -n get default 2>/dev/null | grep -E "gateway|interface"
    echo "── $TUN ──"; ifconfig "$TUN" 2>/dev/null | grep -E "inet|flags" || echo "(not up)"
    echo "── processes ──"
    pgrep -fl "tun2socks-darwin-" || echo "tun2socks: not running"
    pgrep -fl "dns-shim.py" || echo "dns-shim: not running"
    echo "── resolv.conf ──"; cat /etc/resolv.conf 2>/dev/null | grep nameserver || true
}

case "${1:-help}" in
    test)   cmd_test ;;
    up)     cmd_up ;;
    down)   cmd_down ;;
    status) cmd_status ;;
    *) echo "Usage: sudo $0 {test|up|down|status}";;
esac
