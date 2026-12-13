#!/usr/bin/env python3
"""Tiny UDP probe for NAT behaviour tests (RFC 4787 / 5780 style, not real STUN).

server  --listen IP:PORT [...] --poke-from IP:PORT
        every datagram "probe" gets "seen SRCIP:SRCPORT" back from the socket
        it arrived on; "poke IP:PORT" makes the server send "unsolicited" to
        IP:PORT from the --poke-from socket (an address the client never
        talked to) -> endpoint-independent filtering test.
stun    --bind PORT --server IP:PORT        -> prints the mapped IP:PORT
poke    --bind PORT --server IP:PORT --target IP:PORT
                                            -> prints "got SRC" or "timeout"
listen  --bind PORT [--timeout S]           -> prints "from SRC" for the first
                                               datagram and echoes it back
send    --bind PORT --to IP:PORT [--timeout S]
                                            -> prints "reply-from SRC" or "timeout"
"""
import argparse
import select
import socket
import sys


def addr(s):
    h, p = s.rsplit(":", 1)
    return h, int(p)


def fmt(a):
    return "%s:%d" % a


def sock(bind_port, host="0.0.0.0"):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((host, bind_port))
    return s


def server(a):
    socks = [sock(p, h) for h, p in map(addr, a.listen)]
    ph, pp = addr(a.poke_from)
    poke = sock(pp, ph)
    print("server up", [fmt(s.getsockname()) for s in socks], "poke-from", fmt(poke.getsockname()), flush=True)
    while True:
        r, _, _ = select.select(socks, [], [])
        for s in r:
            data, src = s.recvfrom(2048)
            msg = data.decode(errors="replace").strip()
            if msg == "probe":
                s.sendto(("seen " + fmt(src)).encode(), src)
            elif msg.startswith("poke "):
                tgt = addr(msg.split()[1])
                poke.sendto(b"unsolicited", tgt)
                s.sendto(b"poked", src)
            print("server", fmt(s.getsockname()), "<-", fmt(src), msg, flush=True)


def stun(a):
    s = sock(a.bind)
    s.settimeout(a.timeout)
    s.sendto(b"probe", addr(a.server))
    data, _ = s.recvfrom(2048)
    print(data.decode().split()[1])


def poke(a):
    s = sock(a.bind)
    s.settimeout(a.timeout)
    s.sendto(("poke " + a.target).encode(), addr(a.server))
    srv = addr(a.server)
    try:
        while True:
            data, src = s.recvfrom(2048)
            if data == b"unsolicited":
                print("got", fmt(src))
                return
            if src != srv:
                print("other", fmt(src), data)
    except socket.timeout:
        print("timeout")


def listen(a):
    s = sock(a.bind)
    s.settimeout(a.timeout)
    try:
        data, src = s.recvfrom(2048)
    except socket.timeout:
        print("timeout")
        return
    print("from", fmt(src), flush=True)
    s.sendto(b"echo " + data, src)


def send(a):
    s = sock(a.bind)
    s.settimeout(a.timeout)
    s.sendto(b"hello", addr(a.to))
    try:
        data, src = s.recvfrom(2048)
        print("reply-from", fmt(src))
    except socket.timeout:
        print("timeout")


def main():
    p = argparse.ArgumentParser()
    sp = p.add_subparsers(dest="cmd", required=True)
    x = sp.add_parser("server"); x.add_argument("--listen", nargs="+", required=True); x.add_argument("--poke-from", required=True)
    x = sp.add_parser("stun"); x.add_argument("--bind", type=int, required=True); x.add_argument("--server", required=True)
    x = sp.add_parser("poke"); x.add_argument("--bind", type=int, required=True); x.add_argument("--server", required=True); x.add_argument("--target", required=True)
    x = sp.add_parser("listen"); x.add_argument("--bind", type=int, required=True)
    x = sp.add_parser("send"); x.add_argument("--bind", type=int, required=True); x.add_argument("--to", required=True)
    for n in ("stun", "poke", "listen", "send"):
        sp.choices[n].add_argument("--timeout", type=float, default=3.0)
    a = p.parse_args()
    {"server": server, "stun": stun, "poke": poke, "listen": listen, "send": send}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
