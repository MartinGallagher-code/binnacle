# Composing them

Each tool is useful alone. The reason to have ten is that they fit
together: four of them produce deterministic CSV, one of them fans things
out across a fleet, and one keeps the host list honest so the fan-out is not
half wasted.

## Fleet-wide triage

The composition that motivates the whole set:

```bash
agree script why-slow --servers prod.txt --fleet-csv --merge-csv triage.csv -- --csv
```

That pushes `why-slow` to every host, runs it, collects the CSV, and groups
the hosts by **what is wrong with them**:

```text
agree -- 50 hosts, 3 groups, 44 agree      [normalized: trim, scrub x1]

  GROUP 1   44 hosts   ok    <- baseline
    host,ts,rule_id,severity,title,detail,fix
    %X%,1786741765,OK,INFO,nothing wrong,no rule fired,

  GROUP 2    4 hosts   ok
    hosts: node31 node47 node52 node53
    +%X%,...,SWAP_THRASH,CRITICAL,swap thrashing,...
    +%X%,...,MEM_EXHAUSTED,CRITICAL,memory exhausted,...

  GROUP 3    2 hosts   unreachable
    hosts: node09 node22
```

*44 healthy, 4 agreeing that they are swapping, 2 unreachable* — in one
command. Nothing else does this, and it works because `why-slow --csv` is
deterministic: two hosts with the same problem emit byte-identical rows, so
they land in the same group.

### Why `--fleet-csv`

The preset is exactly `--mask-hosts --mask-times`. Both are load-bearing,
and leaving either off silently costs you the whole result. The findings
CSV of `why-slow`, `plumb`, `resolve`, `skew`, `during` and `reckon` begins
`host,ts,...`:

- the **host** is different on every machine by construction, so without
  `--mask-hosts` no two hosts can ever agree about anything and each one
  becomes its own group
- the **ts** is epoch seconds, so two hosts answering either side of a tick
  land in different groups for a reason that has nothing to do with what is
  wrong with them

Neither is a column mask. `--mask-hosts` replaces the host's own name, its
first label and its address wherever they stand as whole words in a line,
and `--mask-times` replaces anything shaped like a timestamp, so both do
their work on output that has no such columns too, `logtriage --csv`
among it.

Neither normalization touches `--merge-csv`, which stacks the **raw**
output: the
masking exists only so the comparison sees the findings rather than the
metadata, and the merged artifact keeps the real hostname and the real
timestamp. That is the distinction worth holding on to — masking is applied
to what is *compared*, never to what is *kept*.

Note also that `--csv` takes an optional path, so a positional argument has
to come **before** it: `-- /var/log/syslog --csv`, not `-- --csv
/var/log/syslog`, which would take your log as the output file. Both
`logtriage` and `resolve` now refuse that rather than quietly analysing
nothing.

`triage.csv` holds the merged rows with an `ssh_host` column prepended, so
the detail is there when you want to sort or filter it:

```bash
awk -F, '$5=="CRITICAL"' triage.csv
```

## The same trick for DNS

```bash
agree script resolve --servers prod.txt --fleet-csv -- db01.example.com --csv
```

Hosts get grouped by **what they think a name means**. One rack pointed at a
resolver with a stale zone is one group, and it is a group you would
otherwise meet as intermittent application errors on a third of the fleet.

## The same trick for logs

```bash
agree script logtriage --servers prod.txt --fleet-csv -- /var/log/syslog --csv
```

Hosts get grouped by **which templates they are emitting**. This works for
the same reason: `logtriage` template ids are a hash of the masked shape, so
the same log line produces the same id on every machine.

