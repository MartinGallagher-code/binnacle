# Conventions

The rules every tool here follows. Each is load-bearing: they are written
down because breaking one produces a tool that is confidently wrong, which
is worse than no tool.

## A missing measurement is `None`, never `0`

A fact that could not be measured is absent, and whatever needed it is
reported as **skipped with the reason**:

```text
  skipped   oom kills          kernel log unreadable -- rerun with sudo
  skipped   tasks waiting      no /proc/pressure -- kernel < 4.20
```

A tool that quietly checks less when run without root is worse than one that
says so, because a clean report you cannot trust is worse than no report at
all.

## Blank means not measured

The same rule in the data. A `netmesh` pair whose replies dried up writes no
RTT at all rather than a zero, and averages skip blanks rather than being
flattered by them. Zero is a measurement; blank is the absence of one.

## Causes outrank symptoms

A swapping box also looks CPU-busy. A box with dying disks also looks
I/O-bound. Reporting the symptom over the cause is how an hour gets spent
tuning the wrong thing, so `why-slow` carries an explicit precedence table
that pulls causes to the front of the verdict even when the symptom's number
is larger.

## Failures are findings

An unreachable host is a group in the report, not a line on stderr you can
scroll past. `agree` gives failed, timed-out and unreachable hosts their own
groups; `reachable` records *why* each host failed in the file itself.

> "3 hosts never answered" is usually the finding. A tool that prints those
> to stderr and moves on lets you believe you checked them.

## Say what was done to the data

`agree` prints which normalizations were active on every run, because
"47 agree" means nothing if you masked every number to get there — and it
says so outright when masking produced the agreement.

`logtriage` prints the score components, so you can see *why* a template is
ranked first. `netmesh` marks ping-only rows as `probe=ping` and segregates
them, because they carry no receiver-side truth.

## Diagnose, don't dump

Every tool ends with a **WHAT TO DO NEXT** section that reads the numbers it
just collected, names the mechanism, and gives an exact command. A clean run
says so plainly — no output reads like breakage.

## Deterministic output

Fan-out results are replayed in host-list order, never completion order.
Template ids are hashes of content. Rules evaluate in a fixed order. Two runs
over the same input produce byte-identical output, so you can diff
yesterday's against today's — and so a fleet's results can be grouped at all.

## Every knob has a flag and an environment variable

So a setting can live in a profile or a unit file instead of on every
command line. Each tool's `--help`, gathered in the
[CLI reference](cli.md), lists the variables that tool reads.

A flag given on the command line **replaces** the variable's value; it never
adds to it. `RESOLVE_SERVERS=a,b resolve -S c` asks `c` alone, and
`AGREE_SERVERS` gives way to `--servers` the same way.

A variable that should hold a number and does not is refused by name, with
exit status 2, before anything runs and whatever else was asked, `--help`
included: `WHY_SLOW_TOP is not a number: 'abc'`. So is a value a variable
does not accept (`PLUMB_MIN_SEVERITY=bad`), naming the values it does. A
typo in a profile is found the first time the tool runs, not as a
traceback.

## Tidy CSV, kept separate from rendering

`--csv` emits one row per finding, host or template, with lowercase
snake_case headers and no formatting. None of these tools draw anything. The
CSV is the artifact; the human report is a view of it.

An output flag that takes an optional path (`--csv [PATH]`, `--json [PATH]`
and their kin) writes to stdout when the path is left out or is `-`. A `-`
is never a file name: taken literally it leaves a file called `-` in the
current directory, and one was once committed to this repository that way.
For a file that really is called `-`, write `./-`.

When the CSV or JSON goes to stdout, stdout carries that document and
nothing else, so it can be piped straight into the next program. When it is
written to a file, the human report still prints, as it would without the
flag. Only one document can go to stdout: asking for two there at once
(`--csv - --json -`) is refused before anything runs, with status 2, and
the refusal names them.

An output is written beside the file it replaces and renamed over it when
it is complete. A run that fails part way (a full disk, a quota, Ctrl-C)
leaves the previous file whole, and a rerun keeps the file's mode and owner
and writes through a symlink rather than replacing it. A file that is added
to rather than replaced (`dredge`'s `--tsv`, and its `--csv` under
`--daemon` after the first pass) keeps its earlier rows where they are, and
each addition goes down in one write. Either way a path that cannot be
written is one line naming it and status 2, never a traceback.

