#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher
"""agree.py -- run a command across a fleet and show who disagrees.

Usage: agree.py [run] [OPTIONS] -- COMMAND...
       agree.py script PATH|TOOL [OPTIONS] -- ARGS...  push it, run it, collect
       agree.py hosts  [OPTIONS]                   print the expanded host list
       agree.py doctor [OPTIONS]                   can this fleet be reached?
       agree.py watch record|check -b FILE [OPTIONS]  a standing drift check
       agree.py help                               every flag of every verb

Examples:
  agree.py -S web01,web02,db01 -- rpm -q openssl
  agree.py --servers prod.txt -- 'sysctl net.core.somaxconn'
  agree.py --servers 'node[01-24]' --loose -- uname -r
  agree.py script why-slow --servers prod.txt --fleet-csv -- --csv

Options:
  --servers FILE|SPEC server list: a file, a range like node[01-24], or -
                      for stdin                            (AGREE_SERVERS)
  -S, --server a,b,c  servers inline, repeatable.  Either flag replaces
                      AGREE_SERVERS; it never adds to it
                      app[01-02]=10.0.0.[1-2] pairs up in order, name
                      with address; sides of different counts are refused
  --jobs N            hosts contacted at once                 (AGREE_JOBS)
  --timeout S         per-host command timeout, seconds; a command past
                      it is stopped on the host too         (AGREE_TIMEOUT)
  --max-output BYTES  per-host output cap; a command past it is stopped
                      on the host and reported, not grouped (AGREE_MAX_OUTPUT)
  --user NAME         ssh user                (AGREE_USER, else SSH_USER)
  --ssh CMD/--scp CMD transports                     (AGREE_SSH / AGREE_SCP)
  --keep-preamble     keep what a host's login shell prints before the
                      command (a greeting from ~/.bashrc, a setlocale
                      warning) in its answer; by default it is dropped
                                                 (AGREE_KEEP_PREAMBLE=1)
  --sudo              prefix the command with `sudo -n`
  --sudo-user NAME    sudo to this user rather than root
  --push FILE         copy FILE to each host first, repeatable
  --pull GLOB         copy matching files back afterwards; a host it
                      brought nothing back from is reported
  --pull-dir DIR      where pulled files land, one subdir per host (results)
  --keep-remote       leave the pushed files behind instead of cleaning up
  --remote-dir DIR    pushed files go in a directory of the run's own
                      under DIR, named to the command as $AGREE_DIR
                                                      (AGREE_REMOTE_DIR)
  --first N           only the first N hosts -- the canary before the fleet
  --limit N           refuse to run wider than N hosts without --yes; both
                      of these want at least 1, because a guard that reads
                      a zero as "not given" is a guard that is not there
                                                          (AGREE_LIMIT)
  --dry-run           print the ssh command per host and stop
  --yes               proceed past the mutation guard
  --full              print each group's output instead of diffing it
  --show-hosts        list every host in a group, not just the first few
  --max-diff-lines N  truncate a long diff                    (40)
  --stderr MODE       separate: compare stdout, and show what a group
                      wrote on stderr beside it (the default); merge:
                      compare both as one; ignore: show only a failure's
  --csv PATH / --json PATH / --merge-csv PATH
                      a PATH of - is stdout, which then carries only that;
                      to a file, the report still prints
  --quiet             no progress meter; the report and exit status are
                      the same

Normalization (outputs almost never match byte for byte):
  --loose             trim + squeeze-ws + mask-times + mask-hosts + numbers
  --strict            nothing at all: byte-exact comparison
  --fleet-csv         mask-hosts + mask-times: what grouping a findings
                      CSV whose rows begin host,ts needs (why-slow's, say)
  --trim              drop trailing whitespace                (on by default)
  --no-trim           keep trailing whitespace
  --no-strip-ansi     keep ANSI escapes instead of stripping them
  --squeeze-ws        collapse internal whitespace runs
  --sort-lines        order does not matter (rpm -qa, ls, ip addr)
  --ignore-case       case does not matter
  --drop-empty        drop blank lines
  --mask-hosts        replace each host's name, its first label and its
                      address, as this list has them, with %HOST%, anywhere
  --mask-times        replace timestamps with <TS>, anywhere: ISO, syslog,
                      dmesg, HH:MM:SS, and any ten-digit number from 1e9
  --mask-numbers      replace every number with #
  --scrub RE          replace matches with %X%, repeatable
  --grep RE           keep only matching lines
  --vgrep RE          drop matching lines
  --head N/--tail N   only the first/last N lines
  --field N           only whitespace-field N of each line

watch (`agree watch` alone prints the whole of it):
  -b, --baseline FILE where record saves every host's answers, and check
                      reads them back
  --probes FILE / --probe NAME=CMD / --skip NAME / --no-defaults
                      change the probe set (record and probes only)

Exit status (run, script and doctor; `agree watch` prints its own)
  0   every host answered and they all agree; hosts, help and --dry-run
  1   they do not all agree, or a host was left nothing to compare
  2   usage error, or an output file that could not be written
  3   a host failed, a --pull brought nothing back or a pushed directory
      could not be removed; it outranks 1
  130 interrupted

Full manual: https://binnacle.readthedocs.io/en/latest/tools/agree.html
"""

import argparse
import csv
import difflib
import hashlib
import io
import json
import os
import re
import secrets
import selectors
import shlex
import socket
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

VERSION = "0.19.0"
PROG = os.path.basename(sys.argv[0]) or "agree.py"

SSH_OPTS = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
            "-o", "StrictHostKeyChecking=accept-new"]

DEFAULT_REMOTE_DIR = "/var/tmp/agree"

# The file in every directory agree makes on a host, holding the run's id.
# Cleanup removes a directory only if it holds this, with this run's id.
SENTINEL = ".agree-owned"

OK, FAILED, TIMEOUT, UNREACHABLE, PUSH_FAILED = (
    "ok", "failed", "timeout", "unreachable", "push-failed")

# Stopping a command on the host (after quarterdeck's).
# agree's ssh asks for no terminal, so when agree kills its ssh -- past
# --timeout or --max-output -- sshd does not hang the command up: it goes
# on running on the host (reproduced against OpenSSH 9.6 and 10.3; pdsh,
# pssh and parallel-ssh say the same of theirs).  So every command goes
# out after one line to stderr, MARK_SH, naming the shell sshd started
# for it and that shell's process group, and _capture takes the line off
# again.  sshd starts that shell in a session of its own, so the group
# holds the command and everything it started; Runner.stop sends it TERM,
# then KILL, with a second ssh.  The line is written by `sh -c`, so the
# login shell may be any shell.  Its group is read from /proc with
# builtins only, where there is one; elsewhere (macOS, the BSDs) `ps`
# says, and where neither can, the group is 0.  A shell that does not
# lead its own group (an sshd that does not start a session), or whose
# group could not be read, is never signalled, since its group may be
# someone else's.  (quarterdeck's copy assumes, without /proc, that the
# shell leads one; this does not.)
MARK_SH = ("p=$PPID; g=0; s=; if { read -r s < /proc/$p/stat; } 2>/dev/null; "
           "then s=${s##*) }; set -- $s; g=$3; "
           "else s=$(ps -o pgid= -p $p 2>/dev/null); set -- $s; "
           "case ${1:-x} in *[!0-9]*) ;; *) g=$1 ;; esac; fi; "
           "echo %s $p $g >&2")

# What the login shell says first (the binnacle side of
# quarterdeck's).  sshd runs the command through the user's login
# shell, and that shell reads its startup files -- ~/.bashrc,
# /etc/bash.bashrc, ~/.zshenv -- before it runs anything.  Whatever they
# print (a greeting, a maintenance notice, `bash: warning: setlocale`)
# lands in the same stdout and stderr as the command's answer, and one
# chatty host then splits the fleet into groups that differ by nothing but
# the greeting.  So the line above goes to stdout as well (MARK_OUT_SH):
# on each stream, everything before it was printed before the command ran,
# and is dropped.  bash and zsh read every startup file before they run the
# -c string, and each stream is one pipe, so nothing the command prints can
# come before it.  No line, no cut: where it never comes (the command never
# ran, a startup file exec'd something else) or more than HEAD_MAX comes
# first, the stream is kept as it came, as 0.11.0 kept it.  The same idea as
# dredge.py's MARK_TAR, which drops "the login talking" in front of a tar.
# --keep-preamble sends only the stderr line, as 0.11.0 did, and keeps
# everything.  quarterdeck's fleet.py takes the same line and the same rules.
MARK_OUT_SH = "; echo %s $p $g"

# How much of a stream is held back, uncounted by --max-output, while the
# line is looked for.  Past it, nothing is cut.
HEAD_MAX = 65536

# Most of a minute: the 8 s to connect, and a few seconds for TERM to
# work, then KILL.
STOP_TIMEOUT = 30

# The stop, on the host: TERM to the group, then KILL if any of it is
# still there 2 s later.  A group that is gone is stopped; one whose
# members are not this user's to signal (a command under --sudo-user) is
# still running, and kill says "Operation not permitted" of it, which
# LC_ALL=C keeps in English.  Exit 0 when nothing of it is left, 4 when
# some of it is.  Never 0 or 1 as the group: `kill -- -1` is every process.
STOP_SH = (
    "LC_ALL=C; export LC_ALL; p=%d; [ \"$p\" -gt 1 ] || exit 3; "
    "alive() { e=$(kill -s 0 -- -$p 2>&1) && return 0; "
    "case $e in *ermi*) return 0 ;; esac; return 1; }; "
    "if sleep 0.1 2>/dev/null; then d=0.1 n=20; else d=1 n=2; fi; "
    "wait_gone() { i=0; while alive; do [ $i -lt $n ] || return 1; "
    "sleep $d; i=$((i + 1)); done; }; "
    "alive || exit 0; "
    "kill -s TERM -- -$p 2>/dev/null; wait_gone && exit 0; "
    "kill -s KILL -- -$p 2>/dev/null; wait_gone && exit 0; "
    "echo 'agree: still running after TERM and KILL' >&2; exit 4")


class TimedOut(int):
    """agree's own timeout, 124 as `timeout` says it, but told apart from a
    command that exited 124 itself: only agree's own is stopped on the
    host."""


class Flooded(int):
    """Past --max-output, 125, told apart from a command that exited 125
    itself, as TimedOut is."""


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
    sys.stderr.write("%s: %s\n" % (PROG, msg))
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


def _env(name, default=None):
    v = os.environ.get("AGREE_" + name)
    return v if v not in (None, "") else default


def _env_num(name, default, cast=float):
    """AGREE_<NAME> as a number, or DEFAULT when it is unset.

    These are read while the parser is built, before a single argument is
    looked at, so a value that is not a number used to end every command
    -- --help included -- in a traceback.  It is refused by name instead,
    as netmesh refuses its own."""
    v = _env(name)
    if v is None:
        return default
    try:
        return cast(v)
    except ValueError:
        die("AGREE_%s is not a %s: %r"
            % (name, "whole number" if cast is int else "number", v))


def progress(msg):
    if sys.stderr.isatty():
        sys.stderr.write("\r\033[K[%s] %s" % (PROG, msg))
        sys.stderr.flush()


def progress_done():
    if sys.stderr.isatty():
        sys.stderr.write("\r\033[K")
        sys.stderr.flush()


# ---------------------------------------------------------------------------
# Host lists
# ---------------------------------------------------------------------------
#
# Same grammar as servers.txt in iperf_orchestrator and matrix_orchestrator
# -- '#' comments, blank lines, name[=addr[:port]] tokens -- so an existing
# fleet list works here unchanged.

RANGE_RE = re.compile(r"\[([^\]]+)\]")


def expand_range(spec):
    """node[01-24] / node[1,3,5-8] / rack[a-c]-node[01-04] (cartesian).

    Every real fleet is named this way, and typing the list out by hand is
    exactly how a host gets left off the check.
    """
    m = RANGE_RE.search(spec)
    if not m:
        return [spec]
    # [::1] and [fe80::1]:22 are addresses, not ranges.  Expanding one
    # strips the brackets and glues the port back on as more colons --
    # "[::1]:2222" became the valid-looking and completely wrong
    # address "::1:2222".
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


def check_brackets(tok):
    """Refuse a host token whose brackets do not pair.

    app[1-2]=10.0.0.[1-2 has a range that was never closed, and a range
    is only read between a [ and its ]: left alone, the half-written one
    went on as text, and "10.0.0.[1-2" became the address of every host
    in the token.  It is a typing slip, and the place to say so is here,
    by name, before any host is contacted.
    """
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


def expand_token(tok):
    """Every host one token stands for, as name[=addr[:port]] tokens.

    A range on both sides of the = pairs up in order, as `netmesh gen`
    reads it: app[01-02]=10.20.1.[1-2] is app01=10.20.1.1 and
    app02=10.20.1.2.  Expanding the token as one string gave every name
    with every address instead, and whoever read the result then kept the
    first address for each name: two names, one machine, compared with
    itself and found to agree.  So the two sides must come to the same
    count, and a token where they do not is refused by name.  A range in
    the name alone is every name at the one address written.
    """
    check_brackets(tok)
    if "=" not in tok:
        return expand_range(tok)
    name, addr = tok.split("=", 1)
    names, addrs = expand_range(name), expand_range(addr)
    if len(addrs) == 1:
        return ["%s=%s" % (n, addrs[0]) for n in names]
    if len(names) != len(addrs):
        die("range in %r gives %s and %s: a range on both sides of = "
            "pairs up in order, so the two must come to the same count"
            % (tok, "1 name" if len(names) == 1 else "%d names" % len(names),
               "%d addresses" % len(addrs)))
    return ["%s=%s" % pair for pair in zip(names, addrs)]


