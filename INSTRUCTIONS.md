# Android → Mac USB Tunnel (No Tethering)

Routes your Mac's internet through your Android phone over USB-C.
Verizon sees normal app traffic from your phone — no hotspot flag.

```
Mac (all traffic) → localhost:1080 → adb USB → phone:1080 → usb-proxy → Verizon → Internet
```

---

## Prerequisites

**On Mac:**
```bash
brew install android-platform-tools
```

**On Android (Termux):**
```bash
pkg update && pkg upgrade
pkg install rust binutils
```

**USB Debugging must be enabled on Android:**
Settings → About Phone → tap Build Number 7× → Developer Options → USB Debugging ON

---

## One-time setup: Build the proxy on your phone

Copy the `usb-proxy/` folder to your phone, or clone/build directly in Termux.

**Easiest — build in Termux:**
```bash
# In Termux on your phone
cd ~
mkdir usb-proxy && cd usb-proxy
# Copy Cargo.toml and src/main.rs here (or use scp/adb push)

cargo build --release
# Binary ends up at: target/release/usb-proxy
```

**Copy files to phone via adb:**
```bash
# On Mac — push the source
adb push usb-proxy/ /data/data/com.termux/files/home/usb-proxy/

# Then build in Termux (see above)
```

---

## Every time you want to use the tunnel

### Step 1 — Start the proxy on your phone

In Termux:
```bash
cd ~/usb-proxy
./target/release/usb-proxy
# or: cargo run --release
```

You should see:
```
[usb-proxy] listening on 0.0.0.0:1080
```

Leave this running.

### Step 2 — Start the tunnel on Mac

Plug in your phone via USB-C, then:
```bash
./mac-tunnel.sh up
```

This does three things:
1. Detects your phone via adb
2. Forwards `localhost:1080` → `phone:1080` over USB
3. Sets macOS SOCKS5 proxy to `127.0.0.1:1080` on all network interfaces

### Step 3 — Verify

```bash
./mac-tunnel.sh verify
```

Should print your Verizon IP. If it fails, make sure usb-proxy is running on the phone.

### Step 4 — Tear down when done

```bash
./mac-tunnel.sh down
```

Removes the port forward and clears the macOS proxy settings.

---

## Troubleshooting

**Phone not detected by adb:**
```bash
adb devices
# Should show your device as "device", not "unauthorized"
# If unauthorized: check phone screen for USB debugging prompt
```

**Proxy connects but no internet:**
- Make sure Verizon data is on (not Wi-Fi only)
- Check usb-proxy logs in Termux for connection errors

**Mac apps still using Wi-Fi:**
- Some apps ignore system proxy (e.g., certain browsers)
- Force all traffic: turn off Wi-Fi in System Settings while tunnel is up
- Or configure app-level proxy: `127.0.0.1:1080` SOCKS5

**adb forward fails:**
```bash
adb kill-server
adb start-server
adb devices
```

---

## Optional: Run proxy at a custom port

```bash
# On phone (Termux)
./usb-proxy 0.0.0.0:9999

# On Mac — edit mac-tunnel.sh and change:
ADB_LOCAL_PORT="9999"
ADB_REMOTE_PORT="9999"
```

---

## How it works

- `adb forward` creates a raw TCP tunnel over the USB bulk transfer channel — no hotspot API, no tethering flag
- `usb-proxy` is a minimal async SOCKS5 server; each connection opens a socket out through Verizon and relays bytes bidirectionally
- macOS SOCKS5 proxy makes the OS route all application-layer TCP through the proxy transparently
