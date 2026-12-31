#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher
"""logtriage.py -- find the ten lines that matter in a million lines of log.

Usage: logtriage.py FILE [FILE...]        rank what is interesting
       logtriage.py -                     read standard input
       logtriage.py FILE --split-at 14:20 what started at 14:20?
       logtriage.py FILE --baseline OLD   what is here that was not there?
       logtriage.py FILE --csv            one row per template
       logtriage.py --mask 'LINE'         show how one line is templated
       logtriage.py --parse 'LINE'        show how one line is split up

Options:
  --top N              how many templates to show     (LOGTRIAGE_TOP, 10)
  --min-count N        ignore templates seen fewer times     (1)
  --min-severity L     info | warn | error | crit: ignore templates below L.
                       Both are filters: the CSV and JSON lose the same
                       templates the report does
  --split F            fraction of the log that is baseline  (0.5)
  --split-at TIME      baseline is everything before TIME: HH:MM on the
                       day the log ends, ISO, or -30m / -2h back from its
                       last record
  --baseline FILE      use a separate reference log instead of splitting
                                                      (LOGTRIAGE_BASELINE)
  --baseline-templates FILE   load a saved template digest as the baseline
  --save-templates FILE       write a template digest for next time
  --since T / --until T       only consider records in this window.  Read
                       before the log is, so by this machine's clock:
                       HH:MM is today and -30m is back from now
  --bucket S           seconds per time bucket (default: chosen to fit)
                                                        (LOGTRIAGE_BUCKET)
  --burst-factor N     peak/mean ratio that counts as a burst   (5)
  --weights K=V,...    sev, novel, burst, freq  (default 3,3,2,1)
                                                       (LOGTRIAGE_WEIGHTS)
  --by program|none    keep templates from different programs apart (program)
  --multiline auto|off attach stack traces to the line above    (auto)
  --rule 'RE=>NAME'    mask something of your own, before the built-ins
  --keep-paths / --keep-quoted / --keep-numbers   turn off a built-in mask
  --max-templates N    memory guard; the rest are pooled
                                         (LOGTRIAGE_MAX_TEMPLATES, 20000)
  --max-template-len N truncate a template, in the report too, at this
                       many chars                              (512)
  --example-len N      how much of an example line to keep     (300)
  --csv [PATH] / --json [PATH]
                       stdout if PATH is - or left out, and then nothing
                       else goes there; written to a file, the report
                       still prints.  Never over an input or a log
  --ascii              plain sparklines (automatic when LANG is C/POSIX)

A time with Z or an offset is read as written, one without as local time
here.  A flag replaces its environment variable; it does not add to it.

Exit status
  0    the report was made, whatever it found
  1    no log records: the input was empty, or none of it fell inside
       --since/--until
  2    usage error, a LOGTRIAGE_ variable that is not a number, a file
       that could not be read or written, or no input on a terminal
       (the help prints)
  130  interrupted

Full manual: https://binnacle.readthedocs.io/en/latest/tools/logtriage.html
"""

import argparse
import bz2
import calendar
import csv
import glob as globmod
import gzip
import hashlib
import io
import json
import lzma
import os
import re
import sys
import time
from datetime import datetime, timedelta

VERSION = "0.19.0"
PROG = os.path.basename(sys.argv[0]) or "logtriage.py"

MAX_BUCKETS = 4096
SPARK_COLS = 20
SPARK_UNI = "▁▂▃▄▅▆▇█"
SPARK_ASCII = ".:-=+*#%@"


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
    v = os.environ.get("LOGTRIAGE_" + name)
    return v if v not in (None, "") else default


def _env_num(name, default, cast=float):
    """A number from the environment, or a refusal that names where it
    came from.  Read while the parser is built, so a bad one used to be a
    traceback -- even for --help, which is the command you reach for to
    find out what went wrong."""
    raw = _env(name)
    if raw is None:
        return default
    try:
        return cast(raw)
    except (TypeError, ValueError):
        die("LOGTRIAGE_%s is not a number: %r" % (name, raw))


# ---------------------------------------------------------------------------
# Masking
# ---------------------------------------------------------------------------
#
# Ordered substitutions.  Order IS the algorithm: a UUID must be caught
# before the hex rule eats it, an IPv4 before the number rule, a timestamp
# before both.  Each entry is (name, compiled_regex, replacement).
#
# This table is the canonical copy; agree.py keeps a trimmed copy of the
# timestamp entries for its --mask-times, and says so.

TIME_MASKS = [
    ("iso8601", re.compile(
        r"\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?"
        r"(?:Z|[+-]\d{2}:?\d{2})?"), "<TS>"),
    ("syslog", re.compile(
        r"\b[A-Z][a-z]{2}\s{1,2}\d{1,2} \d{2}:\d{2}:\d{2}\b"), "<TS>"),
    ("clf", re.compile(
        r"\[\d{2}/[A-Z][a-z]{2}/\d{4}:\d{2}:\d{2}:\d{2} [+-]\d{4}\]"), "<TS>"),
    ("dmesg", re.compile(r"\[\s*\d+\.\d{6}\]"), "<TS>"),
    ("clock", re.compile(r"\b\d{2}:\d{2}:\d{2}(?:\.\d+)?\b"), "<TS>"),
]

# The identifiers built out of colons come first, before the time masks.
# `clock` is `\d{2}:\d{2}:\d{2}`, and the first three octets of a MAC are
# very often a valid-looking time -- 08:00:27 is VirtualBox's own prefix --
# so with the time masks in front, `08:00:27:aa:bb:cc` templated as
# `<TS>:aa:bb:cc` and two machines' MACs became two templates. A whole
# identifier has to be claimed before a pattern for something shorter can
# take a bite out of it. Nothing is lost the other way round: a timestamp
# has no `::` and never eight colon-separated groups, so neither the MAC
# nor the IPv6 pattern can match one.
BASE_MASKS = [
    ("ansi", re.compile(r"\x1b\[[0-9;]*[A-Za-z]"), ""),
    ("uuid", re.compile(
        r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-"
        r"[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"), "<UUID>"),
    ("mac", re.compile(r"\b(?:[0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}\b"), "<MAC>"),
    # An address is masked whole or it is not masked at all.  The old
    # pattern could only start at a `::`, so `2001:db8::1` templated as
    # `<NUM>:db8<IP6>` -- the leading group fell through to the number
    # mask -- and two lines differing only in their v6 address became two
    # templates, which is the one thing this tool exists to prevent.  It
    # also matched `12:34:56`, so a duration the time masks had not caught
    # became an address.  The alternatives below are the textual forms
    # from RFC 4291, in the order a line is likely to carry them:
    # v4-mapped, compressed with a leading group, compressed without one,
    # and written out in full.  A zone (`fe80::1%eth0`) belongs to the
    # address and is taken with it.
    ("ipv6", re.compile(
        r"(?<![\w:.])::(?:ffff(?::0{1,4})?:)?\d{1,3}(?:\.\d{1,3}){3}"
        r"|(?<![\w:.])(?:[0-9a-fA-F]{1,4}:){1,7}:"
        r"(?:[0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{1,4}){0,6})?(?:%[\w.-]+)?"
        r"|(?<![\w:.])::(?:[0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{1,4}){0,7})?"
        r"(?:%[\w.-]+)?"
        r"|(?<![\w:.])(?:[0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}(?![\w:])"),
     "<IP6>"),
] + TIME_MASKS + [
    ("ipv4", re.compile(r"\b\d{1,3}(?:\.\d{1,3}){3}\b"), "<IP>"),
    ("url", re.compile(r"\b[a-z][a-z0-9+.-]*://\S+"), "<URL>"),
    ("email", re.compile(r"\b[\w.+-]+@[\w.-]+\.[a-z]{2,}\b"), "<EMAIL>"),
    ("pid", re.compile(r"\b(?:pid|PID)[= ]\d+|\[\d{1,7}\](?=[: ])"), "<PID>"),
    ("path", re.compile(r"(?<![\w])/[\w./@+-]{2,}"), "<PATH>"),
    ("hex", re.compile(r"\b0x[0-9a-fA-F]+\b|\b[0-9a-fA-F]{8,}\b"), "<HEX>"),
    ("quoted", re.compile(r"\"(?:[^\"\\]|\\.)*\"|'(?:[^'\\]|\\.)*'"), "<STR>"),
    # A duration written as one word -- HikariCP's `1m4s818ms`, Go's
    # `1h2m3.5s` -- has no boundary between its parts, so the unit and
    # number rules below cannot start inside it and it went through
    # whole: every timeout a template of its own.  Two parts at least,
    # so a lone `5s` is still the unit rule's.  The two-letter units come
    # first, or `ms` would be read as a minute and an `s` left over.
    ("duration", re.compile(
        r"\b(?:\d+(?:\.\d+)?(?:ms|us|ns|h|m|s|d)){2,}\b"), "<DUR>"),
    ("unit", re.compile(
        r"\b\d+(?:\.\d+)?\s?(?:ns|us|ms|sec|s|min|m|h|[kKMGTP]i?B?)\b"),
     "<NUM><UNIT>"),
    ("number", re.compile(r"[+-]?\b\d+(?:\.\d+)?\b"), "<NUM>"),
]