def split_commas(spec):
    """Split on commas that are outside [brackets].

    'a,b' is two hosts, but 'node[1,3]' is one spec whose comma belongs to
    the range -- splitting it first would produce 'node[1' and '3]'.
    """
    out, depth, cur = [], 0, []
    for ch in spec:
        if ch == "[":
            depth += 1
        elif ch == "]":
            depth = max(0, depth - 1)
        if ch == "," and depth == 0:
            out.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
    out.append("".join(cur))
    return [s for s in (x.strip() for x in out) if s]


class Host(object):
    __slots__ = ("name", "addr", "port")

    def __init__(self, name, addr, port=None):
        self.name, self.addr, self.port = name, addr, port

    def __repr__(self):
        return self.name


def is_ipv6(addr):
    """A colon in an address can only be IPv6: v4 and names have none."""
    return ":" in addr


def _port_of(text, spec):
    """A port number, or a refusal naming the token it came from.

    The range is checked here for the same reason the address is: a port
    of 0 or 65536 is not a port, and letting one through turns into a
    connection error that names the wrong cause -- or, where a whole list
    is being judged, a file in which every entry failed for a reason that
    was never on the network at all.
    """
    if not text.isdigit():
        die("bad port %r in host token %r" % (text, spec))
    port = int(text)
    if not 1 <= port <= 65535:
        die("port %d is out of range in host token %r (want 1-65535)"
            % (port, spec))
    return port


def split_host_port(spec):
    """'host', 'host:port', '[v6]', '[v6]:port', bare v6 -> (addr, port).

    IPv6 needs the bracket form to carry a port, because the address is
    made of colons and the last one would otherwise be read as a port
    separator -- which is how "::1" once became the address ":" on port 1,
    collapsing every v6 entry in a list to the same nonsense host.  A bare
    literal is fine and simply has no port.

    Validated with inet_pton rather than a pattern, so "2001:db8::1::2" is
    refused here instead of failing later as a connection error that names
    the wrong cause.
    """
    spec = spec.strip()
    port = None
    if spec.startswith("["):
        addr, sep, rest = spec[1:].partition("]")
        if not sep:
            die("no closing ] in host token %r" % spec)
        if rest.startswith(":"):
            port = _port_of(rest[1:], spec)
        elif rest:
            die("unexpected %r after ] in host token %r" % (rest, spec))
    elif spec.count(":") > 1:
        addr = spec                       # a bare v6 literal carries no port
    elif ":" in spec:
        addr, _, p = spec.rpartition(":")
        if p.isdigit():
            port = _port_of(p, spec)
        else:
            addr = spec
    else:
        addr = spec
    if is_ipv6(addr):
        try:
            socket.inet_pton(socket.AF_INET6, addr)
        except (OSError, ValueError):
            die("not a valid IPv6 address: %r (in host token %r)"
                % (addr, spec))
    return addr, port


def parse_host_token(tok):
    tok = tok.strip()
    bare = "=" not in tok
    if bare:
        name = addr = tok
    else:
        name, addr = tok.split("=", 1)
        name, addr = name.strip(), addr.strip()
    addr, port = split_host_port(addr)
    if bare:
        name = addr
    if not name or not addr:
        die("bad host token %r (want name[=addr[:port]])" % tok)
    return Host(name, addr, port)


def read_host_file(path):
    if path == "-":
        # a pipe can carry a BOM too, e.g. type hosts.txt | ssh box ...
        text = sys.stdin.read().lstrip("\ufeff")
    else:
        if not os.path.isfile(path):
            # A spec that was meant as a file must not fall through to
            # being a hostname: a typo'd path or a directory would become
            # a fleet of one bogus host.  Nothing with a path separator
            # is a valid hostname, so refuse it here by name.
            if os.sep in path or os.path.isdir(path):
                die("no such host file: %s" % path)
            return None
        try:
            with io.open(path, encoding="utf-8-sig", errors="replace") as f:
                text = f.read()
        except OSError as exc:
            die("cannot read %s: %s" % (path, exc))
    out = []
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if line:
            for tok in line.split():
                out.extend(split_commas(tok))
    return out


def given_hosts(args):
    """Did the command line name a fleet?  AGREE_SERVERS does not count."""
    return bool(args.servers or args.server)


def collect_hosts(args):
    tokens = []
    specs = list(args.servers or [])
    # The environment's list is the fleet only when the command line names
    # none: a flag replaces it, never adds to it.
    env = getattr(args, "servers_env", None)
    if env and not given_hosts(args):
        specs = [env]
    for spec in specs:
        from_file = read_host_file(spec)
        if from_file is not None:
            tokens.extend(from_file)
        else:
            tokens.extend(split_commas(spec))
    for spec in (args.server or []):
        tokens.extend(split_commas(spec))
    if not tokens:
        for default in ("hosts.txt", "servers.txt"):
            got = read_host_file(default)
            if got:
                tokens.extend(got)
                break
    if not tokens:
        die("no hosts given (use --servers FILE, --servers 'node[01-09]' or "
            "-S a,b,c; hosts.txt and servers.txt are used if present)")

    expanded = []
    for tok in tokens:
        expanded.extend(expand_token(tok))

    hosts, seen = [], {}
    for tok in expanded:
        h = parse_host_token(tok)
        if h.name in seen:
            first, first_tok = seen[h.name]
            # The same host written twice is one host.  The same name at
            # two addresses is not: keeping the first, as this did, ran
            # the command on one machine and never said the other had
            # been left out of a check whose point is that none is.
            if (first.addr, first.port) != (h.addr, h.port):
                die("host %r is given twice with different addresses (as "
                    "%r and %r): one name is one machine in the report, "
                    "so give each address its own name"
                    % (h.name, first_tok, tok))
            continue
        seen[h.name] = (h, tok)
        hosts.append(h)
    if args.first is not None:
        hosts = hosts[:args.first]
    say_shared(hosts)
    return hosts


def say_shared(hosts):
    """One line on stderr naming the names that are one address, and
    nothing when every name has its own.

    vip[1-2]=10.20.1.9 is two names at the one address written, which
    is what a list of service names behind one address wants, so it is
    not refused -- but each name is then asked the same machine, and
    the two answers agreeing says nothing about a second machine.  Not
    a finding: the grouping and the exit status are what they were, and
    the line is not in any report, CSV or JSON.  Addresses are compared
    as written, with their ports; nothing is looked up, so two names
    that only DNS knows to be one machine are not caught here.
    """
    order, names = [], {}
    for h in hosts:
        key = (h.addr.lower(), h.port)
        if key not in names:
            names[key] = []
            order.append(key)
        names[key].append(h.name)
    shared = [k for k in order if len(names[k]) > 1]
    if not shared:
        return
    said = []
    for addr, port in shared[:4]:
        who = names[(addr, port)]
        if port is not None:
            addr = ("[%s]:%d" if is_ipv6(addr) else "%s:%d") % (addr, port)
        said.append("%s is %s" % (addr, ", ".join(who[:8])
                                  + (" ..." if len(who) > 8 else "")))
    count = sum(len(names[k]) for k in shared)
    sys.stderr.write(
        "[%s] %d names are %s (%s%s): a machine answers once under "
        "each of its names, and agrees with itself\n"
        % (PROG, count, "one address" if len(shared) == 1
           else "%d addresses" % len(shared), "; ".join(said),
           "; ..." if len(shared) > 4 else ""))


# ---------------------------------------------------------------------------
# Normalization
# ---------------------------------------------------------------------------
#
# Raw outputs almost never match byte for byte -- a hostname, a timestamp or
# a pid is usually enough to make every host look unique.  These run in a
# fixed order, and the active ones are always printed with the result.
#
# canonical copy of the timestamp table: binnacle/logtriage.py TIME_MASKS.
# The epoch entry at the end of this one is deliberately *not* in the
# canonical copy: logtriage's own number mask already covers it, and this
# table needs it because every tool here stamps its CSV with an epoch.

TIME_MASKS = [
    re.compile(r"\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?"
               r"(?:Z|[+-]\d{2}:?\d{2})?"),
    re.compile(r"\b[A-Z][a-z]{2}\s{1,2}\d{1,2} \d{2}:\d{2}:\d{2}\b"),
    re.compile(r"\[\d{2}/[A-Z][a-z]{2}/\d{4}:\d{2}:\d{2}:\d{2} [+-]\d{4}\]"),
    re.compile(r"\[\s*\d+\.\d{6}\]"),
    re.compile(r"\b\d{2}:\d{2}:\d{2}(?:\.\d+)?\b"),
    # Epoch seconds.  Every tool in this package stamps its CSV with one,
    # and two hosts answering either side of a tick would otherwise land in
    # different groups for no reason connected to what is wrong with them.
    # Narrowed to the 1_000_000_000-1_999_999_999 range -- 2001 to 2033 --
    # so an ordinary ten-digit number is not silently masked as a date.
    re.compile(r"\b1\d{9}\b"),
]

ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
NUM_RE = re.compile(r"[+-]?\b\d+(?:\.\d+)?\b")
WS_RE = re.compile(r"[ \t]+")


def active_normalizations(args):
    names = []
    for flag, label in (("strip_ansi", "strip-ansi"), ("trim", "trim"),
                        ("squeeze_ws", "squeeze-ws"),
                        ("sort_lines", "sort-lines"),
                        ("ignore_case", "ignore-case"),
                        ("drop_empty", "drop-empty"),
                        ("mask_hosts", "mask-hosts"),
                        ("mask_times", "mask-times"),
                        ("mask_numbers", "mask-numbers")):
        if getattr(args, flag, False):
            names.append(label)
    if args.scrub:
        names.append("scrub x%d" % len(args.scrub))
    for flag, label in (("grep", "grep"), ("vgrep", "vgrep"),
                        ("head", "head"), ("tail", "tail"),
                        ("field", "field")):
        if getattr(args, flag, None) is not None:
            names.append(label)
    return names or ["none (byte-exact)"]


def normalize(text, host, args):
    if args.strip_ansi:
        text = ANSI_RE.sub("", text)

    lines = text.splitlines()
    if args.vgrep:
        rx = re.compile(args.vgrep)
        lines = [l for l in lines if not rx.search(l)]
    if args.grep:
        rx = re.compile(args.grep)
        lines = [l for l in lines if rx.search(l)]
    if args.head is not None:
        lines = lines[:args.head]
    if args.tail is not None:
        lines = lines[-args.tail:] if args.tail else []
    if args.field is not None:
        picked = []
        for l in lines:
            parts = l.split()
            picked.append(parts[args.field - 1]
                          if 0 < args.field <= len(parts) else "")
        lines = picked

    if args.mask_hosts and host is not None:
        # Per host, and before hashing: without this, anything that echoes
        # the machine's own name can never agree with anything.
        #
        # Bounded, never a bare substring.  A plain replace turns a host
        # called "sql" into %HOST% inside "postgresql" and a host called
        # "a" into %HOST% inside every word containing an a -- which
        # corrupts the comparison instead of enabling it, and does so
        # differently on each host, producing exactly the spurious groups
        # it was meant to remove.
        #
        # The boundary is written out rather than using \b, because \b is
        # defined against word characters and half these tokens do not
        # start with one: \b::1\b can never match, so an IPv6 address
        # would silently stop being masked.  A trailing dot is deliberately
        # allowed, so a bare name still masks the first label of its own
        # FQDN -- that prefix is the part that differs between hosts, and
        # the domain after it is what they have in common.
        #
        # Single characters are skipped: they appear in ordinary prose far
        # more often than they appear as a hostname.
        for token in sorted(filter(None, {host.name, host.addr,
                                          host.name.split(".")[0]}),
                            key=len, reverse=True):
            if len(token) < 2:
                continue
            rx = re.compile(r"(?<![\w.-])%s(?!\w)" % re.escape(token))
            lines = [rx.sub("%HOST%", l) for l in lines]
    if args.mask_times:
        for rx in TIME_MASKS:
            lines = [rx.sub("<TS>", l) for l in lines]
    for pat in (args.scrub or []):
        rx = re.compile(pat)
        lines = [rx.sub("%X%", l) for l in lines]
    if args.mask_numbers:
        lines = [NUM_RE.sub("#", l) for l in lines]
    if args.ignore_case:
        lines = [l.lower() for l in lines]
    if args.squeeze_ws:
        lines = [WS_RE.sub(" ", l) for l in lines]
    if args.trim:
        lines = [l.rstrip() for l in lines]
    if args.drop_empty:
        lines = [l for l in lines if l.strip()]
    if args.sort_lines:
        lines = sorted(lines)
    if args.trim:
        while lines and not lines[-1].strip():
            lines.pop()
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# Running
# ---------------------------------------------------------------------------

class Result(object):
    __slots__ = ("host", "outcome", "rc", "stdout", "stderr", "duration",
                 "norm", "digest", "group", "pull_error", "emptied",
                 "cleanup_error", "left_running", "preamble")

    def __init__(self, host):
        self.host = host
        self.outcome = OK
        self.rc = 0
        self.stdout = ""
        self.stderr = ""
        self.duration = 0.0
        self.norm = ""
        self.digest = ""
        self.group = None
        # This host said something and the normalizations removed all of
        # it.  Not the same as a host that printed nothing: that is an
        # answer, and hosts agreeing on it agree.  This is the comparison
        # being destroyed on the way to the comparison.
        self.emptied = False
        # Why --pull brought nothing back from this host, if it did not.
        # Deliberately not part of the outcome: the command ran and its
        # answer is real, so folding a failed copy into it would move the
        # host into a group it does not belong in.
        self.pull_error = ""
        # Why this run's directory is still on this host, if it is: the
        # cleanup was refused (see guarded_rm) or failed.  Kept out of the
        # outcome for the same reason as pull_error.
        self.cleanup_error = ""
        # agree gave up on the command (past --timeout or --max-output)
        # and could not confirm it stopped on the host: it may still be
        # running there.  The why is in stderr.
        self.left_running = False
        # How many bytes this host's login shell printed before the
        # command, which were dropped.  Only counted, for the one
        # line run_fleet says about it: never part of the answer, the
        # outcome or any output.
        self.preamble = 0


