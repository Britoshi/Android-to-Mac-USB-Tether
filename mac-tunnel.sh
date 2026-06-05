#!/usr/bin/env bash
# mac-tunnel.sh — USB tunnel setup/teardown for Mac ↔ Android (no hotspot)
# Usage:
#   ./mac-tunnel.sh up       # start tunnel
#   ./mac-tunnel.sh down     # stop tunnel
#   ./mac-tunnel.sh status   # check current state

set -euo pipefail

PROXY_HOST="127.0.0.1"
PROXY_PORT="1080"
ADB_LOCAL_PORT="1080"
ADB_REMOTE_PORT="1080"

# ── helpers ──────────────────────────────────────────────────────────────────

die() { echo "✗ $*" >&2; exit 1; }
info() { echo "→ $*"; }

require() {
    command -v "$1" &>/dev/null || die "$1 not found. Install with: brew install $2"
}

# Get the primary network interface name (Wi-Fi or Ethernet, whichever is active)
active_interfaces() {
    networksetup -listallnetworkservices 2>/dev/null | tail -n +2
}

# Set SOCKS5 proxy on all active network services
set_proxy() {
    local host="$1" port="$2"
    while IFS= read -r svc; do
        networksetup -setsocksfirewallproxy "$svc" "$host" "$port" 2>/dev/null || true
        networksetup -setsocksfirewallproxystate "$svc" on 2>/dev/null || true
    done < <(active_interfaces)
}

# Clear SOCKS5 proxy from all network services
clear_proxy() {
    while IFS= read -r svc; do
        networksetup -setsocksfirewallproxystate "$svc" off 2>/dev/null || true
    done < <(active_interfaces)
}

# ── commands ─────────────────────────────────────────────────────────────────

cmd_up() {
    require adb android-platform-tools

    info "Checking for connected Android device..."
    local device
    device=$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')
    [[ -n "$device" ]] || die "No Android device found. Plug in phone and authorize USB debugging."
    info "Device: $device"

    info "Setting up adb port forward: localhost:$ADB_LOCAL_PORT → phone:$ADB_REMOTE_PORT"
    adb -s "$device" forward "tcp:$ADB_LOCAL_PORT" "tcp:$ADB_REMOTE_PORT"

    info "Configuring macOS SOCKS5 proxy → $PROXY_HOST:$PROXY_PORT"
    set_proxy "$PROXY_HOST" "$PROXY_PORT"

    echo ""
    echo "✓ Tunnel is up."
    echo "  Make sure usb-proxy is running on your phone (port $ADB_REMOTE_PORT)."
    echo ""

    cmd_verify
}

cmd_down() {
    info "Removing adb port forward..."
    adb forward --remove "tcp:$ADB_LOCAL_PORT" 2>/dev/null || true

    info "Clearing macOS SOCKS5 proxy..."
    clear_proxy

    echo "✓ Tunnel torn down."
}

cmd_status() {
    echo "── adb forwards ──────────────────────────────"
    adb forward --list 2>/dev/null || echo "(adb not available)"

    echo ""
    echo "── SOCKS proxy settings ──────────────────────"
    while IFS= read -r svc; do
        local state
        state=$(networksetup -getsocksfirewallproxy "$svc" 2>/dev/null || true)
        echo "[$svc]"
        echo "$state"
        echo ""
    done < <(active_interfaces)
}

cmd_verify() {
    echo "── Verifying tunnel ──────────────────────────"
    echo -n "  Public IP via tunnel: "

    # Try to get IP using the SOCKS proxy directly (bypasses any proxy env issues)
    if command -v curl &>/dev/null; then
        local ip
        ip=$(curl -s --max-time 8 --socks5-hostname "$PROXY_HOST:$PROXY_PORT" https://ifconfig.me 2>/dev/null) || true
        if [[ -n "$ip" ]]; then
            echo "$ip  ✓ (Verizon IP — tunnel working)"
        else
            echo "FAILED — proxy may not be reachable yet."
            echo "  Is usb-proxy running on your phone? (./usb-proxy or cargo run --release)"
        fi
    else
        echo "(curl not found, skipping IP check)"
    fi
    echo "─────────────────────────────────────────────"
}

# ── main ─────────────────────────────────────────────────────────────────────

case "${1:-help}" in
    up)     cmd_up ;;
    down)   cmd_down ;;
    status) cmd_status ;;
    verify) cmd_verify ;;
    *)
        echo "Usage: $0 {up|down|status|verify}"
        echo "  up      — forward adb port + set macOS SOCKS5 proxy"
        echo "  down    — remove forward + clear proxy"
        echo "  status  — show current adb forwards and proxy settings"
        echo "  verify  — check public IP through the tunnel"
        ;;
esac
