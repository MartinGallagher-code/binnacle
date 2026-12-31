# Changelog

All notable changes to this project are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.19.0] - 2026-12-31

shared_tools BN-039 and BN-041: faults found while the reference book was
read against this source. In each of the first group, the user's mistake
or an ordinary event ended in a Python traceback.

### Fixed

- **Every tool ends quietly, with status 0, when whatever was reading its
  output stops** (`| head`). `agree`, `during`, `netmesh`, `plumb`,
  `reachable`, `resolve`, `rig`, `skew` and `why-slow` ended in a
  `BrokenPipeError` traceback and status 1. `binnacle`, `dredge`,
  `logtriage`, `manifest`, `muster` and `reckon` already ended quietly, but
  not for an answer short enough to fit Python's buffer: that ended in
  "Exception ignored ... BrokenPipeError" and status 120.
- **`during` exits with the wrapped command's status when its report has
  no reader.**
- **`netmesh check` and `run` whose output is closed while agents are
  probing clean up as they do for a Ctrl-C.** They used to leave the
  agents and the remote directory behind.
- **`dredge --csv` or `--tsv` to a path that cannot be written is refused
  before any host is contacted**, with one line and status 2. It was a
  traceback after the whole fleet had answered.
- **`dredge --csv` is written beside its place and moved in**, so a write
  that fails leaves the previous table; it used to empty it first.
- **`muster` drops a byte order mark from a ticket and from `add`'s
  source**, file or standard input. In a ticket it turned the header
  comment into six unknown items; in a source it became part of the first
  name.
- **`muster` refuses a ticket or source with a byte that is not UTF-8 in
  an item name**, by file and line, with status 2. A ticket was a
  `UnicodeDecodeError` traceback, `add -` a `UnicodeEncodeError` one.
- **`netmesh gen --servers -` drops a byte order mark from standard
  input**, and no longer fails on a byte that is not UTF-8 there.
- **`during` and `why-slow` no longer count an NVMe or MMC partition**
  (`nvme0n1p1`, `mmcblk0p1`) as a disk beside its own disk, **and no longer
  leave out an NVMe namespace numbered 10 or more** (`nvme0n10`), which was
  taken for a partition of `nvme0n1`. Either could put the wrong device,
  or none, in the busiest-disk figure.

### Changed

- **With `--exit-code`, a tool whose reader has gone exits 0**, not the
  severity: the status would otherwise depend on whether the report fitted
  the pipe's buffer.
- **`netmesh` treats a reader that has gone as a Ctrl-C**: it tidies up and
  exits 0, so `netmesh start | head -1` stops where it had got to.
- **`muster add FILE` refuses a file with a non-UTF-8 byte in an item
  name**; it used to store the name with the byte replaced. A stray byte
  in a comment is still harmless.
- **A `dredge --daemon` whose table stops being writable ends with one
  line and status 2** (was a traceback, status 1). A table that is added
  to, `--tsv` always and `--csv` from a daemon's second pass or through
  `--relay`, stays one file, each pass's rows in one write.
- **`during` and `why-slow` ask `/sys` which devices in `/proc/diskstats`
  are whole disks** (`class/block/NAME/partition` and `slaves`), and fall
  back on the name where `/sys` has no such device, as under
  `--proc-root`.
- **md RAID arrays, and anything `/sys` shows as built on other devices,
  are no longer counted as disks**, as device-mapper volumes already were
  not: the disks under them are. NVMe multipath path devices
  (`nvme0c0n1`) are not counted either.

## [0.18.2] - 2026-12-27

shared_tools BN-036: `netmesh selftest` had failed once on a busy machine,
with no cause found. The cause is below.

### Fixed

- **`netmesh selftest` no longer fails a healthy machine that is only
  busy.** It counted the probes one agent sent before the other was up, so
  a fifth of a second between the two starting was over its 5% limit. It
  now judges what `summarize` does, the report intervals both agents were
  running for, through the same code, and says what it left out.
- **`netmesh selftest` on a run too short to leave the start and stop out
  says so when it fails**, and suggests a longer `--for`.

### Changed

- **`netmesh selftest` runs its agents with a report every eighth of
  `--for`**, and never more than a second, where it was every two seconds,
  so that there are intervals with both agents up to judge.

## [0.18.1] - 2026-12-23

Docs only; the tools are unchanged (shared_tools BN-033).

### Fixed

- **`why-slow`'s rule table gives both thresholds of `IO_STALL`.** It named
  only the critical one (`psi.io.full10` at 10%); the rule also warns at
  `psi.io.some10` of 20%, as `--rules` says.

## [0.18.0] - 2026-12-23

shared_tools BN-029 to BN-032: what the work on 0.17.0 turned up and left.
Each item was confirmed against 0.17.0 before it was changed.

### Added

- **`netmesh`: `selftest`, `check` and `run` answer SIGHUP** (a closed
  terminal, a dropped ssh session) as they answer SIGTERM: they tidy up, say
  `hung up`, and exit 129 where a Ctrl-C exits 130. A SIGHUP that was being
  ignored when netmesh started (`nohup`) stays ignored.
- **`agree` says which names in the list are one address**
  (`vip[1-2]=10.20.1.9`, or `a=10.0.0.1,b=10.0.0.1`), in one line on stderr
  before any host is contacted: a machine answers once under each of its
  names and agrees with itself. The grouping, the exit status and every
  report, CSV and JSON are unchanged.
- **`during --samples` writes a last column, `procs_hidden`** (1, 0 or
  blank), and `--json` carries `run.procs_hidden`, so `--from-samples`
  reaches the same conclusion about a hidden `/proc` as the live run. A
  series without the column is read as before.

### Changed

- **`during --interval` under 0.02 is a usage error**, exit status 2, naming
  the floor, before anything is run (`DURING_INTERVAL` too). It used to run
  the whole window, sample nothing and exit 1. `--from-samples`, `--rules`
  and `--explain` do not look at it.
- **`netmesh check` and `run` say `terminated`**, not `interrupted`, when it
  was a SIGTERM that stopped them while probing.
- **`netmesh clean`, and so `check`, with `--include-self` removes
  `--remote-dir` itself** after the per-host directories, if a deploy of
  netmesh's made it and nothing else is in it.
- **The manual states each tool's rule for a host written twice the same
  way**, and why: `agree` drops the second, `reachable` probes it once and
  keeps both lines, `dredge` and `netmesh gen` refuse it.
  `docs/conventions.md` says which tools answer SIGTERM and SIGHUP, and with
  what status.
- **`netmesh --help` names its verbs as `VERB` in the usage line** and lists
  them below; it printed all fifteen in braces on one line.

### Fixed

- **`during` passed `INTRUDER` on a `/proc` that hides other users'
  processes.** It now reads how the `/proc` it samples is mounted, and on a
  `hidepid` mount a run that found nobody reports the rule as skipped, with
  the reason, under `--all` and in `--json`. One of your own processes that
  stands out is still a finding.
- **`during`'s "nothing was sampled" message names what happened**: a
  `--settle` that swallowed the window, a Ctrl-C before the first sample or
  inside `--settle`, or a command that finished before the first sample was
  due. It blamed the interval every time. `--interval nan` was a traceback;
  it is a usage error.
- **`netmesh run -- CMD`, interrupted, stopped `CMD` alone**: a script given
  as `CMD` went and the load it had started ran on. The processes descended
  from `CMD` are stopped with it.
- **`netmesh check` or `run` interrupted while deploying or starting** left
  agents running and directories on the hosts, and `check` left its
  temporary mesh on this machine. `check` now cleans the hosts it had
  reached and `run` stops the agents it had started; the status is
  unchanged. `check` also left an empty `netmesh-XXXXXXXX` whenever it
  failed before starting.
- **`netmesh stop` and `clean` on a mesh with no agent of its own left
  stopped another mesh's.** With the pid file gone or stale they looked for
  an agent by name, which is the same for every mesh on the host. They now
  stop only an agent running out of that mesh's own directory; a host with
  no `/proc` is as before.
- **Empty brackets (`app[]`) are refused by name**, exit status 2, by
  `agree`, `reachable`, `dredge` and `netmesh gen`; they were read as a host
  of that name.
- **`muster add` and `manifest` refuse brackets that do not pair or hold
  nothing**, exit status 2. `muster` counted brackets without pairing them;
  `manifest` dropped a half-written term from a comma list and answered
  without it, exit status 0. Their `check_brackets` is held to `agree.py`'s
  by the drift test.
- **No `--help` line is wider than 80 columns**, under either name of a
  command. Twenty were, across eight tools. `tests/test_compose.sh` checks
  the width beside the length.
- **The test suites no longer depend on what else the machine is doing.**
  Each netmesh case takes its own ports and directory; the cases that send a
  signal wait for a sign that the tool has got there; and they pass when the
  suite is run in the background, where SIGINT starts out ignored.

## [0.17.0] - 2026-12-23

shared_tools BN-025 to BN-028: what the work on 0.16.0 turned up and left.
Each item was confirmed against 0.16.0 before it was changed.

### Fixed

- **`netmesh run -- CMD` interrupted by a signal sent to it alone** (`kill
  -INT`, a supervisor) left `CMD` running after it had summarized and
  stopped the agents. It now stops `CMD` first: SIGTERM, then SIGKILL five
  seconds later.
- **`netmesh run` interrupted before any agent had written an interval**
  said there was nothing to summarize and exited 1 without stopping the
  agents, which under `-- CMD` or `--baseline` probe until they are
  stopped. It stops them first now.
- **`netmesh selftest`, `check` and `run` did nothing about a SIGTERM**,
  which is what `timeout` and `kill` send: selftest's agents probed on,
  check cleaned no host, run stopped neither its agents nor its command.
  Each now treats a SIGTERM as it treats a Ctrl-C.
- **`agree` refuses a name given at two different addresses** (`-S
  app01=10.0.0.1,app01=10.0.0.2`), by name and with exit status 2, where
  it used to run against the first and say nothing. The same host written
  twice is still one host.
- **`agree`, `reachable`, `dredge` and `netmesh gen` refuse a host token
  whose brackets do not pair** (`app[1-2]=10.0.0.[1-2`), by name and with
  exit status 2. The half-written range used to be read as text and
  become the address of every host in the token.
- **`dredge` and `netmesh` read `rack[a01-a04]`** as `agree` and
  `reachable` do. Their copies of the range expander had fallen behind
  and refused it; the test that declared copies have not drifted now
  holds them to `agree`'s.
- **`during`: the `WINDOW_LIMITED` advice gives the figure to type.**
  `net.ipv4.tcp_rmem` is set in bytes, and the advice said "past 48828
  KiB"; it now says "past 50000000 (48828 KiB)", in the report, `--csv`
  and `--json` alike. The finding's detail and the facts are unchanged.
- **`why-slow`, `plumb`, `resolve`, `skew`: `--exit-code`'s option line
  no longer says "default: always 0".** Without it the status is 0
  whatever was found; a usage error is still 2 and an interrupt 130.
- **`muster --help` and `dredge --help` list status 130** (interrupted),
  which each has always exited with. A `dredge --daemon` asked to stop
  finishes the pass in hand and exits 0.
- **`during --help` says how status 1 is reached with no command** (a
  `--settle` that swallows the window, Ctrl-C before the first sample, an
  `--interval` under 20 ms), and no longer says an interrupt always exits
  130: Ctrl-C during the window ends it and the report is still made.
- **`docs/tools/during.md`: the `hidepid` caveat says what happens.** On
  a `/proc` mounted `hidepid=2`, another user's processes are not listed,
  so `INTRUDER` passes without naming one and is not reported as skipped.

### Changed

- **`netmesh selftest`, `check` and `run` ended by a SIGTERM print
  `terminated` and exit 143** where a Ctrl-C would exit 130; `check` and
  `run` terminated while probing finish and exit 0 or 1, as they do for a
  Ctrl-C. `--help` and the manual say so.
- **`netmesh gen` refuses a range of unequal counts in the same sentence
  as `agree`, `reachable` and `dredge`.** When it refuses a range in the
  name alone, it says why: one address is one member of the mesh. The
  manual pages of all four say what a range in the name alone means to
  each.
- **No comment in the tools or the tests names a ticket** (BN-028): the
  ids of a private board meant nothing to a reader here. Comments only;
  this file keeps its own.

## [0.16.0] - 2026-12-23

shared_tools BN-021 to BN-024: what a reading of the binnacle book against
the tools turned up in the tools themselves. One wrong answer given in
silence, one leak, and help and manual pages that said more than the code
does.

### Fixed

- **`agree`, `reachable`, `dredge`: a host token with a range on both
  sides of `=`**, such as `app[01-02]=10.20.1.[1-2]`, now pairs up in
  order (`app01=10.20.1.1`, `app02=10.20.1.2`), as `netmesh gen` reads it.
  `agree` used to send both names to the first address and report that
  they agreed; `reachable` checked each name at each address; `dredge`
  refused the token as a name given twice.
- **`netmesh selftest` interrupted by a SIGINT sent to it alone** (`kill
  -INT`, a supervisor) exited 130 and left its two agents probing until
  their `--duration` ran out, in a directory already removed. It now stops
  them first (SIGTERM, then SIGKILL after five seconds) and still exits
  130. A Ctrl-C at a terminal already reached the agents.
- **`agree --help` and the manual no longer say that every tool's CSV
  begins `host,ts`**, or that `--fleet-csv` masks the host and ts columns:
  they say what `--mask-hosts` and `--mask-times` replace, and where.
  `docs/composing.md` says the same.
- **`docs/tools/netmesh.md` said ICMP "is handled by the router control
  plane".** That is true only of a ping addressed to the router. A ping to
  a host is forwarded like any packet; what sets ICMP apart is having no
  ports, so a device that sorts traffic by port may treat it by a rule of
  its own.
- **`docs/tools/during.md`**: nothing is lost without root, and no
  per-process I/O is sampled; it had said per-process I/O was lost.
- **`during --explain SHIFTED` and `--rules`** say that one sample in a
  second bound state is enough: there is no minimum share. The rule is
  unchanged.
- **`docs/tools/muster.md`** said a `MUSTER_LEASE` that is not a duration
  is refused before anything else runs. Only `take` reads it, and only a
  `take` without `--lease` refuses it; the manual and `muster --help` now
  say so. The behaviour is unchanged.

### Changed

- **`agree`, `reachable`, `dredge`: a token whose two sides expand to
  different counts** (`app[01-03]=10.20.1.[1-2]`, or one name with a range
  of addresses) is refused by name with exit status 2, before any host is
  contacted. `agree` used to keep the first address for the name without
  saying so.
- **`during`: `WINDOW_LIMITED` prints its figures as KiB.** They are bytes
  divided by 1,024 and were labelled kB. The numbers, the
  `net_rmem_max_kb` column and the `net.rmem_max_kb` and `net.bdp_kb`
  facts are unchanged.

### Added

- **An "Exit status" section in the `--help` of `why-slow`, `agree`,
  `reachable`, `logtriage`, `netmesh`, `resolve`, `skew` and `during`**,
  each taken from what the code exits with: usage errors (2), an
  interrupt (130), and each tool's own. `netmesh`'s says that `check` and
  `run`, interrupted while probing, tidy up and exit 0 or 1, not 130.
  `docs/tools/logtriage.md` gains its status 1, a log with no records.
- **`agree --help`, `reachable --help` and `dredge --help`** say how a
  range on both sides of `=` is read.

## [0.15.1] - 2026-12-17

shared_tools ST-049: the private board's link is out of `CLAUDE.md`.

### Changed

- **`CLAUDE.md` no longer links the owner's ticket board.** The board is
  private, and only public things are linked from this repository; the
  line that linked it now says so instead. Documentation only: no tool
  changes behaviour.

## [0.15.0] - 2026-12-16

shared_tools BN-017, BN-018 and BN-020: the two items 0.14.0 left, and
two places where 0.14.0 did not do what its notes said. Found while the
binnacle book was brought up to date (BN-019).

### Added

- **`reckon --baseline` compares loss and queueing, beside efficiency.**
  A fault that drops a few per cent of round trips, or fills a buffer,
  while every flow still reaches its rate, moved nothing the comparison
  looked at. Each host's figures are now compared as the median over the
  flows it is an end of:
  - its loss, on the flows the hardware has room for (the ones
    `LOSS_BELOW_CAPACITY` reads; an unpaced flow's loss is the link it
    fills);
  - its RTT added under load, on every flow (with `--idle`).

  Six new rules, `HOST_LOSS_ROSE`, `GROUP_LOSS_ROSE`, `FLEET_LOSS_ROSE`,
  `HOST_RTT_ROSE`, `GROUP_RTT_ROSE` and `FLEET_RTT_ROSE`, name a host whose
  figure rose while its rack held, a rack while the other racks held, or
  the fleet. A rack's finding says whether the flows crossing its boundary
  or those inside it carry the rise. A host the efficiency rules already
  name is not named twice: their finding says what its loss and RTT did.
- `reckon --loss-rise PTS` (`RECKON_LOSS_RISE`, default 1, mx summarize's
  loss line), `--rtt-rise US` (`RECKON_RTT_RISE`, default 50) and
  `--rtt-factor F` (`RECKON_RTT_FACTOR`, default 2) set what counts as a
  rise. An RTT rise has to clear both the microseconds and the factor, so
  a full link's standing queue is not named for jitter.
- `reckon --json` carries each host's `median_loss_pct` and
  `median_added_rtt_us`. With `--baseline` it also carries their figures
  then and the change, and `loss` and `added_rtt` in its `baseline` block.
  `--overlay` carries `reckon_loss` and `reckon_median_added_rtt`. Either
  file is the next run's baseline. No field was renamed or removed.
- **netmesh reports carry probe sequence numbers.** Every `tx` and `rx` row
  ends with `seq_min` and `seq_max`: the lowest and highest probe sequence
  number the interval sent the peer or received from it, blank when there
  were none. Both ends of a pair see the same probes, so these line two
  hosts' reports up with no clock involved.
- `netmesh summarize --json` gains:
  - `window.placed_by`: `sequence`, or `clock` for reports from an older
    agent;
  - `window.hosts`: each host's first and last counted stamps and what it
    left out, on its own clock (`null` for a host with nothing counted);
  - `window.hosts_left_out`;
  - `window_notes`: the summary's sentences about where the window could
    not be placed.

### Changed

- `reckon`: a figure one of the two runs lacks is "not compared", never a
  change, and the BASELINE block says which and why. The cases are:
  - a baseline from reckon 0.14.0 or earlier, which still loads and still
    compares efficiency;
  - a run without `--idle`;
  - an unpaced run;
  - an iperf run.
- `netmesh summarize`:
  - `left out:` under the header, and `--json`'s
    `left_out_start_s`/`left_out_stop_s`, are now the most any one host
    left out, on its own clock.
  - `reports span` is the longest single host's report, on its own clock;
    it used to add the hosts' clock offset.
  - An agent's own first interval is never counted, and its last is
    counted when every other agent was still up, so a correct-clock run's
    figures can shift slightly from 0.14.0's.
- **Two documents on one stdout are refused in every tool.** why-slow,
  plumb, resolve, skew, during, reckon, agree and reachable now refuse,
  before anything runs (status 2), to put two of their documents (CSV,
  JSON, samples, overlay, flows, merged CSV) on stdout at once, as dredge
  and logtriage did. A CSV followed by a JSON is neither. 0.14.0's notes
  said every tool refused it.

### Fixed

- **`netmesh` cut its run window by comparing one host's clock with
  another's.** A host whose clock was out had probes cut or kept at the
  wrong place, and that read as loss:
  - one host a minute ahead put 1.74% on a pair that lost nothing;
  - a host a day out put 9.09% on every pair into it;
  - a clock stepped 90 s back mid-run put up to 3.48%;
  - two real agents on loopback, with one clock a minute ahead, read 18%.

  `summarize` (and so `check` and `run`) now places every agent's start and
  stop by the probes' sequence numbers. A probe sent in one host's interval
  and counted in another's ties the two together, whatever the clocks say.
  So the same run gives the same loss figures whatever the clocks' offset,
  of any size, or a step mid-run. Reports from an older agent are still cut
  by the clocks, and the summary says so and points at `skew`.
- `netmesh summarize` says so when the window cannot be placed, rather than
  counting it as loss:
  - a host none of whose intervals had every agent running is left out
    (`Nothing from HOST is counted`), and its pairs get no forward/return
    split;
  - a run too short for any interval to have every agent up still counts
    every row, and says so (`Every row is counted`).
- A bad `LOGTRIAGE_WEIGHTS` is refused by name under `--help` too, as the
  numeric `LOGTRIAGE_*` variables are and as logtriage's manual said.

### Left

- `netmesh`: the forward/return split and `--load-split` still line rows
  up by their stamps. The split withholds what only disagreeing clocks
  produce (BN-016), and the sequence ties could replace its stamp matching.

## [0.14.0] - 2026-12-15

shared_tools BN-016: the 116 rough edges the binnacle book (BN-014) found in
0.13.0, each fixed, documented or left with its reason. The rules every tool
now keeps alike are on the manual's Conventions page.

### Changed

- **Every output file is replaced whole.** `--csv`, `--json`, `--overlay`,
  `--flows`, `--samples`, `--merge-csv`, `--save-templates`, `agree`'s
  baselines and `muster`'s pool are written beside the file and renamed
  over it when complete. A write that fails part way (a full disk, a quota)
  leaves the previous file as it was; it used to be deleted with the
  partial one. A rerun keeps the file's mode and owner, and writes through
  a symlink instead of replacing it.
- **A flag replaces its environment variable; it no longer adds to it.**
  `agree -S`/`--servers`/`--server` replace `AGREE_SERVERS`, `resolve -S`
  replaces `RESOLVE_SERVERS` and `skew -S` replaces `SKEW_SERVERS`.
- **An environment value that should be a number, and is not, is refused by
  name with exit status 2**, before anything runs and `--help` included,
  in every tool that read one with a traceback before: `agree`, `reachable`,
  `muster`, `why-slow`, `plumb`, `resolve`, `skew`, `during` and
  `logtriage`. So is a value an enumerated variable does not take
  (`PLUMB_MIN_SEVERITY=bad`, `RECKON_IPERF_MODE`, `DREDGE_PARSE`), naming the
  ones it does; a bad `MUSTER_LEASE` is refused as not a duration.