That is precisely why `logtriage` uses ordered regex masking rather than
Drain-style clustering — see
[why not Drain](tools/logtriage.md#why-not-drain).

## The same trick for the page cache

```bash
agree script plumb --servers prod.txt --fleet-csv -- --csv
```

Hosts get grouped by **whether what they read is what is on their disk**.
After a page-cache advisory this is the question that matters, and the
answer is per host: the box whose `su` was rewritten in memory lands in a
group of its own, named by the rule that caught it, while every box that
merely has the vulnerable module loaded stays with the clean ones.

## The order to reach for them

There is a natural sequence when something is wrong and you do not yet know
what:

```bash
# 1. Is the list I am about to fan out to even real?
reachable prod.txt -i

# 2. What is wrong, and where?
agree script why-slow --servers prod.txt --fleet-csv --merge-csv triage.csv -- --csv

# 3. why-slow says the boxes are fine. Is it DNS?
resolve db01.example.com

# 4. DNS is fine too. Is it the network?
netmesh check web03 db01

# 5. The network is fine too. What changed, and when?
logtriage /var/log/syslog --split-at 14:20

# 0. ...and if two hosts' logs will not line up at step 5, they may not
#    agree about what time it is. This is cheap enough to run first.
skew
```

Each step either finds the problem or rules out a layer. The tools
cross-reference each other in their own output, so the next command is
usually printed for you: `why-slow` on a healthy box suggests `resolve`,
`netmesh` and `logtriage`; `resolve` on healthy DNS suggests `why-slow` and
`netmesh`; and `netmesh` on a healthy network suggests `mx` and
`iperf_orchestrator` for the load question.

## Prune before you fan out

```bash
reachable prod.txt -i && agree --servers prod.txt -- uptime
```

`reachable` is safe to run on a schedule because it converges: hosts it
comments out are re-tested next run and restored when they come back. A
weekly cron keeps the list true, so every fan-out afterwards is measuring
what you think it is.

## Benchmarking rather than firefighting

The tools above answer "what is wrong now". Under a benchmark the question
is different -- what limited the run, and can the number be believed -- and
that is [`during`](tools/during.md), which watches a window rather than an
instant:

```bash
# One box, wrapping the benchmark: its output and exit status pass through
during -- ./benchmark.sh

# The whole fleet, while something else drives the load
agree script during --servers prod.txt --fleet-csv -- --seconds 60 --csv
```

Run it on the **load generator** as well as the target. A generator that
reports `cpu` or `one core` while the target reports `not bound` means the
benchmark measured the generator, which is the most common way a load test
lies -- and neither machine's own numbers say so on their own.

## With the rest of the toolchain

`binnacle` measures an **idle** network and a **single** box's health. When
those come back clean, the question has moved to load, and that is a
different pair of tools -- with `during` watching while they run:

| Question | Tool |
|---|---|
| What does the network do when idle? | `netmesh` |
| How much TCP bandwidth under load? | [`iperf_orchestrator`](https://github.com/MartinGallagher-code/iperf_orchestrator) |
| How many packets per second under load? | [`matrix_orchestrator`](https://github.com/MartinGallagher-code/matrix_orchestrator) |
| What was each box doing while that ran? | `during` |
| Was that what the hardware should do? | `reckon` |
| What will it do at a rate nobody ran? | `reckon --ramp` |
| What did the load do to the latency? | `netmesh run --baseline` |
| Do the boxes agree what time it is? | `skew` |
| Which settings actually matter? | [`doehelper`](https://doehelper.com) |

`netmesh`'s grid CSVs deliberately use the same `src\dst` shape as `mx`'s,
so both open in the same spreadsheet and read the same way: a dark row is a
sick sender, a dark column a sick receiver.

The load tools' own numbers are relative -- to the target the run asked
for, or to the fleet's median -- and a fleet running at half its NICs sits
at 100% of both.  [`reckon`](tools/reckon.md) is the absolute reading: the
same datacenter layout `manifest` reads, with the NIC and uplink speeds
written on it, says what each flow could have had, and the run is graded
against that.  It takes the idle floor from `netmesh` and hands the hosts it
names to `why-slow` and `during`:

```bash
netmesh check --reports idle/ $(cat hosts.txt)
mx run --for 120
reckon floor.dc --mx reports/ --idle idle/ --overlay reckon.tsv \
       --run wed --baseline runs/tue.json   # and what changed since Tuesday
```

Several runs at a rising rate -- one `mx` history stepped with `mx reload`
-- make a ramp, and `reckon --ramp` fits a model to it: where the fabric
stops keeping up, how its p99 grows on the way, and, with `--predict`, what
it will do at a rate the ramp did not run.

## Everything is CSV, and rendering is separate

Every tool emits tidy CSV with `--csv`, and none of them draw anything. That
is a deliberate split: the CSV is the artifact, and it goes to whatever you
normally plot with. It also means the human report can be opinionated
without that opinion contaminating the data.
