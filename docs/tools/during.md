# during

**What limited this run, and can I trust the number?**

Samples the box across a whole window — a benchmark, a load test, a
migration — classifies every sample into exactly one state, and reports
which resource was at its ceiling for the largest share of the run, along
with everything that happened during it that makes the number untrustworthy.

```bash
during -- ./benchmark.sh          # wrap a command; its output and status pass through
during --seconds 120              # watch a window while something else drives load
during --samples run.csv -- make  # keep the raw series for plotting
during --from-samples run.csv     # re-analyse a saved series anywhere
during --baseline yesterday.csv -- ./benchmark.sh
```

## Why the other tools cannot answer this

`why-slow` samples for two seconds and diagnoses an instant. A benchmark is
a window with phases, and three questions about it are invisible to any
point-in-time tool:

- **Attribution over the window.** The bottleneck is the resource at its
  ceiling for the *longest*, not the one with the biggest number when you
  happened to look. A single sample lands in one phase or the other and
  reports whichever it found.
- **Whether the box was the bottleneck at all.** If nothing was near a
  ceiling, the limit was the load generator, the peer, or something
  serialised inside the application — and no amount of hardware here will
  move the number.
- **Whether the number can be believed.** Warmup averaged in with steady
  state, a cron job inside the window, a clock that fell partway through, a
  burst balance that ran out, a neighbour taking steal. Each turns the
  benchmark into a measurement of something else, and each is visible only
  as a change *across* the run.

## What it looks like

```text
during -- node07, 60s window, 60 samples, wrapping benchmark.sh

  VERDICT   Something else was running inside the benchmark window, so the
            result measures both.  Fix that before reading the bottleneck
            below.

  WARN      something else ran     backup took 71% CPU in 18% of the samples
  INFO      what limited the run   io for 68% of the run (waiting on storage)
  INFO      warmup in the average  steady only from 9s, so 15% of the samples are warmup
  ok        cpu clock fell, hypervisor took time, storage throttled (+3)

  TIMELINE  (60 samples, 1.0s apart)
    cpu  ..::=++**###########**###########**#########**####
    core :::==++**##################################**#####
    io   ..::==++*#########################################
    bound .....IIIIIIIIIIIIIIIIIIIIIIIIIIIICCCIIIIIIIIIIIII
    C cpu  1 one core  I io  M mem  N net  T throttled  S stolen  . not bound
              ^ steady from here

  SHARES
    io             68%   waiting on storage
    cpu             7%   at the CPU's ceiling
    not bound      25%   not at any ceiling
```

## One state per sample

Each sample gets exactly **one** state, chosen by precedence. Reporting two
at once would be a non-answer, and the shares would not add up:

| State | The sample looked like |
|---|---|
| `stolen` | ≥ 10% steal — the hypervisor took the time |
| `throttled` | ≥ 20% of scheduling periods throttled by a quota |
| `memory` | paging, or `psi.mem.full` ≥ 10% |
| `io` | `psi.io.full` ≥ 10%, or a device ≥ 85% busy, or iowait ≥ 25% |
| `network` | ≥ 80% of the interface's link rate |
| `cpu` | ≥ 85% busy across the whole box |
| `one core` | a single core ≥ 95% while the box looked idle |
| `not bound` | nothing near a ceiling |

The order is `why-slow`'s argument again: a box that is paging also looks
CPU-busy, and a box whose quota is exhausted looks idle, so causes are
tested before the symptoms they produce.

The device is the busiest whole disk in `/proc/diskstats`, one per sample.
A partition is not counted (`sda1`, `nvme0n1p1`, `mmcblk0p1`: its I/O is its
disk's over again), nor is a device built on other disks (device-mapper,
md RAID: the disks under it are counted), nor a loop, ram or optical
device. `/sys` says which is which where it has the device, and the name
does where it has not, as in a tree read with `--proc-root`.

### `one core` earns its own state

A single-threaded benchmark pins one core and leaves an eight-core box
reading 12% busy. Every whole-box average calls that idle, and the
conclusion — "the machine was not the bottleneck" — is wrong in the most
expensive way, because the next step is usually to buy a bigger instance
that changes nothing. The work is serialised, and that is the finding.