class Runner(object):
    def __init__(self, args):
        self.args = args
        self.ssh = (args.ssh or "ssh").split()
        self.scp = (args.scp or "scp").split()
        self.user = args.user
        self.timeout = args.timeout
        self.max_output = args.max_output
        self.remote_dir = args.remote_dir
        # Pushed files go in a directory of this run's own under
        # --remote-dir, and only that is removed afterwards: never
        # --remote-dir itself (~/bin, say, and everything in it), nor a
        # directory another run is working in.  The run id names the
        # directory and is written into it, in SENTINEL, when it is made;
        # cleanup removes a directory only if it is still this run's (see
        # guarded_rm).  quarterdeck's fleet.py does the same.
        self.run_id = secrets.token_hex(6)
        self.work_dir = "%s/agree.%s" % (self.remote_dir.rstrip("/"),
                                         self.run_id)
        # hosts where this run made its directory -> whether it made
        # --remote-dir too (then that goes again, if it is empty)
        self._made = {}
        sudo = getattr(args, "sudo", False)
        sudo_user = getattr(args, "sudo_user", None)
        # Under --sudo the command may leave root's files in the run's
        # directory, so cleanup runs under the same `sudo -n`, or they
        # would stay.  Under --sudo-user the directory has to be readable
        # by that user (755), and it cannot write there, so everything in
        # it is still the ssh user's own and cleanup runs as that user.
        self.cleanup_sudo = bool(sudo) and not sudo_user
        self.dir_mode = "755" if sudo and sudo_user else "700"
        # The command runs under `sudo -n` (run_fleet), so the stop does
        # too, or it could not signal what root or --sudo-user started.
        self.stop_sudo = (("sudo -n -u %s" % shlex.quote(sudo_user))
                          if sudo and sudo_user else
                          "sudo -n" if sudo else "")
        # the line every command sends first (MARK_SH): this run's own, so
        # nothing a host prints can be taken for it.  Not anchored to the
        # start of a line: a startup file whose last word has no newline
        # (`printf Welcome`) puts the line straight after it.
        self.mark = "agree.%s.pgid" % self.run_id
        self._mark_re = re.compile(
            re.escape(self.mark.encode()) + b" ([0-9]+) ([0-9]+)\n")
        # The longest the line can be (pid and group of up to 20 digits
        # each): past HEAD_MAX, this much is held back at a time so the
        # line is still taken off when it comes across two reads.
        self._mark_max = len(self.mark) + 43
        # Drop what the login shell prints before the command,
        # unless --keep-preamble: then the command goes out as in 0.11.0.
        self.cut = not getattr(args, "keep_preamble", False)

    def target(self, host):
        """ssh takes a bare address, v6 included: `ssh user@2001:db8::1`."""
        return "%s@%s" % (self.user, host.addr) if self.user else host.addr

    def scp_target(self, host):
        """scp splits its argument on the last colon to find the path, so a
        v6 literal has to be bracketed or the address loses its tail."""
        addr = "[%s]" % host.addr if is_ipv6(host.addr) else host.addr
        return "%s@%s" % (self.user, addr) if self.user else addr

    def ssh_argv(self, host, command):
        argv = list(self.ssh) + SSH_OPTS
        if host.port:
            argv += ["-p", str(host.port)]
        argv += [self.target(host), command]
        return argv

    def _exec(self, argv, timeout, marked=False):
        """Bounded capture: one runaway host must not sink the whole run.

        communicate() holds everything a child ever prints, so a single
        box caught in a log storm -- exactly the kind of box this tool is
        pointed at -- could grow this process by gigabytes, multiplied by
        --jobs.  Output is read incrementally and cut at --max-output;
        a host that blows the cap is reported as such, because grouping
        the front half of a flood would be an answer to a question nobody
        asked.  -> (rc, stdout, stderr)
        """
        return self._capture(argv, timeout, marked)[:3]

    def _capture(self, argv, timeout, marked=False):
        """_exec, and for a command sent after the start line (`marked`:
        command_for, _remote), the process group the host said it runs in,
        with that line taken off: -> (rc, stdout, stderr, group, cut).
        Unless --keep-preamble, the line came on stdout too, and on each
        stream what came before it -- the login shell talking --
        is dropped; `cut` is how many bytes of it there were.  The group
        is None when the line never came, and 0 when the shell does not
        lead a group of its own.  Past the deadline rc is TimedOut, past
        --max-output Flooded; either way ssh is killed here, and the
        command is not: run_one stops that (Runner.stop)."""
        limit = int(self.max_output)
        try:
            p = subprocess.Popen(argv, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE,
                                 stdin=subprocess.DEVNULL)
        except OSError as exc:
            return 127, "", str(exc), None, 0
        chunks = {p.stdout: [], p.stderr: []}
        sizes = {p.stdout: 0, p.stderr: 0}
        deadline = time.monotonic() + timeout
        flooded = False
        # A stream the line is still looked for on is held here, uncounted,
        # until it has come and been taken off, or the stream ended: at
        # first all of it, and once HEAD_MAX has come without it (`late`:
        # no cut now) only the tail the line could be split across.  What
        # is let through counts against --max-output exactly as before.
        held = {}
        if marked:
            held[p.stderr] = b""
            if self.cut:
                held[p.stdout] = b""
        late = set()
        group = [None]
        cut = [0]

        def take(f, data):
            room = limit - sizes[f]
            if room > 0:
                chunks[f].append(data[:room])
            sizes[f] += len(data)
            return sizes[f] > limit

        def look(f, data):
            """DATA came on F (b"" at its end) while the line is still
            looked for there -> whether that went past --max-output."""
            buf = held[f] + data
            m = self._mark_re.search(buf)
            if m:
                del held[f]
                if group[0] is None:
                    pid, pgid = int(m.group(1)), int(m.group(2))
                    # 0: the line came, but its shell leads no group of
                    # its own
                    group[0] = pgid if pid == pgid > 1 else 0
                if self.cut and f not in late and m.start() <= HEAD_MAX:
                    cut[0] += m.start()
                    return take(f, buf[m.end():])
                return take(f, buf[:m.start()] + buf[m.end():])
            if not data:
                del held[f]
                return take(f, buf)
            if f not in late and len(buf) < HEAD_MAX:
                held[f] = buf
                return False
            late.add(f)
            keep = min(len(buf), self._mark_max)
            held[f] = buf[len(buf) - keep:]
            return take(f, buf[:len(buf) - keep])

        # selectors rather than select(): with --jobs worth of children a
        # descriptor number can pass select()'s 1024 ceiling
        sel = selectors.DefaultSelector()
        sel.register(p.stdout, selectors.EVENT_READ)
        sel.register(p.stderr, selectors.EVENT_READ)
        open_count = 2
        timed_out = False
        while open_count:
            left = deadline - time.monotonic()
            if left <= 0:
                timed_out = True
                break
            for key, _ in sel.select(left):
                f = key.fileobj
                chunk = os.read(f.fileno(), 65536)
                if not chunk:
                    sel.unregister(f)
                    open_count -= 1
                if f in held:
                    flooded = look(f, chunk) or flooded
                elif chunk:
                    flooded = take(f, chunk) or flooded
            if flooded:
                break
        sel.close()
        rc = None
        if not timed_out and not flooded:
            try:
                rc = p.wait(timeout=max(1.0, deadline - time.monotonic()))
            except subprocess.TimeoutExpired:
                # both streams ended but ssh did not: the command closed
                # them and ran on, past the deadline
                timed_out = True
        if timed_out or flooded:
            p.kill()
            p.wait()
        for f in (p.stdout, p.stderr):
            f.close()

        def text(f):
            return b"".join(chunks[f]).decode("utf-8-sig", "replace")

        if flooded:
            return (Flooded(125), "", "output exceeded --max-output (%d "
                    "bytes)" % limit, group[0], cut[0])
        if timed_out:
            return (TimedOut(124), "", "timed out after %ss" % timeout,
                    group[0], cut[0])
        return rc, text(p.stdout), text(p.stderr), group[0], cut[0]

    def stop(self, host, group):
        """Stop a command agree gave up on, on the host: TERM to its
        process group, then KILL (STOP_SH), by a second ssh.  Under --sudo
        the stop runs under the same `sudo -n` as the command; under
        --sudo-user it then runs once more as the ssh user, whose login
        shell that user cannot signal.  -> '' when nothing of it is left
        there, else why agree cannot say so."""
        if group is None:
            return ("it never said it had started there, so %s could not "
                    "stop it if it did" % PROG)
        if not group:
            return ("its shell there was not seen to lead a process group "
                    "of its own, so %s would not signal it" % PROG)
        script = STOP_SH % group
        plain = "sh -c %s" % shlex.quote(script)
        tries = [plain]
        if self.stop_sudo:
            tries = ["%s %s" % (self.stop_sudo, plain)]
            if self.stop_sudo != "sudo -n":
                tries.append(plain)
        for cmd in tries:
            rc, _, err = self._remote(host, cmd, STOP_TIMEOUT)
            if rc == 0:
                return ""
        last = (err or "").strip().splitlines()
        why = last[-1].strip() if last else "exit %d" % rc
        if why.startswith("agree: "):
            why = why[len("agree: "):]
        if isinstance(rc, TimedOut):
            why = "the stop itself timed out"
        return "%s could not stop it (%s)" % (PROG, why)

    def command_for(self, command, pushed=False, marked=True):
        """What runs on a host.  When files were pushed, $AGREE_DIR names
        this run's directory, so `--push x -- '"$AGREE_DIR"/x'` finds x
        wherever the run id put it.  The command still runs where it always
        did, in the login directory, so a relative path in its arguments
        (`--from-facts facts.json`) means what it meant before.  It goes
        after the start line (start_line), which --dry-run leaves out
        (`marked`) so the command can be read."""
        if pushed:
            command = "AGREE_DIR=%s; export AGREE_DIR; %s" % (
                shlex.quote(self.work_dir), command)
        if not marked:
            return command
        return self.start_line() + command

    def start_line(self):
        """The `sh -c` a command goes out after: the line naming its
        process group on stderr (MARK_SH), and the same line on stdout
        (MARK_OUT_SH) unless --keep-preamble, so that what the login shell
        printed before it can be told from the command's answer."""
        sh = MARK_SH % self.mark
        if self.cut:
            sh += MARK_OUT_SH % self.mark
        return "sh -c %s; " % shlex.quote(sh)

    def _remote(self, host, cmd, timeout):
        """One of agree's own commands on a host -- making the run's
        directory, chmod, cleanup, the stop -- after the start line too,
        so a greeting is never taken for its error.  Under --keep-preamble
        it goes out bare, as in 0.11.0.  -> (rc, stdout, stderr)"""
        if self.cut:
            cmd = self.start_line() + cmd
        return self._exec(self.ssh_argv(host, cmd), timeout, marked=self.cut)

    def push_files(self, host, files):
        for f in files:
            if os.path.basename(f) == SENTINEL:
                return 1, ("%s: cannot push a file named %s: it is the mark "
                           "%s leaves in its own directory"
                           % (PROG, SENTINEL, PROG))
        d, w = shlex.quote(self.remote_dir), shlex.quote(self.work_dir)
        s = shlex.quote("%s/%s" % (self.work_dir, SENTINEL))
        # A plain mkdir -- never -p -- for the run's directory: it refuses
        # a path that is there already, so nothing someone else put there
        # (a directory, a link) is written into, and the sentinel goes in
        # the moment the directory exists.
        cmd = ("{ [ -d %s ] || echo agree-made-parent; } && mkdir -p %s && "
               "{ { mkdir -m %s %s && printf '%%s\\n' %s > %s; } || "
               "{ echo %s >&2; exit 1; }; }") % (
                   d, d, self.dir_mode, w, shlex.quote(self.run_id), s,
                   shlex.quote("agree: could not make this run's directory %s"
                               % self.work_dir))
        rc, out, err = self._remote(host, cmd, 60)
        if rc != 0:
            return rc, err
        self._made[host.name] = "agree-made-parent" in out
        dest = "%s:%s/" % (self.scp_target(host), self.work_dir)
        argv = list(self.scp) + SSH_OPTS
        if host.port:
            argv += ["-P", str(host.port)]
        argv += ["-q"] + list(files) + [dest]
        rc, _, err = self._exec(argv, max(60, self.timeout))
        if rc != 0:
            return rc, err
        names = " ".join(shlex.quote("%s/%s" % (self.work_dir,
                                                os.path.basename(f)))
                         for f in files)
        return self._remote(host, "chmod +x %s" % names, 60)[0:3:2]

    def cleanup(self, host):
        """Remove this run's directory from a host, and --remote-dir too if
        this run made it and it is empty now.  The checks of guarded_rm run
        on the host, under the same sudo as the delete, so a directory that
        is not this run's is refused there and reported, not removed.
        -> why it is still there, or ''."""
        if host.name not in self._made:
            return ""
        cmd = guarded_rm(self.work_dir, self.run_id)
        if self._made[host.name]:
            cmd += " && { rmdir %s 2>/dev/null || true; }" % shlex.quote(
                self.remote_dir)
        if self.cleanup_sudo:
            cmd = "sudo -n sh -c %s" % shlex.quote(cmd)
        rc, _, err = self._remote(host, cmd, 60)
        if rc == 0:
            return ""
        lines = (err or "").strip().splitlines()
        return "could not remove %s: %s" % (
            self.work_dir, lines[-1] if lines else "exit %d" % rc)

    def pull_files(self, host, pattern, outdir, pushed=False):
        """Copy matching files back -- from the run's directory, $AGREE_DIR
        to the command, when files were pushed, else from --remote-dir.
        -> "" or why nothing came back.

        Making the directory can fail too, and it fails in a worker
        thread: letting that OSError out ends the whole run with a
        traceback instead of a report, over one host's directory.
        """
        hostdir = os.path.join(outdir, host.name)
        try:
            os.makedirs(hostdir, exist_ok=True)
        except OSError as exc:
            return "cannot make %s: %s" % (hostdir, exc)
        src = "%s:%s/%s" % (self.scp_target(host),
                             self.work_dir if pushed else self.remote_dir,
                             pattern)
        argv = list(self.scp) + SSH_OPTS
        if host.port:
            argv += ["-P", str(host.port)]
        argv += ["-q", src, hostdir + "/"]
        rc, _, err = self._exec(argv, max(60, self.timeout))
        if rc == 0:
            return ""
        first = (err or "").strip().splitlines()
        return first[0][:120] if first else "scp exited %d" % rc

    def run_one(self, host, command, push=None, pull=None, cleanup=True):
        r = Result(host)
        t0 = time.monotonic()
        if push:
            rc, err = self.push_files(host, push)
            if rc != 0:
                # The push's first step is an ssh like any other, so a host
                # that cannot be reached at all fails here -- and is
                # unreachable, as it would be without a push, not a copy
                # that went wrong on a host that answered.
                r.outcome = (UNREACHABLE if _ssh_failed(rc, "", err)
                             else PUSH_FAILED)
                r.rc = rc
                r.stderr = err
                if cleanup:
                    # what got there before it failed is not left behind
                    r.cleanup_error = self.cleanup(host)
                r.duration = time.monotonic() - t0
                return r
        rc, out, err, group, r.preamble = self._capture(
            self.ssh_argv(host, self.command_for(command, bool(push))),
            self.timeout, marked=True)
        r.rc, r.stdout, r.stderr = rc, out, err
        if isinstance(rc, (TimedOut, Flooded)):
            # agree has given up on it, and killed its ssh; the command is
            # stopped on the host too, before its directory goes, or the
            # host's error says it may not be
            why = self.stop(host, group)
            if why:
                r.left_running = True
                r.stderr = "%s, and may still be running on the host: %s" % (
                    err, why)
                if push and cleanup:
                    r.cleanup_error = ("left %s there, since the command in "
                                       "it may still be running"
                                       % self.work_dir)
                    cleanup = False
            else:
                r.stderr = "%s; %s stopped it on the host" % (err, PROG)
        if pull:
            r.pull_error = self.pull_files(host, pull, self.args.pull_dir,
                                           bool(push))
        if push and cleanup:
            r.cleanup_error = self.cleanup(host)
        r.duration = time.monotonic() - t0

        # By what agree did, not by the number: a command that exits 124
        # itself (timeout(1) does, and so does anything wrapping it)
        # answered, and failed, and is not "never answered".
        if isinstance(rc, TimedOut):
            r.outcome = TIMEOUT
        elif _ssh_failed(rc, out, err):
            r.outcome = UNREACHABLE
        elif rc != 0:
            r.outcome = FAILED
        return r