OPTIONAL = {"path": "keep_paths", "quoted": "keep_quoted",
            "number": "keep_numbers"}


def build_masks(args):
    masks = []
    for spec in (args.rule or []):
        if "=>" not in spec:
            die("--rule wants 'REGEX=>NAME', got %r" % spec)
        pat, name = spec.split("=>", 1)
        try:
            masks.append(("user:" + name.strip(), re.compile(pat),
                          "<%s>" % name.strip().upper()))
        except re.error as exc:
            die("--rule %r is not a valid regex: %s" % (pat, exc))
    for name, rx, rep in BASE_MASKS:
        opt = OPTIONAL.get(name)
        if opt and getattr(args, opt, False):
            continue
        masks.append((name, rx, rep))
    return masks


WS = re.compile(r"\s+")


def mask_line(text, masks, max_len):
    for _, rx, rep in masks:
        text = rx.sub(rep, text)
    return WS.sub(" ", text).strip()[:max_len]


def template_id(program, key):
    h = hashlib.sha1()
    h.update(((program or "") + "\x00" + key).encode("utf-8", "replace"))
    return h.hexdigest()[:10]


# ---------------------------------------------------------------------------
# Prefix parsing
# ---------------------------------------------------------------------------

MONTHS = {m: i + 1 for i, m in enumerate(
    ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
     "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"])}

P_ISO = re.compile(
    r"^(?P<ts>\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?"
    r"(?:Z|[+-]\d{2}:?\d{2})?)\s+"
    r"(?:(?P<host>[\w.-]+)\s+)?"
    r"(?P<prog>[\w./-]+?)(?:\[(?P<pid>\d+)\])?:\s(?P<msg>.*)$")
P_SYSLOG = re.compile(
    r"^(?P<mon>[A-Z][a-z]{2})\s{1,2}(?P<day>\d{1,2}) "
    r"(?P<time>\d{2}:\d{2}:\d{2})\s+"
    r"(?P<host>[\w.-]+)\s+"
    r"(?P<prog>[\w./-]+?)(?:\[(?P<pid>\d+)\])?:\s(?P<msg>.*)$")
P_DMESG_T = re.compile(
    r"^\[(?P<ts>[A-Z][a-z]{2} [A-Z][a-z]{2}\s+\d+ "
    r"\d{2}:\d{2}:\d{2} \d{4})\]\s(?P<msg>.*)$")
P_DMESG = re.compile(r"^\[\s*(?P<mono>\d+\.\d{6})\]\s(?P<msg>.*)$")
P_CLF = re.compile(
    r"^(?P<ip>\S+) \S+ \S+ \[(?P<ts>[^\]]+)\] \"(?P<msg>[^\"]*)\" "
    r"(?P<code>\d{3}) (?P<size>\S+)")
# A line that opens with an ISO time and then does not go on as
# `program: message` -- Logback's `2026-01-07 12:00:00.123 [main] ERROR`,
# Python logging's comma before the milliseconds, a bracketed log4j stamp.
# It used to be a bare line with no time at all, so the record a Java
# stack trace hangs off had none either.  The message is left whole, as a
# bare line's is, so a template keeps the id it always had.
P_ISO_LEAD = re.compile(
    r"^\[?(?P<ts>\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:[.,]\d+)?"
    r"(?:Z|[+-]\d{2}:?\d{2})?)\]?(?=\s|$)")

Record = None


def parse_line(line, base_year=None):
    """-> (ts_epoch_or_None, host, program, pid, message, fmt)."""
    line = line.rstrip("\n").rstrip("\r")
    if not line:
        return None

    if line.startswith("{"):
        try:
            doc = json.loads(line)
            if isinstance(doc, dict):
                msg = None
                for k in ("msg", "message", "log", "event"):
                    if isinstance(doc.get(k), str):
                        msg = doc[k]
                        break
                if msg is not None:
                    ts = None
                    for k in ("ts", "time", "timestamp", "@timestamp"):
                        if k in doc:
                            ts = _parse_ts_any(str(doc[k]))
                            break
                    prog = None
                    for k in ("logger", "program", "service", "unit"):
                        if isinstance(doc.get(k), str):
                            prog = doc[k]
                            break
                    lvl = doc.get("level") or doc.get("severity")
                    if isinstance(lvl, str):
                        msg = "%s %s" % (lvl.upper(), msg)
                    return ts, None, prog, None, msg, "json"
        except ValueError:
            pass

    m = P_ISO.match(line)
    if m:
        return (_parse_ts_any(m.group("ts")), m.group("host"),
                m.group("prog"), m.group("pid"), m.group("msg"), "iso")

    m = P_ISO_LEAD.match(line)
    if m:
        ts = _parse_ts_any(m.group("ts"))
        if ts is not None:
            return ts, None, None, None, line, "iso"

    m = P_SYSLOG.match(line)
    if m:
        ts = _syslog_ts(m.group("mon"), m.group("day"), m.group("time"),
                        base_year)
        return (ts, m.group("host"), m.group("prog"), m.group("pid"),
                m.group("msg"), "syslog")

    m = P_DMESG_T.match(line)
    if m:
        return (_parse_ts_any(m.group("ts")), None, "kernel", None,
                m.group("msg"), "dmesg-T")

    m = P_DMESG.match(line)
    if m:
        return None, None, "kernel", None, m.group("msg"), "dmesg"

    m = P_CLF.match(line)
    if m:
        return (_parse_clf(m.group("ts")), None, "http", None,
                "%s %s" % (m.group("code"), m.group("msg")), "clf")

    return None, None, None, None, line, "bare"


ISO_TS = re.compile(
    r"^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:[.,]\d+)?)?)?"
    r"\s*(Z|[+-]\d{2}(?::?\d{2})?)?$")


def _zone_offset(zone):
    """Seconds east of UTC for `Z`, `+01:00`, `+0100` or `-05`."""
    if zone in ("Z", "z"):
        return 0
    digits = zone[1:].replace(":", "")
    off = int(digits[:2]) * 3600 + int(digits[2:4] or 0) * 60
    return -off if zone[0] == "-" else off


def _parse_ts_any(s):
    """An epoch second for any of the times a log line carries.

    A `Z` or an offset says which moment it is, and is honoured: it used
    to be dropped, so `12:00:00Z` was read as noon *here*, and the same
    log gave different answers on machines in different zones.  A time
    with no zone is local, which is what a log written on this box means.
    Fractions of a second are dropped, as they always were: the buckets
    are a second at their finest.
    """
    s = s.strip()
    m = ISO_TS.match(s)
    if m:
        try:
            dt = datetime(int(m.group(1)), int(m.group(2)), int(m.group(3)),
                          int(m.group(4) or 0), int(m.group(5) or 0),
                          int(m.group(6) or 0))
            if m.group(7):
                return float(calendar.timegm(dt.timetuple())
                             - _zone_offset(m.group(7)))
            return time.mktime(dt.timetuple())
        except (ValueError, OverflowError):
            return None
    try:
        return time.mktime(datetime.strptime(
            s, "%a %b %d %H:%M:%S %Y").timetuple())
    except (ValueError, OverflowError):
        pass
    # Numeric epoch (seconds, milliseconds or nanoseconds).
    try:
        v = float(s)
        if v > 1e17:
            return v / 1e9
        if v > 1e11:
            return v / 1000.0
        if v > 1e8:
            return v
    except ValueError:
        pass
    return None