## Trust outranks attribution

The verdict leads with whatever makes the run untrustworthy, and only then
reports the bottleneck:

```text
VERDICT   The CPU slowed down partway through, so this run averages two
          different machines.  Fix that before reading the bottleneck below.
```

A bottleneck attributed from an invalid run is a *confident wrong answer*,
which is worse than no answer — so `SHORT_RUN`, `STEAL`, `INTRUDER`,
`CLOCK_DRIFT`, `BURST_EXHAUSTED` and `UNSTABLE` all rank above `BOUND_BY` in
the verdict, while still appearing as findings in their own right. So does
`WARMUP` when it is a **WARN** — a third or more of the run spent warming
up, so its average is a number the system never held. Below that it is INFO
and stays a footnote under the bottleneck.

## The rules

| Rule | Fires when | Why it matters |
|---|---|---|
| `NOT_BOUND` | ≥ 50% of samples at no ceiling | the limit is off this box entirely |
| `BOUND_BY` | one state holds ≥ 50% of the run | the attribution itself |
| `SHORT_RUN` | < 10 samples | every share below is a coin toss dressed as a percentage |
| `UNSTABLE` | key metric varies ≥ 20% in steady state | the run cannot be compared with itself an hour later |
| `WARMUP` | ≥ 10% of samples before steady state (WARN from 30%) | averaging it in reports a number never sustained |
| `INTRUDER` | a process ≥ 20% CPU in part of the window, the busiest in its samples | the result measures the benchmark *and* it |
| `CLOCK_DRIFT` | clock ≥ 7% lower by the end | the run averages two different machines |
| `BURST_EXHAUSTED` | throughput collapses, utilisation stays pinned | a credit budget ran out, not a busier device |
| `STEAL` | ≥ 3% steal across the run | not repeatable by anyone, including you |
| `SHIFTED` | samples in two or more bound states; one sample in a second state is enough, there is no minimum share | there is no single bottleneck to report, unless the shares it prints say otherwise |
| `BASELINE_DRIFT` | `--baseline` differs by ≥ 10%, or hit a different ceiling | the two runs are different experiments |

## The timeline is a fixed width

One column per sample up to 60, and buckets after that — a ten-minute run at
the default interval is 600 samples, and one character each would be a
600-character line that survives neither a terminal nor a paste into a
ticket. Each column shows the **peak** of its bucket, because a spike a mean
would smooth away is the thing worth seeing, and the header says how many
samples went into a column so a 60-wide picture is not misread as a
60-sample run. The `bound` row shows the state holding the most samples in
each bucket, ties broken by the same precedence the headline attribution
uses — so the picture and the verdict cannot disagree.

## The benchmark is not its own interloper

When a command is wrapped, its entire process tree is excluded from
interloper detection — re-derived every sample, so a benchmark that forks
workers mid-run is still recognised as itself. Without a wrapped command
nothing can be excluded, and the finding says so rather than pretending.

Each sample records **one** process: the busiest outside the benchmark
(`top_comm`, `top_cpu_pct`). That keeps the series one row per sample, and
it is the limit of what `INTRUDER` can see: two interlopers in the same
second show as whichever was busier, and one that is never the busiest in
any sample is not seen at all. A sample in which nothing outside the
benchmark used more than 0.5% of a core records `top_cpu_pct` 0 and no
name; `--no-procs` leaves both blank, and only then does `--all` say no
process was sampled.

A third column, `procs_hidden`, says whether that search could see
everybody: `1` where the `/proc` sampled hid other users' processes (below),
`0` where it did not, blank where nothing looked (`--no-procs`) or the
mount could not be identified. It is carried in every row, so
`--from-samples` reaches the same conclusion as the live run did. A series
written before the column existed has none, and is read as it always was.

## Steady state

Warmup is found by comparing each sample against the median of the run's
second half and taking the first index after which nothing deviates by more
than 20%. The stability figure is then computed over the steady window only.
Both are judged on whichever series the run was actually leaning on — the
busiest core, the disk, the interface — rather than always on the CPU, which
would call every disk-bound run unstable each time the CPU idled.