def _ssh_failed(rc, out, err):
    """Did ssh fail to reach the host, rather than the command fail on it?

    255 is ssh's own failure code; anything from the remote shell comes
    back as that command's status instead.  127 with nothing on stdout is
    an ssh that could not be started at all."""
    if not (rc == 255 or (rc == 127 and not out)):
        return False
    low = (err or "").lower()
    return ("connect" in low or "resolve" in low or "route" in low
            or "refused" in low or "timed out" in low
            or "permission denied" in low or not out)


def guarded_rm(work_dir, run_id):
    """The shell that removes a run's directory on a host, and nothing else.

    It deletes only when every check holds, on the host itself: the path's
    last part is exactly `agree.<run id>` (so never `/`, `~`, an empty path
    or --remote-dir itself), no part of it is `..`, it is a directory and
    not a symlink, and it holds SENTINEL, a plain file, with this run's id.
    A directory that is not there is nothing to remove.  Anything else is
    refused with an `agree: refusing to remove` line on stderr and exit 3,
    which cleanup reports.  This is the one `rm -rf` agree sends to a host
    (quarterdeck's fleet.guarded_rm, which this copies).
    """
    w = shlex.quote(work_dir)
    s = shlex.quote("%s/%s" % (work_dir, SENTINEL))
    rid = shlex.quote(run_id)
    name = shlex.quote("agree." + run_id)

    def refuse(why):
        return "{ echo %s >&2; exit 3; }" % shlex.quote(
            "agree: refusing to remove %s: %s" % (work_dir, why))

    return (
        "( w=%s; "
        "case \"/$w\" in */%s) ;; *) %s ;; esac; "
        "case \"/$w/\" in */../*) %s ;; esac; "
        "if [ ! -e \"$w\" ] && [ ! -L \"$w\" ]; then exit 0; fi; "
        "[ ! -L \"$w\" ] || %s; "
        "[ -d \"$w\" ] || %s; "
        "[ -f %s ] && [ ! -L %s ] || %s; "
        "[ \"$(cat %s)\" = %s ] || %s; "
        "rm -rf -- \"$w\" )") % (
            w, name, refuse("not this run's agree.%s directory" % run_id),
            refuse("the path has a .. in it"),
            refuse("it is a symlink"),
            refuse("it is not a directory"),
            s, s, refuse("it holds no %s" % SENTINEL),
            s, rid, refuse("its %s is another run's" % SENTINEL))


def say_preamble(results):
    """One line on stderr naming the hosts whose login shell printed
    before the command, and nothing when none did.  Not a
    finding: the host keeps the group and the outcome its command earned,
    and the line is not in any report, CSV or JSON.  It is said so the
    startup file can be quieted, rather than dropped silently."""
    said = [r.host.name for r in results if r.preamble]
    if not said:
        return
    one = len(said) == 1
    sys.stderr.write(
        "[%s] %s printed before the command (%s): dropped from %s "
        "(--keep-preamble keeps it)\n"
        % (PROG, "1 host's login shell" if one else
           "%d hosts' login shells" % len(said),
           ", ".join(said[:8]) + (" ..." if len(said) > 8 else ""),
           "its answer" if one else "their answers"))


def fan_out(hosts, fn, jobs, quiet=False):
    """Capped concurrency, results in host-list order.

    Order matters more than it looks: two runs of the same command over the
    same list must produce byte-identical reports, or you cannot diff
    yesterday's against today's.
    """
    workers = max(1, min(jobs, len(hosts)))
    done = [0]
    total = len(hosts)

    def wrapped(h):
        try:
            return fn(h)
        finally:
            done[0] += 1
            if not quiet:
                progress("%d/%d done" % (done[0], total))

    with ThreadPoolExecutor(max_workers=workers) as pool:
        results = list(pool.map(wrapped, hosts))
    if not quiet:
        progress_done()
    return results


# ---------------------------------------------------------------------------
# Consensus
# ---------------------------------------------------------------------------

class Group(object):
    def __init__(self, gid, key, results):
        self.id = gid
        self.outcome, self.digest = key
        self.results = results
        self.baseline = False

    @property
    def size(self):
        return len(self.results)

    @property
    def hosts(self):
        return [r.host.name for r in self.results]

    @property
    def sample(self):
        return self.results[0]


def group_results(results, args):
    for r in results:
        base = r.stdout
        if args.stderr_mode == "merge":
            base = base + r.stderr
        r.norm = normalize(base, r.host, args)
        r.emptied = bool(base.strip()) and not r.norm.strip()
        # Group on outcome as well as content: two hosts with identical
        # stdout but different exit codes did not give the same answer, and
        # merging them hides that.
        r.digest = hashlib.sha256(
            r.norm.encode("utf-8", "replace")).hexdigest()[:12]

    buckets = {}
    order = []
    for i, r in enumerate(results):
        key = (r.outcome if r.outcome != OK else OK,
               r.digest if r.outcome == OK else r.outcome + str(r.rc))
        if key not in buckets:
            buckets[key] = []
            order.append((key, i))
        buckets[key].append(r)

    ranked = sorted(order, key=lambda kv: (-len(buckets[kv[0]]), kv[1]))
    groups = []
    for gid, (key, _) in enumerate(ranked, 1):
        g = Group(gid, key, buckets[key])
        for r in g.results:
            r.group = gid
        groups.append(g)
    # The baseline is the largest *successful* group; a fleet where most
    # hosts failed should still diff against the ones that worked.  Only
    # when it is the largest outright: on a tie -- four hosts one way, four
    # the other -- the first to answer used to become the baseline, and the
    # advice then told you to "fix" the other half, which may well be the
    # half that is right.  A tie has no baseline (see tied_groups).
    ok = [g for g in groups if g.outcome == OK]
    if ok and (len(ok) == 1 or ok[1].size < ok[0].size):
        ok[0].baseline = True
    return groups


def tied_groups(groups):
    """The successful groups sharing the largest size, when more than one
    does: a fleet split with no majority.  [] otherwise."""
    ok = [g for g in groups if g.outcome == OK]
    if len(ok) < 2 or ok[1].size < ok[0].size:
        return []
    return [g for g in ok if g.size == ok[0].size]


def _stderr_beside(g, args):
    """What a successful group's hosts wrote on stderr, under --stderr
    separate: one line, beside the group.

    It is not part of the comparison -- hosts agreeing on stdout agree --
    but it is not thrown away either.  Until it was shown, `separate`
    did exactly what `ignore` did: a host that answered and warned on the
    way looked no different from one that only answered.  merge has
    already folded it into the answer, and ignore is how to say it is not
    wanted."""
    if args.stderr_mode != "separate":
        return []
    said = [r for r in g.results if (r.stderr or "").strip()]
    if not said:
        return []
    first = said[0].stderr.strip().splitlines()[0]
    return ["    stderr (%d of %s): %s"
            % (len(said), _n(g.size, "host"), first[:150])]


def render_groups(groups, args, meta):
    out = []
    total = sum(g.size for g in groups)
    biggest = max((g.size for g in groups if g.outcome == OK), default=0)
    out.append("%s -- %s, %s, %d agree%s      [normalized: %s]"
               % (PROG, _n(total, "host"), _n(len(groups), "group"),
                  biggest, "s" if biggest == 1 else "",
                  ", ".join(meta["norms"])))
    out.append("        %s%s"
               % (meta["command"][:60],
                  "   %.1fs, %s" % (meta["elapsed"], _n(meta["jobs"], "job"))))
    out.append("")

    baseline = next((g for g in groups if g.baseline), None)
    tied = tied_groups(groups)
    # With no majority the others are still diffed, against the first of
    # the tied groups -- named as itself, never as the baseline.
    ref = baseline or (tied[0] if tied else None)
    for g in groups:
        tag = ("   <- baseline" if g.baseline else
               "   <- tied, no majority" if g in tied else "")
        label = g.outcome if g.outcome != OK else "ok"
        extra = ""
        if g.outcome == FAILED:
            label = "exit:%d" % g.sample.rc
        out.append("  GROUP %-3d %3d host%s  %-12s %s%s"
                   % (g.id, g.size, " " if g.size == 1 else "s", label,
                      "d=%s" % g.digest if g.outcome == OK else "", tag))
        hosts = g.hosts
        shown = hosts if (args.show_hosts or len(hosts) <= 6) else hosts[:5]
        line = "    hosts: %s" % " ".join(shown)
        if len(shown) < len(hosts):
            line += " ... (+%d, --show-hosts)" % (len(hosts) - len(shown))
        out.append(line)

        if g.outcome != OK:
            err = (g.sample.stderr or "").strip().splitlines()
            if err:
                out.append("    %s" % err[0][:150])
            out.append("")
            continue

        if args.full or ref is None or g is ref:
            body = g.sample.norm.splitlines()
            for l in body[:args.max_diff_lines]:
                out.append("    %s" % l[:160])
            if len(body) > args.max_diff_lines:
                out.append("    ... (%s, --full)"
                           % _n(len(body) - args.max_diff_lines, "more line"))
        else:
            diff = list(difflib.unified_diff(
                ref.sample.norm.splitlines(),
                g.sample.norm.splitlines(),
                fromfile="baseline" if ref is baseline else "group %d" % ref.id,
                tofile="group %d" % g.id, lineterm="", n=1))
            shown_d = diff[:args.max_diff_lines]
            for l in shown_d:
                out.append("    %s" % l[:160])
            if len(diff) > len(shown_d):
                out.append("    ... (%s, --full)"
                           % _n(len(diff) - len(shown_d), "more line"))
        out.extend(_stderr_beside(g, args))
        out.append("")

    emptied = [r for g in groups for r in g.results if r.emptied]
    if emptied:
        out.append("  NOTHING LEFT  %d host%s said something and the "
                   "normalizations removed all of it."
                   % (len(emptied), "" if len(emptied) == 1 else "s"))
        out.append("    %s" % " ".join(r.host.name for r in emptied[:8]))
        if len(emptied) > 8:
            out.append("    ... and %d more" % (len(emptied) - 8))
        out.append("    Those hosts are grouped on an empty answer, so they "
                   "agree with each other")
        out.append("    whatever they actually said.  Active: %s"
                   % ", ".join(meta["norms"]))
        out.append("")

    # Grouping shows one sample's error for a whole group, so a host whose
    # command may still be running would hide behind one that was stopped.
    running = [r for g in groups for r in g.results if r.left_running]
    if running:
        out.append("  NOT STOPPED  the command may still be running on %d "
                   "host%s, where %s could not stop it:"
                   % (len(running), "" if len(running) == 1 else "s", PROG))
        for r in running[:5]:
            err = (r.stderr or "").strip().splitlines()
            out.append("    %-12s %s" % (r.host.name,
                                         (err[0] if err else "")[:160]))
        if len(running) > 5:
            out.append("    ... and %d more" % (len(running) - 5))
        out.append("")

    failed_pulls = [r for g in groups for r in g.results if r.pull_error]
    if failed_pulls:
        out.append("  PULL FAILED  %d host%s, so --pull brought nothing back "
                   "from %s:"
                   % (len(failed_pulls), "" if len(failed_pulls) == 1 else "s",
                      "it" if len(failed_pulls) == 1 else "them"))
        for r in failed_pulls[:5]:
            out.append("    %-12s %s" % (r.host.name, r.pull_error[:120]))
        if len(failed_pulls) > 5:
            out.append("    ... and %d more" % (len(failed_pulls) - 5))
        out.append("")

    left = [r for g in groups for r in g.results if r.cleanup_error]
    if left:
        out.append("  NOT CLEANED UP  %d host%s still hold%s this run's "
                   "directory:"
                   % (len(left), "" if len(left) == 1 else "s",
                      "s" if len(left) == 1 else ""))
        for r in left[:5]:
            out.append("    %-12s %s" % (r.host.name, r.cleanup_error[:160]))
        if len(left) > 5:
            out.append("    ... and %d more" % (len(left) - 5))
        out.append("")

    out.extend(_hints(groups, args, meta))
    return "\n".join(out)


