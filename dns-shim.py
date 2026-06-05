#!/usr/bin/env python3
"""
dns-shim.py — minimal DNS resolver that forwards queries over TCP through a
SOCKS5 proxy. Needed because usb-proxy is TCP-only (no UDP ASSOCIATE), so plain
DNS-over-UDP can't traverse the tunnel.

Flow:  app --UDP--> 127.0.0.1:53 (this shim)
                       |  SOCKS5 CONNECT to <upstream DNS>:53
                       v  DNS-over-TCP (RFC 1035 2-byte length prefix)
                    127.0.0.1:1080 (usb-proxy) --adb/USB--> phone --> Verizon

Usage: sudo python3 dns-shim.py [listen_ip] [socks_host:port]
Defaults: listen 127.0.0.1:53, socks 127.0.0.1:1080
"""
import socket
import struct
import sys
import threading

LISTEN_IP = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1"
LISTEN_PORT = 53
SOCKS_HOST, SOCKS_PORT = (sys.argv[2].split(":") if len(sys.argv) > 2 else ("127.0.0.1", "1080"))
SOCKS_PORT = int(SOCKS_PORT)

# Upstream DNS resolvers (tried in order). All reached over TCP via the proxy.
UPSTREAMS = [("1.1.1.1", 53), ("8.8.8.8", 53), ("9.9.9.9", 53)]
TIMEOUT = 6.0


def socks_connect(dst_ip, dst_port):
    """Open a TCP stream to dst via the SOCKS5 proxy. Returns connected socket."""
    s = socket.create_connection((SOCKS_HOST, SOCKS_PORT), timeout=TIMEOUT)
    s.settimeout(TIMEOUT)
    # greeting: VER=5, 1 method, NO-AUTH
    s.sendall(b"\x05\x01\x00")
    if s.recv(2) != b"\x05\x00":
        s.close()
        raise OSError("socks: no-auth refused")
    # CONNECT, ATYP=IPv4
    req = b"\x05\x01\x00\x01" + socket.inet_aton(dst_ip) + struct.pack(">H", dst_port)
    s.sendall(req)
    rep = s.recv(10)
    if len(rep) < 2 or rep[1] != 0x00:
        s.close()
        raise OSError("socks: connect failed (rep=%r)" % rep)
    return s


def resolve_over_tcp(query):
    """Send a raw DNS query (UDP wire format) upstream over TCP-via-SOCKS."""
    last_err = None
    for ip, port in UPSTREAMS:
        try:
            s = socks_connect(ip, port)
            try:
                s.sendall(struct.pack(">H", len(query)) + query)  # 2-byte len prefix
                hdr = recv_exact(s, 2)
                rlen = struct.unpack(">H", hdr)[0]
                return recv_exact(s, rlen)
            finally:
                s.close()
        except Exception as e:  # noqa: BLE001
            last_err = e
            continue
    raise last_err or OSError("all upstreams failed")


def recv_exact(s, n):
    buf = b""
    while len(buf) < n:
        chunk = s.recv(n - len(buf))
        if not chunk:
            raise OSError("short read")
        buf += chunk
    return buf


def handle(data, addr, sock):
    try:
        answer = resolve_over_tcp(data)
        sock.sendto(answer, addr)
    except Exception as e:  # noqa: BLE001
        sys.stderr.write("[dns-shim] %s -> %s\n" % (addr, e))


def main():
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((LISTEN_IP, LISTEN_PORT))
    sys.stderr.write("[dns-shim] listening %s:%d -> socks %s:%d\n"
                     % (LISTEN_IP, LISTEN_PORT, SOCKS_HOST, SOCKS_PORT))
    while True:
        data, addr = sock.recvfrom(4096)
        threading.Thread(target=handle, args=(data, addr, sock), daemon=True).start()


if __name__ == "__main__":
    main()
