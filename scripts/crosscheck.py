#!/usr/bin/env python3
"""Check sstui's numbers on this host against the kernel's own tools.

Records a few seconds with `sstui record`, brackets the recording with reads
of /proc/net/{snmp,netstat} and takes an `ss` snapshot when it ends, then
compares, with nothing shared with sstui's code:

  collection   what sstui read (sockets, host counters) against ss and /proc
  aggregation  what sstui prints (`sstui check --json`) against the same
               definitions recomputed from its recording

and prints what the Perf and System tabs should show, to compare by eye.
Exits 1 if anything disagrees beyond what the sockets opening and closing
between two reads explain.

  scripts/crosscheck.py                          # ./sstui, 10 s at 1 s
  sudo scripts/crosscheck.py --sstui /path/to/sstui --seconds 20
  scripts/crosscheck.py --collector ss           # check the other collector
  scripts/crosscheck.py --keep DIR               # keep the recording and outputs

Needs python 3.10+, iproute2's ss, and a Linux /proc. Run it as you run sstui.
"""

import argparse
import collections
import gzip
import json
import os
import shutil
import subprocess
import sys
import tempfile

# Host counters that are levels or settings, not counters that only grow.
GAUGES = {"Tcp:CurrEstab", "Tcp:MaxConn", "Tcp:RtoAlgorithm", "Tcp:RtoMin",
          "Tcp:RtoMax", "Ip:Forwarding", "Ip:DefaultTTL", "MPTcpExt:MPCurrEstab"}
# sstui names UDP sockets by activity; ss by the kernel's state.
UDP_STATES = {"UDP_ESTAB": "ESTAB", "UDP_ACTIVE": "UNCONN", "UDP_IDLE": "UNCONN"}
MIN_RETRANS_SEGS = 1000  # below it a host retransmit rate means nothing


def read_counters():
    """/proc/net/snmp and /proc/net/netstat as {"Proto:Name": value}."""
    out = {}
    for path in ("/proc/net/snmp", "/proc/net/netstat"):
        with open(path) as f:
            lines = f.read().splitlines()
        # A header line, then its values: a count that differs is a /proc
        # this can't read, not names to pair with the wrong values.
        for head, vals in zip(lines[0::2], lines[1::2], strict=True):
            proto, names = head.split(":", 1)
            _, values = vals.split(":", 1)
            for n, v in zip(names.split(), values.split(), strict=True):
                out[proto + ":" + n] = int(v)
    return out


def unbracket(addr):
    return addr[1:-1] if addr.startswith("[") and addr.endswith("]") else addr


def endpoint(addr, port):
    return f"[{addr}]:{port}" if ":" in addr else f"{addr}:{port}"


def split_endpoint(ep):
    addr, _, port = ep.rpartition(":")
    return unbracket(addr), port


def ss_snapshot():
    """Every TCP and UDP socket, as `ss -atunH` prints it."""
    out = subprocess.run(["ss", "-atunH"], capture_output=True, text=True, check=True).stdout
    socks = []
    for line in out.splitlines():
        f = line.split()
        if len(f) < 6:
            continue
        la, lp = split_endpoint(f[4])
        pa, pp = split_endpoint(f[5])
        socks.append((f[0], f[1], la, lp, pa, pp))
    return socks


def read_recording(path):
    opener = gzip.open if path.endswith(".gz") else open
    with opener(path, "rt") as f:
        header = json.loads(f.readline())
        polls = [json.loads(line) for line in f if line.strip()]
    return header, polls


def conn_tuple(c):
    """A recorded socket as ss names it: UDP by the kernel's state."""
    state = UDP_STATES.get(c["State"], c["State"]) if c["Protocol"] == "udp" else c["State"]
    return (c["Protocol"], state, unbracket(c["LocalAddr"]), c["LocalPort"],
            unbracket(c["PeerAddr"]), c["PeerPort"])


def port_range(text):
    lo, hi = (int(x) for x in text.split())
    return lo, hi


def ports_in_use(socks, lo, hi):
    """Distinct local ports inside [lo, hi], per protocol."""
    by = {}
    for proto, _, _, port, _, _ in socks:
        if port.isdigit() and lo <= int(port) <= hi:
            by.setdefault(proto, set()).add(int(port))
    return {p: len(s) for p, s in by.items()}


def count(socks, pred):
    return sum(1 for s in socks if pred(s))