def _some(names, most=3):
    """NAMES as a phrase: the first MOST of them, and how many more there
    are.  A sentence naming three hosts of a group of five has to say
    there are five, or the other two read as fine."""
    names = list(names)
    shown, rest = names[:most], len(names) - most
    if rest > 0:
        return "%s and %d more" % (", ".join(shown), rest)
    if len(shown) < 2:
        return "".join(shown)
    return "%s and %s" % (", ".join(shown[:-1]), shown[-1])


def _label(g):
    return "exit:%d" % g.sample.rc if g.outcome == FAILED else g.outcome


# How many groups WHAT TO DO NEXT goes into one by one, of those that
# differ and of those that failed.  The rest are still named, together in
# one line, so no group in the report is missing from the advice.
HINT_GROUPS = 3


def _hints(groups, args, meta):
    out = ["  WHAT TO DO NEXT"]
    ok_groups = [g for g in groups if g.outcome == OK]
    bad = [g for g in groups if g.outcome != OK]
    base = next((g for g in ok_groups if g.baseline), None)
    tied = tied_groups(groups)
    minorities = [g for g in ok_groups if g is not base] if base else []

    gone = [r for g in groups for r in g.results if r.emptied]

    if len(groups) == 1 and not bad and not gone:
        norms = meta["norms"]
        masked = "mask-numbers" in norms
        scrubbed = any(n.startswith("scrub") for n in norms)
        if masked or scrubbed:
            out.append("    * Every host agrees -- but you %s to get there, so "
                       "hosts differing only in %s would look identical.  "
                       "Re-run with --strict to check that is what you "
                       "wanted."
                       % (" and ".join(x for x in (
                           masked and "masked numbers",
                           scrubbed and "scrubbed text with --scrub") if x),
                          "a version or a count" if not scrubbed else
                          "what --scrub replaced" if not masked else
                          "a number or what --scrub replaced"))
        else:
            out.append("    * Every host gave the same answer.  Nothing to "
                       "chase here.")
    if tied:
        # Nobody is told to fix anything: four hosts against four is not a
        # majority and a minority, and the half that answered first is no
        # likelier to be the right one.
        out.append("    * No majority: %s have %s each and give different "
                   "answers, so the count cannot say which is right.  Decide "
                   "that from the diff above, then fix the hosts that do not "
                   "give it."
                   % (_some(["GROUP %d" % g.id for g in tied]),
                      _n(tied[0].size, "host")))
    for g in minorities[:HINT_GROUPS]:
        out.append("    * %s %s from the other %d.  If this is a version or "
                   "config check, %s to fix:"
                   % (_some(g.hosts), "differs" if g.size == 1 else "differ",
                      base.size, "that is the one" if g.size == 1 else
                      "those are the ones"))
        # Every host of the group, never the first few: this is the line
        # that gets pasted, and a fix pasted from it reaches only what it
        # names.
        out.append("      %s -S %s -- <the fix>" % (PROG, ",".join(g.hosts)))
    rest = minorities[HINT_GROUPS:]
    if rest:
        out.append("    * %s differ%s from the baseline too: %s.  Each is "
                   "diffed above."
                   % (_n(len(rest), "more group"), "s" if len(rest) == 1 else "",
                      "; ".join("%s (GROUP %d)" % (_some(g.hosts, 2), g.id)
                                for g in rest)))
    for g in bad[:HINT_GROUPS]:
        if g.outcome in (UNREACHABLE, TIMEOUT):
            out.append("    * %s never answered.  That is not \"fine because "
                       "it produced no output\" -- it is unknown.  Fix it or "
                       "take it out of the list."
                       % _some(g.hosts, 4))
        elif g.outcome == PUSH_FAILED:
            out.append("    * Could not copy files to %s, so the command "
                       "never ran there." % _some(g.hosts, 4))
        else:
            err = (g.sample.stderr or "").lower()
            if "password" in err and "sudo" in err:
                out.append("    * %s %s a sudo password, so %s not checked.  "
                           "That is a configuration difference in itself."
                           % (_some(g.hosts, 4),
                              "needs" if g.size == 1 else "need",
                              "it was" if g.size == 1 else "they were"))
            else:
                out.append("    * %s exited %d.  Read the error above before "
                           "trusting the groups."
                           % (_some(g.hosts, 4), g.sample.rc))
    rest = bad[HINT_GROUPS:]
    if rest:
        out.append("    * %s failed too: %s.  Each is shown above."
                   % (_n(len(rest), "more group"),
                      "; ".join("%s (%s)" % (_some(g.hosts, 2), _label(g))
                                for g in rest)))
    if gone:
        out.append("    * %d host%s agree on nothing: what they said was "
                   "normalized away, so what" % (len(gone),
                                                 "" if len(gone) == 1 else "s"))
        out.append("      this run compared was empty strings.  Loosen the "
                   "filter that did it,")
        out.append("      or drop it and read the output first.")
    running = [r for g in groups for r in g.results if r.left_running]
    if running:
        out.append("    * %s gave up on the command on %s and could not "
                   "confirm it stopped there.  It may still be running: "
                   "look before running it again."
                   % (PROG, _some((r.host.name for r in running), 4)))
    pulls = [r for g in groups for r in g.results if r.pull_error]
    if pulls:
        out.append("    * --pull brought nothing back from %s.  The command "
                   "still ran and its answer above is real; what is missing "
                   "is the files."
                   % _some((r.host.name for r in pulls), 4))
    left = [r for g in groups for r in g.results if r.cleanup_error]
    if left:
        out.append("    * This run's directory is still on %s.  %s removes "
                   "only a directory it made and marked, so it refused, or "
                   "could not, there.  Read why above before removing it "
                   "by hand."
                   % (_some((r.host.name for r in left), 4), PROG))
    if len(out) == 1:
        out.append("    * Nothing needs attention.")
    out.append("")
    return out


# ---------------------------------------------------------------------------
# Output files
# ---------------------------------------------------------------------------

CSV_FIELDS = ["host", "group_id", "outcome", "exit_code", "duration_s",
              "digest", "stdout_bytes", "stderr_bytes", "is_baseline"]


def _opened(path, newline=None):
    """PATH to write, or stdout when there is none (`-`).  -> (fh, close)"""
    if path:
        return io.open(path, "w", newline=newline, encoding="utf-8"), True
    return sys.stdout, False


def write_csv(results, groups, path):
    base = {g.id for g in groups if g.baseline}
    fh, close = _opened(path, newline="")
    try:
        w = csv.DictWriter(fh, fieldnames=CSV_FIELDS, lineterminator="\n")
        w.writeheader()
        for r in results:
            w.writerow({
                "host": r.host.name, "group_id": r.group,
                "outcome": r.outcome, "exit_code": r.rc,
                "duration_s": "%.2f" % r.duration, "digest": r.digest,
                "stdout_bytes": len(r.stdout), "stderr_bytes": len(r.stderr),
                "is_baseline": "1" if r.group in base else "0",
            })
    finally:
        if close:
            fh.close()


def write_json(results, groups, path, meta):
    doc = {
        "meta": meta,
        "groups": [{"id": g.id, "size": g.size, "outcome": g.outcome,
                    "digest": g.digest, "baseline": g.baseline,
                    "hosts": g.hosts,
                    "sample": g.sample.norm[:4000]} for g in groups],
        "hosts": [{"host": r.host.name, "group": r.group,
                   "outcome": r.outcome, "exit_code": r.rc,
                   "duration_s": round(r.duration, 3)} for r in results],
    }
    fh, close = _opened(path)
    try:
        fh.write(json.dumps(doc, indent=2, sort_keys=True, default=str) + "\n")
    finally:
        if close:
            fh.close()


def write_merged_csv(results, path):
    """Treat each host's stdout as a CSV and stack them under one header.

    ssh_host and the CSV's own host column are deliberately both kept: they
    differ (a login alias versus what the machine calls itself) and knowing
    which is which matters when they disagree.

    Rows are aligned by column *name*, not position.  These tools get
    scp'd to machines and stay there, so a fleet runs mixed versions, and
    stacking an older host's rows positionally files its values under the
    wrong headers.  A column a host does not have is left blank, and the
    skew is said out loud rather than silently misfiled.
    """
    header = ["ssh_host"]
    first_cols = None
    rows = []
    skewed = []
    unparsed = []
    for r in results:
        if r.outcome != OK or not r.stdout.strip():
            continue
        rdr = csv.DictReader(io.StringIO(r.stdout))
        cols = rdr.fieldnames
        # A host that printed something other than this CSV -- an error
        # message on stdout, a tool that exited 0 with a complaint -- must
        # not contribute its text as a *column*.  One field is not a CSV
        # header, and sharing nothing with the established schema is a
        # different tool's output rather than an older version of this one.
        if not cols or len(cols) < 2 or (
                first_cols is not None
                and not set(cols) & set(first_cols)):
            unparsed.append("%s: %s" % (r.host.name,
                                        (cols or [""])[0][:60]))
            continue
        for col in cols:
            if col not in header:
                header.append(col)
        if first_cols is None:
            first_cols = list(cols)
        elif list(cols) != first_cols:
            missing = [c for c in first_cols if c not in cols]
            extra = [c for c in cols if c not in first_cols]
            bits = []
            if missing:
                bits.append("lacks %s" % ",".join(missing))
            if extra:
                bits.append("adds %s" % ",".join(extra))
            skewed.append("%s %s" % (r.host.name, "; ".join(bits)
                                     or "reorders its columns"))
        for row in rdr:
            row.pop(None, None)        # cells past the host's own header
            if list(row.values()) == cols:
                continue               # a header line repeated mid-stream
            row["ssh_host"] = r.host.name
            rows.append(row)
    if first_cols is None:
        die("no host produced parseable CSV output", 1)
    if unparsed:
        sys.stderr.write("[%s] not merged, output is not this CSV: %s\n"
                         % (PROG, " / ".join(unparsed)))
    if skewed:
        sys.stderr.write("[%s] column skew across hosts (mixed tool "
                         "versions?): %s\n" % (PROG, " / ".join(skewed)))
    fh, close = _opened(path, newline="")
    try:
        w = csv.DictWriter(fh, fieldnames=header, restval="",
                           extrasaction="ignore", lineterminator="\n")
        w.writeheader()
        w.writerows(rows)
    finally:
        if close:
            fh.close()
    return len(rows)


# ---------------------------------------------------------------------------
# Safety
# ---------------------------------------------------------------------------
#
# This is a typo guard, not security: --yes defeats it and so does any
# amount of quoting cleverness.  It exists because `agree -- rm -rf /var/log`
# across 400 hosts at 3am is a different kind of bad day.

DANGER = [
    (r"\brm\s+(-\w+\s+)*-\w*[rf]", "rm -rf"),
    (r"\bmkfs(\.\w+)?\b", "mkfs"),
    (r"\bdd\b.*\bof=", "dd of="),
    (r">\s*/dev/[sh]d[a-z]", "writing to a raw disk"),
    (r"\b(shutdown|reboot|halt|poweroff)\b", "shutdown/reboot"),
    (r"\bsystemctl\s+(stop|restart|disable|mask)\b", "systemctl stop/restart"),
    (r"\b(apt|apt-get|yum|dnf|zypper)\b.*\b(remove|purge|erase)\b",
     "package removal"),
    (r"\buserdel\b|\bgroupdel\b", "user deletion"),
    (r"\bchmod\s+-R\b|\bchown\s+-R\b", "recursive chmod/chown"),
    (r"\btruncate\b", "truncate"),
    (r":\(\)\s*\{", "fork bomb"),
    (r"\biptables\s+-F\b|\bnft\s+flush\b", "firewall flush"),
]


def check_danger(command, args):
    for pat, label in DANGER:
        if re.search(pat, command):
            if args.yes:
                return
            extra = ""
            if not sys.stdin.isatty():
                extra = ("  (nothing is attached to this terminal, so there "
                         "is nobody to confirm)")
            die("refusing to run this on %s: it looks like %s.%s\n"
                "  If you meant it, add --yes:\n"
                "    %s --yes ... -- %s"
                % ("a fleet", label, extra, PROG, command), 2)