- **CSV or JSON on stdout is all that is on stdout; written to a file, it
  leaves the report printed.** `netmesh --json` sends its report and
  progress to stderr, so stdout is valid JSON. `plumb`, `why-slow`,
  `resolve`, `skew`, `during`, `logtriage` and `reachable` print their
  report beside `--csv FILE` and `--json FILE` (plumb printed nothing, and
  `reachable` dropped the list). `dredge --csv -` and `--tsv -` have stdout
  to themselves. Asking for two documents on stdout at once is refused.
- `agree --csv -`, `--json -` and `--merge-csv -` write to stdout, never a
  file called `-`; `agree watch` reads `-b -` as stdin and writes
  `record -b -` and `check --json -` to stdout.
- `dredge` exits 1 when a file is left behind for `--max-bytes` (OVERSIZE),
  as it does for TRUNCATED, and `--quiet` still prints the report for
  anything that makes the status 1. `--every` now implies `--daemon`.
- `muster take --item` is all or nothing: if any named item cannot be
  taken, none is. `muster take` exits 1 when it takes nothing, so
  `while muster take ...; do ...; done` stops; the empty ticket is still
  written.
- `reachable`: an empty host list is a usage error (status 2).
- `why-slow`'s verdict names the cause, not the loudest symptom: rule
  precedence decides whatever the severity, so swap thrashing leads the CPU
  saturation it causes, and INFO findings come last. `--exit-code` still
  reports the worst severity.
- `netmesh doctor` prints `remote-dir=` (it checks the `--remote-dir` it was
  given; `writable=` always checked `/var/tmp`) and `python=` gives the
  remote interpreter's version, not its path.
- `logtriage` refuses an output path it would write over a log, and says so
  with status 2 (see Fixed).
- `skew` says how long chronyd takes to slew a large offset away (83 ms a
  second unless `makestep` allows a step) and names ntpd's 1000-second
  panic threshold past that.
- `during --settle`: the header's window covers only the samples analysed.
- `manifest`: counts in messages agree with their nouns ("373 elements").

### Fixed

- **Ctrl-C on an installed tool prints `interrupted` and exits 130**, as
  `python3 FILE` always did; it printed a traceback, because the console
  scripts call `main()` directly and never reached the handler. For the same
  reason `reckon --flows - | head` (and `dredge`, `logtriage`, `manifest`,
  `muster` and `binnacle` into `head`) ended in a `BrokenPipeError`
  traceback.
- `agree`:
  - WHAT TO DO NEXT covers up to three differing groups and names every
    host of each in the line to paste; it stopped at two groups and three
    hosts.
  - When the largest groups tie, no group is the baseline: the report says
    it is a tie and tells you to fix neither side.
  - A command that exits 124 by itself is `exit:124`, not agree's
    `timeout`; under `script` and `--push` a host ssh cannot reach is
    `unreachable`, not `push-failed`.
  - `--stderr separate` shows each group's stderr beside it (it behaved
    like `ignore`); a run with only `--scrub` no longer warns about masked
    numbers; one of anything is singular.
  - `agree doctor` compares byte for byte as it says, and leaves out
    uptime, which split every fleet into one group per host.
  - `--trim` is accepted, as `--help` says; `--help` names `AGREE_LIMIT`
    and the `SSH_USER` fallback; `watch check` checks the baseline's hosts
    even when `AGREE_SERVERS` is set.
  - Host ranges whose ends share letters before the number expand
    (`node[a01-a04]`), as in `reachable`, `muster` and `manifest`.
- `reachable`:
  - `--require ping|both`: a host that answers ssh but not ping is
    commented out as `no-ping`, counted, and never called kept;
    `--require ping` with no ping to run is refused.
  - The date on a commented-out host says when it went bad, kept across
    rechecks; a range split by a partial failure is put back together when
    the rest heals.
- `muster`: `release --item` without `--as` releases items held by your
  user on this host (it refused every one); `--help` names
  `MUSTER_LOCK_TIMEOUT` and `MUSTER_STALE_LOCK`.
- `why-slow`:
  - `--boot-window` reaches dmesg: raw, `-T`, syslog and ISO stamps are
    aged against uptime, and a line whose age cannot be read is kept.
  - The kernel's thermal-throttling lines, collected and never judged, are
    judged by a new rule, THERMAL_EVENTS (thirty-one rules).
  - Run over ssh from stdin it calls itself `why-slow`, not `-`, and its
    advice names a rerun that works.
  - The generic verdict keeps CPU, TCP, I/O, OOM, PID, FD and ARP in
    capitals, and a long title no longer runs into its detail.
  - `--rules` and `--explain` state when each rule fires.
- `plumb`:
  - One flipped bit in a privileged file is no longer put down to
    hardware: the finding says it fits failing memory only where EDAC
    errors or an M taint say so, that one bit is also all a targeted write
    needs, and to keep the evidence. `--explain CACHE_CORRUPT` agrees.
  - "Whole pages" is measured against the file's own size, so a small
    privileged file emptied in the cache counts; whole pages of other data
    say what else they fit rather than one cause with certainty.
  - The advice names the command as it was run, and under `--all` points at
    the NOT CHECKED list on the screen.
- `resolve`:
  - A short name is asked for the way the system resolver asks it: the
    search list in glibc's order (trailing dot, `ndots`) on every server,
    before a name is called unresolved. The report shows which name
    answered.
  - The search-list cost is measured for every configured type, counts
    queries and takes the slowest name; sub-millisecond times print as
    `0.42ms`, not `0ms`.
- `skew`:
  - A fast clock is "ahead" of its sources; the sentence had ahead and
    behind the wrong way round.
  - Sources that say they are unsynchronised (stratum 16, leap 3) are left
    out of the offset, spread and stratum.
  - Time sources are read as their daemons read them: timesyncd drop-ins
    under `/etc`, `/run`, `/usr/local/lib` and `/usr/lib` (an empty `NTP=`
    resets the list), an all-commented `timesyncd.conf` as timesyncd's
    built-in servers rather than "no sync configured", and chrony's
    `include`, `confdir` and `sourcedir`.
  - An unreadable process table (`hidepid`) is "could not tell", not "no
    time daemon running"; 600 seconds no longer prints as "9m 59s".
- `netmesh`:
  - `check --hops N` and `NETMESH_HOPS` take effect.
  - `--dry-run` prints every ssh and scp command under the host it is for,
    and says no agent was started instead of "2/2 agents running";
    `check --dry-run` no longer waits out `--for`.
  - `doctor` checks the `--remote-dir` it was given; the agent logs what it
    probes when it starts and stops, so `status` shows more than a pid.
  - "Slow pairs cross between two groups" can fire: hosts are grouped by
    the /24 of their mesh address, and the groups are named.
  - `paths --compare` counts tracepath's repeated first hop once, leaves
    each route's own destination out, and refuses two pairs that share
    neither end.
  - WORST PAIRS ranks by loss, then p99, and says so.
  - A forward/return loss split that only disagreeing host clocks could
    produce is withheld for that pair, with a note pointing at `skew`.
  - WHAT TO DO NEXT names `why-slow` and `netmesh run --baseline`, not tools
    that are not here.
- `reckon`:
  - A link faster than the layout says leads the verdict with the layout
    and the hosts disagreeing, not with a link below its hardware.
  - A short rack that already declares its uplinks is told to check them
    at the switch; the overlay never writes `-0.0`; HOSTS and FLOWS put
    anything above its hardware first.
- `during`:
  - `--settle` applies to `--from-samples`.
  - The header's window is what the samples span, and "1 sample" is
    singular; `--all` no longer says per-process sampling was off when it
    was on and found no one busy.
  - A run that was a third or more warmup leads its verdict with that.
- `reckon`, `during`: when `--min-severity` hides every finding, the report
  says how many it hid, and WHAT TO DO NEXT no longer says there is nothing
  to chase.
- `logtriage`:
  - It no longer writes a CSV, JSON or digest over a log: it refuses an
    output path that is one of its inputs or reads as a log, and, with no
    file named, an existing file it did not write, showing the order that
    reads it instead (`logtriage app.log --csv`).
  - A Java exception line printed flush left, with no time of its own,
    stays with the error it belongs to; lines that open with an ISO stamp
    get their time.
  - A time with `Z` or an offset is read as written; a log over more than
    one day prints dates; bucket widths print as `8m32s` or `1h08m`.
  - Severity comes from the record's level word (`ERROR`, `[warn]`,
    `level=`) before the words in the message.
  - Templates print whole, up to `--max-template-len`, and every sparkline
    shares one time axis.
  - NEW means never seen before; a template that was there and is now more
    frequent is RISING, judged by its rate.
  - Durations written as one word (`1h2m3s`) are masked; the hints count
    what they name; `--mask` gives the id the report gives; an untimed
    template has blank `first_seen` and `last_seen` in the CSV; a saved
    digest used as the baseline is named in the header.
  - `--split-at 25:00` (and `--since`/`--until`) is refused with a message
    rather than a traceback, as is `dredge --since 25:00`.
- `dredge`:
  - `DREDGE_TSV` in the environment no longer makes every `dredge PATH`
    exit 2, and `DREDGE_EVERY` no longer turns every run into an endless
    loop: each applies only where it means something.
  - `--max-bytes` and `DREDGE_MAX_BYTES` take `300K`, `100M` or `2G`, as
    the help always said; `--since` takes an ISO stamp with `Z` or an
    offset.
  - A RESYNC host is no longer also listed as unchanged, and a command cut
    off by `--head` is no longer reported as failed.
- `manifest`:
  - `rack[a01-a04]` expands, where it stopped with "cannot expand range".
  - `web[05-08]`, when the layout has no kind called `web`, selects the
    machines named web05 to web08.
  - A `.dc` file given first is the layout even when `MANIFEST_LAYOUT` is
    set; `--layout` and a `.dc` file first together are refused as two
    layouts.
  - `--count` gives its reason on stderr beside a `0`, and a `role=tor`
    selector picks what `--role tor` picks.