def _syslog_ts(mon, day, clock, base_year):
    """Syslog has no year.  Use the file's year, or this one."""
    year = base_year or datetime.now().year
    try:
        h, mi, s = (int(x) for x in clock.split(":"))
        dt = datetime(year, MONTHS[mon], int(day), h, mi, s)
        return time.mktime(dt.timetuple())
    except (ValueError, KeyError):
        return None


def _parse_clf(s):
    """`07/Jan/2026:12:00:00 +0000` -- the offset is part of the time."""
    parts = s.split()
    try:
        dt = datetime.strptime(parts[0], "%d/%b/%Y:%H:%M:%S")
    except (ValueError, IndexError):
        return None
    try:
        if len(parts) > 1 and re.match(r"^[+-]\d{4}$", parts[1]):
            return float(calendar.timegm(dt.timetuple())
                         - _zone_offset(parts[1]))
        return time.mktime(dt.timetuple())
    except (ValueError, OverflowError):
        return None


# ---------------------------------------------------------------------------
# Multi-line records
# ---------------------------------------------------------------------------
#
# A traceback is one event, not forty.  Left alone it manufactures forty
# fake templates, which does not merely add noise -- it destroys the
# ranking, because each fragment looks novel.

CONTINUATION = re.compile(
    r"^\s*(?:at [\w$.<>]+\(|\.\.\. \d+ more|Caused by:|"
    r"File \".*\", line \d+|#\d+ +0x[0-9a-f]+|"
    r"Traceback \(most recent call last\):)|"
    r"^[ \t]+\S")


def is_continuation(line):
    if not line or not line.strip():
        return False
    if CONTINUATION.match(line):
        # A line that itself carries a recognisable prefix is a new record,
        # even if it happens to start with whitespace.
        ts, _, prog, _, _, fmt = parse_line(line)
        return fmt == "bare"
    return False


# The line that names the exception, which Logback, log4j and Python's
# logging all print flush left, between the timed line that logged it and
# the indented frames: `java.lang.OutOfMemoryError: Java heap space`,
# `Exception in thread "main" ...`, `ValueError: bad`.  Unindented, it
# matched nothing above, so it became a record of its own -- with no time,
# carrying the frames -- and the ERROR line it belonged to kept none of
# them.
EXCEPTION_LINE = re.compile(
    r"^(?:Exception in thread \"[^\"]*\" )?"
    r"(?:[A-Za-z_][\w$]*\.)*"
    r"(?:[A-Z][\w$]*(?:Exception|Error|Throwable)|Exception|Throwable)"
    r"(?::\s|:?$)")


def is_exception_line(line, after_timed):
    """An exception's name, belonging to the timed record above it.

    Only after a record that carried a time, and only for a line with no
    prefix of its own: a log of untimed lines has nothing to say which
    record a flush-left line belongs to, and guessing there would merge
    records that were separate.
    """
    if not after_timed or not EXCEPTION_LINE.match(line):
        return False
    return parse_line(line)[5] == "bare"


# ---------------------------------------------------------------------------
# Severity
# ---------------------------------------------------------------------------

SEV_NAMES = {0: "info", 1: "warn", 2: "error", 3: "crit"}
SEV_LEVELS = {"info": 0, "warn": 1, "error": 2, "crit": 3}

# What a line says about itself when it has no level: words anywhere in
# it.  Bounded at the front where a stem is enough (`throttl`, `deprecat`)
# and at both ends where it is not -- `slow` with no boundary after it made
# the kernel's `__alloc_pages_slowpath` a warning.
SEV_PATTERNS = [
    (3, re.compile(
        r"\bpanic\b|\boops\b|BUG:|segfault|general protection|oom-kill|"
        r"out ?of ?memory|I/O error|corrupt|kernel NULL|call trace|"
        r"\bemerg\b|\bfatal\b|\balert\b", re.I)),
    (2, re.compile(
        r"\berror\b|\berr\b|\bfail(?:ed|ure|s)?\b|\brefused\b|\bdenied\b|"
        r"\btimed? ?out\b|\bunreachable\b|\bcannot\b|\bcan't\b|"
        r"\bunable to\b|\bno space\b|too many open files|\bcrit\b|"
        r"exception|\brejected\b|\baborted\b", re.I)),
    # A class named for an error -- `IllegalStateError`, `KeyError` -- with
    # the case kept, so it is the name and not the word inside another.
    (2, re.compile(r"[a-z]Error\b")),
    (1, re.compile(
        r"\bwarn(?:ing)?\b|\bdeprecat|\bretr(?:y|ying|ies|ied)\b|"
        r"\bslow(?:er|ly|down)?\b|\bthrottl|\bdegraded\b|\bback-?off\b|"
        r"\bnotice\b", re.I)),
]

# The level a record declares, which outranks every word in its message:
# a WARN that names an `SQLException` is the warning its author said it
# was.  Upper case, as loggers print it, or any case where it is set apart
# as a level -- `[error]`, `[core:warn]`, `level=error` -- since a lower-case
# `error` loose in a sentence is a word and not a level.
LEVELS = {
    "TRACE": 0, "DEBUG": 0, "INFO": 0,
    "NOTICE": 1, "WARN": 1, "WARNING": 1,
    "ERR": 2, "ERROR": 2, "SEVERE": 2,
    "CRIT": 3, "CRITICAL": 3, "FATAL": 3, "ALERT": 3, "EMERG": 3,
    "EMERGENCY": 3, "PANIC": 3,
}
LEVEL_KV = re.compile(r"\b(?:level|lvl|severity)=\"?([A-Za-z]+)", re.I)
# How far in a level is looked for, in words.  A level sits at the front
# of a record -- sixth is Python logging's `date time - name - LEVEL` --
# and a capitalised word deep in a message is that message's business.
LEVEL_LOOK = 6


def level_of(first_line):
    """The severity a record's own level word gives it, or None."""
    m = LEVEL_KV.search(first_line)
    if m and m.group(1).upper() in LEVELS:
        return LEVELS[m.group(1).upper()]
    for tok in first_line.split(None, LEVEL_LOOK)[:LEVEL_LOOK]:
        bare = tok.strip("[]()<>:,|")
        set_apart = tok[:1] in "[(<"
        for word in (bare, bare.split(":")[0], bare.split(":")[-1]):
            if word.upper() in LEVELS and (word.isupper() or set_apart):
                return LEVELS[word.upper()]
    return None


def severity_of(raw):
    """The level word when the record has one, its words when it has not."""
    level = level_of(raw.split("\n", 1)[0])
    if level is not None:
        return level
    for level, rx in SEV_PATTERNS:
        if rx.search(raw):
            return level
    return 0


# ---------------------------------------------------------------------------
# Templates
# ---------------------------------------------------------------------------

class Template(object):
    __slots__ = ("tid", "key", "program", "count", "first", "last",
                 "example", "sev", "buckets", "early", "late",
                 "first_idx", "last_idx")

    def __init__(self, tid, key, program):
        self.tid = tid
        self.key = key
        self.program = program
        self.count = 0
        self.first = None
        self.last = None
        self.first_idx = None
        self.last_idx = None
        self.example = ""
        self.sev = 0
        self.buckets = {}
        self.early = 0
        self.late = 0

    def add(self, ts, idx, raw, sev, example_len):
        self.count += 1
        if self.first_idx is None:
            self.first_idx = idx
            self.example = raw[:example_len]
        self.last_idx = idx
        if ts is not None:
            if self.first is None or ts < self.first:
                self.first = ts
            if self.last is None or ts > self.last:
                self.last = ts
        if sev > self.sev:
            self.sev = sev
            self.example = raw[:example_len]


