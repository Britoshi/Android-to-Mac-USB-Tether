# usb-tether-mac

Route your Mac's entire internet connection through an Android phone over the
**USB cable** — with Wi-Fi completely off — so the connection looks like ordinary
on-phone app traffic instead of hotspot/tethering traffic.

```
Mac (all traffic) → utun123 → tun2socks → 127.0.0.1:1080 → adb/USB → phone → usb-proxy → cellular → Internet
Mac (DNS)         → 127.0.0.1:53 → dns-shim → (TCP over the same tunnel) → 1.1.1.1
```

No hotspot API, no USB-tethering interface — just a SOCKS proxy running as a
normal app on the phone, fed by an `adb` byte-pipe over USB.

> [!WARNING]
> **Educational / personal project.** Routing around a carrier's tethering rules
> may violate your plan's Terms of Service. Check your own agreement and use this
> responsibly and at your own risk. Nothing here circumvents data caps, payment,
> or authentication — it only changes which on-device path your traffic takes.

---

## Requirements

**Mac**
- macOS on Apple Silicon or Intel
- [`android-platform-tools`](https://developer.android.com/tools/adb) (`brew install android-platform-tools`)
- `python3` (ships with the Xcode Command Line Tools or Homebrew)
- That's it — `usb-only.sh` downloads `tun2socks` automatically on first run.

**Android phone**
- [Termux](https://termux.dev/) with Rust: `pkg install rust binutils`
- USB debugging enabled (Settings → About → tap *Build Number* 7×, then
  Developer Options → USB Debugging)

---

## Setup

### 1. Build the proxy on the phone (one time)

Copy the `usb-proxy/` folder to the phone (or `adb push usb-proxy/ /data/data/com.termux/files/home/usb-proxy/`),
then in Termux:

```bash
cd ~/usb-proxy
cargo build --release      # binary → target/release/usb-proxy
```

### 2. Add the Mac aliases (one time)

```bash
cat >> ~/.zshrc <<EOF
alias tether='sudo "$PWD/usb-only.sh" up'
alias untether='sudo "$PWD/usb-only.sh" down'
alias tether-status='sudo "$PWD/usb-only.sh" status'
EOF
source ~/.zshrc
```

---

## Usage

**Each session:**

1. **Phone (Termux):** start the proxy and leave it running
   ```bash
   cd ~/usb-proxy && ./target/release/usb-proxy
   # wait for:  [usb-proxy] listening on 0.0.0.0:1080
   ```
2. **Mac:** bring the tunnel up
   ```bash
   tether            # wait for "✓ LIVE"
   ```
3. **Turn Wi-Fi off.** Routing + DNS are already on the tunnel, so nothing breaks.

**When done:**
```bash
untether            # restore normal networking, then turn Wi-Fi back on
tether-status       # show what's currently active
```

`tether` checks the phone proxy first and **auto-reverts to your previous
connection** if the tunnel can't be verified — a failed attempt won't strand you
offline.

---

## How it works

### The core idea

Carriers bill/throttle **hotspot** data separately from **on-phone** data, so they
have to tell the difference between "traffic the phone generated" and "traffic a
laptop pushed through the phone." They detect the latter with signals like the
tethering network path itself and **TTL inspection** (a tethered device's packets
take one extra hop through the phone, arriving with a TTL one lower than the
phone's own traffic).

The trick here: **make the phone itself originate every connection.** `usb-proxy`
is a normal app on the phone. When the Mac wants `example.com`, it doesn't push
packets *through* the phone — it asks the *app on the phone* to open the
connection. To the carrier it's identical to browsing on the phone. Everything
else is plumbing to feed the Mac's traffic into that app.

### The stack, bottom to top

```
┌──────────────────────────── MAC ─────────────────────────────────┐
│  every app  ──IP packets──▶  utun123  ──▶  tun2socks              │
│  DNS query  ──UDP 53──────▶  dns-shim                             │
│                                  │  both speak SOCKS5             │
│                                  ▼                                │
│                          127.0.0.1:1080  (adb listener)          │
└──────────────────────────────────│────────────────────────────────┘
                                    │  USB cable (adb bulk transfer)
┌──────────────────────────────────▼──── PHONE ─────────────────────┐
│                          127.0.0.1:1080  (usb-proxy, SOCKS5)      │
│                     opens a fresh TCP socket *as the phone*       │
└──────────────────────────────────│────────────────────────────────┘
                                    ▼
                          cellular data ──▶ Internet
```

**1. The wire — `adb forward` over USB.** `adb forward tcp:1080 tcp:1080`
creates a raw byte pipe between the Mac's `127.0.0.1:1080` and the phone's
`127.0.0.1:1080`, carried over adb's USB debug channel. It is *not* USB tethering
(no network interface), so the carrier sees nothing on the cable.

**2. The bridge — `usb-proxy` (SOCKS5).** On the phone it listens on
`127.0.0.1:1080`. For each `CONNECT`, it opens a **brand-new TCP socket from the
phone** to the destination and relays bytes. That "as the phone" step is what
makes the traffic look native. It is **TCP-only** (no UDP) — which is why DNS
needs a shim.

**3. The fake interface — `tun2socks` + `utun123`.** A plain SOCKS proxy can't
give a no-Wi-Fi setup: with no active interface, macOS thinks it's offline and
apps won't even try. `tun2socks` creates a virtual interface (`utun123`); we point
the default route at it, so the OS hands *every* outbound packet to tun2socks,
which re-dials each connection as SOCKS5 to `127.0.0.1:1080`. macOS now sees a
live interface → it's "online" with Wi-Fi off, and **all** apps are captured.
(No loop: tun2socks dials `127.0.0.1`, which always routes via `lo0`, never the
default route.)

**4. The DNS shim.** DNS uses UDP, but `usb-proxy` is TCP-only. `dns-shim.py`
listens on `127.0.0.1:53`; for each query it opens a **TCP** connection through
the SOCKS proxy to a real resolver (`1.1.1.1:53`) in DNS-over-TCP format and
returns the answer. We set the Mac's DNS to `127.0.0.1` so everything uses it.

### One request, end to end

Open `https://example.com`, Wi-Fi off:

1. **Resolve** — browser → `127.0.0.1:53` (shim) → SOCKS over USB → phone queries
   `1.1.1.1` → returns the IP.
2. **Connect** — browser dials the IP; default route → `utun123` → tun2socks →
   SOCKS over USB → phone opens TCP to the site.
3. **Talk** — bytes relay both ways. **TLS is end-to-end**; the phone only shuttles
   ciphertext and can't read it.
4. **Carrier's view** — "the phone made a TCP connection to a web server."

### Safety / state

- The route override uses two half-routes (`0.0.0.0/1` + `128.0.0.0/1`) that
  blanket the internet and outrank the real default route *without deleting it* —
  so `untether` just removes two lines.
- `up` verifies the full path and **auto-reverts** on failure.
- The only change that survives a reboot is **Wi-Fi DNS = `127.0.0.1`**; `untether`
  restores it (manual reset: `sudo networksetup -setdnsservers Wi-Fi empty`).

---

## Limitations

- **TCP only.** `usb-proxy` doesn't implement SOCKS5 UDP ASSOCIATE, so UDP traffic
  (QUIC/HTTP-3, some VoIP, etc.) doesn't traverse the tunnel. Most apps fall back
  to TCP; the DNS shim works around DNS specifically.
- **One device.** Re-sharing the tunnel to *other* devices via macOS Internet
  Sharing does **not** work: Internet Sharing only broadcasts from a real network
  service with an active upstream, and `utun123` isn't selectable as a source, so
  macOS silently refuses to start the hotspot.
- **Bandwidth/latency** are whatever your cellular link provides, plus a little
  proxy overhead.
- Background processes (`tun2socks`, `dns-shim`) don't survive a reboot, an
  unplugged cable, or Termux being killed — just run `tether` again.

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| `tether` says proxy not answering | Start `usb-proxy` in Termux on the phone |
| No device found | `adb devices` should show `device`, not `unauthorized`; accept the USB-debugging prompt on the phone |
| Raw IPs work but hostnames don't | DNS shim isn't being used — `untether` then `tether`; check `tether-status` |
| Rebooted, Wi-Fi can't resolve names | `sudo networksetup -setdnsservers Wi-Fi empty` |
| Net dies after unplug / Termux killed | Reconnect, restart `usb-proxy`, run `tether` again |
| `adb forward` fails | `adb kill-server && adb start-server && adb devices` |

---

## Project layout

| Path | Runs on | Purpose |
|------|---------|---------|
| `usb-proxy/` (Rust) | **Phone** | TCP-only SOCKS5 server; re-originates connections as the phone |
| `usb-only.sh` | Mac | Orchestrator: `up` / `down` / `status`, with verify + auto-revert; auto-downloads tun2socks |
| `dns-shim.py` | Mac | UDP→TCP DNS converter (the proxy has no UDP) |
| `mac-tunnel.sh` | Mac | Legacy "simple mode" using the macOS system SOCKS proxy (works only *with* Wi-Fi on) |

---

## License

[MIT](LICENSE)