- `rig --init`:
  - `(default: stdout)` no longer becomes a value, so uncommenting the line
    no longer writes a file called `stdout`.
  - A flag whose choices appear only in argparse's list (`reachable
    --require`) becomes a choice; `--servers FILE|SPEC`, `--ssh CMD` and
    `--head N` become settings that take a value, not switches.
- `rig`: `{print $1}` is refused like `{print}`, with the same advice to
  double the braces.
- The manual's `binnacle` sample shows the fourteen instruments of today,
  not eleven at 0.6.0.

### Documented

- **`--min-severity` and `--quiet` shape only what is printed**: the verdict,
  CSV, JSON and `--exit-code` count every finding (each tool's `--help` and
  manual, and the Conventions page). `logtriage` is the exception and says
  so: its `--min-severity` and `--min-count` are filters the CSV and JSON
  follow, and only `--top` shapes the report alone.
- **Every tool lists in `--help` the environment variables it reads**, and
  the CLI reference points there instead of a table of its own, which had
  fallen behind four tools.
- `netmesh`: the run window, the forward/return split and `--load-split`
  read each host's wall clock (RTT never does), and `skew` checks clocks.
- `reckon`: a rack's uplinks are one pool, so a mixed set is declared by its
  total; `LOSS_BELOW_CAPACITY` reads paced flows only; `--baseline`
  compares efficiency only; "nothing to compare" (exit 1) still prints the
  report, because its findings say why.
- `during`: the intruder check sees the busiest process in each sample, and
  no rule reads `tcp_retrans_pct`.
- `logtriage --since`/`--until` are read by this machine's clock and
  `--split-at` counts back from the log's last record; `dredge --since` is
  worked out by this machine's clock and zone; `dredge --quiet` keeps the
  report, less its list of files, when something went wrong.
- `why-slow`'s manual no longer claims per-process I/O; `resolve`'s says the
  search-list cost is measured on the first resolver on purpose; `skew`'s
  says where sources are read from.
- `rig`: `--init -- git commit` reads `git commit --help`, which git answers
  with its man page, and then `-h`.
- `binnacle`: exit 1 for "no instruments found", and `binnacle watch` exits
  as `agree watch` does.

### Left

- `reckon --baseline` compares efficiency only. Comparing loss and queueing
  across runs needs rules and thresholds of its own: a feature, not a fix.
- `netmesh`: the trim of the run window still reads each host's clock; the
  forward/return split is protected, the trim is not.

## [0.13.1] - 2026-12-15

shared_tools BN-015: a contributor licence agreement.

### Added

- **`CLA.md`, a contributor licence agreement**: contributors keep their
  copyright and license their work to the maintainer under any terms, so
  it can be offered under commercial licences as well as
  GPL-3.0-or-later. It is shared_tools' `templates/CLA.md`, unchanged.
  A new `CONTRIBUTING.md` and pull request template ask each contributor
  to agree to it, and the README links them.

## [0.13.0] - 2026-12-13

shared_tools BN-013: the five quirks the fleet-tools book (books IO-015)
found while describing binnacle 0.12.1.

### Added

- **`netmesh --overlay FILE`**, on `summarize`, `run` and `check`
  (`NETMESH_OVERLAY`): the Datacenter Layout Viewer's results format, as
  `iperf-orchestrator export-overlay`, `mx export`, `tx export` and
  `reckon --overlay` write it, so a mesh's latency paints on the floor
  plan. Per host: `netmesh_rtt_p50_out` and `_in`, `netmesh_rtt_p99_out`,
  `netmesh_jitter_out`, `netmesh_loss_out` and `_in`, `netmesh_path_mtu`;
  per pair, `netmesh_peer_rtt_p50` and `netmesh_peer_loss` with `peer=`.
  `--overlay-run LABEL` tags every sample `run=LABEL`.

### Fixed

- **`netmesh gen --servers -` reads stdin**, so `manifest floor.dc
  'room[1]' | netmesh gen --servers -` works; it said `server list not
  found: -`. A line may hold several tokens.
- **`netmesh gen` and `check` expand ranges** (`node[01-04]`,
  `node[1,3]`, `rack[a-b]-node[1-2]`), as every other tool here does. A
  range read as one host name was a host that never answered, and
  `reachable` writes ranges back compact. A range in `name=address`
  expands on both sides in step, and refuses unequal counts.
- **`during` no longer crashes on a recorded NUMA node of 0.** A run read
  back with `--from-samples` gives `net_numa` as text, and `NIC_NUMA`
  formatted it as a number: a traceback instead of the finding.
- **`logtriage` masks sizes written with a lowercase k** (`38204206kB`).
  The size rule took `KB`, `MB` and `KiB` but not `kB`, so every OOM kill
  was a template of its own. Template ids of lines holding such sizes
  change.
- **`why-slow --help` states `--top`'s real default, 3**; it said 5.

## [0.12.1] - 2026-11-17

shared_tools BN-012.

### Fixed

- **`-` is stdout in every `--csv [PATH]` and `--json [PATH]`.** `resolve
  --json -` printed nothing and wrote its report to a file called `-` in
  the current directory, which a later `git add -A` picks up -- one sat at
  the root of this repository from 67c5c70 until now. `resolve`, `during`
  (`--samples` too), `plumb`, `skew` and `why-slow` read `-` as stdout now,
  as `reckon` already did, and so do `logtriage` and `reachable`, which
  had the same flags and the same fault. `-` prints exactly what the bare
  flag prints; with no path, or with a real one, nothing changes.
- `why-slow --ssh HOST --csv -` (or `--json -`) is no longer refused as a
  path that would be written on the far box: `-` is not a path, and the
  report comes back on stdout as the bare flag's does.

### Removed

- The stray file named `-` at the repository root: a 139-line `resolve
  --json` dump from a test's fake DNS server, committed by accident.

### Docs

- Each of those tools' `--help` and page under `docs/tools/` says `-` is
  stdout where it lists the flags, `reckon`'s included, and
  `docs/conventions.md` says it once for all of them.

### Tests

- Each of the seven tools' suites writes `--csv -` and `--json -` (and
  `during --samples -`) in a scratch directory, checks the output is on
  stdout and the same as the bare flag's, and that no file called `-` is
  left. `resolve NAME --json -` runs against the fake DNS server, and
  `why-slow --ssh` with `-` against the fake ssh.
- `tests/test_binnacle.sh` fails when a file named `-` is tracked anywhere
  in a checkout of this repository.

## [0.12.0] - 2026-11-17

shared_tools BN-011, the binnacle side of quarterdeck's QD-038.

### Changed

- **agree drops what a host's login shell prints before the command.**
  sshd runs the command through the user's login shell, which reads
  `~/.bashrc`, `/etc/bash.bashrc` or `~/.zshenv` first, and whatever those
  print -- a greeting, a maintenance notice, `bash: warning: setlocale` --
  came back as part of the host's answer. One chatty startup file split the
  fleet into groups that differed by nothing but the greeting, and agree
  then told the owner to fix the hosts that were right; a setlocale warning
  became a failed host's error. The line agree already sends before every
  command (BN-004) now goes to stdout as well as stderr, and on each stream
  everything before it is dropped: it is in no group, diff, report, CSV,
  JSON or baseline, and the host keeps the outcome its command earned. One
  line on stderr names the hosts whose shell printed, and nothing is said
  when none did. No line, no cut: where it never comes (a startup file that
  exits or `exec`s something else) or more than 64 KiB comes first, the
  stream is kept as it came. A quiet host's answer is unchanged, byte for
  byte. agree's own commands on a host (making the run's directory, chmod,
  cleanup, the stop) go after the line too, so a failed push's error is the
  push's.
- The line is found anywhere in the first 64 KiB, not only at the start of a
  line, so a startup file whose last word has no newline (`printf Welcome`)
  no longer hides it -- which in 0.11.0 also left the stop with no process
  group to signal. Past 64 KiB it is still taken off when it comes, so it
  never shows in an answer.

### Added

- `--keep-preamble` (`AGREE_KEEP_PREAMBLE=1`) keeps everything, byte for
  byte as 0.11.0 did, and sends the command exactly as 0.11.0 sent it.
- `watch record` and `watch check` say the same line. A baseline recorded by
  0.11.0 needs no recording again: each probe's answer was always framed by
  lines of its own, so a greeting never got into one.
- Tests: a fake host's login shell can print before the command
  (`fake_login_rc` in `tests/test_helper.bash`), with cases in
  `test_agree.sh`, `test_watch.sh` and `test_stop.sh`;
  `tests/check_real_sshd.sh` checks the same against a real sshd and bash
  reading `~/.bashrc`, under a `HOME` of its own.

## [0.11.0] - 2026-11-17

shared_tools BN-009.

### Added

- **`agree watch`, a standing check of what a fleet is running; `binnacle
  watch` is the same command.** `watch record -b FILE` runs a set of probes
  on every host -- BIOS, CPU microcode, kernel, NIC driver and firmware,
  NIC settings (MTU, speed, rings, channels, offloads) -- all in one ssh
  per host, and saves each host's raw answers, the probe set and the host
  list in FILE. `watch check -b FILE` runs the saved probes again and
  reports the hosts whose answers changed since the baseline (a change
  the whole fleet took at once included) and the hosts that disagree with
  their peers, by `agree run`'s own grouping and normalizations. It exits
  1 if there are any, 3 if there are none but some hosts could not be
  checked, and lists unreachable hosts on their own, never as drift.
  `--probes FILE`, `--probe NAME=COMMAND`, `--skip NAME` and
  `--no-defaults` change the probe set, and `watch probes` prints it as a
  file `--probes` reads; `check --json PATH` writes the findings too.
- `tests/test_watch.sh`, against a fake fleet behind the ssh shim.

## [0.10.2] - 2026-11-16

shared_tools BN-005 and BN-006. No change to any tool.

### Added

- `tests/check_real_sshd.sh` checks agree's stop (0.10.1) under `--sudo`
  (stopped as root) and `--sudo-user nobody`, where `sudo -n` needs no
  password, and skips them elsewhere. Each case first runs in time and
  has to leave its mark, so a mark that never came cannot pass for a
  stop. The check has now also been run on Linux, the `/proc` route:
  OpenSSH 10.0 on Debian, where 0.10.0 fails every stop case and 0.10.1
  passes them.

### Documentation

- The agree manual says why a container whose first process does not reap
  (`docker run` without `--init`) reports a stopped command as
  `NOT STOPPED`: its zombie still counts in the group. agree errs the safe
  way; it never claims a stop it did not make.

### Fixed

- The version moves with every change, as CI requires: 0.10.1 was left in
  place by the change above, which turned `main`'s version check red.

## [0.10.1] - 2026-11-11

shared_tools BN-004, after quarterdeck's QD-026.

### Fixed

- **A command `agree` gives up on is stopped on the host, not only its
  local ssh killed.** Past `--timeout` or `--max-output` agree killed its
  own ssh and reported the host, and the command ran on there: with no
  terminal, sshd does not hang it up. Reproduced against OpenSSH 10.3 on
  macOS before the fix (a command past `--timeout 1` that would write a
  file two seconds on wrote it after agree had reported the host
  `timeout`), as QD-026 had against OpenSSH 9.6. Every command now goes
  out after one line on stderr naming the process group sshd started it
  in (read from `/proc` where there is one), which agree takes off again
  and does not count against `--max-output`. When agree gives up, a second
  ssh sends that group TERM, then KILL, under the same `sudo -n` as the
  command (and, under `--sudo-user`, once more as the ssh user). The
  host's error ends `; agree stopped it on the host`, or `, and may still
  be running on the host: ...` with why; such a host also gets a
  `NOT STOPPED` section and a hint in the report, and a pushed script's
  directory is kept, since the command in it may still be running, and
  reported as not cleaned up. Otherwise the directory is removed only
  after the stop. A shell that does not lead its own process group is
  never signalled.
- agree's own timeout and flood are told apart from a command that itself
  exits 124 or 125: only agree's own are stopped on the host. The outcome
  each is grouped under is unchanged.
- The `--max-output` message no longer says "host killed", which was never
  true of the host; `--help` and the manual say what agree now does.
  `--dry-run` leaves the process-group line out, so the command reads as
  before.
- A command that finishes in time answers byte for byte as before.

### Added

- `tests/test_stop.sh`: the stop against the fake ssh in a new
  `FAKE_SSH_DETACH=1` mode, which runs the "remote" command in a session
  of its own, apart from the client, as OpenSSH does.
- `tests/check_real_sshd.sh`: the same against a real sshd of its own on
  127.0.0.1, with throwaway keys. Not run by CI; it skips where there is no
  sshd.

## [0.10.0] - 2026-11-10

Opened as one pull request with 0.9.0 (shared_tools BN-002), which numbered
the backlog; this section is BN-001's own.

### Changed

- **`agree --push` puts a run's files in a directory of its own, and
  removes only that.** Each run pushes into `--remote-dir/agree.<run id>`,
  made fresh (`mkdir`, never `-p`, so nothing already there is written
  into) and holding `.agree-owned` with the run's id from the moment it
  exists. The command finds it as `$AGREE_DIR`; `agree script` names its
  script `"$AGREE_DIR"/name`, which keeps the random id out of the report,
  so two runs still diff cleanly. The command still runs in the login
  directory, so a relative path among its arguments (`--from-facts
  facts.json`) means what it did. `--pull` reads from the run's directory
  when files were pushed, `--keep-remote` says where the directory is, and
  `--dry-run` shows the `AGREE_DIR=` assignment. **A command that named a
  pushed file by its old path, `/var/tmp/agree/x`, must now say
  `"$AGREE_DIR"/x`.** The directory is 700, or 755 under `--sudo-user`,
  whose user has to read it.

- **`netmesh start` deploys only into a directory it makes, or one it made
  before.** A missing `--remote-dir` is made and marked with
  `.netmesh-owned`, holding the deploy's id; one already there is used only
  if it holds that mark. Anything else -- `~/bin`, `/var/tmp`, a directory
  with someone's files in it -- is refused before a file is copied, and with
  `--keep-going` no agent is started there. Within one run (`check`, `run`),
  collecting, stopping and cleaning act only on the hosts that run deployed
  to, so a report left in a refused directory is not summarized as this
  run's, and `check` stops at once when it deployed nowhere. **A directory
  left by netmesh 0.9.0 or earlier has no mark** (`run` leaves one on every
  host), so `start` and `clean` refuse it once; remove it by hand.

### Fixed

- **`agree --push` deleted `--remote-dir` itself afterwards** -- `rm -rf`
  on `/var/tmp/agree`, or on `~/bin` and everything in it with `--remote-dir
  ~/bin` -- and two runs at once on one host removed each other's files.
  Cleanup now removes the run's own directory and nothing else, and checks
  that on the host, under the same `sudo` as the command: the path ends in
  this run's `agree.<run id>`, holds no `..`, is a real directory and not a
  symlink, and holds `.agree-owned`, a plain file, with this run's id.
  `--remote-dir` goes too only if this run made it and it is empty. A
  refusal, or a cleanup that failed, used to be thrown away; it is now
  reported (`NOT CLEANED UP`, with the host's reason) and the run exits 3,
  without moving the host's answer out of its group. What a failed push
  left is cleaned up the same way. The pattern, and much of the code, is
  quarterdeck's `fleet.guarded_rm` (QD-014).

- **`netmesh clean` ran `rm -rf` on `--remote-dir` with no check that
  netmesh made it.** It now removes the directory only when, on the host,
  the path is not `/`, `.`, `..` or empty and holds no `..`, it is a real
  directory and not a symlink, and it holds `.netmesh-owned`, a plain file
  holding a netmesh deploy id. The agent is stopped either way; a refusal
  names the host and the reason, and `clean` (and `check`) exit 1. `start`
  also checks for the mark before it clears a report or starts an agent in
  the directory.

### Tests

- **`tests/test_cleanup.sh`, the invariant as a suite: 43 cases.** Each
  makes a directory the real way through the fake ssh, breaks the path or
  the mark the way a bug could -- empty, `/`, `~`, `.`, `..`, a `..` in the
  path, `--remote-dir` itself, a symlink, no mark, another run's id, a mark
  that is a link, a file in place of the directory -- and checks the
  cleanup refused, said why, and left every canary where it was. Whole runs
  through the command line: `--remote-dir` holding other files (one named
  like the pushed file) survives `agree --push`; two `agree` runs at once
  on one host keep each other's files; a refused cleanup is reported and
  exits 3; `netmesh` refuses to deploy into, or clean, a directory it did
  not make. A stand-in `rm` on `PATH` refuses any delete of an existing
  path outside the case's temp directory, so a broken guard cannot reach
  the machine running the suite. Three mutation cases -- agree without the
  id check, agree removing `--remote-dir` as it used to, netmesh without
  the mark checks -- each make the suite fail.

## [0.9.0] - 2026-11-10

### Added

- **`plumb`, the fourteenth instrument: does what this box reads match
  what is on its disk?** Every file is read twice -- through the page cache,
  the way every program reads it, and with `O_DIRECT`, past the cache, from
  the disk -- and any difference is diagnosed: which copy is wrong, and what
  most likely did it. 2026's page-cache privilege escalations -- Copy Fail
  (CVE-2026-31431), Dirty Frag (CVE-2026-43284, CVE-2026-43500), Fragnesia
  (CVE-2026-46300), DirtyClone (CVE-2026-43503) and pedit COW
  (CVE-2026-46331) -- rewrite the cached copy of a file the attacker may only
  read and leave the disk untouched, so an offline scan of the disk never
  sees them, and nothing that waits for a write is ever woken. The large-folio writeback
  bugs reported this year do the opposite: the disk holds zeros under a
  cache that reads correctly until the next reboot.

  **Which copy is wrong** is decided by the strongest evidence there is: the
  digest dpkg or rpm recorded when it installed the file, zeros on one side
  where the other holds data, and whether the file was written since boot --
  if not, its cache was filled from this very disk, so a cache that
  disagrees changed in memory. Nothing else is guessed; a difference none of
  those can place is reported as one. **The likely cause** comes from the
  shape of the difference and what the box knows: one flipped bit is memory
  (with the EDAC counts, or the fact that there is no EDAC to report it),
  whole pages are a page-cache bug, a few bytes at an ELF program's entry
  point on a setuid file are a page-cache write -- with the entry-point
  modules of the 2026 bugs this kernel has loaded or built in, and Dirty
  Pipe if the version is in its range -- and zeros on disk under a write
  made since boot are a lost write, with the ext4 and btrfs writeback bugs
  named when the filesystem and kernel version are in their reported ranges.
  The kernel log, the taint flags and md mismatch counts are read as
  evidence too.

  Twelve rules, cause first: a disk that gives two answers, a disk that will
  not read, a disk copy that is wrong (the cache holds the only good copy,
  so the fix says to rescue it before any reboot or cache drop), a privileged
  file altered in memory, a file corrupted in memory, a difference nothing
  can place, nothing compared, memory errors, kernel taint, corruption in
  the kernel log, files that kept changing, and files not checked. It never
  evicts anything itself: it says how (`dd iflag=nocache count=0`), when that
  cannot work (a page another process has mapped), and when not to (while
  another file's only good copy is in memory).

  `O_DIRECT` is a request, not a guarantee, so everything known to serve it
  from the cache anyway -- tmpfs, network filesystems, FUSE, ZFS, ext4
  `data=journal`, DAX, compressed or inline extents, fscrypt and fs-verity
  files -- is refused by name and counted as not checked, rather than
  reported as an agreement that means nothing. The ioctl numbers for that
  are worked out per architecture, so the checks hold on powerpc, where the
  ext4 writeback bug was first seen. No root is needed for most of it;
  without root, what could not be read is counted and named.

  With no arguments it checks what an attack would aim at: setuid and
  setgid programs, the auth files and PAM, the loader and libc, and boot
  images written since boot. `--disk-view` reads the disk side from a copy
  instead, which is how the suite tests the comparison without a broken
  disk.

- **`reckon`, the thirteenth instrument: what should this run have
  reached, and where did it fall short?** The load tools' own readings are
  relative -- `mx_achieved` to the target asked for, `mx_rel_median` and
  `iperf_rel_median` to the fleet's median -- and a fleet running at half
  its NICs sits at 100% of both. `reckon` is the absolute reading: the
  datacenter layout `manifest` already reads, with the hardware written on
  it as ordinary attributes (`nic_gbps=`, optionally `nic_mpps=` and
  `mtu=`, on the servers; `uplinks=` and `uplink_gbps=` on the racks), says
  what each flow could have had, and a run is graded against that.

  It reads matrix_orchestrator's `reports/`, iperf-orchestrator's
  export-overlay or run directory, and netmesh reports from an idle run as
  the latency floor. **Each flow's expected rate is its max-min fair
  share** of the links it crosses -- sender's NIC out, receiver's NIC in,
  and the rack uplinks when it leaves its rack, with an mx flow's replies
  crossing the same links back -- or its target, if that is lower. The
  wire arithmetic is the tools' own: mx's 66 B of framing per packet, TCP
  goodput as (MTU - 52) / (MTU + 38) of the wire. Layered mx runs share
  only within a layer; iperf's parallel, sequential-host and
  sequential-pair modes each share what actually ran at once, and a
  rolling run, whose overlaps are not recorded, is refused rather than
  guessed at.

  The gap is diagnosed cause first: a link that negotiated below the
  layout (`--speeds`, from a `dredge --tsv` table), a host that never
  reported, a test agent out of CPU (matrix_orchestrator's own lines), one
  host against its rack-mates, one rack against the other racks -- its
  uplinks if its cross-rack flows are worse than its inside ones, its
  switch if both are -- the whole fleet, a single path, loss with capacity
  to spare, and queues on paths the hardware has room for. A flow that
  **beats** the declared hardware is never clipped to 100%: it means the
  layout is wrong, and says so first.

  Nothing is guessed. A host with no speed gets no expectation, not a
  default one; a value that is not a number (`nic_gbps=25g`,
  `uplinks=eight`) is named and treated as undeclared; netmesh rows taken
  while the run was on the wire are left out of the idle floor and
  counted; and every modelling assumption -- the spine taken as
  non-blocking, ACKs not counted -- is printed under ASSUMED and written
  into the overlay's header.

  `--overlay` writes the datacenter viewer's own results format, the one
  `mx export` and `export-overlay` write, so `reckon_efficiency` (a
  diverging ramp pinned at 0-200%, as `mx_achieved` is), `reckon_limit`,
  `reckon_verdict` and a per-flow `reckon_peer_efficiency` paint straight
  onto the floor plan. `--csv` shares why-slow's findings header,
  `--flows` is one row per flow, and `--json` carries the hardware as the
  model used it and where each figure came from. Two reckonings of one run
  are byte-identical.

  The test suite works the expectations out by hand -- three racks of two
  10 G hosts on one 10 G uplink each, 97,656.25 requests/s across racks and
  390,625 inside them -- and holds the tool to them.

- **`reckon --baseline`: what changed since an earlier run.** Raw rates do
  not compare across runs with different targets, packet sizes or
  windows; efficiency does, because each run is graded against its own
  expectation. So an earlier reckoning's `--json` or `--overlay` -- the
  file already kept -- is the history, and `reckon` keeps none of its own.
  Three rules read it, in the shortfalls' own order so that one fault that
  moved a whole rack is one finding: `HOST_REGRESSED` (a host fell
  `--drop` points, default 5, while its rack held -- the case nothing else
  can see, a host at 91% that was at 99%), `GROUP_REGRESSED` (half a rack
  fell; its cross-boundary flows falling more than its inside ones puts it
  on the uplinks) and `FLEET_REGRESSED` (the median host fell, with the two
  runs' descriptions when they differ). A host already short is not
  reported twice: its `HOST_SHORT`, `GROUP_SHORT` or `FLEET_SHORT` finding
  carries "it was 98% in run tue" instead.

  Only what both runs compared is compared: a host either run could not
  model has no change rather than a fall to nothing, hosts missing from
  this run and hosts modelled at another NIC speed than then are listed,
  values that are not numbers are counted and left out, and a baseline of
  the other workload (iperf against mx) is refused. `--run` is now written
  into `--json` so the next run can say "since run tue". New outputs:
  `reckon_change` and `reckon_peer_change` overlays (points, a diverging
  ramp from -50 to +50), a `was` column in the hosts table, a BASELINE
  line, and `baseline_efficiency_pct` / `change_pts` in `--json` and
  `--flows`.

- **`reckon --ramp`: a model of the network, fitted to its own runs.** One
  run says what the fabric did at one rate; a ramp -- the same matrix at a
  rising rate, collected with `mx reload` so the reports stay one history,
  or one reports directory per step -- says what it does at any rate.
  `reckon` finds the steps in the history (a change in the targets a host
  sends at, or a gap of more than three intervals; each host's k-th change
  is the fleet's k-th step, and each host's start-up interval is left out) and
  fits, for every host and for the fleet: **delivered = min(asked,
  ceiling)**, with the ceiling only called one when a step asked for more
  and fell short of `--keep-up` (98%), and **p99 = r0 + b * u / (1 - u)**
  over the steps that kept up, with the **knee** where the p99 reaches
  `--bloat` times its low-load value. The fleet is the median host per flow,
  held against `reckon`'s own hardware expectation with every flow unpaced.

  The model is checked rather than believed: **each step is left out and
  predicted from the others**, delivered within 15% and p99 within 30%,
  judged apart, and a ramp with fewer than three steps, no ceiling, or a
  ceiling only one step fell short to is *unchecked*, never validated by
  default. The single run's declaration checks run over the whole ramp, and
  nine rules of its own read it, in the same
  cause-first order as a single run: `RAMP_ERRATIC` (a step kept up above
  one that fell short), `RAMP_CPU` (the ceiling is the test host's CPU, on
  mx's own lines), `COLLAPSE` (past the ceiling it delivers less, not the
  same), `FIT_CHECK`, `HOST_CEILING`, `GROUP_CEILING`, `FLEET_CEILING`,
  `RAMP_NOT_SATURATED` (a lower bound, said as one) and `QUEUES_EARLY` (the
  knee below half the ceiling). `--predict PPS` says what one flow gets at a
  rate nobody ran, and will not extrapolate past the ramp. New outputs: the
  STEPS, MODEL, HOSTS and PREDICTED report sections, a `ramp` mode in
  `--json`, and `reckon_ceiling`, `reckon_ceiling_efficiency` and
  `reckon_knee` overlays. New flags: `--ramp`, `--keep-up`
  (`RECKON_KEEP_UP`) and `--predict` (`RECKON_PREDICT`).

  Tested against a real loopback ramp of mx agents as well as synthetic
  ones, where it named the test hosts' CPU as the ceiling, an overload
  collapse past it, and queues building at 40% of it -- and in the suite,
  against curves worked out by hand (r0 40 us, b 10 us, knee 64.62 kpps),
  with each of ten deliberate breakages of the fit caught by a test.

- **The `.dc` layout parser is now held identical in two files.**
  `manifest`'s parser is copied verbatim into `reckon`, and the drift check
  compares all eight functions, so the two can never read one layout two
  ways.

- **`rig`, the twelfth instrument: run a command with its settings kept
  in a file.** The flags a tool needs are written down once, one a line,
  by four rules -- `jobs=20` is `--jobs 20`, `verbose` is `--verbose`,
  `host=` asks for it, `mode=fast|safe` asks which -- and `rig app.conf
  -- mytool` runs mytool with them, becoming it: its output, its signals,
  its exit status.

  Anything left blank is asked on **one screen**, drawn with curses on the
  terminal itself rather than on stdout, with the command line the
  answers make written underneath as they are typed. Enter runs it, Esc
  runs nothing (exit 130). With no terminal to ask on -- cron, CI -- it
  refuses rather than waits, and names the `--set NAME=VALUE` that would
  answer each question.

  `{name}` in the command puts a setting there instead of adding a flag
  (`ssh {user}@{host} uptime`), and `{...}` says where the flags go when
  the end is wrong. A `{name}` the file cannot fill is refused before
  anything is asked, with the `{{...}}` spelling that means real braces.

  `rig grep.conf --init -- grep` writes the file to start from, out of the
  tool's own `--help`, then `-h`, then its man page: every flag it
  describes, each commented out under its line of help, with choices and
  defaults filled in where the help gives them. It never writes over a
  file, and asks the tool rather than a run of it.

- **`dredge --relay` runs the collection from a jump box.** The fleet is
  behind a bastion: this box can reach B, and only B can reach C-Z.

  ```text
  A  --ssh-->  B  --ssh--> C, D, E ... Z
     <--tar--     <--------
  ```

  The tunnelling answer is `ssh -J`, and it works today through `--ssh`.
  This is the other answer, and the one that **depends on no
  configuration**: `--relay B` sends *this file* to B, runs the whole
  collection from there, and brings it back. B needs a Python and a
  shell and nothing else -- no dredge installed, no agent, no package,
  no cron entry, no line of config -- because the copy that runs there
  is the copy that was running here, sent over the same connection that
  carries the answer back.

  One transfer crosses the A-B link instead of forty, which is the
  reason to prefer this over a tunnel when that link is the slow one.
  The fan-out, and the connections it opens, happen on B.

  The copy and the server list travel on **stdin**, as a tar. This file
  is three thousand lines and base64 of it in an argv is past `ARG_MAX`
  before ssh ever sees it -- the local exec fails with "Argument list
  too long" and the fleet is never contacted. The list goes over already
  expanded, so B collects from exactly the fleet that was asked for here
  rather than re-expanding `web[01-40]` against its own idea of the
  syntax. What comes back lands under the names dredge would have built
  without a jump box in the way, so `grep -l oom *` reads the same
  either way.

  **Nothing is left behind.** The spool is a named path rather than a
  `mktemp -d`, specifically so that it can be removed even when the run
  that made it was killed -- `--timeout` ends the session with SIGKILL
  and a killed shell runs no `trap`, so there is a sweep from this side
  as well as the trap on that one. `--keep-relay` leaves it, for when
  the question is what went wrong over there.

  The far side's report is the report: the run that actually happened is
  the one over there, so it is shown verbatim and indented rather than
  rewritten here, and its exit status is this run's exit status.

  The cost is worth saying plainly: the collection exists on B, in the
  clear, for as long as the run lasts. On a bastion somebody else owns
  that is a disclosure, and `--ssh 'ssh -J bastion'` is the shape that
  does not make it.

  `--follow` is refused through a relay -- its marks would live in the
  spool, which is removed when the run ends, so every pass would be a
  first sight and would carry the whole collection again. `--daemon`
  with `--cmd` and `--tsv` repeats the command rather than resuming a
  file, and that works: the timer stays on this side, one round trip per
  pass. `DREDGE_RELAY`, `DREDGE_RELAY_DIR` and `DREDGE_RELAY_PYTHON` set
  the three.

- **`dredge --tsv` makes a table out of what the fleet said.** `--csv`
  answers "did the collection work" -- a row per file, how big it was,
  how it went. This answers the other question, the one you pointed the
  tool at the fleet to ask:

  ```text
  date                   host    load1   procs
  2026-09-18T09:14:02    web01   0.41    212
  2026-09-18T09:14:02    web02   1.93    318
  ```

  One row per host per pass -- the time the pass ran, the host it came
  from, then a column per variable its command printed -- appended to one
  file across runs. That is the shape a week of passes has to have for a
  spreadsheet, a plot or an `awk` one-liner to read it as a time series
  rather than as forty files.

  The date is the clock *here*, `%Y-%m-%dT%H:%M:%S`, local, no offset and
  no fraction, sortable as text. Every row in a pass carries the same
  stamp however far apart the hosts' own clocks are. `skew` is the
  instrument for the question of whose clock is wrong, and this column
  deliberately does not pretend to answer it.

  `--parse` says what shape the variables arrive in, because different
  probes already speak different ones: `kv` (`name=value` per line),
  `json` (one level deep -- nesting has no column to go in and is refused
  by name), `row` (the command prints its own header line, then a values
  line), and `values` (bare, in a fixed order). `kv` is the default
  because it is the one shape that describes itself: the columns come
  from the data rather than from a flag that has to be kept in step with
  it. `values` is refused without `--columns`, since nothing in
  `3 41 0.7` says which is which, and a host that prints a different
  *number* of them is refused rather than filled in -- a short row there
  is not a missing value, it is every column after the gap holding the
  wrong one.

  **The header does not move.** It is written when the file is created
  and every row after it is counted from it; rebuilding it each pass
  would renumber every column the first time a host answered differently,
  and the week of rows behind it would quietly start meaning something
  else. A name that appears later therefore has nowhere to go, and says
  so as a `NEWVAR` finding rather than being dropped. `--columns` pins
  the header up front, which is how you leave room for a variable nothing
  is printing yet.

  A variable a host does not have is an empty cell. A host whose answer
  will not parse gets no row and an `UNPARSED` finding naming it and what
  was wrong with what it printed -- a host quietly missing from a table
  reads as a machine that was fine -- and its answer is still collected
  whole either way. A host that printed nothing gets no row for the same
  reason: an empty line under a timestamp claims the fleet reported zero,
  which is a different and much worse claim than saying nothing. Values
  are escaped rather than truncated, because a tab ends a column and a
  newline ends a row.

  `UNPARSED` and `NEWVAR` are findings, so `--quiet` still prints them:
  a quiet run whose table silently lost a host or a column is the one
  nobody is watching for it. When *no* host's answer reads, the fault is
  the command's shape rather than any one host's -- `uptime`, which
  prints prose, is the usual one -- and the finding says so and names
  the shapes there are.

  The table is always appended to, whatever `--append`, `--prepend` or
  `--replace` says: those three decide where a collected file's bytes
  land, and a `--replace` that emptied the table every pass would leave
  a time series one row deep. A fresh table is a new path, or the old
  one removed first.

  `--daemon` normally implies `--follow` so a timer cannot re-fetch every
  file in full every five minutes. With `--tsv` it does not: a table
  wants the whole answer each pass, and re-running a command is not a
  re-transfer. `--follow` and `--tsv` together are refused outright --
  a pass where nothing changed would write no row, and a gap in the
  series reads exactly like a host that was down.

  `DREDGE_TSV`, `DREDGE_PARSE` and `DREDGE_COLUMNS` set the three.

### Added

- **`dredge --follow` is a remote tail.** Each pass brings back only what
  was added since the last one: the offset a file was left at travels to
  the far side, which decides -- per file, with `stat` -- between *new*,
  *longer*, *rotated* and *untouched*, and sends the difference. A second
  pass over a log that has grown by forty lines carries forty lines, not
  the file and not a `--tail 200` window that repeats whatever the last
  pass already had.

  It means the same thing for a file, a directory and a command. A
  directory brings back what grew and what appeared; a command has no
  offset to seek to, so the far side runs it again and compares a `cksum`
  of the bytes we already have against the same prefix of this answer --
  identical output sends nothing, output that grew sends the part that
  was added, and output that changed from the first byte comes back
  whole. `cksum` rather than a digest because it is POSIX and on every
  box this will ever land on; a host without it sends the whole answer
  every pass, which is the safe way to be wrong.

  **A rotated file is not a truncated one and neither is a file that
  grew.** A new inode, or a size that went *backwards*, is reported as
  `ROTATED` and comes back whole from byte zero -- resuming at the old
  offset would hand you the middle of a different file. Both halves are
  needed: `logrotate` moving the file aside changes the inode, and its
  `copytruncate` mode keeps the inode and puts the size back to zero. A
  file replaced *in place* and left longer than it was is the one case
  this cannot see, which is the blind spot `tail -f` has and is
  documented rather than glossed.

  Where the new bytes land is still `--append`, `--prepend` or the new
  `--replace`, and under `--follow` the default is `--append`: the local
  file is the log, growing here as it grows there.

- **`dredge --daemon` keeps doing it.** A pass, a wait, another pass,
  until SIGINT or SIGTERM -- answered by finishing the pass in hand, so a
  run is never stopped halfway through a file. `--every` takes `30s`,
  `5m`, `2h` or a plain number of seconds and defaults to five minutes;
  it is the gap *between* passes rather than a period, so a pass that
  outlasts it is reported and the next starts immediately instead of
  stacking up behind it. `--passes N` stops after N.

  `--daemon` implies `--follow`, because a timer that re-fetched every
  file in full every five minutes would be a denial of service against
  the fleet it is watching. It does not fork, detach or write a pidfile:
  `&`, `tmux` or a unit file is how it becomes a service, which is the
  arrangement where the thing supervising it already supervises
  everything else.

- **`dredge --suffix EXT` puts an extension on every file a run
  creates.** `dredge --cmd 'ss -s' --suffix .txt` lands `ss~web01.txt`
  rather than `ss~web01`, which is the case that needed it: a `--cmd`
  artifact has no path, so it has no extension at all, and an editor
  opening it is left guessing. A bare word gains a dot -- `log` and
  `.log` both mean `.log` -- and one that already starts with `.`, `_`,
  `-`, `+` or `~` is appended as typed (`--suffix=-raw`, joined, since a
  separate `-raw` is an option to argparse first). It is cleaned exactly
  as `--tag` is, so it cannot carry a `/` into the name, and a suffix
  with no letter or digit in it is refused rather than put on the end of
  every name in the run. `DREDGE_SUFFIX` sets it too.

- **`dredge --state FILE`, and `DREDGE_EVERY` / `DREDGE_STATE`.** The
  offsets a follow resumes from are kept in one JSON file in the
  collection directory -- `out/dredge-state.json` by default. It is the
  first thing this package writes without being told to write a file, and
  it is why `--follow` refuses to run without `-d DIR`: without one every
  run gets a stamped directory of its own and there would be nothing to
  resume from. A state file that cannot be read is refused rather than
  started over, because starting over means every host sending every file
  again -- the event `--follow` exists to avoid. Several collections can
  share one directory and one state file; each stream is kept apart by
  its tag and by what it collects.

### Changed

- **Every change moves the version.** A pull request into `main` now
  carries its own bump, in all seventeen places the version is written,
  and its own numbered, dated section here -- never an `[Unreleased]`
  heading left for a release. `tests/check_version.sh` fails when the
  seventeen disagree or this file does not open with that version, and
  CI's new `version` job fails a pull request whose version is not
  greater than its base branch's. This section numbers the 22 merges
  since 0.8.0 that had none. Publishing is unchanged and still a
  person's step (shared_tools BN-002).

- **CI's test matrix runs on `ubuntu-24.04`.** `ubuntu-latest` became
  26.04 in November 2026, and setup-python has no Python 3.9 for it, so the
  matrix's 3.9 entry would fail before running a test.

- **`--help` is a reference card, not the manual.** Every tool's help
  had grown into its whole manual -- `dredge --help` was 506 lines. Help now
  prints the summary, the usage examples, the options and the exit codes,
  then links the tool's page in the docs. The prose moved to
  `docs/tools/`, which already carried most of it; what was only in the
  help was merged in there. The suite checks that each help stays under
  100 lines and ends with that link.

- **`dredge --csv` gained two columns at the end**, `pass` and
  `unchanged`: which pass of a `--daemon` run the row is from, and how
  many artifacts that host had that were checked and did not have to be
  carried. Under `--daemon` the CSV is appended to rather than replaced,
  with the header written once. Existing columns are untouched and in the
  same order.

- **`dredge --csv`'s `bytes` is what came over the wire**, not the size
  of the local file after it landed. The two were the same until
  `--append` existed and have differed since; under `--follow`, where the
  whole point is how little travelled, reporting the accumulated local
  file would have been actively misleading.

- **A `--follow` pass that brought nothing back exits 0.** Nothing new is
  the answer a tail spends most of its time giving, and a script polling
  one would otherwise read a quiet fleet as a broken run. Everywhere
  else, an empty collection still exits 1.

- **Under `--follow`, `--max-bytes` bounds a pass rather than ending
  one.** When more than the ceiling was added since the last pass, the
  newest `--max-bytes` come back and the follow resumes from the end of
  the file, reporting what it could not carry as a `GAP` with its size.
  It previously refused the file outright, which is the
  one way a followed artifact could stop being followed: the mark stayed
  where it was, so the next pass had *more* to carry and was refused for
  the same reason, for ever.

  **A rotation is how you fall into that**, which is what this came from:
  after a rotation the whole new file is the new part, so a log that had
  been following incrementally under the ceiling blows through it in one
  pass. Losing the rest of the log to protect the part of it that did not
  fit is the wrong trade in every case, so the hole is reported and the
  follow goes on.

  Rotation itself was never a stop and still is not -- the new file is
  followed exactly as the old one was -- but the report now says so
  (`this is a seam, not a stop`), because the warning read as an
  abandonment to more than one person.

  **A gap does not change the exit status.** A log busy enough to outrun
  its ceiling does it on most passes, and a daemon whose every pass
  reported failure for working exactly as designed is a daemon whose
  exit status stops being read. That leaves the report as the only place
  the finding appears, which is the one thing this package's conventions
  do not allow -- so `--csv` gained a `gap_bytes` column at the end of
  the header, and that is what a script watches for a hole in a followed
  log.

- **`dredge` is in the generated CLI reference.** `docs/conf.py` carries
  an explicit tool list and `dredge` was never added to it, so the one
  page that cannot drift from the parsers did not mention the tool at
  all. The environment-variable table gained its row, and `agree`'s row
  lost `AGREE_HOSTS`, which 0.8.0 removed.


- **Licensing and attribution are now identical across every repository in
  the suite.** The notice said the same thing eleven slightly different ways —
  different badge text, different `--version` wording, five styles of file
  header, and in places a different holder or even a different licence. All of
  it is now one form:
  - **Holder:** `Martin J. Gallagher` everywhere (several places said
    "Martin Gallagher", dropping the middle initial).
  - **Licence:** `GPL-3.0-or-later` everywhere, with `LICENSE` and
    `LICENSES/GPL-3.0-or-later.txt` the same verbatim FSF text in every repo.
  - **File headers:** the two-line SPDX pair
    (`SPDX-License-Identifier` then `SPDX-FileCopyrightText`), replacing the
    `Copyright (C) …` variants and the long inline GPL notices.
  - **`--version`:** the same five-line GNU-style block under every tool's own
    name and version.
  - **README:** the same licence badge and the same `## License` section.
  - **REUSE:** a `REUSE.toml` of the same shape in every repo; `reuse lint`
    passes in all of them.

