#!/usr/bin/env python3
"""Raw Ethernet peer for the igc/netcore tests.

QEMU's dgram netdev carries each Ethernet frame (no FCS) as one UDP datagram
between QEMU and this script, so the peer controls every byte on the wire:
it plays the LAN (DHCP server, gateway, hosts) in "raw" mode, or a client
qube in "router" mode, and checks every frame the guest sends (checksums,
minimum size, zeroed padding).

  rawpeer.py raw    --qemu-port Q --my-port P --console FILE [--rx-test none|split|jumbo]
  rawpeer.py router --qemu-port Q --my-port P --console FILE

Prints PASS/FAIL/INFO lines; exit status 1 if anything failed.
"""
import argparse, os, queue, random, re, socket, struct, sys, threading, time

# ---------------------------------------------------------------- packets

def csum(data, init=0):
    if len(data) % 2:
        data += b"\0"
    s = init + sum(struct.unpack("!%dH" % (len(data) // 2), data))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return s

def cks(data, init=0):
    return (~csum(data, init)) & 0xFFFF

def ip2b(ip):
    return socket.inet_aton(ip)

def b2ip(b):
    return socket.inet_ntoa(b)

def mac2b(m):
    return bytes(int(x, 16) for x in m.split(":"))

def b2mac(b):
    return ":".join("%02x" % x for x in b)

BCAST = "ff:ff:ff:ff:ff:ff"

def eth(dst, src, etype, payload):
    return mac2b(dst) + mac2b(src) + struct.pack("!H", etype) + payload

def ipv4(src, dst, proto, payload, ttl=64, ident=None, df=False, mf=False, off=0,
         tos=0, bad=False, options=b"", total=None):
    ihl = 5 + len(options) // 4
    ident = random.randint(0, 0xFFFF) if ident is None else ident
    flags = (0x4000 if df else 0) | (0x2000 if mf else 0) | (off // 8)
    tl = ihl * 4 + len(payload) if total is None else total
    h = struct.pack("!BBHHHBBH4s4s", 0x40 | ihl, tos, tl, ident, flags, ttl, proto, 0,
                    ip2b(src), ip2b(dst)) + options
    c = cks(h)
    if bad:
        c ^= 0x5A5A
    return h[:10] + struct.pack("!H", c) + h[12:] + payload

def pseudo(src, dst, proto, length):
    return csum(ip2b(src) + ip2b(dst) + struct.pack("!BBH", 0, proto, length))

def udp(src, dst, sport, dport, payload, bad=False, zero=False, partial=False):
    """[partial]: as a sender with TX checksum offload leaves it, the folded
    pseudo-header sum only, for the netback to complete."""
    h = struct.pack("!HHHH", sport, dport, 8 + len(payload), 0)
    c = 0 if zero else (cks(h + payload, pseudo(src, dst, 17, 8 + len(payload))) or 0xFFFF)
    if partial:
        c = pseudo(src, dst, 17, 8 + len(payload))
    if bad:
        c ^= 0x1234
    return h[:6] + struct.pack("!H", c) + payload

def tcp(src, dst, sport, dport, seq, ack, flags, payload=b"", win=65535, bad=False, partial=False):
    h = struct.pack("!HHIIBBHHH", sport, dport, seq & 0xFFFFFFFF, ack & 0xFFFFFFFF, 5 << 4,
                    flags, win, 0, 0)
    c = cks(h + payload, pseudo(src, dst, 6, len(h) + len(payload)))
    if partial:
        c = pseudo(src, dst, 6, len(h) + len(payload))
    if bad:
        c ^= 0x00F0
    return h[:16] + struct.pack("!H", c) + h[18:] + payload

def icmp_echo(ident, seq, payload, typ=8, bad=False):
    h = struct.pack("!BBHHH", typ, 0, 0, ident, seq)
    c = cks(h + payload)
    if bad:
        c ^= 0x0F0F
    return h[:2] + struct.pack("!H", c) + h[4:] + payload

def arp(op, sha, spa, tha, tpa):
    return struct.pack("!HHBBH6s4s6s4s", 1, 0x0800, 6, 4, op, mac2b(sha), ip2b(spa),
                       mac2b(tha), ip2b(tpa))

def fragment(ip_src, ip_dst, proto, payload, mtu=1500, ident=None, order=None):
    """Split a transport payload into IPv4 fragments (returns IP packets)."""
    ident = random.randint(0, 0xFFFF) if ident is None else ident
    step = (mtu - 20) // 8 * 8
    pieces = []
    for off in range(0, len(payload), step):
        chunk = payload[off:off + step]
        mf = off + step < len(payload)
        pieces.append(ipv4(ip_src, ip_dst, proto, chunk, ident=ident, mf=mf, off=off))
    if order == "reverse":
        pieces.reverse()
    return pieces

class Parsed:
    pass

def parse(frame):
    p = Parsed()
    p.raw = frame
    p.dst, p.src = b2mac(frame[0:6]), b2mac(frame[6:12])
    p.etype = struct.unpack("!H", frame[12:14])[0] if len(frame) >= 14 else None
    p.ip = p.arp = None
    if p.etype == 0x0806 and len(frame) >= 42:
        (_, _, _, _, op, sha, spa, tha, tpa) = struct.unpack("!HHBBH6s4s6s4s", frame[14:42])
        p.arp = (op, b2mac(sha), b2ip(spa), b2mac(tha), b2ip(tpa))
    elif p.etype == 0x0800 and len(frame) >= 34:
        ihl = (frame[14] & 15) * 4
        tl = struct.unpack("!H", frame[16:18])[0]
        flags = struct.unpack("!H", frame[20:22])[0]
        p.ip = dict(ihl=ihl, total=tl, ident=struct.unpack("!H", frame[18:20])[0],
                    mf=bool(flags & 0x2000), off=(flags & 0x1FFF) * 8, ttl=frame[22],
                    proto=frame[23], src=b2ip(frame[26:30]), dst=b2ip(frame[30:34]),
                    header=frame[14:14 + ihl], payload=frame[14 + ihl:14 + tl])
    return p

def transport_ok(ip):
    """Checksum of an unfragmented (or reassembled) datagram."""
    pl, proto = ip["payload"], ip["proto"]
    if proto == 6:
        return len(pl) >= 20 and csum(pl, pseudo(ip["src"], ip["dst"], 6, len(pl))) == 0xFFFF
    if proto == 17:
        return len(pl) >= 8 and (pl[6:8] == b"\0\0" or
                                  csum(pl, pseudo(ip["src"], ip["dst"], 17, len(pl))) == 0xFFFF)
    if proto == 1:
        return len(pl) >= 8 and csum(pl) == 0xFFFF
    return True

# ---------------------------------------------------------------- results

results = []

def report(kind, name, detail=""):
    results.append((kind, name))
    print("%s %s%s" % (kind, name, (": " + detail) if detail else ""), flush=True)

def check(cond, name, detail=""):
    report("PASS" if cond else "FAIL", name, detail)
    return cond

def info(name, detail=""):
    report("INFO", name, detail)

# ---------------------------------------------------------------- the wire

def udp_queue(port):
    """(bytes waiting, datagrams dropped) at the UDP socket of 127.0.0.1:port:
    what the kernel, not the guest, held back or lost."""
    want = "0100007F:%04X" % port
    with open("/proc/net/udp") as f:
        for line in f:
            w = line.split()
            if w[1] == want:
                return int(w[4].split(":")[1], 16), int(w[-1])
    return 0, 0


class Wire:
    """UDP socket to QEMU; a receive thread that checks every frame from the
    guest, answers ARP/DHCP as configured, and queues the rest."""

    def __init__(self, my_port, qemu_port, min_len):
        self.s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
        self.s.bind(("127.0.0.1", my_port))
        self.qemu = ("127.0.0.1", qemu_port)
        self.min_len = min_len
        self.q = queue.Queue()
        self.handlers = []  # fn(parsed) -> True if consumed
        self.frames = 0
        self.bad = []  # (what, hex) for frames that broke a wire rule
        self.lock = threading.Lock()
        self.guest_mac = None
        self.paced, self.sent = False, 0
        threading.Thread(target=self._rx, daemon=True).start()

    def send(self, frame):
        # QEMU's socket holds about 90 full frames (an ACK takes nearly as
        # much of it as they do), and a peer that sends nothing twice must
        # not lose any there: paced looks for room before every 8th frame
        if self.paced:
            self.sent += 1
            if self.sent % 8 == 0:
                for _ in range(5000):
                    if udp_queue(self.qemu[1])[0] < 64 << 10:
                        break
                    time.sleep(0.001)
        self.s.sendto(frame, self.qemu)

    def _violation(self, what, frame):
        with self.lock:
            if len(self.bad) < 50:
                self.bad.append((what, frame[:80].hex()))

    def _audit(self, p):
        f = p.raw
        if self.min_len and len(f) < self.min_len:
            self._violation("runt %d bytes" % len(f), f)
        if p.ip:
            ip = p.ip
            if csum(ip["header"]) != 0xFFFF:
                self._violation("bad IP header checksum", f)
            end = 14 + ip["total"]
            if end > len(f):
                self._violation("IP total length beyond frame", f)
            elif any(f[end:]):
                self._violation("non-zero padding after IP packet (leak)", f)
            if not ip["mf"] and ip["off"] == 0 and not transport_ok(ip):
                self._violation("bad L4 checksum proto %d" % ip["proto"], f)
        elif p.arp:
            if any(f[42:]):
                self._violation("non-zero padding after ARP (leak)", f)

    def _rx(self):
        while True:
            frame, _ = self.s.recvfrom(65536)
            p = parse(frame)
            with self.lock:
                self.frames += 1
            if self.guest_mac is None and p.etype in (0x0800, 0x0806):
                self.guest_mac = p.src
            self._audit(p)
            if any(h(p) for h in list(self.handlers)):
                continue
            self.q.put((time.time(), p))

    def drain(self):
        while True:
            try:
                self.q.get_nowait()
            except queue.Empty:
                return

    def wait(self, pred, timeout=2.0):
        """First queued frame matching [pred] within [timeout] (others are
        dropped)."""
        end = time.time() + timeout
        while True:
            left = end - time.time()
            if left <= 0:
                return None
            try:
                _, p = self.q.get(timeout=left)
            except queue.Empty:
                return None
            if pred(p):
                return p

    def collect(self, pred, timeout):
        out, end = [], time.time() + timeout
        while time.time() < end:
            try:
                _, p = self.q.get(timeout=max(0.01, end - time.time()))
            except queue.Empty:
                break
            if pred(p):
                out.append(p)
        return out

def reassemble(frags):
    """frags: parsed IPv4 fragments of one datagram -> payload or None."""
    frags = sorted(frags, key=lambda p: p.ip["off"])
    data, expect = b"", 0
    for p in frags:
        if p.ip["off"] != expect:
            return None
        data += p.ip["payload"]
        expect += len(p.ip["payload"])
    if frags and frags[-1].ip["mf"]:
        return None
    return data

def tail(path, pattern, timeout):
    end = time.time() + timeout
    rx = re.compile(pattern)
    while time.time() < end:
        try:
            with open(path, errors="replace") as f:
                for line in f:
                    m = rx.search(line)
                    if m:
                        return m
        except FileNotFoundError:
            pass
        time.sleep(0.2)
    return None

CONNECTED = ["dom0 liteqube.SignalWifi+LN-1", "dom0 liteqube.SignalWifi+AP-Ethernet",
             "dom0 liteqube.SignalWifi+ST-100", "core-tor liteqube.TorSetAP+Ethernet"]
DISCONNECTED = ["dom0 liteqube.SignalWifi+ST-0", "dom0 liteqube.SignalWifi+AP-", "dom0 liteqube.SignalWifi+LN-0"]
CONNECTING = ["dom0 liteqube.SignalWifi+ST-30", "dom0 liteqube.SignalWifi+LN-0"]

def notify_lines(path):
    """The connection notifier's calls ("NOTIFY vm service" lines), in order."""
    out = []
    try:
        with open(path, errors="replace") as f:
            for line in f:
                m = re.search(r"NOTIFY (\S+) (\S+)", line)
                if m:
                    out.append(m.group(1) + " " + m.group(2))
    except FileNotFoundError:
        pass
    return out

def wait_notify(path, start, want, timeout):
    """The calls after the first [start], once they begin with [want] (or at
    [timeout]), and the seconds that took."""
    t0 = time.time()
    while True:
        got = notify_lines(path)[start:]
        if got[:len(want)] == want or time.time() - t0 > timeout:
            return got, time.time() - t0
        time.sleep(0.2)

def hmp_pair(sock_path, first, second, gap):
    """Two monitor commands [gap] seconds apart, over one connection."""
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    s.settimeout(2)
    try:
        s.recv(4096)
        s.sendall(first.encode() + b"\n")
        time.sleep(gap)
        s.sendall(second.encode() + b"\n")
        time.sleep(0.3)
    finally:
        s.close()

def hmp(sock_path, cmd):
    """One QEMU human-monitor command over its unix socket."""
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    s.settimeout(2)
    try:
        s.recv(4096)  # banner and prompt
        s.sendall(cmd.encode() + b"\n")
        time.sleep(0.3)
        return s.recv(4096).decode(errors="replace")
    except socket.timeout:
        return ""
    finally:
        s.close()

def last_debug(path):
    last = None
    try:
        with open(path, errors="replace") as f:
            for line in f:
                if " debug " in line:
                    last = line.strip()
    except FileNotFoundError:
        pass
    return last or ""

def counter(line, name):
    m = re.search(r"\b%s=(\d+)" % re.escape(name), line)
    return int(m.group(1)) if m else None

def debug_lines(path):
    # complete lines only: the guest may be halfway through writing the
    # last one, and a cut line would read as missing counters
    try:
        with open(path, errors="replace") as f:
            return [line.strip() for line in f if " debug " in line and line.endswith("\n")]
    except FileNotFoundError:
        return []

def watch(path, seconds, during=None):
    """The debug lines of the next [seconds], with the guest's clock (ms=);
    [during], if given, runs meanwhile, until the end."""
    n0 = len(debug_lines(path))
    end = time.time() + seconds
    if during:
        during(end)
    while time.time() < end:
        time.sleep(0.1)
    pts = [(counter(l, "ms"), l) for l in debug_lines(path)[n0:]]
    return [p for p in pts if p[0] is not None]

def rates(pts, name):
    """The increase of counter [name] per second between consecutive debug
    lines, by the guest's clock, however fast TCG runs. For sleeps=, the
    driver's wake-ups per second."""
    vals = [(ms, counter(l, name)) for ms, l in pts]
    vals = [v for v in vals if v[1] is not None]
    return [(c2 - c1) * 1000.0 / (m2 - m1) for (m1, c1), (m2, c2) in zip(vals, vals[1:]) if m2 > m1]

def mean_rate(pts, name):
    vals = [(ms, counter(l, name)) for ms, l in pts]
    vals = [v for v in vals if v[1] is not None]
    if len(vals) < 2 or vals[-1][0] <= vals[0][0]:
        return None
    return (vals[-1][1] - vals[0][1]) * 1000.0 / (vals[-1][0] - vals[0][0])

def fmt_rates(rates):
    return ", ".join("%.1f" % r for r in rates) or "no debug lines"

# ---------------------------------------------------------------- DHCP server

class Dhcp:
    """Enough of a DHCP server: OFFER/ACK; renewal #1 ACKed, renewal #2 NAKed,
    then a new address. Leases are short so renewals happen during the run."""

    def __init__(self, wire, my_mac, server_ip, first_ip, second_ip, lease, steady=False):
        self.steady = steady  # every renewal ACKed
        self.w, self.mac, self.sip = wire, my_mac, server_ip
        self.addr = first_ip
        self.second = second_ip
        self.lease = lease
        self.refuse = set()  # requested addresses to NAK
        self.ignore = 0  # REQUESTs to leave unanswered
        self.nak_next = 0  # REQUESTs to NAK, whatever they ask for
        self.ignore_discover = 0  # DISCOVERs to leave unanswered
        self.slow_offers = 0  # DISCOVERs whose OFFER is held back 5 s
        self.discovers = []  # (time, xid)
        self.events = []  # (time, what)
        self.requests_seen = 0
        self.requests = []  # (option 54 or None, option 61 present, ciaddr) of each REQUEST
        wire.handlers.append(self.handle)

    def options(self, msgtype, lease):
        o = bytes([53, 1, msgtype, 54, 4]) + ip2b(self.sip)
        if msgtype != 6:
            o += bytes([1, 4]) + ip2b("255.255.255.0") + bytes([3, 4]) + ip2b(self.sip)
            o += bytes([6, 4]) + ip2b(self.sip) + bytes([51, 4]) + struct.pack("!I", lease)
        return o + b"\xff"

    # siaddr (BOOTP's next server) 0.0.0.0, as busybox udhcpd and ISC dhcpd
    # send it: only option 54 names this server (a client that took siaddr
    # for it, as charrua-client 2.1.1 did, never got a lease on a real LAN)
    def reply(self, xid, chaddr, yiaddr, msgtype, lease):
        bootp = struct.pack("!BBBBIHH4s4s4s4s16s64s128s", 2, 1, 6, 0, xid, 0, 0, b"\0" * 4,
                            ip2b(yiaddr if msgtype != 6 else "0.0.0.0"), b"\0" * 4,
                            b"\0" * 4, chaddr, b"\0" * 64, b"\0" * 128)
        payload = bootp + b"\x63\x82\x53\x63" + self.options(msgtype, lease)
        dst_ip = "255.255.255.255"
        pkt = ipv4(self.sip, dst_ip, 17, udp(self.sip, dst_ip, 67, 68, payload))
        self.w.send(eth(BCAST, self.mac, 0x0800, pkt))

    def handle(self, p):
        if not (p.ip and p.ip["proto"] == 17 and len(p.ip["payload"]) > 8 + 240):
            return False
        u = p.ip["payload"]
        if struct.unpack("!H", u[2:4])[0] != 67:
            return False
        b = u[8:]
        xid = struct.unpack("!I", b[4:8])[0]
        chaddr = b[28:44]
        opts, i, msgtype, want, sid, cid = b[240:], 0, None, None, None, False
        while i < len(opts) and opts[i] != 255:
            if opts[i] == 0:
                i += 1
                continue
            if i + 1 >= len(opts):
                break
            code, ln = opts[i], opts[i + 1]
            if code == 53 and ln >= 1:
                msgtype = opts[i + 2]
            if code == 50 and ln == 4:
                want = b2ip(opts[i + 2:i + 6])
            if code == 54 and ln == 4:
                sid = b2ip(opts[i + 2:i + 6])
            if code == 61 and ln >= 2:
                cid = True
            i += 2 + ln
        if want is None and b[12:16] != b"\0\0\0\0":
            want = b2ip(b[12:16])  # ciaddr: renewing
        now = time.time()
        if msgtype == 1:  # DISCOVER
            if self.ignore_discover > 0:
                self.ignore_discover -= 1
                self.events.append((now, "discover ignored"))
                return True
            self.events.append((now, "discover"))
            self.discovers.append((now, xid))
            if self.slow_offers > 0:
                self.slow_offers -= 1
                threading.Timer(5, self.reply, (xid, chaddr, self.addr, 2, self.lease)).start()
            else:
                self.reply(xid, chaddr, self.addr, 2, self.lease)
        elif msgtype == 3:  # REQUEST
            self.requests.append((sid, cid, b2ip(b[12:16])))
            # RFC 2131 3.1: a REQUEST that names another server (or none)
            # declines this one's offer; answered with silence, as udhcpd
            # and Kea do (renewals, with ciaddr, name no server)
            if b[12:16] == b"\0\0\0\0" and sid != self.sip:
                self.events.append((now, "request naming server %s ignored" % sid))
                return True
            self.requests_seen += 1
            n = self.requests_seen
            if self.ignore > 0:
                self.ignore -= 1
                self.events.append((now, "request%d %s ignored" % (n, want)))
                return True
            self.events.append((now, "request%d %s" % (n, want)))
            if self.nak_next > 0:
                self.nak_next -= 1
                self.reply(xid, chaddr, self.addr, 6, 0)
                self.events.append((now, "nak"))
            elif n == 3 and not self.steady:  # second renewal: refuse, then hand out another address
                self.reply(xid, chaddr, self.addr, 6, 0)
                self.events.append((now, "nak"))
                self.addr, self.lease = self.second, 3600
            elif want in self.refuse:
                self.reply(xid, chaddr, self.addr, 6, 0)
                self.events.append((now, "nak"))
            else:
                self.reply(xid, chaddr, self.addr, 5, self.lease)
                self.events.append((now, "ack %s" % self.addr))
        return True

# ---------------------------------------------------------------- raw tests

def raw_suite(a):
    w = Wire(a.my_port, a.qemu_port, min_len=60)
    PEER_MAC, GW, GUEST, GUEST2, HOST = "02:00:00:00:00:01", "10.9.0.1", "10.9.0.15", "10.9.0.16", "10.9.0.7"
    dhcp = Dhcp(w, PEER_MAC, GW, GUEST, GUEST2, lease=30)
    # at boot, a server slower than the client's 4 s DISCOVER retry (the
    # first 3 OFFERs come 5 s late; then on time, so a client that cannot
    # take a late one still gets a lease, at its 4th try)
    if a.rx_test == "none":
        dhcp.slow_offers = 3

    def arp_responder(p):  # answer for the gateway and the test host
        if p.arp and p.arp[0] == 1 and p.arp[4] in (GW, HOST):
            w.send(eth(p.src, PEER_MAC, 0x0806, arp(2, PEER_MAC, p.arp[4], p.src, p.arp[2])))
            return True
        return False
    w.handlers.append(arp_responder)

    m = tail(a.console, r"TEST raw-ready", 300)
    rq = list(dhcp.requests)
    check(bool(rq) and rq[0][0] == GW and rq[0][1],
          "the first DHCPREQUEST names the OFFER's server (option 54, the OFFER's siaddr being 0.0.0.0) and carries the client id (option 61)",
          "no REQUEST" if not rq else "option 54 %s, option 61 %s" % (rq[0][0], "present" if rq[0][1] else "absent"))
    if not check(m is not None, "guest up (DHCP lease from the peer)"):
        return
    if a.rx_test == "none":
        # its retries keep the transaction id, so the late OFFER matches (a
        # fresh id per try would have the client ignore every late one)
        ev = [(t, k) for t, k in dhcp.events if k == "discover" or k.startswith("ack")]
        t0 = ev[0][0] if ev else time.time()
        t_ack = next((t for t, k in ev if k.startswith("ack")), None)
        xs = list(dhcp.discovers)
        info("DHCP at boot, the server 5 s late",
             ", ".join("%s@%.1f" % (k, t - t0) for t, k in ev[:6])
             + "; DISCOVER xids " + " ".join("%08x" % x for _, x in xs))
        check(t_ack is not None and t_ack - t0 <= 7,
              "a server that takes 5 s to OFFER: lease from the first one, about 5 s after the first DISCOVER",
              "no ACK" if t_ack is None else "%.1f s" % (t_ack - t0))
        check(len(xs) >= 2 and len({x for _, x in xs}) == 1, "DISCOVER retries keep their transaction id",
              "%d DISCOVERs, %d ids" % (len(xs), len({x for _, x in xs})))
    got, _ = wait_notify(a.console, 0, CONNECTED, 10)
    time.sleep(4)  # a second announcement would have come by now (3 s debounce)
    got = notify_lines(a.console)
    check(got == CONNECTED, "notified at boot: connected, once (LN-1, AP-Ethernet, ST-100, TorSetAP), nothing before",
          "; ".join(got[:6]))
    gmac = w.guest_mac
    info("guest MAC", gmac)
    rx_test = a.rx_test
    w.drain()

    def ping(size, dst_mac=None, ident=0x4242, seq=1, mangle=None, timeout=1.0, ip_dst=GUEST, **ipkw):
        payload = os.urandom(size)
        ic = icmp_echo(ident, seq, payload)
        if mangle == "icmp":
            ic = icmp_echo(ident, seq, payload, bad=True)
        pkt = ipv4(HOST, ip_dst, 1, ic, bad=(mangle == "ip"), **ipkw)
        w.send(eth(dst_mac or gmac, PEER_MAC, 0x0800, pkt))
        r = w.wait(lambda p: p.ip and p.ip["proto"] == 1 and p.ip["dst"] == HOST and
                   p.ip["payload"][:1] == b"\0" and
                   struct.unpack("!HH", p.ip["payload"][4:8]) == (ident, seq), timeout)
        return r, payload

    # -- ARP
    w.send(eth(BCAST, PEER_MAC, 0x0806, arp(1, PEER_MAC, HOST, "00:00:00:00:00:00", GUEST)))
    r = w.wait(lambda p: p.arp and p.arp[0] == 2 and p.arp[2] == GUEST)
    check(r is not None and r.arp[1] == gmac and r.arp[4] == HOST, "ARP reply for our address")
    w.send(eth(BCAST, PEER_MAC, 0x0806, arp(1, PEER_MAC, HOST, "00:00:00:00:00:00", "10.9.0.99")))
    check(w.wait(lambda p: p.arp and p.arp[0] == 2, 1.0) is None, "no ARP reply for someone else's address")

    # -- the NIC's checksum verdicts (RX checksum offload on), as the driver
    #    reads them from each descriptor (csum_good/ip/bad/none in its debug
    #    line); every frame is still delivered, and the stack checks it
    def csum_counts():
        n0 = len(debug_lines(a.console))
        end = time.time() + 5
        while time.time() < end and len(debug_lines(a.console)) <= n0:
            time.sleep(0.1)
        last = debug_lines(a.console)[-1:]
        return {k: (counter(last[0], "csum_" + k) if last else None) for k in ("good", "ip", "bad", "none")}
    c0 = csum_counts()
    for i in range(5):
        sp = 40000 + i
        for proto, seg in ((17, udp(HOST, GUEST, sp, 9, b"x" * 64)), (6, tcp(HOST, GUEST, sp, 9, 1, 0, 0x02)),
                           (17, udp(HOST, GUEST, sp, 9, b"x" * 64, bad=True)),
                           (6, tcp(HOST, GUEST, sp, 9, 1, 0, 0x02, bad=True))):
            w.send(eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, proto, seg)))
        w.send(eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 17, udp(HOST, GUEST, sp, 9, b"x" * 64), bad=True)))
        time.sleep(0.05)
    for i in range(5):
        ping(64, seq=9000 + i, timeout=1.0)
    c1 = csum_counts()
    d = {k: (c1[k] - c0[k] if None not in (c0[k], c1[k]) else None) for k in c0}
    check(None not in d.values() and d["good"] >= 10 and d["bad"] == 15 and d["ip"] >= 5,
          "the NIC's checksum verdicts, read from the descriptors: 10 right TCP/UDP, 15 errors "
          "(TCP, UDP, IP header), 5 pings with only the IP header checked",
          "good=%s bad=%s ip=%s none=%s" % (d["good"], d["bad"], d["ip"], d["none"]))

    # -- TCP segmentation offload: the guest hands the NIC one large TCP
    #    frame (Nic.write_tso); on the wire, segments of MSS payload bytes,
    #    each no more than 1514 bytes, its headers right (the audit checks
    #    every checksum), the options repeated, sequence numbers in order, IP
    #    ids counting up, FIN and PSH on the last only, together the payload
    TS_OPTS = b"\x01\x01\x08\x0a\x01\x02\x03\x04\x05\x06\x07\x08"
    def tso(size, mss, opts):
        sport, dport = random.randint(20000, 30000), random.randint(30001, 40000)
        seq = random.randint(0, 0xFFFFFFFF)
        def mine(p):
            return (p.ip is not None and p.ip["proto"] == 6 and len(p.ip["payload"]) >= 20
                    and struct.unpack("!HH", p.ip["payload"][:4]) == (sport, dport))
        cmd = "tso %d %d %d %d %d %d %s" % (size, mss, sport, dport, seq, opts, PEER_MAC)
        w.drain()
        w.send(eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 17, udp(HOST, GUEST, 40000, 9000, cmd.encode()))))
        segs = w.collect(mine, 3.0)
        probs, data, ids, hl = [], b"", [], 20 + (12 if opts else 0)
        last_flags = []
        for k, p in enumerate(segs):
            t = p.ip["payload"]
            doff, flags, last = (t[12] >> 4) * 4, t[13], k == len(segs) - 1
            pl = t[doff:]
            if len(p.raw) > 1514:
                probs.append("segment %d is %d bytes" % (k, len(p.raw)))
            if doff != hl or (opts and t[20:32] != TS_OPTS):
                probs.append("segment %d: TCP header %d bytes%s" % (k, doff, "" if doff != hl else ", options differ"))
            if struct.unpack("!I", t[4:8])[0] != (seq + len(data)) & 0xFFFFFFFF:
                probs.append("segment %d: sequence number off" % k)
            if not last and len(pl) != mss:
                probs.append("segment %d: %d payload bytes" % (k, len(pl)))
            # FIN and PSH (0x09) cleared on all but the last; on the last the
            # I226 keeps them (its last-segment flag mask, logged at boot),
            # QEMU's igb clears them too: reported, not checked
            if not last and flags & 0x09:
                probs.append("segment %d: flags %#x" % (k, flags))
            if last:
                last_flags.append(flags)
            if not struct.unpack("!H", p.raw[20:22])[0] & 0x4000:
                probs.append("segment %d: DF lost" % k)
            ids.append(p.ip["ident"])
            data += pl
        n_exp = -(-size // mss)
        if len(segs) != n_exp:
            probs.append("%d segments, not %d" % (len(segs), n_exp))
        if data != bytes(i % 251 for i in range(size)):
            probs.append("payload %d bytes%s" % (len(data), ", content differs" if len(data) == size else ""))
        if ids and ids != [(ids[0] + k) & 0xFFFF for k in range(len(ids))]:
            probs.append("IP ids %s" % ids[:4])
        return probs, len(segs), last_flags
    results = []
    for size, mss, opts in ((30000, 1460, 0), (65495, 1460, 0), (10000, 536, 1), (100, 1460, 0)):
        probs, n, lf = tso(size, mss, opts)
        results.append((size, mss, opts, probs, n))
    info("TSO: last segments' TCP flags (FIN PSH ACK sent; QEMU clears FIN and PSH)",
         " ".join("%#x" % f for f in lf))
    check(all(not r[3] for r in results),
          "TSO: one large TCP frame sent as MSS-sized segments, headers and payload right "
          "(30000 B at 1460, 65495 B at 1460, 10000 B at 536 with options, 100 B)",
          "; ".join("%d/%d%s: %s" % (s, m, "+opts" if o else "", ", ".join(p[:3]) if p else "%d ok" % n)
                    for s, m, o, p, n in results))
    probs, n, _ = tso(1000, 1461, 0)
    check(n == 0 and tail(a.console, r"TEST tso refused 1000 bytes, mss 1461", 2) is not None,
          "TSO refused when a segment would exceed 1514 bytes (MSS 1461 with 40 bytes of headers)",
          "%d segments" % n)
    # A TSO packet's descriptors come back together, once the NIC has set DD
    # on its last one: a reclaim waiting for DD on the context descriptor
    # would never get past it, and the ring would stay full
    lines = [p[1] for p in watch(a.console, 5)]
    check(any(counter(l, "tx_clean") == counter(l, "tx_tail") for l in lines),
          "TX ring drained after TSO (tx_clean = tx_tail in a debug line)",
          lines[-1][-160:] if lines else "no debug line")

    # -- every frame size: ICMP echo, payload 0..1472 (frames 42..1514)
    limit = 1472 if rx_test != "split" else 1024 - 42
    bad_sizes, t0 = [], time.time()
    for size in range(0, 1473):
        if size > limit and size % 10:
            continue  # expected losses: sample them, each costs a timeout
        r, payload = ping(size, seq=size, timeout=1.0 if size <= limit else 0.2)
        ok = r is not None and r.ip["payload"][8:] == payload
        if (size <= limit) != ok:
            bad_sizes.append(size)
    check(not bad_sizes, "ICMP echo at every size 0..1472 (expect replies up to %d)" % limit,
          "%.1f s%s" % (time.time() - t0, ", wrong at %s" % bad_sizes[:10] if bad_sizes else ""))

    # -- checksum verification by the stack (tcpip): informational, the
    #    driver delivers frames as they are
    r, _ = ping(64, mangle="ip")
    info("tcpip answers a ping with a bad IP header checksum", "yes" if r else "no (dropped)")
    r, _ = ping(64, mangle="icmp")
    info("tcpip answers a ping with a bad ICMP checksum", "yes" if r else "no (dropped)")

    def udp_echo(payload, bad=False, zero=False, sport=40000):
        w.send(eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 17, udp(HOST, GUEST, sport, 7, payload, bad=bad, zero=zero))))
        return w.wait(lambda p: p.ip and p.ip["proto"] == 17 and p.ip["payload"][:4] == struct.pack("!HH", 7, sport), 1.0)

    data = os.urandom(512)
    r = udp_echo(data, sport=40001)
    check(r is not None and r.ip["payload"][8:] == data, "UDP echo")
    r = udp_echo(data, zero=True, sport=40002)
    check(r is not None and r.ip["payload"][8:] == data, "UDP echo, sender without checksum (0)")
    r = udp_echo(data, bad=True, sport=40003)
    info("tcpip echoes UDP with a bad checksum", "yes" if r else "no (dropped)")

    def syn(port, bad=False, sport=41000):
        w.send(eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 6, tcp(HOST, GUEST, sport, port, 1000, 0, 0x02, bad=bad))))
        r = w.wait(lambda p: p.ip and p.ip["proto"] == 6 and p.ip["payload"][:4] == struct.pack("!HH", port, sport), 1.0)
        if r is not None:  # reset what we opened
            seq = struct.unpack("!I", r.ip["payload"][4:8])[0]
            w.send(eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 6, tcp(HOST, GUEST, sport, port, 1001, seq + 1, 0x14))))
        return r
    r = syn(7, sport=41001)
    check(r is not None and r.ip["payload"][13] & 0x12 == 0x12, "TCP SYN -> SYN-ACK")
    r = syn(7, bad=True, sport=41002)
    info("tcpip answers a SYN with a bad TCP checksum", "yes" if r else "no (dropped)")

    # -- oversize and jumbo frames: none may be delivered, whole or in part
    before = last_debug(a.console)
    if before is None:  # the first counter line comes 2 s after boot
        tail(a.console, r" debug ", 5)
        before = last_debug(a.console)
    sizes = [1515, 1518, 1519, 1522, 1600, 2000, 2047, 2048, 2049, 3000, 4000, 8000, 9000, 9014, 9018, 12000, 16000]
    replies = 0
    for i, size in enumerate(sizes):
        payload = os.urandom(size - 14 - 20 - 8)
        pkt = ipv4(HOST, GUEST, 1, icmp_echo(0x7777, i, payload))
        w.send(eth(gmac, PEER_MAC, 0x0800, pkt))
        if w.wait(lambda p: p.ip and p.ip["proto"] == 1 and p.ip["dst"] == HOST and
                  p.ip["payload"][4:6] == b"\x77\x77", 0.5):
            replies += 1
    # The same sizes again (and, with 1 KB buffers, legal frames that span
    # two), each frame a small echo request padded out: whatever part of such
    # a frame got through (its first receive buffer, say) would hold a
    # complete request and be answered. The largest frame one buffer holds,
    # built the same way, must be answered (the control).
    def padded_echo(size, seq):
        frame = eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 1, icmp_echo(0x7778, seq, b"part")))
        return frame + os.urandom(size - len(frame))
    def is_padded_reply(p):
        return p.ip and p.ip["proto"] == 1 and p.ip["dst"] == HOST and p.ip["payload"][4:6] == b"\x77\x78"
    ctl = limit + 42
    w.send(padded_echo(ctl, 999))
    control = w.wait(is_padded_reply, 1.0)
    psizes = sizes + ([1025, 1300, 1514] if rx_test == "split" else [])
    partial = 0
    for i, size in enumerate(psizes):
        w.send(padded_echo(size, i))
        if w.wait(is_padded_reply, 0.5):
            partial += 1
    # an 802.1Q-tagged echo: the tag is legal on the wire, we do not do VLANs
    tagged = mac2b(gmac) + mac2b(PEER_MAC) + b"\x81\x00\x00\x05\x08\x00" + \
        ipv4(HOST, GUEST, 1, icmp_echo(0x7777, 99, os.urandom(100)))
    w.send(tagged)
    vlan_reply = w.wait(lambda p: p.ip and p.ip["payload"][4:6] == b"\x77\x77", 0.5)
    time.sleep(2.5)
    after = last_debug(a.console)
    check(replies == 0, "%d oversize/jumbo frames (1515..16000 bytes) not delivered" % len(sizes),
          "%d replies" % replies)
    check(control is not None, "control: a %d-byte frame (one receive buffer) holding a small echo request and "
          "padding is answered" % ctl)
    check(partial == 0, "%d oversize or buffer-spanning frames holding a small echo request in their first bytes: "
          "no part delivered" % len(psizes), "%d replies" % partial)
    check(vlan_reply is None, "802.1Q-tagged frame not taken as untagged")
    for name in ("oversize", "rx_errors", "rx_multi"):
        b, c = counter(before, name), counter(after, name)
        if b is not None and c is not None:
            info("driver counter %s +%d" % (name, c - b))
    r, _ = ping(min(1000, limit), seq=7001)
    check(r is not None, "ping still works after the jumbo burst")

    # -- frames for others: unicast filter, multicast
    r, _ = ping(64, dst_mac="02:00:00:00:00:99", seq=7002)
    check(r is None, "frame to another unicast MAC ignored")
    r, _ = ping(64, dst_mac="01:00:5e:00:00:01", seq=7003)
    check(r is None, "frame to a multicast MAC ignored")
    r, _ = ping(64, dst_mac=BCAST, seq=7004)
    info("ping in a broadcast frame answered", "yes" if r else "no")

    # -- fragments
    if rx_test == "split":
        info("SKIP 3 fragment checks", "full-size fragments span two 1 KB buffers, which the driver drops")
    else:
        payload = os.urandom(4000)
        ic = icmp_echo(0x5151, 1, payload)
        for order in (None, "reverse"):
            for f in fragment(HOST, GUEST, 1, ic, order=order):
                w.send(eth(gmac, PEER_MAC, 0x0800, f))
            frs = w.collect(lambda p: p.ip and p.ip["proto"] == 1 and p.ip["dst"] == HOST, 1.5)
            data = reassemble(frs)
            check(data is not None and data[8:] == payload and csum(data) == 0xFFFF,
                  "4000-byte ping in fragments (%s order), fragmented reply" % (order or "in"),
                  "%d reply fragments" % len(frs))
        # a fragment that never completes, an overlapping pair, a fragment past 64 KB
        f = fragment(HOST, GUEST, 1, icmp_echo(0x5252, 1, os.urandom(3000)))
        w.send(eth(gmac, PEER_MAC, 0x0800, f[0]))
        ov = os.urandom(800)
        w.send(eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 17, ov[:400], ident=0x99, mf=True, off=0)))
        w.send(eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 17, ov, ident=0x99, mf=False, off=200)))
        w.send(eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 17, os.urandom(100), ident=0x98, off=65528)))
        w.send(eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 17, os.urandom(16), ident=0x97, mf=True, off=8)))
        r, _ = ping(200, seq=7005)
        check(r is not None, "alive after incomplete, overlapping and out-of-range fragments")

    # -- IP options, lying lengths, runts
    r, _ = ping(64, seq=7006, options=b"\x01\x01\x01\x01")
    info("ping with IP options (4 NOPs) answered", "yes" if r else "no")
    weird = [
        eth(gmac, PEER_MAC, 0x0800, b""),
        eth(gmac, PEER_MAC, 0x0800, b"\x45"),
        eth(gmac, PEER_MAC, 0x0806, b"\x00\x01"),
        eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 1, icmp_echo(1, 1, b"x" * 40), total=1400)),
        eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 1, icmp_echo(1, 1, b"x" * 40), total=10)),
        eth(gmac, PEER_MAC, 0x0800, b"\x4f" + os.urandom(40)),
        eth(gmac, PEER_MAC, 0x0800, b"\x46" + b"\x00" * 19),
        eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 6, b"\x00\x07")),
        eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 17, b"\x00\x07\x00\x07\x00\x03\x00\x00")),
        eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 17, b"\x00\x43\x00\x44\x00\x08\x00\x00")),
        eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 17, udp(HOST, GUEST, 67, 68, b"\x02" * 300))),
        b"\x00" * 14,
        mac2b(gmac),
    ]
    for f in weird:
        w.send(f)
    r, _ = ping(200, seq=7007)
    check(r is not None, "alive after %d malformed and truncated frames" % len(weird))

    # -- fuzz: random frames, including at the DHCP client (UDP 67->68)
    rnd = random.Random(1)
    for i in range(3000):
        kind = rnd.randrange(6)
        dst = gmac if rnd.random() < 0.8 else BCAST
        if kind == 0:
            f = eth(dst, PEER_MAC, rnd.choice([0x0800, 0x0806, 0x86DD, rnd.randrange(65536)]),
                    bytes(rnd.randrange(256) for _ in range(rnd.randrange(0, 1500))))
        elif kind == 1:  # IPv4 with random header fields
            hdr = bytearray(ipv4(HOST, GUEST, rnd.choice([1, 6, 17, rnd.randrange(256)]),
                                 bytes(rnd.randrange(256) for _ in range(rnd.randrange(0, 600)))))
            for _ in range(rnd.randrange(1, 4)):
                hdr[rnd.randrange(20)] = rnd.randrange(256)
            f = eth(dst, PEER_MAC, 0x0800, bytes(hdr))
        elif kind == 2:  # DHCP-looking garbage
            body = bytearray(os.urandom(rnd.randrange(0, 600)))
            if len(body) > 240:
                body[236:240] = b"\x63\x82\x53\x63"
            f = eth(dst, PEER_MAC, 0x0800, ipv4(GW, "255.255.255.255" if dst == BCAST else GUEST, 17,
                                                 udp(GW, GUEST, 67, 68, bytes(body))))
        elif kind == 3:  # TCP with random flags/options to the echo port
            seg = bytearray(tcp(HOST, GUEST, 42000 + i, 7, rnd.randrange(1 << 32), rnd.randrange(1 << 32),
                                rnd.randrange(256), os.urandom(rnd.randrange(0, 200))))
            seg[12] = rnd.choice([0x50, 0x60, 0xF0, 0x00, 0x40])
            f = eth(dst, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 6, bytes(seg)))
        elif kind == 4:  # ARP garbage
            f = eth(dst, PEER_MAC, 0x0806, bytes(rnd.randrange(256) for _ in range(rnd.randrange(0, 60))))
        else:  # ICMP with random types
            body = bytes([rnd.randrange(256)]) + os.urandom(rnd.randrange(3, 300))
            f = eth(dst, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 1, body[:2] + b"\0\0" + body[2:]))
        w.send(f)
        if i % 200 == 199:
            time.sleep(0.05)
    time.sleep(1)
    w.drain()
    r, _ = ping(300, seq=7008, timeout=3)
    check(r is not None, "alive after 3000 random frames")
    # about 500 of them were ARP frames that do not parse: the ARP library
    # logs each at info level, and only the first and then one in 1024 of a
    # packet-path library's messages reach the console
    text = open(a.console, errors="replace").read()
    nparse = len(re.findall(r"\[ARP\] Failed to parse ARP frame", text))
    check(nparse <= 3, "per-packet messages of the libraries rate-limited", "%d ARP parse errors logged" % nparse)

    # -- flood: more frames than the RX ring holds, as fast as we can send
    t0 = time.time()
    for i in range(20000):
        w.send(eth(gmac, PEER_MAC, 0x0800, ipv4(HOST, GUEST, 17, udp(HOST, GUEST, 50000, 9, b"f" * 18))))
    dt = time.time() - t0
    time.sleep(2)
    w.drain()
    r, _ = ping(100, seq=7009, timeout=3)
    check(r is not None, "alive after a 20000-frame flood", "%.0f frames/s offered" % (20000 / dt))

    # -- DHCP: renewal at T1 (15 s of a 30 s lease) ACKed, the next NAKed
    m = tail(a.console, r"TEST dhcp-changed", 80)
    ev = dhcp.events
    kinds = [e[1] for e in ev]
    info("DHCP events", ", ".join("%s@%.1f" % (k, t - ev[0][0]) for t, k in ev))
    req = [t for t, k in ev if k.startswith("request")]
    if len(req) >= 2:
        t1 = req[1] - req[0]
        check(13 <= t1 <= 18, "first renewal at T1 (half of a 30 s lease)", "%.1f s" % t1)
    else:
        check(False, "first renewal at T1", "only %d REQUESTs" % len(req))
    check("nak" in kinds and kinds.index("nak") < len(kinds) - 1 and "discover" in kinds[kinds.index("nak"):],
          "after a NAK the client starts over with DISCOVER")
    check(m is not None and tail(a.console, r"TEST dhcp-changed %s" % re.escape(GUEST2), 1) is not None,
          "new address from the second lease reported (on_change)")

    # -- link flap: the cable comes back in "another network" whose server
    #    NAKs the old address and offers a new one
    if a.monitor:
        GUEST3 = "10.9.0.17"
        dhcp.refuse.add(GUEST2)
        dhcp.addr = GUEST3
        dhcp.lease = 40  # renewal at 20 s, for the test after this one
        n0 = len(dhcp.events)
        t_off = time.time()
        hmp(a.monitor, "set_link peer off")
        down = tail(a.console, r"link down", 10)
        t_down = time.time() - t_off
        hmp(a.monitor, "set_link peer on")
        m = tail(a.console, r"TEST dhcp-changed 10\.9\.0\.17", 40)
        info("DHCP after the link flap", ", ".join(k for _, k in dhcp.events[n0:]))
        check(down is not None and t_down <= 2.0,
              "link loss seen by the driver within 2 s (it samples the link once a second)",
              "%.1f s" % t_down)
        check(m is not None, "link back: lease re-confirmed at once, NAK, new address (not at T1, an hour away)")
        r, _ = ping(64, seq=7100, timeout=3)
        check(r is not None, "traffic flows after the link flap")

        # -- the link drops and returns while a renewal waits for its answer
        #    (the server ignores that REQUEST): the client confirms the lease
        #    as soon as it sees the link back (it samples it once a second),
        #    not when that 10 s wait ends, nor half the remaining lease later
        def dhcp_event(start, pred, timeout):
            end = time.time() + timeout
            while time.time() < end:
                for t, k in dhcp.events[start:]:
                    if pred(k):
                        return t
                time.sleep(0.1)
            return None
        n1 = len(dhcp.events)
        dhcp.ignore = 1
        t_ign = dhcp_event(n1, lambda k: k.endswith("ignored"), 35)
        t_on = None
        if t_ign is not None:
            time.sleep(1)
            def downs():
                return len(re.findall(r"link down", open(a.console, errors="replace").read()))
            n_down = downs()
            hmp(a.monitor, "set_link peer off")
            end = time.time() + 10  # off until the driver has seen it (it samples about once a second)
            while time.time() < end and downs() == n_down:
                time.sleep(0.1)
            hmp(a.monitor, "set_link peer on")
            t_on = time.time()
        t_next = dhcp_event(n1, lambda k: k.startswith("request") and not k.endswith("ignored"), 40)
        info("DHCP around a flap during a renewal",
             ", ".join("%s@%.1f" % (k, t - (t_ign or t)) for t, k in dhcp.events[n1:]))
        check(t_on is not None and t_next is not None and t_next - t_on <= 5,
              "link back during an unanswered renewal: lease confirmed at once, not when its 10 s wait ends",
              "next REQUEST %s s after the link came back (%s s after the ignored one)"
              % (("%.1f" % (t_next - t_on), "%.1f" % (t_next - t_ign)) if t_on and t_next else ("never", "-")))

        # -- notifications from the driver's link hook and DHCP's bound hook
        #    (3 s debounce; the guest's notifier has 50 tokens, so the rate
        #    limit, tested in the notify suite, does not come into it)
        info("notifications so far", "; ".join(notify_lines(a.console)))
        time.sleep(4)  # the second flap's last change has held the 3 s debounce
        so_far = notify_lines(a.console)
        check(so_far == CONNECTED,
              "nothing announced since the boot: the T1 renewal, the NAK and new lease, and both flaps above sent nothing",
              "; ".join(so_far[:8]))
        n2 = len(so_far)
        hmp(a.monitor, "set_link peer off")
        got, dt = wait_notify(a.console, n2, DISCONNECTED, 25)
        check(got[:3] == DISCONNECTED, "link down 3 s and more: notified disconnected (ST-0, AP-, LN-0)",
              "%.1f s; %s" % (dt, "; ".join(got[:3])))
        n3 = len(notify_lines(a.console))
        hmp(a.monitor, "set_link peer on")
        got, dt = wait_notify(a.console, n3, CONNECTED, 30)
        check(got[:4] == CONNECTED, "link back, lease confirmed: notified connected",
              "%.1f s; %s" % (dt, "; ".join(got[:4])))
        n4 = len(notify_lines(a.console))
        hmp(a.monitor, "set_link peer off")
        wait_notify(a.console, n4, DISCONNECTED, 25)
        n5 = len(notify_lines(a.console))
        dhcp.ignore = 1  # the confirming REQUEST: no answer, so no lease for 10 s
        hmp(a.monitor, "set_link peer on")
        got, dt = wait_notify(a.console, n5, CONNECTING, 25)
        check(got[:2] == CONNECTING, "link back, lease not confirmed yet: notified connecting (ST-30, LN-0)",
              "%.1f s; %s" % (dt, "; ".join(got[:2])))
        got, dt = wait_notify(a.console, n5, CONNECTING + CONNECTED, 45)
        check(got[:6] == CONNECTING + CONNECTED, "then the lease: notified connected",
              "%.1f s; %s" % (dt, "; ".join(got[:5])))

        # -- a NAK, then the DISCOVER after it lost: the client starts over
        #    when the renewal's 10 s wait ends, not half the remaining lease
        #    later
        nk = len(dhcp.events)
        dhcp.nak_next, dhcp.ignore_discover = 1, 1
        t_nak = dhcp_event(nk, lambda k: k == "nak", 35)
        t_disc = dhcp_event(nk, lambda k: k == "discover", 60)
        info("DHCP around a NAK and a lost DISCOVER",
             ", ".join("%s@%.1f" % (k, t - (t_nak or t)) for t, k in dhcp.events[nk:]))
        check(t_nak is not None and t_disc is not None and t_disc - t_nak <= 15,
              "a NAK and a lost DISCOVER: DISCOVER again when the renewal's wait ends",
              "%s s after the NAK" % ("%.1f" % (t_disc - t_nak) if t_nak and t_disc else "never"))
        r, _ = ping(64, seq=7102, timeout=5)
        check(r is not None, "traffic flows after the NAK")

        # -- polling when idle (once, in the default layout): a second after
        #    the last traffic the driver sleeps 10 ms between polls, about
        #    100 wake-ups a second where it had 1000; broadcasts for other
        #    hosts (a LAN's ARP chatter) are delivered but do not end that
        if rx_test == "none":
            time.sleep(1.5)
            quiet = watch(a.console, 6.5)
            r = rates(quiet, "sleeps")
            check(r and 20 <= min(r) <= 150,
                  "idle: about 100 wake-ups a second (10 ms polls a second after the last traffic), not 1000",
                  "sleeps per second between debug lines: " + fmt_rates(r))
            NOISE = "02:00:00:00:00:09"
            def noise(end):
                while time.time() < end:
                    w.send(eth(BCAST, NOISE, 0x0806, arp(1, NOISE, "10.9.0.98", "00:00:00:00:00:00", "10.9.0.99")))
                    time.sleep(0.3)
            noisy = watch(a.console, 6.5, noise)
            r = rates(noisy, "sleeps")
            check(r and 20 <= min(r) <= 150,
                  "an ARP broadcast for another host every 300 ms does not keep the driver from its 10 ms polls",
                  "sleeps per second: " + fmt_rates(r))
            # rounds are 10 ms apart here: a link check every so many rounds
            # would come about every 10 s
            lc = [mean_rate(quiet, "link_checks"), mean_rate(noisy, "link_checks")]
            check(None not in lc and all(0.6 <= x <= 1.5 for x in lc),
                  "idle, the link is still sampled about once a second (by the clock, not by poll rounds)",
                  "samples per second: " + fmt_rates([x for x in lc if x is not None]))

        # -- link flaps shorter than the once-a-second sample: seen through
        #    ICR's latched link change, so each has the lease confirmed at
        #    once, as a longer one does. QEMU renegotiates for 500 ms when
        #    the link comes back, so a 50 ms flap is a 550 ms outage: a
        #    sample alone would see about half of them (all 6: about 3%)
        def n_of(pat):
            return len(re.findall(pat, open(a.console, errors="replace").read()))
        seen = []
        for i in range(6):
            time.sleep(1)
            n_dn, n_lsc, n_ev = n_of(r"link down"), n_of(r"\(ICR\.LSC\)"), len(dhcp.events)
            hmp_pair(a.monitor, "set_link peer off", "set_link peer on", 0.05)
            t_req = dhcp_event(n_ev, lambda k: k.startswith("request"), 4)
            how = "missed" if n_of(r"link down") == n_dn else "ICR.LSC" if n_of(r"\(ICR\.LSC\)") > n_lsc else "sample"
            seen.append((how, t_req is not None))
        check(all(h != "missed" and q for h, q in seen),
              "six 50 ms link flaps (550 ms outages): each seen and the lease confirmed at once",
              "; ".join("%s, %s" % (h, "REQUEST" if q else "no REQUEST") for h, q in seen))
        r, _ = ping(64, seq=7103, timeout=5)
        check(r is not None, "traffic flows after the short flaps")

        allowed = set(CONNECTED + DISCONNECTED + CONNECTING)
        odd = [c for c in notify_lines(a.console) if c not in allowed]
        check(not odd, "every notification is one of the 6 calls core-net makes", "; ".join(odd[:3]))

    # -- every frame the guest sent
    check(not w.bad, "all %d frames from the guest: >= 60 bytes, valid checksums, zero padding" % w.frames,
          "; ".join("%s [%s]" % b for b in w.bad[:3]))


