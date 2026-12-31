#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher
"""netmesh.py -- measure round-trip time, jitter, loss and path MTU between hosts.

Usage: netmesh.py check HOST [HOST...]     one-shot: probe, report, clean up
       netmesh.py gen [--servers FILE]     write mesh.csv for repeatable runs
       netmesh.py start | status | stop | clean
       netmesh.py summarize [--grid DIR]   collect reports and diagnose
       netmesh.py run --for SECONDS        start, hold, summarize, stop
       netmesh.py paths [--worst N]        where a sick pair's route diverges
       netmesh.py doctor                   can this fleet run netmesh at all?
       netmesh.py selftest                 prove it works on this machine alone
       netmesh.py help                     every flag of every verb

Common options (each also has an environment variable):
  --mesh FILE          mesh file to use         (NETMESH_MESH, default mesh.csv)
  --user NAME          ssh user                 (NETMESH_USER, default none)
  --jobs N             hosts contacted at once  (NETMESH_JOBS, default 16)
  --remote-dir DIR     working dir on hosts     (NETMESH_REMOTE_DIR,
                                                 default /var/tmp/netmesh);
                       netmesh deploys only into one it made, and
                       `clean` removes only that
  --python PATH        remote interpreter       (NETMESH_PYTHON,
                                                 default python3)
  --ssh CMD/--scp CMD  transports               (NETMESH_SSH, NETMESH_SCP)
  --reports DIR        where reports land       (NETMESH_REPORTS,
                                                 default reports)
  --for SECONDS        how long to probe        (check/run, default 30)
  --pps N              probes per second/pair   (NETMESH_PPS, default 10)
  --size N             probe payload bytes      (NETMESH_SIZE, default 64)
  --port N             agent UDP port           (NETMESH_PORT, default 5310)
  --mtu-ceiling N      largest path MTU tried   (NETMESH_MTU_CEILING, 9000)
  --pmtu-every S       re-probe path MTU every  (NETMESH_PMTU_EVERY, 300)
  --flows N            source ports per pair    (NETMESH_FLOWS, default 1)
  --hops N             time the first N hops    (NETMESH_HOPS, default off)
  --overlay FILE       floor-plan results file  (NETMESH_OVERLAY)
  --json               the summary as JSON on stdout; the report and
                       progress go to stderr
  --include-self       run an agent here too, with no ssh
  --dry-run            print each ssh/scp command instead of running it

summarize counts loss only over the report intervals every agent was
running for.  It finds them by the probe sequence numbers in the tx and rx
rows (seq_min, seq_max), never by comparing one host's clock with
another's: a clock that is out, by any amount, or stepped mid-run, moves
no loss.  Reports from an older agent carry none and are cut by each
host's clock, as before; the summary says so.  The forward/return split
still lines rows up by their stamps (`skew` checks the clocks).

Exit status
  0    the verb did what it was asked on every host; a summary that names
       sick links is still 0, since the report is the answer
  1    it did not: a host that could not be reached, deployed to,
       collected from, stopped or cleaned, reports with nothing in them,
       or a selftest that failed
  2    usage error, or a mesh file that cannot be used
  129  selftest, check or run ended by SIGHUP (a closed terminal, a
       dropped ssh session), which they treat as an interrupt unless it
       was being ignored (nohup); any other verb is simply killed by one
  130  interrupted (Ctrl-C); selftest stops its two agents first
  143  selftest, check or run ended by SIGTERM, which they treat as an
       interrupt; any other verb is simply killed by one
  check and run, interrupted while probing, finish rather than abandon the
  run: check cleans every host, run stops the command it was given after
  `--` and what that started, summarizes what was measured and stops the
  agents, and each then exits 0 or 1 as above, not 129, 130 or 143.
  Interrupted while deploying or starting, check cleans the hosts it had
  reached, run stops the agents it had started, and they exit 130 (143
  after a SIGTERM, 129 after a SIGHUP).  Interrupted again while tidying
  up they exit the same way with nothing more stopped.

Full manual: https://binnacle.readthedocs.io/en/latest/tools/netmesh.html
"""

import argparse
import bisect
import csv
import errno
import io
import os
import re
import secrets
import select
import shlex
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

VERSION = "0.19.0"
PROG = os.path.basename(sys.argv[0]) or "netmesh.py"

# ---------------------------------------------------------------------------
# Wire format
# ---------------------------------------------------------------------------
#
# Fixed 32-byte header, then zero padding out to the requested size.
#   magic | kind | flags | src index | packet len | reply len | seq | t_send
# `src index` is the sender's row number in the mesh, so accounting never
# depends on names or on reverse DNS.  `t_send` is the sender's own
# monotonic clock in microseconds, echoed back untouched -- that is what
# makes the round-trip exact with no clock sync.
MAGIC = b"NMSH"
HDR = struct.Struct("!4sBBHIIQQ")
HDR_SIZE = HDR.size                 # 32
MAX_SIZE = 65507                    # largest UDP payload over IPv4
KIND_REQ, KIND_REP = 0, 1
FLAG_PMTU = 1                       # this probe is a path-MTU search step

DEFAULT_PORT = 5310
DEFAULT_MESH = "mesh.csv"
DEFAULT_SERVERS = "servers.txt"
DEFAULT_REMOTE_DIR = "/var/tmp/netmesh"
DEFAULT_PPS = 10.0
DEFAULT_SIZE = 64
DEFAULT_FOR = 30.0
DEFAULT_INTERVAL = 5.0
DEFAULT_MTU_CEILING = 9000
DEFAULT_PMTU_EVERY = 300.0
MIN_MTU_PAYLOAD = 508               # 576-byte IPv4 minimum, less headers
IP_HDR_UDP = 28                     # IPv4 20 + UDP 8

# Asking for the reply's TTL, and reading it back.  Two different numbers,
# which is the trap: IP_RECVTTL (12) is the option that turns the ancillary
# data on, but what arrives alongside each datagram is tagged IP_TTL (2).
# Python exposes neither name on Linux, so both are spelled out.  The
# payload is a native int on Linux and a single byte elsewhere; both are
# read, because guessing wrong yields a plausible number rather than an
# error.
IP_RECVTTL_OPT = 12
IP_TTL_CMSG = 2

# Locating the queue: a probe sent with a small TTL dies at a router, which
# says so with an ICMP Time Exceeded.  IP_RECVERR queues that to the very
# socket that sent it, readable with MSG_ERRQUEUE -- no raw socket and no
# root, which is what `tracepath` does and what this package's "needs no
# CAP_NET_RAW" rule requires.  A raw ICMP socket would have been simpler
# and is not available to the fleet.
IP_RECVERR_OPT = 11
SO_EE_ORIGIN_ICMP = 2
ICMP_TIME_EXCEEDED = 11
ICMP_DEST_UNREACH = 3
# Which probe an error belongs to is read off the destination port the
# kernel reports for the offending datagram, so one socket can have all
# the hops in flight at once instead of one socket per TTL.
HOP_PORT_BASE = 33434
MAX_HOPS = 30
# Linux hands the TTL over as a native int, other kernels as one byte.
# Room for the larger, so neither is truncated.
MAX_TTL_CMSG = 8

# Flow spreading.  One source port means one 5-tuple, which means one path
# through any LAG or ECMP fabric: a sick bundle member is hit or missed by
# luck, and that is the classic fault that will not reproduce.  Sweeping
# the source port takes several paths instead and keeps them apart.
DEFAULT_FLOWS = 1                   # one flow: what a single socket does
SUGGESTED_FLOWS = 8                 # what to reach for when hunting
MAX_FLOWS = 64
# A bucket's p50 is only worth comparing once it rests on this many
# replies.  Below it the bucket is reported as thin rather than ranked:
# the rate is split across the buckets, so a short run at a low rate can
# leave each one with too few samples to mean anything.
FLOW_MIN_SAMPLES = 30

REPORT_NAME = "report.csv"
LOG_NAME = "agent.log"
PID_NAME = "agent.pid"
MESH_NAME = "mesh.csv"
# The file in every directory netmesh makes on a host, holding the id of the
# deployment that made it.  `start` deploys only into a directory it makes
# or one that holds this; `clean` removes only a directory that holds it.
SENTINEL = ".netmesh-owned"

SSH_OPTS = ["-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ConnectTimeout=10"]

REPORT_FIELDS = [
    "ts", "host", "dir", "peer", "probe", "size", "target_pps",
    "sent", "recv", "loss_pct",
    "rtt_min_us", "rtt_avg_us", "rtt_p50_us", "rtt_p99_us", "rtt_max_us",
    "jitter_us", "path_mtu", "mtu_state", "agent_cpu_pct", "note",
    "rx_usecs", "flow", "reply_ttl", "ttl_hops", "hop_ttl", "hop_addr",
    # The lowest and highest probe sequence number this interval sent the
    # peer (tx) or received from it (rx).  Both ends of a pair see the same
    # probe, so these place one host's intervals against another's with no
    # clock involved -- which is how `summarize` finds the span every agent
    # was running (see seq_window).
    "seq_min", "seq_max",
]

CONFIG_KEYS = ("size", "port", "pps", "pmtu", "mtu_ceiling", "pmtu_every",
               "flows", "hops")

# What each numeric key in that line has to be, checked once when the mesh
# is read.  The line is the one thing the whole fleet shares -- netmesh
# copies itself and this file to every host -- so `size=big` used to reach
# every agent and kill each one with a traceback in its own log, leaving
# `status` to report a fleet that simply would not start. Caught here it
# is one message, on the box of whoever edited the file.
#
# Only the port carries a range: the rest are clamped where they are used
# (_packet bounds the payload, flows and hops are clamped to their maxima),
# and a port is not, because it is handed to bind and sendto.
CFG_NUMERIC = {
    "size": (int, None, None),
    "port": (int, 1, 65535),
    "pps": (float, None, None),
    "mtu_ceiling": (int, None, None),
    "pmtu_every": (float, None, None),
    "flows": (int, None, None),
    "hops": (int, None, None),
}


def check_cfg(cfg, where):
    """Hold a run config to the table above, naming WHERE it came from.

    Run when a mesh is read *and* when one is written.  Reading alone was
    not enough: `gen --port 0` exited 0, wrote the file, and every later
    command then refused it with this function's own message -- the file
    was rejected by the tool that had just reported writing it.
    """
    for key in sorted(cfg):
        if key not in CFG_NUMERIC:
            continue
        cast, low, high = CFG_NUMERIC[key]
        try:
            value = cast(cfg[key])
        except ValueError:
            die("%s: %s=%s is not a number" % (where, key, cfg[key]))
        if (low is not None and value < low) or \
                (high is not None and value > high):
            die("%s: %s=%s is out of range (want %d-%d)"
                % (where, key, cfg[key], low, high))


# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

def _stdio_safe():
    """Never lose a report to a character the locale cannot spell.

    On a box with LANG=C -- a RHEL 8 default, and the floor this package
    targets -- stdout is ASCII, so a single UTF-8 name echoed out of a log,
    a process table or a remote command turns the whole report into a
    UnicodeEncodeError.  Degrading the character is the same bargain the
    rest of these tools already make with --ascii: the run is worth more
    than the byte.
    """
    for name in ("stdout", "stderr"):
        stream = getattr(sys, name, None)
        if stream is None or not hasattr(stream, "buffer"):
            continue
        enc = (getattr(stream, "encoding", None) or "").lower()
        if enc.replace("-", "_") in ("ascii", "ansi_x3.4_1968", "us_ascii"):
            setattr(sys, name, io.TextIOWrapper(
                stream.buffer, encoding=stream.encoding,
                errors="backslashreplace", line_buffering=True))


def _reader_gone():
    """Whatever was reading standard output has stopped (``| head``).

    Nothing more can reach it, so stdout goes to /dev/null: what is still
    buffered has somewhere to go, and the interpreter's own flush at exit
    does not report the closed pipe a second time and exit 120 over it.
    """
    try:
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
    except (OSError, ValueError, AttributeError):
        pass


def _flush_stdout():
    """Write out what standard output is still holding, so that a reader
    who has gone is found by main() and not by the interpreter on its way
    out.  Only that is raised: anything else wrong with stdout (a full
    disk) is the interpreter's to report, as it was."""
    try:
        sys.stdout.flush()
    except BrokenPipeError:
        raise
    except (OSError, ValueError, AttributeError):
        pass


def die(msg, code=2):
    """Exit with a usage-style status (2), as argparse does -- so a bad mesh
    file is never mistaken for a run that merely found problems (1)."""
    sys.stderr.write("%s: %s\n" % (PROG, msg))
    sys.stderr.flush()
    raise SystemExit(code)


class _WriteGuard(object):
    """Full disk, quota, missing directory: name the file and stop.

    Wraps a block writing an output the user asked for by path.  Only
    OSError becomes the message, and only when a path was really given,
    so stdout keeps its ordinary pipe semantics.  A traceback here would
    bury the one fact that matters: which file could not be written.

    The block writes to ``target``: a temporary file beside the real one,
    renamed over it only when the block finishes, so a write that fails
    leaves the file that was there before as it was -- a half-written CSV
    that parses is worse than none, and so is losing yesterday's.  The
    mode and owner of a file being replaced are carried across.  With no
    path, ``-`` or ``appending``, ``target`` is the path itself: stdout,
    or a file whose earlier lines predate this run and are still good.
    """

    def __init__(self, path, appending=False):
        self.path = path
        self.appending = appending
        self.target = path
        self._real = None

    def __enter__(self):
        if self.path and self.path != "-" and not self.appending:
            self._real = os.path.realpath(self.path)
            head, tail = os.path.split(self._real)
            # The temporary name keeps the real one's ending, so a writer
            # that looks at it (".gz") behaves as it would on the real one.
            self.target = os.path.join(head, ".%d.tmp.%s" % (os.getpid(), tail))
        return self

    def __exit__(self, exc_type, exc, tb):
        made = self._real is not None and os.path.lexists(self.target)
        if made and exc_type is None:
            try:
                try:
                    st = os.stat(self._real)
                except OSError:
                    st = None
                if st is not None:
                    os.chmod(self.target, st.st_mode & 0o7777)
                    try:
                        os.chown(self.target, st.st_uid, st.st_gid)
                    except OSError:
                        pass    # not root: the mode is the half that leaks
                os.replace(self.target, self._real)
                return False
            except OSError as e:
                exc_type, exc = OSError, e
        if made:
            try:
                os.unlink(self.target)
            except OSError:
                pass
        if self.path and exc_type is not None and issubclass(exc_type, OSError):
            if not made and not self.appending and self.path != "-":
                # The block wrote the path itself, not ``target``: what it
                # left there is the partial file.
                try:
                    os.unlink(self.path)
                except OSError:
                    pass
            die("cannot write %s: %s" % (self.path, exc))
        return False


# Where log() writes: stdout, unless something else owns stdout.  With
# --json the summary document is the whole of stdout -- a report printed
# ahead of it made the output unparseable as JSON -- so the report and the
# progress lines go to stderr instead (set in _main).
_LOG_STREAM = [None]
# Set once a SIGHUP has been taken: the terminal the progress lines went
# to may be gone, and a line that cannot be written must not be what stops
# the hosts being tidied.
_HUNG_UP = [False]
# Set once standard output has been found closed, for the same reason.
_READER_GONE = [False]


def log(msg):
    stream = _LOG_STREAM[0] or sys.stdout
    try:
        stream.write("%s\n" % msg)
        stream.flush()
    except BrokenPipeError:
        if _HUNG_UP[0] or _READER_GONE[0]:
            return
        if stream is not sys.stdout:
            raise
        # Whatever was reading the progress has gone (`| head`).  The
        # lines after this one go nowhere, quietly, and the verb is
        # stopped as a Ctrl-C would stop it -- so `check` still cleans
        # the hosts it reached and `run` still stops its agents -- and
        # main() ends the run with status 0.
        _READER_GONE[0] = True
        _reader_gone()
        raise _ReaderGone()
    except (OSError, ValueError):
        if not _HUNG_UP[0]:
            raise


def plural(n, word, many=None):
    """'1 host', '2 hosts'."""
    return "%d %s" % (n, word if n == 1 else (many or word + "s"))


def fmt_us(us):
    if us is None or us == "":
        return "-"
    us = float(us)
    if us >= 1e6:
        return "%.2fs" % (us / 1e6)
    if us >= 1000:
        return "%.1fms" % (us / 1000.0)
    return "%.0fus" % us