### Fixed

- **`netmesh stop` on one mesh killed another mesh's agents on the same
  host.** Two meshes can run on one host at once, out of different
  `--remote-dir`s and on different ports -- two tests side by side. Stop
  sent its TERM by the pid file, then waited on any `netmesh.py agent` on
  the box for ten seconds and `pkill -KILL`ed every one of them, the other
  mesh's included. It now waits on its own agent's pid and, if that will
  not go, kills only it and what it started (`pkill -KILL -P`); the match
  on the name is left for a lost pid file. `stop`, `clean` and `run` go
  through it.
  `tests/test_netmesh.sh` runs two meshes on the same hosts, stops one,
  and checks the other is still probing.

- **`netmesh --bind` takes a NIC, as `mx` and `iperf-orchestrator` do.**
  It was one local address handed to `bind()` as it was, so `--bind data`
  -- an interface name, which the other two tools read by matching it
  against each host's `ip -o -4 addr show` -- died with `cannot bind
  data:5310 -- [Errno -2] Name or service not known`, and no one address
  could suit a fleet anyway. Now an interface name or part of an address
  is matched on each host the same way, and a whole IPv4 address is still
  taken as it is. `start` (and so `run`) looks the pattern up on every
  host first, stops before anything starts if a host has no match, and
  deploys a mesh naming each peer's matching address -- binding alone
  picks a source address, not the route to a peer's other one -- while
  the mesh on disk keeps the addresses ssh reaches the hosts at. An agent
  started by hand whose `--bind` is not the address the mesh gives peers
  for it is refused: every probe would arrive where nothing listens.
- **`netmesh` read agents starting and stopping apart as loss.** `start`
  and `stop` reach the hosts over ssh, `--jobs` at a time, and `run --for`
  agents each stop `--for` seconds after their own start, so a fleet comes
  up and goes down over seconds. A probe to a peer not yet up, or already
  gone, was counted sent and never answered, and the peer -- not running
  -- wrote no row to say it never arrived: one agent of three starting one
  report interval late and stopping one early read as 5.88% loss over a
  clean minute, 16.67% on each pair into it, and the diagnosis sent you to
  its NIC; two real agents on loopback started 3 s apart read 23.86%.
  `summarize` (and so `check` and `run`) now counts only the rows written
  while every agent of the fleet's start and stop was running, read off the
  reports, and says what it left out under its header and in `--json`'s
  new `window`. A host 15 s or more (three report intervals, if longer)
  apart from the rest came late or died, and the loss to it stays in.
  Three things rode on the same edges:

  - *The forward/return split compared different seconds.* Each agent
    writes on its own clock, so the receiver's rows and the sender's are
    up to an interval apart; summed across a window they read as loss one
    way or the other. Rows are now matched one for one, and only matched
    intervals -- and those in which the receiver was not running at all --
    enter the split.
  - *Start-up loss counted as idle loss.* With `--baseline` the fleet
    starts inside the idle window, so a 2% loss that only appeared under
    load sat under 16.67% of start-up "idle loss" and was never reported.
  - *The loaded window was not only the load.* The interval spanning the
    split began idle, and the agents go on probing after the load command
    exits until the reports are collected; both were counted as loaded and
    watered a 20x rise in p99 down to 7x. Each agent's interval spanning
    the split is now counted on neither side, and `run` records when the
    load ended -- the new `summarize --load-end TS` -- so rows from then
    on are not loaded either.

- **`reckon --ramp` held its model to less than it said.** Four gaps,
  each reproduced before it was fixed:

  - *A ceiling one step set was "validated".* The leave-one-out check
    never left out the unpaced step, so a ramp of paced steps that all
    kept up, ending in one unpaced step, was validated without its
    ceiling ever being predicted -- and a `--predict` from it said the
    delivered rate had passed its check, even when that one step read
    twice what the rest allowed. Every step is left out now, the unpaced
    one predicted at the ceiling, and a ceiling only one step fell short
    to is *unchecked*, with a `FIT_CHECK` note saying which step and what
    paced step would confirm it.
  - *The declaration was not checked.* A 1 Gb/s link under `--speeds`, a
    host the layout does not name, a host silent for a step, and a
    ceiling at 205% of the declared hardware all passed as "nothing
    wrong". `LINK_SPEED`, `NO_REPORT`, `UNMODELLED`, `NOT_IN_LAYOUT` and
    `ABOVE_HARDWARE` now run once over the whole ramp.
  - *Steps on different matrices were fitted as one curve.* `mx gen
    --peers` draws new pairs every time unless given `--seed`, and only
    the packet size was compared. A host that sends to other peers in one
    step than in another is refused now, naming `--seed`; a host silent
    for a step is not a new matrix. The hardware the ramp is held to
    comes from every step's flows rather than from whichever step looked
    widest.
  - *A slow reload made phantom steps.* Changes were grouped within a
    fixed three intervals, so a fleet restarted in waves over 20 s or
    more became an extra mixed-rate step between each real one, and each
    extra point gave the leave-one-out check a near-twin. Each host's
    k-th change is now the fleet's k-th step, whatever the spread; the
    time window remains only for hosts that did not all change alike.

  Twelve deliberate breakages of the four fixes are each caught by a
  test, as are the ten of the original fit.

- **`dredge --relay-dir` could delete a directory it did not create.**
  The relay spool is scratch dredge clears before use and removes after,
  so a run killed mid-flight leaves no half-collection on the bastion.
  Nothing checked that the path was dredge's: a `--relay-dir` (or
  `DREDGE_RELAY_DIR`) pointed at an existing tree was `rm -rf`'d on the
  jump box before the run even started, and swept again at the end. Point
  it at a working directory by mistake and the directory was gone.

  A spool dredge makes now carries a marker file, and dredge removes only
  a directory that has one. A `--relay-dir` that already exists without
  the marker is taken to be the caller's own directory: the run is
  refused on the jump box and nothing in it is deleted, the end-of-run
  sweep is guarded by the same marker so a refused run is never tidied
  away by deleting the tree it spared, and a `--relay-dir` that resolves
  to a root or a home is refused on this side before any host is
  contacted. A genuine leftover spool -- marker inside -- is still
  cleared and reused as before.

- **A login banner on a host -- or on a jump box -- wrecked the
  collection.** A banner from `/etc/bashrc`, a MOTD, a "last login"
  line, the compliance notice a bastion prints at every login: all of it
  lands on the command's own stdout, in front of the answer. The framed
  transports (`--cmd`, `--head`, `--tail`, `--follow`) step over a line
  they do not recognise and never minded. The tar transport had no frame
  to hide behind -- the first byte of the stream is the first byte of a
  header -- so one line of welcome made the whole tar unreadable.

  It failed twice over, and neither failure named the banner:

  - A plain collection reported the host as having **nothing to send**.
    An unreadable tar and an empty one were the same thing to this side,
    so every host on a fleet with a banner came back `EMPTY` -- silently
    wrong, about files plainly there.
  - `--relay` reported `the jump box itself did not answer`. This side
    gave up on the stream and closed the pipe, the far side died of the
    SIGPIPE that caused, and ssh's `exit 141` was reported as the fault
    -- pointing at the network for something wrong in the login, and
    losing the whole fleet's collection rather than one host's.

  The far side now announces its tar with a line of its own, and
  everything before that line is the login talking and is dropped. The
  search for it is bounded both by a byte budget and by `--timeout`, so
  a far side that sends a little and then stalls is still the watchdog's
  to end and not a run that hangs on one host.

  A host that never sends the mark is named for what it *did* say, which
  is usually the entire diagnosis -- `the host answered, but not with a
  collection: *** This bastion requires an interactive session. ***` --
  and through a relay that sentence is reported in place of ssh's
  account of a pipe this side closed. A host that sent nothing at all is
  untouched: there is no stream to quote, and its exit status, or the
  timeout, remains the better witness.

- **`dredge --cmd` wrote a zero-byte file for a command that said
  nothing.** `dredge --cmd ls --servers hosts.txt` over a fleet whose
  login directories hold nothing visible landed one empty artifact per
  host and reported them as a successful collection, which looks exactly
  like a broken transport -- and is what sent somebody looking for one.
  The frame a command comes back in is emitted whether or not it printed
  anything, because it also carries the exit status, and landing it
  unconditionally turned silence into an artifact.

  Silence is not an artifact now: no file is written for a host whose
  command printed nothing on stdout or stderr, and the host is reported
  as empty -- `the command printed nothing there, on stdout or stderr, so
  there was no artifact to keep`. That message already existed and could
  never fire, because a `--cmd` run always produced a file. A run where
  no host said anything exits 1, which is what "nothing was collected"
  has always meant. The host keeps its `--csv` row and its exit status:
  a command that failed silently is still a finding.

  A zero-byte *file* is unaffected. It exists on the far side and a
  faithful copy of it is empty; only a command has nothing to land when
  it says nothing. `--follow` is unaffected too, and deliberately: there
  an empty pass is what `UNCHANGED` already means, the mark has to be
  kept either way for the next pass to resume from, and a stream that is
  empty the first time it is looked at is a stream, not a failed
  collection.

- **What the far side said on stderr was thrown away whenever the run
  succeeded.** It was only ever read to explain a non-zero ssh exit, so a
  host that came back with nothing came back with no reason either --
  `base64: command not found` from a remote profile, or a login shell
  dying quietly, left an empty collection and no clue. It is now shown
  for the hosts that sent nothing, which is the only run with no other
  explanation in it. Hosts that did send something stay quiet, so a
  fleet-wide `stdin: is not a tty` is not printed forty times.


- **The numeric-option audit was not auditing `dredge`.** Its entry in
  `tests/check_numeric_args.py` invoked the tool with `-H h1`, a flag
  `dredge` has never had under that spelling, so argparse rejected every
  invocation with exit 2 -- which is exactly the status the check looks
  for. All five of its refusals passed without the tool ever reaching
  them. With `-S` they are checked for real.


## [0.8.0] - 2026-09-16

### Changed

- **The fleet-listing flag is `--servers` everywhere it appears.** It was
  `--hosts` on `dredge` and `agree`, and `--servers` on `netmesh gen`, so
  the one question every tool asks -- which machines? -- was asked by two
  different names depending on which instrument you had picked up.
  `--servers` wins because the file it points at is a server list, and
  because `netmesh` was already calling it that.

  **`--hosts` is gone, not deprecated** -- and so is `AGREE_HOSTS`. This
  is a breaking change: `dredge --hosts f` and `agree --hosts f` now exit
  2 with `unrecognized arguments: --hosts`, and `AGREE_HOSTS` is not read
  at all. It briefly shipped as an alias that warned; one name for one
  thing is worth more than a spelling that half-exists, and an alias
  nobody removes is a rename that never finished. Change the flag and the
  variable; there is nothing subtle to migrate.

- **The inline flag is `-S`/`--server` everywhere too.** Naming a machine
  on the command line took three spellings depending on the instrument:
  `agree -H`, `dredge -H`/`--host`, and `skew`/`resolve --server`. It is
  `-S`/`--server` in all four now -- the singular of `--servers`, which
  is what it always meant. **Breaking:** `-H` and `--host` are gone from
  `agree` and `dredge`, with no alias, for the same reason `--hosts` is.
  `skew` and `resolve` only gained the `-S` short form; their `--server`
  is unchanged.

  Two things deliberately keep their names. `resolve --hosts-file` is
  `/etc/hosts` -- the system's own file, not a fleet -- and renaming it
  would have been the opposite of clearer. `netmesh agent --host` is the
  agent saying which machine it *is*, not which to contact; calling that
  `--server` would describe the wrong thing. `find -H` inside `dredge`
  is `find`'s own option and is not ours to rename.

  There is no 0.7.0. It was cut here, never tagged and never published,
  and folding it into 0.8.0 beat shipping a version whose changelog
  described an alias that had already been removed.

  This is the first test `dredge`'s list flag has ever had: every case in
  its suite named hosts with `-H`. Writing the test that the old spelling
  is refused turned up two things worth keeping: `collect_hosts` falls
  back to `hosts.txt` or `servers.txt` in the working directory, which
  can make a test of "was the flag read?" pass on the fallback instead;
  and the suite's environment hygiene still unset `AGREE_HOSTS` rather
  than `AGREE_SERVERS`, so the variable the tools actually read could
  leak in from the caller's shell.

### Added

- **`dredge --cmd` brings back what a command says, the same way it brings
  back a file.** Half of what you want off a fleet is in a file and half
  of it is only ever printed -- `ss -s`, `sysctl -a`, `rpm -q`,
  `systemctl --failed`. Both halves now land in one directory under one
  naming, so the `grep -l` or `logtriage` afterwards does not have to care
  which half it is reading.

  The command arrives exactly as typed. It travels base64'd and is decoded
  into a variable on the far side, so no shell parses it on the way --
  quotes, apostrophes, backslashes, embedded newlines, `$(...)` and
  backticks all survive, and the only shell that ever interprets it is the
  bash that runs it. Quoting would be the other way round: the command
  sits inside a script that ssh hands to whatever the remote *login*
  shell is, which then runs `bash -c` on it, so quoting means nesting two
  levels correctly and getting both right for a shell nobody here chose.
  Base64 makes that count zero.

  The same *information* comes back either way, which means three things
  a file gets for free had to be arranged for a command: stderr is merged
  into stdout in order, because the artifact is what you would have seen
  on the terminal; any byte survives, because the output travels through
  the same framed base64 a `--tail` slice does; and the exit status comes
  back in a frame of its own. A command that failed still has an answer
  worth keeping -- its error text *is* the artifact -- so a non-zero
  status is a `NONZERO` finding with the output collected, not a lost
  host.

  `--head`/`--tail` cut a command's output as they cut a file's. `--since`
  selects among files and is refused rather than ignored.

- **`dredge --tag NAME` labels a run's artifacts so several runs can share
  one directory.** The tag leads the name -- `audit~web01~var~log~app.log`
  -- because that is the order that makes a shared directory readable:
  `ls` groups by run, `rm audit~*` clears one of them, and a file says
  which collection it belongs to without anybody having to remember. A
  `--cmd` run has no path to name itself with, so the tag is the whole of
  its name, defaulting to the command's own first word (`--cmd 'ss -s'`
  lands as `ss~web01`). The tag is the one part of the name written
  freely, so anything outside `A-Za-z0-9._+-` folds to `-` and it cannot
  smuggle a directory into the name.

### Changed

- **`dredge --csv` gained a column and renamed one.** The header is now
  `host,source,local_path,bytes,outcome,exit_status`: `remote_path` became
  `source` because the column holds either a collected path or the command
  that was run, and `exit_status` is that command's status, empty for a
  file. Anything parsing the old header by position or by name needs
  updating.

- **`dredge` lands one directory of distinctly-named files, not a rebuilt
  tree.** Every collected file went to `collected/<host>/<the remote
  path>`, so forty machines produced forty identical paths under forty
  host directories -- which reads well and greps badly. The command you
  actually want next is `grep -l oom *`, or `logtriage
  dredge-*/web*syslog`, and both want one directory whose *names* tell
  the files apart:

  ```text
  dredge-20260910-172845/web01~var~log~syslog
  dredge-20260910-172845/web02~var~log~nginx~error.log
  ```

  `-d DIR` names the directory. Without it each run now gets one of its
  own, stamped with the time, rather than every run landing in
  `collected/` on top of the last: collecting the same path twice an hour
  apart is the normal way to use this, and the second run quietly
  replacing the first is not a result anybody wants to find later. Two
  runs inside one second get `-2`, `-3`.

  `--flat` is gone, since it selected what is now the only layout.

### Fixed

- **`netmesh paths` reported an unreachable host as a route with no hops
  in it.** The ssh exit status was captured and never read, so a trace
  that never ran came back as `0 hops` with the note `unparsed`, and the
  verb exited 0. "Unparsed" is a claim about output that arrived; nothing
  had. The note now names what happened, and a trace that could not run
  reaches the exit status.

- **`netmesh paths --compare` drew a conclusion from two routes nobody
  traced.** Two empty paths compare equal, and equality was reported as a
  finding: *"The two routes do not diverge, so the difference is not
  topological -- look at load or queueing on the shared path."* -- sending
  you to investigate load on a path that was never traced. It says what
  actually happened now. A route that is a shorter prefix of the other is
  also no longer called identical: they share every hop the shorter one
  has, and one of them carries on.

- **`netmesh paths --compare` silently used two of however many pairs it
  was given.** Its own help says "two pairs to compare hop by hop", and a
  third was traced and then dropped without a word. Refused now, naming
  what was passed.

- **`muster --stale-lock 0` broke a lock one second old.** The break test
  is `age > stale`, so a zero makes every lock breakable the instant it is
  taken -- `muster take --stale-lock 0` reported *"breaking a stale lock,
  0s old"* and took the pool out from under whoever was holding it. That
  is the one thing this tool exists to prevent: the lock is what stops two
  people being handed the same item. Refused now, along with a negative
  `--lock-timeout`; zero there stays legal, since "try once rather than
  block" is a real answer.

- **`netmesh gen` wrote a mesh netmesh's own validator refuses.**
  `CFG_NUMERIC` has bounded `port` since it was written, but only on the
  *read* path -- so `gen --port 0` exited 0, wrote the file, and every
  later command then rejected it with that same validator's message,
  "port=0 is out of range (want 1-65535)". The check is one function now,
  run when a mesh is read and when one is written.

- **`netmesh --interval 0` turned every agent in the fleet into a
  disk-filling loop.** The agent's report loop advances
  `next_report += self.interval` and falls back to `now + self.interval`,
  so a zero leaves no wait in it at all and it writes a report row per
  pass. Measured on loopback: a three-second run wrote **247,637 rows and
  11.7 MB**, against 12 rows for `--interval 1`. `start` deploys that
  agent to every host, and `collect` pulls the result back.

- **`netmesh gen --pps 0` (or negative) wrote a mesh netmesh will not
  read.** Every cell of the grid comes out empty, `gen` reports success
  while printing the nonsense back -- "2 ordered pairs, -5 probes/s
  each" -- and every later command then refuses the file it wrote, saying
  "every cell is empty, so there is nothing to measure": true, and not
  the cause. Both are checked now on the box where they were typed, which
  is the argument the `CFG_NUMERIC` comment already makes about the mesh
  config line; these are the two keys that comment's reasoning does not
  cover, since neither is clamped where it is used.

- **Five `netmesh` verbs printed a failure and exited 0 anyway.**
  `fleet.each()` counts the hosts that failed and logs "FAILED on N/M
  hosts", and `status`, `stop`, `clean`, `logs` and `doctor` each threw
  that number away and returned a hardcoded 0. `doctor` is the sharpest:
  it exists to answer "can this fleet be reached?", so
  `netmesh doctor && netmesh start` ran against a fleet doctor had just
  called broken. A `stop` that could not reach a host is worse than
  cosmetic -- the agent is still running there, and a stale agent goes on
  sending traffic into the next run's measurements. `run` and `check`
  discarded their sub-commands' statuses the same way, and `collect`
  returned a raw failure count that an exit status truncates to one byte:
  256 failed hosts came back as 0.

- **`resolve` read `options ndots:0` as `ndots:1`.** Zero is not an
  absent setting there -- it is the standard fix for the exact latency
  this tool is pointed at: try every name absolute first, never walk the
  search list. `f["res.ndots"] or 1` turned it back into 1, so every
  single-label name counted as unqualified, and `resolve` went out and
  *sent* the search-list queries to measure a cost that box does not
  pay. A machine that had already solved the problem was told it still
  had it, on the strength of queries its own resolver would never send.
  `None` -- resolv.conf unreadable -- is the only absent value, and is
  the only one that now falls back to 1.

- **`during` turned a fast benchmark's success into a failure.** When
  the wrapped command finishes inside one sampling interval there is
  nothing to report on, and the short-window path returned
  `child_status or 1` -- which reads a successful command's `0` as "no
  status at all". So `during -- make bench` exited 1 the moment the
  benchmark got fast enough to finish in under a second, and
  `during -- make bench && ./deploy` quietly stopped deploying with
  nothing in the message saying why. This is the tool's headline promise
  ("a drop-in prefix"), and the passthrough already worked for a command
  that *failed*: only success was being swallowed. The warning stays --
  it is the finding -- but the command's status is the command's,
  sampled or not. A bare `--seconds` window with no command to speak for
  still exits 1.

  The suite asserted the old behaviour, so the case that locked it in is
  corrected rather than added to, with a second case covering the other
  half: a command that fails inside a short window keeps its own status
  rather than being flattened to 1.

- **`agree` called it unanimous when the normalizations had removed
  every answer.** Hosts holding the same empty string group together, so
  a filter that matches nothing collapses a fleet that genuinely differs
  into one group -- digest `e3b0c44298fc`, which is the SHA-256 of the
  empty string -- under the words *"Every host gave the same answer.
  Nothing to chase here."* Three hosts that came back as three groups
  became "3 hosts, 1 group, 3 agree" with one `--grep`, and `--grep` for
  a line that turns out to be absent everywhere is not a typo: it is the
  ordinary case where its absence is the finding.

  This is the failure the tool exists to prevent, arrived at from the
  other side -- its own docstring says a tool that moves on quietly
  "lets you believe you checked them". A host whose output *was there*
  and was normalized away is now named, never counted as unanimous, and
  reflected in the exit status. A command that genuinely prints nothing
  everywhere is untouched: that is an answer, and hosts agreeing on it
  agree.

  The arguments that could only ever produce it are refused too.
  `--field` is 1-based, so `--field 0` was an off-by-one that returned an
  empty string for every line; a negative `--head`/`--tail` sliced from
  the wrong end, `--tail -1` dropping the *first* line rather than
  keeping the last N.

- **`agree`'s two fleet guards disabled themselves on a zero.** `--first`
  is the canary you run before the fleet and `--limit` is the refusal
  that stops a wide fan-out; both were written `if args.first` / `if
  args.limit`, so a zero read as "not given". `--first 0` -- an unset
  variable in a script, usually -- ran the *whole fleet* instead of one
  host, and `--limit 0` waved the fan-out through instead of refusing
  it. A negative was quieter still: `--first -1` slices to `hosts[:-1]`,
  which is every host but the last and looks exactly like it worked.
  Both now want at least 1 and say so, and the other numbers that cannot
  mean anything (`--jobs 0`, `--max-output 0`, `--timeout 0`) are
  refused with them.

- **`resolve --timeout 0` manufactured a DNS outage.** A zero timeout is
  not a fast query, it is no query -- so every resolver "failed to
  answer" and the tool announced, CRITICAL, that *no resolver on this
  box is answering. Every timeout you are chasing downstream starts
  here*, about a box whose DNS was fine. `skew`, which is the same shape
  of tool with the same two flags, has refused both since it was
  written; `resolve` now carries the same check in the same words.

- **`logtriage --split` accepted a fraction outside the log.** It is a
  fraction of the log, and outside 0..1 it put the baseline boundary
  outside the log's own time range -- printing a perfectly plausible
  "baseline: everything before 23:59:36" for a log that ends at
  13:59:48. The whole file then counted as baseline, so every `NEW` mark
  disappeared and the findings that matter quietly lost the score that
  comes with being new. It is refused now.

- **`agree --pull` failed silently.** The whole point of `--pull` is to
  bring the files back, and `pull_files`'s exit status was discarded: a
  glob that matched nothing, an scp that failed, a `--pull-dir` that
  could not be made -- all three looked exactly like success. The report
  said the fleet agreed and the results directory was empty. A host that
  brought nothing back is now named, with the reason, and counted in the
  exit status. It is deliberately not folded into the host's *outcome*:
  the command ran and its answer is real, so grouping it with the
  failures would move it into a group it does not belong in.

  Making the per-host directory could also take the run down with it. It
  happens in a worker thread, where the OSError travels up through the
  pool and replaces the entire report with a traceback -- over one
  host's directory.

- **The suite's fake NTP responder could be killed by the check waiting
  for it.** Readiness was tested by trying to bind the responder's port
  and treating failure as "it has it". A UDP port takes one owner, so a
  checker that wins that race holds the port for the instant before it
  closes -- and the responder binding in that window dies of EADDRINUSE,
  leaving the checker to wait out its whole loop for a port nobody will
  ever hold. Bound was also less than it looked: every use of this
  responder cares whether it *answers*. It now writes a ready file once
  it has the socket, and nothing contends for the port.

- **`dredge` reported a path it had collected as a host with nothing to
  send.** `find "$rel" -type f` does not follow a symlink, but the
  existence check in front of it does -- so `dredge /var/log/current`,
  where that name is a link, passed the check, matched nothing, and the
  host came back under EMPTY for a file that is plainly there. The named
  path is followed now (`find -H`, `tar -h`); a link *inside* a collected
  tree still is not, because a link is not evidence and recreating one
  here is how a collection directory grows a link out of itself.

- **`dredge --max-files` turned a deliberate partial collection into a
  failed host.** Stopping at the ceiling means closing the stream, which
  kills the far side with SIGPIPE; that status was then read as the
  host's outcome, so the report said `FAILED web01: exit 141` (or, on the
  framed transport, `xargs: sh: terminated by signal 13`) and counted the
  host among those that did not answer -- with the files sitting in the
  collection directory all the while. Stopping on purpose is now its own
  outcome, and the report says which hosts had more.

- **One unwritable local path ended the whole `dredge` run.** The write
  happens in a worker thread, where `die()`'s SystemExit does not end the
  process it was raised in: it travelled up through the pool and ended
  the run with exit 2, a usage error, printing no report and throwing
  away every other host's collection. A file that cannot be landed is now
  that host's failure and nothing else's.

- **`dredge --timeout` bounded the connection but not the transfer.**
  Waiting on the child only begins once the stream has been read to its
  end, so a far side that goes quiet mid-transfer -- what a saturated
  link produces, and the reason to have a timeout at all -- was bounded
  by nothing, and the run hung on that host for ever. A watchdog now ends
  the transfer at `--timeout`, and each host's ssh gets a session of its
  own so ending it takes anything the remote command left holding the
  connection with it.

- **`dredge` could deadlock letting go of a host.** The thread draining
  stderr is joined with a five-second timeout, precisely because the read
  might not come back; the next line closed that stream anyway, taking
  the lock the thread was still holding. Anything that outlived the
  remote command and kept the pipe open -- a daemonising remote command,
  say -- therefore hung the run at the exact point that timeout existed
  to prevent. The stream is only closed if the join actually finished.

- **`dredge --flat` could silently overwrite one file with another.**
  Folding `/` into `~` maps `a~b/c` and `a/b/c` onto the same local name,
  and the second landing on the first looks exactly like a successful
  collection. The second is refused and named now -- which is what the
  comment beside the separator already claimed happened.

- **`dredge` accepted ceilings that cannot mean anything.**
  `--max-bytes -1` reached `find` as `-size --0c`, and `--timeout 0` made
  every host time out instantly. Both are refused up front now, and 0 is
  documented as "no ceiling" for `--max-bytes`.

- **A failing assertion in the test suite could lose its own reason.**
  Nine cases across three suites end a hand-rolled check with `fail
  "why"`, on the strength of a helper that was never defined. The case
  still failed -- on 127, "command not found" -- but the sentence saying
  what had gone wrong went with it, which is exactly the moment you need
  it. `fail` is now a helper beside `_fail`.

- **The `during` counter-reset case raced its own fixture.** It rewrote
  the disk and network counters 1.2s into a 2s run and required a sample
  to straddle that; on a loaded runner the rewrite slips past the last
  sample and there is nothing to straddle. The reset now lands a second
  into a four-second run, and the `/proc/net/dev` fixture is built whole
  and moved into place rather than appended to under the sampler's nose.

- **`logtriage --since -30m` was refused by the tool that recommends it.**
  A value beginning with `-` looks like an option to argparse, so the
  relative spelling every error message in this tool suggests was
  rejected with "expected one argument" -- and `--since=-30m`, the form
  that works, is not the one anybody types. `--since`, `--until` and
  `--split-at` now glue a bare relative value to their option before
  parsing. `dredge` carries the same fix, since it takes `--since` in
  the same spellings.

- **`during` called a quiet moment a change of bottleneck.** `SHIFTED`
  means the *kind* of limit moved -- CPU-bound early, I/O-bound late --
  and its advice is to benchmark the phases separately. The fact behind it
  counted *stretches* of non-idle samples rather than distinct limits, so
  one sample dipping under every threshold in the middle of a CPU-bound
  run read as cpu -> free -> cpu, and the finding fired one line below a
  verdict that named a single bottleneck. It now counts distinct limits.

- **`netmesh` let a typo in the mesh config line reach the whole fleet.**
  The `# key=value` line above the grid is the one thing every host
  shares, and its numbers were cast where they were used -- `int()` inside
  `Agent.__init__`, which runs on each host after netmesh copies itself
  there. `size=big` therefore killed every agent with a traceback in its
  own log, leaving `status` to report a fleet that simply would not start,
  while every other malformed thing in that file gets a clean refusal.
  The numeric keys are now checked once when the mesh is read, on the box
  of whoever edited it, and `port` is range-checked like the host tokens.