# ---------------------------------------------------------------- router tests

class MiniTcp:
    """Just enough TCP for a client behind the router: handshake, windowed
    send with go-back-N retransmission, in-order receive, FIN."""

    def __init__(self, w, mac, gw_mac, src, dst, sport, dport, partial=False):
        self.w, self.mac, self.gw, self.src, self.dst = w, mac, gw_mac, src, dst
        self.partial = partial  # checksums left to the netback (TX offload)
        self.sport, self.dport = sport, dport
        self.iss = random.randint(0, 1 << 31)
        self.snd_una = self.snd_nxt = self.iss
        self.rcv_nxt = None
        self.received = b""
        self.peer_win = 0

    def seg(self, flags, payload=b"", seq=None):
        s = self.snd_nxt if seq is None else seq
        pkt = ipv4(self.src, self.dst, 6, tcp(self.src, self.dst, self.sport, self.dport, s,
                                                 self.rcv_nxt or 0, flags, payload, partial=self.partial))
        self.w.send(eth(self.gw, self.mac, 0x0800, pkt))

    def mine(self, p):
        return (p.ip and p.ip["proto"] == 6 and p.ip["src"] == self.dst and
                p.ip["payload"][:4] == struct.pack("!HH", self.dport, self.sport))

    def handle(self, p):
        h = p.ip["payload"]
        seq, ack = struct.unpack("!II", h[4:12])
        off = (h[12] >> 4) * 4
        flags = h[13]
        self.peer_win = struct.unpack("!H", h[14:16])[0]
        data = h[off:]
        if flags & 0x10 and (ack - self.snd_una) % (1 << 32) <= (self.snd_nxt - self.snd_una) % (1 << 32):
            self.snd_una = ack
        if self.rcv_nxt is not None and data:
            if seq == self.rcv_nxt:
                self.received += data
                self.rcv_nxt = (self.rcv_nxt + len(data)) % (1 << 32)
            self.seg(0x10)
        if flags & 0x01 and self.rcv_nxt is not None and seq == self.rcv_nxt:
            self.rcv_nxt = (self.rcv_nxt + 1) % (1 << 32)
            self.seg(0x10)
            return "fin"
        return flags

    def connect(self, timeout=3):
        self.seg(0x02)
        self.snd_nxt = (self.snd_nxt + 1) % (1 << 32)
        p = self.w.wait(self.mine, timeout)
        if p is None or p.ip["payload"][13] & 0x12 != 0x12:
            return p
        self.rcv_nxt = (struct.unpack("!I", p.ip["payload"][4:8])[0] + 1) % (1 << 32)
        self.handle(p)
        self.seg(0x10)
        return p

    def echo(self, data, timeout=30):
        """Send [data], expect it back."""
        end = time.time() + timeout
        base = self.snd_una
        mss = 1400
        while time.time() < end and len(self.received) < len(data):
            sent = (self.snd_nxt - base) % (1 << 32)
            acked = (self.snd_una - base) % (1 << 32)
            window = min(self.peer_win or 8192, 32768)
            if sent < len(data) and sent - acked < window:
                chunk = data[sent:sent + mss]
                self.seg(0x18, chunk)
                self.snd_nxt = (self.snd_nxt + len(chunk)) % (1 << 32)
                continue
            p = self.w.wait(self.mine, 0.3)
            if p is None:  # go back N
                self.snd_nxt = self.snd_una
                continue
            self.handle(p)
        return self.received[:len(data)] == data