# ---------------------------------------------------------------------------
# Verbs
# ---------------------------------------------------------------------------

def cmd_hosts(args):
    for h in collect_hosts(args):
        if h.name == h.addr and not h.port:
            print(h.name)
        else:
            # A v6 address carrying a port has to be printed bracketed, or
            # this output does not round-trip: "fe80::1:2222" reads back as
            # a different address -- a valid one -- with no port at all,
            # and this verb exists to be fed to something else.
            addr = ("[%s]" % h.addr if h.port and is_ipv6(h.addr)
                    else h.addr)
            print("%s=%s%s" % (h.name, addr,
                               ":%d" % h.port if h.port else ""))
    return 0


# Only what decides whether a host can be used, so that hosts which can
# be used the same way are one group.  There was an `uptime` line too, and
# its clock, uptime and load are different on every host: every doctor
# came back one group per host and exit 1, whatever the fleet's state.
DOCTOR_SCRIPT = (
    "printf 'python3='; command -v python3 >/dev/null 2>&1 && echo yes || "
    "echo MISSING; "
    "printf 'sudo='; sudo -n true >/dev/null 2>&1 && echo nopasswd || "
    "echo needs-password; "
    "printf 'writable='; [ -w /var/tmp ] && echo yes || echo NO")


def cmd_doctor(args):
    # The answers are lines this script printed itself, so they are
    # compared byte for byte.  apply_presets has run by now, so setting
    # args.strict here -- as this once did -- changed nothing: the
    # normalizations are turned off directly instead.
    _strict(args)
    return run_fleet(args, DOCTOR_SCRIPT, label="doctor")


def bundled_tools():
    """The tools installed alongside this file, as their command names."""
    here = os.path.dirname(os.path.abspath(__file__))
    names = []
    try:
        for fn in sorted(os.listdir(here)):
            if fn.endswith(".py") and not fn.startswith("_"):
                names.append(fn[:-3].replace("_", "-"))
    except OSError:
        pass
    return names


def resolve_script(spec):
    """The file to push for SPEC.

    A path that names a file is taken literally.  Failing that, a bare
    name -- no directory part -- is looked up among the tools installed
    alongside this file, hyphen or underscore, `.py` optional.  That is
    what makes `agree script why-slow` work after `pip install binnacle`,
    where the caller has no idea which site-packages directory holds
    why_slow.py -- but this file is in it.
    """
    if os.path.isfile(spec):
        return spec
    if os.path.dirname(spec):
        die("no such script: %s" % spec)
    base = spec[:-3] if spec.endswith(".py") else spec
    cand = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        base.replace("-", "_") + ".py")
    if os.path.isfile(cand):
        return cand
    tools = bundled_tools()
    die("no such script or bundled tool: %s%s"
        % (spec, "  (bundled: %s)" % ", ".join(tools) if tools else ""))


def cmd_script(args):
    path = resolve_script(args.script_path)
    # The script lands in the run's own directory, which the command finds
    # as $AGREE_DIR (Runner.command_for).  Naming it through the variable
    # keeps the random run id out of the report, so two runs still diff
    # cleanly.  The variable is expanded before any sudo, by the login
    # shell, so it works under --sudo as well.
    remote = '"$AGREE_DIR"/%s' % shlex.quote(os.path.basename(path))
    extra = " ".join(shlex.quote(a) for a in args.command_argv)
    command = "%s %s" % (remote, extra) if extra else remote
    args.push = list(args.push or []) + [path]
    return run_fleet(args, command, label="script")


def cmd_run(args):
    if not args.command_argv:
        die("no command given (put it after --, e.g. %s -- uname -r)" % PROG)
    command = " ".join(args.command_argv) if len(args.command_argv) > 1 \
        else args.command_argv[0]
    return run_fleet(args, command)


def run_fleet(args, command, label=None):
    hosts = collect_hosts(args)
    if args.limit is not None and len(hosts) > args.limit and not args.yes:
        die("refusing to run across %d hosts (--limit %d); pass --yes to "
            "proceed" % (len(hosts), args.limit))
    check_danger(command, args)

    if args.sudo:
        prefix = "sudo -n -u %s " % shlex.quote(args.sudo_user) \
            if args.sudo_user else "sudo -n "
        command = prefix + command

    runner = Runner(args)

    if args.dry_run:
        for h in hosts:
            print(" ".join(shlex.quote(c) for c in runner.ssh_argv(
                h, runner.command_for(command, bool(args.push),
                                      marked=False))))
        return 0
    if args.push and args.keep_remote:
        sys.stderr.write("[%s] --keep-remote: what is pushed stays in %s on "
                         "each host\n" % (PROG, runner.work_dir))

    t0 = time.monotonic()
    results = fan_out(
        hosts,
        lambda h: runner.run_one(h, command, push=args.push,
                                 pull=args.pull,
                                 cleanup=not args.keep_remote),
        args.jobs, quiet=args.quiet)
    elapsed = time.monotonic() - t0
    say_preamble(results)

    groups = group_results(results, args)
    meta = {"command": command, "elapsed": round(elapsed, 2),
            "jobs": args.jobs, "hosts": len(hosts),
            "norms": active_normalizations(args), "label": label or "run"}

    # `-` is stdout ("" here, from _main), and then stdout carries that
    # document and nothing else: the report beside it would make it
    # unparseable.  Written to a file, the report still prints as usual.
    if args.merge_csv is not None:
        with _WriteGuard(args.merge_csv or None) as wg:
            n = write_merged_csv(results, wg.target)
        sys.stderr.write("[%s] merged %s %s\n"
                         % (PROG, _n(n, "row"),
                            "into " + args.merge_csv if args.merge_csv
                            else "to stdout"))
    if args.csv is not None:
        with _WriteGuard(args.csv or None) as wg:
            write_csv(results, groups, wg.target)
    if args.json is not None:
        with _WriteGuard(args.json or None) as wg:
            write_json(results, groups, wg.target, meta)
    if "" not in (args.merge_csv, args.csv, args.json):
        sys.stdout.write(render_groups(groups, args, meta) + "\n")

    failed = any(g.outcome != OK for g in groups)
    # A pull that brought nothing back is a failed run of what was asked
    # for, even where every host agreed about the command itself.
    failed = failed or any(r.pull_error for r in results)
    # So is a run that left its directory behind on a host.
    failed = failed or any(r.cleanup_error for r in results)
    diverged = len([g for g in groups if g.outcome == OK]) > 1
    # Hosts that agree because their answers were normalized away have not
    # been compared, and "unanimous" is the one thing this must not say
    # about them: 0 here would tell a script the fleet is consistent on
    # the strength of a comparison that never happened.
    diverged = diverged or any(r.emptied for r in results)
    if failed:
        return 3
    return 1 if diverged else 0


# ---------------------------------------------------------------------------
# watch: a saved probe set, a saved baseline, and a check against both
# ---------------------------------------------------------------------------
#
# `agree run` answers "who disagrees, right now?"
# once, for one command.  `watch` makes that a standing check: `watch
# record` runs a set of probes -- BIOS, CPU microcode, kernel, NIC driver
# and firmware, NIC settings -- across the fleet and saves every host's
# answers to a file; `watch check` runs the same probes again and reports
# two things:
#
#   changed      a host whose answer differs from its own in the baseline
#                (the regression watcher: it was A, it is B now)
#   disagrees    a host whose answer differs from the rest of the fleet's
#                (the drift checker), by the grouping `agree run` uses:
#                the largest group is the majority, the rest drifted
#
# with an exit status a cron job or a CI step can act on.  It is built on
# this file's own Runner, fan_out, normalize and group_results rather than
# copies of them, which is why it is a verb of agree and not a fifteenth
# file: a standalone tool could not import them (see the foot of this
# file).  `binnacle watch` hands straight through to it.
#
# The baseline is reckon's idea (--baseline): an earlier run's own output,
# refused if it is anything else, carrying when it was taken so the report
# can say "since".  What is saved is each host's raw answer, never a
# normalized one, so a check can be normalized differently from the
# record without recording again.
#
# One ssh per host, not one per probe: every probe runs in one `sh -c`,
# framed by lines carrying this run's id, which nothing a probe prints
# can forge, and split apart again here.

WATCH_HELP = """\
agree watch -- a standing check of what a fleet is running.

Usage: agree watch record --baseline FILE [OPTIONS]  save every host's answers
       agree watch check  --baseline FILE [OPTIONS]  who changed, who differs
       agree watch probes [PROBE OPTIONS]            print the probe set
       (binnacle watch ... is the same command)

`record` runs a set of probes across the fleet -- BIOS, CPU microcode,
kernel, NIC driver and firmware, NIC settings (ethtool) -- one ssh per host,
and saves each host's answers in FILE.  `check` runs the probes saved in
FILE again, on the hosts saved in FILE unless --servers/-S names others
(AGREE_SERVERS does not), and reports:

  CHANGED SINCE THE BASELINE   a host's answer is not what it was
  DISAGREES WITH ITS PEERS     a host's answer is not the majority's, by
                               the grouping `agree run` uses
  UNREACHABLE                  no answers at all: not compared, and never
                               counted as drift

Examples:
  agree watch record -b fleet.json --servers prod.txt
  agree watch check  -b fleet.json                  # from cron or CI
  agree watch record -b fleet.json --servers prod.txt --skip nic-settings \\
        --probe 'bmc = ipmitool mc info | grep -i firmware' --sudo
  agree watch probes > probes.txt; agree watch record --no-defaults \\
        --probes probes.txt -b fleet.json --servers prod.txt

Options (and every host and transport option of `agree run`):
  -b, --baseline FILE   the baseline to write (record) or read (check);
                        - is stdout (record, which then prints nothing
                        else) or stdin (check)
  --probes FILE         probes from FILE, one NAME = COMMAND per line, run
                        by sh, '#' comments; repeatable
  --probe NAME=COMMAND  one more probe; repeatable.  A probe of a name
                        already there replaces it
  --no-defaults         only the probes given, not the built-in set
  --skip NAME           leave a probe out; repeatable
  --json PATH           (check) the findings as JSON as well; - is
                        stdout, in place of the report
  --max-diff-lines N    truncate a long changed answer            (40)
  Normalization: as for `agree run` -- --loose, --strict, --sort-lines,
  --mask-numbers, --scrub RE ... -- applied to every probe's answer.
  --grep, --head, --field and the other slices are run's only.

`record` and `probes` take the probe flags; check refuses them, since it runs
exactly what was recorded -- record again to change the set.  The
baseline holds every answer raw, so a check may normalize differently.

Exit status
  0   record: every host answered.  check: no host changed, none differs
  1   check: a host changed since the baseline or differs from its peers
  2   usage error, or a FILE that is not a baseline
  3   record: some hosts could not be recorded (none at all: FILE is left
      as it was).  check: no drift, but some hosts could not be checked

Full manual: https://binnacle.readthedocs.io/en/latest/tools/agree.html#watch
"""

WATCH_FORMAT = "agree-watch-baseline/1"

# Every interface with a device behind it (no lo, no bridges, no veths),
# one block each, headed by its name.
_NIC_LOOP = ('for d in /sys/class/net/*/device; do [ -e "$d" ] || continue; '
             'i=${d%%/device}; i=${i##*/}; echo "$i:"; %s; done')

DEFAULT_PROBES = [
    ("bios", "cat /sys/class/dmi/id/bios_vendor /sys/class/dmi/id/bios_version"
             " /sys/class/dmi/id/bios_date"),
    ("microcode", "grep -m1 '^microcode' /proc/cpuinfo"),
    ("kernel", "uname -r"),
    ("nic-driver", _NIC_LOOP % (
        'if command -v ethtool >/dev/null 2>&1; then '
        'ethtool -i "$i" 2>&1 | grep -E "^(driver|version|firmware-version):"'
        ' | sed "s/^/  /"; else '
        'echo "  driver: $(basename "$(readlink "$d/driver")")"; fi')),
    ("nic-settings", _NIC_LOOP % (
        'echo "  mtu: $(cat /sys/class/net/$i/mtu)"; '
        'command -v ethtool >/dev/null 2>&1 || continue; '
        '{ ethtool "$i" | grep -E "Speed:|Duplex:|Auto-negotiation:"; '
        'ethtool -g "$i"; ethtool -l "$i"; ethtool -k "$i"; } 2>&1 '
        '| sed "s/^[[:space:]]*/  /"')),
]

PROBE_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")


def parse_probe(text, where):
    """'NAME = COMMAND' -> (name, command), or a refusal naming WHERE."""
    name, sep, command = text.partition("=")
    name, command = name.strip(), command.strip()
    if not sep or not command:
        die("%s: want NAME = COMMAND, got %r" % (where, text))
    if not PROBE_NAME_RE.match(name):
        die("%s: bad probe name %r (letters, digits and . _ -, starting "
            "with a letter or digit)" % (where, name))
    return name, command