- **`logtriage` applied `--since`/`--until` to some records and not
  others, silently.** A window can only be applied to a record that
  carries a time; untimestamped ones are kept, because dropping them would
  lose the stack traces and the dmesg tail that are the reason to run this
  at all. Kept silently, they outranked the records the window did apply
  to -- top of the report, marked `NEW` against a baseline they were never
  in, under a header claiming a one-second span. The report now says how
  many records the window could not be applied to. It only said anything
  before when *every* record lacked a timestamp.

- **Two netmesh tests shared a port pair with a test that needs it
  silent.** An agent is bounded by `--duration` rather than killed, so it
  can outlive the test that started it. `t_loss_columns_go_blank...`
  asserts that nothing answers on 5431 while the flow-bucket test ran a
  live agent on the same port, and the reply-TTL test shared 5450 with the
  unresolvable-peer test. Both read as flakes and were fixture
  collisions; every agent test now has its own pair.

- **`agree`, `reachable` and `netmesh` accepted a port that cannot
  exist.** All three validate the address in a host token rather than
  letting a bad one fail later as a connection error naming the wrong
  cause -- but the port was only checked for being digits, so
  `web01=10.0.0.1:99999` went through, and netmesh's `int()` took `-5` as
  well. It matters most in `reachable`, which rewrites the file it is
  given on the strength of the probe: every entry carrying that port would
  have been commented out for a reason that was never on the network. All
  three now refuse anything outside 1-65535.

- **`logtriage` split one message into several templates over an
  address.** Two lines that differ only in an IPv6 address have to reach
  the same template -- that is the whole job -- but the pattern could only
  start at a `::`, so `2001:db8::1` masked as `<NUM>:db8<IP6>` with its
  leading group falling through to the number mask. The same pattern also
  matched `12:34:56`, turning a duration the time masks had missed into an
  address. It now covers the textual forms from RFC 4291, zone included.

- **`logtriage` masked a MAC address as a timestamp.** The time masks ran
  ahead of the MAC and IPv6 masks, and `clock` is `\d{2}:\d{2}:\d{2}` --
  which the first three octets of a MAC very often look like, 08:00:27
  being VirtualBox's own prefix. `08:00:27:aa:bb:cc` templated as
  `<TS>:aa:bb:cc`, so two machines' MACs were two templates. The masks for
  whole identifiers now run first; nothing is lost the other way round,
  since a timestamp has no `::` and never eight colon-separated groups.

- **`skew` printed an unsigned offset where the sign was the finding.**
  `human_seconds` documented itself as signed and then took `abs()`, so the
  SOURCES table -- the one place the direction is not also said in words --
  rendered a source 40ms ahead and one 40ms behind identically as `40ms`.
  That column exists to show which source disagrees and which way. The
  helper now keeps the sign, and the lines that say the direction in words
  of their own (`40ms fast`, `UTC-5h`) pass the magnitude in, so it is
  stated once rather than twice.

- **`netmesh` could name a dead interface as the egress.** `default_iface`
  took the first row in `/proc/net/route` with a zero destination, though
  its own comment said it checked the flags. A downed interface keeps its
  entry and a box on two uplinks has a default per uplink, so the first row
  is not necessarily the route in use -- and the coalescing timer read off
  that interface then belonged to a card carrying nothing. Routes that are
  not UP are skipped and the lowest metric wins. A point-to-point default
  (`default dev tun0`), which carries no GATEWAY flag, still counts.

- **`during` and `why-slow` reported negative disk and network rates.**
  Both modules guard their counters against a reset -- "unknown is None,
  never a negative rate" -- everywhere except the disk and netdev deltas,
  which were subtracted inline. A device removed and re-added, or a veth
  recreated mid-run, keeps its name and starts again from zero, which put a
  negative utilisation and a negative MB/s into the series; `during`'s
  analysis then read that sample as the quietest moment of the run, and
  `why-slow` picked its busiest disk between numbers that were not
  measurements. Both now leave the pair blank, as the CPU and swap
  counters already did.

- **`muster release` handed a live lease to the next worker.** Releasing
  through a ticket refuses to touch an item held by somebody else, which is
  the one guarantee the lease exists to give. Releasing the same item by
  `--item` or from a hand-written list skipped the check entirely and freed
  it silently, because the check keyed on a lease id that a bare name does
  not carry. With no ticket the holder recorded on the row now decides.
  `reset` remains the way to put an item back regardless of who holds it,
  and the "a longer --lease is nearly always the fix" hint is no longer
  printed for a conflict that has nothing to do with lease length.

- **`resolve` printed a timeout budget that did not multiply out.** The
  budget is counted from the configured nameserver list, duplicates
  included, because that is the list the stub works down -- but the finding
  printed the count of *distinct* servers probed. A resolv.conf naming one
  server twice therefore read `timeout:5 x attempts:2 x 2 servers` beside a
  total of 30. The line now shows the count the arithmetic used and names
  the repeated line, which was the reason for the wait.

- **`reachable` reformatted an inline comment it was asked only to
  comment out.** When a range line has mixed results it is expanded to one
  line per host, and the comment carried across lost the space after its
  `#` -- so `# the slow one` came back as `#the slow one` on every host the
  range split into, a diff in a file this tool promises only to comment and
  uncomment. Everything after the first `#` is now carried over verbatim.

### Added

- **`tests/check_numeric_args.py`, so this class of bug cannot come back
  quietly.** Five bugs in one audit were the same shape: a number a user
  can type that the tool then acts on as if it made sense -- `agree
  --first 0` running the whole fleet instead of the canary, `during --
  true` exiting 1 because a successful `0` read as "no status",
  `resolve --timeout 0` announcing a DNS outage, `netmesh --interval 0`
  writing 247,637 report rows in three seconds onto every host, `muster
  --stale-lock 0` breaking a live lock. Fixing five instances does not
  stop the sixth.

  The check finds every `type=int`/`type=float` option on every parser in
  the package -- 65 of them -- and requires each to be classified: either
  the tool must refuse a zero, which it verifies by running the tool, or
  the flag is listed with the reason zero means something there. A new
  numeric flag fails the check until somebody decides which it is. It runs
  from `tests/run_tests.sh`.