class Counter(object):
    """Streaming template counter with a hard memory bound."""

    def __init__(self, args, masks):
        self.args = args
        self.masks = masks
        self.templates = {}
        self.order = []
        self.bucket_width = 1.0
        self.bucket_origin = None
        self.n_records = 0
        self.n_lines = 0
        self.evicted = 0
        self.evicted_count = 0
        self.no_ts = 0
        self.min_ts = None
        self.max_ts = None
        self.formats = {}
        # Records --since/--until left out, so a run that kept none can
        # say why rather than calling the log empty.
        self.windowed = 0
        self.span_early = self.span_late = 0.0

    # -- bucketing ---------------------------------------------------------
    def _bucket(self, ts):
        if self.bucket_origin is None:
            self.bucket_origin = ts
        return int((ts - self.bucket_origin) // self.bucket_width)

    def _maybe_widen(self, idx):
        """Double the bucket width when the span outgrows the budget.

        Amortised O(total buckets) across all doublings, and it means the
        caller never has to know the log's span in advance.
        """
        while idx >= MAX_BUCKETS:
            self.bucket_width *= 2
            idx //= 2
            for t in self.templates.values():
                merged = {}
                for k, v in t.buckets.items():
                    merged[k // 2] = merged.get(k // 2, 0) + v
                t.buckets = merged
        return idx

    # -- admission ---------------------------------------------------------
    def _evict(self):
        """Drop the coldest tenth into <OTHER>, and keep admitting.

        Never stop learning: the whole point is the template that turns up
        late, so a full table must not become a closed one.
        """
        if len(self.templates) <= 1:
            return
        victims = sorted(self.templates.values(),
                         key=lambda t: t.count)[:max(1, len(self.templates) // 10)]
        for t in victims:
            if t.tid == "<OTHER>":
                continue
            self.evicted += 1
            self.evicted_count += t.count
            del self.templates[t.tid]

    def add(self, ts, raw, program):
        self.n_records += 1
        idx = self.n_records
        if ts is not None:
            self.min_ts = ts if self.min_ts is None else min(self.min_ts, ts)
            self.max_ts = ts if self.max_ts is None else max(self.max_ts, ts)
        else:
            self.no_ts += 1

        key = mask_line(raw, self.masks, self.args.max_template_len)
        prog = program if self.args.by == "program" else None
        tid = template_id(prog, key)

        t = self.templates.get(tid)
        if t is None:
            if len(self.templates) >= self.args.max_templates:
                self._evict()
            t = self.templates[tid] = Template(tid, key, prog)
        t.add(ts, idx, raw, severity_of(raw), self.args.example_len)

        if ts is not None:
            b = self._maybe_widen(self._bucket(ts))
            t.buckets[b] = t.buckets.get(b, 0) + 1

    # -- baseline ----------------------------------------------------------
    def split_point(self):
        """Where does 'before' end and 'after' begin?"""
        if self.args.split_at:
            return self.args.split_at_epoch
        if self.min_ts is not None and self.max_ts is not None and \
                self.max_ts > self.min_ts:
            return self.min_ts + (self.max_ts - self.min_ts) * self.args.split
        return None

    def apply_split(self):
        """Count each template before and after the cut, and how long
        each side is -- so novelty can compare rates rather than counts.
        A cut at `-30m` in a day-long log puts a day on one side and half
        an hour on the other, and forty before and ten after is then a
        rise of twelve times, not a fall."""
        cut = self.split_point()
        if cut is None:
            # No usable clock: split by record index instead, and say so.
            # The records themselves are the clock.
            cut_idx = int(self.n_records * self.args.split)
            self.span_early = float(cut_idx)
            self.span_late = float(self.n_records - cut_idx)
            for t in self.templates.values():
                if t.last_idx is not None and t.last_idx <= cut_idx:
                    t.early, t.late = t.count, 0
                elif t.first_idx is not None and t.first_idx > cut_idx:
                    t.early, t.late = 0, t.count
                else:
                    t.early = t.late = t.count // 2
            return None
        self.span_early = max(0.0, cut - self.min_ts)
        self.span_late = max(0.0, self.max_ts - cut)
        for t in self.templates.values():
            timed = sum(t.buckets.values())
            if not t.buckets:
                early, late = t.count, 0
            elif t.first >= cut:
                # Exact, not by bucket: a bucket that starts before the cut
                # and holds a record after it would otherwise call a
                # template that is entirely new one that was seen before.
                early, late = 0, timed
            elif t.last < cut:
                early, late = timed, 0
            else:
                early = late = 0
                for b, n in t.buckets.items():
                    bts = (self.bucket_origin or 0) + b * self.bucket_width
                    if bts < cut:
                        early += n
                    else:
                        late += n
            t.early, t.late = early, late
        return cut


# ---------------------------------------------------------------------------
# Reading input
# ---------------------------------------------------------------------------

def open_any(path):
    if path == "-":
        return sys.stdin
    if path.endswith(".gz"):
        return gzip.open(path, "rt", encoding="utf-8-sig", errors="replace")
    if path.endswith(".bz2"):
        return bz2.open(path, "rt", encoding="utf-8-sig", errors="replace")
    if path.endswith(".xz") or path.endswith(".lzma"):
        return lzma.open(path, "rt", encoding="utf-8-sig", errors="replace")
    return io.open(path, "r", encoding="utf-8-sig", errors="replace")


def expand_inputs(paths):
    out = []
    for p in paths:
        if p == "-":
            out.append(p)
        elif any(c in p for c in "*?["):
            out.extend(sorted(globmod.glob(p)))
        else:
            out.append(p)
    return out


def file_mtime(path):
    try:
        return os.path.getmtime(path)
    except OSError:
        return None


def _shift_year(ts, delta):
    dt = datetime.fromtimestamp(ts)
    try:
        return time.mktime(dt.replace(year=dt.year + delta).timetuple())
    except ValueError:          # Feb 29 shifted into a non-leap year
        return ts + delta * 31536000


def _unroll_year(ts, anchor, prev_ts):
    """Put a yearless syslog timestamp in the right year.

    Syslog lines carry no year, and one file crosses New Year's Eve every
    year it survives long enough.  Stamping every line with the file's
    year put "Dec 31" eleven months into the future, which reversed the
    span, dropped the midnight incident into the baseline, and ranked a
    routine heartbeat above it.  Two facts pin the year down: no line can
    be written after the file's last write (so anything "later" than
    mtime belongs to the year before), and a jump half a year backwards
    between adjacent lines is a rollover, not time travel.
    """
    if anchor is not None and ts > anchor + 172800:      # 2 days of skew
        ts = _shift_year(ts, -1)
    if prev_ts is not None and ts < prev_ts - 15552000:  # ~180 days
        ts = _shift_year(ts, 1)
    return ts


def feed(counter, paths, args):
    for path in paths:
        anchor = file_mtime(path) if path != "-" else time.time()
        year = datetime.fromtimestamp(anchor).year if anchor else None
        prev_syslog_ts = None
        try:
            fh = open_any(path)
        except OSError as exc:
            die("cannot read %s: %s" % (path, exc))
        pending_ts = pending_prog = None
        pending_raw = None
        try:
            for line in fh:
                counter.n_lines += 1
                if args.multiline == "auto" and pending_raw is not None and \
                        (is_continuation(line) or is_exception_line(
                            line, pending_ts is not None)):
                    # Keep the top frame only: it is what distinguishes one
                    # call site from another, and the rest is noise.
                    if pending_raw.count("\n") < 2:
                        pending_raw += "\n" + line.strip()[:200]
                    continue
                if pending_raw is not None:
                    _emit(counter, pending_ts, pending_raw, pending_prog, args)
                parsed = parse_line(line, year)
                if parsed is None:
                    pending_raw = None
                    continue
                ts, _host, prog, _pid, msg, fmt = parsed
                if fmt == "syslog" and ts is not None:
                    ts = _unroll_year(ts, anchor, prev_syslog_ts)
                    prev_syslog_ts = ts
                counter.formats[fmt] = counter.formats.get(fmt, 0) + 1
                if args.multiline == "auto":
                    pending_ts, pending_prog, pending_raw = ts, prog, msg
                else:
                    _emit(counter, ts, msg, prog, args)
            if pending_raw is not None:
                _emit(counter, pending_ts, pending_raw, pending_prog, args)
        finally:
            if fh is not sys.stdin:
                fh.close()


def _emit(counter, ts, raw, prog, args):
    if ts is not None:
        if (args.since_epoch and ts < args.since_epoch) or \
                (args.until_epoch and ts > args.until_epoch):
            counter.windowed += 1
            return
    counter.add(ts, raw, prog)


# ---------------------------------------------------------------------------
# Scoring
# ---------------------------------------------------------------------------

import math


def score_templates(counter, baseline, args):
    """novelty, severity and burst over frequency -- see the header."""
    maxc = max((t.count for t in counter.templates.values()), default=1)
    rows = []
    for t in counter.templates.values():
        if t.count < args.min_count:
            continue
        if t.sev < args.min_severity_level:
            continue

        # NEW is a claim -- "not seen before" -- so it is made only when
        # the baseline holds none at all.  It used to be any novelty over
        # 0.99, which a template seen once before and 186 times after
        # reached, and the report then dated "not seen before" to that
        # once.  Novelty itself still scores a steep rise nearly as high
        # as a new arrival; it is the tag that has to be true.
        if baseline is not None:
            base = baseline.get(t.tid, 0)
            new = base == 0
            if base == 0:
                novel = 1.0
            else:
                novel = max(0.0, 1.0 - (base / float(t.count)))
        else:
            early, late = t.early, t.late
            new = late > 0 and early == 0
            if late == 0:
                novel = 0.0
            elif early == 0:
                novel = 1.0
            else:
                # Rates, not counts: the two sides of a cut are rarely the
                # same length.  Where one has no length to speak of, the
                # counts are all there is.
                se, sl = counter.span_early, counter.span_late
                ratio = ((early / se) / (late / sl) if se > 0 and sl > 0
                         else early / float(late))
                novel = max(0.0, 1.0 - ratio)

        burst = 0.0
        bf = 0.0
        if t.buckets:
            vals = [v for v in t.buckets.values() if v > 0]
            peak = max(vals)
            mean = sum(vals) / float(len(vals))
            if mean > 0 and peak >= 5:
                bf = peak / mean
                if bf >= args.burst_factor:
                    burst = min(1.0, math.log(bf) / math.log(20.0))

        freq = math.log10(1 + t.count) / math.log10(1 + maxc) if maxc else 0.0

        w = args.weights
        score = (w["sev"] * (t.sev / 3.0) + w["novel"] * novel
                 + w["burst"] * burst + w["freq"] * freq)
        rows.append({"t": t, "score": score, "novel": novel, "burst": burst,
                     "burst_factor": bf, "freq": freq, "new": new})
    rows.sort(key=lambda r: -r["score"])
    return rows


def time_axis(counter):
    """The first and last bucket of the whole log: one axis for every row.

    Each sparkline used to run from its own template's first occurrence
    to its last, so a burst at 14:21 and a burst at 03:00 drew the same
    shape and the rows could not be read against each other -- which is
    the reason to draw them one above another.
    """
    keys = [b for t in counter.templates.values() for b in t.buckets]
    if not keys:
        return None
    return min(keys), max(keys)


def sparkline(t, counter, ascii_mode, axis=None):
    if not t.buckets:
        return ""
    lo, hi = axis or (min(t.buckets), max(t.buckets))
    span = max(1, hi - lo + 1)
    step = max(1, int(math.ceil(span / float(SPARK_COLS))))
    cols = []
    for i in range(0, span, step):
        s = sum(t.buckets.get(lo + j, 0) for j in range(i, min(i + step, span)))
        cols.append(s)
    if not cols:
        return ""
    peak = max(cols) or 1
    chars = SPARK_ASCII if ascii_mode else SPARK_UNI
    n = len(chars)
    return "".join(chars[min(n - 1, int(c * n / (peak + 1)))] for c in cols)


# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

# Set once the log is read: whether its records fall on more than one day.
# A time alone is ambiguous the moment they do -- "23:50 -> 00:03" could be
# thirteen minutes or a day and thirteen minutes -- so every time printed
# then carries its date as well.
_DATED = [False]


def fmt_time(ts, idx=None):
    if ts is None:
        return "#%s" % (idx if idx is not None else "?")
    try:
        return datetime.fromtimestamp(ts).strftime(
            "%Y-%m-%d %H:%M:%S" if _DATED[0] else "%H:%M:%S")
    except (ValueError, OSError, OverflowError):
        return "?"


def date_times_if_needed(counter):
    """Turn dates on when the log's first and last records differ in day."""
    _DATED[0] = False
    if counter.min_ts is None or counter.max_ts is None:
        return
    try:
        _DATED[0] = (datetime.fromtimestamp(counter.min_ts).date()
                     != datetime.fromtimestamp(counter.max_ts).date())
    except (ValueError, OSError, OverflowError):
        pass


def _plural(n, word, many=None):
    return "%s %s" % ("{:,}".format(n),
                      word if n == 1 else (many or word + "s"))


_WORDS = ["zero", "one", "two", "three", "four", "five", "six", "seven",
          "eight", "nine", "ten"]


def _count_word(n):
    return _WORDS[n] if 0 <= n < len(_WORDS) else str(n)


def render_human(counter, rows, cut, args):
    out = []
    span = ""
    if counter.min_ts and counter.max_ts:
        span = "%s -> %s" % (fmt_time(counter.min_ts),
                             fmt_time(counter.max_ts))
    out.append("%s -- %s, %s, %s%s"
               % (PROG, args.source_label, _plural(counter.n_lines, "line"),
                  _plural(len(counter.templates), "template"),
                  ", " + span if span else ""))
    if args.baseline_templates:
        base_desc = "baseline: the templates saved in %s" \
            % args.baseline_templates
    elif args.baseline:
        base_desc = "baseline: %s" % args.baseline
    elif cut:
        base_desc = "baseline: everything before %s" % fmt_time(cut)
    else:
        base_desc = "baseline: first %d%% by line number" % int(args.split * 100)
    out.append("             %s, buckets %s"
               % (base_desc, fmt_span(counter.bucket_width)))
    if counter.no_ts and counter.no_ts == counter.n_records:
        out.append("             no timestamps found -- ordering by line "
                   "number")
    elif counter.no_ts and (args.since_epoch or args.until_epoch):
        # A window can only be applied to a record that carries a time.
        # These were kept, because dropping a line for having no timestamp
        # would lose the stack traces and the dmesg tail that are the
        # reason to run this at all -- but kept silently they outranked
        # the records the window did apply to, marked NEW against a
        # baseline they were never in. Same rule as everywhere here: say
        # what was done to the data.
        out.append("             %s record%s carry no timestamp: --since/"
                   "--until could not be applied to %s, and %s counted"
                   % ("{:,}".format(counter.no_ts),
                      "" if counter.no_ts == 1 else "s",
                      "it" if counter.no_ts == 1 else "them",
                      "it is" if counter.no_ts == 1 else "they are"))
    out.append("")

    if not rows:
        out.append("  Nothing met the filters.  Lower --min-count or "
                   "--min-severity.")
        return "\n".join(out)

    axis = time_axis(counter)
    for i, r in enumerate(rows[:args.top], 1):
        t = r["t"]
        tag = "NEW" if r["new"] else ("RISING" if r["novel"] >= 0.5 else "")
        out.append("  #%-2d score %-5.1f %-7s sev=%-6s %sx %s"
                   % (i, r["score"], tag, SEV_NAMES[t.sev],
                      "{:,}".format(t.count),
                      sparkline(t, counter, args.ascii, axis)))
        prog = ("%s: " % t.program) if t.program else ""
        # Whole: the key is already cut at --max-template-len, and a
        # second, shorter cut here hid the end of exactly the templates
        # that had been given room for one.
        out.append("      %s%s" % (prog, t.key))
        detail = "      first %s   last %s" % (
            fmt_time(t.first, t.first_idx), fmt_time(t.last, t.last_idx))
        if r["burst"] > 0:
            detail += "   burst %.0fx" % r["burst_factor"]
        out.append(detail)
        if r["new"] and t.first is not None:
            out.append("      not seen before %s; %s since"
                       % (fmt_time(t.first), "{:,}".format(t.count)))
        out.append("")

    if len(rows) > args.top:
        out.append("  ... %d more (--top %d)"
                   % (len(rows) - args.top, len(rows)))
    if counter.evicted:
        out.append("  %s templates were evicted into <OTHER> (%s records) -- "
                   "raise --max-templates to see them"
                   % ("{:,}".format(counter.evicted),
                      "{:,}".format(counter.evicted_count)))
    out.append("")
    out.extend(_hints(counter, rows, args))
    return "\n".join(out)


def fmt_span(secs):
    """A width a person reads at a glance: `8m32s`, not `8.53333m`.

    Bucket widths double from a second, so past a minute they are almost
    never a round number of anything, and `%g` of the minutes printed
    the fraction to six places.
    """
    if secs < 60:
        return "%gs" % secs if secs != int(secs) else "%ds" % secs
    secs = int(round(secs))
    if secs < 3600:
        m, s = divmod(secs, 60)
        return "%dm%02ds" % (m, s) if s else "%dm" % m
    h, rest = divmod(secs, 3600)
    m = rest // 60
    return "%dh%02dm" % (h, m) if m else "%dh" % h


def _hints(counter, rows, args):
    """Read the ranking and say what it means.  Two things matter most:
    findings that start together are usually one event, and a huge count
    with no novelty is almost always background noise."""
    out = ["  WHAT TO DO NEXT"]
    top = rows[:args.top]
    fresh = [r for r in top if r["new"]]
    news = [r for r in fresh if r["t"].first is not None]

    grouped = []
    if len(news) >= 2:
        news_sorted = sorted(news, key=lambda r: r["t"].first)
        window = max(counter.bucket_width * 2, 120)
        cluster = [news_sorted[0]]
        for r in news_sorted[1:]:
            if r["t"].first - cluster[-1]["t"].first <= window:
                cluster.append(r)
            else:
                if len(cluster) >= 2:
                    grouped.append(list(cluster))
                cluster = [r]
        if len(cluster) >= 2:
            grouped.append(cluster)

    if grouped:
        c = grouped[0]
        marks = ["#%d" % (rows.index(r) + 1) for r in c]
        if len(marks) > 3:
            names = "%s and %d more" % (", ".join(marks[:3]), len(marks) - 3)
        else:
            names = " and ".join(marks)
        out.append("    * %s start within %s of each other. Read them as one "
                   "event rather than %s: the first one is the cause and "
                   "the others are what it broke."
                   % (names, fmt_span(max(counter.bucket_width * 2, 120)),
                      _count_word(len(c))))
        out.append("      Earliest is at %s -- start there."
                   % fmt_time(c[0]["t"].first))
    elif fresh:
        r = fresh[0]
        when = (" from %s" % fmt_time(r["t"].first)
                if r["t"].first is not None else "")
        out.append("    * #%d is new in this window (%s%s). "
                   "That is the thing that changed."
                   % (rows.index(r) + 1,
                      _plural(r["t"].count, "occurrence"), when))

    noisy = [r for r in top
             if r["novel"] < 0.2 and r["freq"] > 0.8 and r["t"].count > 1000]
    if noisy:
        r = noisy[0]
        out.append("    * #%d is %s lines and steady across the whole window, "
                   "so it is background, not your problem -- it is only "
                   "listed because of its volume."
                   % (rows.index(r) + 1, "{:,}".format(r["t"].count)))

    if not fresh:
        # "Nothing is new" is a claim about the whole ranking, not about
        # the rows --top let through: with --top 3 it used to be said of a
        # log whose fourth row was new.
        below = [r for r in rows[args.top:] if r["new"]]
        if below:
            k = rows.index(below[0]) + 1
            out.append("    * Nothing in the top %d is new, but %s further "
                       "down %s: the first is #%d, and --top %d shows it."
                       % (args.top, _plural(len(below), "template"),
                          "is" if len(below) == 1 else "are", k, k))
        elif args.baseline_templates or args.baseline:
            out.append("    * Nothing here is new relative to the baseline: "
                       "every template in this log is in %s as well."
                       % (args.baseline_templates or args.baseline))
            out.append("      What changed is in how often, if anywhere: "
                       "look for RISING.")
        elif args.split_at:
            out.append("    * Nothing here is new relative to the baseline: "
                       "everything after %s was already there before it."
                       % fmt_time(args.split_at_epoch))
            out.append("      If the trouble began earlier than that, move "
                       "--split-at back.")
        else:
            out.append("    * Nothing here is new relative to the baseline: "
                       "this log looks the same at the end as at the start.")
            out.append("      If you know when the trouble started, say so "
                       "and the comparison gets sharper:  %s ... "
                       "--split-at HH:MM" % PROG)
    if counter.no_ts and counter.no_ts == counter.n_records:
        out.append("    * These lines carry no timestamps, so first/last are "
                   "line numbers and bursts cannot be detected.")
    out.append("")
    return out


CSV_FIELDS = ["template_id", "rank", "count", "pct", "first_seen",
              "last_seen", "severity", "program", "novel", "burst_factor",
              "score", "template", "example"]


def render_csv(counter, rows, path):
    fh = io.open(path, "w", newline="", encoding="utf-8") if path else sys.stdout
    try:
        w = csv.DictWriter(fh, fieldnames=CSV_FIELDS, lineterminator="\n")
        w.writeheader()
        total = float(counter.n_records or 1)
        for i, r in enumerate(rows, 1):
            t = r["t"]
            w.writerow({
                "template_id": t.tid, "rank": i, "count": t.count,
                "pct": "%.3f" % (t.count * 100.0 / total),
                # Blank when the template has no time, as everywhere here:
                # a record number in a column of epoch seconds read as a
                # moment in 1970.
                "first_seen": ("%.0f" % t.first) if t.first is not None else "",
                "last_seen": ("%.0f" % t.last) if t.last is not None else "",
                "severity": SEV_NAMES[t.sev], "program": t.program or "",
                "novel": "%.3f" % r["novel"],
                "burst_factor": "%.1f" % r["burst_factor"],
                "score": "%.2f" % r["score"],
                "template": t.key, "example": t.example,
            })
    finally:
        if path:
            fh.close()


def render_json(counter, rows, path):
    doc = {
        "meta": {"tool": PROG, "version": VERSION,
                 "lines": counter.n_lines, "records": counter.n_records,
                 "templates": len(counter.templates),
                 "evicted": counter.evicted,
                 "bucket_width_s": counter.bucket_width,
                 "formats": counter.formats},
        "templates": [{
            "template_id": r["t"].tid, "rank": i, "count": r["t"].count,
            "severity": SEV_NAMES[r["t"].sev], "program": r["t"].program,
            "novel": round(r["novel"], 3),
            "burst_factor": round(r["burst_factor"], 2),
            "score": round(r["score"], 3), "template": r["t"].key,
            "example": r["t"].example,
            "first_seen": r["t"].first, "last_seen": r["t"].last,
            "buckets": r["t"].buckets,
        } for i, r in enumerate(rows, 1)],
    }
    text = json.dumps(doc, indent=2, sort_keys=True, default=str)
    if path:
        with io.open(path, "w", encoding="utf-8") as fh:
            fh.write(text + "\n")
    else:
        sys.stdout.write(text + "\n")


def save_templates(counter, path):
    with io.open(path, "w", newline="", encoding="utf-8") as fh:
        w = csv.writer(fh, lineterminator="\n")
        w.writerow(DIGEST_FIELDS)
        for t in sorted(counter.templates.values(), key=lambda x: -x.count):
            w.writerow([t.tid, t.count, t.program or "", t.example])


def load_templates(path):
    out = {}
    try:
        with io.open(path, newline="", encoding="utf-8-sig", errors="replace") as fh:
            for row in csv.DictReader(fh):
                try:
                    out[row["template_id"]] = int(row["count"])
                except (ValueError, KeyError, TypeError):
                    continue
    except OSError as exc:
        die("cannot read template digest %s: %s" % (path, exc))
    return out


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def parse_when(s, ref=None, flag="a time"):
    """'14:20', an ISO stamp, or a relative '-30m' / '-2h'.

    REF is the moment the relative forms count back from and whose day a
    bare clock time falls on: the log's last record for --split-at, and
    for --since/--until -- read before there is a log to look at -- now.
    """
    if not s:
        return None
    s = s.strip()
    m = re.match(r"^-(\d+)([smhd])$", s)
    if m:
        mult = {"s": 1, "m": 60, "h": 3600, "d": 86400}[m.group(2)]
        return (ref or time.time()) - int(m.group(1)) * mult
    m = re.match(r"^(\d{1,2}):(\d{2})(?::(\d{2}))?$", s)
    if m:
        base = datetime.fromtimestamp(ref or time.time())
        try:
            dt = base.replace(hour=int(m.group(1)), minute=int(m.group(2)),
                              second=int(m.group(3) or 0), microsecond=0)
        except ValueError:
            # 25:00 is the shape of a time and not one.  It reached the
            # clock arithmetic and came back as a traceback.
            dt = None
        if dt is not None:
            return time.mktime(dt.timetuple())
        v = None
    else:
        v = _parse_ts_any(s)
    if v is None:
        die("cannot understand time %r for %s (try HH:MM, an ISO stamp, "
            "or -30m)" % (s, flag))
    return v


def parse_weights(s, source="--weights"):
    """SOURCE is where S came from -- the flag, or LOGTRIAGE_WEIGHTS -- so
    a refusal says which one to go and fix."""
    w = {"sev": 3.0, "novel": 3.0, "burst": 2.0, "freq": 1.0}
    if not s:
        return w
    for part in s.split(","):
        if "=" not in part:
            die("%s wants k=v pairs, got %r" % (source, part))
        k, v = part.split("=", 1)
        if k.strip() not in w:
            die("%s: unknown weight %r (want sev, novel, burst or freq)"
                % (source, k))
        try:
            w[k.strip()] = float(v)
        except ValueError:
            die("%s: weight %r is not a number" % (source, v))
    return w


def build_parser():
    p = argparse.ArgumentParser(
        prog=PROG, description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("paths", nargs="*", metavar="FILE")
    p.add_argument("--version", action="version",
                   version=(
                       "%s %s\n"
                       "Copyright (C) 2026 Martin J. Gallagher\n"
                       "License: GPL-3.0-or-later <https://www.gnu.org/licenses/gpl-3.0.html>\n"
                       "This is free software: you are free to change and redistribute it.\n"
                       "There is no warranty, to the extent permitted by law."
                   ) % (PROG, VERSION))
    p.add_argument("--top", type=int, default=_env_num("TOP", 10, int))
    p.add_argument("--min-count", type=int, default=1)
    p.add_argument("--min-severity", default="info",
                   choices=["info", "warn", "error", "crit"])
    p.add_argument("--split", type=float, default=0.5)
    p.add_argument("--split-at")
    p.add_argument("--baseline", default=_env("BASELINE"))
    p.add_argument("--baseline-templates")
    p.add_argument("--save-templates")
    p.add_argument("--since")
    p.add_argument("--until")
    p.add_argument("--bucket", type=float, default=_env_num("BUCKET", None))
    p.add_argument("--burst-factor", type=float, default=5.0)
    # Left unset here and read in _main, so a bad value can be refused
    # under the name it came from.
    # Read here, as the numbers above are, so that a bad LOGTRIAGE_WEIGHTS
    # is refused by name under --help too, before argparse prints it.
    parse_weights(_env("WEIGHTS"), "LOGTRIAGE_WEIGHTS")
    p.add_argument("--weights")
    p.add_argument("--by", default="program", choices=["program", "none"])
    p.add_argument("--multiline", default="auto", choices=["auto", "off"])
    p.add_argument("--rule", action="append", metavar="RE=>NAME")
    p.add_argument("--keep-paths", action="store_true")
    p.add_argument("--keep-quoted", action="store_true")
    p.add_argument("--keep-numbers", action="store_true")
    p.add_argument("--max-template-len", type=int, default=512)
    p.add_argument("--max-templates", type=int,
                   default=_env_num("MAX_TEMPLATES", 20000, int))
    p.add_argument("--example-len", type=int, default=300)
    p.add_argument("--csv", nargs="?", const="", metavar="PATH")
    p.add_argument("--json", nargs="?", const="", metavar="PATH")
    p.add_argument("--ascii", action="store_true")
    p.add_argument("--mask", metavar="LINE",
                   help="show how one line is templated, then exit")
    p.add_argument("--parse", metavar="LINE",
                   help="show how one line is split up, then exit")
    return p


# A relative time starts with '-', which argparse reads as the next option,
# so `--since -30m` was refused -- by a tool whose own error message
# recommends exactly that spelling. Gluing the pair back together here is
# the smallest fix that keeps the documented form working, and it only
# touches a value that looks like a relative time, so a genuine following
# option is left alone.
REL_TIME_RE = re.compile(r"^-\d+[smhd]$")


def glue_relative_times(argv, options):
    """`--since -30m` -> `--since=-30m`, for the options that take a time."""
    out, i = [], 0
    while i < len(argv):
        arg = argv[i]
        if arg in options and i + 1 < len(argv) \
                and REL_TIME_RE.match(argv[i + 1]):
            out.append("%s=%s" % (arg, argv[i + 1]))
            i += 2
            continue
        out.append(arg)
        i += 1
    return out


TIME_OPTIONS = ("--since", "--until", "--split-at")


# ---------------------------------------------------------------------------
# Never write over a log
# ---------------------------------------------------------------------------
#
# --csv and --json take an optional path, so `logtriage --csv app.log` is
# app.log as the place to write and stdin as the log -- and with anything
# on stdin, the CSV went over app.log.  A tool for reading logs must never
# be the thing that destroyed one.
#
# Reading an existing file as the input instead was considered and not
# done: `tail -f x | logtriage --csv report.csv`, run a second time, would
# then read last run's report as its log.  An existing path is not
# evidence of which one was meant; what it holds is.

DIGEST_FIELDS = ["template_id", "count", "program", "example"]


def _written_by_us(path, flag):
    """Whether PATH is empty or already holds what FLAG writes."""
    try:
        if os.path.getsize(path) == 0:
            return True
        with io.open(path, encoding="utf-8-sig", errors="replace") as fh:
            first = fh.readline(65536).rstrip("\r\n")
            second = fh.readline(65536)
    except OSError:
        return True     # nothing readable to lose; the write says the rest
    if flag == "--csv":
        return first == ",".join(CSV_FIELDS)
    if flag == "--json":
        return first == "{" and second.strip().startswith('"meta"')
    return first == ",".join(DIGEST_FIELDS)


def _reads_as_a_log(path, lines=5):
    """Whether the first lines of PATH carry a prefix a log line has."""
    try:
        with io.open(path, encoding="utf-8-sig", errors="replace") as fh:
            for _ in range(lines):
                line = fh.readline(65536)
                if not line:
                    break
                parsed = parse_line(line)
                if parsed is not None and parsed[5] != "bare":
                    return True
    except OSError:
        pass
    return False


def refuse_to_clobber(outputs, args):
    """Refuse an output path that holds something this did not write and
    is either a log or, with no FILE named, very likely the one meant."""
    for flag, value in outputs:
        if not os.path.isfile(value) or _written_by_us(value, flag):
            continue
        if not args.paths_given and flag != "--save-templates":
            die("%s was given %r, which is taken as the output path -- and "
                "it already holds something %s did not write, so it is not "
                "being replaced.  The file comes first if that is the log "
                "you meant to read: `%s %s %s`."
                % (flag, value, PROG, PROG, value, flag))
        if _reads_as_a_log(value):
            die("%s %s already holds what reads as a log, and %s does not "
                "write over one.  Name another path, or remove it first if "
                "it really is to go." % (flag, value, PROG))


def _same_file(a, b):
    try:
        return os.path.samefile(a, b)
    except OSError:
        return os.path.realpath(a) == os.path.realpath(b)


def refuse_to_overwrite_inputs(outputs, paths, args):
    """An output that is also an input would be destroyed by being read.

    A saved digest is the exception, for --save-templates only: reading
    yesterday's and saving today's over it is a rolling baseline, and the
    digest is read in full before anything is written.
    """
    inputs = [p for p in paths if p != "-"]
    if args.baseline:
        inputs.extend(p for p in expand_inputs([args.baseline]) if p != "-")
    for flag, value in outputs:
        sources = list(inputs)
        if args.baseline_templates and flag != "--save-templates":
            sources.append(args.baseline_templates)
        for src in sources:
            if _same_file(value, src):
                die("%s %s is also an input: writing there would destroy "
                    "what is being read" % (flag, value))


def _main(argv=None):
    _stdio_safe()
    if argv is None:
        argv = sys.argv[1:]
    args = build_parser().parse_args(glue_relative_times(argv, TIME_OPTIONS))
    # `-` is stdout, as it is in reckon.  Taken literally it is a file
    # called `-` in the current directory: `resolve --json -` wrote one,
    # and it was committed to this repository by accident.
    for key in ("csv", "json"):
        if getattr(args, key) == "-":
            setattr(args, key, "")
    # Two documents on one stdout is neither of them.
    if args.csv == "" and args.json == "":
        die("--csv and --json both want standard output, where only one "
            "document can go: give one of them a path")
    if args.weights is not None:
        args.weights = parse_weights(args.weights)
    else:
        args.weights = parse_weights(_env("WEIGHTS"), "LOGTRIAGE_WEIGHTS")
    args.min_severity_level = SEV_LEVELS[args.min_severity]
    # --split is a fraction of the log, so a value outside it puts the
    # baseline boundary outside the log's own time range -- and nothing
    # said so. `--split 2` printed "baseline: everything before 23:59:36"
    # for a log ending at 13:59:48, making the whole file baseline: every
    # NEW mark disappeared and the findings that matter quietly lost the
    # score that comes with being new.
    if not 0.0 < args.split < 1.0:
        die("--split is a fraction of the log and wants to be between 0 "
            "and 1, got %g" % args.split)
    if not args.ascii and os.environ.get("LANG", "") in ("C", "POSIX", ""):
        args.ascii = True
    masks = build_masks(args)

    if args.mask is not None:
        key = mask_line(args.mask, masks, args.max_template_len)
        sys.stdout.write("%s\n" % key)
        # The id the report would give this line, so it can be looked up
        # in a CSV: worked out the way the report works it out, from the
        # message with its prefix parsed off and, under --by program, the
        # program's name.  It used to hash the whole masked line with no
        # program, which matched a report's id only under --by none and
        # only for a line with no prefix.
        parsed = parse_line(args.mask)
        if parsed is not None:
            _ts, _host, prog, _pid, msg, _fmt = parsed
            prog = prog if args.by == "program" else None
            tkey = mask_line(msg, masks, args.max_template_len)
            if prog or tkey != key:
                sys.stdout.write("template: %s%s\n"
                                 % (("%s: " % prog) if prog else "", tkey))
            key = template_id(prog, tkey)
        else:
            key = template_id(None, key)
        sys.stdout.write("id: %s\n" % key)
        return 0
    if args.parse is not None:
        parsed = parse_line(args.parse)
        if parsed is None:
            sys.stdout.write("empty line\n")
            return 0
        ts, host, prog, pid, msg, fmt = parsed
        sys.stdout.write(
            "format:  %s\nts:      %s\nhost:    %s\nprogram: %s\npid:     %s\n"
            "message: %s\n"
            % (fmt, ("%s (%.0f)" % (fmt_time(ts), ts)) if ts else "-",
               host or "-", prog or "-", pid or "-", msg))
        return 0

    # Remembered before the stdin fallback rewrites it, so a later error
    # can tell "you named no file" from "you named one".
    args.paths_given = bool(args.paths)
    outputs = [(flag, value) for flag, value in
               (("--csv", args.csv), ("--json", args.json),
                ("--save-templates", args.save_templates)) if value]
    refuse_to_clobber(outputs, args)
    if not args.paths:
        if sys.stdin.isatty():
            build_parser().print_help()
            return 2
        args.paths = ["-"]
    paths = expand_inputs(args.paths)
    if not paths:
        die("no input files matched")
    args.source_label = paths[0] if len(paths) == 1 else \
        "%d files" % len(paths)
    refuse_to_overwrite_inputs(outputs, paths, args)

    # Before the log is read, so by this machine's clock: a bare HH:MM is
    # today, and -30m counts back from now.  --split-at waits for the log
    # and counts from its last record instead.
    args.since_epoch = parse_when(args.since, flag="--since") \
        if args.since else None
    args.until_epoch = parse_when(args.until, flag="--until") \
        if args.until else None

    counter = Counter(args, masks)
    if args.bucket:
        counter.bucket_width = float(args.bucket)
    feed(counter, paths, args)

    if not counter.n_records:
        # The commonest way to get here is not an empty log: it is
        # `logtriage --csv /var/log/syslog`, where --csv takes an optional
        # path and swallows the file you meant to read, leaving stdin --
        # which under ssh or a pipeline is empty rather than a terminal, so
        # the usual help-on-no-input guard never fires.  Say so, because
        # the bare message sends people looking at the log instead.
        hint = ""
        for flag, value in (("--csv", args.csv), ("--json", args.json)):
            if value and not args.paths_given and os.path.isfile(value):
                hint = ("  Note %s was given %r, which exists -- if that is "
                        "the log you meant to read, it has been taken as the "
                        "output path instead.  The file comes first: "
                        "`%s %s %s`." % (flag, value, PROG, value, flag))
                break
        if counter.windowed and not hint:
            # Every record had a time and none of them was in the window.
            # On a log from yesterday that is the usual reason: --since
            # 14:20 is today's 14:20.
            die("%s in %s %s inside the --since/--until window.  That is "
                "read by this machine's clock -- a bare HH:MM is today, -30m "
                "counts back from now -- so for an older log give the date "
                "as well (2026-01-07T14:20)"
                % ("the one timed record" if counter.windowed == 1 else
                   "none of the %s timed records"
                   % "{:,}".format(counter.windowed),
                   args.source_label,
                   "does not fall" if counter.windowed == 1 else "falls"),
                1)
        die("no log records found in %s%s" % (args.source_label, hint), 1)
    date_times_if_needed(counter)

    args.split_at_epoch = None
    if args.split_at:
        args.split_at_epoch = parse_when(
            args.split_at, counter.max_ts or time.time(), "--split-at")

    baseline = None
    if args.baseline_templates:
        baseline = load_templates(args.baseline_templates)
    elif args.baseline:
        bpaths = expand_inputs([args.baseline])
        bc = Counter(args, masks)
        feed(bc, bpaths, args)
        baseline = {tid: t.count for tid, t in bc.templates.items()}

    cut = counter.apply_split() if baseline is None else None
    rows = score_templates(counter, baseline, args)

    if args.save_templates:
        with _WriteGuard(args.save_templates) as wg:
            save_templates(counter, wg.target)

    if args.csv is not None:
        with _WriteGuard(args.csv or None) as wg:
            render_csv(counter, rows, wg.target)
    if args.json is not None:
        with _WriteGuard(args.json or None) as wg:
            render_json(counter, rows, wg.target)
    # The report goes to stdout unless a document already has it: a CSV
    # or JSON written to a file leaves stdout to the report, as it would
    # be without them.
    if args.csv != "" and args.json != "":
        sys.stdout.write(render_human(counter, rows, cut, args) + "\n")
    return 0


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