## What is printed is not what is counted

`--min-severity` and `--quiet` shape the printed report only. The verdict,
the CSV, the JSON and `--exit-code` count every finding, so turning the
report down never turns a CRITICAL into a clean exit status, and a script
that reads the CSV sees what the tool saw. To act only on the worst, filter
the CSV's `severity` column.

`logtriage` is the exception, and says so in its `--help`: it ranks
templates rather than judging a box, has no verdict and no `--exit-code`,
and its `--min-severity` and `--min-count` are filters that the CSV and
JSON follow as well. Only `--top` shapes the report alone there.

## Ctrl-C is a stop, not a crash

An interrupted tool says `interrupted` and exits 130, the shell's own status
for SIGINT, whether it was installed or is run as `python3 FILE`.

A reader that stops reading (`| head`, `| grep -q`) is not an error either.
Every tool ends quietly then, with nothing on stderr and status 0, whether
the write that found the pipe closed was the tool's own or the one Python
makes on its way out. That holds under `--exit-code` too: 0 there says the
reader left, not that nothing was found, so a script that wants the
severity reads the status of a run it let finish. Three things are kept
from it. A refusal keeps its status 2. `during` exits with the status of
the command it wrapped, which has finished by the time the report is
written. And a `netmesh` verb with agents running is stopped as a Ctrl-C
stops it, so the hosts are tidied before it exits 0.

SIGTERM and SIGHUP are not a Ctrl-C, and most of the tools are simply ended
by them. Two answer them, having something of their own to stop:
`netmesh`'s `selftest`, `check` and `run` tidy up as they do for a Ctrl-C
and exit 143 or 129 where that would have been 130, and a `dredge --daemon`
asked to stop by SIGINT or SIGTERM finishes the pass in hand and exits 0.

## Standard library only, no imports between modules

Each tool is a complete standalone program. This is not tidiness — it is a
requirement: `netmesh` copies itself to every host in the mesh, and
`agree script ./why_slow.py` pushes a tool to a fleet. A relative import
would break the moment it landed on a machine that has never heard of
`binnacle`.

The consequence is deliberate duplication: `agree` holds a copy of
`logtriage`'s timestamp-mask table, and `reachable` a copy of `agree`'s
range expander and address parser. Each copy carries a comment naming the
canonical one. That is the accepted cost of files that can be scp'd.

The cost has to be paid, not just accepted. Copies drift — that is the
entire reason `shared_tools` exists, and its README says so: *"the two
copies that once existed drifted apart"*. So the suite enforces it. Every
pair declared **verbatim** is compared as code with docstrings stripped, so
prose can be local to each tool while behaviour cannot diverge; a fix
applied upstream and not mirrored fails the run and names the function and
both modules. Every `canonical copy:` pointer is checked to name a file
that exists, because this package moved from `scripts/` to `binnacle/`
once already and one pointer did not follow.

Not every copy is verbatim, and the difference is written down where it
matters. `during` samples every second for minutes, so five of the `/proc`
readers it takes from `why-slow` are deliberately **trimmed** — keeping
only the fields a sample row needs, aggregating where `why-slow` keeps the
parts separate. Its provenance comment names both sets, so a parser fix
upstream is not pasted into a reader that was never the same function.

## Stateless

No dotdir, nothing left running and nothing left behind. State is re-derived
by probing. The exceptions are explicit and named by you: `logtriage
--save-templates`, `reachable`'s edit of the file you passed it, and
`dredge --follow`'s marks -- one file of byte offsets, in the collection
directory you named with `-d`, which is why `--follow` refuses to run
without one.

That last is the shape the rule is really about. A follow cannot re-derive
where it got to by probing: the far side does not know what you already
have, and reading it off the local copy is only true until somebody uses
`--prepend`, `--mark` or `--replace`. A mark that is wrong is a gap in a
collected log or a page repeated, and neither announces itself -- so it is
written down, in a file you can see and delete, rather than guessed.

`dredge --daemon` is the one command that keeps going, and it is a loop in
the foreground rather than a daemon in the Unix sense: no fork, no detach,
no pidfile. `&`, `tmux` or a unit file is how it becomes a service, which
is the arrangement where the thing supervising it is the thing that already
supervises everything else.

## Nothing is destructive without saying so