- **`dredge`, an eleventh instrument: bring that file back from every
  host, kept apart.** Something is wrong on some of forty machines and
  the evidence is in a file on each of them; collecting it by hand is
  forty `scp` commands whose results all land on top of each other,
  because every one of them is called `syslog`. `dredge` runs the copy
  once, in parallel, and lands each host's files under that host's name.
  It is the gathering half of what `agree` does with commands.

  `--head N` / `--tail N` cut on the far side, so what crosses the
  network is two hundred lines and not four gigabytes -- the difference
  between a run that takes a second and one that saturates the link it
  is meant to be diagnosing. `--since` filters by modification time,
  also remotely, and goes over as an epoch second so the window means
  the same thing on a box in another timezone. `--append` / `--prepend`
  add what came back to a local copy rather than replacing it, with
  `--mark` writing a line at the seam.

  Nothing a remote host says is used as a local path: names are rebuilt
  here from the path that was asked for, so a host answering with
  `../../etc/cron.d/x` writes inside the collection directory or not at
  all. A host list naming one host twice is refused rather than
  collected twice into the same place, because the host name is the only
  thing keeping one machine's files from another's.

- **`binnacle copy TOOL` puts an instrument's file in your hand.** Every
  tool here is one standalone file precisely so it can be carried to a
  box that has never heard of this package -- and after `pip install`
  that file is under a site-packages directory nobody has memorised.
  `binnacle copy netmesh` writes `netmesh.py` here, executable, ready to
  `scp`; `--all` brings the lot, `-d DIR` puts them somewhere else.

  It lands under the name the package uses, which matters more than it
  looks: `agree script why-slow` goes looking for `why_slow.py`, so a
  copy renamed on the way out stops matching. It refuses to write over a
  file already there whose contents differ, because what is most likely
  sitting under that name is your own edited copy; `--force` says
  otherwise, and a byte-identical file already there is reported and
  left alone rather than counted as trouble.

- **`manifest --explain` says what each selector named.** A count that is
  not the one you expected is the normal way this tool goes wrong, and
  working it out used to mean re-running with `--csv` and an awk over the
  room column. `--explain` prints, per selector, the elements it actually
  named and how many were still standing after it, so the answer is read
  off rather than investigated. It goes to stderr, so the host list still
  pipes, and it is asked for outright, so `--quiet` does not silence it.

- **`manifest` reports an id that answered to more than one spelling.**
  Forgiving id matching is what makes `rack[1]` find `R01` from memory, but
  a bare number ignores the letters in front of an id entirely: `rack[1]`
  is `r01` in each hall *and* `g01` in the GPU room, and `room[1]` is
  `wr01` *and* `gpu1`. That is now said on stderr, naming the spellings
  that answered and the `rack[r01]`-or-a-path way to mean one of them.

  It stays a report rather than a refusal -- one number answering to two
  spellings is often exactly what was meant -- but quietly returning a
  second room's worth of machines is how a fan-out reaches a rack nobody
  meant to touch.

- **`netmesh --hops N` locates the queue.** `--baseline` says a pair got
  slower under load; this says *where* along the path. A queue forms in
  front of one interface and everything downstream inherits the wait, so
  knowing the path got slow does not say which buffer filled — the
  difference between "the network got slow" and "the egress queue on the
  second hop is the one to fix".

  The first `N` hops of each path are timed alongside the normal probes,
  and `summarize` reports the hop whose own delay rose between the idle
  and loaded windows as `QUEUE AT HOP`.

  **The hop named is the first riser, not the worst.** Every hop past a
  full buffer inherits its delay, so the largest riser is usually the far
  end reporting somebody else's queue. A hop that stopped answering under
  load is not listed at all: it has been shown to stop answering, not to
  be slow.

  **No root and no raw socket.** A probe sent with a small TTL dies at a
  router, which says so with an ICMP Time Exceeded; `IP_RECVERR` queues
  that to the very socket that sent it, readable with `MSG_ERRQUEUE` —
  what `tracepath` does, and what this package's no-`CAP_NET_RAW` rule
  requires. One socket carries the whole sweep, because the kernel reports
  the destination port of the offending datagram, so the TTL is encoded
  there (`33434 + ttl`) rather than held open as thirty sockets.

  **Off by default**, because the sweep is extra probes on the fabric
  being measured, and a tool that quietly adds traffic to look harder
  causes the congestion it then reports.

- **`netmesh` reports when the route moved mid-run.** An ECMP rehash or a
  route flap partway through a window means the two halves of it went over
  different physical links — and the window is still reported as one
  measurement, so its average is an average of two experiments and the p50
  belongs to neither. Nothing in the package could see it.

  Every reply carries the hop count it survived in its IP TTL, so the agent
  records it: `reply_ttl` is the hop count the interval ended on, and
  `ttl_hops` how many times it moved within that interval. A change either
  way raises `PATH CHANGED` in `summarize`.

  **A trust rule, not a performance one**, shaped like `during`'s
  `PEER_NOT_CONCURRENT`: it does not say the path got worse, it says the
  numbers above it describe more than one path. No traceroute and no root —
  just `IP_RECVTTL` on the socket.

  The TTL is read on **every** receiving socket, including each `--flows`
  bucket. Those buckets are the receive path too, and reading it off the
  main socket alone would have recorded the hop count for one probe in N
  and reported it as the path.

  Two details that had to be measured rather than assumed: Python exposes
  no `IP_RECVTTL` constant on Linux, and the option you set (12) is not the
  type the kernel tags the ancillary data with (`IP_TTL`, 2). The payload
  is a native int on Linux and a single byte elsewhere; both are read,
  because guessing wrong yields a plausible hop count rather than an error.
  Where the platform lacks it, both columns are blank and the rule skips —
  blank means *not measured*, which is not *the route held*.

### Fixed

- **A Release whose tag disagrees with the version is refused before
  anything is built.** A Release builds from its tag, so the tag is a claim
  about what is in the tree — and the two can disagree. Tagging `v0.7.0` on
  a tree that still says 0.6.0 would publish 0.6.0 under a v0.7.0 release,
  or collide with the 0.6.0 already on PyPI; neither failure says what
  actually went wrong. `publish.yml` now compares the tag against
  `pyproject.toml` as its first step on a release-triggered run, so the run
  fails on the mismatch itself. A manual dispatch has no tag and skips the
  check.

- **Running the publish workflow twice is no longer a failure.** The upload
  now passes `skip-existing: true`, so a file PyPI already holds is skipped
  rather than ending the run red.

  PyPI never lets a filename be reused, so a second run against a version
  that is already up could only ever fail — and it is an easy run to start
  by accident, because the version comes from the tree rather than from the
  dispatch form, so nothing about starting the run says which version it is
  about to upload. Both failures this workflow has had were exactly that.

  It does not hide a real mistake: bumping the version is what makes an
  upload new, an unbumped one has nothing to publish, and every file being
  skipped is the visible tell that the bump was missed.

  `PUBLISHING.md` gains a section on this, with two things worth knowing
  when reading a publish log: a rebuilt wheel is not byte-identical to the
  published one even from the same commit, because wheels embed file
  timestamps; and a dispatch builds from the branch while a Release builds
  from the tag, which agree only while the tag is the branch head.

## [0.6.0] - 2026-08-28

### Added

- **`manifest --sample` prints a layout to start from.** The tool reads a
  `.dc` file, which is not much help the first time, when you have no `.dc`
  file and the format is a paragraph of prose in the help text. `--sample`
  writes a commented layout that uses every construct the parser
  understands — nested rooms, rows and racks, `[01..04]` ranges and an
  `[01..08x2]` step, inherited attributes and tags, `name={room}{rack}{id}`
  placeholders, and `net`/`link` cabling lines that are read past — so it
  is a worked example of the format and a file to edit into your own floor.

  It takes no layout, since having none is the reason to reach for it, and
  writes only the file: the summary stays on stderr where `> floor.dc`
  cannot catch it. The sample states its own totals (328 servers, 18
  switches) and the suite asserts the tool agrees with them, so a sample
  that stopped parsing, or quietly changed shape, fails CI rather than
  teaching the format wrong.

## [0.5.0] - 2026-08-28

### Added

- **`manifest` — which servers are those, in the layout?** A fleet list is
  a datacenter fact — these racks, in that room, hold these machines — but
  it is almost always kept as a text file somebody maintains by hand, so it
  is always slightly wrong. The machines decommissioned last quarter are
  still in it, the row added in March is not, and nobody finds out until a
  fan-out quietly skips a rack.

  The building already knows, and if that description exists as a file then
  the host list is a *query* against it rather than a second copy that has
  to be kept in step. `manifest floor.dc 'rack[1-3]'` prints the servers in
  those racks, one per line, which is already the input to `muster add -`,
  `agree --hosts` or `netmesh gen --servers -`.

  It reads the `.dc` format from the layout_visualizer project: indentation
  nests, `room`/`row`/`rack`/`node` with `[01..20]` ranges, `key=value`
  attributes and `+tag`s that inherit downward, and `name={room}{rack}{id}`
  placeholders that give every machine a flat hostname. `net` and `link`
  lines are cabling rather than machines and are read past.

  **A selector names elements; the answer is the machines at or under
  them.** That single rule is what makes `rack[1-3]` mean what a reader
  expects: a rack is not a server, so matching the rack elements and then
  filtering for `role=server` would leave nothing at all. Each machine is
  tested against the selector and against every ancestor it has, so naming
  a container names its contents — and `room[1]`, `row[A,C]`, `+gpu`,
  `model=hgx*`, a path, a glob and a bare hostname all work the same way,
  with `!` to negate. Arguments AND together, commas inside one OR.

  Ids are matched forgivingly, because a rack called `R01` is the rack you
  mean when you type `rack[1]` and having to remember the zero padding
  would make the tool useless from memory. Both range spellings are
  accepted — `rack[1-3]` as the rest of this package writes one, `rack[1..3]`
  as the layout file does — as is a plural kind, so `racks[1-3]` is the same
  question.

  `--role` decides what counts as a server (default `server`, `--role any`
  turns it off); a layout that sets no `role=` anywhere gets its leaf nodes
  and is told so, rather than silently including the switches. `--csv`
  adds where each machine is, `--path` prints paths, `--count` prints the
  number. It reads and prints: nothing is contacted, nothing is written,
  and the layout file is never modified.

- **`muster` — hand out work from a pool, once each, and know what is
  left.** Some jobs are a list and a promise: forty hosts to patch, nine
  hundred files to re-encode, every switch in a rack to walk up to. The
  work goes to whoever is free, it must happen once each, and the thing
  that actually goes wrong is never the work — it is the bookkeeping. Two
  people take the same host. A laptop shuts and eleven items are held by
  nobody, forever. At the end nobody can say which twelve of the forty are
  left, so the whole list gets re-walked to be sure.

  `muster` is that bookkeeping and nothing else. It does not do the work,
  does not know what the work is, and never touches the items — they are
  strings to it. `add` fills a pool (a file, stdin, or a `web[01-40]`
  range, expanded the way `agree` and `reachable` already expand one),
  `take` leases items and writes a ticket, `done` closes them, `status`
  says what is left.

  **The lease is the whole idea, and nothing runs to enforce it.** `take`
  marks items held until a deadline; if you never finish, the lease simply
  runs out and the items are available again. An expired lease is not a
  lease, worked out from the timestamps as the pool is opened — so there is
  no daemon, no reaper and no cleanup step, and the only thing left behind
  is the pool file you named. That is what keeps a stateful tool inside
  this package's stateless rule.

  **Finishing late is accepted and reported, not swallowed or refused.**
  If your lease lapsed and someone else now holds the item, `done` still
  marks it complete — the work happened, and refusing it would send the
  pool out to have it done twice more — but prints a `CONFLICT` naming both
  holders, because two people on one host is precisely what the lease
  existed to prevent. A lapse with nobody else holding it is a quieter
  `LATE`. Either makes the exit status 1.

  **`attempts` is what makes a bad item visible.** An item taken four times
  and finished none of them is not a scheduling problem, it is a host
  nobody can work on, and it would absorb the pool forever; `status` lists
  it under `STUCK` and exits 1, which makes the command a cron check.

  The completed share leads the report and is rounded honestly: 399 of 400
  prints as `>99%` rather than `100%`, and 1 of 400 as `<1%` rather than
  `0%`, because either would report the job finished, or never started,
  when neither is true — and that number is the one that gets pasted into a
  status mail. `status --csv` gives the same figures as one row for
  something that will do arithmetic on them.

  **A pool is meant to be shared between machines.** Locking is an
  `O_EXCL` sentinel beside the pool rather than `flock`, since flock over
  NFS is not dependable while `O_EXCL` create is the one primitive NFS has
  always had to get right; every write is a tempfile renamed into place, so
  a reader never sees half a pool; and a lock whose holder died is broken
  after `--stale-lock` rather than blocking the fleet. Twelve concurrent
  takes over one pool were verified to hand out 120 items with no overlap.
  Leases are wall-clock deadlines, so workers have to roughly agree about
  the time — which is what `skew` is for, and the docs say so.

  Forty-two suite cases cover it, including the concurrency, the expiry,
  both late-completion paths, stale-lock breaking, and the rounding.

  Eight bugs found by going at the edges of it after it was written, each
  with a case that fails against the code before the fix:

  - **A pool error stranded the lock.** The caller's `finally` is not in
    force until `_open` has returned, so anything that failed while
    reading the pool left the lock file behind — and every later run then
    waited out `--stale-lock` before it could do anything. On a shared
    pool that is the whole fleet stopped by one bad row. `_open` now
    hands the lock back itself on any failure.
  - **A ticket that could not be written left the items leased.** The pool
    is written before the ticket, so a full disk or a typo'd `-o` left
    items held by somebody with no record of which ones — unreachable for
    the whole lease. They are handed straight back now: a lease nobody can
    read is worse than no lease.
  - **A `#` inside an item name truncated it.** Comments were stripped by
    splitting on a bare `#`, so `file#1` and `file#2` both became `file`:
    one item where there were two, and the other silently never worked
    on. A comment now has to open the line or follow whitespace.
  - **A held row carrying no deadline was held forever**, since expiry
    needs a deadline to compare against — and `status` printed the epoch
    as a countdown, `next expires in -20692d23h`. Such a row is not a
    lease either, and is now reclaimed.
  - **Two rows for one item were counted as two items.** `add` cannot
    make these, but a hand edit or a merge can; the rows disagree about
    state, every count is wrong, and only one would ever be updated
    again. Refused, naming the item.
  - **`--pool` and the other shared flags only worked after the verb**, so
    `muster --pool p.csv status` — which is what people type — failed with
    argparse blaming the verb for an invalid choice. Accepted in both
    places now, with the later one winning.
  - **A malformed duration raised a traceback.** `.` and `1.2.3` are runs
    of digits and dots that are not numbers; both reached `float()` and
    came back as a bare `ValueError` where a one-line refusal belongs.
  - **`add somedir` added the directory as an item.** A directory is not a
    list of items and is now refused, like a mistyped file path already
    was.
  - **Every lease was up to a second shorter than it was asked for.** The
    deadline was `int(now + lease)`, which threw the fraction away — a 1s
    lease measured 0.93s, and a take could come back already expired.
    Short is the dangerous direction: a lease that ends early hands the
    item to somebody else while the first worker is still on it, which is
    the duplicate work this exists to prevent. Rounded up now, so a lease
    is never shorter than asked and at most a second longer. Found by the
    3.6 container, where the margin a fast machine hid was gone.


- **`binnacle` — one command that says what is installed and prints every
  tool's help.** Until now the package put eight commands on your PATH and
  nothing that named them. `pip install binnacle` gave you `binnacle` as a
  distribution name that was not a command, so the obvious first thing to
  type did nothing, and finding out what you had meant reading the README
  or listing a `site-packages` directory. Recovering the eight names was a
  precondition for using any of them.

  `binnacle` is the housing rather than a ninth instrument: it lists what
  is beside it, and `binnacle help` concatenates every tool's `--help`,
  verbs included, so one page (~1,400 lines) is the whole manual for the
  package *as installed* rather than as documented somewhere else.
  `binnacle help TOOL` narrows it to one, accepting `why-slow`, `why_slow`
  or `why_slow.py` since a reader who has only seen the file should not
  have to guess the command.

  The version column is per-tool on purpose, and that is the part worth
  reading twice. Each file carries its own `VERSION` because each is
  routinely copied to a machine that has never heard of this package, and
  `agree` groups a fleet by what `--version` reports — so one module left
  behind at an older number reads as version skew across the whole fleet
  rather than as a bad install on one box, and the hunt starts in the
  wrong place. Every instrument is therefore asked separately, a
  disagreement prints as `SKEW` naming the odd file, an unimportable file
  prints as `BROKEN` without costing the other seven their row, and either
  makes the exit status 1. `binnacle >/dev/null` is a usable post-install
  check, and `PUBLISHING.md` now uses it as the fastest proof that a
  version bump reached all eleven places.

  It runs nothing to answer: formatting a tool's help builds its argparse
  parser, which does not execute the tool, touch the network or read
  `/proc`. `--paths` names the file each instrument was loaded from, for
  when two installs shadow each other. This is the one module allowed to
  read its siblings — it is not an instrument, its whole subject is which
  instruments are present, and copying it somewhere on its own would be
  meaningless — and it still does not `import binnacle`: it loads each
  file from the directory it lives in, so it reports the tools actually
  beside it rather than whichever ones a `sys.path` search found first.

### Changed

- **`muster` takes a list of items however it is delimited.** A newline, a
  space and a comma all separate one item from the next, so `muster add
  hosts.txt`, `muster add 'web01 web02'` and `muster add web01,web02` are
  the same command, and `--item` accepts a list as well. That is possible
  because an item name now never contains whitespace or a comma — they are
  the delimiters, which is also what makes a ticket unambiguously one item
  per line. Commas are split outside brackets only, using `agree`'s own
  splitter, so `node[1,3,5]` is still one range; a space *inside* a range
  is refused rather than half-expanded, since `web[01-04, 06]` would
  otherwise leave a literal item called `web[01-04,` behind.

### Fixed

- **No path argument may be the pool.** Every verb takes a filename next
  to `--pool`, so naming the pool by mistake is one keystroke away — and
  each way of doing it went wrong differently and quietly:

  - `take -o POOL` overwrote the pool with the ticket while reporting
    `took 5 item(s)`, taking every item and every completion with it,
    unrecoverably.
  - `take -o POOL.lock` left the lock holding ticket text, so it was
    never released and the pool was jammed until `--stale-lock` ran out.
  - `add POOL` read the pool's own schema back in as work: `item`,
    `state`, `holder`, `lease_id` became items to be handed out.
  - `done POOL` **completed the entire pool at once** — every row begins
    with its item name, and a comma is a delimiter — under a wall of
    `UNKNOWN` lines for the header fields.

  All are refused now, before anything can happen. Found by soaking the
  tool rather than by a report; the first two were fixed on their own
  first, which left the other two, so the guard is on the class rather
  than on `-o`.

- **`netmesh` reported 100% loss against a peer that answers from a
  different address than the mesh names.** The symptom is unmistakable
  once you know it: forward loss near zero and total loss at 100% on the
  same pair, on a link that is carrying every packet in both directions.
  `summarize` printed it as `loss 100.00% (fwd 1.2%)`, and the LOSS line
  split it as almost all "on the way back".

  Replies were attributed by matching the reply's source address against
  the address the mesh gave for that peer. A peer does not get to choose
  that address: it answers from whichever of its own the return route
  selects, and on a multi-homed box — or one whose name resolves to a
  different interface than the route back picks — that is not the address
  we probed. Every reply then matched no peer and was dropped, so `recv`
  stayed at zero while `sent` climbed.

  What made it read as a network fault rather than a bug is that the
  *other* direction was accounted correctly: the receiver's own `rx`
  count is attributed by mesh index, not by address, so it showed every
  probe arriving. Forward loss is computed from that count, so the pair
  reported "your packets arrive, their answers do not" — which is a real
  network failure mode, and sends you looking at return-path routing on a
  fabric that is fine.

  The reply now carries the responder's own mesh index instead of echoing
  the requester's back, which only ever said who the reply was *for* —
  something the receiver already knew — and left the source address as
  the sole clue to who it was *from*. Attribution keys on that index; the
  address match remains as a fallback so a reply from an older agent is
  still counted, and since that reply echoes our own index it can never
  name one of our peers, nothing is misattributed.

  The path-MTU echo matched on the source address the same way, so the
  same peer never converged: every size read as a black hole and the pair
  reported no path MTU at all. It is now resolved by index too. Both are
  covered by suite cases that fail against the previous code.

- **The test box's own hardware clock leaked into skew's reports.** The
  skew suite's `sk()` helper ran the tool with no `--rtc-path`, so every
  live-socket test read the real `/sys/class/rtc` of whatever machine the
  suite was on. A CI runner whose hardware clock was ten minutes out then
  failed *a reply not echoing the query* — a test that injects a 600s NTP
  offset and asserts the report never says `10m`. The offset was rejected
  correctly; the `10m 08s` in the report was the runner's own RTC, in the
  CLOCK section and in an `RTC_DRIFT` warning. Exactly one of five matrix
  jobs failed, because each gets its own VM. The helper now defaults the
  hardware clock to a path that does not exist, so the box underneath
  cannot appear in a report the tests assert about; the two tests that
  mean to exercise the RTC pass their own `--rtc-path` and win.

- **CI shipped three console scripts it never ran.** The wheel smoke-test
  in both `ci.yml` and `publish.yml` drove five of the eight entry points,
  so `resolve`, `during` and `skew` could have been broken on PATH by a
  packaging change and gone out anyway — `PUBLISHING.md`'s own checklist
  says every one of them. Both workflows now loop over all nine and then
  run `binnacle`, which additionally fails the build if the versions
  disagree.

## [0.4.0] - 2026-08-27

### Fixed

- **`netmesh` no longer reports 100% loss when the mesh holds hostnames.**
  A bare host token is its own address, and nothing ever resolved it: the
  probes went out (`sendto` resolves per packet) and the echoes came back,
  but replies are attributed by comparing the mesh's address string
  against the reply's source address -- and `recvfrom` only ever reports
  numbers, so a name matched no reply and every pair read as 100% loss
  while the network carried every packet. Any run generated from names
  rather than IPs (`netmesh check web01 db01`, or a `--servers` file of
  names) was affected; the `name=10.0.0.11` form from the docs was not,
  which is how it hid.

  The agent now resolves each peer's address once at start and uses the
  numeric form for both sending and attribution -- which also takes a DNS
  lookup per probe out of the send path. A name that does not resolve on
  the agent's box becomes a visible per-row note (`cannot resolve ...`)
  with nothing sent, rather than silence or invented loss. Reproduced
  with two loopback agents on a `localhost` mesh (100% loss before, clean
  after) and covered by two new suite cases.