class Report:
    def __init__(self):
        self.rows, self.bad = [], 0

    def add(self, what, sstui, independent, verdict, note=""):
        if verdict == "MISMATCH":
            self.bad += 1
        self.rows.append((what, str(sstui), str(independent), verdict, note))

    def exact(self, what, sstui, independent, note=""):
        self.add(what, sstui, independent, "ok" if sstui == independent else "MISMATCH", note)

    def close(self, what, sstui, independent, note=""):
        """Two reads moments apart: allow what churn explains."""
        diff = abs(sstui - independent)
        if diff == 0:
            v = "ok"
        elif diff <= max(2, 0.02 * max(sstui, independent)):
            v = "~"
        else:
            v = "MISMATCH"
        self.add(what, sstui, independent, v, note)

    def print(self):
        w = [max(len(r[i]) for r in self.rows + [("check", "sstui", "independent", "", "")]) for i in range(4)]
        line = f"  {{:<{w[0]}}}  {{:>{w[1]}}}  {{:>{w[2]}}}  {{:<{w[3]}}}  {{}}"
        print(line.format("check", "sstui", "independent", "", ""))
        for r in self.rows:
            print(line.format(*r))


def main():
    ap = argparse.ArgumentParser(description=(__doc__ or "").split("\n\n")[0])
    ap.add_argument("--sstui", default="./sstui", help="the sstui binary (default ./sstui)")
    ap.add_argument("--seconds", type=int, default=10, help="how long to record (default 10)")
    ap.add_argument("--interval", default="1s", help="sstui's poll interval (default 1s)")
    ap.add_argument("--collector", help="passed to sstui record (netlink, ss, auto)")
    ap.add_argument("--keep", help="keep the recording and sstui's output in this directory")
    a = ap.parse_args()

    sstui = shutil.which(a.sstui) or a.sstui
    work = a.keep or tempfile.mkdtemp(prefix="crosscheck.")
    os.makedirs(work, exist_ok=True)
    rec = os.path.join(work, "crosscheck.jsonl")

    cmd = [sstui, "record", "-o", rec, "--duration", f"{a.seconds}s", "--interval", a.interval]
    if a.collector:
        cmd += ["--collector", a.collector]
    print(f"recording {a.seconds}s with: {' '.join(cmd)}", file=sys.stderr)
    before = read_counters()
    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL)
    socks = ss_snapshot()
    after = read_counters()
    with open("/proc/sys/net/ipv4/ip_local_port_range") as f:
        live_range = f.read()

    # check exits 1-3 for findings; only its JSON matters here.
    res = subprocess.run([sstui, "check", "--json", rec], check=False, capture_output=True, text=True)
    try:
        check = json.loads(res.stdout)
    except json.JSONDecodeError:
        sys.exit(f"crosscheck: sstui check --json gave no JSON (exit {res.returncode}): {res.stderr.strip()}")
    with open(os.path.join(work, "check.json"), "w") as f:
        json.dump(check, f, indent=2)
    header, recorded = read_recording(rec)
    polls = [p for p in recorded if not p.get("err")]  # check skips failed polls too
    if len(polls) < 2:
        sys.exit(f"crosscheck: only {len(polls)} good polls recorded; record longer")
    first, prev, last = polls[0], polls[-2], polls[-1]
    conns = last.get("conns") or []
    first_sys, prev_sys, last_sys = (p.get("sys") or {} for p in (first, prev, last))
    rsocks = [conn_tuple(c) for c in conns]
    last_t = last["t"]
    r = Report()

    print(f"\nsstui {header.get('version')}, collector {header.get('collector', 'ss (not recorded)')}, "
          f"{len(polls)} polls ({len(recorded) - len(polls)} failed); "
          f"ss snapshot taken after the last poll ({last_t})\n")

    # Collection: host counters. A counter that only grows must lie between
    # the reads taken before and after the recording, in order.
    checked, wrong = 0, []
    for k, v_last in last_sys.items():
        if k in GAUGES or k not in before or k not in after or k not in first_sys:
            continue
        checked += 1
        if not before[k] <= first_sys[k] <= v_last <= after[k]:
            wrong.append(f"{k}: {before[k]} <= {first_sys[k]} <= {v_last} <= {after[k]}")
    if not checked:
        wrong.append("sstui recorded none of the host counters /proc has")
    r.add("host counters within /proc's before/after reads", f"{checked - len(wrong)}/{checked}",
          f"{checked}", "ok" if not wrong else "MISMATCH", "; ".join(wrong[:3]))

    # Collection: the sockets, against ss read just after.
    by_r = collections.Counter((s[0], s[1]) for s in rsocks)
    by_s = collections.Counter((s[0], s[1]) for s in socks)
    for proto, state in sorted(by_r.keys() | by_s.keys()):
        r.close(f"{proto} {state} sockets (last poll vs ss)", by_r[(proto, state)], by_s[(proto, state)])
    # Every listener, counted: SO_REUSEPORT groups share one address.
    lis_r = collections.Counter(s for s in rsocks if s[1] == "LISTEN")
    lis_s = collections.Counter(s for s in socks if s[1] == "LISTEN")
    differ = sorted((lis_r - lis_s).keys() | (lis_s - lis_r).keys())
    r.add("listening sockets, exactly", lis_r.total(), lis_s.total(), "MISMATCH" if differ else "ok",
          "; ".join(f"{s[0]} {endpoint(s[2], s[3])}: sstui {lis_r[s]}, ss {lis_s[s]}" for s in differ[:3]))
    est_r = {s for s in rsocks if s[1] == "ESTAB"}
    est_s = {s for s in socks if s[1] == "ESTAB"}
    r.close("established 4-tuples in both", len(est_r & est_s), max(len(est_r), len(est_s)),
            f"only sstui {len(est_r - est_s)}, only ss {len(est_s - est_r)}: opened or closed in between")

    # Aggregation: what `sstui check --json` prints, from its own recording.
    r.exact("check: sockets", check.get("sockets"), len(conns), "the last poll's sockets")
    r.exact("check: established", check.get("established"), count(conns, lambda c: c["State"] == "ESTAB"),
            "TCP ESTAB at the last poll (sstui calls connected UDP UDP_ESTAB)")

    # Aggregation: the host retransmit rate over the last poll, data only
    # (handshake retries, TcpExt:TCPSynRetrans, aren't data being resent).
    def delta(k, a_, b_):
        return a_.get(k, 0) - b_.get(k, 0)
    out = delta("Tcp:OutSegs", last_sys, prev_sys)
    re = delta("Tcp:RetransSegs", last_sys, prev_sys)
    syn = delta("TcpExt:TCPSynRetrans", last_sys, prev_sys)
    got = check.get("retrans_pct")
    need = ("Tcp:OutSegs", "Tcp:RetransSegs")
    if not all(k in last_sys and k in prev_sys for k in need):
        r.add("check: host retransmit %", got, "-", "MISMATCH", "sstui recorded no TCP counters")
    elif out < MIN_RETRANS_SEGS:
        r.exact("check: host retransmit %", got, None, f"{out} segments sent in the last poll: too few to rate")
    else:
        data = max(re - syn, 0) / out * 100
        both = re / out * 100
        if got is not None and abs(got - data) < 1e-9:
            r.add("check: host retransmit %", f"{got:.3f}", f"{data:.3f}", "ok", "data only")
        elif got is not None and abs(got - both) < 1e-9 and syn:
            r.add("check: host retransmit %", f"{got:.3f}", f"{data:.3f}", "MISMATCH",
                  f"sstui counts {syn} handshake retries as data: {both:.3f}%")
        else:
            r.add("check: host retransmit %", got, f"{data:.3f}", "MISMATCH")
    wout = delta("Tcp:OutSegs", after, before)
    if wout:
        wre, wsyn = delta("Tcp:RetransSegs", after, before), delta("TcpExt:TCPSynRetrans", after, before)
        print(f"  (whole window from /proc: {wout} segments out, {max(wre - wsyn, 0) / wout * 100:.3f}% "
              f"data retransmitted, {wre / wout * 100:.3f}% with {wsyn} handshake retries)\n")

    # The System tab's CurrEstab: the kernel's count of ESTABLISHED and
    # CLOSE-WAIT TCP sockets (tcp_set_state), against ss's.
    def tcp_est(s):
        return s[0] == "tcp" and s[1] in ("ESTAB", "CLOSE-WAIT")
    r.close("CurrEstab (/proc) vs ss ESTAB+CLOSE-WAIT", after["Tcp:CurrEstab"], count(socks, tcp_est),
            "the kernel against itself: a check of this host, not of sstui")
    if "Tcp:CurrEstab" in last_sys:
        r.close("CurrEstab sstui read vs its own sockets", last_sys["Tcp:CurrEstab"], count(rsocks, tcp_est),
                "System tab's CurrEstab")

    # The Perf tab's ephemeral ports: distinct local ports in the range, for
    # the fuller of TCP and UDP (each takes ports from its own table).
    rng = None
    for p in polls:
        rng = (p.get("sysctl") or {}).get("net.ipv4.ip_local_port_range", rng)
    lo, hi = port_range(rng or live_range)
    used_r, used_s = ports_in_use(rsocks, lo, hi), ports_in_use(socks, lo, hi)
    for proto in sorted(set(used_r) | set(used_s)):
        r.close(f"ephemeral {proto} ports in {lo}-{hi}", used_r.get(proto, 0), used_s.get(proto, 0))

    r.print()
    if used_r:
        proto = min(used_r, key=lambda p: (-used_r[p], p))
        size = hi - lo + 1
        print(f"\nThe Perf tab should read about: Ephemeral ports: {used_r[proto]}/{size} "
              f"({lo}-{hi}, {used_r[proto] / size * 100:.1f}% used, {proto.upper()})")
    print("\n'~': two reads moments apart differ by no more than sockets opening and closing explain.")
    if a.keep:
        print(f"Recording and sstui's output: {work}")
    else:
        shutil.rmtree(work, ignore_errors=True)
    if r.bad:
        print(f"crosscheck: {r.bad} check(s) disagree", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