def fmt_secs(s):
    """'90' -> '1m30s', '7500' -> '2h05m': durations for humans."""
    s = int(round(s))
    if s < 60:
        return "%ds" % s
    if s < 3600:
        return "%dm%02ds" % (s // 60, s % 60)
    return "%dh%02dm" % (s // 3600, s % 3600 // 60)


def pct(part, whole):
    return (part / whole * 100.0) if whole else 0.0


def loss_of(sent, got):
    """Percent of SENT that did not arrive, never below zero."""
    return max(0.0, pct(sent - got, sent))


def _env(name, default=None):
    v = os.environ.get("NETMESH_" + name)
    return v if v not in (None, "") else default


def _env_num(name, default, cast=float):
    v = _env(name)
    if v is None:
        return default
    try:
        return cast(v)
    except ValueError:
        die("NETMESH_%s is not a number: %r" % (name, v))


# ---------------------------------------------------------------------------
# RTT histogram
# ---------------------------------------------------------------------------
#
# Quarter-octave buckets: constant memory, no sorting, and about 20% wide,
# which is plenty to tell 200us from 8ms -- the question actually being
# asked here.  Exact min/mean/max are tracked separately, so the only
# approximation is in the percentiles.

RTT_OCTAVES = 32
RTT_NBUCKETS = RTT_OCTAVES * 4


def _ttl_of(ancillary):
    """The reply's TTL out of one datagram's ancillary data, or None.

    The option asked for is IP_RECVTTL, but what comes back is tagged
    IP_TTL, and Python names neither on Linux -- so this matches on the
    numbers and reads the payload both ways it is written.  Anything it
    does not recognise is None rather than a guess: a wrong TTL here is a
    plausible number that would be reported as a path change.
    """
    for level, ctype, data in ancillary or ():
        if level != socket.IPPROTO_IP or ctype != IP_TTL_CMSG:
            continue
        if len(data) >= 4:
            return struct.unpack("i", data[:4])[0]
        if len(data) >= 1:
            return ord(data[:1])
    return None


class HopStat(object):
    """One hop's worth of one peer's path, for one interval.

    Keyed by TTL rather than by address, because the address is what
    changes when the route moves and the position in the path is what
    stays comparable.  The address is carried along so a finding can name
    the router, but two intervals are compared by hop number.
    """

    def __init__(self, ttl):
        self.ttl = ttl
        self.addr = ""
        self.reset()

    def reset(self):
        self.sent = 0
        self.recv = 0
        self.rtt_sum = 0.0
        self.rtt_min = None
        self.rtt_max = None
        self.hist = [0] * RTT_NBUCKETS

    def record(self, rtt_us, addr):
        self.recv += 1
        self.rtt_sum += rtt_us
        if self.rtt_min is None or rtt_us < self.rtt_min:
            self.rtt_min = rtt_us
        if self.rtt_max is None or rtt_us > self.rtt_max:
            self.rtt_max = rtt_us
        self.hist[rtt_bucket(rtt_us)] += 1
        if addr:
            self.addr = addr


def _hop_error(data):
    """One MSG_ERRQUEUE ancillary blob -> (icmp_type, icmp_code, router).

    `struct sock_extended_err` is 16 bytes -- errno, origin, type, code,
    pad, info, data -- followed by the `sockaddr_in` of whoever sent the
    error.  Read by offset rather than by a name Python does not define.
    Anything not originating from ICMP is None: a local error such as an
    unreachable route is a real failure but not a hop.
    """
    if data is None or len(data) < 24:
        return None
    origin, etype, ecode = struct.unpack("BBB", data[4:7])
    if origin != SO_EE_ORIGIN_ICMP:
        return None
    addr = socket.inet_ntoa(data[20:24])
    return etype, ecode, addr


def rtt_bucket(us):
    us = int(us)
    if us < 4:
        return max(0, us)
    octave = us.bit_length() - 1
    frac = (us >> (octave - 2)) & 3
    return min(RTT_NBUCKETS - 1, octave * 4 + frac)


def rtt_bucket_us(i):
    """Upper edge of bucket i, in microseconds."""
    octave, frac = divmod(i, 4)
    return (1 << octave) * (1.0 + (frac + 1) / 4.0)


def rtt_percentile(hist, q):
    total = sum(hist)
    if not total:
        return None
    want = total * q
    seen = 0
    for i, n in enumerate(hist):
        seen += n
        if seen >= want:
            return rtt_bucket_us(i)
    return rtt_bucket_us(len(hist) - 1)


try:
    _CLK_TCK = os.sysconf("SC_CLK_TCK") or 100
except (ValueError, OSError, AttributeError):
    _CLK_TCK = 100


def read_self_cpu():
    """This agent's own CPU time in seconds (user + system).

    One agent is one Python process, so this caps near 100% of a single
    core.  When it reads near 100 the tool is the bottleneck, not the
    network, and every other number on the page should be distrusted.
    """
    try:
        with io.open("/proc/self/stat", encoding="utf-8-sig", errors="replace") as f:
            fields = f.read().rsplit(") ", 1)[-1].split()
        return (int(fields[11]) + int(fields[12])) / float(_CLK_TCK)
    except (OSError, IndexError, ValueError):
        return None


# ---------------------------------------------------------------------------
# The mesh file
# ---------------------------------------------------------------------------

class Mesh(object):
    def __init__(self):
        self.hosts = []             # ordered host names
        self.addrs = {}
        self.ports = {}
        self.pingonly = set()
        self.rate = {}              # rate[src][dst] = probes/sec
        self.cfg = {}

    def index(self, host):
        return self.hosts.index(host)

    def endpoint(self, host):
        return self.addrs[host], self.ports[host]

    def peers_of(self, host):
        return [(d, r) for d, r in sorted(self.rate.get(host, {}).items())
                if r > 0]

    def pairs(self):
        for s in self.hosts:
            for d, r in self.peers_of(s):
                yield s, d, r


def parse_token(tok):
    """'[~]name[=addr[:port]]' -> (name, addr, port_or_None, ping_only).

    A bare address is its own name, so a plain list of IPs just works.
    A leading '~' marks an endpoint that cannot run an agent.
    """
    tok = tok.strip()
    ping_only = tok.startswith("~")
    if ping_only:
        tok = tok[1:].strip()
    bare = "=" not in tok
    if bare:
        name = addr = tok
    else:
        name, addr = tok.split("=", 1)
        name, addr = name.strip(), addr.strip()
    # Refuse IPv6 outright rather than mis-parsing it: the bracket form
    # would otherwise be split on its own colons into a nonsense address
    # and port, and the run would silently measure the wrong thing.
    if addr.startswith("[") or addr.count(":") > 1:
        die("IPv6 addresses are not supported yet: %r" % tok)
    port = None
    if ":" in addr:
        addr, p = addr.rsplit(":", 1)
        try:
            port = int(p)
        except ValueError:
            die("bad port in host token %r" % tok)
        # Checked here rather than left to fail at bind time: int() is
        # happy with -5 and 99999, and the socket error that follows names
        # the port without naming the mesh row it came from.
        if not 1 <= port <= 65535:
            die("port %d is out of range in host token %r (want 1-65535)"
                % (port, tok))
        if bare:
            name = addr
    if not name or not addr:
        die("bad host token %r (want [~]name[=addr[:port]])" % tok)
    return name, addr, port, ping_only


def fmt_token(mesh, host):
    tok = "%s=%s" % (host, mesh.addrs[host])
    if mesh.ports[host] != int(mesh.cfg.get("port", DEFAULT_PORT)):
        tok += ":%d" % mesh.ports[host]
    if host in mesh.pingonly:
        tok = "~" + tok
    return tok


def parse_rate(cell, where):
    """A mesh cell: '' or '0' means no probing, otherwise probes/sec."""
    cell = cell.strip().lower()
    if not cell:
        return 0.0
    try:
        v = float(cell)
    except ValueError:
        die("%s: %r is not a probe rate (a number, or empty)" % (where, cell))
    if v < 0:
        die("%s: negative probe rate %r" % (where, cell))
    return v


def load_mesh(path):
    """Read a mesh CSV plus the '# key=value' run config above it."""
    if not os.path.isfile(path):
        die("mesh not found: %s  (make one with: %s gen --servers %s)"
            % (path, PROG, DEFAULT_SERVERS))
    cfg = {}
    data_lines = []
    line_numbers = []
    with io.open(path, encoding="utf-8-sig", errors="replace") as f:
        for lineno, line in enumerate(f, start=1):
            if line.startswith("#"):
                for part in line[1:].split():
                    if "=" in part:
                        k, v = part.split("=", 1)
                        if k in CONFIG_KEYS:
                            cfg[k] = v
                continue
            if line.strip():
                data_lines.append(line)
                # Errors quote the line number in the file the user is
                # editing, not the index of the row within the grid.
                line_numbers.append(lineno)
    if not data_lines:
        die("%s: no grid found (just comments?)" % path)

    check_cfg(cfg, path)

    rows = list(csv.reader(data_lines))
    header = rows[0]
    if len(header) < 2:
        die("%s: header row needs at least one host column" % path)

    mesh = Mesh()
    mesh.cfg = cfg
    default_port = int(cfg.get("port", DEFAULT_PORT))
    for tok in header[1:]:
        if not tok.strip():
            continue
        name, addr, port, ping_only = parse_token(tok)
        if name in mesh.addrs:
            die("%s: host %r appears twice in the header row" % (path, name))
        mesh.hosts.append(name)
        mesh.addrs[name] = addr
        mesh.ports[name] = port or default_port
        if ping_only:
            mesh.pingonly.add(name)
    if not mesh.hosts:
        die("%s: header row lists no hosts" % path)

    for host in mesh.hosts:
        mesh.rate[host] = {}

    seen = set()
    for ri, row in enumerate(rows[1:], start=1):
        rn = line_numbers[ri] if ri < len(line_numbers) else ri + 1
        if not row or not row[0].strip():
            continue
        name = parse_token(row[0])[0]
        if name not in mesh.rate:
            die("%s line %d: host %r is not in the header row"
                % (path, rn, name))
        if name in seen:
            die("%s line %d: host %r appears twice" % (path, rn, name))
        seen.add(name)
        for cn, cell in enumerate(row[1:]):
            if cn >= len(mesh.hosts):
                break
            dst = mesh.hosts[cn]
            where = "%s line %d column %d (%s -> %s)" % (path, rn, cn + 2,
                                                        name, dst)
            rate = parse_rate(cell, where)
            if rate <= 0:
                continue
            if dst == name:
                die("%s: a host cannot probe itself" % where)
            if name in mesh.pingonly:
                die("%s: %r is ping-only, so it cannot originate probes"
                    % (where, name))
            mesh.rate[name][dst] = rate

    if not any(mesh.rate[h] for h in mesh.hosts):
        die("%s: every cell is empty, so there is nothing to measure" % path)
    return mesh


def write_mesh(path, hosts, addrs, ports, pingonly, rate, cfg):
    # Refuse it here rather than writing a file this tool will not read.
    check_cfg(cfg, path)
    cfg_bits = " ".join("%s=%s" % (k, cfg[k]) for k in CONFIG_KEYS if k in cfg)
    default_port = int(cfg.get("port", DEFAULT_PORT))

    def tok(h):
        t = "%s=%s" % (h, addrs[h])
        if ports.get(h, default_port) != default_port:
            t += ":%d" % ports[h]
        return ("~" + t) if h in pingonly else t

    # A mesh is hand-edited (the '~' ping-only prefix is a human's mark),
    # so regenerating it must not silently widen its mode or replace a
    # symlink into a shared checkout with a regular file.
    path = os.path.realpath(path)
    try:
        st = os.stat(path)
    except OSError:
        st = None
    tmp = path + ".tmp"
    try:
        with io.open(tmp, "w", newline="", encoding="utf-8") as f:
            f.write("# netmesh mesh v1 -- rows probe, columns answer, "
                    "cells are probes/sec\n")
            f.write("# %s\n" % cfg_bits)
            w = csv.writer(f, lineterminator="\n")
            w.writerow(["src\\dst"] + [tok(h) for h in hosts])
            for s in hosts:
                row = [tok(s)]
                for d in hosts:
                    r = rate.get(s, {}).get(d, 0.0)
                    row.append("" if r <= 0 else ("%g" % r))
                w.writerow(row)
        if st is not None:
            os.chmod(tmp, st.st_mode & 0o7777)
            try:
                os.chown(tmp, st.st_uid, st.st_gid)
            except OSError:
                pass
        os.replace(tmp, path)
    except OSError:
        # a half-written mesh must not survive to be read as a mesh
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def read_servers(path):
    """Host tokens from a list file, or from stdin when PATH is '-', so
    `manifest floor.dc 'room[1]' | netmesh gen --servers -` works.  One or
    more tokens per line; '#' starts a comment."""
    if path == "-":
        # A pipe can carry a byte order mark too (`type hosts.txt | ssh
        # box netmesh gen --servers -`), and it was read as part of the
        # first host's name.  Decoded here as a file is, so a stray byte
        # costs a character and never the run.
        raw = getattr(sys.stdin, "buffer", None)
        if raw is not None:
            text = raw.read().decode("utf-8-sig", "replace")
        else:
            text = sys.stdin.read().lstrip("\ufeff")
        name = "stdin"
    else:
        if not os.path.isfile(path):
            die("server list not found: %s" % path)
        with io.open(path, encoding="utf-8-sig", errors="replace") as f:
            text = f.read()
        name = path
    out = []
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if line:
            out.extend(line.split())
    if not out:
        die("%s lists no hosts" % name)
    return out


# Ranges, as every other tool here takes them: node[01-24],
# node[1,3,5-8], rack[a-c]-node[01-04] (cartesian).  `reachable` leaves a
# range compact when every host in it answers, so a list it wrote reaches
# gen as node[03-04]; read as one host name that is a host that never
# answers.  canonical copy: binnacle/agree.py expand_range.
RANGE_RE = re.compile(r"\[([^\]]+)\]")


def expand_range(spec):
    m = RANGE_RE.search(spec)
    if not m:
        return [spec]
    # [::1] is an address, not a range (and parse_token refuses IPv6).
    if ":" in m.group(1):
        return [spec]
    before, body, after = spec[:m.start()], m.group(1), spec[m.end():]
    items = []
    for part in body.split(","):
        part = part.strip()
        if "-" in part and not part.startswith("-"):
            a, b = part.split("-", 1)
            a, b = a.strip(), b.strip()
            if a.isdigit() and b.isdigit():
                width = len(a) if a.startswith("0") else 0
                for v in range(int(a), int(b) + 1):
                    items.append(str(v).zfill(width) if width else str(v))
                continue
            if len(a) == 1 and len(b) == 1 and a.isalpha() and b.isalpha():
                for c in range(ord(a), ord(b) + 1):
                    items.append(chr(c))
                continue
            # a01-a04: the same letters in front of a number at both ends
            # are a numbered range that carries them.  Different letters
            # (a01-b04) are not one range, and are refused below.
            ma = re.match(r"^(.*\D)(\d+)$", a)
            mb = re.match(r"^(.*\D)(\d+)$", b)
            if ma and mb and ma.group(1) == mb.group(1):
                lo, hi = ma.group(2), mb.group(2)
                width = len(lo) if lo.startswith("0") else 0
                for v in range(int(lo), int(hi) + 1):
                    items.append(ma.group(1) + (str(v).zfill(width) if width
                                                else str(v)))
                continue
            die("cannot expand range %r in %r" % (part, spec))
        else:
            items.append(part)
    out = []
    for it in items:
        out.extend(expand_range(before + it + after))
    return out


# canonical copy: binnacle/agree.py check_brackets.
def check_brackets(tok):
    """Refuse a host token whose brackets do not pair: a range is only
    read between a [ and its ], so a half-written one would go on as
    text, and "10.0.0.[1-2" as the address of every host in the token."""
    depth = 0
    for ch in tok:
        if ch == "[":
            depth += 1
        elif ch == "]":
            depth -= 1
        if depth not in (0, 1):
            break
    if depth:
        die("bad brackets in host token %r: every [ needs its own ] before "
            "the next one opens, as in node[01-24]" % tok)
    if "[]" in tok:
        die("empty brackets in host token %r: a range needs something "
            "between [ and ], as in node[01-24]" % tok)


def expand_tokens(tokens):
    """Every range in a list of host tokens, expanded.  A range in a
    name=address token must expand to the same count on both sides, and
    pairs up in order (node[1-2]=10.0.0.[1-2]); a range in only the name
    gives every host the same address, which is refused: the other
    tools take that as every name at the one address, and here one
    address is one member of the mesh, so two names for it would be one
    machine probing itself and reported as a link."""
    out = []
    for tok in tokens:
        check_brackets(tok)
        lead = "~" if tok.startswith("~") else ""
        body = tok[len(lead):]
        if "=" in body:
            name, addr = body.split("=", 1)
            names, addrs = expand_range(name), expand_range(addr)
            if len(names) == 1 and len(addrs) == 1:
                out.append(tok)
            elif len(names) == len(addrs):
                out.extend("%s%s=%s" % (lead, n, a) for n, a in zip(names, addrs))
            elif len(addrs) == 1:
                die("range in %r gives %d names and 1 address: one address "
                    "is one member of the mesh, so each name needs its own "
                    "(node[1-2]=10.0.0.[1-2])" % (tok, len(names)))
            else:
                # The sentence agree, reachable and dredge refuse it in.
                die("range in %r gives %s and %s: a range on both sides of = "
                    "pairs up in order, so the two must come to the same count"
                    % (tok,
                       "1 name" if len(names) == 1 else "%d names" % len(names),
                       "%d addresses" % len(addrs)))
        else:
            out.extend(lead + n for n in expand_range(body))
    return out


def build_mesh(tokens, pps, cfg):
    """Full mesh from a list of host tokens: everyone probes everyone."""
    hosts, addrs, ports, pingonly = [], {}, {}, set()
    default_port = int(cfg.get("port", DEFAULT_PORT))
    for tok in tokens:
        name, addr, port, po = parse_token(tok)
        if name in addrs:
            die("host %r listed twice" % name)
        hosts.append(name)
        addrs[name] = addr
        ports[name] = port or default_port
        if po:
            pingonly.add(name)
    if len(hosts) < 2:
        die("need at least two hosts to measure anything (got %d)" % len(hosts))
    if len(hosts) == len(pingonly):
        die("every host is ping-only, so no agent could run anywhere")
    rate = {}
    for s in hosts:
        rate[s] = {}
        if s in pingonly:
            continue            # a ping-only endpoint never originates
        for d in hosts:
            if d != s:
                rate[s][d] = pps
    return hosts, addrs, ports, pingonly, rate


# ---------------------------------------------------------------------------
# Local-host detection (so --include-self needs no ssh)
# ---------------------------------------------------------------------------

def local_addresses():
    addrs = {"127.0.0.1", "localhost", "::1"}
    try:
        addrs.add(socket.gethostname())
        addrs.add(socket.getfqdn())
    except OSError:
        pass
    for name in list(addrs):
        try:
            for info in socket.getaddrinfo(name, None, socket.AF_INET):
                addrs.add(info[4][0])
        except (OSError, socket.gaierror):
            pass
    return addrs


_LOCAL = None


def is_local(addr):
    global _LOCAL
    if _LOCAL is None:
        _LOCAL = local_addresses()
    if addr in _LOCAL:
        return True
    return addr.startswith("127.")


# ---------------------------------------------------------------------------
# The agent
# ---------------------------------------------------------------------------

class Stream(object):
    """The counters one measured stream needs, in O(1) memory.

    Shared by a peer and by each of that peer's flow buckets: a bucket is
    measured exactly the way the peer is, so it must not grow a second,
    slightly different accounting of the same thing.
    """

    def __init__(self):
        self.reset()

    def reset(self):
        """Clear the per-interval counters; any search state survives."""
        self.sent = 0
        self.recv = 0
        self.hist = [0] * RTT_NBUCKETS
        self.rtt_min = None
        self.rtt_max = None
        self.rtt_sum = 0.0
        self.jitter = 0.0
        self.last_rtt = None
        self.note = ""
        # The reply TTL, and how often it changed within this interval.
        # Two scalars rather than one overloaded cell: the last TTL says
        # which path the interval ended on, and the count says whether it
        # was the same path throughout. A range like "58-60" in one column
        # would have been a string in a column of numbers.
        self.ttl_last = None
        self.ttl_hops = 0

    def record(self, rtt_us):
        self.recv += 1
        self.rtt_sum += rtt_us
        if self.rtt_min is None or rtt_us < self.rtt_min:
            self.rtt_min = rtt_us
        if self.rtt_max is None or rtt_us > self.rtt_max:
            self.rtt_max = rtt_us
        self.hist[rtt_bucket(rtt_us)] += 1
        # RFC 3550 smoothed jitter: the mean deviation between consecutive
        # transit times.  One float of state, no window to keep.
        if self.last_rtt is not None:
            d = abs(rtt_us - self.last_rtt)
            self.jitter += (d - self.jitter) / 16.0
        self.last_rtt = rtt_us

    def record_ttl(self, ttl):
        """One reply's TTL.  A change in it means the route moved.

        Counted rather than collected: what matters is that the hop count
        changed and how often, not the histogram of values it took.  A
        flap back and forth is two changes, which is the honest reading --
        the window still spans more than one path.
        """
        if ttl is None:
            return
        if self.ttl_last is not None and ttl != self.ttl_last:
            self.ttl_hops += 1
        self.ttl_last = ttl


class FlowState(Stream):
    """One source port's worth of one direction of one pair.

    `port` is the real source port the socket was given, recorded rather
    than an index because it is what the fabric actually hashed on and so
    the only value worth correlating with a switch's counters.
    """

    def __init__(self, port):
        self.port = port
        Stream.__init__(self)


class PeerState(Stream):
    """Everything one direction of one pair needs, in O(1) memory."""

    def __init__(self, name, idx, addr, port, rate, ping_only=False):
        # Per-hop state for the TTL sweep: what each hop measured, which
        # probes are outstanding, how long the path turned out to be, and
        # why the sweep is empty when it is.
        self.hop_stats = {}
        self.hop_sent = {}
        self.hop_last = None
        self.hop_note = ""
        self.name = name
        self.idx = idx
        self.addr = addr
        self.port = port
        self.rate = rate
        self.ping_only = ping_only
        self.unresolved = None      # why this peer's address is unusable
        self.flows = []
        self.next_flow = 0
        # Before Stream.__init__, whose reset() marks where the interval's
        # sequence numbers begin.
        self.seq = 0
        Stream.__init__(self)
        self.next_send = 0.0
        # Path MTU search state.
        self.mtu_lo = MIN_MTU_PAYLOAD
        self.mtu_hi = None
        self.mtu_best = None
        self.mtu_state = ""
        self.mtu_next = 0.0
        self.mtu_inflight = None
        self.mtu_deadline = 0.0
        self.mtu_tries = 0
        self.mtu_saw_small = False

    def reset(self):
        Stream.reset(self)
        # The interval's probes are numbered from here to seq - 1.
        self.seq_mark = self.seq
        for f in self.flows:
            f.reset()


class RxState(object):
    def __init__(self, name):
        self.name = name
        self.reset()

    def reset(self):
        self.recv = 0
        self.sent = 0
        # The lowest and highest sequence number that arrived from the peer
        # this interval: the probes this end and the sender both saw.
        self.seq_min = None
        self.seq_max = None


def resolve_addr(addr):
    """ADDR as the wire will carry it: a name resolved once, an IP as-is.

    The agent needs the numeric form for more than sendto.  Replies are
    attributed by their source address, and recvfrom only ever reports
    numbers -- a name left in the mesh would match no reply, and every
    pair would read as 100% loss while the network carried every packet.
    Resolving here also keeps DNS out of the send path, which would
    otherwise pay a lookup per probe.
    """
    try:
        return socket.gethostbyname(addr), None
    except OSError as exc:
        return None, getattr(exc, "strerror", None) or str(exc)


def _is_ipv4(text):
    parts = text.split(".")
    return len(parts) == 4 and all(p.isdigit() and int(p) <= 255 for p in parts)


# The one line every host runs to answer "which of my addresses does SPEC
# name?" -- the same substring match against `ip -o -4 addr show` that
# mx and iperf-orchestrator use, so one --bind means one NIC to all three.
BIND_SCRIPT = ("ip -o -4 addr show 2>/dev/null | grep -F -m1 -- %s | "
               "awk '{print $4}' | cut -d/ -f1")


def resolve_bind(spec):
    """--bind SPEC as an address to bind to: a whole IPv4 address as it
    is, anything else -- an interface name (eth1, data) or part of an
    address (10.20.) -- matched against this host's `ip -o -4 addr show`,
    as mx and iperf-orchestrator read their --bind.  Returns (ip, iface);
    iface is '' for an address given whole."""
    if not spec or _is_ipv4(spec):
        return spec, ""
    try:
        out = subprocess.check_output(["ip", "-o", "-4", "addr", "show"],
                                      stderr=subprocess.DEVNULL,
                                      universal_newlines=True)
    except (OSError, subprocess.CalledProcessError):
        die("--bind %r: `ip -o -4 addr show` failed, so it cannot be "
            "matched to an interface -- is iproute2 installed? A whole "
            "IPv4 address is taken as it is." % spec)
    for line in out.splitlines():
        if spec in line:
            parts = line.split()
            if len(parts) >= 4:
                return parts[3].split("/")[0], parts[1]
    die("--bind %r matches no interface here (it is matched against "
        "`ip -o -4 addr show`)" % spec)


def check_bind_matches_mesh(mesh, me, bind_ip, spec):
    """--bind pins this agent's sockets to one address; the mesh says
    where its peers will send.  If those disagree, every probe arrives at
    an address nobody is listening on and the run reports 100% loss that
    has nothing to do with the network -- so refuse to start.

    `netmesh start --bind` avoids this by resolving the pattern on every
    host and deploying a mesh retargeted at those addresses; this is the
    safety net for an agent run by hand.
    """
    ip, _ = resolve_addr(mesh.addrs[me])
    if ip is None or ip == bind_ip:
        return
    die("--bind %s is %s here, but the mesh tells peers to reach %s at %s: "
        "every probe would arrive at an address this agent is not "
        "listening on, 100%% loss before the network is involved. Start "
        "through `netmesh start --bind %s` (or run), which gives every host "
        "a mesh of its peers' %s addresses, list those addresses in the "
        "mesh, or drop --bind."
        % (spec, bind_ip, me, ip, spec, spec))


def _set_df(sock):
    """Ask the kernel for don't-fragment + path-MTU discovery.

    These constants are not in the socket module on every Python, and the
    call fails on non-Linux, so the caller treats failure as "PMTU is
    unsupported here" rather than as an error.
    """
    IP_MTU_DISCOVER, IP_PMTUDISC_DO = 10, 2
    sock.setsockopt(socket.IPPROTO_IP, IP_MTU_DISCOVER, IP_PMTUDISC_DO)


def _get_kernel_mtu(sock):
    IP_MTU = 14
    try:
        return sock.getsockopt(socket.IPPROTO_IP, IP_MTU)
    except OSError:
        return None


class Agent(object):
    def __init__(self, mesh, me, outdir, interval, duration, bind=""):
        self.mesh = mesh
        self.me = me
        self.outdir = outdir
        self.interval = interval
        self.duration = duration
        self.bind = bind
        self.size = int(mesh.cfg.get("size", DEFAULT_SIZE))
        self.port = mesh.ports[me]
        self.do_pmtu = str(mesh.cfg.get("pmtu", "1")) not in ("0", "no", "false")
        self.mtu_ceiling = int(mesh.cfg.get("mtu_ceiling", DEFAULT_MTU_CEILING))
        self.pmtu_every = float(mesh.cfg.get("pmtu_every", DEFAULT_PMTU_EVERY))
        self.flows = max(1, min(int(mesh.cfg.get("flows", DEFAULT_FLOWS)),
                                MAX_FLOWS))
        # 0 is off, and off is the default: the sweep is one extra probe
        # per hop per interval, which is small beside the probe stream but
        # is not nothing, and a tool that quietly adds traffic to look
        # harder is the thing 2a's rate split exists to avoid.
        self.hops = max(0, min(int(mesh.cfg.get("hops", 0)), MAX_HOPS))
        self.hop_sock = None
        self.hop_supported = bool(self.hops)
        self.my_idx = mesh.index(me)

        self.peers = {}
        self.ping_peers = {}
        for dst, rate in mesh.peers_of(me):
            addr, port = mesh.endpoint(dst)
            st = PeerState(dst, mesh.index(dst), addr, port, rate,
                           dst in mesh.pingonly)
            if st.ping_only:
                # ping resolves (and reports) names itself.
                self.ping_peers[dst] = st
            else:
                ip, err = resolve_addr(addr)
                if ip is not None:
                    st.addr = ip
                else:
                    st.unresolved = "cannot resolve %s: %s" % (addr, err)
                self.peers[dst] = st
        self.rx = {}
        self.by_idx = {}
        for h in mesh.hosts:
            self.by_idx[mesh.index(h)] = h

        self.sock = None
        self.mtu_sock = None
        # One socket per flow bucket, shared across every peer: the 5-tuple
        # already differs per peer in the destination address, so the
        # source port is the only part this has to vary.  That makes the
        # cost eight sockets per agent rather than eight per pair.
        self.flow_socks = []
        self.flow_by_fd = {}
        self.pmtu_supported = True
        self.ttl_supported = False
        self.ping_procs = {}
        self.cpu_prev = read_self_cpu()
        self.cpu_wall = time.monotonic()
        # Read once: it is a setting, not a measurement, and shelling out
        # to ethtool every interval would be a cost paid per second for a
        # number that does not move.
        self.rx_usecs = read_rx_usecs(default_iface())

    # -- setup ------------------------------------------------------------
    def open_sockets(self):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            self.sock.bind((self.bind, self.port))
        except OSError as exc:
            die("cannot bind %s:%d -- %s" % (self.bind or "0.0.0.0",
                                             self.port, exc))
        self.sock.setblocking(False)
        self.ttl_supported = self._ask_for_ttl(self.sock)

        if self.flows > 1 and self.peers:
            self._open_flow_socks()

        if self.hops and self.peers:
            self._open_hop_sock()

        if self.do_pmtu and self.peers:
            self.mtu_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                _set_df(self.mtu_sock)
                self.mtu_sock.bind((self.bind, 0))
                self.mtu_sock.setblocking(False)
            except OSError:
                self.pmtu_supported = False
                self.mtu_sock.close()
                self.mtu_sock = None
                for st in self.peers.values():
                    st.mtu_state = "unsupported"

    @staticmethod
    def _ask_for_ttl(sock):
        """Turn on the reply-TTL ancillary data, if the platform has it.

        Returns whether it took.  Where it does not, the column is blank
        and the rule that reads it skips -- blank means not measured, as
        everywhere else here.  Both the setsockopt and `recvmsg` itself
        are checked, because a kernel can accept the option while the
        Python build has no `recvmsg` to read the result with.
        """
        if not hasattr(sock, "recvmsg") or not hasattr(socket, "CMSG_SPACE"):
            return False
        try:
            sock.setsockopt(socket.IPPROTO_IP, IP_RECVTTL_OPT, 1)
        except (OSError, socket.error):
            return False
        return True

    def _recv(self, sock):
        """One datagram, with the reply's TTL where the platform gives it.

        Returns (data, src, ttl); ttl is None when it was not measured.
        Every receiving socket goes through here -- the flow buckets are
        the receive path too, and reading the TTL off only `self.sock`
        would record it for one probe in `--flows N` and call that the
        path.
        """
        if not self.ttl_supported:
            data, src = sock.recvfrom(MAX_SIZE)
            return data, src, None
        data, anc, _flags, src = sock.recvmsg(
            MAX_SIZE, socket.CMSG_SPACE(MAX_TTL_CMSG))
        return data, src, _ttl_of(anc)

    def _open_hop_sock(self):
        """One socket for the whole TTL sweep, with the error queue on.

        One rather than one per TTL: the kernel reports the destination
        port of the datagram that provoked each error, so encoding the
        TTL in that port tells the replies apart without holding thirty
        sockets open or serialising the sweep behind a wait.
        """
        sk = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sk.setsockopt(socket.IPPROTO_IP, IP_RECVERR_OPT, 1)
            sk.bind((self.bind, 0))
            sk.setblocking(False)
        except (OSError, socket.error):
            sk.close()
            self.hop_supported = False
            for st in self.peers.values():
                st.hop_note = "no IP_RECVERR"
            return
        self.hop_sock = sk

    def _sweep_hops(self):
        """One probe per hop per peer.  Cheap, and never on the hot path.

        Sent to a port nothing is listening on, which is what makes the
        far end answer Port Unreachable and so identify itself as the end
        of the path.  The agent's own probe port is untouched: these go to
        HOP_PORT_BASE + ttl.
        """
        if not self.hop_sock:
            return
        for st in self.peers.values():
            if st.ping_only or st.unresolved:
                continue
            for ttl in range(1, self.hops + 1):
                hs = st.hop_stats.get(ttl)
                if hs is None:
                    hs = st.hop_stats[ttl] = HopStat(ttl)
                try:
                    self.hop_sock.setsockopt(socket.IPPROTO_IP,
                                             socket.IP_TTL, ttl)
                    self.hop_sock.sendto(b"\0" * 16,
                                         (st.addr, HOP_PORT_BASE + ttl))
                except (OSError, socket.error):
                    continue
                hs.sent += 1
                st.hop_sent[HOP_PORT_BASE + ttl] = self._now_us()

    def _drain_hop_errors(self):
        """Read whatever the routers said, and file it by hop.

        Time Exceeded is a hop along the way; Port Unreachable is the far
        end answering, which is the last hop and the end of the sweep.
        Anything else is left alone rather than counted as a hop that is
        not one.
        """
        if not self.hop_sock:
            return
        while True:
            try:
                _d, anc, _f, offender = self.hop_sock.recvmsg(
                    512, 1024, socket.MSG_ERRQUEUE)
            except (BlockingIOError, socket.error):
                return
            port = offender[1] if offender else 0
            ttl = port - HOP_PORT_BASE
            if ttl < 1 or ttl > self.hops:
                continue
            for _lvl, _typ, data in anc:
                got = _hop_error(data)
                if not got:
                    continue
                etype, ecode, router = got
                if etype not in (ICMP_TIME_EXCEEDED, ICMP_DEST_UNREACH):
                    continue
                for st in self.peers.values():
                    t0 = st.hop_sent.pop(port, None)
                    if t0 is None:
                        continue
                    hs = st.hop_stats.get(ttl)
                    if hs is not None:
                        hs.record(self._now_us() - t0, router)
                    if etype == ICMP_DEST_UNREACH and ecode == 3:
                        # The far end answered: the path is this long.
                        st.hop_last = ttl
                    break

    def _open_flow_socks(self):
        """Bind one ephemeral source port per bucket.

        Ephemeral rather than a fixed range: a fixed range collides with
        whatever else is on the host and, worse, with another agent's own
        ports, and a bind that fails would silently cost a bucket.  The
        port a bucket got is stable for the run and recorded on every row,
        so a finding can still be pointed at a switch counter; it differs
        between runs, which is right, because what is sick is a member of
        the bundle rather than a port number.
        """
        for _ in range(self.flows):
            sk = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                sk.bind((self.bind, 0))
            except OSError:
                sk.close()
                break
            sk.setblocking(False)
            self._ask_for_ttl(sk)
            self.flow_socks.append(sk)
            self.flow_by_fd[sk.fileno()] = len(self.flow_socks) - 1
        if len(self.flow_socks) < 2:
            # One bucket is not a spread.  Fall back to the single-socket
            # path rather than write a flow dimension that cannot compare.
            for sk in self.flow_socks:
                sk.close()
            self.flow_socks = []
            self.flow_by_fd = {}
            self.flows = 1
            return
        self.flows = len(self.flow_socks)
        for st in self.peers.values():
            st.flows = [FlowState(sk.getsockname()[1]) for sk in self.flow_socks]

    # -- packet plumbing --------------------------------------------------
    def _packet(self, kind, peer_idx, seq, t_send, size, flags=0, rlen=None):
        size = max(HDR_SIZE, min(size, MAX_SIZE))
        rlen = size if rlen is None else rlen
        head = HDR.pack(MAGIC, kind, flags, peer_idx, size, rlen, seq, t_send)
        return head + b"\0" * (size - HDR_SIZE)

    def _now_us(self):
        return int(time.monotonic() * 1e6)

    def send_probe(self, st, now):
        if st.unresolved:
            # Re-noted every interval, because reset() clears notes: a
            # peer that is sending nothing must keep saying why, rather
            # than reporting a quiet row of blanks.
            st.note = st.unresolved
            return
        pkt = self._packet(KIND_REQ, self.my_idx, st.seq, self._now_us(),
                           self.size)
        # Round robin over the buckets rather than a bucket's own pacer:
        # the configured rate stays the rate, so turning flow spreading on
        # does not multiply the load the tool puts on the fabric it is
        # measuring.  Each bucket gets its share of the same probes.
        sock, fs = self.sock, None
        if st.flows:
            i = st.next_flow
            st.next_flow = (i + 1) % len(st.flows)
            sock, fs = self.flow_socks[i], st.flows[i]
        try:
            sock.sendto(pkt, (st.addr, st.port))
            st.sent += 1
            if fs is not None:
                fs.sent += 1
        except OSError as exc:
            if exc.errno not in (errno.EAGAIN, errno.ENOBUFS, errno.EWOULDBLOCK):
                st.note = "send: %s" % exc.strerror
        st.seq += 1

    def handle_packet(self, data, src, on_mtu_sock=False, flow=None,
                      ttl=None):
        if len(data) < HDR_SIZE:
            return
        magic, kind, flags, idx, plen, rlen, seq, t_send = HDR.unpack(
            data[:HDR_SIZE])
        if magic != MAGIC:
            return
        if kind == KIND_REQ:
            # Echo it back to wherever it came from, keeping t_send intact.
            #
            # Path-MTU probes are echoed but never counted: they are not part
            # of the paced probe stream, and counting them here while the
            # sender counts them separately makes the receiver look like it
            # got more than was sent -- which surfaces as negative forward
            # loss, a number that cannot be true.
            peer = self.by_idx.get(idx)
            counted = peer is not None and not (flags & FLAG_PMTU)
            if counted:
                st = self.rx.get(peer)
                if st is None:
                    st = self.rx[peer] = RxState(peer)
                st.recv += 1
                if st.seq_min is None or seq < st.seq_min:
                    st.seq_min = seq
                if st.seq_max is None or seq > st.seq_max:
                    st.seq_max = seq
            # Stamp our own index, not the requester's. The reply has
            # to say who it is *from*: echoing idx back only said who
            # it was for, which the receiver already knew.
            reply = self._packet(KIND_REP, self.my_idx, seq, t_send,
                                 rlen, flags)
            try:
                self.sock.sendto(reply, src)
                if counted:
                    self.rx[peer].sent += 1
            except OSError:
                pass
            return

        # A reply to us.
        rtt = self._now_us() - t_send
        if rtt < 0:
            return
        st = self._reply_peer(idx, src)
        if st is None:
            return
        if flags & FLAG_PMTU:
            self._pmtu_reply(st, seq)
            return
        # The bucket is the socket it arrived on, so nothing about the
        # bucket has to be carried on the wire.
        st.record(rtt)
        st.record_ttl(ttl)
        if flow is not None and flow < len(st.flows):
            st.flows[flow].record(rtt)
            st.flows[flow].record_ttl(ttl)
        return

    def _reply_peer(self, idx, src):
        """Whose reply this is, by the index the responder stamped in it.

        Not by its source address.  A peer answers from whichever of its
        addresses the route back to us selects, and that is not always the
        address we probed: a multi-homed box, or a name that resolves to a
        different interface than the return route picks, answers from an
        address the mesh never mentions.  Matching on it discarded every
        reply and reported 100% loss on a link that was carrying every
        packet in both directions -- while the peer's own rx count, which
        is attributed by index, showed them all arriving.  Forward loss
        near zero against total loss of 100% is that bug, not a network.

        The address match stays as the fallback, for a reply from an agent
        of an older build: it echoes our own index rather than its own,
        which never names one of our peers, so nothing is misattributed.
        """
        st = self.peers.get(self.by_idx.get(idx))
        if st is not None:
            return st
        for st in self.peers.values():
            if st.addr == src[0] and st.port == src[1]:
                return st
        return None

    # -- path MTU ---------------------------------------------------------
    def _pmtu_start(self, st, now):
        st.mtu_lo = MIN_MTU_PAYLOAD
        st.mtu_hi = self.mtu_ceiling - IP_HDR_UDP
        st.mtu_best = None
        st.mtu_saw_small = False
        st.mtu_tries = 0
        self._pmtu_step(st, now)

    def _pmtu_step(self, st, now):
        if st.mtu_hi is None or st.mtu_lo > st.mtu_hi:
            self._pmtu_finish(st, now)
            return
        mid = (st.mtu_lo + st.mtu_hi) // 2
        st.mtu_inflight = mid
        st.mtu_tries = 0
        self._pmtu_send(st, mid, now)

    def _pmtu_send(self, st, size, now):
        pkt = self._packet(KIND_REQ, self.my_idx, size, self._now_us(),
                           size, flags=FLAG_PMTU)
        try:
            self.mtu_sock.sendto(pkt, (st.addr, st.port))
            st.mtu_deadline = now + 1.0
        except OSError as exc:
            if exc.errno == errno.EMSGSIZE:
                # The kernel already knows a smaller PMTU: this size is out.
                st.mtu_hi = size - 1
                st.mtu_inflight = None
                self._pmtu_step(st, now)
            else:
                st.mtu_state = "unsupported"
                st.mtu_inflight = None
        return

    def _pmtu_reply(self, st, seq):
        # The peer is already resolved by index; only the size in flight
        # is still in question.  Matching this one on the source address
        # too meant a multi-homed peer's path MTU never converged either,
        # and every size read as a black hole.
        if st.mtu_inflight != seq:
            return
        st.mtu_best = seq
        if seq <= 1500 - IP_HDR_UDP:
            st.mtu_saw_small = True
        st.mtu_lo = seq + 1
        st.mtu_inflight = None
        self._pmtu_step(st, time.monotonic())

    def _pmtu_timeout(self, st, now):
        st.mtu_tries += 1
        if st.mtu_tries < 3:
            self._pmtu_send(st, st.mtu_inflight, now)
            return
        # Three attempts, no echo, and no EMSGSIZE: something is eating
        # this size silently.  That is the black hole worth finding.
        size = st.mtu_inflight
        st.mtu_hi = size - 1
        st.mtu_inflight = None
        if st.mtu_saw_small or st.mtu_best is not None:
            st.mtu_state = "blackhole-pending"
        self._pmtu_step(st, now)

    def _pmtu_finish(self, st, now):
        st.mtu_inflight = None
        st.mtu_next = now + self.pmtu_every if self.pmtu_every > 0 else 1e18
        if st.mtu_best is None:
            st.mtu_state = st.mtu_state or "unsupported"
            return
        kernel = _get_kernel_mtu(self.mtu_sock)
        confirmed = st.mtu_best + IP_HDR_UDP
        if st.mtu_state == "blackhole-pending" and confirmed < self.mtu_ceiling:
            st.mtu_state = "blackhole"
        else:
            st.mtu_state = "confirmed"
        st.mtu_value = confirmed
        if kernel and kernel < confirmed:
            st.mtu_state = "cached"

    # -- ping-only endpoints ----------------------------------------------
    def _ping_start(self, st, seconds):
        count = max(1, int(st.rate * seconds))
        interval = 1.0 / st.rate if st.rate > 0 else 1.0
        cmd = ["ping", "-n", "-q", "-c", str(count), "-W", "1"]
        if interval < 1.0:
            cmd += ["-i", "%g" % interval]
        cmd.append(st.addr)
        try:
            self.ping_procs[st.name] = subprocess.Popen(
                cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                stdin=subprocess.DEVNULL, universal_newlines=True,
                encoding="utf-8-sig", errors="replace")
            st.sent = count
        except OSError:
            st.note = "no-ping-binary"
            self.ping_procs.pop(st.name, None)

    def _ping_collect(self, st):
        p = self.ping_procs.pop(st.name, None)
        if p is None:
            if not st.note:
                st.note = "no-ping-binary"
            return
        try:
            out = p.communicate(timeout=5)[0] or ""
        except subprocess.TimeoutExpired:
            p.kill()
            out = p.communicate()[0] or ""
        m = re.search(r"(\d+) packets transmitted,\s*(\d+)\s*(?:packets\s*)?received",
                      out)
        if m:
            st.sent = int(m.group(1))
            st.recv = int(m.group(2))
        m = re.search(r"=\s*([\d.]+)/([\d.]+)/([\d.]+)(?:/([\d.]+))?\s*ms", out)
        if m:
            st.rtt_min = float(m.group(1)) * 1000.0
            avg = float(m.group(2)) * 1000.0
            st.rtt_max = float(m.group(3)) * 1000.0
            st.rtt_sum = avg * max(1, st.recv)
            if m.group(4):
                st.jitter = float(m.group(4)) * 1000.0
        elif not st.note:
            st.note = "ping-no-summary"

    # -- reporting --------------------------------------------------------
    def _cpu_pct(self):
        now_cpu, now_wall = read_self_cpu(), time.monotonic()
        out = ""
        if now_cpu is not None and self.cpu_prev is not None:
            dt = now_wall - self.cpu_wall
            if dt > 0:
                out = "%.1f" % ((now_cpu - self.cpu_prev) / dt * 100.0)
        self.cpu_prev, self.cpu_wall = now_cpu, now_wall
        return out

    def _tx_row(self, ts, st, probe, fs=None):
        """One tx row: the peer's own totals, or one bucket's share of them.

        A bucket row is a breakdown of the row above it and not an
        addition to it, so the two must never be summed together --
        `build_pairs` keys on the blank flow column to keep them apart.
        """
        src = st if fs is None else fs
        avg = (src.rtt_sum / src.recv) if src.recv else None
        row = {
            "ts": ts, "host": self.me, "dir": "tx", "peer": st.name,
            "probe": probe, "size": self.size if probe == "udp" else "",
            "target_pps": "%g" % (st.rate if fs is None
                                  else st.rate / len(st.flows)),
            "sent": src.sent, "recv": src.recv,
            "loss_pct": ("%.3f" % pct(src.sent - src.recv, src.sent)) if src.sent else "",
            "rtt_min_us": "" if src.rtt_min is None else "%.0f" % src.rtt_min,
            "rtt_avg_us": "" if avg is None else "%.0f" % avg,
            "rtt_max_us": "" if src.rtt_max is None else "%.0f" % src.rtt_max,
            "jitter_us": "%.0f" % src.jitter if src.recv else "",
            "reply_ttl": "" if src.ttl_last is None else src.ttl_last,
            "ttl_hops": src.ttl_hops if src.ttl_last is not None else "",
            "note": src.note,
        }
        if probe == "udp":
            row["rtt_p50_us"] = _fmt_opt(rtt_percentile(src.hist, 0.50))
            row["rtt_p99_us"] = _fmt_opt(rtt_percentile(src.hist, 0.99))
        else:
            # ping gives min/avg/max/mdev only; claiming percentiles from
            # that would be inventing data.
            row["rtt_p50_us"] = ""
            row["rtt_p99_us"] = ""
        if fs is not None:
            # The path MTU is a property of the pair, not of one bucket;
            # repeating it on every bucket row would read as eight
            # separate discoveries of the same number.
            row["flow"] = fs.port
            return row
        if probe == "udp" and st.seq > st.seq_mark:
            row["seq_min"] = st.seq_mark
            row["seq_max"] = st.seq - 1
        if getattr(st, "mtu_value", None) and st.mtu_state:
            row["path_mtu"] = st.mtu_value
            row["mtu_state"] = st.mtu_state
        elif st.mtu_state in ("unsupported",):
            row["mtu_state"] = st.mtu_state
        return row

    def write_interval(self, writer, ts):
        cpu = self._cpu_pct()
        for st in sorted(self.peers.values(), key=lambda s: s.name):
            writer.writerow(self._tx_row(ts, st, "udp"))
            for fs in st.flows:
                writer.writerow(self._tx_row(ts, st, "udp", fs))
        for st in sorted(self.ping_peers.values(), key=lambda s: s.name):
            writer.writerow(self._tx_row(ts, st, "ping"))
        for st in sorted(self.peers.values(), key=lambda s: s.name):
            for ttl in sorted(st.hop_stats):
                hs = st.hop_stats[ttl]
                if not hs.sent:
                    continue
                avg = (hs.rtt_sum / hs.recv) if hs.recv else None
                writer.writerow({
                    "ts": ts, "host": self.me, "dir": "hop", "peer": st.name,
                    "probe": "udp", "sent": hs.sent, "recv": hs.recv,
                    "hop_ttl": ttl, "hop_addr": hs.addr,
                    "rtt_min_us": "" if hs.rtt_min is None else "%.0f" % hs.rtt_min,
                    "rtt_avg_us": "" if avg is None else "%.0f" % avg,
                    "rtt_max_us": "" if hs.rtt_max is None else "%.0f" % hs.rtt_max,
                    "rtt_p50_us": _fmt_opt(rtt_percentile(hs.hist, 0.50)),
                    "note": st.hop_note,
                })
        for name in sorted(self.rx):
            st = self.rx[name]
            writer.writerow({
                "ts": ts, "host": self.me, "dir": "rx", "peer": name,
                "probe": "udp", "sent": st.sent, "recv": st.recv,
                "seq_min": "" if st.seq_min is None else st.seq_min,
                "seq_max": "" if st.seq_max is None else st.seq_max,
            })
        writer.writerow({
            "ts": ts, "host": self.me, "dir": "host", "peer": "*",
            "probe": "udp", "agent_cpu_pct": cpu,
            "rx_usecs": self.rx_usecs if self.rx_usecs is not None else "",
        })

    # -- the loop ---------------------------------------------------------
    def run(self):
        # `stop` sends SIGTERM, and the documented promise is that the
        # reports survive it.  Dying where we stand would throw away
        # everything measured since the last interval, so the signal just
        # sets a flag and the loop exits through its normal final write.
        self.stopping = False

        def _stop(_signum, _frame):
            self.stopping = True

        for sig in (signal.SIGTERM, signal.SIGINT):
            try:
                signal.signal(sig, _stop)
            except (ValueError, OSError):
                pass

        self.open_sockets()
        os.makedirs(self.outdir, exist_ok=True)
        report_path = os.path.join(self.outdir, REPORT_NAME)
        new = not os.path.exists(report_path)
        started = time.monotonic()
        end = started + self.duration if self.duration else None
        # One line in the log, which is what `status` shows beside the pid:
        # without it a healthy agent's log was empty, and `status` said only
        # that some process was alive.
        npeers = len(self.peers) + len(self.ping_peers)
        log("[%s] %s: probing %s%s, a report every %gs, %s"
            % (PROG, self.me, plural(npeers, "peer"),
               " (%d ping-only)" % len(self.ping_peers)
               if self.ping_peers else "",
               self.interval,
               "for %gs" % self.duration if self.duration
               else "until stopped"))

        with _WriteGuard(report_path, appending=True), \
                io.open(report_path, "a", newline="", encoding="utf-8") as fh:
            # lineterminator is explicit: csv defaults to CRLF, which would
            # put a stray \r on every field the shell tools read last.
            writer = csv.DictWriter(fh, fieldnames=REPORT_FIELDS,
                                    extrasaction="ignore", restval="",
                                    lineterminator="\n")
            if new:
                writer.writeheader()
                fh.flush()

            now = time.monotonic()
            for st in self.peers.values():
                st.next_send = now
                if self.do_pmtu and self.pmtu_supported:
                    self._pmtu_start(st, now)
            for st in self.ping_peers.values():
                self._ping_start(st, self.interval)

            next_report = now + self.interval
            self._sweep_hops()
            socks = ([self.sock] + list(self.flow_socks)
                     + ([self.mtu_sock] if self.mtu_sock else []))
            # The hop socket carries its answers on the error queue, and
            # select reports those as *readable* -- not, as it looks like
            # it should be, as an exceptional condition.  Measured: with
            # the socket only in the exceptional set it never woke, and
            # every hop timed at the probe pacing interval instead of the
            # path, reporting the loop's own poll delay as the network.
            wait_socks = socks + ([self.hop_sock] if self.hop_sock else [])

            while not self.stopping:
                now = time.monotonic()
                if end is not None and now >= end:
                    break

                # Next thing that wants attention.
                wake = next_report
                for st in self.peers.values():
                    if st.rate > 0:
                        wake = min(wake, st.next_send)
                    if st.mtu_inflight is not None:
                        wake = min(wake, st.mtu_deadline)
                    elif self.do_pmtu and self.pmtu_supported and st.mtu_next:
                        wake = min(wake, st.mtu_next)
                timeout = max(0.0, min(wake - now, 1.0))

                try:
                    ready = select.select(wait_socks, [], [], timeout)[0]
                except (OSError, select.error):
                    ready = []
                for s in ready:
                    if s is self.hop_sock:
                        self._drain_hop_errors()
                        continue
                    on_mtu = (s is self.mtu_sock)
                    flow = self.flow_by_fd.get(s.fileno())
                    while True:
                        try:
                            data, src, ttl = self._recv(s)
                        except (BlockingIOError, socket.error):
                            break
                        self.handle_packet(data, src, on_mtu, flow, ttl)

                now = time.monotonic()
                for st in self.peers.values():
                    if st.rate <= 0:
                        continue
                    step = 1.0 / st.rate
                    # Catch up at most a few probes, so a stalled loop does
                    # not fire a burst that the numbers would then blame on
                    # the network.
                    missed = 0
                    while st.next_send <= now and missed < 4:
                        self.send_probe(st, now)
                        st.next_send += step
                        missed += 1
                    if st.next_send <= now:
                        st.next_send = now + step

                    if self.do_pmtu and self.pmtu_supported \
                            and not st.unresolved:
                        if st.mtu_inflight is not None and now >= st.mtu_deadline:
                            self._pmtu_timeout(st, now)
                        elif st.mtu_inflight is None and st.mtu_next and \
                                now >= st.mtu_next and st.mtu_state:
                            self._pmtu_start(st, now)

                # The sweep's replies are ICMP errors on the sending
                # socket, so they are read every pass rather than waited
                # for -- the loop never blocks on a router that will not
                # answer, which is most of them.
                self._drain_hop_errors()

                if now >= next_report:
                    for st in self.ping_peers.values():
                        self._ping_collect(st)
                    self._drain_hop_errors()
                    self.write_interval(writer, int(time.time()))
                    fh.flush()
                    for st in self.peers.values():
                        st.reset()
                        for hs in st.hop_stats.values():
                            hs.reset()
                        st.hop_sent.clear()
                    self._sweep_hops()
                    for st in self.rx.values():
                        st.reset()
                    for st in self.ping_peers.values():
                        st.reset()
                        self._ping_start(st, self.interval)
                    next_report += self.interval
                    if next_report <= now:
                        next_report = now + self.interval

            # Drain briefly before the final report.  Probes sent in the last
            # few milliseconds have replies still in flight, and counting
            # them as lost would put 2% loss on a loopback run -- an
            # artefact of stopping, reported as if it were the network.
            drain_until = time.monotonic() + 0.3
            while time.monotonic() < drain_until:
                try:
                    ready = select.select(wait_socks, [], [], 0.05)[0]
                except (OSError, select.error):
                    break
                for s in ready:
                    if s is self.hop_sock:
                        self._drain_hop_errors()
                        continue
                    flow = self.flow_by_fd.get(s.fileno())
                    while True:
                        try:
                            data, src, ttl = self._recv(s)
                        except (BlockingIOError, socket.error):
                            break
                        self.handle_packet(data, src, s is self.mtu_sock,
                                           flow, ttl)

            # Final partial interval: report it rather than lose it.
            for st in self.ping_peers.values():
                self._ping_collect(st)
            self.write_interval(writer, int(time.time()))
            fh.flush()
        log("[%s] %s: stopped after %gs" % (PROG, self.me,
                                           round(time.monotonic() - started)))
        return 0


def _fmt_opt(v):
    return "" if v is None else "%.0f" % v


# ---------------------------------------------------------------------------
# The fleet
# ---------------------------------------------------------------------------

class Fleet(object):
    def __init__(self, mesh, args):
        self.mesh = mesh
        self.user = args.user
        self.jobs = max(1, args.jobs)
        self.dir = args.remote_dir
        self.python = args.python
        self.ssh = (args.ssh or "ssh").split()
        self.scp = (args.scp or "scp").split()
        self.dry_run = getattr(args, "dry_run", False)
        self.include_self = getattr(args, "include_self", False)
        self.local_procs = {}
        # Written into SENTINEL by the deploy that makes a host's directory.
        # It names that deployment; `clean`, a later run, cannot know it,
        # so it asks only that the mark is there and is netmesh's.
        self.run_id = secrets.token_hex(6)
        # The hosts a deploy in this same process reached, once it has run
        # (see ours); None before, and in a verb run on its own.
        self.deployed = None

    def agent_hosts(self):
        """Hosts that actually run an agent -- ping-only endpoints do not."""
        return [h for h in self.mesh.hosts if h not in self.mesh.pingonly]

    def ours(self):
        """The agent hosts the verbs act on.  After a deploy in this same
        process -- `check` and `run` -- only those it deployed to: a host it
        refused, a directory netmesh did not make, holds nothing of this
        run's to collect, stop or remove, and a report found there is an
        older run's."""
        hosts = self.agent_hosts()
        if self.deployed is None:
            return hosts
        return [h for h in hosts if h in self.deployed]

    def is_local_host(self, host):
        return self.include_self and is_local(self.mesh.addrs[host])

    def target(self, host):
        addr = self.mesh.addrs[host]
        return "%s@%s" % (self.user, addr) if self.user else addr

    def dir_for(self, host):
        """Working directory for one host.

        Remote hosts each get their own machine, so one directory is
        enough.  Local hosts under --include-self might be several names
        for this same machine, and they would then share a report file and
        a pid file -- so give each its own subdirectory.
        """
        if self.is_local_host(host):
            return os.path.join(self.dir, host)
        return self.dir

    def rpath(self, host, name):
        return "%s/%s" % (self.dir_for(host), name)

    def sh(self, host, script, timeout=120):
        if self.is_local_host(host):
            return self._run(["sh", "-c", script], timeout)
        cmd = self.ssh + SSH_OPTS + [self.target(host), script]
        return self._run(cmd, timeout)

    def push(self, host, local_paths, remote_name=None, timeout=300):
        if self.is_local_host(host):
            if self.dry_run:
                return 0, "DRY-RUN copy %s" % " ".join(local_paths)
            try:
                d = self.dir_for(host)
                os.makedirs(d, exist_ok=True)
                for p in local_paths:
                    dest = os.path.join(d, remote_name or os.path.basename(p))
                    if os.path.abspath(p) != os.path.abspath(dest):
                        shutil.copy(p, dest)
                return 0, ""
            except OSError as exc:
                return 1, str(exc)
        dest = "%s:%s" % (self.target(host), self.rpath(host, remote_name or ""))
        cmd = self.scp + SSH_OPTS + ["-q"] + list(local_paths) + [dest]
        return self._run(cmd, timeout)

    def pull(self, host, remote_name, local_path, timeout=300):
        if self.is_local_host(host):
            if self.dry_run:
                return 0, "DRY-RUN fetch %s" % remote_name
            src = os.path.join(self.dir_for(host), remote_name)
            if not os.path.exists(src):
                return 1, "%s: not found" % src
            try:
                shutil.copy(src, local_path)
                return 0, ""
            except OSError as exc:
                return 1, str(exc)
        src = "%s:%s" % (self.target(host), self.rpath(host, remote_name))
        cmd = self.scp + SSH_OPTS + ["-q", src, local_path]
        return self._run(cmd, timeout)

    def _run(self, cmd, timeout):
        if self.dry_run:
            return 0, "DRY-RUN %s" % " ".join(shlex.quote(c) for c in cmd)
        try:
            p = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT,
                                 stdin=subprocess.DEVNULL,
                                 universal_newlines=True,
                                 encoding="utf-8-sig", errors="replace")
            out, _ = p.communicate(timeout=timeout)
            return p.returncode, (out or "").strip()
        except subprocess.TimeoutExpired:
            p.kill()
            p.communicate()
            return 124, "timed out after %ss" % timeout
        except OSError as exc:
            return 127, str(exc)

    def each(self, fn, label=None, quiet=False, hosts=None):
        """Run fn(host) on every agent host, at most --jobs at a time.

        Output is printed host-prefixed in mesh order rather than
        completion order, so two runs of the same command diff cleanly.
        """
        hosts = hosts if hosts is not None else self.ours()
        if not hosts:
            return 0
        if label:
            log("[%s] %s on %d hosts" % (PROG, label, len(hosts)))
        with ThreadPoolExecutor(max_workers=self.jobs) as pool:
            results = list(pool.map(fn, hosts))
        width = max(len(h) for h in hosts)
        failed = []
        for host, (rc, text) in zip(hosts, results):
            if rc != 0:
                failed.append(host)
            # A dry run's output is the commands, which is the one thing it
            # is for: quiet, which hides a verb's routine "deployed" and
            # "12 rows", must not hide them.
            if quiet and rc == 0 and not self.dry_run:
                continue
            for line in (text or "").splitlines() or [""]:
                log("  %-*s  %s" % (width, host, line))
        if failed:
            log("[%s] FAILED on %d/%d hosts: %s"
                % (PROG, len(failed), len(hosts), " ".join(failed)))
        return len(failed)


def _agent_source():
    """This file, resolved through any symlink -- it is what gets copied to
    the hosts, so the fleet always runs exactly this version."""
    return os.path.realpath(os.path.abspath(__file__))


# The pgrep pattern is bracketed so the very shell running it is not itself
# a match: that shell's command line contains the literal "[n]etmesh.py
# agent", which the regex "netmesh.py agent" does not match.
PGREP = "pgrep -f '[n]etmesh[.]py agent'"
PKILL = "pkill -%s -f '[n]etmesh[.]py agent'"


def claim_script(rdir, run_id):
    """The shell that gives a deploy its directory on a host, or refuses.

    A directory that is not there is made, and SENTINEL is written into it
    with `run_id` the moment it exists.  One that is there is used again
    only if it holds SENTINEL -- a real directory, not a symlink, with the
    mark a plain file: an earlier deploy of netmesh's.  Anything else --
    ~/bin, /var/tmp, a directory an older netmesh left without a mark -- is
    refused before a file is copied, because netmesh did not make it, so
    `clean` could not remove it either."""
    return """
d=%(d)s
s="$d"/%(s)s
if [ ! -e "$d" ] && [ ! -L "$d" ]; then
    { mkdir -p -- "$(dirname "$d")" && mkdir -- "$d" &&
      printf '%%s\\n' %(rid)s > "$s"; } ||
        { echo %(nomake)s >&2; exit 1; }
    echo made
elif [ -d "$d" ] && [ ! -L "$d" ] && [ -f "$s" ] && [ ! -L "$s" ]; then
    echo reused
else
    echo %(refuse)s >&2
    exit 1
fi
""" % {"d": shlex.quote(rdir), "s": shlex.quote(SENTINEL),
       "rid": shlex.quote(run_id),
       "nomake": shlex.quote("netmesh: could not make %s" % rdir),
       "refuse": shlex.quote(
           "netmesh: refusing to deploy into %s: it is there already and "
           "holds no %s, so netmesh did not make it (or an older netmesh, "
           "from before it marked its directories, did: look in it, and "
           "remove it by hand if so). Pick another --remote-dir, or clear "
           "that one." % (rdir, SENTINEL))}


def guarded_rm(rdir):
    """The shell that removes a netmesh directory on a host, and nothing else.

    It deletes only when every check holds, on the host itself: the path is
    not empty, `/`, `.` or `..` and has no `..` in it, it is a directory and
    not a symlink, and it holds SENTINEL, a plain file, holding a netmesh
    deployment id -- which only a deploy that made the directory writes.
    A directory that is not there is nothing to remove.  Anything else is
    refused with a `netmesh: refusing to remove` line on stderr and exit 3.
    This is the one `rm -rf` netmesh sends to a host (the pattern of
    quarterdeck's fleet.guarded_rm).  The deploy's id is not
    matched: `clean` is usually a later run than the one that deployed,
    and the directory, named by --remote-dir, is the deployment."""
    d = shlex.quote(rdir)
    s = shlex.quote("%s/%s" % (rdir, SENTINEL))

    def refuse(why):
        return "{ echo %s >&2; exit 3; }" % shlex.quote(
            "netmesh: refusing to remove %s: %s" % (rdir, why))

    return (
        "( d=%s; "
        "case \"$d\" in ''|/|.|..|./|../) %s ;; esac; "
        "case \"/$d/\" in */../*) %s ;; esac; "
        "if [ ! -e \"$d\" ] && [ ! -L \"$d\" ]; then exit 0; fi; "
        "[ ! -L \"$d\" ] || %s; "
        "[ -d \"$d\" ] || %s; "
        "[ -f %s ] && [ ! -L %s ] || %s; "
        "id=$(cat %s); "
        "case \"$id\" in ''|*[!0-9a-f]*) %s ;; esac; "
        "[ ${#id} -eq 12 ] || %s; "
        "rm -rf -- \"$d\" )") % (
            d, refuse("it is not a directory netmesh would make"),
            refuse("the path has a .. in it"),
            refuse("it is a symlink"),
            refuse("it is not a directory"),
            s, s, refuse("it holds no %s, so netmesh did not make it"
                         % SENTINEL),
            s, refuse("its %s is not netmesh's" % SENTINEL),
            refuse("its %s is not netmesh's" % SENTINEL))


def _kill_block(rdir, by_name=True):
    """Shell that stops the agent and leaves $status set.  Falls through in
    every case -- `clean` appends the removal to it, so it must never exit
    early.

    The pid file is the handle: this mesh's agent is told to stop, waited
    for, and only it -- and what it started -- killed if it will not go, so
    a host running two meshes out of different --remote-dirs keeps the
    other one probing.  The match on the name, which finds every netmesh
    agent on the box, is used only when the pid file is lost or names a
    process that has gone -- and then only for the agents running out of
    this directory (an agent is started in its own, so /proc/PID/cwd says
    whose it is): the others are another mesh's, and a mesh whose agent
    ended by itself used to take theirs with it.  Only a host with no
    /proc still stops every agent the name finds.  The name is not used at
    all with `by_name` false, for a host where this run is known to have
    started no agent: there is no pid file of its own to have lost."""
    return """
d=%(d)s
status=not-deployed
if [ -d "$d" ]; then
    status=not-running
    pid=""
    how=""
    [ -f "$d/%(pid)s" ] && pid=$(cat "$d/%(pid)s" 2>/dev/null)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null
        status=stopped
        how=pid
    elif [ -d /proc/self ]; then
        here=$(cd -P "$d" 2>/dev/null && pwd -P)
        mine=""
        for p in $(%(pgrep)s 2>/dev/null); do
            if [ -n "$here" ] &&
               [ "$(cd -P "/proc/$p/cwd" 2>/dev/null && pwd -P)" = "$here" ]; then
                mine="$mine $p"
            fi
        done
        if [ -n "$mine" ]; then
            kill -TERM $mine 2>/dev/null
            status=stopped
            how=mine
        fi
    elif %(pgrep)s >/dev/null 2>&1; then
        %(term)s 2>/dev/null
        status=stopped
        how=any
    fi
    if [ "$how" = pid ]; then
        i=0
        while [ $i -lt 20 ]; do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.5
            i=$((i+1))
        done
        if kill -0 "$pid" 2>/dev/null; then
            pkill -KILL -P "$pid" >/dev/null 2>&1
            kill -KILL "$pid" >/dev/null 2>&1
        fi
    elif [ "$how" = mine ]; then
        i=0
        while [ $i -lt 20 ]; do
            left=""
            for p in $mine; do
                if kill -0 "$p" 2>/dev/null; then left="$left $p"; fi
            done
            [ -n "$left" ] || break
            sleep 0.5
            i=$((i+1))
        done
        for p in $mine; do
            if kill -0 "$p" 2>/dev/null; then
                pkill -KILL -P "$p" >/dev/null 2>&1
                kill -KILL "$p" >/dev/null 2>&1
            fi
        done
    elif [ "$how" = any ]; then
        i=0
        while [ $i -lt 20 ]; do
            %(pgrep)s >/dev/null 2>&1 || break
            sleep 0.5
            i=$((i+1))
        done
        %(kill)s >/dev/null 2>&1
    fi
    rm -f "$d/%(pid)s"
fi
""" % {"d": shlex.quote(rdir), "pid": PID_NAME,
       "pgrep": PGREP if by_name else "false",
       "term": PKILL % "TERM", "kill": PKILL % "KILL"}


def _by_name(fleet, host):
    """Whether stopping `host` may fall back on the agent's name.  Not on
    a host that `check` or `run`, stopped while deploying or starting, had
    not yet asked to start an agent (see _start)."""
    return host not in (getattr(fleet, "not_started", None) or ())


# ---------------------------------------------------------------------------
# Verbs: gen
# ---------------------------------------------------------------------------

def cmd_gen(args):
    tokens = list(args.hosts or [])
    if args.servers:
        tokens += read_servers(args.servers)
    if not tokens and os.path.isfile(DEFAULT_SERVERS):
        tokens += read_servers(DEFAULT_SERVERS)
    if not tokens:
        die("no hosts given (use: %s gen HOST HOST... or --servers FILE)" % PROG)
    tokens = expand_tokens(tokens)
    cfg = {"size": args.size, "port": args.port, "pps": "%g" % args.pps,
           "pmtu": "0" if args.no_pmtu else "1",
           "mtu_ceiling": args.mtu_ceiling,
           "pmtu_every": "%g" % args.pmtu_every,
           "flows": args.flows, "hops": getattr(args, "hops", 0)}
    hosts, addrs, ports, pingonly, rate = build_mesh(tokens, args.pps, cfg)
    # write_mesh replaces the file itself, keeping mode, owner and symlink.
    with _WriteGuard(args.mesh):
        write_mesh(args.mesh, hosts, addrs, ports, pingonly, rate, cfg)
    npairs = sum(len(v) for v in rate.values())
    log("[%s] wrote %s: %d hosts, %d ordered pairs, %g probes/s each"
        % (PROG, args.mesh, len(hosts), npairs, args.pps))
    if pingonly:
        log("[%s] ping-only endpoints (no agent): %s"
            % (PROG, " ".join(sorted(pingonly))))
    return 0


# ---------------------------------------------------------------------------
# Verbs: start / status / stop / clean / collect / logs
# ---------------------------------------------------------------------------

def _agent_flags(args, mesh):
    flags = ["--interval", "%g" % args.interval]
    if getattr(args, "duration", None):
        flags += ["--duration", "%g" % args.duration]
    if getattr(args, "bind", None):
        flags += ["--bind", args.bind]
    return flags


def _probe_bind_ips(fleet, spec):
    """Resolve --bind SPEC on every agent host, against that host's own
    `ip -o -4 addr show`.  Returns name -> IPv4.  Dies naming every host
    with no match, before a mesh of agents that cannot hear each other is
    started."""
    hosts = fleet.agent_hosts()
    with ThreadPoolExecutor(max_workers=fleet.jobs) as pool:
        results = list(pool.map(
            lambda h: fleet.sh(h, BIND_SCRIPT % shlex.quote(spec), timeout=30),
            hosts))
    ips, missing = {}, []
    for host, (rc, out) in zip(hosts, results):
        ip = out.strip().splitlines()[-1].strip() if out.strip() else ""
        if rc != 0 or not _is_ipv4(ip):
            missing.append(host)
        else:
            ips[host] = ip
    if missing:
        die("--bind %r matches no interface on %d host(s): %s -- it is "
            "matched against `ip -o -4 addr show` on each host"
            % (spec, len(missing), " ".join(missing[:10])))
    return ips


def _stage_mesh(fleet, args, mesh):
    """The mesh as it lands on the hosts.  With --bind naming an
    interface or part of an address, every agent host's address in it is
    replaced by the one --bind finds on that host, so each agent probes its
    peers on the network it is bound to -- binding alone picks a source
    address, not the route to a peer's other address.  The mesh on disk
    keeps the addresses ssh reaches the hosts at; ping-only endpoints run
    no agent, so they keep theirs.  Returns (path, tmpdir)."""
    spec = getattr(args, "bind", "")
    if not spec or _is_ipv4(spec) or fleet.dry_run:
        return args.mesh, None
    ips = _probe_bind_ips(fleet, spec)
    addrs = dict(mesh.addrs)
    addrs.update(ips)
    tmpdir = tempfile.mkdtemp(prefix="netmesh-")
    path = os.path.join(tmpdir, MESH_NAME)
    write_mesh(path, mesh.hosts, addrs, mesh.ports, mesh.pingonly,
               mesh.rate, mesh.cfg)
    changed = sum(1 for h in ips if mesh.addrs[h] != ips[h])
    log("[%s] --bind %r: each host's mesh names its peers' matching "
        "addresses (%d of %d changed)" % (PROG, spec, changed, len(ips)))
    return path, tmpdir


def cmd_start(args, mesh=None, fleet=None):
    mesh = mesh or load_mesh(args.mesh)
    fleet = fleet or Fleet(mesh, args)
    src = _agent_source()
    flags = " ".join(shlex.quote(f) for f in _agent_flags(args, mesh))
    staged, tmpdir = _stage_mesh(fleet, args, mesh)
    try:
        return _start(args, fleet, src, flags, staged)
    finally:
        if tmpdir:
            shutil.rmtree(tmpdir, ignore_errors=True)


# Written beside SENTINEL in a local host's directory (--include-self) by
# the deploy that found --remote-dir itself missing and so made it: the
# per-host directories sit one level below it there, and `clean` may take
# the empty parent away only when netmesh made that as well.
PARENT_MARK = ".netmesh-made-parent"


def _made_parent(fleet):
    """Whether a deploy of netmesh's made --remote-dir itself, the parent
    of the local hosts' directories.  Asked before `clean` removes them,
    and the answer with them."""
    if fleet.dry_run or not fleet.include_self:
        return False
    for host in fleet.agent_hosts():
        if fleet.is_local_host(host) and os.path.isfile(
                os.path.join(fleet.dir_for(host), PARENT_MARK)):
            return True
    return False


def _start(args, fleet, src, flags, staged):
    deployed = set()
    # The hosts whose directory is this deploy's to use, whether or not the
    # copies after it worked: what an interrupt part way has to tidy.
    claimed = set()

    def deploy(host):
        said = []
        makes_parent = (fleet.is_local_host(host) and not fleet.dry_run
                        and not os.path.lexists(fleet.dir))
        rc, out = fleet.sh(host, claim_script(fleet.dir_for(host),
                                              fleet.run_id))
        if rc != 0:
            return rc, out or "could not make %s" % fleet.dir_for(host)
        claimed.add(host)
        if makes_parent:
            try:
                with open(os.path.join(fleet.dir_for(host), PARENT_MARK),
                          "w"):
                    pass
            except (IOError, OSError):
                pass    # the parent is then left, as one netmesh never made
        said.append(out)
        rc, out = fleet.push(host, [src], os.path.basename(src))
        if rc != 0:
            return rc, "copy agent failed: %s" % out
        said.append(out)
        rc, out = fleet.push(host, [staged], MESH_NAME)
        if rc != 0:
            return rc, "copy mesh failed: %s" % out
        said.append(out)
        deployed.add(host)
        # A dry run's "output" is the three commands it did not run.
        return 0, "\n".join(said) if fleet.dry_run else "deployed"

    try:
        failed = fleet.each(deploy, label="deploy", quiet=True,
                            hosts=fleet.agent_hosts())
    except KeyboardInterrupt:
        # each() has waited for the hosts it was in the middle of, so this
        # is every directory the deploy made or took over before it was
        # stopped: check and run tidy exactly those.  No agent has been
        # started on any of them.
        fleet.deployed = set(claimed)
        fleet.not_started = set(claimed)
        raise
    fleet.deployed = set(deployed)
    if failed and not args.keep_going:
        die("deploy failed on %d hosts; nothing started" % failed, 1)

    asked = set()

    def start(host):
        # Refuse to stack a second agent: two of them on one box would
        # interleave rows in the same report and the numbers would be junk.
        asked.add(host)
        d = fleet.dir_for(host)
        script = """
d=%(d)s
if [ -f "$d/%(pid)s" ] && kill -0 "$(cat "$d/%(pid)s" 2>/dev/null)" 2>/dev/null; then
    echo already-running; exit 3
fi
[ -f "$d"/%(mark)s ] || { echo "$d is not a netmesh directory"; exit 1; }
cd "$d" || exit 1
rm -f %(rep)s
nohup %(py)s %(agent)s agent --mesh %(mesh)s --host %(host)s --dir . %(flags)s \
    >> %(logf)s 2>&1 &
echo $! > %(pid)s
sleep 0.3
kill -0 "$(cat %(pid)s)" 2>/dev/null || { echo failed-to-start; tail -3 %(logf)s; exit 1; }
echo started
""" % {"d": shlex.quote(d), "pid": PID_NAME, "rep": REPORT_NAME,
            "mark": shlex.quote(SENTINEL),
            "py": shlex.quote(fleet.python),
            # The script has already cd'd into $d, so the agent and the mesh
            # are named relative to it.  Joining $d back on would work for an
            # absolute --remote-dir and double the path for a relative one.
            "agent": shlex.quote(os.path.basename(src)),
            "mesh": MESH_NAME, "host": shlex.quote(host), "flags": flags,
            "logf": LOG_NAME}
        return fleet.sh(host, script)

    # Only where the deploy worked: with --keep-going a host it refused --
    # a directory netmesh did not make -- must not have an agent started,
    # or a report cleared, in that directory all the same.
    ready = fleet.ours()
    try:
        failed = fleet.each(start, label="start", quiet=True, hosts=ready)
    except KeyboardInterrupt:
        # The hosts the start never got to hold no agent of this run's.
        fleet.not_started = set(ready) - asked
        raise
    if fleet.dry_run:
        # Nothing ran, so nothing is running: "2/2 agents running" after a
        # dry run told the reader the opposite of what had happened.
        log("[%s] dry run: no agent was started" % PROG)
        return 0
    running = len(ready) - failed
    log("[%s] %d/%d agents running" % (PROG, running, len(fleet.agent_hosts())))
    return 1 if failed or len(ready) < len(fleet.agent_hosts()) else 0


def cmd_status(args, mesh=None, fleet=None):
    mesh = mesh or load_mesh(args.mesh)
    fleet = fleet or Fleet(mesh, args)

    def status(host):
        script = """
d=%(d)s
if [ ! -d "$d" ]; then echo NOT-DEPLOYED; exit 0; fi
pid=""
[ -f "$d/%(pid)s" ] && pid=$(cat "$d/%(pid)s" 2>/dev/null)
if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    printf 'RUNNING pid=%%s ' "$pid"
    tail -1 "$d/%(logf)s" 2>/dev/null || echo
else
    echo NOT-RUNNING
fi
""" % {"d": shlex.quote(fleet.dir_for(host)), "pid": PID_NAME,
            "logf": LOG_NAME}
        return fleet.sh(host, script)

    # each() already said "FAILED on N/M hosts"; saying it and then
    # exiting 0 tells a script the opposite of what it printed.
    return 1 if fleet.each(status) else 0


def cmd_stop(args, mesh=None, fleet=None):
    mesh = mesh or load_mesh(args.mesh)
    fleet = fleet or Fleet(mesh, args)

    def stop(host):
        return fleet.sh(host, _kill_block(fleet.dir_for(host),
                                          _by_name(fleet, host))
                        + '\necho "$status"\n')

    # A stop that could not reach a host leaves an agent running there,
    # and a stale agent goes on sending traffic into the next run's
    # measurements. That is the last thing to report as success.
    return 1 if fleet.each(stop, label="stop") else 0


def cmd_clean(args, mesh=None, fleet=None):
    mesh = mesh or load_mesh(args.mesh)
    fleet = fleet or Fleet(mesh, args)

    def clean(host):
        # The agent is stopped whatever the directory turns out to be; the
        # directory goes only if the guard, on the host, finds it netmesh's.
        script = _kill_block(fleet.dir_for(host),
                             _by_name(fleet, host)) + """
%s || { echo "$status, not removed"; exit 3; }
echo "$status cleaned"
""" % guarded_rm(fleet.dir_for(host))
        return fleet.sh(host, script)

    made_parent = _made_parent(fleet)
    # Same for clean: the remote directory is still there.
    failed = fleet.each(clean, label="clean", quiet=args.quiet)
    if made_parent:
        # --include-self: the local hosts' directories were one level
        # below --remote-dir, which a deploy of netmesh's made.  rmdir, so
        # it goes only if nothing is left in it: another mesh's hosts, a
        # directory that was refused, somebody's file.
        try:
            os.rmdir(fleet.dir)
        except OSError:
            pass
    return 1 if failed else 0


def cmd_collect(args, mesh=None, fleet=None, quiet=False):
    mesh = mesh or load_mesh(args.mesh)
    fleet = fleet or Fleet(mesh, args)
    outdir = args.reports
    if not fleet.dry_run:
        os.makedirs(outdir, exist_ok=True)

    def fetch(host):
        dest = os.path.join(outdir, "%s.csv" % host)
        rc, out = fleet.pull(host, REPORT_NAME, dest)
        if rc != 0:
            return rc, "no report: %s" % out
        if fleet.dry_run:
            return 0, out
        try:
            n = sum(1 for _ in io.open(dest, encoding="utf-8-sig", errors="replace")) - 1
        except OSError:
            n = 0
        return 0, "%d rows" % max(0, n)

    failed = fleet.each(fetch, label=None if quiet else "collect", quiet=True)
    # Not the raw count: an exit status is one byte, so 256 failed hosts
    # would have come back as 0 -- success, from a total failure.
    return 1 if failed else 0


def cmd_logs(args, mesh=None, fleet=None):
    mesh = mesh or load_mesh(args.mesh)
    fleet = fleet or Fleet(mesh, args)

    def get(host):
        return fleet.sh(host, "tail -%d %s 2>/dev/null || echo no-log"
                        % (args.lines,
                           shlex.quote(fleet.rpath(host, LOG_NAME))))

    return 1 if fleet.each(get) else 0


# ---------------------------------------------------------------------------
# Aggregation and summarize
# ---------------------------------------------------------------------------

class Agg(object):
    """Sums that skip blanks.

    A blank means "not measured".  Counting it as zero would flatter every
    average on the page, which is the one thing a baseline tool must not do.
    """

    def __init__(self):
        self.n = 0
        self.total = 0.0
        self.min = None
        self.max = None
        self.values = []

    def add(self, v, keep=False):
        if v is None or v == "":
            return
        try:
            v = float(v)
        except (TypeError, ValueError):
            return
        self.n += 1
        self.total += v
        if self.min is None or v < self.min:
            self.min = v
        if self.max is None or v > self.max:
            self.max = v
        if keep:
            self.values.append(v)

    @property
    def mean(self):
        return (self.total / self.n) if self.n else None

    def median(self):
        if not self.values:
            return None
        vs = sorted(self.values)
        m = len(vs) // 2
        if len(vs) % 2:
            return vs[m]
        return (vs[m - 1] + vs[m]) / 2.0


class PairStat(object):
    def __init__(self, src, dst):
        self.src, self.dst = src, dst
        self.probe = "udp"
        self.sent = 0
        self.recv = 0
        # The forward/return split, counted only over the intervals both
        # ends reported (see _match_stamps): what the far end says it saw,
        # and what this end sent and got back over those same intervals.
        self.rx_recv = None
        self.split_sent = 0
        self.split_recv = 0
        self.p50 = Agg()
        self.p99 = Agg()
        self.avg = Agg()
        self.mx = Agg()
        self.jitter = Agg()
        self.path_mtu = None
        self.mtu_state = ""
        self.notes = set()
        # True when the split was withheld because the two ends' row stamps
        # cannot be lined up -- see build_pairs.
        self.clock_split = False

    # Clamped at zero, as the legs below are.  A window cut out of a run
    # can open on a reply to a probe sent just before it, so a lossless
    # pair can come out one reply ahead -- and loss cannot be negative.
    @property
    def loss_pct(self):
        return loss_of(self.sent, self.recv) if self.sent else None

    # The two ends write their rows on their own clocks, so the split is
    # counted over matched intervals only; what is left is a probe or two
    # of phase either way, and loss cannot be negative.
    @property
    def fwd_loss_pct(self):
        if self.rx_recv is None or not self.split_sent:
            return None
        return loss_of(self.split_sent, self.rx_recv)

    @property
    def ret_loss_pct(self):
        if self.rx_recv is None or not self.rx_recv:
            return None
        return loss_of(self.rx_recv, self.split_recv)

    def rank(self):
        """Worst-first ordering, as WORST PAIRS says it: loss first, as the
        report prints it (to 0.01%), then p99 -- or the mean, for a ping-
        only pair, which has no p99.  It used to be p99 + loss x 1e6 under
        a header that said "ranked by p99", so a pair losing 1% with a
        400us p99 sat above one at 40ms with no loss and nothing on the
        page said why.  A pair whose replies all vanished has no p99, and
        ranking by p99 alone would put the worst pair on the page last."""
        v = self.p99.mean if self.p99.n else (self.avg.mean or 0.0)
        return (round(self.loss_pct or 0.0, 2), v or 0.0)


def read_reports(reports_dir):
    """All rows from reports/*.csv, oldest file first for stable ordering."""
    if not os.path.isdir(reports_dir):
        die("no reports directory: %s  (run `%s summarize` after `start`, "
            "or pass --reports)" % (reports_dir, PROG))
    rows = []
    for name in sorted(os.listdir(reports_dir)):
        if not name.endswith(".csv"):
            continue
        path = os.path.join(reports_dir, name)
        try:
            with io.open(path, newline="", encoding="utf-8-sig", errors="replace") as f:
                for row in csv.DictReader(f):
                    rows.append(row)
        except OSError as exc:
            log("[%s] cannot read %s: %s" % (PROG, path, exc))
    return rows


# ---------------------------------------------------------------------------
# The span every agent was running
# ---------------------------------------------------------------------------
#
# `start` and `stop` reach the hosts over ssh, --jobs at a time, and `run
# --for` agents each stop --duration after their own start -- so a fleet's
# agents come up and go down seconds apart.  A probe to a peer not yet up,
# or already gone, is counted sent by its sender and never answered, and
# the peer, not running, writes no row to say it never arrived: summed
# over the whole report, those seconds read as forward loss on a network
# that lost nothing.  A summary is therefore made of the rows written while
# every agent of the fleet's start and stop was running, read off the
# reports themselves.
#
# Where one host's start and stop fall against another's is read off the
# probes, never off the clocks.  Each host stamps its rows with its own
# wall clock, and the fleet's clocks are not one clock: when the window
# was cut by those stamps, a host a minute out had its rows cut a minute
# from where everyone else's were, and the probes sent while a peer was
# still starting, or already stopping, came back in as loss.  The probes
# carry sequence numbers and every row says which ones it sent (tx) or
# received (rx), so a probe the sender sent in its interval i and the
# receiver counted in its interval j ties those two intervals together,
# wherever either clock says they were.  From those ties, and the number
# of intervals each report holds, every agent's start and stop are placed
# on every other host's own run of intervals (see seq_window).  A stamp is only ever compared with the stamp of the row
# before it on the same host, to tell one interval from the next, so an
# offset between the clocks, of any size, and a clock stepped mid-run,
# leave the window where it was.  Reports from an older agent carry no
# sequence numbers, and their window is still placed by the stamps
# (steady_span) -- the summary says so.
#
# Hosts start within seconds of each other.  One further apart than this
# from the rest is not the fleet starting or stopping -- it came late, or
# died -- and the loss to it stays in.  15 s is past the 10 s ConnectTimeout
# a slow ssh may take and still start its agent; three intervals is past
# the one interval by which the last rows of reports collected mid-run
# differ, whatever the interval.
EDGE_GAP_MIN = 15.0


def report_interval(rows):
    """The agents' report interval, read off the reports: the typical step
    between one host's consecutive row stamps.  The last row an agent
    writes on its way out, and an interval stretched by a stalled loop,
    are the outliers a median ignores -- and so is the one step a clock
    stepped mid-run makes.  Each step is between two stamps of one host,
    so no host's clock is read against another's."""
    seen = {}
    for r in rows:
        t = _int(r.get("ts"))
        if t and r.get("host"):
            seen.setdefault(r["host"], set()).add(t)
    steps = []
    for times in seen.values():
        ts = sorted(times)
        steps.extend(b - a for a, b in zip(ts, ts[1:]))
    if not steps:
        return DEFAULT_INTERVAL
    steps.sort()
    m = len(steps) // 2
    return steps[m] if len(steps) % 2 else (steps[m - 1] + steps[m]) / 2.0


def host_spans(rows):
    """host -> (first, last) row stamp, for every host that wrote a row."""
    spans = {}
    for r in rows:
        host, t = r.get("host"), _int(r.get("ts"))
        if not host or not t:
            continue
        lo, hi = spans.get(host, (t, t))
        spans[host] = (min(lo, t), max(hi, t))
    return spans


def _fleet_cluster(items, gap):
    """From the fleet's end of the run inwards, as far as the times come
    close together: a host further off than `gap` is not part of the
    fleet's start or stop -- it came late, or died.  `items` are tuples,
    the time first, in order from that end; the ones in the fleet's start
    or stop are returned."""
    out = [items[0]]
    for it in items[1:]:
        if abs(it[0] - out[-1][0]) >= gap:
            break
        out.append(it)
    return out


def _fleet_edge(times, gap):
    """The innermost of the times _fleet_cluster keeps."""
    return _fleet_cluster([(t,) for t in times], gap)[-1][0]


def _float(v):
    try:
        return float(v)
    except (TypeError, ValueError):
        return 0.0


def steady_span(rows, interval=None):
    """(start, end) by the hosts' clocks: every row stamped strictly
    between the two was written while every agent of the fleet's start
    and stop was running -- if the clocks agree.  None when there is no
    fleet to wait for.  Only for reports with no sequence numbers to place
    the hosts by (seq_window).

    A row stamped t covers the interval before t, and an agent's first row
    is one interval after it started.  `start` is the first row of the
    last host of the fleet's start: a row stamped later began after that
    host was up.  `end` is the last row of the first host of the fleet's
    stop, written as it went down: a row stamped earlier ended before it
    did.  Strictly, because a stamp is truncated to the second, so a row
    stamped in the same second as either edge may lie on the wrong side.
    """
    spans = host_spans(rows)
    if len(spans) < 2:
        return None
    gap = max(EDGE_GAP_MIN, 3 * (interval or report_interval(rows)))
    start = _fleet_edge(sorted(lo for lo, _ in spans.values()), gap)
    end = _fleet_edge(sorted((hi for _, hi in spans.values()), reverse=True),
                      gap)
    return (start, end) if start < end else None


def host_intervals(rows):
    """host -> its rows, one list per report interval, in the order the
    agent wrote them.

    An agent writes every row of an interval under one stamp and closes
    the interval with its `host` row, so the next interval begins after a
    `host` row or where the stamp changes.  A stamp is compared only with
    the row before it on the same host, and only for equality: the short
    interval an agent writes on its way out, in the same second as the one
    before it, is still an interval of its own.
    """
    out, prev = {}, {}
    for r in rows:
        host = r.get("host")
        if not host:
            continue
        ivs = out.setdefault(host, [])
        last = prev.get(host)
        if last is None or last[0] != r.get("ts") or last[1] == "host":
            ivs.append([])
        ivs[-1].append(r)
        prev[host] = (r.get("ts"), r.get("dir"))
    return out


def _seq(v):
    """A probe sequence number from a report cell, or None when blank."""
    try:
        return int(v)
    except (TypeError, ValueError):
        return None


def has_sequence(groups):
    """Does every host's report carry the sequence columns?  An agent that
    predates them wrote none, and then there is nothing to place that
    host by but its clock."""
    return all(any("seq_min" in r for iv in ivs for r in iv)
               for ivs in groups.values())


def seq_window(groups, interval):
    """Each host's run of intervals while every agent of the fleet was
    running, placed by the probes and not by any clock.

    `groups` is host_intervals(), every report carrying the sequence
    columns, and `interval` the fleet's report interval.  Returns {host:
    (first, last)}, the indices of the first and last of the host's own
    intervals to keep, or None for a host with none left.

    Everything is measured in seconds of each host's own run, from 0 at
    its start: interval i begins at i whole intervals, and is one interval
    long but for the last, written on the way out, which lasts as long as
    its probes took to send at the pair's rate.  The probes in an interval
    go out evenly paced, so the place of probe s among its interval's
    probes is when, on the sender's run, it was sent.  The receiver's row
    says which of its intervals the probe arrived in; and as both ends of
    one probe are the same moment, each rx row bounds the offset between
    the two hosts' runs -- to within the part of the interval it did not
    hear, a probe's spacing for a row that heard the whole interval.  The
    offset between two hosts is the median over every such row, in both
    directions, of the middle of its bounds.  No row stamp is read for it:
    an offset between the clocks, of any size, or a clock stepped mid-run,
    changes nothing.

    Each peer's start and stop on a host's run follow from the offset and
    the peer's own count of intervals.  Then, as by the clocks before, the
    fleet's start is the latest of the starts that came close together,
    the host's own (0) among them, and its stop the earliest of the stops
    that came close together, the host's own among them; a host further
    off came late or died, and the loss to it stays in.  The intervals
    kept are those that began after the fleet's start and ended before its
    stop, each peer's moment moved inwards by how far its offset may be
    off, and by half a second more for the pacing's jitter.  (Transit
    needs none: a probe's own transit carries it past the peer's start,
    and the 0.3 s an agent drains for before its last row covers the
    probes still in flight at its stop.)

    A peer whose report never tied with the host's -- no probe got
    through either way -- is not placed, and changes nothing: every probe
    to it is lost whatever the window.
    """
    count = dict((h, len(ivs)) for h, ivs in groups.items())
    sent, got = {}, {}
    # How long each host's intervals are, and its last one, in seconds:
    # how many probes it sent in them at the pair's rate -- its own count,
    # no stamp.  The last interval can have sent none at all, when the
    # agent's --duration ran out as an interval did: it lasted less than
    # one probe's spacing.
    whole, short = {}, {}
    for h, ivs in groups.items():
        for i, iv in enumerate(ivs):
            for r in iv:
                lo, hi = _seq(r.get("seq_min")), _seq(r.get("seq_max"))
                peer, d = r.get("peer"), r.get("dir")
                if not peer:
                    continue
                n = hi - lo + 1 if lo is not None and hi is not None else 0
                if n < 0:
                    continue
                if d == "tx" and not r.get("flow") and r.get("probe") != "ping":
                    rate = _float(r.get("target_pps"))
                    if rate > 0 and i == count[h] - 1:
                        short.setdefault(h, []).append((peer, n / rate))
                    elif rate > 0 and n:
                        whole.setdefault(h, []).append(n / rate)
                    if n:
                        sent.setdefault((h, peer), []).append((lo, hi, i))
                elif d == "rx" and n:
                    got.setdefault((h, peer), []).append((i, lo, hi))
    for v in sent.values():
        v.sort()
    step = dict((h, _median(whole.get(h, ())) or float(interval))
                for h in groups)
    # Only the peers the host did send to: one it never could (a name that
    # did not resolve) sent nothing in its last interval either.
    tail = {}
    for h in groups:
        last = [x for peer, x in short.get(h, ()) if (h, peer) in sent]
        tail[h] = min(step[h], _median(last)) if last else step[h]
    lows = dict((k, [lo for lo, _, _ in v]) for k, v in sent.items())

    def span(h, i):
        """(begin, length) of h's interval i, in seconds of its run."""
        return i * step[h], tail[h] if i == count[h] - 1 else step[h]

    def when(src, dst, seq):
        """When, on src's run, it sent dst probe `seq`; None if its report
        does not have it."""
        v = sent.get((src, dst))
        if not v:
            return None
        n = bisect.bisect_right(lows[(src, dst)], seq) - 1
        if n < 0 or not v[n][0] <= seq <= v[n][1]:
            return None
        lo, hi, i = v[n]
        begin, length = span(src, i)
        return begin + (seq - lo) * length / (hi - lo + 1)

    def offset(h, p):
        """(h's run minus p's at the same moment, how far that may be
        off), or None when no probe crossed between them."""
        bounds = []
        for j, lo, hi in got.get((p, h), ()):       # p heard h in its j
            a, b = when(h, p, lo), when(h, p, hi)
            if a is not None and b is not None:
                begin, length = span(p, j)
                bounds.append((b - begin - length, a - begin, length))
        for k, lo, hi in got.get((h, p), ()):       # h heard p in its k
            a, b = when(p, h, lo), when(p, h, hi)
            if a is not None and b is not None:
                begin, length = span(h, k)
                bounds.append((begin - a, begin + length - b, length))
        if not bounds:
            return None
        # A row that heard most of its interval pins the offset to a
        # probe's spacing; one that heard part of it (the sender came up,
        # or went, partway through) only to the part it did not hear.
        tight = [(x, y) for x, y, n in bounds if y - x <= n / 4.0]
        use = tight or [(x, y) for x, y, _ in bounds]
        mid = _median([(x + y) / 2.0 for x, y in use])
        return mid, max(0.0, max(y - x for x, y in use) / 2.0) + 0.5

    # Once a pair: p's offset from h is h's from p, turned round.
    offsets = {}
    for h in groups:
        for p in groups:
            if h < p:
                o = offset(h, p)
                if o is not None:
                    offsets[(h, p)] = o
                    offsets[(p, h)] = (-o[0], o[1])

    gap = max(EDGE_GAP_MIN, 3 * interval)
    kept = {}
    for h in groups:
        starts = [(0.0, 0.0)]
        stops = [(span(h, count[h] - 1)[0] + tail[h], 0.0)]
        for p in groups:
            o = offsets.get((h, p))
            if o is None:
                continue
            off, slack = o
            starts.append((off, slack))
            stops.append((off + span(p, count[p] - 1)[0] + tail[p], slack))
        lo = max(t + e for t, e in _fleet_cluster(sorted(starts), gap))
        hi = min(t - e for t, e in
                 _fleet_cluster(sorted(stops, reverse=True), gap))
        # Never the host's own first interval.  Each interval's last probe
        # goes out as it closes and its reply is counted in the next, so a
        # window opening mid-run takes in one reply and lets one out; one
        # opening on an agent's first interval takes in none, and a
        # lossless pair reads a probe short.
        ks = [k for k in range(1, count[h])
              if span(h, k)[0] >= lo - 1e-6 and sum(span(h, k)) <= hi + 1e-6]
        kept[h] = (ks[0], ks[-1]) if ks else None
    return kept


def window_rows(rows):
    """The rows a summary is made of, and what was left out.

    Returns (rows, trim).  trim is None when there is no fleet to wait for
    (one report): every row is used.  Otherwise trim says how the window
    was placed ("by": "sequence", or "clock" for reports with no sequence
    numbers), what each host left out of its own run ("hosts"), and which
    hosts had no interval left at all ("without") -- their rows are left
    out, not counted as loss.  When no row with a probe in it is left
    anywhere -- a run too short to have an interval with every agent up --
    trim["whole"] is set and every row is used: the summary says so.
    """
    groups = host_intervals(rows)
    if len(groups) < 2:
        return rows, None
    trim = {"by": "sequence" if has_sequence(groups) else "clock",
            "hosts": {}, "without": [], "whole": False}
    if trim["by"] == "sequence":
        where = seq_window(groups, report_interval(rows))
        kept = []
        for h in sorted(groups):
            if where[h] is not None:
                a, b = where[h]
                for iv in groups[h][a:b + 1]:
                    kept.extend(iv)
    else:
        span = steady_span(rows)
        kept = []
        if span:
            lo, hi = span
            kept = [r for r in rows if lo < _int(r.get("ts")) < hi]
    if not any(r.get("dir") == "tx" for r in kept):
        trim["whole"] = True
        return rows, trim

    # What each host left out, on its own clock: the seconds from its first
    # row to its first counted one, and from its last counted row to its
    # last.  Never one host's stamp against another's -- except in "first"
    # and "last", which are stamps and say so.
    stamps, counted = {}, {}
    for r in rows:
        t = _int(r.get("ts"))
        if t and r.get("host"):
            stamps.setdefault(r["host"], []).append(t)
    for r in kept:
        t = _int(r.get("ts"))
        if t and r.get("host"):
            counted.setdefault(r["host"], []).append(t)
    for h in sorted(groups):
        if h not in counted:
            trim["without"].append(h)
            trim["hosts"][h] = None
            continue
        own, cnt = stamps[h], counted[h]
        trim["hosts"][h] = {
            "first": min(cnt), "last": max(cnt),
            "left_out_start": max(0, min(cnt) - min(own)),
            "left_out_stop": max(0, max(own) - max(cnt)),
        }
    every = [v for v in trim["hosts"].values() if v]
    trim["first"] = min(v["first"] for v in every)
    trim["last"] = max(v["last"] for v in every)
    if trim["by"] == "sequence":
        trim["left_out_start"] = max(v["left_out_start"] for v in every)
        trim["left_out_stop"] = max(v["left_out_stop"] for v in every)
    else:
        # As it always was, by the clocks: the fleet's first counted row
        # against its first row.
        allts = [t for ts in stamps.values() for t in ts]
        trim["left_out_start"] = trim["first"] - min(allts)
        trim["left_out_stop"] = max(allts) - trim["last"]
    return kept, trim


def steady_pairs(rows):
    """What summarize and selftest judge by: the pairs of the rows written
    while every agent was running.

    Returns (rows, trim, spans, build_pairs()): window_rows() of `rows`,
    and host_spans() of the whole report.  A host with nothing left in the
    window has no rx row in it either: its pairs have no forward/return
    split, as for a host with no report, rather than every probe to it
    read as lost on the way out.
    """
    spans = host_spans(rows)
    rows, trim = window_rows(rows)
    return rows, trim, spans, build_pairs(rows, dict(
        (h, v) for h, v in spans.items()
        if not trim or h not in trim["without"]))


def trim_note(trim):
    """What window_rows left out, in words, or ''."""
    if not trim or trim["whole"]:
        return ""
    parts = []
    if trim["left_out_start"]:
        parts.append("the first %s, while the agents started"
                     % fmt_secs(trim["left_out_start"]))
    if trim["left_out_stop"]:
        parts.append("the last %s, while they stopped"
                     % fmt_secs(trim["left_out_stop"]))
    return ("measured while every agent was running; left out: %s"
            % " and ".join(parts)) if parts else ""


def trim_caveats(trim):
    """Where the window could not be placed as it should be, in words: a
    run with no interval every agent was running for, a host with none
    left, reports placed by the clocks.  One sentence each, or []."""
    if not trim:
        return []
    if trim["whole"]:
        return ["Every row is counted: no report interval had every agent "
                "running, so the figures include the seconds while the "
                "agents started and stopped.  Run for longer, or with a "
                "shorter --interval."]
    out = []
    if trim["without"]:
        one = len(trim["without"]) == 1
        out.append("Nothing from %s is counted: no interval of %s had every "
                   "agent running, so %s probes are left out rather than "
                   "counted as loss."
                   % (", ".join(trim["without"]),
                      "its report" if one else "their reports",
                      "its" if one else "their"))
    if trim["by"] == "clock" and trim_note(trim):
        out.append("The window was placed by each host's clock: these "
                   "reports carry no probe sequence numbers (an older agent "
                   "wrote them), so a host whose clock is out is cut at the "
                   "wrong place, and its loss moves with it.  `skew` checks "
                   "the clocks.")
    return out


def _match_stamps(sender, receiver, tol):
    """Pair the sender's row stamps with the receiver's, in order.

    The two agents write on their own clocks, so the receiver's row and
    the sender's row cover the same length of time shifted by the phase
    between them.  Matched one for one, a run of rows on each side spans
    the same number of intervals, and a paced sender sends as many probes
    in the one as in the other -- so the counts compare.  A row with no
    partner within `tol` covers seconds the other end did not report.
    """
    out = []
    i = j = 0
    while i < len(sender) and j < len(receiver):
        d = receiver[j] - sender[i]
        if abs(d) <= tol:
            out.append((sender[i], receiver[j]))
            i += 1
            j += 1
        elif d < 0:
            j += 1
        else:
            i += 1
    return out


def build_pairs(rows, spans=None):
    """Per-pair stats from report rows.

    `spans` is host_spans() of the whole report, when `rows` is a window
    cut from it: a host's first row and its last border the time it was
    not running -- the last may be the short one it wrote on its way out
    -- so neither enters the forward/return split.
    """
    pairs = {}
    hosts = set()
    cpu = Agg()
    tx_at, rx_at = {}, {}
    for r in rows:
        host, peer, d = r.get("host"), r.get("peer"), r.get("dir")
        if not host:
            continue
        hosts.add(host)
        if d == "host":
            cpu.add(r.get("agent_cpu_pct"))
            continue
        if not peer or peer == "*":
            continue
        hosts.add(peer)
        if d == "tx":
            # A flow row breaks the row above it down by source port.
            # Summing both would double every count on the page, so the
            # aggregate is the one with no flow on it.
            if r.get("flow"):
                continue
            ps = pairs.setdefault((host, peer), PairStat(host, peer))
            ps.probe = r.get("probe") or ps.probe
            ps.sent += _int(r.get("sent"))
            ps.recv += _int(r.get("recv"))
            t = _int(r.get("ts"))
            if t:
                at = tx_at.setdefault((host, peer), {})
                s, g = at.get(t, (0, 0))
                at[t] = (s + _int(r.get("sent")), g + _int(r.get("recv")))
            ps.p50.add(r.get("rtt_p50_us"), keep=True)
            ps.p99.add(r.get("rtt_p99_us"), keep=True)
            ps.avg.add(r.get("rtt_avg_us"), keep=True)
            ps.mx.add(r.get("rtt_max_us"))
            ps.jitter.add(r.get("jitter_us"), keep=True)
            if r.get("mtu_state"):
                ps.mtu_state = r["mtu_state"]
                if r.get("path_mtu"):
                    ps.path_mtu = _int(r["path_mtu"])
            if r.get("note"):
                ps.notes.add(r["note"])
        elif d == "rx":
            # The receiver's own count of what arrived, which is what makes
            # the forward/return loss split possible.
            pairs.setdefault((peer, host), PairStat(peer, host))
            t = _int(r.get("ts"))
            if t:
                at = rx_at.setdefault((peer, host), {})
                at[t] = at.get(t, 0) + _int(r.get("recv"))

    # The split, over the intervals both ends reported.  Summing every rx
    # row against every tx row compared seconds the receiver counted with
    # seconds the sender did -- a whole interval apart at either end of a
    # window, which read as loss one way or the other.
    #
    # The receiver's intervals are its own row stamps, whatever the row:
    # an agent writes its host row every interval, and an rx row for a
    # peer from the first probe that arrives, so an interval with no rx
    # row for the sender is one in which nothing from it arrived.  A
    # sender's interval that fell wholly outside the receiver's run
    # reached nobody, and is forward loss as plainly as anything is.  A
    # receiver with no report at all is not known to have been down --
    # its report may simply not have been collected -- so its pairs have
    # no split, as before.
    if spans is None:
        spans = host_spans(rows)
    stamps = {}
    for r in rows:
        t = _int(r.get("ts"))
        if t and r.get("host"):
            stamps.setdefault(r["host"], set()).add(t)
    step = report_interval(rows)
    tol = step / 2.0 + 1                       # + the second a stamp drops
    for key, tx in tx_at.items():
        src, dst = key
        ps = pairs[key]
        if ps.probe == "ping" or dst not in spans:
            continue
        rx = rx_at.get(key, {})
        sender = [t for t in sorted(tx) if t not in spans.get(src, ())]
        receiver = [t for t in sorted(stamps.get(dst, ()))
                    if t not in spans[dst]]
        matched = _match_stamps(sender, receiver, tol)
        for a, b in matched:
            ps.split_sent += tx[a][0]
            ps.split_recv += tx[a][1]
            ps.rx_recv = (ps.rx_recv or 0) + rx.get(b, 0)
        up_from, up_to = spans[dst]
        up_from -= step                        # its first row is one in
        done = set(a for a, _ in matched)
        counted = len(matched)
        for a in sender:
            if a not in done and (a < up_from or a - step > up_to):
                ps.split_sent += tx[a][0]
                ps.split_recv += tx[a][1]
                ps.rx_recv = ps.rx_recv or 0
                counted += 1
        # The stamps are each agent's own wall clock.  A receiver whose
        # clock runs a minute ahead has rows that line up with none of the
        # sender's, and the sender's first minute then looks like time the
        # receiver was not running: 32% forward loss, measured, on a run
        # that lost nothing.  The sender's own count gives it away -- the
        # far end cannot have seen fewer probes than came back from it --
        # so a split that says it did is withheld rather than printed.
        # One interval's probes of slack is the phase two honest clocks
        # can leave between matched rows.
        if ps.rx_recv is not None and counted:
            slack = ps.split_sent / float(counted) + 1
            if ps.split_recv - ps.rx_recv > slack:
                ps.rx_recv = None
                ps.split_sent = ps.split_recv = 0
                ps.clock_split = True
    return pairs, sorted(hosts), cpu


def _int(v):
    try:
        return int(float(v))
    except (TypeError, ValueError):
        return 0


def split_at_load(rows, split_ts, end_ts=None):
    """(idle, loaded): the rows either side of the load, and no row that
    spans an edge of it.

    A row stamped t covers the time since its host's previous row.  Rows
    stamped before the split are idle.  A host's first row stamped at or
    after it began before it, so it is counted on neither side; the
    host's later rows are loaded.  With the load's end, a row is loaded
    only if it was written before the load ended: the row that spans the
    end, and every one after it, measured an idle path again.  Counted as
    loaded, those rows watered the rise down.  All to the second, which
    is what the stamps carry.
    """
    straddle = {}
    for r in rows:
        t, host = _int(r.get("ts")), r.get("host")
        if host and t >= split_ts and t < straddle.get(host, t + 1):
            straddle[host] = t
    idle, load = [], []
    for r in rows:
        t = _int(r.get("ts"))
        if not t:
            continue
        if t < split_ts:
            idle.append(r)
        elif t > straddle.get(r.get("host"), t) and \
                (end_ts is None or t < end_ts):
            load.append(r)
    return idle, load


def spread_under_load(rows, split_ts, src, dst, factor, end_ts=None):
    """Is that member always sick, or only sick when the link is busy?

    The two are different faults with different fixes, and the rows to
    tell them apart are already on disk: the same split `--baseline`
    takes, applied to the flow rows instead of the pair rows.
    """
    idle, load = split_at_load(rows, split_ts, end_ts)
    if not idle or not load:
        return None

    def ratio_for(subset):
        for rec in flow_spread(subset):
            if rec["src"] == src and rec["dst"] == dst:
                return rec["ratio"]
        return None

    a, b = ratio_for(idle), ratio_for(load)
    if a is None or b is None:
        return None
    if a >= factor and b >= factor:
        return ("That spread on %s -> %s is there idle as well (%.1fx idle, "
                "%.1fx loaded), so the member is faulty rather than merely "
                "busy -- look for a bad optic, a duplex mismatch or a "
                "dirty fibre on it, not for congestion." % (src, dst, a, b))
    if b >= factor:
        return ("That spread on %s -> %s only appears under load (%.1fx "
                "loaded against %.1fx idle), so the member is not broken: "
                "it is carrying more than its share, which is what an "
                "uneven hash does to an otherwise healthy bundle."
                % (src, dst, b, a))
    if a >= factor:
        return ("That spread on %s -> %s is present idle (%.1fx) but not "
                "under load (%.1fx), which is backwards for a congested "
                "member and worth a second run before acting on it."
                % (src, dst, a, b))
    return None


class FlowStat(object):
    """One source port's worth of one pair, across every interval."""

    def __init__(self, src, dst, port):
        self.src, self.dst, self.port = src, dst, port
        self.sent = 0
        self.recv = 0
        self.p50 = Agg()

    @property
    def loss_pct(self):
        return pct(self.sent - self.recv, self.sent) if self.sent else None


def build_flows(rows):
    """Per-pair, per-source-port stats out of the flow rows.

    The parallel accumulator to `build_pairs`: same rows, different key,
    and deliberately not a wider key on the pairs themselves -- every
    existing reader of a pair would then have to know to filter it.
    """
    flows = {}
    for r in rows:
        if r.get("dir") != "tx" or not r.get("flow"):
            continue
        host, peer = r.get("host"), r.get("peer")
        if not host or not peer or peer == "*":
            continue
        key = (host, peer, r["flow"])
        fs = flows.get(key)
        if fs is None:
            fs = flows[key] = FlowStat(host, peer, r["flow"])
        fs.sent += _int(r.get("sent"))
        fs.recv += _int(r.get("recv"))
        fs.p50.add(r.get("rtt_p50_us"), keep=True)
    return flows


def flow_spread(rows, min_samples=FLOW_MIN_SAMPLES):
    """Pairs whose buckets can be compared, worst spread first.

    A pair earns a record only when at least two of its buckets carry
    enough replies to have a p50 worth the name.  The reference is the
    median bucket rather than the fastest: with one sick member out of
    eight, the median is a healthy one, and a ratio against it says how
    much worse that member is than the fabric's normal.
    """
    by_pair = {}
    for fs in build_flows(rows).values():
        by_pair.setdefault((fs.src, fs.dst), []).append(fs)

    recs = []
    for (src, dst), buckets in by_pair.items():
        usable = [b for b in buckets if b.recv >= min_samples and b.p50.n]
        thin = len(buckets) - len(usable)
        if len(usable) < 2:
            recs.append({"src": src, "dst": dst, "buckets": [],
                         "thin": len(buckets), "ratio": None,
                         "median_p50": None, "loss_gap": None})
            continue
        vals = sorted(b.p50.mean for b in usable)
        m = len(vals) // 2
        median = vals[m] if len(vals) % 2 else (vals[m - 1] + vals[m]) / 2.0
        slowest = max(usable, key=lambda b: b.p50.mean)
        ratio = (slowest.p50.mean / median) if median > 0 else None

        losses = sorted(b.loss_pct or 0.0 for b in usable)
        lm = len(losses) // 2
        med_loss = (losses[lm] if len(losses) % 2
                    else (losses[lm - 1] + losses[lm]) / 2.0)
        lossiest = max(usable, key=lambda b: b.loss_pct or 0.0)
        recs.append({
            "src": src, "dst": dst,
            "buckets": sorted(usable, key=lambda b: b.p50.mean),
            "thin": thin, "ratio": ratio, "median_p50": median,
            "slowest": slowest, "lossiest": lossiest,
            "loss_gap": (lossiest.loss_pct or 0.0) - med_loss,
        })
    recs.sort(key=lambda r: -(r["ratio"] or 0))
    return recs


def path_changes(rows):
    """Pairs whose replies came back over more than one hop count.

    Two ways the route can be seen to move, and both are the same finding:
    the TTL changed *within* an interval, which the agent counted as it
    happened; or it differed *between* intervals, which only shows up
    here, with every interval of the run in front of us.

    This is a trust rule rather than a performance one, shaped like
    `PEER_NOT_CONCURRENT` in `during`: nothing here says the path got
    worse, only that a window which is reported as one measurement spans
    more than one path, so averaging it averages two experiments.

    A pair with no TTL at all is absent rather than clean -- the platform
    had no `IP_RECVTTL`, and saying "no change" would be inventing the
    measurement that was skipped.
    """
    seen = {}
    for r in rows:
        if r.get("dir") != "tx" or r.get("flow"):
            continue
        host, peer = r.get("host"), r.get("peer")
        ttl = r.get("reply_ttl")
        if not host or not peer or peer == "*" or not ttl:
            continue
        rec = seen.get((host, peer))
        if rec is None:
            rec = seen[(host, peer)] = {"src": host, "dst": peer,
                                        "ttls": [], "within": 0}
        rec["ttls"].append(_int(ttl))
        rec["within"] += _int(r.get("ttl_hops"))

    recs = []
    for rec in seen.values():
        distinct = sorted(set(rec["ttls"]))
        changes = rec["within"] + (len(distinct) - 1)
        if changes <= 0:
            continue
        rec["distinct"] = distinct
        rec["changes"] = changes
        # Between-interval movement is the one worth leading with: a
        # within-interval flap can be a single reordered reply, while a
        # run that starts on one hop count and ends on another measured
        # two paths for certain.
        rec["between"] = len(distinct) - 1
        recs.append(rec)
    recs.sort(key=lambda r: (-r["changes"], r["src"], r["dst"]))
    return recs


def render_path_change(recs, top=5):
    """The PATH CHANGED section, or nothing when every route held."""
    if not recs:
        return []
    lines = ["", "  PATH CHANGED  replies came back over more than one "
                 "hop count", ""]
    for r in recs[:top]:
        hops = ", ".join(str(t) for t in r["distinct"])
        lines.append("    %-24s TTL %-18s %d change(s)"
                     % ("%s -> %s" % (r["src"], r["dst"]), hops,
                        r["changes"]))
    if len(recs) > top:
        lines.append("    ... and %d more" % (len(recs) - top))
    lines.append("")
    lines.append("    " + _wrap_text(
        "A reply's TTL is the hop count it survived, so a change in it "
        "means the route moved mid-run. Nothing here says the path got "
        "worse -- it says a window reported as one measurement spans more "
        "than one path, so its average is an average of two experiments. "
        "Re-read the pairs above per interval before trusting their p50, "
        "and check the fabric for a rehash or a flap over the same "
        "window.", 4))
    return lines


def _pair_p50(ps):
    return ps.p50.mean if ps.p50.n else ps.avg.mean


def _pair_p99(ps):
    return ps.p99.mean if ps.p99.n else None


def under_load(rows, split_ts, end_ts=None):
    """The same pairs, before and after the load started.

    Nothing extra is measured and nothing is measured twice: the agents
    already write one row per interval with the timestamp on it, so idle
    and loaded are two filters over the rows that are on disk.  That also
    means a run collected days ago can be re-split, which is the same
    replay property --from-facts gives the diagnostic tools.

    Returns None when either window is empty, because a comparison with
    one side missing is not a quiet zero -- it is not a comparison.
    """
    idle_rows, load_rows = split_at_load(rows, split_ts, end_ts)
    if not idle_rows or not load_rows:
        return None

    idle_pairs = build_pairs(idle_rows)[0]
    load_pairs = build_pairs(load_rows)[0]
    out = []
    for key in sorted(set(idle_pairs) & set(load_pairs)):
        a, b = idle_pairs[key], load_pairs[key]
        if not a.sent or not b.sent:
            continue
        out.append({
            "src": a.src, "dst": a.dst,
            "idle_p50": _pair_p50(a), "load_p50": _pair_p50(b),
            "idle_p99": _pair_p99(a), "load_p99": _pair_p99(b),
            "idle_loss": a.loss_pct, "load_loss": b.loss_pct,
        })
    return out or None


def build_hops(rows):
    """Per-peer, per-hop stats out of the hop rows.

    Keyed by hop number rather than by router address on purpose: the
    address is what moves when the route changes, and the position in the
    path is what stays comparable between two windows.  The address is
    carried so a finding can name the router it found.
    """
    hops = {}
    for r in rows:
        if r.get("dir") != "hop":
            continue
        host, peer, ttl = r.get("host"), r.get("peer"), _int(r.get("hop_ttl"))
        if not host or not peer or not ttl:
            continue
        rec = hops.get((host, peer, ttl))
        if rec is None:
            rec = hops[(host, peer, ttl)] = {
                "src": host, "dst": peer, "ttl": ttl, "addr": "",
                "sent": 0, "recv": 0, "p50": Agg()}
        rec["sent"] += _int(r.get("sent"))
        rec["recv"] += _int(r.get("recv"))
        if r.get("hop_addr"):
            rec["addr"] = r["hop_addr"]
        rec["p50"].add(r.get("rtt_p50_us"), keep=True)
    return hops


def locate_queue(rows, split_ts, factor=2.0, end_ts=None):
    """Which hop the latency appeared at, idle window against loaded.

    `under_load` says a pair got slower; this says *where*.  A queue fills
    in front of one interface, so the hop it formed on is the first one
    whose own delay rose -- every hop beyond it inherits that delay, which
    is why the finding is the first riser and not the largest.

    Per hop rather than per router, and only where both windows measured
    the same hop: a router that answered idle and went quiet under load
    has not been shown to be slow, it has been shown to stop answering,
    and those are different findings.  Returns [] rather than a guess when
    a path could not be timed at all.
    """
    idle_rows, load_rows = split_at_load(rows, split_ts, end_ts)
    if not idle_rows or not load_rows:
        return []
    idle, load = build_hops(idle_rows), build_hops(load_rows)

    by_pair = {}
    for key in sorted(set(idle) & set(load)):
        a, b = idle[key], load[key]
        if not a["p50"].n or not b["p50"].n:
            continue
        before, after = a["p50"].mean, b["p50"].mean
        if before <= 0:
            continue
        by_pair.setdefault((a["src"], a["dst"]), []).append({
            "ttl": a["ttl"], "addr": b["addr"] or a["addr"],
            "idle": before, "load": after, "ratio": after / before,
        })

    out = []
    for (src, dst), hops in by_pair.items():
        hops.sort(key=lambda h: h["ttl"])
        risers = [h for h in hops if h["ratio"] >= factor]
        if not risers:
            continue
        first = risers[0]
        out.append({"src": src, "dst": dst, "hop": first,
                    "hops": hops, "n_risers": len(risers)})
    out.sort(key=lambda r: -r["hop"]["ratio"])
    return out


def render_queue_at_hop(recs, top=3):
    """The QUEUE AT HOP section, or nothing when no hop rose."""
    if not recs:
        return []
    lines = ["", "  QUEUE AT HOP  where the delay under load appeared", ""]
    for r in recs[:top]:
        h = r["hop"]
        lines.append("    %-22s hop %-3d %-16s %s -> %s  (%.1fx)"
                     % ("%s -> %s" % (r["src"], r["dst"]), h["ttl"],
                        h["addr"] or "unnamed", fmt_us(h["idle"]),
                        fmt_us(h["load"]), h["ratio"]))
    if len(recs) > top:
        lines.append("    ... and %d more" % (len(recs) - top))
    lines.append("")
    lines.append("    " + _wrap_text(
        "A queue forms in front of one interface, and every hop past it "
        "inherits the wait -- so the hop named is the *first* one that "
        "rose, not the worst. That is the buffer that filled, and the "
        "interface to look at: its egress queue, its shaper, or the "
        "bundle member it sits on. Hops that stopped answering under load "
        "are not listed, because a router that went quiet has not been "
        "shown to be slow.", 4))
    return lines


# /proc/net/route flags, from linux/route.h.  Only UP is tested: a default
# route over a point-to-point link (`default dev tun0`) carries no GATEWAY
# flag, and refusing those would report no egress on exactly the boxes
# whose egress is most worth naming.
RTF_UP = 0x0001


def default_iface(path="/proc/net/route"):
    """The interface carrying the default route, from /proc/net/route.

    Read rather than exec'd, and best-effort: this is only used to label a
    measurement, so a box whose egress cannot be identified reports None
    and the check that needs it skips.

    A destination of zero is not on its own the default route.  The table
    routinely holds more than one -- a downed interface keeps its entry,
    and a box on two networks has a default per uplink -- so the flags and
    the metric decide: routes that are not UP are skipped, and the lowest
    metric wins, which is the one the kernel would actually use.  Matching
    the first zero destination instead named a dead interface, and the
    coalescing timer then read off it belonged to a card carrying nothing.
    """
    try:
        with io.open(path, encoding="utf-8-sig", errors="replace") as fh:
            txt = fh.read()
    except (OSError, UnicodeDecodeError):
        return None
    best = None
    for line in txt.splitlines()[1:]:
        f = line.split()
        # Destination and mask both zero: everything not matched elsewhere.
        if len(f) < 8 or f[1] != "00000000" or f[7] != "00000000":
            continue
        try:
            flags, metric = int(f[3], 16), int(f[6])
        except ValueError:
            continue
        if not flags & RTF_UP:
            continue
        if best is None or metric < best[0]:
            best = (metric, f[0])
    return best[1] if best else None


def read_rx_usecs(iface):
    """The card's receive interrupt coalescing timer, in microseconds.

    This is the one setting that can make netmesh's own answer wrong
    without anything looking wrong: a card told to wait 200us before
    raising an interrupt cannot report a round trip faster than that, so
    a p50 near the timer is a measurement of the timer.  There is no
    sysfs for it, so ethtool it is -- and if ethtool is absent the value
    is None and the finding skips, rather than being assumed to be zero.
    """
    if not iface:
        return None
    try:
        p = subprocess.Popen(["ethtool", "-c", iface],
                             stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL,
                             stdin=subprocess.DEVNULL,
                             universal_newlines=True)
        out, _ = p.communicate(timeout=5)
    except (OSError, subprocess.TimeoutExpired, ValueError):
        return None
    if not out:
        return None
    m = re.search(r"^rx-usecs:\s*(\d+)", out, re.M)
    return int(m.group(1)) if m else None


def host_coalescing(rows):
    """rx-usecs per host, out of the agents' own host rows."""
    out = {}
    for r in rows:
        if r.get("dir") != "host":
            continue
        v = r.get("rx_usecs")
        if v in (None, ""):
            continue
        try:
            out[r.get("host")] = int(float(v))
        except (TypeError, ValueError):
            continue
    return out


def coalescing_notes(rows, measured, floor_pct=50.0):
    """Where the card's timer is a large share of what was measured.

    Same rule as the rest of the package: say what was done to the data.
    agree discloses its normalizations and netmesh marks ping-only rows,
    and this is that discipline turned on netmesh's own instrument.
    """
    notes = []
    for host, us in sorted(host_coalescing(rows).items()):
        p50s = [_pair_p50(p) for p in measured if p.src == host]
        p50s = [v for v in p50s if v]
        if not p50s or us <= 0:
            continue
        best = min(p50s)
        if us * 100.0 / best >= floor_pct:
            notes.append(
                "rx-usecs is %dus on %s and its fastest pair p50 is %s, so "
                "that number is the card's coalescing timer rather than the "
                "path.  `ethtool -C <iface> rx-usecs 0` on %s before reading "
                "latency from this run -- and put it back afterwards, since "
                "coalescing is there to buy throughput."
                % (us, host, fmt_us(best), host))
    return notes


def _wrap_text(text, indent, width=76):
    """Fold a finding onto the report's width.

    Written here rather than taken from why_slow's _wrap: that one is a
    declared verbatim copy in three modules and adding a fourth would mean
    holding this file to it forever for one paragraph of output.
    """
    words, lines, cur = text.split(), [], ""
    for w in words:
        if cur and len(cur) + 1 + len(w) > width - indent:
            lines.append(cur)
            cur = w
        else:
            cur = (cur + " " + w) if cur else w
    if cur:
        lines.append(cur)
    return ("\n" + " " * indent).join(lines)


def _ratio(idle, loaded):
    """How much worse, or None when there is nothing to compare.

    Guarded against a zero idle figure rather than allowed to divide by
    it: a pair whose idle p99 rounded to zero would otherwise report an
    infinite regression and lead the report.
    """
    if idle is None or loaded is None or idle <= 0:
        return None
    return loaded / idle


def render_under_load(recs, factor, split_ts, end_ts=None):
    """The idle-versus-loaded section, and the finding it carries.

    This is the measurement the rest of the toolchain does not have.
    iperf_orchestrator says what the link carried and netmesh says what it
    costs when idle; neither says what the carrying did to the latency,
    and that is the number everything else sharing the path actually
    experiences.
    """
    def clock(t):
        return time.strftime("%H:%M:%S", time.localtime(t))
    head = "  UNDER LOAD   idle -> loaded, split at %s" % clock(split_ts)
    # Say what was done to the data: the rows that span an edge of the
    # load are on neither side, so a reader can find where they went.
    note = "(the interval spanning the split is on neither side)"
    if end_ts is not None:
        head += ", load ended %s" % clock(end_ts)
        note = ("(intervals spanning either edge, and any after the end, "
                "are on neither side)")
    lines = ["", head, "               " + note, ""]
    worst = None
    for r in sorted(recs, key=lambda x: -(_ratio(x["idle_p99"],
                                                 x["load_p99"]) or 0)):
        r99 = _ratio(r["idle_p99"], r["load_p99"])
        r50 = _ratio(r["idle_p50"], r["load_p50"])
        lines.append("    %-24s p50 %8s -> %-8s %-7s p99 %8s -> %-8s %s"
                     % ("%s -> %s" % (r["src"], r["dst"]),
                        fmt_us(r["idle_p50"]), fmt_us(r["load_p50"]),
                        ("(%.0fx)" % r50) if r50 else "",
                        fmt_us(r["idle_p99"]), fmt_us(r["load_p99"]),
                        ("(%.0fx)" % r99) if r99 else ""))
        if r99 and (worst is None or r99 > worst[0]):
            worst = (r99, r)

    findings = []
    if worst and worst[0] >= factor:
        r99, r = worst
        findings.append(
            "Latency under load rose %.0fx on %s -> %s: p99 %s idle, %s "
            "loaded.  That is the queue in front of the bottleneck "
            "filling up.  The throughput number is real, and this is what "
            "everything else sharing the path paid for it -- an "
            "interactive session over this link is %s of lag per round "
            "trip while the test runs."
            % (r99, r["src"], r["dst"], fmt_us(r["idle_p99"]),
               fmt_us(r["load_p99"]), fmt_us(r["load_p99"])))

    lost = [r for r in recs
            if r["load_loss"] is not None and r["idle_loss"] is not None
            and r["load_loss"] - r["idle_loss"] >= 1.0]
    if lost:
        w = max(lost, key=lambda r: r["load_loss"] - r["idle_loss"])
        findings.append(
            "Loss appeared under load on %s -> %s: %.2f%% idle, %.2f%% "
            "loaded.  A path that only drops when busy is a queue running "
            "out, not a broken link, and it will not reproduce on an idle "
            "check."
            % (w["src"], w["dst"], w["idle_loss"], w["load_loss"]))

    if not findings:
        findings.append(
            "Latency held up under load: nothing rose by %.0fx or more, "
            "and no pair started dropping.  The link carried the traffic "
            "without filling a queue in front of it." % factor)
    return lines, findings


def render_path_spread(recs, factor, top=5, loss_gap=1.0):
    """The per-flow section, and the finding it carries.

    This is the fault nothing else in the package can see.  Every other
    measurement here takes one path through the fabric, so a single sick
    member of a bundle is hit or missed by luck: some flows slow, most
    fine, every retest disagreeing with the last, and the switch counters
    looking healthy because the other members are.
    """
    usable = [r for r in recs if r["buckets"]]
    thin = [r for r in recs if not r["buckets"]]
    lines = ["", "  PATH SPREAD  source-port buckets per pair, "
                 "widest spread first", ""]
    for r in usable[:top]:
        slow, med = r["slowest"], r["median_p50"]
        tail = ""
        if r["ratio"]:
            tail = "  slowest :%s %s (%.1fx)" % (slow.port,
                                                 fmt_us(slow.p50.mean),
                                                 r["ratio"])
        lossy = r["lossiest"]
        if (lossy.loss_pct or 0.0) >= 0.005:
            tail += "  loss %.2f%%" % lossy.loss_pct
        lines.append("    %-22s %d flows  median p50 %-8s%s"
                     % ("%s -> %s" % (r["src"], r["dst"]),
                        len(r["buckets"]), fmt_us(med), tail))
    if thin:
        lines.append("")
        lines.append("    %d pair(s) had fewer than two flows with %d replies "
                     "each: not compared." % (len(thin), FLOW_MIN_SAMPLES))

    findings = []
    worst = usable[0] if usable else None
    if worst and worst["ratio"] and worst["ratio"] >= factor:
        slow = worst["slowest"]
        findings.append(
            "One path through the fabric is %.1fx slower than the rest on "
            "%s -> %s: source port %s sees p50 %s where the median flow "
            "sees %s.  Same pair, same interval, same probe -- only the "
            "5-tuple differs, so what differs is which member of a LAG or "
            "ECMP bundle the traffic hashes onto.  That is why this fault "
            "will not reproduce: a test that happens to hash onto a "
            "healthy member finds nothing.  Check the member counters on "
            "the bundle out of %s rather than the link as a whole."
            % (worst["ratio"], worst["src"], worst["dst"], slow.port,
               fmt_us(slow.p50.mean), fmt_us(worst["median_p50"]),
               worst["src"]))

    lossy = [r for r in usable
             if r["loss_gap"] is not None and r["loss_gap"] >= loss_gap]
    if lossy:
        w = max(lossy, key=lambda r: r["loss_gap"])
        findings.append(
            "Loss is confined to one path on %s -> %s: source port %s "
            "dropped %.2f%% while the median flow dropped %.2f%%.  Loss "
            "that only one member of a bundle shows is that member, not "
            "the path -- and an overall loss figure averages it away to "
            "something small enough to ignore."
            % (w["src"], w["dst"], w["lossiest"].port,
               w["lossiest"].loss_pct or 0.0,
               (w["lossiest"].loss_pct or 0.0) - w["loss_gap"]))

    if not findings:
        if usable:
            findings.append(
                "Every flow agrees: no pair had one source port more than "
                "%.1fx the median, and no port dropped on its own.  Either "
                "the paths are healthy or there is only one of them -- a "
                "single-link path spreads nowhere, and that is not a fault."
                % factor)
        else:
            findings.append(
                "No pair had two flows with %d replies each, so nothing "
                "was compared.  The rate is split across the buckets, so "
                "raise --pps or --for, or ask for fewer flows."
                % FLOW_MIN_SAMPLES)
    return lines, findings


def diagnose(pairs, bad, addrs=None):
    """Three cheap rules.  Nothing cleverer than this in v1 -- a wrong
    confident diagnosis is worse than none.

    ADDRS is the mesh's name -> address, which is what the third rule
    groups hosts by; with no mesh it cannot fire."""
    if not bad:
        return []
    out = []
    srcs = set(p.src for p in bad)
    dsts = set(p.dst for p in bad)
    healthy = [p for p in pairs.values() if p not in bad]

    if len(srcs) == 1:
        s = srcs.pop()
        inbound_ok = any(p.dst == s for p in healthy)
        line = ("Every slow pair starts at %s, so this is %s's egress or its "
                "first hop, not the fabric." % (s, s))
        if inbound_ok:
            line += "  Traffic *into* %s is fine, which narrows it further." % s
        out.append(line)
    elif len(dsts) == 1:
        d = dsts.pop()
        out.append("Every slow pair ends at %s, so this is %s's ingress -- "
                   "check its NIC, its receive queues and its CPU." % (d, d))
    else:
        between = _groups_between(bad, healthy, addrs or {})
        if between:
            out.append("The slow pairs all cross between %s and %s, while "
                       "the pairs inside each are fine, so the path between "
                       "them is the suspect, not any one machine."
                       % between)
        else:
            out.append("The slow pairs do not share a single source or "
                       "destination, so this looks like the fabric rather "
                       "than one host.")
    return out


def _subnet(host, addrs):
    """The /24 a host's mesh address is in, as '10.0.1.x', or None.

    This used to return the host's own name, so no two hosts were ever in
    one group and the rule below could never fire.  The mesh carries the
    addresses and not the netmask, so a /24 is the guess: the usual size
    of a rack's or a VLAN's block, and said in the finding, so a reader
    whose groups are cut differently can see what was grouped."""
    addr = addrs.get(host, "")
    if not _is_ipv4(addr):
        return None
    return "%s.x" % addr.rsplit(".", 1)[0]


def _groups_between(bad, healthy, addrs):
    """(group, group) when every slow pair runs between the same two
    groups of hosts -- either way -- and a healthy pair inside one of them
    shows the hosts themselves are fine; else None.  A host with no
    numeric address in the mesh puts it out of reach."""
    crossings = set()
    for p in bad:
        a, b = _subnet(p.src, addrs), _subnet(p.dst, addrs)
        if a is None or b is None or a == b:
            return None
        crossings.add(frozenset((a, b)))
    if len(crossings) != 1:
        return None
    groups = sorted(crossings.pop())
    inside = [p for p in healthy if p.sent
              and _subnet(p.src, addrs) == _subnet(p.dst, addrs)
              and _subnet(p.src, addrs) in groups]
    return tuple(groups) if inside else None


def _next_steps(args):
    """The two places to look once the idle network is cleared."""
    out = ["      why-slow                       (on the slow host: is it "
           "the box?)",
           "      %s run --baseline 20 -- CMD  (latency while CMD loads "
           "the path)" % PROG]
    if getattr(args, "reports_temp", None) is not None and \
            not getattr(args, "keep_mesh", None):
        # check's mesh is deleted with its temp directory; run needs one.
        out.append("      (check --keep-mesh mesh.csv keeps this mesh for "
                   "run)")
    return out


def cmd_summarize(args, mesh=None, fleet=None):
    mesh = mesh or (load_mesh(args.mesh) if os.path.isfile(args.mesh) else None)
    uncollected = 0
    if not args.no_collect and mesh is not None:
        fleet = fleet or Fleet(mesh, args)
        # Held rather than acted on: a summary of the hosts that did answer
        # is still worth printing, but it is a summary of a partial fleet
        # and must not go out under a clean exit status.
        uncollected = cmd_collect(args, mesh, fleet, quiet=True)
        if fleet.dry_run:
            log("[%s] dry run: nothing was collected, so there is nothing "
                "to summarize" % PROG)
            return 0

    rows = read_reports(args.reports)
    if not rows:
        # check's reports are in a directory of its own that is gone by
        # the time anyone reads this, so it is not named.
        die("no rows in %s -- did the agents run?"
            % ("the reports collected" if getattr(args, "reports_temp", False)
               else args.reports), 1)
    # Only the span every agent was running: the seconds while the fleet
    # came up and went down are not the network.  The header says how long
    # the longest report runs, by its own host's clock -- from one host's
    # first stamp to another's last would add however far apart their
    # clocks are -- and the notes under it say what was left out.
    rows, trim, spans, (pairs, hosts, cpu) = steady_pairs(rows)
    if not pairs:
        die("reports contain no probe rows", 1)

    udp = [p for p in pairs.values() if p.probe != "ping" and p.sent]
    pings = [p for p in pairs.values() if p.probe == "ping" and p.sent]
    measured = udp + pings

    # The headline is the median of pair p50s, not a mean of means: one
    # sick pair must neither move the headline nor hide inside it.
    med = Agg()
    for p in measured:
        med.add(_pair_p50(p), keep=True)
    jit = Agg()
    for p in measured:
        jit.add(p.jitter.mean, keep=True)

    sent = sum(p.sent for p in measured)
    recv = sum(p.recv for p in measured)
    fwd_known = [p for p in udp if p.fwd_loss_pct is not None]
    fwd_sent = sum(p.split_sent for p in fwd_known)
    fwd_seen = sum(p.rx_recv for p in fwd_known)
    fwd_back = sum(p.split_recv for p in fwd_known)

    worst = sorted(measured, key=lambda p: p.rank(), reverse=True)
    dur = ""
    if spans:
        dur = fmt_secs(max(max(hi - lo for lo, hi in spans.values()), 1))

    log("")
    log("%s summarize -- %d hosts, %d measured pairs, reports span %s"
        % (PROG, len(hosts), len(measured), dur or "one interval"))
    if trim_note(trim):
        log("(%s)" % trim_note(trim))
    for note in trim_caveats(trim):
        log("  %s" % _wrap_text(note, 2))
    log("")
    hi = max((_pair_p50(p) or 0) for p in measured) if measured else 0
    log("  BASELINE   p50 %s across all pairs   worst pair p50 %s"
        % (fmt_us(med.median()), fmt_us(hi)))
    log("  JITTER     median %s                 worst pair %s"
        % (fmt_us(jit.median()), fmt_us(jit.max)))
    if fwd_known:
        log("  LOSS       %.2f%% overall  (%.2f%% forward, %.2f%% on the way back)"
            % (loss_of(sent, recv), loss_of(fwd_sent, fwd_seen),
               loss_of(fwd_seen, fwd_back)))
    else:
        log("  LOSS       %.2f%% overall" % loss_of(sent, recv))
    unsplit = [p for p in udp if p.clock_split]
    if unsplit:
        log("             %s" % _wrap_text(
            "No forward/return split for %s: the far end counted fewer "
            "probes arriving than came back, which only clocks that "
            "disagree can produce -- the split lines the two ends' rows up "
            "by their stamps.  `skew` checks the clocks."
            % plural(len(unsplit), "pair"), 13))
    mtus = [p for p in udp if p.path_mtu]
    if mtus:
        black = [p for p in udp if p.mtu_state == "blackhole"]
        top = max(p.path_mtu for p in mtus)
        at_top = sum(1 for p in mtus if p.path_mtu == top)
        line = "  PATH MTU   %d on %d of %d pairs" % (top, at_top, len(mtus))
        if len(mtus) - at_top:
            line += "; %d lower" % (len(mtus) - at_top)
        if black:
            line += "; %d BLACKHOLE" % len(black)
        log(line)
    if cpu.n and (cpu.max or 0) >= 80:
        log("  AGENT CPU  %.0f%% peak -- the tool is near a full core, so treat "
            "these numbers with suspicion" % cpu.max)

    # Worst pairs.
    log("")
    log("  WORST PAIRS (of %d, by loss, then p99)" % len(measured))
    for p in worst[:args.top]:
        loss = p.loss_pct or 0.0
        extra = ""
        if p.fwd_loss_pct is not None and loss > 0.005:
            extra = " (fwd %.1f%%)" % p.fwd_loss_pct
        log("    %-12s -> %-12s p50 %-8s p99 %-8s jitter %-8s loss %.2f%%%s%s"
            % (p.src, p.dst, fmt_us(_pair_p50(p)),
               fmt_us(p.p99.mean if p.p99.n else None),
               fmt_us(p.jitter.mean), loss, extra,
               "  [ping]" if p.probe == "ping" else ""))

    # Asymmetry.
    asym = []
    for (s, d), p in pairs.items():
        q = pairs.get((d, s))
        if not q or q.probe == "ping" or p.probe == "ping":
            continue
        a, b = _pair_p50(p), _pair_p50(q)
        if a is None or b is None or s > d:
            continue
        lo = min(a, b)
        if abs(a - b) >= max(args.asym_us, lo * args.asym_pct / 100.0):
            asym.append((abs(a - b), p if a > b else q, q if a > b else p))
    if asym:
        log("")
        log("  ASYMMETRY")
        # Keyed, not sorted on the tuples themselves.  Two pairs can tie
        # on delta -- which is not exotic: the p50s are rounded to whole
        # microseconds -- and the tuple comparison then falls through to
        # element 1, where it meets two PairStat objects that have no
        # ordering and raises TypeError.  Ties break on the slow leg's
        # names so the order is also stable between runs.
        for delta, slow, fast in sorted(
                asym, key=lambda t: (-t[0], t[1].src, t[1].dst))[:args.top]:
            ratio = (_pair_p50(slow) / _pair_p50(fast)) if _pair_p50(fast) else 0
            log("    %s -> %s is %s slower than %s -> %s (%.1fx)"
                % (slow.src, slow.dst, fmt_us(delta), fast.src, fast.dst, ratio))
            log("      -- the return path is fine, so look at %s's egress "
                "queueing, not the fabric" % slow.src)

    black = [p for p in udp if p.mtu_state == "blackhole"]
    if black:
        log("")
        log("  PATH MTU")
        for p in black:
            log("    %s -> %s  BLACKHOLE above %d bytes: small packets get "
                "through, large ones vanish and nothing reports back."
                % (p.src, p.dst, p.path_mtu or 1500))
            log("      Applications hang on big transfers and work fine on "
                "small ones.  Check for a tunnel or a firewall dropping ICMP.")

    if pings:
        log("")
        log("  ONE-SIDED (ping only -- no receiver-side truth)")
        for p in sorted(pings, key=lambda x: x.rank(),
                        reverse=True)[:args.top]:
            log("    %-12s -> %-12s avg %-8s max %-8s loss %.2f%%"
                % (p.src, p.dst, fmt_us(p.avg.mean), fmt_us(p.mx.max),
                   p.loss_pct or 0.0))

    # What to do next.
    threshold = args.slow_us
    bad = [p for p in measured
           if (_pair_p50(p) or 0) >= threshold or (p.loss_pct or 0) >= 0.5]
    log("")
    log("  WHAT TO DO NEXT")
    if not bad and not black:
        log("    Every pair is under %s with no meaningful loss: the network "
            "is not your problem." % fmt_us(threshold))
        # Only commands this package or the box itself has: a step naming a
        # tool that is not installed is a dead end at the moment it is read.
        log("    If something is still slow, look at the host, then at what "
            "load does:")
        for line in _next_steps(args):
            log(line)
    else:
        for line in diagnose(pairs, bad,
                             mesh.addrs if mesh is not None else None):
            log("    %s" % line)
        if bad:
            w = bad[0] if len(bad) == 1 else max(bad, key=lambda p: p.rank())
            other = next((p for p in measured if p.src == w.src and p is not w),
                         None)
            if other is not None:
                log("      %s paths --compare %s:%s %s:%s"
                    % (PROG, w.src, w.dst, other.src, other.dst))
            else:
                log("      %s paths --worst 3" % PROG)
        log("    If the paths come back clean, the idle network is not the "
            "bottleneck:")
        for line in _next_steps(args):
            log(line)
    log("")

    for note in coalescing_notes(rows, measured):
        log("  %s   %s" % ("MEASUREMENT", _wrap_text(note, 17)))
        log("")

    split = getattr(args, "load_split", None)
    load_end = getattr(args, "load_end", None)
    if split:
        recs = under_load(rows, int(split), load_end)
        if recs is None:
            log("  UNDER LOAD   nothing to compare: the split at %s leaves "
                "one side of it empty" % int(split))
            log("")
        else:
            lines, findings = render_under_load(
                recs, getattr(args, "bloat_factor", 4.0), int(split),
                load_end)
            for line in lines:
                log(line)
            log("")
            for f in findings:
                log("    %s" % _wrap_text(f, 4))
            log("")

    # After under_load, which says a pair got slower: this says where.
    if split:
        placed = locate_queue(rows, int(split),
                              getattr(args, "bloat_factor", 4.0) / 2.0,
                              load_end)
        if placed:
            for line in render_queue_at_hop(placed, args.top):
                log(line)
            log("")

    # Before the performance sections: a window that spans two paths is a
    # reason to distrust the numbers above, so it has to be read first.
    moved = path_changes(rows)
    if moved:
        for line in render_path_change(moved, args.top):
            log(line)
        log("")

    spread = flow_spread(rows)
    if spread:
        factor = getattr(args, "flow_factor", 3.0)
        lines, findings = render_path_spread(spread, factor, args.top)
        for line in lines:
            log(line)
        log("")
        for f in findings:
            log("    %s" % _wrap_text(f, 4))
        worst = spread[0]
        if split and worst["buckets"] and (worst["ratio"] or 0) >= factor:
            extra = spread_under_load(rows, int(split), worst["src"],
                                      worst["dst"], factor, load_end)
            if extra:
                log("    %s" % _wrap_text(extra, 4))
        log("")

    if args.grid:
        _write_grids(args.grid, pairs, hosts)
        log("[%s] grids written to %s/" % (PROG, args.grid))
    if getattr(args, "overlay", None):
        with _WriteGuard(args.overlay) as wg:
            n = write_overlay(wg.target, measured, hosts,
                              getattr(args, "overlay_run", None))
        log("[%s] overlay written to %s: %d sample(s) on %d host(s)"
            % (PROG, args.overlay, n, len(hosts)))
    if args.json:
        _emit_json(measured, med, jit, sent, recv, black, trim)
    return 1 if uncollected else 0


# The floor plan: the Datacenter Layout Viewer's results format, the one
# `iperf-orchestrator export-overlay`, `mx export`, `tx export` and
# `reckon --overlay` already write, so a mesh's latency paints beside their
# throughput with no importer.  One line per sample, `!test` lines first to
# say what each overlay is; every name starts netmesh_, so one file can hold
# all of them.  Per host, out (as the source) and in (as the destination);
# per pair, on the source with peer= the destination.

OVERLAY_TESTS = [
    ("rtt_p50_out", 'unit=us\thigher=bad\tagg=median\tdecimals=0\t'
                    'short=RTT\tlabel="Median round trip to its peers"'),
    ("rtt_p50_in", 'unit=us\thigher=bad\tagg=median\tdecimals=0\t'
                   'short=RTTin\tlabel="Median round trip from its peers"'),
    ("rtt_p99_out", 'unit=us\thigher=bad\tagg=max\tdecimals=0\t'
                    'short=P99\tlabel="Worst p99 round trip to a peer"'),
    ("jitter_out", 'unit=us\thigher=bad\tagg=median\tdecimals=0\t'
                   'short=JIT\tlabel="Median jitter to its peers"'),
    ("loss_out", 'unit=%\thigher=bad\tagg=max\tdecimals=2\t'
                 'short=LOSS\tlabel="Probes lost to its peers"'),
    ("loss_in", 'unit=%\thigher=bad\tagg=max\tdecimals=2\t'
                'short=LOSSin\tlabel="Probes lost from its peers"'),
    ("path_mtu", 'unit=bytes\thigher=good\tagg=min\tdecimals=0\t'
                 'short=MTU\tlabel="Smallest path MTU to a peer"'),
    ("peer_rtt_p50", 'unit=us\thigher=bad\tagg=median\tdecimals=0\t'
                     'short=RTT\tlabel="Median round trip, one peer"'),
    ("peer_loss", 'unit=%\thigher=bad\tagg=max\tdecimals=2\t'
                  'short=LOSS\tlabel="Probes lost, one peer"'),
]


def _overlay_value(v):
    v = str(v)
    if re.search(r'[\s,"\']', v):
        return '"%s"' % v.replace('"', "'")
    return v


def _median(values):
    vals = sorted(v for v in values if v is not None)
    if not vals:
        return None
    mid = len(vals) // 2
    return vals[mid] if len(vals) % 2 else (vals[mid - 1] + vals[mid]) / 2.0


def write_overlay(path, measured, hosts, run_label=None):
    """Write the overlay file; return how many samples it holds."""
    lines = ["# netmesh %s -- round trip, jitter, loss and path MTU per host "
             "and per pair" % VERSION,
             "# %d hosts, %d measured pairs" % (len(hosts), len(measured))]
    for name, meta in OVERLAY_TESTS:
        lines.append("!test\tnetmesh_%s\t%s" % (name, meta))
    extra = ("\trun=%s" % _overlay_value(run_label)) if run_label else ""
    count = [0]

    def sample(test, target, value, **meta):
        if value is None:
            return
        bits = "".join("\t%s=%s" % (k, _overlay_value(v))
                       for k, v in sorted(meta.items()) if v not in (None, ""))
        lines.append("netmesh_%s\t%s\t%s%s%s" % (test, target, value, bits,
                                                  extra))
        count[0] += 1

    def num(v, dec):
        return None if v is None else "%.*f" % (dec, v)

    for h in hosts:
        out = [p for p in measured if p.src == h]
        inn = [p for p in measured if p.dst == h]
        sample("rtt_p50_out", h, num(_median(_pair_p50(p) for p in out), 0),
               peers=len(out) or None)
        sample("rtt_p50_in", h, num(_median(_pair_p50(p) for p in inn), 0),
               peers=len(inn) or None)
        p99 = [p.p99.mean for p in out if p.p99.n]
        sample("rtt_p99_out", h, num(max(p99) if p99 else None, 0))
        sample("jitter_out", h, num(_median(p.jitter.mean for p in out
                                            if p.jitter.n), 0))
        for test, group in (("loss_out", out), ("loss_in", inn)):
            sent = sum(p.sent for p in group)
            if sent:
                sample(test, h, "%.2f" % loss_of(sent,
                                                 sum(p.recv for p in group)))
        mtus = [p.path_mtu for p in out if p.path_mtu]
        sample("path_mtu", h, min(mtus) if mtus else None)
    for p in sorted(measured, key=lambda q: (q.src, q.dst)):
        probe = "ping" if p.probe == "ping" else None
        sample("peer_rtt_p50", p.src, num(_pair_p50(p), 0), peer=p.dst,
               probe=probe)
        if p.loss_pct is not None:
            sample("peer_loss", p.src, "%.2f" % p.loss_pct, peer=p.dst,
                   probe=probe)
    with io.open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    return count[0]


def _write_grids(outdir, pairs, hosts):
    os.makedirs(outdir, exist_ok=True)

    def grid(name, fn):
        path = os.path.join(outdir, name)
        with io.open(path, "w", newline="", encoding="utf-8") as f:
            w = csv.writer(f, lineterminator="\n")
            w.writerow(["src\\dst"] + hosts)
            for s in hosts:
                row = [s]
                for d in hosts:
                    p = pairs.get((s, d))
                    v = fn(p) if p else None
                    row.append("" if v is None else v)
                w.writerow(row)

    grid("rtt_p50_grid.csv",
         lambda p: None if _pair_p50(p) is None else "%.0f" % _pair_p50(p))
    grid("rtt_p99_grid.csv",
         lambda p: "%.0f" % p.p99.mean if p.p99.n else None)
    grid("jitter_grid.csv",
         lambda p: "%.0f" % p.jitter.mean if p.jitter.n else None)
    grid("loss_grid.csv",
         lambda p: "%.3f" % p.loss_pct if p.loss_pct is not None else None)
    grid("mtu_grid.csv", lambda p: p.path_mtu)

    # Antisymmetric by construction: a positive band across one row is that
    # host's outbound path being slower than its inbound.
    def asym(p):
        q = pairs.get((p.dst, p.src))
        a, b = _pair_p50(p), (_pair_p50(q) if q else None)
        if a is None or b is None:
            return None
        return "%.0f" % (a - b)

    grid("asym_grid.csv", asym)


def _emit_json(measured, med, jit, sent, recv, black, trim=None):
    import json
    out = {
        "pairs": len(measured),
        "p50_median_us": med.median(),
        "p50_worst_us": med.max,
        "jitter_median_us": jit.median(),
        "loss_pct": loss_of(sent, recv),
        # What the numbers are of: the stamps of the first and last rows
        # counted, and the seconds left out either side while the fleet
        # started and stopped -- the most any host left out, each on its
        # own clock -- then the same for each host, how the hosts were
        # placed against each other ("sequence": by the probes; "clock":
        # by the stamps, for reports with no sequence numbers), and the
        # hosts with nothing left to count.  null when every row was
        # counted, and window_notes then says why.
        "window": None if not trim or trim["whole"] else {
            "first_row_ts": trim["first"], "last_row_ts": trim["last"],
            "left_out_start_s": trim["left_out_start"],
            "left_out_stop_s": trim["left_out_stop"],
            "placed_by": trim["by"],
            "hosts": dict(
                (h, None if v is None else {
                    "first_row_ts": v["first"], "last_row_ts": v["last"],
                    "left_out_start_s": v["left_out_start"],
                    "left_out_stop_s": v["left_out_stop"]})
                for h, v in trim["hosts"].items()),
            "hosts_left_out": list(trim["without"]),
        },
        # Where the window could not be placed as it should be, in the
        # report's words: [] when nothing needs saying.
        "window_notes": trim_caveats(trim),
        "blackhole_pairs": [[p.src, p.dst] for p in black],
        "detail": [
            {"src": p.src, "dst": p.dst, "probe": p.probe,
             "sent": p.sent, "recv": p.recv,
             "loss_pct": p.loss_pct,
             "fwd_loss_pct": p.fwd_loss_pct,
             "p50_us": _pair_p50(p),
             "p99_us": p.p99.mean if p.p99.n else None,
             "jitter_us": p.jitter.mean,
             "path_mtu": p.path_mtu, "mtu_state": p.mtu_state}
            for p in measured
        ],
    }
    sys.stdout.write(json.dumps(out, indent=2, sort_keys=True) + "\n")


# ---------------------------------------------------------------------------
# Verbs: run / check
# ---------------------------------------------------------------------------

EXIT_HUNG_UP = 129          # 128 + SIGHUP
EXIT_INTERRUPTED = 130      # 128 + SIGINT
EXIT_TERMINATED = 143       # 128 + SIGTERM


class _Terminated(KeyboardInterrupt):
    """A SIGTERM, raised where a Ctrl-C would be.

    A KeyboardInterrupt, so that everything a verb does about a Ctrl-C it
    does about a SIGTERM as well; a class of its own, so that main() can
    say which it was and exit 143 rather than 130.
    """
    word = "terminated"
    status = EXIT_TERMINATED


class _HungUp(_Terminated):
    """A SIGHUP, likewise: the terminal was closed, or the ssh session
    netmesh was run in dropped.  Exit 129."""
    word = "hung up"
    status = EXIT_HUNG_UP


class _ReaderGone(_Terminated):
    """Standard output closed while a verb was at work: no signal, but
    stopped and tidied up after like one.  Nobody is left to tell, and
    it is not an error: exit 0, as every tool here does for `| head`."""
    word = "the reader has gone"
    status = 0


def _stop_word(exc):
    """What a verb says it was stopped by: `interrupted` for a Ctrl-C,
    `terminated` for a SIGTERM, `hung up` for a SIGHUP."""
    return getattr(exc, "word", "interrupted")


def _signals_as_interrupt():
    """Have a SIGTERM and a SIGHUP tidy up as a Ctrl-C does, for the verbs
    with something of their own to stop: selftest, check and run.

    With no handler either ended the process there and then.  SIGTERM is
    what `timeout`, `kill` and a supervisor send first, SIGHUP what a
    closed terminal or a dropped ssh session sends: selftest's agents
    probed on, check cleaned no host, run stopped no agent.

    A SIGHUP that was being ignored when netmesh started stays ignored:
    that is `nohup netmesh ...`, asking for exactly this run to outlive
    its terminal.
    """
    def _term(_signum, _frame):
        raise _Terminated()

    # Asked now, while the terminal is there to answer: one that has hung
    # up no longer says it is a terminal.
    terminals = []
    for fd in (1, 2):
        try:
            if os.isatty(fd):
                terminals.append(fd)
        except OSError:
            pass

    def _hup(_signum, _frame):
        _HUNG_UP[0] = True
        # A terminal that has gone takes no more writes, and Python turns
        # the failed flush at exit into status 120 over our own.  Output
        # that goes to a file or a pipe is left where it is.
        try:
            null = os.open(os.devnull, os.O_WRONLY)
            for fd in terminals:
                os.dup2(null, fd)
            os.close(null)
        except OSError:
            pass
        raise _HungUp()

    for name, handler in (("SIGTERM", _term), ("SIGHUP", _hup)):
        sig = getattr(signal, name, None)
        if sig is None:
            continue
        try:
            if name == "SIGHUP" and signal.getsignal(sig) == signal.SIG_IGN:
                continue
            signal.signal(sig, handler)
        except (OSError, ValueError, RuntimeError):
            # Not the main thread, or no such signal here: the default
            # handler stays, and the signal ends the run as it always did.
            pass


def _proc_stat(pid):
    """(parent pid, start time, state) of a process, from /proc/PID/stat,
    or None if it has gone or there is no /proc to ask."""
    try:
        with io.open("/proc/%d/stat" % pid, "rb") as f:
            data = f.read().decode("ascii", "replace")
    except (IOError, OSError):
        return None
    # The command name, in brackets, may itself hold spaces and brackets:
    # the fields that matter come after the last one.
    rest = data[data.rfind(")") + 1:].split()
    try:
        return int(rest[1]), rest[19], rest[0]
    except (IndexError, ValueError):
        return None


def _descendants(pid):
    """Every process descended from `pid` and still running, nearest
    first, each as (pid, start time): the start time is what tells a
    process from a later one given the same number.  Empty where there is
    no /proc."""
    try:
        names = os.listdir("/proc")
    except OSError:
        return []
    children = {}
    for name in names:
        if not name.isdigit():
            continue
        stat = _proc_stat(int(name))
        if stat is None or stat[2] == "Z":
            continue
        children.setdefault(stat[0], []).append((int(name), stat[1]))
    found, queue = [], [pid]
    while queue:
        for item in children.get(queue.pop(0), ()):
            found.append(item)
            queue.append(item[0])
    return found


def _still_running(procs):
    """Those of `procs`, (pid, start time) pairs, that are the same
    processes still: not gone, not a zombie, not a pid used again."""
    live = []
    for pid, started in procs:
        stat = _proc_stat(pid)
        if stat is not None and stat[1] == started and stat[2] != "Z":
            live.append((pid, started))
    return live


def _signal_procs(procs, sig):
    for pid, _started in _still_running(procs):
        try:
            os.kill(pid, sig)
        except OSError:
            pass


def _stop_load(child):
    """Stop the command `run -- CMD` started, if it has not finished, and
    what it started.

    A Ctrl-C at a terminal reaches CMD as well, since it shares the
    process group.  A signal sent to this process alone (`kill -INT`, a
    supervisor) reaches nobody else, and CMD used to run on after `run`
    had summarized, stopped the agents and gone.  SIGTERM first; SIGKILL
    for one that has not gone a few seconds later.

    CMD is often a script, and stopping the shell left the load it had
    started running.  So the processes descended from CMD are found, in
    /proc, before CMD is told to stop -- once it has gone they are
    nobody's children -- and are sent the same two signals.  CMD keeps
    netmesh's process group and terminal: a group or session of its own
    would take a Ctrl-C, and a sudo or ssh prompt, away from it.
    """
    if child is None or child.poll() is not None:
        return
    below = _descendants(child.pid)
    try:
        child.terminate()
    except OSError:
        pass
    _signal_procs(below, signal.SIGTERM)
    deadline = time.monotonic() + 5.0
    try:
        child.wait(timeout=5.0)
    except subprocess.TimeoutExpired:
        try:
            child.kill()
        except OSError:
            pass
        child.wait()
    while _still_running(below) and time.monotonic() < deadline:
        time.sleep(0.1)
    _signal_procs(below, signal.SIGKILL)


def cmd_run(args, mesh=None, fleet=None):
    _signals_as_interrupt()
    mesh = mesh or load_mesh(args.mesh)
    fleet = fleet or Fleet(mesh, args)
    load_cmd = [c for c in (getattr(args, "cmd", None) or []) if c != "--"]
    baseline = getattr(args, "baseline", 0.0) or 0.0

    # With a baseline, or a command whose length is not known in advance,
    # the agents must not stop partway: an explicit --duration is honoured,
    # otherwise they run until `stop` says so.
    if baseline or load_cmd:
        args.duration = args.duration or 0.0
    else:
        args.duration = args.duration or args.for_secs
    # Nothing is this run's until the deploy says so: an interrupt before
    # it has reached a host must not stop another run's agents there.
    fleet.deployed = set()
    try:
        rc = cmd_start(args, mesh, fleet)
    except KeyboardInterrupt as exc:
        # Stopped while deploying or starting.  The agents already started
        # run until `stop` says so under `-- CMD` or --baseline, and there
        # is nothing measured to summarize: stop them, and leave by the
        # signal as before.
        log("[%s] %s -- stopping the agents already started"
            % (PROG, _stop_word(exc)))
        cmd_stop(args, mesh, fleet)
        raise
    if rc and not args.keep_going:
        return rc

    if fleet.dry_run:
        # Nothing is probing: no window to hold open, and no load to run
        # against it.  Say what would happen, then print the commands the
        # collect and the stop would send.
        if baseline:
            log("[%s] dry run: would probe idle for %s"
                % (PROG, fmt_secs(baseline)))
        if load_cmd:
            log("[%s] dry run: would run, probing all the while: %s"
                % (PROG, " ".join(shlex.quote(c) for c in load_cmd)))
        else:
            log("[%s] dry run: would probe for %s"
                % (PROG, fmt_secs(args.for_secs)))
        cmd_summarize(args, mesh, fleet)
        return cmd_stop(args, mesh, fleet)

    split = None
    child = None
    try:
        if baseline:
            log("[%s] idle baseline for %s" % (PROG, fmt_secs(baseline)))
            time.sleep(baseline)
            # Taken after the idle window and before the load.  The
            # interval each agent is in at this moment spans both, so
            # split_at_load counts it on neither side.
            split = int(time.time())
        if load_cmd:
            log("[%s] probing while: %s" % (PROG, " ".join(load_cmd)))
            try:
                # With --json, stdout is the summary document's alone, so
                # what the load prints goes where the report does.
                child = subprocess.Popen(
                    load_cmd,
                    stdout=(sys.stderr.fileno()
                            if _LOG_STREAM[0] is sys.stderr else None))
            except OSError as exc:
                cmd_stop(args, mesh, fleet)
                die("cannot run %s: %s" % (load_cmd[0], exc))
            child.wait()
            # The agents keep probing until the reports are collected, and
            # what they measure after this is an idle path again: the
            # loaded window ends here, not at collection.
            args.load_end = int(time.time())
        else:
            log("[%s] probing for %s" % (PROG, fmt_secs(args.for_secs)))
            time.sleep(args.for_secs + 1.0)
    except KeyboardInterrupt as exc:
        log("[%s] %s -- summarizing what we have" % (PROG, _stop_word(exc)))
        # The load first: left running, it would outlive this run and
        # load the path under whatever is measured next.
        _stop_load(child)
        if load_cmd and split is not None:
            args.load_end = int(time.time())

    if split is not None:
        args.load_split = split
    # Both of these report real trouble -- a fleet only partly collected,
    # agents that would not stop -- and both used to be thrown away under
    # a hardcoded 0.
    try:
        summarised = cmd_summarize(args, mesh, fleet)
    except (SystemExit, OSError):
        # Nothing to summarize (an interrupt before the first interval
        # was written, say) is no reason to leave the agents probing:
        # under `-- CMD` or --baseline they run until they are stopped.
        # Nor is a summary that could not be written, to a terminal that
        # has gone or a disk that is full.
        cmd_stop(args, mesh, fleet)
        raise
    stopped = cmd_stop(args, mesh, fleet)
    return 1 if (summarised or stopped) else 0


def cmd_check(args):
    """The headline: probe a handful of hosts and clean up after itself."""
    _signals_as_interrupt()
    tokens = expand_tokens(list(args.hosts))
    if len(tokens) < 2 and not args.include_self:
        die("check needs at least two hosts (or one plus --include-self)")
    workdir = tempfile.mkdtemp(prefix="netmesh-")
    try:
        return _check(args, tokens, workdir)
    finally:
        # Whatever ended it -- a host list that makes no mesh, an interrupt
        # while deploying -- the mesh and the reports check made for itself
        # go with it.  --reports DIR and --keep-mesh PATH are elsewhere.
        shutil.rmtree(workdir, ignore_errors=True)


def _check(args, tokens, workdir):
    args.mesh = os.path.join(workdir, MESH_NAME)
    args.reports_temp = not args.reports_given
    args.reports = args.reports if args.reports_given else \
        os.path.join(workdir, "reports")
    # The same run config gen writes.  hops was left out of this one, so
    # `check --hops 8` and NETMESH_HOPS were accepted and did nothing.
    cfg = {"size": args.size, "port": args.port, "pps": "%g" % args.pps,
           "pmtu": "0" if args.no_pmtu else "1",
           "mtu_ceiling": args.mtu_ceiling,
           "pmtu_every": "%g" % args.pmtu_every,
           "flows": args.flows, "hops": args.hops}
    hosts, addrs, ports, pingonly, rate = build_mesh(tokens, args.pps, cfg)
    # write_mesh replaces the file itself, keeping mode, owner and symlink.
    with _WriteGuard(args.mesh):
        write_mesh(args.mesh, hosts, addrs, ports, pingonly, rate, cfg)
    mesh = load_mesh(args.mesh)
    fleet = Fleet(mesh, args)

    args.duration = args.for_secs + 5.0
    args.keep_going = True
    # Nothing is this run's until the deploy says so: whatever stops the
    # start before it has reached a host, the clean below touches none.
    fleet.deployed = set()
    rc = 0
    probing = False
    cut_short = None
    try:
        rc = cmd_start(args, mesh, fleet)
        probing = True
        if not fleet.deployed and not fleet.dry_run:
            # every host refused or failed: nothing is probing, and there
            # is nothing of this run's to summarize
            log("[%s] deployed to no host, so nothing to probe" % PROG)
            return rc or 1
        if fleet.dry_run:
            # Nothing is probing, so there is nothing to wait for: say what
            # would be waited for, then print the collect and the clean.
            log("[%s] dry run: would probe for %s"
                % (PROG, fmt_secs(args.for_secs)))
        else:
            log("[%s] probing for %s" % (PROG, fmt_secs(args.for_secs)))
            time.sleep(args.for_secs + 1.0)
        rc = cmd_summarize(args, mesh, fleet) or rc
    except KeyboardInterrupt as exc:
        log("[%s] %s" % (PROG, _stop_word(exc)))
        if not probing:
            # Stopped while deploying or starting: the hosts it had
            # reached are cleaned like any other, and it then leaves by
            # the signal, as it did when it cleaned nothing.
            cut_short = exc
    finally:
        args.quiet = True
        # Agents and remote directories left behind on a host are worth a
        # non-zero status: the next run inherits them.
        rc = cmd_clean(args, mesh, fleet) or rc
        if args.keep_mesh:
            shutil.copy(args.mesh, args.keep_mesh)
            log("[%s] mesh kept at %s (re-run it with: %s run --mesh %s)"
                % (PROG, args.keep_mesh, PROG, args.keep_mesh))
    if cut_short is not None:
        raise cut_short
    return rc


# ---------------------------------------------------------------------------
# Verbs: paths
# ---------------------------------------------------------------------------

HOP_RE = re.compile(r"^\s*(\d+)[:.]?\s+(.*)$")


def _trace_script(peer):
    return ("command -v tracepath >/dev/null 2>&1 && exec tracepath -n %s; "
            "command -v traceroute >/dev/null 2>&1 && exec traceroute -n -q 1 -w 2 %s; "
            "echo no-trace-tool" % (shlex.quote(peer), shlex.quote(peer)))


def parse_hops(text):
    """Parse tracepath/traceroute output into (hop, addr, rtt_us, mtu).

    One entry per hop.  tracepath probes the first hop twice, once while it
    settles the MTU, and prints both lines: read as two, they made a 4-hop
    route "5 hops" and pushed every later hop one place down the side-by-
    side comparison.  The first answer with an address is kept."""
    hops = []
    at = {}
    for line in text.splitlines():
        line = line.rstrip()
        if not line or line.startswith("tracepath") or "no-trace-tool" in line:
            continue
        m = HOP_RE.match(line)
        if not m:
            continue
        n, rest = int(m.group(1)), m.group(2)
        addr = ""
        rtt = ""
        mtu = ""
        am = re.search(r"(\d+\.\d+\.\d+\.\d+)", rest)
        if am:
            addr = am.group(1)
        elif "no reply" in rest or "*" in rest:
            addr = "*"
        rm = re.search(r"([\d.]+)\s*ms", rest)
        if rm:
            rtt = "%.0f" % (float(rm.group(1)) * 1000.0)
        mm = re.search(r"pmtu\s+(\d+)", rest)
        if mm:
            mtu = mm.group(1)
        if n in at:
            i = at[n]
            if hops[i][1] in ("", "*") and addr not in ("", "*"):
                hops[i] = (n, addr, rtt, mtu)
            continue
        at[n] = len(hops)
        hops.append((n, addr, rtt, mtu))
    return hops


def _reached(text):
    """The address on the line tracepath marks `reached`, or ''."""
    for line in text.splitlines():
        if "reached" in line:
            am = re.search(r"(\d+\.\d+\.\d+\.\d+)", line)
            if am:
                return am.group(1)
    return ""


def _dest_addrs(addr, text):
    """Every address the far end of a trace may show up as: the mesh's own
    address for it, what that name resolves to here, and the hop tracepath
    says it reached."""
    out = set()
    if _is_ipv4(addr):
        out.add(addr)
    else:
        ip, _ = resolve_addr(addr)
        if ip:
            out.add(ip)
    if _reached(text):
        out.add(_reached(text))
    return out


def cmd_paths(args, mesh=None, fleet=None):
    mesh = mesh or load_mesh(args.mesh)
    fleet = fleet or Fleet(mesh, args)
    outdir = args.output

    wanted = []
    if args.compare:
        for spec in args.compare:
            for part in spec.split(","):
                if ":" not in part:
                    die("--compare wants src:dst pairs, got %r" % part)
                s, d = part.split(":", 1)
                wanted.append((s.strip(), d.strip()))
        # The help says two, and the comparison below reads exactly two.
        # A third used to be traced and then dropped without a word.
        if len(wanted) != 2:
            die("--compare takes two pairs -- the sick one and a healthy "
                "one from the same source -- got %d: %s"
                % (len(wanted), " ".join("%s:%s" % p for p in wanted)))
        # Two routes that share neither end have nothing in common to line
        # up: their first hops differ because their sources do, and their
        # last because their destinations do.
        (s1, d1), (s2, d2) = wanted
        if s1 != s2 and d1 != d2:
            die("--compare's two pairs must share a source (the sick pair "
                "and a healthy one from the same host) or a destination; "
                "%s:%s and %s:%s share neither" % (s1, d1, s2, d2))
    elif args.pairs:
        for part in args.pairs.split(","):
            if ":" not in part:
                die("--pairs wants src:dst, got %r" % part)
            s, d = part.split(":", 1)
            wanted.append((s.strip(), d.strip()))
    else:
        rows = read_reports(args.reports)
        pairs, _, _ = build_pairs(rows)
        measured = [p for p in pairs.values() if p.sent]
        if not measured:
            die("no measured pairs in %s; run summarize first" % args.reports, 1)
        for p in sorted(measured, key=lambda x: x.rank(),
                        reverse=True)[:args.worst]:
            wanted.append((p.src, p.dst))

    for s, d in wanted:
        if s not in mesh.rate:
            die("unknown source host %r" % s)
        if d not in mesh.addrs:
            die("unknown destination host %r" % d)

    if fleet.dry_run:
        # The commands, and nothing written: a dry run that left a hops.csv
        # of "unparsed" routes behind would read later as a real trace.
        for s, d in wanted:
            _, out = fleet.sh(s, _trace_script(mesh.addrs[d]), timeout=120)
            log("  %s -> %s" % (s, d))
            for line in out.splitlines():
                log("    %s" % line)
        return 0
    os.makedirs(outdir, exist_ok=True)

    results = {}
    dests = {}
    failed = []

    def trace(pair):
        s, d = pair
        rc, out = fleet.sh(s, _trace_script(mesh.addrs[d]), timeout=120)
        return rc, out

    with ThreadPoolExecutor(max_workers=fleet.jobs) as pool:
        outs = list(pool.map(trace, wanted))

    hops_path = os.path.join(outdir, "hops.csv")
    with _WriteGuard(hops_path) as wg, \
            io.open(wg.target, "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(["src", "dst", "hop", "addr", "rtt_us", "mtu", "note"])
        for (s, d), (rc, out) in zip(wanted, outs):
            raw = os.path.join(outdir, "%s__%s.txt" % (s, d))
            with io.open(raw, "w", encoding="utf-8") as rf:
                rf.write(out + "\n")
            hops = parse_hops(out) if rc == 0 else []
            results[(s, d)] = hops
            dests[(s, d)] = _dest_addrs(mesh.addrs[d], out) if rc == 0 \
                else set()
            if rc != 0:
                # The trace never ran. "0 hops, unparsed" reads as a route
                # that answered nothing, which is a fact about the network
                # rather than about ssh, and it is the wrong one.
                failed.append((s, d))
                note = "could not run the trace on %s (exit %s)" % (s, rc)
            elif hops:
                note = ""
            elif "no-trace-tool" in out:
                note = "no-trace-tool"
            else:
                note = "unparsed"
            if not hops:
                w.writerow([s, d, "", "", "", "", note])
            for n, addr, rtt, mtu in hops:
                w.writerow([s, d, n, addr, rtt, mtu, ""])
            log("  %s -> %s: %s  (%s)"
                % (s, d, note if note else plural(len(hops), "hop"), raw))

    log("[%s] wrote %s" % (PROG, hops_path))

    if args.compare:
        _compare_paths(wanted, results, dests)
    if failed:
        log("[%s] FAILED to trace from %d of %d: %s"
            % (PROG, len(failed), len(wanted),
               " ".join("%s->%s" % p for p in failed)))
    return 1 if failed else 0


def _known(addr):
    """A hop that answered.  `*` is a hop that did not, which is not a
    different router from whatever the other route shows there."""
    return addr not in ("", "*")


def _compare_paths(wanted, results, dests=None):
    """Where do two routes part?  That is the whole point of comparing a
    sick pair against a healthy one.

    Two pairs from one source are lined up from the source, and each
    route's last hop -- its own destination -- is left out when the
    destinations differ: they differ by construction, and calling that a
    divergence sent everyone to look at the far end.  Two pairs into one
    destination are lined up from the destination instead, and the
    finding is where they join."""
    dests = dests or {}
    (s1, d1), (s2, d2) = wanted[0], wanted[1]
    a, b = results.get((s1, d1), []), results.get((s2, d2), [])
    log("")
    log("  PATH COMPARISON")
    # Two routes nobody could trace compare equal, and "they do not
    # diverge" is a finding -- it sends you off to look at load on a path
    # that was never traced. Say what actually happened instead.
    if not a or not b:
        empty = [n for n, hops in (("%s -> %s" % (s1, d1), a),
                                   ("%s -> %s" % (s2, d2), b)) if not hops]
        log("    Nothing to compare: no hops came back for %s."
            % " or ".join(empty))
        log("    Look at the note column in hops.csv -- an unreachable "
            "source or a")
        log("    host with no tracepath/traceroute is not a route with no "
            "hops in it.")
        return
    from_end = s1 != s2
    if d1 != d2:
        a = [h for i, h in enumerate(a)
             if not (i == len(a) - 1 and h[1] in dests.get((s1, d1), ()))]
        b = [h for i, h in enumerate(b)
             if not (i == len(b) - 1 and h[1] in dests.get((s2, d2), ()))]
    if from_end:
        # Lined up from the destination: trailing unanswered hops are a
        # route that did not reach it, and would shift every row.
        while a and not _known(a[-1][1]):
            a = a[:-1]
        while b and not _known(b[-1][1]):
            b = b[:-1]
    n = max(len(a), len(b))
    pad_a = n - len(a) if from_end else 0
    pad_b = n - len(b) if from_end else 0
    rows = []
    for i in range(n):
        x = a[i - pad_a] if 0 <= i - pad_a < len(a) else None
        y = b[i - pad_b] if 0 <= i - pad_b < len(b) else None
        rows.append((x, y))
    order = range(n - 1, -1, -1) if from_end else range(n)
    first_diff = None
    for i in order:
        x, y = rows[i]
        if x and y and _known(x[1]) and _known(y[1]) and x[1] != y[1]:
            first_diff = i
            break
    log("    %-28s %-28s" % ("%s -> %s" % (s1, d1), "%s -> %s" % (s2, d2)))
    for i, (x, y) in enumerate(rows):
        log("    %2s %-25s %2s %-25s %s"
            % (x[0] if x else "", (x[1] or "-") if x else "",
               y[0] if y else "", (y[1] or "-") if y else "",
               "*" if i == first_diff else ""))
    log("")
    if not from_end:
        if first_diff is not None:
            x, y = rows[first_diff]
            if first_diff == 0:
                log("    %s" % _wrap_text(
                    "The routes part at the very first hop: %s on one, %s "
                    "on the other.  That hop is where to look first."
                    % (x[1], y[1]), 4))
            else:
                log("    %s" % _wrap_text(
                    "The routes are the same up to hop %d (%s) and part "
                    "after it: %s on one, %s on the other.  That hop is "
                    "where to look first."
                    % (first_diff, rows[first_diff - 1][0][1], x[1], y[1]),
                    4))
        elif len(a) != len(b):
            longer = 1 if len(a) > len(b) else 2
            log("    %s" % _wrap_text(
                "Every hop they share is the same, but route %d runs %s "
                "further before it reaches its destination.  They do not "
                "diverge so much as one of them carries on."
                % (longer, plural(abs(len(a) - len(b)), "hop")), 4))
        elif d1 != d2:
            log("    %s" % _wrap_text(
                "The two routes do not diverge before their destinations, "
                "so the difference is not topological -- look at load or "
                "queueing on the shared path, or at %s itself." % d1, 4))
        else:
            log("    %s" % _wrap_text(
                "The two routes do not diverge, so the difference is not "
                "topological -- look at load or queueing on the shared "
                "path.", 4))
        return
    # Lined up from the destination.
    if first_diff is not None:
        if first_diff == n - 1:
            log("    %s" % _wrap_text(
                "The routes share no hop before %s: from %s and from %s "
                "they arrive by different last hops." % (d1, s1, s2), 4))
        else:
            join = rows[first_diff + 1][0]
            log("    %s" % _wrap_text(
                "The routes join at %s and are the same from there to %s; "
                "before it each runs from its own source.  The part of "
                "%s -> %s before %s is the part the other route does not "
                "share, so it is where to look first."
                % (join[1], d1, s1, d1, join[1]), 4))
    elif len(a) != len(b):
        joined, own = (s2, s1) if len(a) > len(b) else (s1, s2)
        log("    %s" % _wrap_text(
            "Every hop of the route from %s is on the route from %s too, "
            "which runs %s further back towards its source: those hops are "
            "%s's alone." % (joined, own,
                             plural(abs(len(a) - len(b)), "hop"), own), 4))
    else:
        log("    %s" % _wrap_text(
            "The two routes cross the same hops into %s, so the difference "
            "is not topological -- look at load or queueing on the shared "
            "path, or at the two sources." % d1, 4))


# ---------------------------------------------------------------------------
# Verbs: doctor / selftest
# ---------------------------------------------------------------------------

def doctor_script(rdir, python):
    """What a host needs to run an agent, asked of the host itself.

    The directory is the one --remote-dir names, not /var/tmp: doctor
    once checked /var/tmp whatever the flag said, and answered "writable"
    for a directory the run would never use.  The interpreter is --python,
    by its version -- netmesh needs 3.6 -- rather than whichever python3 is
    first on the path, printed as an absolute path that said nothing about
    whether it would do."""
    return """
py=%(py)s
printf 'python='
if command -v "$py" >/dev/null 2>&1; then
    "$py" -c 'import sys; print("%%d.%%d%%s" %% (sys.version_info[0], sys.version_info[1], "" if sys.version_info[:2] >= (3, 6) else " -- TOO OLD, netmesh needs 3.6"))' 2>/dev/null || echo "BROKEN ($py would not run)"
else
    echo "MISSING ($py)"
fi
printf 'ping='; command -v ping >/dev/null 2>&1 && echo yes || echo MISSING
printf 'trace='
if command -v tracepath >/dev/null 2>&1; then echo tracepath
elif command -v traceroute >/dev/null 2>&1; then echo traceroute
else echo MISSING; fi
d=%(d)s
printf 'remote-dir=%%s ' "$d"
if [ -e "$d" ] || [ -L "$d" ]; then
    if [ -d "$d" ] && [ ! -L "$d" ] && [ -f "$d"/%(mark)s ]; then
        [ -w "$d" ] && echo "netmesh's, writable" || echo "netmesh's, NOT writable"
    else
        echo "already there and NOT netmesh's: start will refuse it"
    fi
else
    p=$(dirname -- "$d")
    while [ ! -e "$p" ]; do p=$(dirname -- "$p"); done
    [ -w "$p" ] && echo "can be made" || echo "CANNOT be made: $p is not writable"
fi
printf 'nofile='; ulimit -n
""" % {"py": shlex.quote(python), "d": shlex.quote(rdir),
       "mark": shlex.quote(SENTINEL)}


def cmd_doctor(args, mesh=None, fleet=None):
    mesh = mesh or load_mesh(args.mesh)
    fleet = fleet or Fleet(mesh, args)
    # What runs here is summarize, and it is already running: the local
    # Python's version and this file's path are facts about this machine
    # that no answer below depends on, so neither is printed.
    log("[%s] local checks" % PROG)
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        _set_df(s)
        log("  path-MTU probing supported (IP_MTU_DISCOVER accepted)")
    except OSError as exc:
        log("  path-MTU probing UNAVAILABLE here (%s) -- netmesh still "
            "measures RTT, jitter and loss" % exc.strerror)
    finally:
        s.close()
    if mesh.pingonly:
        log("  ping-only        %s" % " ".join(sorted(mesh.pingonly)))

    def check(host):
        return fleet.sh(host, doctor_script(fleet.dir_for(host),
                                            fleet.python), timeout=60)

    log("")
    # doctor exists to answer "can this fleet be reached?". Answering
    # "no, on three of them" and exiting 0 makes `doctor && start` run
    # against a fleet doctor just said was broken.
    return 1 if fleet.each(check, label="remote checks") else 0


def cmd_selftest(args):
    """Two agents on loopback: no ssh, no second host, no privileges.

    This answers "is my Python OK, can I open a UDP socket here, does PMTU
    probing work on this kernel" before anyone tries a real fleet.
    """
    _signals_as_interrupt()
    workdir = tempfile.mkdtemp(prefix="netmesh-selftest-")
    procs = []
    try:
        p1, p2 = args.port, args.port + 1
        cfg = {"size": str(DEFAULT_SIZE), "port": str(p1), "pps": "50",
               "pmtu": "0" if args.no_pmtu else "1",
               "mtu_ceiling": str(args.mtu_ceiling), "pmtu_every": "0"}
        hosts = ["a", "b"]
        addrs = {"a": "127.0.0.1", "b": "127.0.0.1"}
        ports = {"a": p1, "b": p2}
        rate = {"a": {"b": 50.0}, "b": {"a": 50.0}}
        mesh_path = os.path.join(workdir, MESH_NAME)
        write_mesh(mesh_path, hosts, addrs, ports, set(), rate, cfg)

        # Eight report intervals to the run, and none over a second: what
        # is judged below is the intervals both agents were running for,
        # and a run of two or three has none.
        secs = args.for_secs
        for h in hosts:
            d = os.path.join(workdir, h)
            os.makedirs(d, exist_ok=True)
            cmd = [sys.executable, _agent_source(), "agent",
                   "--mesh", mesh_path, "--host", h, "--dir", d,
                   "--interval", "%g" % min(secs / 8.0, 1.0),
                   "--duration", "%g" % secs, "--bind", "127.0.0.1"]
            procs.append(subprocess.Popen(cmd, stdout=subprocess.PIPE,
                                          stderr=subprocess.STDOUT,
                                          universal_newlines=True,
                                          encoding="utf-8-sig", errors="replace"))
        log("[%s] two agents probing over loopback for %s..."
            % (PROG, fmt_secs(secs)))
        for p in procs:
            try:
                out = p.communicate(timeout=secs + 30)[0]
            except subprocess.TimeoutExpired:
                p.kill()
                out = p.communicate()[0]
            if p.returncode != 0:
                log("  agent failed: %s" % (out or "").strip())

        reports = os.path.join(workdir, "reports")
        os.makedirs(reports, exist_ok=True)
        for h in hosts:
            src = os.path.join(workdir, h, REPORT_NAME)
            if os.path.exists(src):
                shutil.copy(src, os.path.join(reports, "%s.csv" % h))

        # As summarize judges a fleet: one agent is always up before the
        # other, by a fifth of a second on a busy machine, and every probe
        # it sent into that gap is the start-up's and not loopback's.
        _, trim, _, (pairs, _, _) = steady_pairs(read_reports(reports))
        measured = [p for p in pairs.values() if p.sent]
        problems = []
        if len(measured) < 2:
            problems.append("expected 2 measured pairs, got %d" % len(measured))
        for p in measured:
            if not p.recv:
                problems.append("%s -> %s got no replies" % (p.src, p.dst))
                continue
            rtt = _pair_p50(p)
            if rtt is None or not (0 < rtt < 200000):
                problems.append("%s -> %s implausible RTT %s"
                                % (p.src, p.dst, fmt_us(rtt)))
            if (p.loss_pct or 0) > 5.0:
                problems.append("%s -> %s lost %.1f%% on loopback"
                                % (p.src, p.dst, p.loss_pct))

        log("")
        for p in measured:
            log("  %s -> %s  p50 %-8s loss %.2f%%  mtu %s (%s)"
                % (p.src, p.dst, fmt_us(_pair_p50(p)), p.loss_pct or 0.0,
                   p.path_mtu or "-", p.mtu_state or "not probed"))
        if trim_note(trim):
            log("  (%s)" % _wrap_text(trim_note(trim), 3))
        log("")
        if problems:
            for x in problems:
                log("  FAIL  %s" % x)
            if trim and trim["whole"]:
                log("  The run was too short to leave out the seconds while "
                    "the agents started")
                log("  and stopped, so they are counted: try a longer --for.")
            log("")
            log("%s selftest: FAIL" % PROG)
            return 1
        log("%s selftest: PASS -- sockets, probing, reporting and analysis "
            "all work here." % PROG)
        return 0
    finally:
        # Before the directory goes: an agent still running here is one
        # this run did not see out -- a Ctrl-C, a SIGTERM, or a second
        # agent that would not start -- and nothing else will ever stop it.
        _stop_selftest_agents(procs)
        shutil.rmtree(workdir, ignore_errors=True)


def _stop_selftest_agents(procs):
    """Stop the agents selftest started and has not seen exit.

    A Ctrl-C at a terminal reaches the agents as well, since they share
    its process group, and they stop themselves.  A SIGINT sent to this
    process alone (`kill -INT`, a supervisor, `timeout -s INT`) reaches
    nobody else, and the agents used to probe on until their --duration
    ran out, into a directory that had been removed under them.  SIGTERM
    first, which an agent answers by writing its last interval and
    leaving; SIGKILL for one that has not gone a few seconds later.
    """
    live = [p for p in procs if p.poll() is None]
    for p in live:
        try:
            p.terminate()
        except OSError:
            pass
    deadline = time.monotonic() + 5.0
    for p in live:
        try:
            p.wait(timeout=max(0.1, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            try:
                p.kill()
            except OSError:
                pass
            p.wait()
    for p in procs:
        if p.stdout is not None:
            p.stdout.close()


# ---------------------------------------------------------------------------
# Verb: agent
# ---------------------------------------------------------------------------

def cmd_agent(args):
    mesh = load_mesh(args.mesh)
    if args.host not in mesh.rate:
        die("host %r is not in %s" % (args.host, args.mesh))
    if args.host in mesh.pingonly:
        die("host %r is marked ping-only, so it must not run an agent"
            % args.host)
    bind_ip, iface = resolve_bind(args.bind)
    if bind_ip:
        if iface:
            log("[%s] --bind %s -> %s (%s)" % (PROG, args.bind, bind_ip, iface))
        check_bind_matches_mesh(mesh, args.host, bind_ip, args.bind)
    agent = Agent(mesh, args.host, args.dir, args.interval, args.duration,
                  bind_ip)
    return agent.run()


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def _add_fleet_flags(p):
    p.add_argument("--mesh", default=_env("MESH", DEFAULT_MESH))
    p.add_argument("--user", default=_env("USER"))
    p.add_argument("--jobs", type=int, default=int(_env_num("JOBS", 16, int)))
    p.add_argument("--remote-dir", default=_env("REMOTE_DIR", DEFAULT_REMOTE_DIR))
    p.add_argument("--python", default=_env("PYTHON", "python3"))
    p.add_argument("--ssh", default=_env("SSH", "ssh"))
    p.add_argument("--scp", default=_env("SCP", "scp"))
    p.add_argument("--reports", default=_env("REPORTS", "reports"))
    p.add_argument("--include-self", action="store_true",
                   help="run an agent on this machine too, with no ssh")
    p.add_argument("--dry-run", action="store_true",
                   help="print the ssh/scp commands instead of running them")
    p.add_argument("--keep-going", action="store_true",
                   help="carry on when some hosts fail")


def _add_probe_flags(p):
    p.add_argument("--pps", type=float, default=_env_num("PPS", DEFAULT_PPS))
    p.add_argument("--size", type=int, default=int(_env_num("SIZE",
                                                            DEFAULT_SIZE, int)))
    p.add_argument("--port", type=int, default=int(_env_num("PORT",
                                                            DEFAULT_PORT, int)))
    p.add_argument("--no-pmtu", action="store_true",
                   help="skip path-MTU discovery")
    p.add_argument("--mtu-ceiling", type=int,
                   default=int(_env_num("MTU_CEILING", DEFAULT_MTU_CEILING, int)))
    p.add_argument("--pmtu-every", type=float,
                   default=_env_num("PMTU_EVERY", DEFAULT_PMTU_EVERY))
    p.add_argument("--flows", type=int,
                   default=int(_env_num("FLOWS", DEFAULT_FLOWS, int)),
                   metavar="N",
                   help="spread each pair's probes over N source ports, so "
                        "they take N paths through a LAG or ECMP fabric "
                        "instead of one (try %d; the rate is split across "
                        "them, not multiplied)" % SUGGESTED_FLOWS)
    p.add_argument("--hops", type=int,
                   default=int(_env_num("HOPS", 0, int)), metavar="N",
                   help="also time the first N hops of each path, so a "
                        "queue that fills under load can be placed at the "
                        "hop it formed on (off by default; try 8)")


def _add_summary_flags(p):
    p.add_argument("--top", type=int, default=5,
                   help="how many rows in each ranked list")
    p.add_argument("--grid", metavar="DIR", help="also write N*N grid CSVs")
    p.add_argument("--json", action="store_true", help="machine-readable output")
    p.add_argument("--overlay", metavar="FILE",
                   default=_env("OVERLAY", None) or None,
                   help="also write the floor-plan viewer's results file "
                        "(netmesh_ overlays)")
    p.add_argument("--overlay-run", metavar="LABEL", default=None,
                   help="tag every overlay sample run=LABEL")
    p.add_argument("--no-collect", action="store_true",
                   help="analyse the reports already on disk")
    p.add_argument("--asym-us", type=float, default=50.0,
                   help="absolute asymmetry floor before flagging (us)")
    p.add_argument("--asym-pct", type=float, default=30.0,
                   help="relative asymmetry floor before flagging (%%)")
    p.add_argument("--slow-us", type=float, default=500.0,
                   help="a pair at or above this p50 counts as slow")
    p.add_argument("--load-split", type=float, default=None, metavar="TS",
                   help="epoch second the load began: report latency "
                        "before it against latency after")
    p.add_argument("--load-end", type=float, default=None, metavar="TS",
                   help="epoch second the load ended: rows after it are "
                        "not counted as loaded (run sets both)")
    p.add_argument("--bloat-factor", type=float, default=4.0, metavar="F",
                   help="p99 this many times its idle value under load "
                        "is the finding")
    p.add_argument("--flow-factor", type=float, default=3.0, metavar="F",
                   help="one source port at this multiple of the median "
                        "flow's p50 is the finding (needs --flows)")


def build_parser():
    p = argparse.ArgumentParser(
        prog=PROG, description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--version", action="version",
                   version=(
                       "%s %s\n"
                       "Copyright (C) 2026 Martin J. Gallagher\n"
                       "License: GPL-3.0-or-later <https://www.gnu.org/licenses/gpl-3.0.html>\n"
                       "This is free software: you are free to change and redistribute it.\n"
                       "There is no warranty, to the extent permitted by law."
                   ) % (PROG, VERSION))
    sub = p.add_subparsers(dest="cmd", metavar="VERB")

    c = sub.add_parser("check", help="one-shot: probe a few hosts and clean up")
    c.add_argument("hosts", nargs="*", metavar="HOST")
    c.add_argument("--for", dest="for_secs", type=float, default=DEFAULT_FOR)
    c.add_argument("--interval", type=float, default=DEFAULT_INTERVAL)
    c.add_argument("--keep-mesh", metavar="PATH",
                   help="save the generated mesh for repeat runs")
    _add_probe_flags(c)
    _add_fleet_flags(c)
    _add_summary_flags(c)
    c.set_defaults(func=cmd_check)

    g = sub.add_parser("gen", help="write a mesh file")
    g.add_argument("hosts", nargs="*", metavar="HOST")
    g.add_argument("--servers", metavar="FILE",
                   help="host list, one or more per line ('-' reads stdin); "
                        "ranges such as node[01-04] are expanded")
    g.add_argument("--mesh", default=_env("MESH", DEFAULT_MESH))
    _add_probe_flags(g)
    g.set_defaults(func=cmd_gen)

    s = sub.add_parser("start", help="deploy and start the agents")
    s.add_argument("--interval", type=float, default=DEFAULT_INTERVAL)
    s.add_argument("--duration", type=float, default=0.0,
                   help="stop each agent after this long (0 = until stopped)")
    s.add_argument("--bind", default="")
    _add_fleet_flags(s)
    s.set_defaults(func=cmd_start)

    st = sub.add_parser("status", help="is an agent running on each host?")
    _add_fleet_flags(st)
    st.set_defaults(func=cmd_status)

    sm = sub.add_parser("summarize", help="collect reports and diagnose")
    _add_fleet_flags(sm)
    _add_summary_flags(sm)
    sm.set_defaults(func=cmd_summarize)

    sp = sub.add_parser("stop", help="stop the agents, keep the reports")
    _add_fleet_flags(sp)
    sp.set_defaults(func=cmd_stop)

    cl = sub.add_parser("clean", help="stop and remove every trace")
    cl.add_argument("--quiet", action="store_true")
    _add_fleet_flags(cl)
    cl.set_defaults(func=cmd_clean)

    r = sub.add_parser("run", help="start, hold, summarize, stop")
    r.add_argument("--for", dest="for_secs", type=float, default=DEFAULT_FOR)
    r.add_argument("--interval", type=float, default=DEFAULT_INTERVAL)
    r.add_argument("--duration", type=float, default=0.0)
    r.add_argument("--bind", default="")
    r.add_argument("--baseline", type=float, default=0.0, metavar="SECS",
                   help="probe this long idle first, then report latency "
                        "under whatever runs next against it")
    r.add_argument("cmd", nargs=argparse.REMAINDER, metavar="-- CMD",
                   help="the load to run while probing; without it the "
                        "loaded window is --for seconds long")
    _add_fleet_flags(r)
    _add_summary_flags(r)
    r.set_defaults(func=cmd_run)

    co = sub.add_parser("collect", help="fetch reports without analysing")
    _add_fleet_flags(co)
    co.set_defaults(func=cmd_collect)

    lg = sub.add_parser("logs", help="tail each agent's log")
    lg.add_argument("--lines", type=int, default=10)
    _add_fleet_flags(lg)
    lg.set_defaults(func=cmd_logs)

    pa = sub.add_parser("paths", help="trace the route for sick pairs")
    pa.add_argument("--worst", type=int, default=3)
    pa.add_argument("--pairs", help="src:dst,src:dst")
    pa.add_argument("--compare", nargs="+", metavar="SRC:DST",
                    help="two pairs to compare hop by hop")
    pa.add_argument("--output", default="paths")
    _add_fleet_flags(pa)
    pa.set_defaults(func=cmd_paths)

    d = sub.add_parser("doctor", help="can this fleet run netmesh at all?")
    _add_fleet_flags(d)
    d.set_defaults(func=cmd_doctor)

    se = sub.add_parser("selftest", help="prove it works on this machine alone")
    se.add_argument("--for", dest="for_secs", type=float, default=5.0)
    se.add_argument("--port", type=int, default=DEFAULT_PORT)
    se.add_argument("--no-pmtu", action="store_true")
    se.add_argument("--mtu-ceiling", type=int, default=DEFAULT_MTU_CEILING)
    se.set_defaults(func=cmd_selftest)

    ag = sub.add_parser("agent", help="the per-host worker (started by `start`)")
    ag.add_argument("--mesh", required=True)
    ag.add_argument("--host", required=True)
    ag.add_argument("--dir", required=True)
    ag.add_argument("--interval", type=float, default=DEFAULT_INTERVAL)
    ag.add_argument("--duration", type=float, default=0.0)
    ag.add_argument("--bind", default="")
    ag.set_defaults(func=cmd_agent)

    h = sub.add_parser("help", help="every flag of every verb, on one page")
    h.set_defaults(func=None)
    return p, sub


def cmd_full_help(parser, sub):
    """Generated by walking the real subparsers, so it cannot drift from
    what the tool actually accepts."""
    parser.print_help()
    for name, p in sorted(sub.choices.items()):
        if name == "help":
            continue
        log("")
        log("=" * 72)
        p.print_help()
    return 0


# Numbers that cannot mean what they say, refused on the box where they
# were typed rather than on every host in the fleet.  This is the same
# argument the CFG_NUMERIC comment makes about the mesh config line, and
# these are the two keys that comment does not cover: it justifies leaving
# the rest unbounded because they are clamped where they are used, and
# neither of these is.
#
#   --pps 0 or less    every cell of the grid comes out empty, `gen` still
#                      reports success ("2 ordered pairs, -5 probes/s
#                      each"), and every later command refuses the file it
#                      wrote -- naming empty cells, which is true and is
#                      not the cause.
#   --interval 0       the agent's report loop has no wait left in it, so
#                      it writes a report row per pass: 247,637 rows and
#                      11.7 MB from a three-second run, measured, on every
#                      host in the fleet and then collected back.
#
# Deliberately not here: size, flows and hops, which CFG_NUMERIC documents
# as clamped where they are used, and pmtu_every, whose zero turns out to
# be harmless (a run with it is byte-for-byte a normal run).
_POSITIVE = ("pps", "interval", "for_secs", "jobs")
_FLAG_NAMES = {"for_secs": "--for"}


def _check_numbers(args):
    for name in _POSITIVE:
        v = getattr(args, name, None)
        if v is not None and v <= 0:
            die("%s wants a positive number, got %g"
                % (_FLAG_NAMES.get(name, "--" + name.replace("_", "-")), v))
    dur = getattr(args, "duration", None)
    if dur is not None and dur < 0:
        die("--duration cannot be negative, got %g" % dur)


def _main(argv=None):
    _stdio_safe()
    argv = list(sys.argv[1:] if argv is None else argv)
    parser, sub = build_parser()
    if not argv:
        parser.print_help()
        return 2
    args = parser.parse_args(argv)
    if args.cmd == "help":
        return cmd_full_help(parser, sub)
    if getattr(args, "func", None) is None:
        parser.print_help()
        return 2
    _check_numbers(args)
    # `check` needs to know whether --reports was given, because it puts
    # reports in a temp dir and deletes them unless asked not to.
    args.reports_given = any(a == "--reports" or a.startswith("--reports=")
                             for a in argv)
    if not hasattr(args, "quiet"):
        args.quiet = False
    if getattr(args, "json", False):
        _LOG_STREAM[0] = sys.stderr
    return args.func(args)


def main(argv=None):
    """The entry point for the installed command as well as for ``python3
    FILE``: the console script calls this directly, never the ``__main__``
    block, so a Ctrl-C, or a reader that stopped reading (``| head``), has
    to end the run here rather than in a traceback."""
    try:
        try:
            status = _main(argv)
        except SystemExit:
            # A refusal, or --help: its status stands, and a reader who
            # has gone by then is no more to it than that.
            try:
                _flush_stdout()
            except BrokenPipeError:
                _reader_gone()
            raise
        # A report short enough to be in the buffer still: found here.
        _flush_stdout()
        # A verb that tidied up after a reader who left has a status of
        # its own by now; the run still ends as every `| head` does.
        return 0 if _READER_GONE[0] else status
    except _ReaderGone:
        return 0
    except _Terminated as exc:
        try:
            sys.stderr.write("\n%s\n" % exc.word)
        except (OSError, ValueError):
            pass    # a SIGHUP: there may be no terminal left to tell
        return exc.status
    except KeyboardInterrupt:
        sys.stderr.write("\ninterrupted\n")
        return EXIT_INTERRUPTED
    except BrokenPipeError:
        _reader_gone()
        return 0


if __name__ == "__main__":
    sys.exit(main())

# ---------------------------------------------------------------------------
# Why this file has no imports from its siblings
# ---------------------------------------------------------------------------
#
# Every module in binnacle is a complete, standalone program: standard
# library only, and nothing imported from the rest of the package. That is
# not tidiness, it is a requirement. These files get copied to machines that
# have never heard of binnacle -- `netmesh` scp's itself to every host in the
# mesh, and `agree script ./why_slow.py` pushes this file to a fleet -- and a
# relative import would break the moment it landed. A helper duplicated
# across two modules, with a comment naming the canonical copy, is the
# accepted cost of that.