`--settle S` drops every sample from the first `S` seconds — live, or from a
saved series with `--from-samples`, so a run `WARMUP` flagged can be
re-read without its warmup rather than re-run. The window in the header is
what the samples kept span, first to last, so a series cut down by
`--settle` or by hand reports the window it covers rather than the run it
came from.

## Two grains of CSV

- `--csv` is the **findings**, with the same header as
  [`why-slow`](why-slow.md), so `agree --merge-csv` stacks them and hosts
  group by what limited them.
- `--samples` is the **raw series**, one row per sample, tidy and
  deterministic — the artifact for plotting. Blank means not measured.

`--samples`, `--csv` and `--json` each write to stdout when the path is
left out or is `-`, and to the file named otherwise. The report prints
unless one of them is on stdout: there it would make the document
unreadable, and beside a file it is the only thing on the terminal.

`tcp_retrans_pct` is in the series and no rule reads it. It counts every
TCP connection on the box, not the test's own, so a retransmit rate cannot
be pinned on the benchmark from here; it is recorded to be read beside the
rest of the series.

`--min-severity` and `--quiet` shape the **printout only**. The verdict,
`--csv`, `--json` and `--exit-code` count every finding, so the verdict can
lead with a WARN that `--min-severity critical` keeps out of the list — and
the report then says how many it hid. `--quiet` keeps the verdict, the
findings and what to do next, and drops the rest.

A setting from the environment (`DURING_SECONDS`, `DURING_INTERVAL`,
`DURING_SETTLE`, `DURING_MIN_SEVERITY`, `DURING_EXPECT_MBPS`,
`DURING_RTT_MS`, `DURING_PROC`, `DURING_SYS`) is a default the flag
replaces. One that is not a number, or not one of the values it can take,
is refused by name before anything runs, `--help` included.

```bash
# Every host diagnosed while the fleet is under load, grouped by what bound it
agree script ./during.py --servers prod.txt --fleet-csv -- --seconds 60 --csv
```

## What it needs, and what it guarantees

- **Sampling reads `/proc` and `/sys` only**: no root, no packages, no
  agent, nothing left behind. Nothing is lost without root: the only
  per-process file read is `/proc/<pid>/stat`, which any user can read,
  and no per-process I/O is sampled at all. The one exception is not
  about root as such: where `/proc` is mounted with `hidepid` (`1`, `2` or
  `4`), another user's processes cannot be read by you, or are not listed
  at all. `during` reads how the `/proc` it samples is mounted, and on such
  a mount a run that found nobody is not a pass: `INTRUDER` is reported as
  skipped, with that reason (`--all`, and `skipped` in `--json`). One of
  your own processes that stands out is still a finding.
  Run as root there, or as a user the mount's `gid=` exempts, if the
  interloper matters. What counts as exempt is the kernel's own list: a
  member of the mount's `gid=` group (group 0 when the mount names none),
  a process that can read another user's process, or one holding
  `CAP_SYS_PTRACE` that can read pid 1. Anyone else is told the rule was
  skipped, including the one case where that is more caution than the
  facts need: a `hidepid` mount on which every process really is yours.
- **A fact that could not be measured is blank, never 0**, and any rule
  that needed it is reported as skipped with the reason (`--all` lists
  them).
- **The analysis is a pure function of the sample series**, so
  `--from-samples` reproduces any verdict with no machine in that state —
  which is also how the analysis is tested.

## With the rest of the toolchain

`during` does not generate load; it watches while something else does.