`reachable` is the only tool that writes to anything you did not ask for by
name, and it defaults to stdout. `agree` carries a mutation guard for
obviously destructive commands, refuses on a non-tty rather than prompting,
and is honest that it is a typo guard rather than security.

## The Python 3.6 floor

Enforced in CI under a real 3.6 interpreter, plus `vermin` for stdlib APIs
newer than the floor that a syntax check cannot see. It is load-bearing
because these files run on whatever `python3` the fleet has, and RHEL 8
ships 3.6.

## Name the codec — a byte is never worth the run

The boxes these tools land on often run `LANG=C`, where Python's default
encoding is ASCII, and the files they read were edited wherever the person
happened to be — including by Notepad and Excel, which prepend a UTF-8
byte-order mark. Neither may change a tool's answer, so every I/O boundary
names its codec instead of taking what the locale offers:

* **Reads decode `utf-8-sig` with `errors="replace"`** — byte-identical to
  UTF-8 unless the file opens with a BOM, in which case the mark is decoded
  away instead of glued to the first token; an undecodable byte costs one
  character, never the finding it appeared in. Subprocess output is decoded
  the same way, and the stdin paths strip a leading BOM themselves.
  `muster` is stricter about one thing: a ticket and a list of items are
  names and nothing else, so a byte that is not UTF-8 in a name is refused
  by file and line rather than swapped for a character that would make it
  the name of something else. In a comment it costs nothing, as anywhere.
* **Writes encode plain UTF-8** — a UTF-8 read round-trips, so a comment in
  a file `reachable` rewrites comes back as the bytes it arrived as, and
  nothing here ever emits a BOM.
* **`_stdio_safe()` runs first in every `main`** — when the locale claims
  ASCII, stdout and stderr are rewrapped with `backslashreplace` so a
  report is never lost to the terminal printing it. It is one of the
  verbatim-duplicated helpers below, so the fourteen copies are held identical.

The failure this prevents is not hypothetical or even a crash: before the
rule, a BOM made `resolve` read a healthy box's `resolv.conf` as empty and
report **no resolvers, CRITICAL** — a missing measurement rendered as a
finding, the exact thing the first convention on this page forbids. To
reproduce that class locally you must defeat PEP 538 with
`PYTHONCOERCECLOCALE=0 PYTHONUTF8=0` as well as setting `LC_ALL=C`, because
modern Python quietly coerces the C locale to UTF-8 — which is why none of
it surfaces on a developer machine and all of it surfaces on the fleet.

## Testing

```bash
bash tests/run_tests.sh              # all seventeen suites, 754 checks
bash tests/run_tests.sh agree        # one suite
```

**No network and no second machine.** `ssh` and `scp` are replaced by a shim
that runs the "remote" command locally in a sandbox directory per fake host,
logging every invocation so a test can assert *what was invoked* as well as
what came back. The only real packets are on loopback: `netmesh`'s own
agents, and a small DNS responder that `resolve` is pointed at — one that
builds its replies independently of the tool's own packet code, so a shared
bug cannot cancel itself out.

`why-slow`'s rules are pure functions of a fact dictionary, so they are
driven from JSON fixtures with no machine in the state being diagnosed —
including boundary cases either side of every threshold. `--proc-root` and
`--sys-root` point the fact layer at a synthetic tree.

Writing this suite found seven real bugs, three of which looked fine when
run by hand: CRLF line endings in a CSV, an IPv6 token mis-parsed into a
nonsense address rather than refused, and an agent that discarded everything
measured since the last interval when told to stop. Extending it has kept
finding them — the [changelog](changelog.md)'s *Fixed* sections carry the
running tally — and the pattern has held throughout: degenerate inputs,
long runs, signals and hostile locales find bugs; reading the code finds
far fewer. Almost everything above exists because executing something
proved a documented claim false.

## Documentation cannot drift

Each tool's `--help` prints its own module docstring, and the
[CLI reference](cli.md) is generated from the live argparse parsers at build
time. A flag cannot exist without being documented, nor linger in the docs
after it is removed.

`--help` is a reference card, not the manual: a summary line, usage
examples, the options and the exit codes, and then a link to the tool's page
here. The explanation -- what it does, why, how it behaves at the edges --
lives in the manual only. The suite holds both halves: every flag has to
appear in `--help`, and `--help` has to stay short and end with that link.