def read_probe_file(path):
    try:
        with io.open(path, encoding="utf-8-sig") as f:
            lines = f.read().splitlines()
    except (OSError, UnicodeDecodeError) as exc:
        die("cannot read probe file %s: %s" % (path, exc))
    probes = []
    for n, line in enumerate(lines, 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        probes.append(parse_probe(line, "%s:%d" % (path, n)))
    return probes


def probe_set(args):
    """The probes to run, in order: the defaults (unless --no-defaults),
    then --probes files, then --probe flags.  A later probe of the same
    name replaces the earlier one in its place; --skip drops a name."""
    probes = [] if args.no_defaults else list(DEFAULT_PROBES)
    for path in (args.probe_files or []):
        probes.extend(read_probe_file(path))
    for spec in (args.probe or []):
        probes.append(parse_probe(spec, "--probe"))
    merged, order = {}, []
    for name, command in probes:
        if name not in merged:
            order.append(name)
        merged[name] = command
    for name in (args.skip or []):
        if name not in merged:
            die("--skip %s: no such probe (have: %s)"
                % (name, ", ".join(order) or "none"))
        order.remove(name)
        del merged[name]
    if not order:
        die("no probes left to run")
    return [(n, merged[n]) for n in order]


def watch_script(probes, mark):
    """One shell for every probe, each one's output framed and its exit
    status kept.  A probe's stdin is /dev/null and its stderr is part of
    its answer: `ethtool: no such device` is what that host says."""
    parts = []
    for i, (_name, command) in enumerate(probes):
        parts.append("echo %s.begin.%d; ( %s\n) </dev/null 2>&1; r=$?; "
                     "printf '\\n%s.end.%d %%d\\n' \"$r\""
                     % (mark, i, command, mark, i))
    return "sh -c %s" % shlex.quote("\n".join(parts))


def split_answers(stdout, probes, mark):
    """{probe name: {"rc": N, "out": text}} for each probe that finished."""
    answers = {}
    for i, (name, _command) in enumerate(probes):
        begin = "%s.begin.%d\n" % (mark, i)
        end = re.compile(r"\n%s\.end\.%d (\d+)\n" % (re.escape(mark), i))
        start = stdout.find(begin)
        if start < 0:
            continue
        start += len(begin)
        m = end.search(stdout, start)
        if not m:
            continue
        answers[name] = {"rc": int(m.group(1)), "out": stdout[start:m.start()]}
    return answers


def probe_fleet(args, hosts, probes):
    """Every probe on every host: [(host, Result, answers)] in host order,
    or None after --dry-run.  A host that gave no answers at all (ssh
    failed, sudo refused, the run timed out) has answers {}, and its
    Result says why."""
    for _name, command in probes:
        check_danger(command, args)
    runner = Runner(args)
    mark = "agree.%s.probe" % runner.run_id
    script = watch_script(probes, mark)
    if args.sudo:
        script = ("sudo -n -u %s " % shlex.quote(args.sudo_user)
                  if args.sudo_user else "sudo -n ") + script
    if args.dry_run:
        for h in hosts:
            print(" ".join(shlex.quote(c) for c in runner.ssh_argv(
                h, runner.command_for(script, marked=False))))
        return None
    results = fan_out(hosts, lambda h: runner.run_one(h, script),
                      args.jobs, quiet=args.quiet)
    say_preamble(results)
    return [(h, r, split_answers(r.stdout, probes, mark)
             if r.outcome in (OK, FAILED) else {})
            for h, r in zip(hosts, results)]


def _why_not(r):
    err = [l for l in (r.stderr or "").strip().splitlines() if l.strip()]
    why = err[-1] if err else ("exit %d" % r.rc if r.rc else "no answers")
    return "%s: %s" % (r.outcome, why.strip()[:160])


def _probe_result(host, answer):
    """An answer as one of agree's Results, so group_results judges it
    exactly as it judges `agree run`: by exit status, and by normalized
    output where the probe succeeded."""
    r = Result(host)
    r.rc = answer["rc"]
    r.stdout = answer["out"]
    r.outcome = OK if answer["rc"] == 0 else FAILED
    return r


def _same(host, then, now, args):
    """Is NOW the answer THEN was, by agree's own grouping?"""
    return len(group_results([_probe_result(host, then),
                              _probe_result(host, now)], args)) == 1


def _show(answer, args, host):
    """One line for an answer: its first normalized line, and how many
    more there are."""
    lines = normalize(answer["out"], host, args).splitlines()
    shown = '"%s"' % lines[0][:100] if lines else "(nothing)"
    if len(lines) > 1:
        shown += " (+%s)" % _n(len(lines) - 1, "more line")
    if answer["rc"]:
        return "exit %d, %s" % (answer["rc"], shown)
    return shown


def _compare(a, a_host, b, b_host, args, indent):
    """B beside A: `was "x", now "y"` for one-line answers, and a diff of
    the lines that differ (- A, + B) for longer ones."""
    la = normalize(a["out"], a_host, args).splitlines()
    lb = normalize(b["out"], b_host, args).splitlines()
    if a["rc"] != b["rc"] or max(len(la), len(lb)) <= 1:
        return None
    out = [l for l in difflib.unified_diff(la, lb, n=0, lineterm="")
           if not l.startswith(("---", "+++", "@@"))]
    if len(out) > args.max_diff_lines:
        out = out[:args.max_diff_lines] + [
            "... %s" % _n(len(out) - args.max_diff_lines, "more line")]
    return [indent + l for l in out]


def _write_json(path, doc):
    """Written beside the target and renamed over it, so a baseline is
    never half there: a check reading one mid-record sees the old one.
    `-` (or "") is stdout."""
    text = json.dumps(doc, indent=1, sort_keys=True, ensure_ascii=False)
    if path in ("", "-"):
        sys.stdout.write(text + "\n")
        return
    with _WriteGuard(path) as wg:
        with io.open(wg.target, "w", encoding="utf-8") as f:
            f.write(text + "\n")


def load_baseline(path):
    try:
        if path == "-":
            # what `watch record -b -` wrote, piped or redirected back in
            doc = json.loads(sys.stdin.read().lstrip("\ufeff"))
        else:
            with io.open(path, encoding="utf-8") as f:
                doc = json.load(f)
    except (OSError, ValueError) as exc:
        die("cannot read baseline %s: %s" % (path, exc))
    if not isinstance(doc, dict) or doc.get("format") != WATCH_FORMAT:
        die("%s is not a baseline that `watch record` wrote" % path)
    try:
        probes = [(p["name"], p["command"]) for p in doc["probes"]]
        hosts = [(Host(e["name"], e["addr"], e.get("port")),
                  e.get("answers") or {}) for e in doc["hosts"]]
    except (KeyError, TypeError) as exc:
        die("baseline %s is damaged: %s" % (path, exc))
    return doc, probes, hosts


def drift_of(probed, probes, args):
    """[(probe, majority Group, [Results off it])] for each probe the hosts
    that answered do not agree on, by agree's grouping."""
    found = []
    for name, _command in probes:
        results = [_probe_result(h, a[name]) for h, _r, a in probed
                   if name in a]
        groups = group_results(results, args)
        if len(groups) < 2:
            continue
        # A tie has no baseline; the first successful group stands in for
        # the majority here, as it always has in watch.
        major = next((g for g in groups if g.baseline), None) or next(
            (g for g in groups if g.outcome == OK), groups[0])
        others = [r for g in groups if g is not major for r in g.results]
        found.append((name, major, others))
    return found


def _n(count, word):
    return "%d %s%s" % (count, word, "" if count == 1 else "s")


def _guard_width(args, hosts):
    if args.limit is not None and len(hosts) > args.limit and not args.yes:
        die("refusing to run across %d hosts (--limit %d); pass --yes to "
            "proceed" % (len(hosts), args.limit))


def cmd_watch_record(args):
    probes = probe_set(args)
    hosts = collect_hosts(args)
    _guard_width(args, hosts)
    probed = probe_fleet(args, hosts, probes)
    if probed is None:
        return 0
    down = [(h, r) for h, r, a in probed if not a]
    if len(down) == len(probed):
        die("no host answered, so there is nothing to record; %s is left "
            "as it was" % args.baseline, 3)
    _write_json(args.baseline, {
        "format": WATCH_FORMAT,
        "version": VERSION,
        "recorded": time.strftime("%Y-%m-%d %H:%M:%S %z"),
        "probes": [{"name": n, "command": c} for n, c in probes],
        # A host that did not answer is kept, with no answers, so a check
        # still goes to it; it is new to the baseline when it first does.
        "hosts": [{"name": h.name, "addr": h.addr, "port": h.port,
                   "answers": a} for h, _r, a in probed],
    })

    if args.baseline == "-":
        # The baseline went to stdout, and stdout carries it alone.
        return 3 if down else 0
    out = ["%s watch -- recorded %d of %s, %s, in %s      [normalized: %s]"
           % (PROG, len(hosts) - len(down), _n(len(hosts), "host"),
              _n(len(probes), "probe"), args.baseline,
              ", ".join(active_normalizations(args))), ""]
    drift = drift_of(probed, probes, args)
    for name, major, others in drift:
        out.append("  %-14s %d agree%s; %d differ%s: %s"
                   % (name, major.size, "s" if major.size == 1 else "",
                      len(others), "s" if len(others) == 1 else "",
                      ", ".join(r.host.name for r in others[:8])
                      + (" ..." if len(others) > 8 else "")))
    if drift:
        out += ["", "  Recorded as they are: `watch check` names these as "
                    "disagreeing with their peers until they agree.", ""]
    if down:
        out.append("UNREACHABLE  %s, not recorded:" % _n(len(down), "host"))
        for h, r in down:
            out.append("  %-14s %s" % (h.name, _why_not(r)))
        out.append("")
    sys.stdout.write("\n".join(out).rstrip("\n") + "\n")
    return 3 if down else 0


def cmd_watch_check(args):
    if args.no_defaults or args.probe_files or args.probe or args.skip:
        die("check runs the probes saved in the baseline; to change them, "
            "record again")
    doc, probes, base = load_baseline(args.baseline)
    then_of = dict((h.name, a) for h, a in base)
    if given_hosts(args):
        hosts = collect_hosts(args)
    else:
        # The baseline's own fleet, in its order, addresses and all --
        # AGREE_SERVERS included: a list in a profile is a default for
        # runs that name no fleet, and a baseline names one.
        hosts = [h for h, _a in base]
        if args.first is not None:
            hosts = hosts[:args.first]
    _guard_width(args, hosts)
    probed = probe_fleet(args, hosts, probes)
    if probed is None:
        return 0

    changed, new, down = [], [], []
    for h, r, answers in probed:
        if not answers:
            down.append((h, r))
            continue
        then = then_of.get(h.name)
        if not then:
            new.append(h)
            continue
        diffs = [(name, then[name], answers[name]) for name, _c in probes
                 if name in then and name in answers
                 and not _same(h, then[name], answers[name], args)]
        if diffs:
            changed.append((h, diffs))
    drift = drift_of(probed, probes, args)
    drifted = sorted(set(r.host.name for _p, _m, rs in drift for r in rs))
    asked = set(h.name for h in hosts)
    absent = [h.name for h, _a in base if h.name not in asked]

    out = ["%s watch -- %s, %s, against %s of %s      [normalized: %s]"
           % (PROG, _n(len(hosts), "host"), _n(len(probes), "probe"),
              args.baseline, doc.get("recorded", "?"),
              ", ".join(active_normalizations(args))), ""]
    if changed:
        out.append("CHANGED SINCE THE BASELINE  %s" % _n(len(changed), "host"))
        for h, diffs in changed:
            out.append("  %s" % h.name)
            for name, then, now in diffs:
                lines = _compare(then, h, now, h, args, "      ")
                if lines:
                    out.append("    %s:  (- baseline, + now)" % name)
                    out.extend(lines)
                else:
                    out.append("    %s: was %s, now %s"
                               % (name, _show(then, args, h),
                                  _show(now, args, h)))
        out.append("")
    if drift:
        out.append("DISAGREES WITH ITS PEERS  %s" % _n(len(drifted), "host"))
        for name, major, others in drift:
            s = major.sample
            most = {"rc": s.rc, "out": s.stdout}
            out.append("  %s: %d agree%s on %s"
                       % (name, major.size, "s" if major.size == 1 else "",
                          _show(most, args, s.host)))
            for r in others:
                mine = {"rc": r.rc, "out": r.stdout}
                lines = _compare(most, s.host, mine, r.host, args, "      ")
                if lines:
                    out.append("    %s:  (- the %d, + this host)"
                               % (r.host.name, major.size))
                    out.extend(lines)
                else:
                    out.append("    %-14s %s" % (r.host.name,
                                                 _show(mine, args, r.host)))
        out.append("")
    if down:
        out.append("UNREACHABLE  %s, not compared:" % _n(len(down), "host"))
        for h, r in down:
            out.append("  %-14s %s" % (h.name, _why_not(r)))
        out.append("")
    if new:
        out.append("NOT IN THE BASELINE  %s, compared with peers only: %s"
                   % (_n(len(new), "host"), ", ".join(h.name for h in new)))
        out.append("")
    if absent:
        out.append("IN THE BASELINE, NOT CHECKED  %s: %s"
                   % (_n(len(absent), "host"), ", ".join(absent)))
        out.append("")

    if changed or drift:
        said = []
        if changed:
            said.append("%s changed since the baseline"
                        % _n(len(changed), "host"))
        if drift:
            said.append("%s disagree%s with %s peers"
                        % (_n(len(drifted), "host"),
                           "s" if len(drifted) == 1 else "",
                           "its" if len(drifted) == 1 else "their"))
        if down:
            said.append("%s not checked" % _n(len(down), "host"))
        out.append("DRIFT: " + "; ".join(said))
    elif down:
        out.append("no drift among the hosts that answered; %s could not be "
                   "checked" % _n(len(down), "host"))
    else:
        out.append("no drift: every host matches its baseline and its peers")

    if args.json is not None:
        _write_json(args.json, {
            "baseline": args.baseline, "recorded": doc.get("recorded"),
            "changed": [{"host": h.name, "probe": name, "was": t, "now": w}
                        for h, diffs in changed for name, t, w in diffs],
            "disagrees": [{"probe": name, "host": r.host.name,
                           "answer": {"rc": r.rc, "out": r.stdout},
                           "majority": major.hosts}
                          for name, major, others in drift for r in others],
            "unreachable": [{"host": h.name, "why": _why_not(r)}
                            for h, r in down],
            "not_in_baseline": [h.name for h in new],
            "not_checked": absent,
        })
    if args.json != "":
        # --json - put the findings on stdout, and they go there alone.
        sys.stdout.write("\n".join(out) + "\n")
    if changed or drift:
        return 1
    return 3 if down else 0


def cmd_watch_probes(args):
    """The probe set, as a file --probes reads: a starting point to edit."""
    print("# %s watch probes: NAME = COMMAND, one per line, run by sh" % PROG)
    for name, command in probe_set(args):
        print("%s = %s" % (name, command))
    return 0


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def _add_reach(p):
    """Which hosts, and how to reach them: every verb that runs anything."""
    # AGREE_SERVERS is kept apart from the flag rather than made its
    # default.  As the default of an `append` it was added to: --servers
    # b.txt with AGREE_SERVERS=a.txt in the profile ran both fleets, and
    # `watch check` could not tell a list typed on the command line from
    # one inherited from the profile, so the profile's won over the
    # baseline's own.  A flag replaces the variable (collect_hosts).
    p.add_argument("--servers", "-f", dest="servers", action="append")
    p.add_argument("-S", "--server", dest="server", action="append",
                   metavar="TOKEN")
    p.set_defaults(servers_env=_env("SERVERS"))
    p.add_argument("--jobs", "-j", type=int,
                   default=_env_num("JOBS", min(32, 4 * (os.cpu_count() or 4)),
                                    int))
    p.add_argument("--timeout", type=float, default=_env_num("TIMEOUT", 60.0))
    p.add_argument("--max-output", type=int,
                   default=_env_num("MAX_OUTPUT", 16 * 1024 * 1024, int))
    p.add_argument("--user", "-u", default=_env("USER", os.environ.get(
        "SSH_USER")))
    p.add_argument("--ssh", default=_env("SSH", "ssh"))
    p.add_argument("--scp", default=_env("SCP", "scp"))
    p.add_argument("--sudo", action="store_true")
    p.add_argument("--sudo-user")
    # Any value but 0 keeps it, so AGREE_KEEP_PREAMBLE=0 in a profile
    # does not quietly mean the opposite of what it says.
    p.add_argument("--keep-preamble", action="store_true",
                   default=_env("KEEP_PREAMBLE", "0") != "0")
    p.add_argument("--first", type=int)
    p.add_argument("--limit", type=int,
                   default=_env_num("LIMIT", 0, int) or None)
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--yes", action="store_true")
    p.add_argument("--quiet", action="store_true")


def _add_norm(p, slices=True):
    """How answers are normalized before they are compared.  The slices
    (--grep, --head, --field ...) pick lines out of one command's output;
    watch runs several, so it has the rest and not those."""
    p.add_argument("--loose", action="store_true")
    p.add_argument("--fleet-csv", action="store_true")
    p.add_argument("--strict", action="store_true")
    # --trim is on by default, and --help lists it, so it is accepted:
    # the parser used to refuse the flag its own help offered.
    p.add_argument("--trim", dest="trim", action="store_true", default=True)
    p.add_argument("--no-trim", dest="trim", action="store_false", default=True)
    p.add_argument("--no-strip-ansi", dest="strip_ansi",
                   action="store_false", default=True)
    p.add_argument("--squeeze-ws", action="store_true")
    p.add_argument("--sort-lines", action="store_true")
    p.add_argument("--ignore-case", action="store_true")
    p.add_argument("--drop-empty", action="store_true")
    p.add_argument("--mask-hosts", action="store_true")
    p.add_argument("--mask-times", action="store_true")
    p.add_argument("--mask-numbers", action="store_true")
    p.add_argument("--scrub", action="append", metavar="RE")
    if not slices:
        p.set_defaults(grep=None, vgrep=None, head=None, tail=None,
                       field=None)
        return
    p.add_argument("--grep", metavar="RE")
    p.add_argument("--vgrep", metavar="RE")
    p.add_argument("--head", type=int)
    p.add_argument("--tail", type=int)
    p.add_argument("--field", type=int)


def _add_common(p):
    _add_reach(p)
    p.add_argument("--push", action="append", metavar="FILE")
    p.add_argument("--pull", metavar="GLOB")
    p.add_argument("--pull-dir", default="results")
    p.add_argument("--remote-dir",
                   default=_env("REMOTE_DIR", DEFAULT_REMOTE_DIR))
    p.add_argument("--keep-remote", action="store_true")

    p.add_argument("--full", action="store_true")
    p.add_argument("--show-hosts", action="store_true")
    p.add_argument("--max-diff-lines", type=int, default=40)
    p.add_argument("--stderr", dest="stderr_mode", default="separate",
                   choices=["separate", "merge", "ignore"])
    p.add_argument("--csv", metavar="PATH")
    p.add_argument("--json", metavar="PATH")
    p.add_argument("--merge-csv", metavar="PATH")
    _add_norm(p)


def _add_watch(p, verb):
    _add_reach(p)
    p.add_argument("--baseline", "-b", required=verb != "probes",
                   default=None, metavar="FILE")
    p.add_argument("--probes", dest="probe_files", action="append",
                   metavar="FILE")
    p.add_argument("--probe", action="append", metavar="NAME=COMMAND")
    p.add_argument("--no-defaults", action="store_true")
    p.add_argument("--skip", action="append", metavar="NAME")
    p.add_argument("--max-diff-lines", type=int, default=40)
    if verb == "check":
        p.add_argument("--json", metavar="PATH")
    _add_norm(p, slices=False)
    # What the Runner and the grouping read that watch has no flag for:
    # it pushes nothing, and a probe's stderr is folded into its answer.
    p.set_defaults(remote_dir=_env("REMOTE_DIR", DEFAULT_REMOTE_DIR),
                   push=None, pull=None, keep_remote=False, json=None,
                   stderr_mode="separate", show_hosts=False)


def build_parser():
    p = argparse.ArgumentParser(
        prog=PROG, description=__doc__, add_help=True,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--version", action="version",
                   version=(
                       "%s %s\n"
                       "Copyright (C) 2026 Martin J. Gallagher\n"
                       "License: GPL-3.0-or-later <https://www.gnu.org/licenses/gpl-3.0.html>\n"
                       "This is free software: you are free to change and redistribute it.\n"
                       "There is no warranty, to the extent permitted by law."
                   ) % (PROG, VERSION))
    sub = p.add_subparsers(dest="cmd")

    r = sub.add_parser("run", help="run a command everywhere (the default)")
    _add_common(r)
    r.set_defaults(func=cmd_run)

    s = sub.add_parser("script", help="push a script (a path, or the name "
                       "of a bundled tool like why-slow), run it, collect "
                       "output")
    s.add_argument("script_path", metavar="PATH|TOOL")
    _add_common(s)
    s.set_defaults(func=cmd_script)

    h = sub.add_parser("hosts", help="expand and print the host list")
    _add_common(h)
    h.set_defaults(func=cmd_hosts)

    d = sub.add_parser("doctor", help="can each host be reached and used?")
    _add_common(d)
    d.set_defaults(func=cmd_doctor)

    w = sub.add_parser("watch", help="record a fleet's firmware, kernel "
                       "and NIC answers, then check them for drift",
                       description=WATCH_HELP,
                       formatter_class=argparse.RawDescriptionHelpFormatter)
    wsub = w.add_subparsers(dest="watch_verb", metavar="record|check|probes")
    for verb, func, text in (
            ("record", cmd_watch_record,
             "run the probes and save every host's answers as the baseline"),
            ("check", cmd_watch_check,
             "run them again: who changed, who disagrees with their peers"),
            ("probes", cmd_watch_probes,
             "print the probe set, as a file --probes reads")):
        wp = wsub.add_parser(verb, help=text, description=WATCH_HELP,
                             formatter_class=argparse.RawDescriptionHelpFormatter)
        _add_watch(wp, verb)
        wp.set_defaults(func=func)
    w.set_defaults(func=None)

    hp = sub.add_parser("help", help="every flag of every verb")
    hp.set_defaults(func=None)
    return p, sub


def _strict(args):
    """--strict: no normalization at all, a byte-exact comparison.  The
    slices (--grep, --head ...) stay: they choose what is compared, not
    how."""
    for f in ("trim", "strip_ansi", "squeeze_ws", "sort_lines",
              "ignore_case", "drop_empty", "mask_hosts", "mask_times",
              "mask_numbers"):
        setattr(args, f, False)
    args.scrub = None


def apply_presets(args):
    # Numbers that cannot mean what they say, refused before anything is
    # contacted.  Two of these guard the fleet rather than the run, and
    # both used to disable themselves on a zero: `if args.first` and
    # `if args.limit` read 0 as "not given", so `--first 0` -- an unset
    # variable in a script, usually -- ran the whole fleet instead of the
    # canary, and `--limit 0` waved the fan-out through instead of
    # refusing it.  A negative was quieter still: `--first -1` slices to
    # hosts[:-1], which is every host but the last and looks like it
    # worked.
    # --field is 1-based, which makes `--field 0` an off-by-one that used
    # to hand back an empty string for every line -- and a fleet that
    # "agrees" on empty strings.  A negative --head or --tail is quieter
    # still: --tail -1 slices to lines[1:], which drops the *first* line
    # rather than keeping the last N.
    for name, low in (("first", 1), ("limit", 1), ("jobs", 1),
                      ("max_output", 1), ("field", 1), ("head", 1),
                      ("tail", 1), ("max_diff_lines", 1), ("timeout", None)):
        v = getattr(args, name, None)
        if v is None:
            continue
        if low is None:
            if v <= 0:
                die("--timeout must be positive, got %s" % v)
        elif v < low:
            die("--%s wants at least %d, got %d"
                % (name.replace("_", "-"), low, v))
    # A pattern that will not compile is refused here, naming the flag and
    # the reason, rather than surfacing as a traceback from inside the
    # per-host normalizer once the fan-out is already underway.
    for flag in ("grep", "vgrep"):
        pat = getattr(args, flag, None)
        if pat:
            try:
                re.compile(pat)
            except re.error as exc:
                die("bad --%s pattern %r: %s" % (flag, pat, exc))
    for pat in (getattr(args, "scrub", None) or []):
        try:
            re.compile(pat)
        except re.error as exc:
            die("bad --scrub pattern %r: %s" % (pat, exc))
    if args.strict and args.fleet_csv:
        die("--strict and --fleet-csv contradict each other: one turns every "
            "normalization off, the other turns two on")
    if args.fleet_csv:
        # The findings CSV of why-slow, plumb, resolve, skew, during and
        # reckon begins host,ts -- both per-host by construction, so
        # without these two no host can ever agree with another and the
        # fleet grouping is impossible.  Neither mask knows about columns
        # (see normalize): the host's name as this list has it becomes
        # %HOST% wherever it stands, and so does anything shaped like a
        # timestamp, a ten-digit number beginning with 1 included.  A
        # preset rather than a default because the normalizations are
        # still disclosed with the result, and a reader has to see that
        # masking was what got the grouping.
        args.mask_hosts = True
        args.mask_times = True
    if args.strict:
        _strict(args)
    elif args.loose:
        args.trim = True
        args.squeeze_ws = True
        args.mask_times = True
        args.mask_hosts = True
        args.mask_numbers = True


def cmd_full_help(parser, sub):
    parser.print_help()
    for name, p in sorted(sub.choices.items()):
        if name == "help":
            continue
        print("")
        print("=" * 72)
        if name == "watch":
            sys.stdout.write(WATCH_HELP)
            continue
        p.print_help()
    return 0


def _main(argv=None):
    _stdio_safe()
    argv = list(sys.argv[1:] if argv is None else argv)

    # Everything after `--` is the command, and must never be parsed as
    # flags: `agree -- ls -l` means ls's -l, not ours.
    command_argv = []
    if "--" in argv:
        i = argv.index("--")
        argv, command_argv = argv[:i], argv[i + 1:]

    parser, sub = build_parser()
    if argv and argv[0] == "help":
        return cmd_full_help(parser, sub)
    # Top-level flags are dealt with before the verb defaulting below.
    # Otherwise `agree --version` becomes `agree run --version` and dies in
    # the run parser, which has no such flag.
    if argv and argv[0] in ("--version", "-h", "--help"):
        parser.parse_args(argv)     # argparse prints and exits
        return 0
    if not argv or argv[0] not in sub.choices:
        if not argv and not command_argv:
            parser.print_help()
            return 2
        argv = ["run"] + argv

    args = parser.parse_args(argv)
    args.command_argv = command_argv
    # `-` is stdout, as it is in every other tool here, and never a file:
    # taken literally it left a file called `-` in the current directory
    #.  "" is how the writers are told stdout.
    for key in ("csv", "json", "merge_csv"):
        if getattr(args, key, None) == "-":
            setattr(args, key, "")
    # Two documents on one stdout is neither of them.
    out = ["--" + k.replace("_", "-") for k in ("csv", "json", "merge_csv")
           if getattr(args, k, None) == ""]
    if len(out) > 1:
        die("%s %s standard output, where only one document can go: "
            "give %s a path" % (" and ".join([", ".join(out[:-1]),
                                               out[-1]]),
                                 "both want" if len(out) == 2 else "all want",
                                 "one of them" if len(out) == 2
                                 else "all but one of them"))
    if getattr(args, "func", None) is None:
        if args.cmd == "watch":
            sys.stderr.write(WATCH_HELP)
        else:
            parser.print_help()
        return 2
    apply_presets(args)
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
        return status
    except KeyboardInterrupt:
        sys.stderr.write("\ninterrupted\n")
        return 130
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