- **`summarize` no longer dies when two pairs are equally asymmetric.**
  The ASYMMETRY list was sorted on `(delta, PairStat, PairStat)` tuples
  directly. Where two pairs tied on delta the comparison fell through to
  element 1, met two `PairStat` objects that define no ordering, and raised
  `TypeError: '<' not supported between instances of 'PairStat' and
  'PairStat'` -- killing a run whose measurements were already complete and
  correct. A tie is not exotic: the p50s are rounded to whole microseconds
  before they get here.

  Now sorted by an explicit key, ties broken on the slow leg's names so the
  order is stable between runs as well. An AST sweep over all eight modules
  confirmed this was the only bare sort over a list of tuples carrying
  objects.

- **`pip install binnacle` works again on the Pythons it advertises.**
  `pyproject.toml` declared PEP 639's `license = "GPL-3.0-or-later"` SPDX
  string, which requires `setuptools>=77` to build -- and setuptools 77
  requires Python >=3.9. A package claiming `requires-python = ">=3.6"` was
  therefore impossible to build from its own sdist on most of the range it
  claimed: pip builds an sdist in an *isolated* environment and installs the
  build requirements there from the index, so whatever setuptools is already
  on the machine is irrelevant, and where no version at or above 77 can be
  installed pip stops with `Cannot install setuptools>=77.0`.

  The `license` table and the license classifier are back, and the build
  floor is `setuptools>=64`. Verified by reproducing the failure against the
  published 0.3.0 sdist under a `setuptools<77` constraint and watching the
  same install succeed with this change.

  Only the source path was affected. The wheel was always fine: its
  `Metadata-Version: 2.4` installs on pip as old as 21.3.1, which was
  checked rather than assumed. The metadata version follows the setuptools
  doing the building, not the licence form, so no cap was added.

### Added

- **`netmesh` can take more than one path through the fabric.** Every probe
  used a single source port, so it presented one 5-tuple and took one path
  through any LAG or ECMP bundle: a sick member was hit or missed by luck,
  and which one was luck too. That is the classic fault that will not
  reproduce -- some flows slow, most fine, every retest disagreeing with the
  last, and the member counters looking healthy because the other members
  are. Nothing in the package could see it.

  `--flows N` sweeps the source port across N buckets and keeps their
  results apart, adding a `PATH SPREAD` section and a finding when one
  bucket sits at `--flow-factor` times the median bucket's p50 (default
  3x -- two buckets of the same healthy loopback came out 1.9x apart on a
  busy machine, because a bucket's p50 rests on a fraction of the samples
  a pair's does, so 2x would have reported that noise), or drops on its
  own. The reference is the median bucket rather than
  the fastest, because with one sick member out of eight the median is a
  healthy one.

  The buckets take turns within the configured rate rather than each
  running at it: a measurement tool that multiplied its own load eightfold
  when asked to look harder would cause the congestion it then reported.
  The cost lands on per-bucket sample count instead, which is why the
  feature is opt-in and why a bucket under 30 replies is reported as thin
  rather than ranked -- saying nothing would read as "the flows agree".

  The buckets are one socket each on the agent, shared across every peer,
  since the destination address already varies the rest of the tuple. The
  ports are ephemeral and so differ between runs, which is the honest
  behaviour: what is sick is a member of the bundle, not a port number.

  It composes with `--baseline`. A member slow both idle and loaded is
  faulty; one slow only under load is carrying more than its share of an
  uneven hash. They are reported as different findings.

  The report gains one appended column, `flow`, blank on every row except
  the per-port breakdown. A row carrying one is part of the aggregate row
  above it and never an addition to it, and `summarize` keys on the blank
  to avoid counting both.

- **`agree script` takes a tool name, not just a path.** The documented
  fleet-triage command began `agree script ./why_slow.py`, which assumes
  the caller knows where why_slow.py is -- and after `pip install
  binnacle` nobody does: the sources live in whichever `site-packages`
  directory pip chose. A bare name (no directory part) is now also looked
  up among the tools installed alongside `agree` itself, hyphen or
  underscore, `.py` optional, so `agree script why-slow --hosts prod.txt
  --fleet-csv -- --csv` works from any install. An explicit path still
  wins, and a name matching neither a file nor a bundled tool fails
  naming the tools that would have matched.

- **`why-slow --ssh HOST` diagnoses a remote box.** The file is fed to
  `python3 -` over ssh, so nothing is installed on the host, nothing is
  copied to it and nothing is left behind -- it works on a machine that
  has never heard of binnacle. The remote exit code is passed through,
  keeping `--exit-code`'s 0/10/20 contract across the hop, and ssh's own
  255 is called out as "the box was never diagnosed" rather than left to
  read like a clean report. `--ssh-cmd` swaps the transport
  (`WHY_SLOW_SSH`). Two contradictions are refused rather than resolved
  silently: `--no-exec` (the hop is a subprocess), and `--csv PATH` /
  `--json PATH` (the file would be written on the remote box; use the
  bare form and redirect). One host only, deliberately -- fanning out and
  grouping the answers is `agree`'s job.

## [0.3.0] - 2026-08-17

### Added

- **`netmesh` says when its own number is the card's timer.** Receive
  interrupt coalescing is the one setting that can make this tool's answer
  wrong with nothing looking wrong: a card told to wait 200 µs before
  raising an interrupt cannot report a round trip faster than that, so a
  p50 near the timer is a measurement of the timer rather than of the path.
  The agent reads `rx-usecs` once at start — it is a setting, not a
  measurement — and records it on its own `host` row; `summarize` raises a
  MEASUREMENT note when it is at least half the fastest measured p50. That
  is the *say what was done to the data* convention turned on the
  instrument itself, next to `agree` disclosing its normalizations and
  ping-only rows being marked as such. There is no sysfs for the setting,
  so `ethtool` is needed; where it is absent the value is blank and the
  note is absent, rather than being read as "coalescing is off".

  The report gains one appended column, `rx_usecs`. The header is pinned by
  the suite as an interface, and that assertion is what caught the change.

- **`during --expect-mbps`: traffic on the link that was not yours.** The
  CPU equivalent has always been checked — `INTRUDER`, something else
  running inside the window makes the result a measurement of both. The
  link never was, and it is the easier one to miss: a backup or a
  replication stream through the same interface leaves no trace in the
  benchmark's own output and looks exactly like your own traffic in every
  whole-interface number. Tell it what the test should have been pushing
  and the interface total is checked against it. Like `--rtt-ms`, the fact
  arrives from outside because `during` cannot know it, and without the
  flag the rule skips and names it rather than guessing. A quarter over is
  INFO, double is WARN, and being a trust rule it leads the verdict.

- **`netmesh` measures latency under load — the number neither half of the
  toolchain had.** `netmesh` measured an *idle* network; `iperf_orchestrator`
  and `matrix_orchestrator` measure throughput and packets per second *under*
  load. Nothing measured what the load did to the latency, which is what
  everything else sharing the path actually experiences. A 9.4 Gbit/s result
  at 300 µs and a 9.4 Gbit/s result at 42 ms are different results, and
  without this they are the same number.

  `netmesh run --baseline 20 -- ./iperf_orchestrator.sh all` probes idle for
  twenty seconds, notes the split, then keeps probing while the load runs,
  and the report gains an idle-versus-loaded section per pair with the
  finding attached: *"latency under load rose 200x: p99 210us idle, 42.1ms
  loaded — that is the queue in front of the bottleneck filling up."*

  Nothing extra is measured and nothing twice. The agents already write one
  row per interval with the timestamp on it, so idle and loaded are two
  filters over rows that are on disk — which also means a run collected days
  ago can be re-split with `summarize --load-split`, the same replay
  property `--from-facts` gives the diagnostic tools.

  Loss that appears only under load gets its own finding, because a path
  that drops only when busy is a queue running out rather than a broken
  link and will not reproduce on an idle `check`. A split with nothing on
  one side of it is reported as exactly that rather than as an idle
  baseline of zero with an infinite regression against it: **blank means
  not measured**, here as everywhere else. `--bloat-factor` moves the line
  (default 4×) and is deliberately a ratio, since 200 µs to 800 µs on a LAN
  and 20 ms to 80 ms across a WAN are the same finding about the same
  queue.

- **`during --peer-samples`: one verdict from both ends of a test.** A
  network test has two machines in it and every tool here watches one. The
  composing guide has described the consequence since before anything
  computed it — *"a generator that reports cpu or one core while the target
  reports not bound means the benchmark measured the generator, which is
  the most common way a load test lies, and neither machine's own numbers
  say so on their own."* That stayed a thing you had to notice by reading
  two reports side by side.

  Both ends now go through the same `analyse()`, so the peer's facts are
  derived exactly as this run's are, and four rules read across them.
  `PEER_WAS_THE_LIMIT` fires when this box was at no ceiling and the far
  end was at one, and the verdict names that machine outright.
  `NEITHER_END_BOUND` is the finding that most needs two: both ends with
  capacity to spare means the limit is between them or inside the
  application — the path, a lock, or a single flow that cannot fill the
  link. `PEER_DROPPED` reports loss at the far end's card, which from this
  end is indistinguishable from a lossy path and is not the path's fault.

  `PEER_NOT_CONCURRENT` is a trust rule and leads the verdict, because two
  windows that never coincided are two experiments and every conclusion
  drawn from comparing them is meaningless. It is also where two of these
  tools meet: two machines that disagree about the time report windows that
  did not overlap when they did, and `skew` is what says that is what
  happened.

- **`during` now watches the receive path, which is where a network test
  actually fails.** Everything it sampled before was whole-box, and a
  whole-box average is structurally unable to show the failure that matters
  most under load: a machine that cannot pick packets up fast enough **is
  not busy**. Its work is in softirq on a single core, and every aggregate
  number reports it as almost idle while throughput sits at a third of line
  rate.

  Five new sampled columns, all procfs and sysfs, no root and no `ethtool`:
  `softirq_max_core_pct` from per-CPU `/proc/stat`, `softnet_drop_per_s` and
  `time_squeeze_per_s` from `/proc/net/softnet_stat`, `net_rx_missed_per_s`
  from the interface's sysfs statistics, and `net_cc` / `net_rmem_max_kb` /
  `net_numa` for whether the run could have reached line rate at all. They
  aggregate **worst-of, not mean-of**: a ring that overflowed for ten
  seconds of a five-minute run dropped packets, and averaging that towards
  zero would report a clean run.

  Six rules on top of them. `SOFTIRQ_BOUND` separates one core saturated in
  receive processing from a box that is genuinely busy — half a core in
  softirq only means something while the rest idle. `RING_OVERFLOW` and
  `BACKLOG_DROPS` are kept apart because they are opposite problems: the
  card had nowhere to put a packet, versus the card kept up and the host's
  own backlog did not. `TIME_SQUEEZE` catches NAPI polls cut off with work
  still queued. `NIC_NUMA` names the node the card is on, on multi-socket
  boxes only.

  The verdict follows the same discipline as the rest of the package: **a
  receive-path cause leads over the state it produced.** A box pinned in
  softirq is *why* the run looks network bound, and reporting "network" as
  the verdict sends someone to the switch — the same mistake `why-slow`
  refuses to make when it puts swapping ahead of the CPU number swapping
  caused. The verdict also says outright that packets dropped on this box
  are losses the network never caused, because every network-side
  measurement will otherwise blame the path for them.

- **`during --rtt-ms`, and a `WINDOW_LIMITED` rule.** Throughput on a single
  TCP flow cannot exceed window ÷ round trip whatever the link can do, so a
  test whose ceiling was the receive buffer measured the buffer and reports
  a number the network had no part in. That is **trust outranks
  attribution** applied to the network, so it leads the verdict rather than
  sitting among the findings. A 10 Gbit link at 40 ms is a ~49 MB
  bandwidth-delay product against the common 6 MB `tcp_rmem` ceiling, which
  caps one flow near 1.2 Gbit/s — wrong by a factor of eight if recorded as
  what the path can carry. The round trip is not measured here, because
  `during` watches one box and a round trip needs two; it arrives by flag
  from `netmesh` or anything else that measured it, and without it the rule
  **skips and names the flag** rather than assuming a number.

- **`skew` — an eighth tool: does this box know what time it is?** A
  crashed time daemon was already caught, by `why-slow`'s failed-unit rule,
  which says outright that a failed sync unit makes every timestamp on the
  box a lie. What nothing caught was the daemon running *perfectly* while
  the clock stayed wrong — sources unreachable, none ever selected, or a
  machine resumed from a snapshot. `systemctl status chronyd` reports
  `active (running)` through every one of those, so nothing on the box
  looks broken.

  It ignores what the daemon says about itself and queries each configured
  source over SNTP, built here rather than shelled out to `ntpdate`, since
  these files land on machines that have neither. Offset and delay come
  from the four-timestamp calculation, so a slow path lands in the delay
  instead of being charged to the clock, and the best of `--samples`
  queries is kept so a single sample over a congested link measures the
  congestion rather than the time. A reply that does not echo the transmit
  timestamp it was sent is discarded and the wait continues — the same
  discipline `resolve` applies to a DNS query id, and for the same reason.

  Thirteen rules, causes ahead of symptoms as everywhere else: a box with
  no reachable source is diagnosed as having **no reachable source**, not
  as being four minutes fast, because the drift is what that produced and
  the firewall is what someone has to fix. Sources are compared against
  each other, since two that disagree means the daemon may have picked the
  liar and no single query can see it. Stratum 16 and the leap alarm are
  separated from both *alive* and *dead*: a source reporting itself
  unsynchronised answers every reachability check and provides no time, and
  conflating the two is how a box has three working servers and no clock.
  The hardware clock is read alongside, because it is what the box comes
  back with after a reboot — and a delta of almost exactly a whole number
  of hours is reported as an RTC kept in local time rather than as drift,
  which saves chasing a CMOS battery that is fine.

  It composes like the rest: `agree script ./skew.py --fleet-csv` groups a
  fleet by what its clocks are doing, which is how six boxes in one rack
  that have been quietly four minutes out for a week become one line
  instead of a discovery. The reason it belongs here is that the rest of
  the package was already working around a wrong clock without ever
  checking it — `logtriage --split-at` trusts a timestamp, `agree` has to
  mask the `ts` column before two hosts can agree about anything, and
  `netmesh` reads only the sender's clock precisely so it never has to
  trust two at once.

### Fixed

- **A threshold flag was ignored under `--from-facts`.** `--max-offset` and
  `--warn-offset` were being collected into the fact dictionary, so a
  saved file's thresholds silently won and the flag did nothing on a
  replay. Thresholds are policy rather than measurement: they now resolve
  as flag, then whatever the fact file recorded — which is what makes
  `--from-facts` reproduce the run it came from — then the default, and
  are stamped back into the facts either way, so a saved `--json` says
  which line each finding was judged against instead of leaving a reader
  to assume the defaults were in force. Found by testing that the flags
  moved a finding's severity, rather than by testing that they parsed.

## [0.2.1] - 2026-08-16

### Fixed

- **Rewriting a host list did not give the file back as itself.**
  `reachable -i` is the one operation in this package that edits a file
  you already had, and temp-file-plus-rename loses two things unless they
  are carried across. A `0600` inventory came back **`0644`** — a tool run
  to tidy a server list quietly published the name of every box in it. And
  a **symlink was replaced by a regular file**: an inventory pointing into
  a shared checkout lost the link, while the file everyone else reads
  stayed stale, so the edit appeared to work and changed nothing for
  anybody. The target is now resolved before writing, and mode and
  ownership are copied onto the replacement. `netmesh`'s mesh writer got
  the same treatment: a mesh carries hand edits — the `~` ping-only prefix
  is a human's mark — so regenerating it must not widen its mode either.
- **A host printing an error to stdout could become a *column*.** Aligning
  the merged CSV by column name (above, this release) meant every host's
  header joined the merged one — so a host that complained on stdout and
  exited 0 contributed its complaint as a column heading. Version skew is
  a *partial* overlap with the schema; sharing nothing with it is a
  different tool's output, and a single-field header is not a header at
  all. Both are now reported as *not merged, output is not this CSV* and
  left out, while genuine skew still merges. Found by probing the merge
  change from this same release rather than by trusting it.
- **Three bad arguments answered with the wrong thing entirely.** An
  invalid regex to `agree --grep`/`--vgrep`/`--scrub` surfaced as a raw
  traceback from inside the per-host normalizer once the fan-out was
  already underway; it is now refused at startup naming the flag, the
  pattern and the reason. A typo'd `--hosts` path fell through to being a
  *hostname* — a fleet of one bogus host that then failed as
  "unreachable", blaming the network for a typo; nothing with a path
  separator is a valid hostname, so it is refused by name. And
  `during --from-samples` on a CSV with none of the columns a sample
  carries classified every row as "not bound" and printed a confident
  *"this box was not the bottleneck"* from data that measured nothing —
  the clean-report-you-cannot-trust failure; a foreign CSV is now refused
  with the question it raises. A wider sweep in the same pass came back
  healthy: `agree doctor` exits 3 when a host never answered, the
  template round-trip marks only the genuinely new shape as NEW,
  `--recheck-only` restores a recovered host while leaving hand-written
  comments alone, the `--limit` guard refuses on a non-tty, and every
  `--explain` of a bogus rule says "no such rule" with the fix.

## [0.2.0] - 2026-08-16

### Added

- **`agree --fleet-csv`** — the preset for grouping the CSV these tools
  emit, and exactly `--mask-hosts --mask-times`. Every one of them writes
  rows beginning `host,ts`, both per-host by construction, so without them
  no two hosts can agree about anything. A preset rather than a default
  because the normalizations are still disclosed with the result: a reader
  has to be able to see that the host column was masked to get the
  grouping. Contradicting it with `--strict` is refused rather than
  silently resolved.
- **IPv6 host lists in `agree` and `reachable`**, replacing the refusal
  added in the previous change. `::1` bare, `[fe80::1]:2222` bracketed
  when a port is involved, `name=[2001:db8::1]:22` named — validated with
  `inet_pton` where they are written, so `2001:db8::1::2` is refused there
  instead of surfacing later as a connection error naming the wrong cause.
  `ssh` is given the address bare and `scp` bracketed, since `scp` splits
  its argument on the last colon to find the path. `agree hosts` prints
  the bracket form so its output reads back as the same host — without
  that, `fe80::1:2222` round-tripped into a different and entirely valid
  address. The range expander leaves any bracketed group containing a
  colon alone, since `[::1]:2222` would otherwise expand to `::1:2222`.
  `netmesh` still refuses IPv6: its agents bind sockets, echo UDP and walk
  path MTU, so the family reaches far further into it than a host list.
  `reachable` passes `-6` to `ping` for v6 addresses, and treats a ping
  that cannot speak the family as unknown rather than as a down host.

- **`tests/test_compose.sh`** — the claim on the front page, actually run.
  Real tools pushed to fake hosts through real `agree`, asserting that
  hosts group by what is wrong with them, that `--merge-csv` keeps the
  values masking hid, that the diagnostic tools share one CSV header, and
  that a host which never answered is a group rather than a line on stderr.

- **`during`** — a seventh instrument: *what limited this run, and can you
  trust the number?* The others diagnose an instant; this samples a whole
  window and answers what a point-in-time tool structurally cannot.
  - Every sample is classified into **exactly one** state — cpu, one core,
    io, memory, network, throttled, stolen, or not bound — so the shares add
    up and "bound by two things at once" cannot be reported.
  - **"This box was not the bottleneck"** is a first-class finding: nothing
    near a ceiling means the limit was the load generator, the peer, or a
    lock inside the application.
  - **`one core` is its own state.** A serialised benchmark pins one core
    and leaves an eight-core box reading 12% busy, which every whole-box
    average calls idle — and the usual next step is a bigger instance that
    changes nothing.
  - **Trust outranks attribution.** Warmup, an interloping process, a
    falling clock, an exhausted burst balance, steal and instability all
    rank above the bottleneck in the verdict, because a bottleneck
    attributed from an invalid run is a confident wrong answer.
  - The wrapped command's output and exit status pass straight through, so
    `during -- make bench` is a drop-in prefix; its process tree is excluded
    from interloper detection, re-derived every sample so forked workers
    still count as the benchmark. `^C` still prints the report.
  - `--samples` writes the raw tidy series; `--csv` writes findings with
    why-slow's header; `--from-samples` re-runs the whole analysis over a
    saved series, which is how it is tested; `--baseline` compares two runs.

- **`resolve`** — a sixth instrument: *is it DNS, and which resolver is
  wrong?* Queries every configured nameserver directly on the wire rather
  than through the stub, because the stub is what hides the fault.
  - **A dead resolver earlier in the list outranks the latency it causes.**
    A box whose first nameserver is dead resolves everything correctly and
    slowly for ever, and every `dig` against the working server says DNS is
    fine — the fault is invisible to any tool that asks one question.
  - Answers are compared across resolvers to catch split horizon and stale
    caches, **sorted**, so a resolver rotating records round-robin is never
    mistaken for a disagreement.
  - The search-domain cost is measured by walking the list and counting the
    NXDOMAINs, not inferred from `ndots`; `getaddrinfo` is timed alongside,
    and the gap between it and the fastest resolver is the cost of the
    configuration rather than of the network.
  - A local stub (`127.0.0.53`) is named as one, because timing it says
    nothing about the upstreams behind it.
  - DNS packets are built and parsed in-module — no `dig`, standard library
    only. Replies whose id or question does not match are discarded rather
    than counted, and query ids come from `os.urandom`.
  - Thirteen rules, `--csv` with the same header as `why-slow` so `agree
    --merge-csv` stacks them, plus `--rules`, `--explain`, `--facts` and
    `--from-facts`.

### Changed