| Question | Tool |
|---|---|
| How much TCP bandwidth under load? | [`iperf_orchestrator`](https://github.com/MartinGallagher-code/iperf_orchestrator) |
| How many packets per second under load? | [`matrix_orchestrator`](https://github.com/MartinGallagher-code/matrix_orchestrator) |
| What was each box doing while that ran? | `during` |
| Which settings actually matter? | [`doehelper`](https://doehelper.com) |

Running it **on the load generator as well as the target** is the habit worth
forming: a generator reporting `cpu` or `one core` while the target reports
`not bound` means the benchmark measured the generator.

## Exit codes

The wrapped command's own status passes through, so `during -- make bench`
fails exactly when `make` does. `--exit-code` opts into severity instead
(`0` ok / `10` warn / `20` critical) — **except when the command failed**,
which always wins: reporting `warn` for a benchmark that never finished
would hide a build failure behind a diagnosis of it, and there is nothing
worth reading in a run that did not complete.

With no command to speak for (`--seconds`), the status is `0` once the
report is made, whatever it found, and `1` when nothing was sampled:
`--settle` at least as long as the window, or a `^C` before the first
sample or inside `--settle`. The message on stderr names the one it was,
and what to change. A wrapped command that left nothing to sample (it
finished before the first sample was due, or inside `--settle`) still
exits with its own status, under the same message.
`--from-samples` with a `--settle` that leaves nothing is a usage error,
`2`.

An `--interval` (or `DURING_INTERVAL`) under 0.02 is a usage error too,
`2`, before anything is run: two snapshots less than 20 ms apart have
counters that have not moved enough to make a rate from, so such a run
could only ever sample nothing. `--from-samples`, `--rules` and
`--explain` measure nothing and do not look at it.

A command killed by a signal reports `128 + N`, the same as a shell would.
`Popen` gives `-N` for those, and passing that through hands the shell
`256 - N` — `254` for a plain `^C`, where running the command directly
would have given `130`.

`^C` finishes the run and prints the report for what was sampled, and does
**not** wait on a command that ignored the signal — losing a twenty-minute
benchmark's diagnosis to an impatient keystroke would be the worst behaviour
this could have, and so would holding the report until a benchmark that
traps `SIGINT` decides to finish. The command is given two seconds to exit
so its real status can be collected, and is then reported as still running
rather than killed: stopping somebody's benchmark uninvited would be
destructive without saying so, and saying so is cheaper.

So a `^C` inside the window does not by itself make the status `130`: the
window ends, the report is made, and the status is what it would have
been (`0`, the command's own, or `--exit-code`'s). `130` is a command that
died of the same `^C`, one still running two seconds after it, or an
interrupt that arrived outside the window, while the report was being
worked out.

A report nobody is reading (`during -- make bench | head -3`) changes
nothing about the command: it has finished by then, and `during` exits with
its status, quietly, `--exit-code` or not. With no command to speak for,
that is 0.

## The receive path

Everything above watches the box as a whole, and a whole-box average is
structurally incapable of showing the one failure a network test lives or
dies on: **a machine that cannot pick packets up fast enough is not busy.**
Its work is in softirq, on one core, and every aggregate number on the page
reports it as almost idle.

So five more facts are sampled, all from procfs and sysfs, no root and no
`ethtool` needed:

| Column | From | What it catches |
|---|---|---|
| `softirq_max_core_pct` | per-CPU `/proc/stat` | receive processing pinned to one core |
| `softnet_drop_per_s` | `/proc/net/softnet_stat` | the kernel backlog overflowing |
| `time_squeeze_per_s` | `/proc/net/softnet_stat` | NAPI polls cut off with work still queued |
| `net_rx_missed_per_s` | `/sys/class/net/*/statistics/` | the card dropping because the ring was full |
| `net_cc`, `net_rmem_max_kb`, `net_numa` | sysctl and sysfs | whether the run could have reached line rate at all |

These are aggregated **worst-of, not mean-of**. A ring that overflowed for
ten seconds of a five-minute run dropped packets, and averaging that toward
zero would report a clean run.

### The cause outranks the state it produced

A box pinned in softirq is *why* the run looks network bound. Reporting
"network" as the verdict sends someone to the switch — the same mistake
`why-slow` refuses to make when it puts swapping ahead of the CPU number
that swapping caused. So a receive-path cause leads the verdict:

```text
  VERDICT   This box could not pick packets up fast enough: receive
            processing saturated a single core while the others idled.
            That is a host limit rather than a network one, and any loss
            or throughput figure from the far end is measuring it.

  CRITICAL  one core pinned in softirq   one core reached 96% softirq while
                                         the box averaged 12% busy
```

Note the second half of that verdict. Packets dropped **on this box** are
losses the network never caused, and every network-side measurement will
blame the path for them.

### Was the number even reachable?

Throughput on a single TCP flow cannot exceed *window ÷ round trip*,
whatever the link can do. A test whose ceiling was the receive buffer
measured the buffer and reports a number the network had no part in — which
is `during`'s existing **trust outranks attribution** rule applied to the
network, so `WINDOW_LIMITED` leads the verdict rather than sitting among the
findings.

The round trip is not measured here — `during` watches one box and a round
trip needs two — so it arrives by flag from whatever did measure it:

```bash
netmesh check web03 db01            # p50 comes out of this
during --rtt-ms 40 -- ./bench.sh    # ...and goes in here
```

Without it the rule **skips and says so**, naming the flag and `netmesh`,
rather than assuming a number. A 10 Gbit link at 40 ms is a 50 MB
bandwidth-delay product, which the finding prints as 48828 KiB (its
figures are bytes divided by 1,024). `net.ipv4.tcp_rmem` is set in bytes,
so the advice gives that figure first, as the number to type: "past
50000000 (48828 KiB)". The common 6 MiB `tcp_rmem` ceiling
(6144 KiB) caps one flow near 1.26 Gbit/s, and a test that reports that as
"what the path can carry" is wrong by a factor of eight.

### Traffic that was not yours

`during` has always checked the CPU equivalent — `INTRUDER`, something else
running inside your window makes the result a measurement of both. The link
was never checked, and it is the easier one to miss: a backup or a
replication stream through the same interface leaves no trace in the
benchmark's own output and is indistinguishable from your own traffic in
every whole-interface number.

```bash
during --expect-mbps 1000 -- ./iperf_orchestrator.sh all
```

Tell it what the test should have been pushing, and the interface total is
checked against it. Like `--rtt-ms`, the fact arrives from outside because
`during` cannot know it, and without the flag the rule **skips and names
it** rather than guessing. It is a trust rule, so it leads the verdict:

```text
  VERDICT   The interface carried substantially more than this test says
            it sent, so the window includes traffic that was not yours and
            the throughput number is a measurement of both.
```

## The other end

A network test has **two** machines in it, and every tool in this package
watches one. The composing guide has told you to run `during` on the load
generator as well as the target since before anything computed it:

> A generator that reports `cpu` or `one core` while the target reports
> `not bound` means the benchmark measured the generator, which is the most
> common way a load test lies — and neither machine's own numbers say so on
> their own.

`--peer-samples` makes that a finding instead of something you notice by
reading two reports side by side:

```bash
# on each end, over the same window
during --seconds 60 --samples target.csv
during --seconds 60 --samples loadgen.csv

# then, from either one
during --from-samples target.csv --peer-samples loadgen.csv
```

```text
  VERDICT   This box was not the bottleneck -- loadgen was, at its cpu
            ceiling. The result describes that machine, and neither end's
            own report could have said so.
```

Both ends go through the same `analyse()`, so the peer's facts are derived
exactly as this run's were. Four rules need both machines:

| Rule | Fires when |
|---|---|
| `PEER_NOT_CONCURRENT` | the two windows did not overlap |
| `PEER_WAS_THE_LIMIT` | this box at no ceiling, the far end at one |
| `NEITHER_END_BOUND` | both idle — the limit is the path or the application |
| `PEER_DROPPED` | the far end's card dropped packets |

`PEER_NOT_CONCURRENT` is a **trust** rule and leads the verdict, because two
windows that never coincided are two experiments and every conclusion below
is drawn from comparing them. It is also the one place two of these tools
meet: two machines that disagree about the time will report windows that did
not overlap when they did, and [`skew`](skew.md) is what tells you that is
what happened.

`NEITHER_END_BOUND` is the finding that most needs two machines. Both ends
with capacity to spare and the number still short means the limit is between
them or inside the application — the path, a lock, or a single flow that
cannot fill the link. No single box's report can reach it.

## See also

- [`why-slow`](why-slow.md) — the same reasoning applied to a single instant
- [`netmesh`](netmesh.md) — when `during` says the run was network bound
- [`agree`](agree.md) — to run this across a fleet