def router_suite(a):
    w = Wire(a.my_port, a.qemu_port, min_len=0)
    CMAC, CIP, GW = "00:16:3e:5e:6c:00", "10.137.0.50", "10.137.0.1"
    HOST = "10.0.2.2"  # QEMU user network: the host

    # host-side services reached through the router and QEMU's NAT
    def tcp_echo_server(port):
        srv = socket.socket()
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", port))
        srv.listen(8)
        def serve(c):
            with c:
                while True:
                    d = c.recv(65536)
                    if not d:
                        return
                    c.sendall(d)
        def loop():
            while True:
                c, _ = srv.accept()
                threading.Thread(target=serve, args=(c,), daemon=True).start()
        threading.Thread(target=loop, daemon=True).start()
    hits = {"8009": 0}
    def tcp_trap(port):
        srv = socket.socket()
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", port))
        srv.listen(4)
        def loop():
            while True:
                c, _ = srv.accept()
                hits[str(port)] += 1
                c.close()
        threading.Thread(target=loop, daemon=True).start()
    udp_seen = set()  # every datagram the host's UDP echo server got
    def udp_echo_server(port):
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.bind(("127.0.0.1", port))
        def loop():
            while True:
                d, peer = s.recvfrom(65536)
                udp_seen.add(d)
                s.sendto(d, peer)
        threading.Thread(target=loop, daemon=True).start()
    tcp_echo_server(8003)
    udp_echo_server(8004)
    tcp_trap(8009)

    m = tail(a.console, r"TEST router-ready", 300)
    if not check(m is not None, "router up (uplink lease from QEMU)"):
        return
    m = tail(a.console, r"TEST router-uplink (\S+)", 5)
    info("uplink", m.group(1) if m else "?")

    # ARP for our gateway
    w.send(eth(BCAST, CMAC, 0x0806, arp(1, CMAC, CIP, "00:00:00:00:00:00", GW)))
    r = w.wait(lambda p: p.arp and p.arp[0] == 2 and p.arp[2] == GW, 2)
    if not check(r is not None, "ARP: the router answers for the client gateway"):
        return
    gmac = r.arp[1]
    # Qubes netvms proxy-ARP on client links (mirage-firewall answers for
    # every address but the client's own), the link is point-to-point
    w.send(eth(BCAST, CMAC, 0x0806, arp(1, CMAC, CIP, "00:00:00:00:00:00", "10.137.0.77")))
    r = w.wait(lambda p: p.arp and p.arp[0] == 2, 1)
    check(r is not None and r.arp[1] == gmac, "ARP: proxy answer for another address, with the router's MAC")
    w.send(eth(BCAST, CMAC, 0x0806, arp(1, CMAC, CIP, "00:00:00:00:00:00", CIP)))
    check(w.wait(lambda p: p.arp and p.arp[0] == 2, 1) is None, "ARP: no answer for the client's own address")

    def send_ip(pkt):
        w.send(eth(gmac, CMAC, 0x0800, pkt))

    def udp_roundtrip(payload, dst=HOST, dport=8004, sport=None, bad=False, zero=False, badip=False,
                      src=CIP, timeout=3, fragments=False, partial=False):
        sport = sport or random.randint(20000, 60000)
        seg = udp(src, dst, sport, dport, payload, bad=bad, zero=zero, partial=partial)
        if fragments:
            for f in fragment(src, dst, 17, seg):
                send_ip(f)
        else:
            send_ip(ipv4(src, dst, 17, seg, bad=badip))
        frs = w.collect(lambda p: p.ip and p.ip["proto"] == 17 and p.ip["dst"] == src, timeout) \
            if fragments or len(payload) > 1472 else \
            [x for x in [w.wait(lambda p: p.ip and p.ip["proto"] == 17 and p.ip["dst"] == src and
                                (p.ip["off"] > 0 or p.ip["payload"][2:4] == struct.pack("!H", sport)), timeout)] if x]
        if not frs:
            return None
        if len(frs) == 1 and not frs[0].ip["mf"] and frs[0].ip["off"] == 0:
            whole, first = frs[0].ip["payload"], frs[0]
        else:
            whole, first = reassemble(frs), frs[0]
        if whole is None:
            return None
        ok_ck = csum(whole, pseudo(first.ip["src"], src, 17, len(whole))) == 0xFFFF or whole[6:8] == b"\0\0"
        return dict(src=first.ip["src"], sport=struct.unpack("!H", whole[0:2])[0], data=whole[8:], ck=ok_ck)

    if a.suite == "router-hostile":
        # the unikernel runs with --uplink=hostile: a second client,
        # 10.137.0.51, that logs whatever reaches it, and a lease whose
        # gateway and resolver are that client's address, as a rogue DHCP
        # server could hand out. Nothing of this client's may reach it.
        C2 = "10.137.0.51"
        sport = random.randint(20000, 60000)
        send_ip(ipv4(CIP, C2, 17, udp(CIP, C2, sport, 9999, b"to the 'gateway'")))
        got = tail(a.console, r"TEST client2-received proto=17 dport=9999", 1.5)
        check(got is None, "hostile lease: packet to the 'gateway' (another client) not delivered to it")
        q = struct.pack("!HHHHHH", 0x4242, 0x0100, 1, 0, 0, 0) + b"\x07example\x03com\x00" + struct.pack("!HH", 1, 1)
        send_ip(ipv4(CIP, "10.139.1.1", 17, udp(CIP, "10.139.1.1", sport + 1, 53, q)))
        got = tail(a.console, r"TEST client2-received proto=17 dport=53", 1.5)
        check(got is None, "hostile lease: DNS not redirected to the 'resolver' (another client)")
        data = os.urandom(500)
        r = udp_roundtrip(data)
        check(r is not None and r["data"] == data, "hostile lease: on-link host still reached through NAT")
        return

    data = os.urandom(1000)
    r = udp_roundtrip(data)
    check(r is not None and r["data"] == data and r["src"] == HOST and r["ck"], "UDP through NAT and back")

    if a.suite == "router-idle":
        # the unikernel runs with --idle-poll-ms=1000: a second after the
        # last traffic the uplink is polled every second, but a client's
        # packet going out ends that sleep, so the answer is not held for it
        time.sleep(1.5)
        r = rates(watch(a.console, 6.5), "sleeps")
        check(r and 0.5 <= min(r) <= 5, "idle with --idle-poll-ms=1000: about 1 wake-up a second",
              "sleeps per second between debug lines: " + fmt_rates(r))
        before = debug_lines(a.console)[-1:]
        rtts = []
        for i in range(5):
            # half-way through the first long sleep (it starts a second after
            # the last answer): one the poller ended itself would be at once
            # followed by fast polls, as the write marks traffic, and would
            # hide a missing wake
            time.sleep(1.5)
            t0 = time.time()
            r = udp_roundtrip(b"after a quiet spell %d" % i, timeout=3)
            rtts.append(time.time() - t0 if r is not None and r["data"].startswith(b"after") else None)
        time.sleep(2.5)  # a debug line after the last one
        after = debug_lines(a.console)[-1:]
        woken = counter(after[0], "woken") - counter(before[0], "woken") if before and after else None
        ok = sorted(x for x in rtts if x is not None)
        check(len(ok) == 5 and ok[2] < 0.15,
              "a client's packet ends the uplink's 1 s sleep: the answer after a quiet spell is not held",
              "round trips (ms): " + ", ".join("%.0f" % (x * 1000) if x is not None else "lost" for x in rtts))
        check(woken is not None and woken >= 3, "those sleeps were ended by the writes", "woken +%s" % woken)
        return

    # An ICMP error from a client is translated by the inner header it
    # carries (mirage-nat), so a client can aim one at any NAT entry,
    # another client's included: it must never be sent on a client link.
    # Aimed here at the response side of the client's own UDP flow, whose
    # NAT port the router's nat-trace log gives.
    sport = random.randint(20000, 60000)
    r = udp_roundtrip(b"icmp-error probe", sport=sport)
    m = tail(a.console, r"NAT udp %s:%d > %s:8004 = udp (\S+):(\d+) > " % (re.escape(CIP), sport, re.escape(HOST)), 3)
    if check(r is not None and m is not None, "NAT translation in the nat-trace log"):
        up, xp = m.group(1), int(m.group(2))
        inner = ipv4(up, HOST, 17, udp(up, HOST, xp, 8004, b"12345678"))[:28]
        err = struct.pack("!BBHI", 3, 3, 0, 0) + inner
        err = err[:2] + struct.pack("!H", cks(err)) + err[4:]
        w.drain()
        send_ip(ipv4(CIP, HOST, 1, err))
        back = w.wait(lambda p: p.ip and p.ip["proto"] == 1 and p.ip["payload"][0] == 3, 1.5)
        check(back is None, "client ICMP error matching a NAT entry not sent back onto a client link")

    # More unanswered ARP queries than the 64 waiting slots (a client probing
    # dead LAN addresses) must not hold up a next hop that is resolved, nor
    # make the router broadcast for every address: once the slots are full,
    # it looks up only hops that have answered before. A lookup broadcasts
    # 6 times over about 8 s, so 64 of them send at most 384 frames.
    def fresh_debug(old, timeout=5):
        end = time.time() + timeout
        while time.time() < end:
            cur = last_debug(a.console)
            if cur is not None and cur != old:
                return cur
            time.sleep(0.2)
        return None
    def tx_of(line):
        m = line and re.search(r" tx (\d+);", line)
        return int(m.group(1)) if m else None
    before = fresh_debug(None)
    for i in range(200):
        dst = "10.0.2.%d" % (20 + i)
        send_ip(ipv4(CIP, dst, 17, udp(CIP, dst, 40000 + i, 9, b"probe")))
    r = udp_roundtrip(b"after the probes", timeout=2)
    check(r is not None and r["data"] == b"after the probes",
          "200 unanswered ARP queries do not block traffic to a resolved next hop")
    time.sleep(10)  # every lookup the probes started has timed out
    after = fresh_debug(before)
    sent = tx_of(after) - tx_of(before) if tx_of(before) is not None and tx_of(after) is not None else None
    capped = counter(after, "arp_drops") - counter(before, "arp_drops") if before and after else None
    check(sent is not None and sent <= 64 * 6 + 40 and capped is not None and capped >= 200 - 64 - 4,
          "200 dead LAN addresses: lookups for the 64 waiting packets only",
          "uplink sent %s frames meanwhile, %s probes dropped at the cap" % (sent, capped))
    r = udp_roundtrip(data, zero=True)
    check(r is not None and r["data"] == data, "UDP without checksum (0) forwarded")
    big = os.urandom(3000)
    r = udp_roundtrip(big, fragments=True)
    check(r is not None and r["data"] == big and r["ck"], "3000-byte UDP: fragments reassembled, NATed, reply re-fragmented")

    # checksum enforcement: the router must not forward (and so "repair") these
    r = udp_roundtrip(data, bad=True, timeout=1.5)
    check(r is None, "UDP with a bad checksum dropped, not forwarded with a fresh one")
    r = udp_roundtrip(data, badip=True, timeout=1.5)
    check(r is None, "packet with a bad IP header checksum dropped")
    # a reply to a spoofed source would not come back to this link, so look
    # at the far side: the host must get the genuine datagram, not the other
    genuine, spoofed = b"genuine %d" % random.getrandbits(30), b"spoofed %d" % random.getrandbits(30)
    r0 = udp_roundtrip(genuine, timeout=1.5)
    r = udp_roundtrip(spoofed, src="10.137.0.99", timeout=1.5)
    time.sleep(0.5)
    check(r0 is not None and genuine in udp_seen and r is None and spoofed not in udp_seen,
          "spoofed source address dropped (the host got the genuine datagram, not the spoofed one)")

    # A packet with no hop left, of a flow that the NAT table knows, is
    # dropped. Taken for a new flow's first, it would have ports drawn for it
    # until one was in use for the same server, and its flow would get the
    # answers to that one, another client's perhaps.
    flows = random.sample(range(20000, 60000), 64)
    def answered():
        rs = [udp_roundtrip(b"flow %d" % s, sport=s, timeout=1) for s in flows]
        return sum(r is not None and r["data"] == b"flow %d" % s for r, s in zip(rs, flows))
    n0 = answered()
    for i in range(300):
        send_ip(ipv4(CIP, HOST, 17, udp(CIP, HOST, flows[0], 8004, b"no hop left"), ttl=0))
    time.sleep(0.5)
    w.drain()
    n1 = answered()
    check(n0 == n1 == len(flows) and b"no hop left" not in udp_seen,
          "300 packets of one flow with no hop left: dropped, and it and 63 others to the same server keep their ports",
          "flows answered: %d before, %d after" % (n0, n1))

    # TCP through NAT, both directions of data, checksums audited on the wire
    t = MiniTcp(w, CMAC, gmac, CIP, HOST, random.randint(20000, 60000), 8003)
    p = t.connect()
    if check(p is not None and p.ip["payload"][13] & 0x12 == 0x12, "TCP handshake through NAT"):
        blob = os.urandom(256 * 1024)
        t0 = time.time()
        check(t.echo(blob), "256 KB TCP echo through NAT", "%.1f s" % (time.time() - t0))
        t.seg(0x11)
    # a client with TX checksum offload (Linux's netfront default, so every
    # Qubes client) sends TCP and UDP with the pseudo-header sum only; the
    # router completes it (mirage-nat writes a full one), and QEMU's slirp,
    # which verifies checksums, must accept what comes out
    odata = os.urandom(700)
    r = udp_roundtrip(odata, partial=True)
    check(r is not None and r["data"] == odata and r["ck"],
          "UDP from a client that offloads its checksum (pseudo-header sum only): forwarded with a full one")
    t4 = MiniTcp(w, CMAC, gmac, CIP, HOST, random.randint(20000, 60000), 8003, partial=True)
    p = t4.connect()
    blob = os.urandom(64 * 1024)
    check(p is not None and t4.echo(blob), "64 KB TCP echo from a client that offloads its checksums")
    t4.seg(0x11)
    n_dbg = len(debug_lines(a.console))
    end = time.time() + 6
    while time.time() < end and len(debug_lines(a.console)) <= n_dbg:
        time.sleep(0.2)
    last = debug_lines(a.console)[-1:]
    n_off = counter(last[0], "csum_offloaded") if last else None
    check(n_off is not None and n_off >= 1 + 45, "those packets counted as offloaded (csum_offloaded)",
          "csum_offloaded=%s" % n_off)

    # -- GSO from a client: a Linux netfront with TSO on hands its netback
    #    TCP frames of up to 64 KB with their segment size, once the netback
    #    advertises feature-gso-tcpv4 (--client-gso). Virtio cannot carry
    #    them, so the test guest builds one for a connection of ours (UDP
    #    "gso ..." to the gateway's port 9001) and hands it to the router
    #    with that size, as the netback does. Through NAT it must go to the
    #    NIC whole, to be cut at the client's size (TSO), QEMU's TCP (which
    #    checks checksums) must take every segment, and the host's echo
    #    server must send back exactly the payload.
    GSO_COUNTERS = ("tso_frames", "tso_segments", "tso_refused", "gso_frames", "gso_refused",
                    "uplink_write_errors")
    def fresh_counters():
        n0 = len(debug_lines(a.console))
        end = time.time() + 6
        while time.time() < end and len(debug_lines(a.console)) <= n0:
            time.sleep(0.2)
        last = debug_lines(a.console)[-1:]
        return {k: counter(last[0], k) for k in GSO_COUNTERS} if last else None
    def gso_echo(size, mss, opts=0):
        t = MiniTcp(w, CMAC, gmac, CIP, HOST, random.randint(20000, 60000), 8003, partial=True)
        p = t.connect()
        if p is None or p.ip["payload"][13] & 0x12 != 0x12:
            return False, {}, 0
        before = fresh_counters()
        cmd = "gso %d %d %d %s %d %d %d %d" % (size, mss, t.sport, HOST, 8003, t.snd_nxt, t.rcv_nxt, opts)
        w.send(eth(gmac, CMAC, 0x0800, ipv4(CIP, GW, 17, udp(CIP, GW, 40001, 9001, cmd.encode()))))
        t.snd_nxt = (t.snd_nxt + size) % (1 << 32)
        end = time.time() + 15
        while time.time() < end and len(t.received) < size:
            q = w.wait(t.mine, 0.5)
            if q is not None:
                t.handle(q)
        ok = t.received[:size] == bytes(i % 251 for i in range(size))
        t.seg(0x11)
        after = fresh_counters()
        delta = ({k: after[k] - before[k] for k in GSO_COUNTERS
                  if after[k] is not None and before[k] is not None} if before and after else {})
        return ok, delta, t.peer_win
    results = [(s, m, o) + gso_echo(s, m, o) for s, m, o in ((30000, 1448, 0), (20000, 1000, 0), (30000, 1448, 1))]
    check(all(ok and d.get("gso_frames") == 1 and d.get("tso_frames") == 1
              and d.get("tso_segments") == -(-s // m) for s, m, o, ok, d, _ in results),
          "GSO from a client: 30000 B at segment size 1448, 20000 B at 1000, 30000 B at 1448 with "
          "timestamps (a 32-byte TCP header, as Linux sends), cut by the NIC at the client's size "
          "(TSO) and echoed whole by the host",
          "; ".join("%d/%d%s: echo %s, %s, window %s" % (s, m, "+ts" if o else "", "ok" if ok else "BAD", d, win)
                    for s, m, o, ok, d, win in results))
    ok, d, _ = gso_echo(1000, 1448, 1)
    check(ok and d.get("gso_frames") == 1 and d.get("tso_frames") == 0,
          "a GSO frame of one segment (1000 B at 1448) goes out as it is, not to TSO",
          "%s, echo %s" % (d, "ok" if ok else "BAD"))
    # audit router-3: a short frame (1054 bytes) whose payload is two of the
    # client's segments must still be cut at its size. QEMU's TCP takes a
    # segment over the MSS, so only the counters can show it.
    ok, d, _ = gso_echo(1000, 500)
    check(ok and d.get("gso_frames") == 1 and d.get("tso_frames") == 1 and d.get("tso_segments") == 2,
          "a GSO frame that fits one frame but holds two segments (1000 B at 500) goes to TSO, "
          "cut in two at the client's size",
          "%s, echo %s" % (d, "ok" if ok else "BAD"))
    ok, d, _ = gso_echo(8000, 1461)
    check(d.get("gso_frames") == 1 and d.get("tso_refused") == 1 and d.get("tso_frames") == 0 and not ok,
          "a GSO frame whose segments would pass 1514 bytes (segment size 1461, 40 bytes of headers) is "
          "refused by the driver and counted (tso_refused)",
          "%s, echo %s" % (d, "ok" if ok else "none"))
    ok, d, _ = gso_echo(8000, 100)
    check(d.get("gso_refused") == 1 and d.get("tso_frames") == 0 and d.get("gso_frames") == 0
          and d.get("uplink_write_errors") == 1,
          "a GSO frame with a segment size under 256 is not sent by TSO: it goes the plain way, "
          "where DF drops it (gso_refused), and nothing goes on the wire: the empty frame is "
          "refused and counted (uplink_write_errors, audit router-4)",
          "%s, echo %s" % (d, "ok" if ok else "none"))
    # GRO (this suite runs the router with --client-gro=true): the echoes
    # above came back from the uplink in bursts, coalesced for the client
    with open(a.console, errors="replace") as f:
        text = f.read()
    unit = re.search(r"TEST gro-unit (ok \(\d+ cases\)|FAIL.*)", text)
    check(unit is not None and unit.group(1).startswith("ok"),
          "Gro's rules (a self-test in the guest, a batch a case): what merges, what each of a gap, "
          "another ack, window or TTL, other TCP options, a longer or shorter segment, PSH, FIN, RST, "
          "SYN, URG, no ACK, IP options, a fragment, the 64 KB cap and a ninth connection sends, in "
          "order; a link backed up mid-batch or at its end gets the segments as they came, in order; "
          "nothing held for a link without large packets, outside a batch, or past a poll that raises; "
          "segments under 536 bytes left as they came",
          unit.group(0) if unit else "no gro-unit line")
    fill = re.search(r"TEST tso-fill (ok \(\d+ cases\)|FAIL.*)", text)
    check(fill is not None and fill.group(1).startswith("ok"),
          "the router's TSO fill (a self-test in the guest) writes a client's GSO packet as mirage-nat "
          "does, byte for byte, but for the TCP checksum the NIC completes: without and with TCP "
          "timestamps; a packet with IP options left to mirage-nat, checksum included",
          fill.group(0) if fill else "no tso-fill line")
    sl = re.search(r"TEST sleep-unit (ok \(.*?\)|FAIL.*)", text)
    check(sl is not None and sl.group(1).startswith("ok"),
          "a sleep started while another thread keeps pausing (as the driver's poller does under "
          "sustained receive) fires on time, not when the pausing stops (a self-test in the guest, "
          "on the main-loop fix the Xen image carries too)",
          sl.group(0) if sl else "no sleep-unit line")
    frames = re.findall(r"TEST gro-frame len=(\d+) segments=(\d+) ip=(\w+) tcp=(\w+)", text)
    newest = debug_lines(a.console)[-1:]
    gf = counter(newest[0], "gro_frames") if newest else None
    gs = counter(newest[0], "gro_segments") if newest else None
    if a.suite == "router-plain":
        # the default: --client-gro off, so the echoes above came back as
        # the uplink sent them
        check(gf == 0 and gs == 0 and not frames,
              "without --client-gro nothing is coalesced (the default configuration)",
              "gro_frames=%s gro_segments=%s, %d packets logged" % (gf, gs, len(frames)))
    else:
        # QEMU's user network sends its TCP segments without DF, and Gro
        # merges only DF segments (a hop fragments a large packet without
        # DF), so with --client-gro the echoes above still came back
        # whole and uncoalesced; coalescing itself, through the netback to
        # a client, is scripts/test-gro.sh's
        check(gf == 0 and gs == 0 and not frames,
              "GRO on: the uplink's TCP segments without DF (QEMU's user network sends no DF) are not "
              "coalesced, and the echoes above came back whole",
              "gro_frames=%s gro_segments=%s, %d packets logged" % (gf, gs, len(frames)))
    # and the replies from the uplink (over 200 segments of the two echoes):
    # TCP checksums the NIC checked, so the router skips its own pass
    by_nic = counter(last[0], "csum_by_nic") if last else None
    nic_good = counter(last[0], "csum_good") if last else None
    check(by_nic is not None and by_nic >= 200 and nic_good is not None and nic_good >= by_nic,
          "packets from the uplink whose checksums the NIC checked: the router's own check skipped (csum_by_nic)",
          "csum_by_nic=%s csum_good=%s" % (by_nic, nic_good))
    vu = re.search(r"TEST verify-unit (ok \(\d+ cases\)|FAIL.*)", text)
    check(vu is not None and vu.group(1).startswith("ok"),
          "the checks the router uses on a packet from the uplink and from a client (a self-test in "
          "the guest): from the uplink a wrong checksum or the pseudo-header sum alone is refused "
          "unless the NIC found it right, and the NIC's verdict counts for TCP and UDP only, never for "
          "a fragment; from a client the pseudo-header sum alone is taken and counted as offloaded, a "
          "full right one taken and not counted, a wrong one refused",
          vu.group(0) if vu else "no verify-unit line")
    cf = tail(a.console, r"TEST client-frames-unit (ok \(\d+ cases\)|FAIL.*)", 5)
    check(cf is not None and cf.group(1).startswith("ok"),
          "a client's frames as the netback hands them over (Netcore.Client_frames, a self-test in the "
          "guest): held while the NIC's TX ring is short of room, then handled in order; a cancel while "
          "held ends the callback with Canceled, the frame unhandled; a handler asleep on ARP holds "
          "nothing; at most 256 asleep; a handler that fails stops nothing",
          cf.group(0) if cf else "no client-frames-unit line")

    # A client sending faster than the wire (review of the 2026-12-15 audit
    # fixes, R1): the guest pauses the NIC's sending for 50 ms and sends 600
    # datagrams from the client through the router, a frame at a time as the
    # netback does; the client must be held once the ring is down to its
    # reserve, not have frames dropped, and the host must get all of them,
    # in order
    fs = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    fs.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 20)
    fs.bind(("127.0.0.1", 0))
    fs.settimeout(0.5)
    fport = fs.getsockname()[1]
    flood = []
    def flood_rx():
        end = time.time() + 40
        while time.time() < end:
            try:
                d, _ = fs.recvfrom(2048)
            except socket.timeout:
                continue
            if d.startswith(b"seq "):
                flood.append(int(d[4:12]))
    rxt = threading.Thread(target=flood_rx, daemon=True)
    rxt.start()
    send_ip(ipv4(CIP, GW, 17, udp(CIP, GW, random.randint(20000, 60000), 9003, b"flood %d 600" % fport)))
    fl = tail(a.console, r"TEST tx-flood (ok.*|FAIL.*)", 30)
    end = time.time() + 5
    while time.time() < end and len(flood) < 600:
        time.sleep(0.1)
    check(fl is not None and fl.group(1).startswith("ok"),
          "a client faster than the wire (the NIC paused 50 ms, 600 datagrams): held in its own ring "
          "once the TX ring is down to its reserve, nothing dropped, the netvm's own frame sent at once "
          "meanwhile",
          fl.group(0) if fl else "no tx-flood line")
    check(flood == list(range(600)), "all 600 reached the host, in order",
          "%d received, %s" % (len(flood), "in order" if flood == sorted(flood) else "out of order"))
    ht = tail(a.console, r"TEST tx-hold-timeout (ok.*|FAIL.*)", 10)
    check(ht is not None and ht.group(1).startswith("ok"),
          "the wait for room gives up after 100 ms with the NIC stuck (counted), and the ring empties "
          "once it sends again",
          ht.group(0) if ht else "no tx-hold-timeout line")

    t2 = MiniTcp(w, CMAC, gmac, CIP, HOST, random.randint(20000, 60000), 8003)
    bad = ipv4(CIP, HOST, 6, tcp(CIP, HOST, t2.sport, 8003, 1, 0, 0x02, bad=True))
    send_ip(bad)
    check(w.wait(t2.mine, 1.5) is None, "TCP SYN with a bad checksum dropped")

    # firewall rule: drop tcp 8009
    t3 = MiniTcp(w, CMAC, gmac, CIP, HOST, random.randint(20000, 60000), 8009)
    p = t3.connect(timeout=2)
    time.sleep(0.5)
    check(p is None and hits["8009"] == 0, "rule 'action=drop proto=tcp dstports=8009-8009' enforced")

    # DNS to the Qubes virtual resolvers, redirected to the uplink's
    def dns_query(server, name, port=53, sport=None, timeout=5):
        qid = random.randint(0, 0xFFFF)
        q = struct.pack("!HHHHHH", qid, 0x0100, 1, 0, 0, 0)
        for part in name.split("."):
            q += bytes([len(part)]) + part.encode()
        q += b"\0" + struct.pack("!HH", 1, 1)
        sport = sport or random.randint(20000, 60000)
        send_ip(ipv4(CIP, server, 17, udp(CIP, server, sport, port, q)))
        p = w.wait(lambda p: p.ip and p.ip["proto"] == 17 and p.ip["payload"][2:4] == struct.pack("!H", sport), timeout)
        if p is None:
            return None
        u = p.ip["payload"]
        return dict(src=p.ip["src"], sport=struct.unpack("!H", u[0:2])[0],
                    id=struct.unpack("!H", u[8:10])[0], want=qid, ck=transport_ok(p.ip))
    r = dns_query("10.139.1.1", "example.com")
    if r is None:
        info("SKIP 3 DNS checks", "no answer via 10.139.1.1 (QEMU's resolver needs the host's DNS)")
    else:
        check(r["src"] == "10.139.1.1" and r["sport"] == 53 and r["id"] == r["want"] and r["ck"],
              "DNS to 10.139.1.1 redirected to the uplink resolver, answer from 10.139.1.1:53")
        r2 = dns_query("10.139.1.2", "example.com")
        check(r2 is not None and r2["src"] == "10.139.1.2", "DNS to 10.139.1.2 answered as 10.139.1.2")
        check(dns_query("10.139.1.1", "example.com", port=5353) is None,
              "virtual resolver: no answer to the same query on port 5353")
    # Whether or not the host's DNS answers: a query to port 53 of a virtual
    # resolver is translated (the control), one to port 5353 is not, so it
    # cannot have left by the uplink either.
    p53, p5353 = random.randint(20000, 60000), random.randint(20000, 60000)
    dns_query("10.139.1.1", "example.org", sport=p53, timeout=1)
    dns_query("10.139.1.1", "example.org", port=5353, sport=p5353, timeout=1)
    t53 = tail(a.console, r"NAT udp %s:%d > 10\.139\.1\.1:53 = " % (re.escape(CIP), p53), 2)
    t5353 = tail(a.console, r"NAT udp %s:%d > 10\.139\.1\.1:5353 = " % (re.escape(CIP), p5353), 1)
    check(t53 is not None and t5353 is None,
          "virtual resolver: port 53 translated, port 5353 not (nat-trace log)",
          "port 53 %s, port 5353 %s" % ("traced" if t53 else "NOT traced", "TRACED" if t5353 else "not traced"))

    # nothing unsolicited from the LAN reaches the client
    w.drain()
    try:
        c = socket.create_connection(("127.0.0.1", a.inbound_port), timeout=3)
        c.settimeout(3)
        try:
            got = c.recv(10)
        except socket.timeout:
            got = b""
        c.close()
    except OSError:
        got = b""
    leaked = w.collect(lambda p: p.ip is not None and p.ip["proto"] == 6 and
                       22 in struct.unpack("!HH", p.ip["payload"][:4]), 2)
    check(not got and not leaked, "connection from the LAN to the uplink address neither answered nor passed to the client",
          "host got %r, %d frames to the client" % (got, len(leaked)))

    # garbage from the client
    rnd = random.Random(2)
    for i in range(2000):
        kind = rnd.randrange(3)
        if kind == 0:
            f = eth(gmac, CMAC, rnd.choice([0x0800, 0x0806]), bytes(rnd.randrange(256) for _ in range(rnd.randrange(0, 1500))))
        elif kind == 1:
            hdr = bytearray(ipv4(CIP, HOST, rnd.choice([1, 6, 17]), os.urandom(rnd.randrange(0, 400))))
            hdr[rnd.randrange(20)] = rnd.randrange(256)
            f = eth(gmac, CMAC, 0x0800, bytes(hdr))
        else:
            f = eth(gmac, CMAC, 0x0800, ipv4(CIP, HOST, 17, udp(CIP, HOST, rnd.randrange(1, 65536), rnd.randrange(1, 65536), os.urandom(rnd.randrange(0, 300)))))
        w.send(f)
        if i % 200 == 199:
            time.sleep(0.05)
    time.sleep(1)
    w.drain()
    r = udp_roundtrip(b"still here")
    check(r is not None and r["data"] == b"still here", "router alive after 2000 random frames from the client")

    dbg = last_debug(a.console)
    info("router counters", " ".join("%s=%s" % (k, counter(dbg, k)) for k in ("bad_checksum", "unparseable", "dns_redirected", "arp_drops")))
    check(not w.bad, "all %d frames to the client: valid checksums, zero padding" % w.frames,
          "; ".join("%s [%s]" % b for b in w.bad[:3]))


def tcp_ts(src, dst, sport, dport, seq, ack, flags, payload=b"", win=501, tsval=1, tsecr=77):
    """A TCP segment with NOP, NOP, a timestamp: Linux's layout of a data
    segment (a 32-byte header)."""
    h = struct.pack("!HHIIBBHHH", sport, dport, seq & 0xFFFFFFFF, ack & 0xFFFFFFFF, 8 << 4,
                    flags, win, 0, 0) + struct.pack("!BBBBII", 1, 1, 8, 10, tsval, tsecr)
    c = cks(h + payload, pseudo(src, dst, 6, len(h) + len(payload)))
    return h[:16] + struct.pack("!H", c) + h[18:] + payload


def gro_suite(a):
    """The router's GRO in the image (--client-gro=true): the uplink's igb
    wired to this peer, which plays the LAN (DHCP, ARP) and a server that
    sends a client's download in bursts, back to back, so that a burst
    reaches the driver in one batch; the client link (virtio) played as a
    client qube. QEMU's user network sends no DF, so the router suite
    cannot make the router coalesce; here the server sets it. What reaches
    the client is the router's virtio test link cutting each coalesced
    packet again at its gso_size (test-virtio's test_client): this proves
    Gro, the router and the driver's batching in the image, not the Xen
    ring (scripts/test-gro.sh and the firewall's replay of its output are
    that)."""
    w = Wire(a.my_port, a.qemu_port, min_len=0)  # the client link
    u = Wire(a.up_my_port, a.up_qemu_port, min_len=60)  # the uplink
    LMAC, LGW, GUEST, GUEST2 = "02:00:00:00:00:01", "10.9.0.1", "10.9.0.15", "10.9.0.16"
    SERVER, SPORT = "198.51.100.7", 5001
    CMAC, CIP, GW = "00:16:3e:5e:6c:00", "10.137.0.50", "10.137.0.1"
    # (a new address clears the NAT table, and with it the download under way)
    Dhcp(u, LMAC, LGW, GUEST, GUEST2, lease=3600, steady=bool(a.soak))
    if a.soak and not a.soak_unpaced:
        w.paced = u.paced = True

    def arp_responder(p):  # the gateway answers for itself, and for nothing else
        if p.arp and p.arp[0] == 1 and p.arp[4] == LGW:
            u.send(eth(p.src, LMAC, 0x0806, arp(2, LMAC, LGW, p.src, p.arp[2])))
            return True
        return False
    u.handlers.append(arp_responder)

    # the server's half of each connection: its SYN-ACK, and where to send
    conns = {}
    def server(p):
        if not (p.ip and p.ip["proto"] == 6 and p.ip["dst"] == SERVER and p.ip["src"] == GUEST):
            return False
        h = p.ip["payload"]
        sp, dp = struct.unpack("!HH", h[0:4])
        seq = struct.unpack("!I", h[4:8])[0]
        if dp == SPORT and h[13] & 0x02:
            iss = random.randint(0, 1 << 31)
            conns[sp] = dict(seq=(iss + 1) % (1 << 32), ack=(seq + 1) % (1 << 32), mac=p.src)
            syn_ack = tcp(SERVER, GUEST, SPORT, sp, iss, seq + 1, 0x12, win=65535)
            u.send(eth(p.src, LMAC, 0x0800, ipv4(SERVER, GUEST, 6, syn_ack, df=True, ttl=52)))
        return True  # the client's ACKs: nothing to do
    u.handlers.append(server)

    m = tail(a.console, r"TEST router-ready", 300)
    if not check(m is not None, "router up (uplink lease from the peer)"):
        return
    w.send(eth(BCAST, CMAC, 0x0806, arp(1, CMAC, CIP, "00:00:00:00:00:00", GW)))
    r = w.wait(lambda p: p.arp and p.arp[0] == 2 and p.arp[2] == GW, 3)
    if not check(r is not None, "ARP: the router answers for the client gateway"):
        return
    gmac = r.arp[1]

    def counters():
        n0 = len(debug_lines(a.console))
        end = time.time() + 8
        while time.time() < end and len(debug_lines(a.console)) <= n0:
            time.sleep(0.2)
        last = debug_lines(a.console)[-1:]
        return {k: counter(last[0], k) for k in ("gro_frames", "gro_segments")} if last else {}

    def gro_lines():
        with open(a.console, errors="replace") as f:
            return re.findall(r"TEST gro-frame len=(\d+) segments=(\d+) ip=(\w+) tcp=(\w+) flags=(\w+) gso=(\d+)", f.read())

    def download(bursts, per_burst, mss=1448, df=True, psh_each=False, gap=0.15, count=True):
        """One connection: [bursts] bursts of [per_burst] segments of [mss]
        bytes, PSH on each burst's last (or on every one); the client's
        bytes, and the counters' and the console's changes."""
        t = MiniTcp(w, CMAC, gmac, CIP, SERVER, random.randint(20000, 60000), SPORT)
        p = t.connect(timeout=5)
        if p is None or p.ip["payload"][13] & 0x12 != 0x12:
            return None
        nat_port = next((sp for sp in conns), None)
        c = conns.pop(nat_port)
        before, lines0 = (counters(), len(gro_lines())) if count else ({}, 0)
        data = bytes(random.getrandbits(8) for _ in range(bursts * per_burst * mss))
        ident = random.randint(0, 0xFFFF)
        off = 0
        for b in range(bursts):
            frames = []
            for k in range(per_burst):
                chunk = data[off:off + mss]
                last = k == per_burst - 1
                flags = 0x18 if (last or psh_each) else 0x10
                seg = tcp_ts(SERVER, GUEST, SPORT, nat_port, c["seq"] + off, c["ack"], flags, chunk, tsval=1000 + b)
                frames.append(eth(c["mac"], LMAC, 0x0800, ipv4(SERVER, GUEST, 6, seg, df=df, ttl=52, ident=ident)))
                ident = (ident + 1) & 0xFFFF
                off += len(chunk)
            for f in frames:
                u.send(f)
            # the client takes what came and acknowledges it
            end = time.time() + gap
            while time.time() < end:
                q = w.wait(t.mine, max(0.01, end - time.time()))
                if q is not None:
                    t.handle(q)
        end = time.time() + 20
        while time.time() < end and len(t.received) < len(data):
            q = w.wait(t.mine, 0.5)
            if q is not None:
                t.handle(q)
        after = counters() if count else {}
        delta = {k: after[k] - before[k] for k in after if after.get(k) is not None and before.get(k) is not None}
        return dict(ok=t.received == data, got=len(t.received), want=len(data), delta=delta,
                    lines=gro_lines()[lines0:] if count else [])

    # 1. without DF: nothing coalesced, every byte there
    r1 = download(8, 16, df=False)
    check(r1 is not None and r1["ok"] and r1["delta"].get("gro_frames") == 0 and not r1["lines"],
          "GRO on, the server's segments without DF: none coalesced, the client gets every byte in order",
          "no connection" if r1 is None else "%d of %d bytes, %s, %d packets logged" % (r1["got"], r1["want"], r1["delta"], len(r1["lines"])))
    # 2. with DF, 1448-byte segments with timestamps, in bursts of 32
    r2 = download(24, 32)
    ok2 = r2 is not None and r2["ok"] and (r2["delta"].get("gro_frames") or 0) > 0
    segs = r2["delta"].get("gro_segments", 0) if r2 else 0
    frames2 = r2["delta"].get("gro_frames", 0) if r2 else 0
    lines_ok = r2 is not None and all(ipok == "ok" and tcpok == "ok" and gso == "1448" and int(n) >= 2
                                      and int(ln) <= 65535 for ln, n, ipok, tcpok, fl, gso in r2["lines"])
    check(ok2 and lines_ok and len(r2["lines"]) == frames2 and segs >= 2 * frames2,
          "GRO on, the server's segments with DF (1448 bytes, timestamps, bursts of 32): coalesced by the router, "
          "each packet's IPv4 and TCP checksums right and its gso_size 1448, cut again by the client link at it; "
          "the client gets every byte in order",
          "no connection" if r2 is None else "%d of %d bytes; gro_frames +%d, gro_segments +%d (%.1f a packet); "
          "%d packets logged, the longest %s bytes" % (r2["got"], r2["want"], frames2, segs,
                                                      segs / frames2 if frames2 else 0, len(r2["lines"]),
                                                      max((int(x[0]) for x in r2["lines"]), default=0)))
    # 3. PSH on every segment: Gro leaves them alone
    r3 = download(8, 16, psh_each=True)
    check(r3 is not None and r3["ok"] and r3["delta"].get("gro_frames") == 0 and not r3["lines"],
          "GRO on, DF but PSH on every segment: none coalesced, every byte in order",
          "no connection" if r3 is None else "%d of %d bytes, %s" % (r3["got"], r3["want"], r3["delta"]))
    # 4. a path MSS of 1380: the descriptor carries it
    r4 = download(16, 32, mss=1380)
    check(r4 is not None and r4["ok"] and (r4["delta"].get("gro_frames") or 0) > 0
          and all(x[5] == "1380" and x[2] == "ok" and x[3] == "ok" for x in r4["lines"]) and r4["lines"],
          "GRO on, 1380-byte segments with DF: coalesced with a gso_size of 1380, every byte in order",
          "no connection" if r4 is None else "%d of %d bytes, %s, gso sizes %s" % (r4["got"], r4["want"], r4["delta"],
                                                                                 sorted({x[5] for x in r4["lines"]})))
    # 5. --soak: downloads of every shape, one after the other, for that long
    if a.soak:
        n = failed = sent = lost = 0
        ports = (a.up_qemu_port, a.up_my_port, a.qemu_port, a.my_port)
        first, start, said = "", time.time(), time.time()
        while time.time() - start < a.soak * 60:
            shape = dict(bursts=random.randint(1, 40), per_burst=random.choice([1, 2, 3, 8, 32, 47, 48, 60]),
                         mss=random.choice([1448, 1448, 1380, 536, 100]), df=random.random() < 0.9,
                         psh_each=random.random() < 0.1, gap=random.choice([0.002, 0.02, 0.1]))
            before = [udp_queue(p)[1] for p in ports]
            r = download(count=False, **shape)
            drops = [udp_queue(p)[1] - b for p, b in zip(ports, before)]
            n += 1
            sent += r["want"] if r else 0
            if r is None or not r["ok"]:
                failed += 1
                lost += any(drops)
                why = "%s: %s; datagrams dropped between QEMU and here %s" % (
                    shape, "no connection" if r is None else "%d of %d bytes" % (r["got"], r["want"]), drops)
                first = first or why
                info("soak: failed", why)
            if time.time() - said > 300:
                said = time.time()
                line = (debug_lines(a.console) or [""])[-1]
                info("soak", "%d min, %d downloads, %d MB, %d failed; %s" % (
                    (said - start) / 60, n, sent >> 20, failed, line.strip()[-900:]))
        check(n > 0 and not failed, "soak: %d downloads of random shapes in %g minutes, %d MB, every byte in order"
              % (n, a.soak, sent >> 20), "%d failed (%d of them with datagrams dropped by the socket, not the guest), the first: %s" % (failed, lost, first))
    check(not w.bad, "all %d frames to the client: valid checksums, zero padding" % w.frames,
          "; ".join("%s [%s]" % b for b in w.bad[:3]))
    check(not u.bad, "all %d frames on the uplink: valid checksums, zero padding" % u.frames,
          "; ".join("%s [%s]" % b for b in u.bad[:3]))


def read_capture(path):
    """test-netback/data/fwnet-tx.cap, the transmit slots that
    qubes-mirage-firewall's netfront wrote for its netvm: a list of (case,
    frames), each frame its bytes and the segment size of its descriptor
    (None without one)."""
    with open(path, "rb") as f:
        s = f.read()
    magic = b"TXCAP1\n"
    assert s.startswith(magic), path + ": not a capture"
    cases, o = [], len(magic)
    while o < len(s):
        if s[o:o + 1] == b"C":
            n = s[o + 1]
            cases.append((s[o + 2:o + 2 + n].decode(), []))
            o += 2 + n
        elif s[o:o + 1] == b"F":
            n = struct.unpack_from("<H", s, o + 1)[0]
            o += 3
            slots = []
            for _ in range(n):  # the slot's 12 bytes, and what it named
                size = struct.unpack_from("<I", s, o + 12)[0]
                slots.append((s[o:o + 12], s[o + 16:o + 16 + size]))
                o += 16 + size
            extra = struct.unpack_from("<H", slots[0][0], 6)[0] & 8
            cases[-1][1].append((b"".join(d for _, d in slots),
                                 struct.unpack_from("<H", slots[1][0], 2)[0] if extra else None))
        else:
            assert s[o:o + 1] == b"B", "bad record at %d" % o
            o += 1  # one frame a batch
    return cases


def gso_suite(a):
    """A client's upload in aggregated frames, from the client's netvm-side
    ring to the wire: the frames that qubes-mirage-firewall's netfront wrote
    for this netvm (test-netback/data/fwnet-tx.cap, which the netback suite
    reads from the ring), handed to the router with their segment sizes as
    the netback hands them on (UDP port 9002 of the gateway, as virtio
    carries no such frame), and the uplink's igb wired to this peer, which
    compares each frame on the wire with the segment it should be: a frame
    with a segment size cut at it by the NIC (TSO), one without sent as it
    is."""
    w = Wire(a.my_port, a.qemu_port, min_len=0)  # the client link
    u = Wire(a.up_my_port, a.up_qemu_port, min_len=0)  # the uplink; see compare
    LMAC, LGW, GUEST, GUEST2 = "02:00:00:00:00:01", "10.9.0.1", "10.9.0.15", "10.9.0.16"
    CMAC, CIP, GW = "00:16:3e:5e:6c:05", "10.137.0.5", "10.137.0.1"
    Dhcp(u, LMAC, LGW, GUEST, GUEST2, lease=3600)

    def arp_responder(p):  # the gateway answers for itself, and for nothing else
        if p.arp and p.arp[0] == 1 and p.arp[4] == LGW:
            u.send(eth(p.src, LMAC, 0x0806, arp(2, LMAC, LGW, p.src, p.arp[2])))
            return True
        return False
    u.handlers.append(arp_responder)

    cases = read_capture(a.capture)
    m = tail(a.console, r"TEST router-ready", 300)
    if not check(m is not None, "router up (uplink lease from the peer)"):
        return
    w.send(eth(BCAST, CMAC, 0x0806, arp(1, CMAC, CIP, "00:00:00:00:00:00", GW)))
    r = w.wait(lambda p: p.arp and p.arp[0] == 2 and p.arp[2] == GW, 3)
    if not check(r is not None, "ARP: the router answers for the client gateway"):
        return
    gmac = r.arp[1]

    COUNTERS = ("bad_checksum", "csum_offloaded", "gso_frames", "gso_refused", "tso_frames", "tso_segments",
                "tso_refused", "tx_holds", "tx_hold_timeouts", "uplink_write_errors", "unparseable")
    def counters():
        n0 = len(debug_lines(a.console))
        end = time.time() + 8
        while time.time() < end and len(debug_lines(a.console)) <= n0:
            time.sleep(0.2)
        last = debug_lines(a.console)[-1:]
        return {k: counter(last[0], k) or 0 for k in COUNTERS} if last else dict.fromkeys(COUNTERS, -1)

    def hand_over(frame, mss, how=0):
        """To the router at once (0), kept (1), or the last of a burst (2)"""
        for o in range(0, len(frame), 1400):
            piece = struct.pack("!IIII", o, len(frame), mss or 0, how) + frame[o:o + 1400]
            w.send(eth(gmac, CMAC, 0x0800, ipv4(CIP, GW, 17, udp(CIP, GW, 40002, 9002, piece))))

    def size_of(frame):
        t = parse(frame).ip["payload"]
        return len(t) - (t[12] >> 4) * 4

    def segments_of(frame, mss):
        return max(1, -(-size_of(frame) // mss)) if mss else 1

    def is_tcp(p):
        return p.ip is not None and p.ip["proto"] == 6 and len(p.ip["payload"]) >= 20

    def take(n, probs):
        """The next [n] TCP frames on the uplink, or those that came; with
        something wrong already, those that come soon"""
        got = []
        while len(got) < n:
            p = u.wait(is_tcp, 0.3 if probs else 5.0)
            if p is None:
                break
            got.append(p)
        return got

    ports, cleared, short = {}, [0, 0], []  # the NAT's port of each connection; the others: see below

    def compare(frame, mss, got):
        """What is wrong with [got], the uplink's frames for a client's
        [frame]: each must be the segment that Linux's tcp_gso_segment would
        cut there, translated. DF is not kept: the router clears it on every
        packet it translates."""
        f = parse(frame)
        t = f.ip["payload"]
        hl = (t[12] >> 4) * 4
        sport, dport, seq, ack = struct.unpack("!HHII", t[:12])
        data, probs = t[hl:], []
        size = mss or max(1, len(data))
        n = max(1, -(-len(data) // size))
        if len(got) != n:
            probs.append("%d frames, not %d" % (len(got), n))
        for k, p in enumerate(got[:n]):
            s, last = p.ip["payload"], k == n - 1
            port = ports.setdefault((sport, dport, f.ip["dst"]), struct.unpack("!H", s[:2])[0])
            flags = t[13] if last else t[13] & ~0x09
            # FIN and PSH belong on the last segment, where the I226 keeps
            # them; QEMU's igb clears them there too (see the raw suite)
            if mss and last and t[13] & 0x09:
                cleared[1] += 1
                if s[13] == t[13] & ~0x09:
                    cleared[0] += 1
                    flags = s[13]
            want = dict(
                to=LMAC, ihl=20, tos=0, ident=(f.ip["ident"] + k) & 0xFFFF, fragment=0, ttl=f.ip["ttl"] - 1,
                src=GUEST, dst=f.ip["dst"], ports=(port, dport), seq=(seq + k * size) & 0xFFFFFFFF, ack=ack,
                header=hl, flags=flags, window=t[14:16], urgent=t[18:20], options=t[20:hl],
                payload=data[k * size:(k + 1) * size])
            shl = (s[12] >> 4) * 4
            have = dict(
                to=p.dst, ihl=p.ip["ihl"], tos=p.ip["header"][1], ident=p.ip["ident"],
                fragment=struct.unpack("!H", p.ip["header"][6:8])[0], ttl=p.ip["ttl"],
                src=p.ip["src"], dst=p.ip["dst"], ports=struct.unpack("!HH", s[:4]),
                seq=struct.unpack("!I", s[4:8])[0], ack=struct.unpack("!I", s[8:12])[0],
                header=shl, flags=s[13], window=s[14:16], urgent=s[18:20], options=s[20:shl],
                payload=s[shl:])
            for name in want:
                if want[name] != have[name]:
                    probs.append("frame %d of %d: %s %s" % (k, n, name, "differs" if name == "payload" else
                                                          "%s, not %s" % (have[name], want[name])))
            # a last segment under Ethernet's 60 bytes: the I226 pads it
            # (TCTL.PSP, set by the driver), QEMU's igb does not; the driver
            # pads every other frame itself
            if mss and last and len(p.raw) == 54 + (hl - 20) + len(data) - k * size:
                if len(p.raw) < 60:
                    short.append(len(p.raw))
            elif not 60 <= len(p.raw) <= 1514:
                probs.append("frame %d of %d: %d bytes" % (k, n, len(p.raw)))
        return probs

    def stream(frames):
        """The bytes of each connection, in the order they were sent"""
        conns = {}
        for f in frames:
            t = f.ip["payload"]
            conns.setdefault((struct.unpack("!H", t[:2])[0], f.ip["dst"]), bytearray()).extend(t[(t[12] >> 4) * 4:])
        return sorted(bytes(b) for b in conns.values())

    u.drain()
    before = counters()
    for name, frames in cases:
        aggregated = [(f, mss) for f, mss in frames if mss]
        probs, wire = [], []
        for k, (frame, mss) in enumerate(frames):
            hand_over(frame, mss)
            got = take(segments_of(frame, mss), probs)
            wire += got
            probs += ["frame %d, %s" % (k, x) for x in compare(frame, mss, got)]
        more = u.collect(is_tcp, 0.3)
        after = counters()
        delta = {k: after[k] - before[k] for k in COUNTERS}
        before = after
        want = dict.fromkeys(COUNTERS, 0)
        want.update(gso_frames=len(aggregated), tso_frames=len(aggregated), csum_offloaded=len(aggregated),
                    tso_segments=sum(segments_of(*x) for x in aggregated))
        same = stream(wire) == stream([parse(f) for f, _ in frames])
        check(not probs and not more and same and delta == want,
              "%s: %s" % (name, "each aggregated frame on the wire as its segments, cut by the NIC at the sender's "
                                "size, the others as they are, the bytes in order" if aggregated
                          else "each frame on the wire as it is"),
              "%d frames (%d aggregated) of %d bytes -> %d on the wire%s%s%s%s" % (
                  len(frames), len(aggregated), sum(len(f) for f, _ in frames), len(wire),
                  "" if delta == want else "; counters %s, not %s" % (
                      {k: v for k, v in delta.items() if v != want[k]}, {k: v for k, v in want.items() if v != delta[k]}),
                  "" if same else "; THE BYTES DIFFER", "; %d more frames" % len(more) if more else "",
                  "; " + "; ".join(probs[:4]) if probs else ""))
    check(len(set(ports.values())) == len(ports), "each connection its own port on the uplink, one for all its frames",
          "%d connections, %d ports" % (len(ports), len(set(ports.values()))))

    # the server's answer to a connection's first frame, an aggregated one
    # for most: back through the NAT entry it made
    answers = []
    for (sport, dport, dst), port in ports.items():
        w.drain()
        ack = tcp(dst, GUEST, dport, port, 1000 + sport, 2000 + sport, 0x10, win=501)
        u.send(eth(u.guest_mac, LMAC, 0x0800, ipv4(dst, GUEST, 6, ack, df=True, ttl=52)))
        p = w.wait(is_tcp, 3)
        t = p.ip["payload"] if p else b""
        answers.append(p is not None and (p.ip["src"], p.ip["dst"], p.dst) == (dst, CIP, CMAC)
                       and struct.unpack("!HHII", t[:12]) == (dport, sport, 1000 + sport, 2000 + sport))
    check(all(answers), "the server's ACK on each connection: back at the client's own port",
          "%d of %d" % (sum(answers), len(answers)))

    # The upload as a full ring of frames, handed over one after another with
    # the NIC's sending paused at first: the client waits for room in the
    # NIC's TX ring (a 64 KB frame takes 34 of its 256 descriptors), nothing
    # is lost, and the wire has it all in order
    burst = [f for _, frames in cases[:5] for f in frames]
    pieces = 0
    for k, (frame, mss) in enumerate(burst):
        pieces += -(-len(frame) // 1400)
        if pieces > 64:  # no more at once than QEMU's socket holds
            tail(a.console, r"TEST client frame kept, %d now" % k, 10)
            pieces = -(-len(frame) // 1400)
        hand_over(frame, mss, 2 if k == len(burst) - 1 else 1)
    probs, wire = [], 0
    for k, (frame, mss) in enumerate(burst):
        got = take(segments_of(frame, mss), probs)
        wire += len(got)
        probs += ["frame %d, %s" % (k, x) for x in compare(frame, mss, got)]
    more = u.collect(is_tcp, 0.3)
    after = counters()
    check(not probs and not more and after["tx_holds"] > before["tx_holds"]
          and after["tx_hold_timeouts"] == before["tx_hold_timeouts"]
          and after["uplink_write_errors"] == before["uplink_write_errors"],
          "the same upload handed over at once, the NIC paused at first: the client held until the NIC's ring has "
          "room, nothing lost, every frame on the wire in its place",
          "%d frames -> %d on the wire; held %d times, %d past the time limit; %d write errors%s" % (
              len(burst), wire, after["tx_holds"] - before["tx_holds"],
              after["tx_hold_timeouts"] - before["tx_hold_timeouts"],
              after["uplink_write_errors"] - before["uplink_write_errors"],
              "; " + "; ".join(probs[:3]) if probs else ""))
    before = after
    info("last segments of aggregated frames with FIN or PSH",
         "%d, on %d of them cleared by QEMU's igb" % (cleared[1], cleared[0]))
    info("last segments under 60 bytes, which the I226 pads", "%d, from %d bytes" % (len(short), min(short, default=0)))

    # what the rules drop is dropped whole: port 8009 (the TCP checksum the
    # firewall left, the pseudo-header's sum, does not cover the ports)
    frame, mss = next((f, m) for f, m in cases[0][1] if m)
    at = 14 + (frame[14] & 15) * 4 + 2
    hand_over(frame[:at] + struct.pack("!H", 8009) + frame[at + 2:], mss)
    got = u.collect(is_tcp, 1.0)
    hand_over(frame, mss)
    probs = compare(frame, mss, take(segments_of(frame, mss), got))
    after = counters()
    check(not got and not probs and after["gso_frames"] == before["gso_frames"] + 1,
          "an aggregated frame to a port the rules drop: nothing on the wire, and the next one goes out",
          "%d frames on the wire; %s" % (len(got), "; ".join(probs[:3]) or "the next as its segments"))
    check(not w.bad, "all %d frames to the client: valid checksums, zero padding" % w.frames,
          "; ".join("%s [%s]" % b for b in w.bad[:3]))
    check(not u.bad, "all %d frames on the uplink: valid checksums, zero padding" % u.frames,
          "; ".join("%s [%s]" % b for b in u.bad[:3]))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("suite", choices=["raw", "router", "router-plain", "router-hostile", "router-idle", "router-gro",
                                      "router-gather", "router-gso"])
    ap.add_argument("--qemu-port", type=int, required=True)
    ap.add_argument("--my-port", type=int, required=True)
    ap.add_argument("--console", required=True)
    ap.add_argument("--rx-test", default="none")
    ap.add_argument("--inbound-port", type=int, default=9208)
    ap.add_argument("--monitor", help="QEMU HMP unix socket (link-flap test)")
    ap.add_argument("--up-qemu-port", type=int, help="router-gro, router-gso: the uplink's QEMU port")
    ap.add_argument("--up-my-port", type=int, help="router-gro, router-gso: the uplink's port here")
    ap.add_argument("--soak-unpaced", action="store_true", help="do not wait for QEMU's socket: it drops datagrams")
    ap.add_argument("--soak", type=float, default=0, help="router-gro, router-gather: minutes of random downloads after the checks")
    ap.add_argument("--capture", help="router-gso: the transmit slots to replay",
                    default=os.path.join(os.path.dirname(os.path.realpath(__file__)), "../test-netback/data/fwnet-tx.cap"))
    a = ap.parse_args()
    random.seed()
    {"raw": raw_suite, "router-gro": gro_suite, "router-gather": gro_suite, "router-gso": gso_suite}.get(a.suite, router_suite)(a)
    # the unikernel must not have hit an exception or abort
    text = open(a.console, errors="replace").read()
    raised = len(re.findall(r"listener raised", text))
    if raised:
        info("exceptions caught at the driver's receive boundary", str(raised))
        for line in text.splitlines():
            if "listener raised" in line:
                info("first", line.strip()[:200])
                break
    check(not re.search(r"Fatal error|Solo5: abort|Uncaught exception|Lwt.async_exception|uncaught exception in a background", text),
          "no fatal error or abort on the console")
    fails = [n for k, n in results if k == "FAIL"]
    print("SUMMARY %d passed, %d failed" % (sum(1 for k, _ in results if k == "PASS"), len(fails)))
    sys.exit(1 if fails else 0)

if __name__ == "__main__":
    main()