- **`why-slow`** now runs 30 rules rather than 23. The seven new ones
  measure **ceilings rather than rates**: `CONNTRACK_FULL`,
  `FD_EXHAUSTION`, `PID_EXHAUSTION`, `CGROUP_PIDS`, `EPHEMERAL_PORTS`,
  `ARP_TABLE_FULL`, and `LIMIT_HITS`.
  - A box can be idle and still refusing work. These limits have no
    gradient to watch — they work until abruptly they do not — so they are
    reported as ratios against their ceilings before the wall is reached,
    and an `EVIDENCE` line shows every ratio whether or not a rule fired.
  - `LIMIT_HITS` reads the kernel log for a table that has *already*
    overflowed, and ranks with `OOM_KILLS`: the table has drained since, so
    every ratio measured now looks healthy and only that line survives.
  - The exhaustion rules sit above the network symptoms they cause in the
    verdict precedence — a full conntrack table produces the drops and
    retransmits, so naming the drops would be the same mistake as naming
    the CPU on a swapping box.
  - A healthy box now suggests `resolve` alongside `netmesh` and
    `logtriage`.

### Fixed

- **A counter that reset between snapshots became a negative rate.**
  `why-slow` and `during` compute rates from paired `/proc` reads, and on
  a live box counters go backwards — a container restart, a module
  reload, a wrap. `(b - a) / dt` with `b < a` reported "-99990 pg/s in"
  and CPU percentages past 100. A pair the kernel reset between reads is
  not a measurement: every rate and every CPU component now checks the
  delta's sign, and an inconsistent pair leaves the field blank — the
  first convention on the conventions page, applied to the sampler
  itself. The per-core path already guarded CPU hotplug; the aggregate
  path now matches it.
- **A fleet running mixed tool versions could silently misfile its merged
  CSV.** These tools get scp'd to machines and stay there, so version skew
  across a fleet is the expected state, not the exception — and
  `agree --merge-csv` stacked every host's rows positionally under the
  first host's header. A host running an older copy with a missing column
  produced ragged rows; one with *reordered* columns filed its values
  under the wrong headers with nothing to show for it. Rows are now
  aligned by column name: a value stays under its own column wherever the
  emitting host put it, a column a host does not have is left blank, and
  the skew is reported to stderr with which host lacks or adds what —
  mixed versions are exactly the disagreement this tool exists to
  surface.
- **`resolve --server` took a typo for a dead fleet.** A resolver written
  as a hostname or a malformed address (`999.1.2.3`) was probed anyway
  and reported as *no resolver answered, CRITICAL* — a usage error
  laundered into a finding. Worse, a hostname there would have to be
  resolved by the very stub this tool exists to diagnose. `--server` now
  requires an IP address (v4, v6, bracketed-with-port all fine) and is
  refused at startup with the reason, matching where `agree` and
  `reachable` validate their host tokens.
- **New Year's Eve reversed a syslog file.** Syslog lines carry no year,
  and `logtriage` stamped every one with the file's year — so a log
  crossing midnight on December 31st, read in January, put its December
  lines eleven months into the *future*. The span printed backwards, the
  midnight incident fell into the baseline, and a routine heartbeat
  outranked the actual emergency — inverted triage on exactly the night
  nobody wants it. Two facts pin the year down and both are now used: no
  line can be written after the file's last write, so anything "later"
  than the mtime belongs to the year before; and a half-year jump
  backwards between adjacent lines is a rollover, not time travel. The
  test pins the absolute year as well as the ordering, because the
  relative order can be repaired while every December line still sits in
  the wrong year — each rule was disabled separately to prove the test
  catches its absence.
- **A mangled DNS reply could become an answer instead of an error.** A
  record whose `rdlength` runs past the end of the packet — a broken
  middlebox, a truncating proxy — sliced quietly and handed back a
  one-byte "address", because Python slicing never complains. That bogus
  value then fed the cross-server comparison, which could have reported
  *your nameservers disagree* off corruption. The parser now refuses the
  record. The rest of the parser held up under crafted packets —
  compression-pointer loops, self-referencing pointers, pointers past the
  packet, truncated headers, 5 KB names — all already clean `DNSError`s,
  and a reply that fails to parse keeps the query waiting on its budget
  rather than killing it, so a spoofed or late packet cannot deny the
  real answer.
- **One runaway host could sink a whole `agree` fan-out.** Everything a
  child printed was buffered in memory, so a single box caught in a log
  storm — exactly the kind of box this tool gets pointed at — grew the
  process by the size of whatever it printed, multiplied by `--jobs`:
  200 MB of output cost 593 MB of RSS, before multiplying. Output is now
  read incrementally and cut at `--max-output` (default 16 MB,
  `AGREE_MAX_OUTPUT`); a host past the cap is killed and reported as its
  own finding, not grouped, because a truncated flood agreeing with
  anything means nothing. The reader uses `selectors`, not `select()`,
  so a wide `--jobs` cannot trip the 1024-descriptor ceiling.
- **Timeouts and durations were measured on the wall clock.** `resolve`'s
  query deadlines and latency numbers, `reachable`'s and `agree`'s
  per-host durations, and `netmesh`'s CPU-rate denominator all used
  `time.time()`, so an NTP step mid-run could stretch a timeout, produce
  a negative latency, or corrupt a rate. All measurement clocks are now
  `time.monotonic()`, matching `during`, which already did this
  correctly; wall time remains only in displayed timestamps, where it is
  the point.
- **A disk that filled up was answered with a stack trace.** Every tool
  that writes an output the user names — `--csv`, `--json`,
  `--save-templates`, `--samples`, `--merge-csv`, `netmesh`'s mesh, report
  and hops files — met ENOSPC, a quota, or a typo'd directory with a raw
  traceback, burying the one fact that matters. Each write is now wrapped
  in a guard that says `cannot write <path>: <why>` and exits 2, and
  removes the partial file it leaves behind — an empty CSV that parses is
  worse than a missing one — except when appending, where what was already
  there predates the failure and is still good. stdout is deliberately not
  guarded, so `tool | head` keeps ordinary pipe semantics. The guard is
  duplicated into all seven modules and held identical by the drift check,
  which now compares classes as well as functions. Found by mounting a
  64 KB filesystem and pointing every writer at it; the test stages the
  same failure with a missing directory and a zero file-size ulimit, which
  need no root.
- **`reachable -i` could leave a truncated `.bak` behind.** If the disk
  filled while the backup was being copied, the run stopped correctly and
  the user's file was untouched — but a partial `.bak` stayed, and a
  truncated backup is a trap for whoever restores from it. The failed
  backup is now removed before the tool dies. (`netmesh`'s mesh writer had
  the same gap with its temp file, fixed the same way; `reachable`'s own
  `write_atomic` already cleaned up after itself.)
- **A file saved by Notepad or exported from Excel changed its meaning.**
  Both prepend a UTF-8 byte-order mark, and every reader here glued it to
  the first token. `reachable` probed `<BOM>web01` — a name that cannot
  resolve — and would have commented a live machine out of the user's own
  host file; `agree` fanned out to the same wrong name; `resolve` read a
  healthy box's `resolv.conf` as having **no resolvers at all** and said so
  as CRITICAL; `during --from-samples` saw the CSV's `host` column as
  `<BOM>host` and reported the host as `?`; `logtriage` silently lost the
  first line's timestamp. Every file read now decodes `utf-8-sig` — byte-
  identical to `utf-8` unless the file starts with a BOM, in which case
  the BOM is decoded away — and the two stdin paths strip it explicitly,
  since a pipe can carry it too. Writes still never emit one, so a file
  `reachable` rewrites comes out BOM-free: converging on the plain form is
  the point, the same as its comment markers. CRLF endings, the other
  thing Windows adds, already worked everywhere — the new test pins both
  so neither survival depends on an accident of `.strip()`.
- **One non-ASCII byte anywhere in the input lost the whole run, in all
  seven tools.** The CI failure that prompted this was in the suite rather
  than a tool — the drift check read source with a bare `open()` and died on
  the sparkline characters in `logtriage.py` — but the same assumption was
  in every tool, and a survey under `LC_ALL=C` found three distinct ways it
  broke. `logtriage` crashed on *output*, having read a log fine and then
  failed printing its own sparkline. `reachable`, `during`, `agree` and
  `netmesh` crashed on *input*: a UTF-8 hostname comment, a `make` target
  echoing a typographic quote, one accented word in a log. Worst was
  `resolve`, which crashed nowhere and instead read a perfectly good
  `resolv.conf` as **empty** — reporting "0 resolvers" for a box that had
  one, the failure mode the conventions exist to prevent, and caught only
  because the `NOTHING_CHECKED` guard added earlier refused to call that
  health.

  Every file read, every file write and every subprocess pipe now names
  `utf-8` explicitly rather than taking whatever the locale offers, with
  `errors="replace"` on the way in so an undecodable byte costs one
  character rather than the finding it appeared in. Naming the codec
  matters twice over: `errors="replace"` alone stops the crash but
  substitutes U+FFFD, which is itself unencodable on the way back out, so
  `reachable -o` read a host list correctly, judged it correctly, and then
  died writing it — leaving no output file at all, for a tool whose job is
  editing the user's own file. A comment it does not understand now
  round-trips as the bytes it arrived as. A `_stdio_safe()` helper rewraps
  `stdout`/`stderr` with `backslashreplace` when the locale claims ASCII,
  so a report is never lost to the terminal it is being printed on.
  Reproducing any of this needs `PYTHONCOERCECLOCALE=0 PYTHONUTF8=0` as
  well as `LC_ALL=C`: PEP 538 quietly coerces the C locale to UTF-8 on
  modern Python, which is exactly why none of it showed up until a RHEL 8
  container ran the suite. `_stdio_safe` is now on the verbatim-copy list,
  so the seven copies this fix created are held identical by the check
  added alongside it.
- **Nothing checked that the deliberate duplication had not drifted** —
  the arrangement `shared_tools` exists because of, its README naming *"the
  two copies that once existed drifted apart"* as the reason. The suite now
  compares every pair declared verbatim as code with docstrings stripped,
  so per-tool prose stays local while behaviour cannot diverge, and checks
  that every `canonical copy:` pointer names a file that exists —
  `reachable` still pointed at `scripts/agree.py`, from before this package
  moved to `binnacle/`. Both halves were verified by breaking a copy and a
  pointer on purpose and watching the suite fail.
- **`during`'s provenance comment claimed more than was true.** It named
  `why-slow` as the canonical copy of ten `/proc` readers when five are
  deliberately trimmed — narrower fields, aggregated where `why-slow` keeps
  the parts separate — so a parser fix applied upstream would have been
  pasted into functions that were never the same. The comment now names
  both sets and says which is which.

- **Seven flags existed without appearing in their tool's `--help`**,
  including `--fleet-csv` itself the moment it was added. Each tool's
  `--help` prints its module docstring and the CLI reference is generated
  from the live parsers, but nothing checked that the hand-written
  docstring lists every flag the parser accepts — so a flag could work,
  be documented on the site, and still be invisible to the person holding
  the terminal. `agree --sudo-user/--pull-dir/--keep-remote/--no-trim/
  --no-strip-ansi`, `logtriage --max-template-len` and `during --explain`
  are now written down, and a test enforces it across every tool.
  `netmesh` is exempt by its own wording — its docstring lists "common
  options" and its `help` verb prints every flag of every verb — and the
  test checks that escape hatch actually works.

- **`^C` did not print `during`'s report if the command ignored it.** The
  run blocked in `wait()` until the wrapped command finished, so a
  benchmark that traps `SIGINT` — `make`, a JVM, most test harnesses —
  held the report hostage for as long as it liked, which is the
  twenty-minutes-lost-to-a-keystroke failure the tool's own docstring
  promises to prevent. The command now gets two seconds to exit so its
  real status can still be collected, and is then reported as *still
  running* rather than killed.
- **A command killed by a signal reported a status no shell would.**
  `Popen` gives `-N` for a signalled child, and passing that through hands
  the shell `256 - N` — `254` for a plain `^C`, where running the command
  directly gives `130`. Normalised to `128 + N`, since this is documented
  as a drop-in prefix.
- **An empty fact file read as a clean bill of health.**
  `why-slow --from-facts` on a `{}` document skipped all thirty rules and
  printed *"This box is not slow"* — the clean-report-you-cannot-trust
  failure one step further along: not a run that quietly checked less, but
  one that checked nothing at all and still came back healthy. Both it and
  `resolve` now report `NOTHING_CHECKED`, which carries through the CSV and
  the exit status, so a monitoring wrapper cannot read it as healthy either.
  A fact file that is not a dictionary is refused with a message rather
  than an `AttributeError` traceback.
- **A NaN or an infinity in a `during` sample column was treated as a
  measurement**, quietly distorting every mean and threshold downstream of
  it. Corrupt input now reads as blank, which is what the rest of the
  package means by "not measured". A series with no `host` column printed
  the literal `None` as the hostname; all three rule tools now print `?`
  when the name is missing or null.
- **`during`'s timeline grew without bound.** A ten-minute run at the
  default interval is 600 samples, and one character per sample is a
  600-character line that survives neither a terminal nor a paste into a
  ticket. Bucketed to 60 columns, showing each bucket's peak, with the
  samples-per-column stated so the picture cannot be misread.
- **The "ok" line listing passed rules had no bound either**, and grew as
  rules were added — 175 characters on a healthy box after the seven new
  `why-slow` rules. Wrapped, with a count of the rules not named, in all
  three rule-driven tools. `during`'s rule titles were full sentences where
  the rest of the package uses short noun phrases; shortened to match.
- **`agree` and `reachable` silently destroyed IPv6 host tokens.** A host
  list entry of `::1` parsed as the address `:` on port 1, so every v6
  entry in a list collapsed to the same nonsense host — and `reachable`
  rewrites the file it is given, so it would comment out working machines
  on the strength of a parse bug. Both now refuse IPv6 outright, which is
  what `netmesh` has always done and for the reason its own comment gives.
  `reachable` validates every token **before** it probes or writes
  anything, so a list it cannot understand stops the run rather than
  surfacing halfway through a rewrite.
- **`agree --mask-hosts` could not mask a token that does not start with a
  word character.** The word-boundary fix in the previous change was
  written with `\b`, which is defined against word characters, so
  `\b::1\b` can never match. Replaced with an explicit boundary that also
  refuses to match a fragment of a longer address — `\b10.0.0.9\b` matches
  inside `192.10.0.0.9`, because a dot is a word boundary — while still
  masking a bare name inside its own FQDN, which is the part that differs
  between hosts.
- **`resolve` miscounted a repeated `nameserver` line.** Results are held
  per server, so a duplicated entry left `srv.count` larger than the number
  of results and `NS_ALL_DEAD` could never fire, however dead every
  resolver was. Each distinct server is now probed once, while the timeout
  budget still counts the file as written, because the stub works down it
  in order.
- **`during --exit-code` hid a failed command behind a severity.**
  `during --exit-code -- make bench` returned `10` when `make` exited `7`.
  A command that failed now always wins: there is nothing worth reading in
  a verdict about a run that never completed.

- **`agree --mask-hosts` masked substrings rather than names.** A host
  called `sql` turned `%HOST%` up inside `postgresql`, and a host called `a`
  turned every word containing an *a* into `%HOST%` — corrupting the
  comparison it exists to enable, differently on each host, and so
  manufacturing exactly the spurious groups it was meant to remove. It now
  matches on word boundaries, and leaves single characters alone.
- **`agree --mask-times` did not mask epoch seconds**, which is the one
  timestamp every tool in this package stamps its CSV with. Two hosts
  answering either side of a tick landed in different groups. Narrowed to
  the 2001–2033 range so an ordinary ten-digit number is not silently
  treated as a date.
- **The documented fleet-triage command could not group hosts.**
  `agree script ./why_slow.py --hosts prod.txt --merge-csv triage.csv --
  --csv` was missing `--mask-hosts --mask-times`, and every row begins with
  the machine's own name and an epoch — so every host became its own group
  and the headline result in the README was unobtainable. Corrected
  everywhere it appears, with the reason written down in
  [Composing them](composing.md), and now covered by a test suite that runs
  the real tools through real `agree`.
- **`logtriage --csv /var/log/syslog` analysed nothing.** `--csv` takes an
  optional path, so it swallowed the log and `logtriage` read stdin instead
  — which under `ssh` or a pipeline is empty rather than a terminal, so the
  help-on-no-input guard never fired. The failure now names the actual
  mistake. The same trap in `resolve --csv db01.example.com` is refused
  outright.

## [0.1.0] - 2026-08-15

First release. Five single-file, dependency-free diagnostics, packaged
together because they compose.

### Added

- **`why-slow`** — one-shot Linux box triage. Samples `/proc` twice, adds
  the kernel log, cgroup limits and filesystem fullness, and runs 23 rules
  producing a verdict plus the exact command to run next.
  - Rules are ordered by **cause rather than symptom**: a swapping box also
    looks CPU-busy, so swap thrashing and disk errors outrank CPU saturation
    in the verdict even when the CPU number is larger.
  - Container-aware — inside a cgroup your own limit is checked first and
    the host's numbers are demoted.
  - Every rule is a pure function of a fact dictionary, so `--from-facts`
    reproduces any diagnosis with no machine in that state.
  - `--csv` / `--json`; `--rules` and `--explain` are generated from the
    rule table.
- **`agree`** — fleet consensus runner. Runs a command across hosts over ssh
  and reports which hosts differ from the majority, with a unified diff.
  - A failed, timed-out or unreachable host is **its own group**, never a
    line on stderr.
  - Thirteen ordered normalizations with `--loose` / `--strict` presets; the
    active ones are always printed with the result.
  - `agree script` pushes a tool to the fleet and collects it;
    `--merge-csv` stacks the results into one tidy file.
  - Mutation guard for obviously destructive commands, honest about being a
    typo guard rather than security.
- **`logtriage`** — log triage by masking lines into templates and ranking
  by novelty, severity and burst rather than frequency.
  - Ordered regex masking, chosen over Drain-style clustering so template
    ids are deterministic and a fleet can be compared.
  - Automatic early/late split for novelty, with `--split-at` for "what
    started at 14:20"; multi-line records attach to the line above.
  - Bounded memory with honest reporting of what was evicted.
- **`netmesh`** — idle-network RTT, jitter, loss and path-MTU mesh.
  - UDP echoes between temporary agents: no root, no `CAP_NET_RAW`, and only
    the sender's clock is ever read, so RTT is exact without clock sync.
  - Loss is split into forward and return legs from the receiver's own
    count, distinguishing a sick sender from a sick receiver.
  - Unprivileged path-MTU discovery that confirms each size end to end and
    detects the black hole where small packets echo and large ones vanish.
  - Endpoints that cannot run an agent are reachable via `ping` with a `~`
    prefix, reported separately as reduced fidelity.
  - `selftest` proves the tool works on one machine before a fleet is
    involved.
- **`reachable`** — prunes a server list by pinging and ssh-ing every entry
  and commenting out the failures.
  - **ssh is the gate, ping is the explanation**: a host answering ssh is
    kept even without ping, since ICMP is blocked on plenty of healthy
    networks.
  - Entries it commented out are re-tested and **uncommented when they come
    back**, so the list converges rather than decaying; re-running with no
    change to the fleet produces a byte-identical file.
  - Only lines carrying its own marker are ever managed, so hand-written
    comments are never touched.
- Test suite: 74 checks across five suites, requiring no network and no
  second machine.
- Documentation on Read the Docs, with a CLI reference generated from the
  live argparse parsers so it cannot drift.

### Fixed

Bugs found while writing the test suite, before any release:

- `netmesh` wrote its report with **CRLF** line endings (the `csv` module
  default), leaving a stray carriage return on the last field for every
  shell tool that read it.
- `netmesh` **mis-parsed IPv6 tokens**, splitting an address on its own
  colons into a nonsense address and port; a run would have silently
  measured the wrong thing. Now refused outright.
- `netmesh` doubled a relative `--remote-dir` in two places: the start
  script `cd`s into the directory and then joined it back onto both the
  agent path and `--dir`.
- `netmesh` **discarded everything measured since the last interval** when
  `stop` sent SIGTERM, despite documenting that reports survive it. The
  signal now sets a flag and the loop exits through its normal final write.
- `netmesh` mesh-file errors cited the grid row index while the user is
  editing a file; they now cite the file line.
- `agree` split host specs on commas **before** expanding ranges, so
  `node[1,3]` became `node[1` and `3]`.
- `agree --version` was swallowed by the verb defaulting and printed usage
  instead of the version.
- `reachable` crashed on the restore path because `Result.__slots__` omitted
  the flag it sets. The atomic write meant the host list came through
  untouched rather than half-rewritten.

[0.19.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.18.2...v0.19.0
[0.18.2]: https://github.com/MartinGallagher-code/binnacle/compare/v0.18.1...v0.18.2
[0.18.1]: https://github.com/MartinGallagher-code/binnacle/compare/v0.18.0...v0.18.1
[0.18.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.17.0...v0.18.0
[0.17.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.16.0...v0.17.0
[0.16.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.15.1...v0.16.0
[0.15.1]: https://github.com/MartinGallagher-code/binnacle/compare/v0.15.0...v0.15.1
[0.15.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.13.1...v0.14.0
[0.13.1]: https://github.com/MartinGallagher-code/binnacle/compare/v0.13.0...v0.13.1
[0.13.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.12.1...v0.13.0
[0.12.1]: https://github.com/MartinGallagher-code/binnacle/compare/v0.12.0...v0.12.1
[0.12.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.10.2...v0.11.0
[0.10.2]: https://github.com/MartinGallagher-code/binnacle/compare/v0.10.1...v0.10.2
[0.10.1]: https://github.com/MartinGallagher-code/binnacle/compare/v0.10.0...v0.10.1
[0.10.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.6.0...v0.8.0
[0.6.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.2.1...v0.3.0
[0.2.1]: https://github.com/MartinGallagher-code/binnacle/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/MartinGallagher-code/binnacle/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/MartinGallagher-code/binnacle/releases/tag/v0.1.0
