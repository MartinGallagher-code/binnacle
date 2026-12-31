# netmesh

**Is it the network, and which link is sick?**

Measures round-trip time, jitter, loss and path MTU between machines when
nothing else is running — the idle baseline every other network number needs.

```bash
netmesh check web01 db01                    # one-shot, cleans up after itself
netmesh check web01 web02 db01 --for 60
netmesh selftest                            # prove it works here first
netmesh gen --servers prod.txt              # a mesh file for repeat runs
manifest floor.dc 'room[1]' | netmesh gen --servers -   # or from a pipe
netmesh run --for 300 --grid grids/ --overlay netmesh_overlay.tsv
netmesh paths --compare web03:db01 web01:db01
```

Two hosts and one line is the design centre. The mesh file, the grids and
the layered scale-up all exist, but somebody with two boxes should never
have to see them.

## What it looks like

```text
netmesh summarize -- 5 hosts, 20 measured pairs, reports span 30s
(measured while every agent was running; left out: the first 5s, while the agents started and the last 5s, while they stopped)

  BASELINE   p50 214us across all pairs   worst pair p50 1.9ms
  JITTER     median 11us                  worst pair 640us
  LOSS       0.31% overall  (0.31% forward, 0.00% on the way back)
  PATH MTU   9000 on 18 of 20 pairs; 2 pairs lower; 1 BLACKHOLE

  WORST PAIRS (of 20, by loss, then p99)
    web03 -> db01   p50 1.9ms  p99 8.4ms  jitter 640us  loss 0.9% (fwd 0.9%)
    web03 -> db02   p50 1.8ms  p99 7.9ms  jitter 610us  loss 0.8% (fwd 0.8%)
    db01  -> web03  p50 220us  p99 400us  jitter 14us   loss 0.0%

  ASYMMETRY
    web03 -> db01 is 1.7ms slower than db01 -> web03 (8.0x)
      -- the return path is fine, so look at web03's egress queueing

  PATH MTU
    web03 -> db01  BLACKHOLE above 1500 bytes: small packets get through,
      large ones vanish and nothing reports back.
      Applications hang on big transfers and work fine on small ones.

  WHAT TO DO NEXT
    Every slow pair starts at web03, so this is web03's egress or its first
    hop, not the fabric.  Traffic *into* web03 is fine, which narrows it further.
      netmesh paths --compare web03:db01 web03:db02
    If the paths come back clean, the idle network is not the bottleneck:
      why-slow                       (on the slow host: is it the box?)
      netmesh run --baseline 20 -- CMD  (latency while CMD loads the path)
```

## The gap it fills

`iperf_orchestrator` answers *how much bandwidth under load*.
`matrix_orchestrator` (`mx`) answers *how many packets per second under
load*. Neither says what the network does when it is **idle** — and that is
the baseline both of those numbers have to be read against.

It is also deliberately the cheapest of the three: ten small packets per
second per pair, safe to run on production during an incident.

## How it probes, and why not ICMP

Probes are **UDP echoes between temporary agents**, which is the only
approach that gives all four of these at once:

**No root.** An ordinary unprivileged UDP socket at both ends. Raw ICMP
sockets need root or `CAP_NET_RAW`, which would break the whole
drops-onto-any-host promise. Linux's unprivileged `IPPROTO_ICMP` datagram
socket exists but needs `net.ipv4.ping_group_range` to cover your gid, which
is untrue on most distributions by default — a coin flip, not a design.

**Exact RTT with no clock synchronisation.** The sender writes its own
`time.monotonic()` into the packet and the responder echoes it back
untouched, so **only one clock is ever read**. No PTP, no NTP assumptions.

**Loss split into forward and return legs.** The responder counts what
actually arrived, independently. That is the difference between a sick
sender and a sick receiver, and it is simply not available from `ping`.

**It is sorted as application traffic is.** A `ping` to a host is forwarded
in the data plane like any other packet: only a ping addressed to a router
itself is answered by that router's control plane, which rate-limits and
deprioritises it. What sets ICMP apart on the way through is that it has no
ports. A device that sorts traffic by port (a queueing policy, a rate
limiter, a firewall, the hash that picks a LAG or ECMP member) may queue,
limit, drop or route it by a rule of its own, so `ping` can describe a path
that application traffic is not getting. A UDP probe has ports, and is
sorted as a UDP flow is.

### One-way delay is deliberately not reported

Without PTP-grade synchronisation, the offset between two clocks is
milliseconds and would swamp the microsecond differences that would make
one-way delay interesting. Reporting it would mean reporting a number that
is not true.

Instead both directions are measured as **separate round trips** — RTT(A→B)
timed by A, RTT(B→A) timed by B — each individually sync-free, and the two
are compared. Asymmetric routing and one-sided queueing show up clearly in
that comparison, and every number quoted is one that is actually true.

## Endpoints you cannot deploy to

A VIP, an appliance, a router, a customer address — anything you have no ssh
to. Prefix the host token with `~` and the agents reach it with `ping`
instead:

```text
src\dst,web01=10.0.0.11,db01=10.0.0.21,~gw=10.0.0.1
```

Those rows are **segregated in the report** under
`ONE-SIDED (ping only -- no receiver-side truth)` and marked `probe=ping`,
because they carry materially less:

| | agent pairs | ping-only |
|---|---|---|
| RTT p50 / p99 | full histogram | avg/max/mdev only |
| jitter | per-packet | mdev approximation |
| forward/return loss split | yes | no |
| path-MTU confirmation | yes | unsupported |
| reverse direction | yes | no |

Refusing to measure such endpoints would make the tool useless in half of
real incidents; quietly mixing their numbers in with the real ones would be
worse.

## Path MTU without root

An ordinary UDP socket with `IP_MTU_DISCOVER = IP_PMTUDISC_DO`, binary
searching the payload size, where a size counts as success **only when the
peer's echo comes back**. The kernel's own `IP_MTU` is recorded as a hint
and never as the answer — it reports a cache that can be stale or optimistic.

Four outcomes:

`confirmed`
: the search converged with an end-to-end echo

`blackhole`
: small sizes echo, large ones vanish, and **no `EMSGSIZE` came back** — a
  middlebox is dropping oversize packets *and* eating the ICMP that would
  have told the kernel. This is the classic "small requests work, large
  transfers hang" bug, and catching it justifies the whole feature.

`cached`
: the kernel already knew a smaller PMTU and the search was cut short

`unsupported`
: not Linux, or the socket option was refused — no PMTU columns are written
  at all, rather than a fabricated value

## Output

`reports/<host>.csv`, tidy long format, one row per peer per direction per
interval:

```text
ts,host,dir,peer,probe,size,target_pps,sent,recv,loss_pct,
rtt_min_us,rtt_avg_us,rtt_p50_us,rtt_p99_us,rtt_max_us,jitter_us,
path_mtu,mtu_state,agent_cpu_pct,note,rx_usecs,flow,
reply_ttl,ttl_hops,hop_ttl,hop_addr,seq_min,seq_max
```

`dir` is `tx` (this host probed peer), `rx` (this host answered peer) or
`host` (totals). With `--hops` on, `dir` is also `hop`: one row per timed
hop, with `hop_ttl` its position in the path and `hop_addr` the router that
answered (see [Where along the path did it
queue?](#where-along-the-path-did-it-queue)). `flow` is blank on every row except the per-source-port
breakdown described under [Which path did it take?](#which-path-did-it-take);
a row carrying one is part of the row above it, never an addition to it.
`reply_ttl` and `ttl_hops` are the hop count replies came back over and how
often it moved, described under [Did the path hold
still?](#did-the-path-hold-still). Percentiles come from a constant-memory
quarter-octave histogram — about 20% wide, which is ample to tell 200 µs
from 8 ms.

Every probe an agent sends a peer carries a sequence number, counted from
0 at the agent's start. `seq_min` and `seq_max` are the lowest and highest
the row's interval sent (on a `tx` row) or received (on an `rx` row), blank
when there were none. They are how `summarize` lines the hosts' reports up
without reading their clocks; see [What summarize
computes](#what-summarize-computes).

**A blank cell means "not measured", never zero.** A pair whose replies
dried up writes no RTT at all, because averaging blanks in as zeroes would
flatter the baseline — the one thing a baseline tool must not do.

`agent_cpu_pct` is the agent's own CPU as a share of one core. When it
approaches 100 you are measuring the tool rather than the network, and the
summary says so.

### Grids

`--grid DIR` writes N×N grids in the mesh's own shape — `rtt_p50`,
`rtt_p99`, `jitter`, `loss`, `mtu` and `asym` — matching `mx`'s grid layout,
so both tools' grids open in the same spreadsheet and read the same way:

> **A dark row is a host whose probes go out badly; a dark column is a host
> that receives badly.**

`asym_grid.csv` holds `rtt_p50(s→d) − rtt_p50(d→s)` in signed microseconds
and is antisymmetric by construction, so a positive band across one row is
that host's outbound path being slower than its inbound.

### The floor plan

`--overlay FILE` (on `summarize`, `run` and `check`; `NETMESH_OVERLAY`)
writes the [Datacenter Layout Viewer](https://github.com/MartinGallagher-code/datacenter_visualization)'s
results format, the one `iperf-orchestrator export-overlay`, `mx export`,
`tx export` and `reckon --overlay` write, so a mesh's latency paints on the
floor plan beside their throughput. Every test is named `netmesh_`:

| Overlay | Per | What it shows |
|---|---|---|
| `netmesh_rtt_p50_out`, `_in` | host | median round trip to its peers, and from them (us) |
| `netmesh_rtt_p99_out` | host | worst p99 round trip to a peer (us) |
| `netmesh_jitter_out` | host | median jitter to its peers (us) |
| `netmesh_loss_out`, `_in` | host | probes lost to its peers, and from them (%) |
| `netmesh_path_mtu` | host | smallest path MTU to a peer (bytes) |
| `netmesh_peer_rtt_p50`, `netmesh_peer_loss` | pair | on the source, with `peer=` the destination |

`--overlay-run LABEL` tags every sample `run=LABEL`, so an idle run and a
loaded one can share a file.

## What summarize computes

- **Only the span every agent was running.** `start` and `stop` reach the
  hosts over ssh, `--jobs` at a time, and `run --for` agents each stop
  `--for` seconds after their own start, so a fleet comes up and goes
  down over seconds. A probe to a peer not yet up, or already gone, is
  sent and never answered, and the peer — not running — writes no row to
  say it never arrived: counted, those seconds read as forward loss on a
  network that lost nothing. One agent of three starting one interval
  late and stopping one early read as 5.88% loss over a clean minute, and
  the diagnosis blamed its NIC. The summary is made of each host's report
  intervals that began after the last agent of the fleet's start was up
  and ended before the first agent of its stop went down, and says what
  it left out under the header: the most any host left out, each counted
  on its own clock. A host 15 s or more (three report intervals, if
  longer) apart from the rest is not the fleet starting or stopping: it
  came late, or died, and the loss to it stays in.
- **The window is placed by the probes, not the clocks.** A probe that
  host A sent in its interval *i* and host B counted in its interval *j*
  ties those two intervals together, wherever either clock says they
  were. Each row's `seq_min` and `seq_max` say which probes it covers,
  and the probes go out evenly paced, so every tie says how far apart the
  two hosts' runs are, to within a fraction of an interval; the median of
  every tie between two hosts is taken. Each host's intervals are then
  counted from its own start — their length is the number of probes they
  sent at the pair's rate, so not even a host's own clock is read for it
  — and every other agent's start and stop are placed on that run. A
  stamp is compared only with the stamp of the row before it on the same
  host, to tell one interval from the next. So a clock that is out, by a
  minute or by a day, or stepped mid-run, leaves the window where it was,
  and the same run gives the same loss figures whatever the clocks say.
  An agent's own first interval is never counted: the reply to an
  interval's last probe lands in the next one, and a window opening on an
  agent's first interval would read a lossless pair a probe short.
- **Where the window cannot be placed, the summary says so** rather than
  counting what it cannot place as loss. A host none of whose intervals
  had every agent running (it started late in a short run, say) is left
  out — `Nothing from HOST is counted` — and its pairs get no
  forward/return split. A run too short for any interval to have every
  agent running counts every row, start and stop included, and says
  `Every row is counted`; run for longer, or with a shorter `--interval`.
  Reports from an agent that predates the sequence columns are cut by each
  host's clock, as before, and the summary says the window was placed by
  the clocks and points at [`skew`](skew.md).
- **The forward/return split compares the same seconds.** Each agent
  writes on its own clock, so the receiver's rows and the sender's are up
  to an interval apart; summed across a window they compared different
  seconds. Rows are matched one for one, nearest stamp first, and only
  matched intervals enter the split — plus any interval in which the
  receiver was not running at all, which is forward loss as plainly as
  anything is. A host's first and last rows border the time it was not
  running, and stay out of the split.
- **The split and the loaded window read each host's wall clock.** RTT
  never does — one clock times each probe — and the window above does not.
  But every report row is stamped with the time on the host that wrote it,
  and the forward/return split and `run`'s loaded window (`--load-split`,
  from the controller's clock) line those stamps up. Hosts whose clocks
  differ by less than a report interval line up as they should. Further
  apart, the split matches the wrong seconds: a host a minute ahead read as
  32% forward loss on a network that lost nothing. A split that says the
  far end received more than came back for less than was sent — which only
  disagreeing clocks produce — is withheld for that pair and the report
  says so, pointing at [`skew`](skew.md). The loaded window is not
  checked, so run `skew` first on a fleet whose clocks you do not trust.
- **`reports span`** in the header is the longest any one host's report
  runs, from its first stamp to its last: from one host's first stamp to
  another's last would add however far apart their clocks are.
- **`QUEUE AT HOP`** — with `--hops`, the first hop whose own delay rose
  under load: the buffer that filled, rather than the pair that felt it.
- **`PATH CHANGED`** — replies for a pair came back over more than one hop
  count, so the window spans more than one path and its average is an
  average of two experiments. A trust rule, not a performance one.
- The headline is the **median of pair p50s**, not a mean of means, so one
  sick pair neither moves the headline nor hides inside it. Worst-pair
  figures get their own columns.
- The diagnosis is computed, not canned. Three rules: slow pairs sharing a
  source → that host's egress; sharing a destination → its ingress;
  every slow pair crossing between the same two groups while the pairs
  inside each are fine → the path between them. A group is the /24 of the
  IPv4 address the mesh gives each host, so the third rule needs a mesh
  and IPv4 addresses; without them it says only what the first two can.
- **WORST PAIRS** ranks by loss first, then by p99 (by the average where a
  pair has no p99): a pair losing probes is worse than a slow one that
  loses none, whatever its p99.
- Asymmetry is flagged past `max(--asym-us, --asym-pct × min(both))`,
  defaulting to 50 µs / 30%. Both are flags because a WAN mesh and a rack
  mesh need different ones.
- **A clean run says so plainly** — `the network is not your problem` —
  because no output reads like breakage. It then points at `why-slow` for
  the host and `netmesh run` for what load does to the path: only tools
  that are here.
- **`--json`** prints the summary as JSON and nothing else on stdout; the
  human report and progress go to stderr, so `--json > s.json` keeps both.
  `window` says what the figures are of: `first_row_ts` and `last_row_ts`,
  the stamps of the first and last rows counted; `left_out_start_s` and
  `left_out_stop_s`, the most any host left out; `placed_by`, `sequence`
  or `clock`; `hosts`, the same for each host on its own clock (`null` for
  a host with nothing counted); and `hosts_left_out`. It is `null` when
  every row was counted. `window_notes` holds the summary's sentences
  about where the window could not be placed as it should be, `[]` when
  there are none.

## Verbs

| Verb | What it does |
|---|---|
| `check HOST...` | the headline: gen → deploy → probe → summarize → clean |
| `gen` | write `mesh.csv` for repeatable runs; `--servers -` reads stdin, and ranges such as `node[01-04]` are expanded ([the host list `gen` reads](#the-host-list-gen-reads)) |
| `start` / `stop` | deploy and run agents / stop them, keeping reports |
| `status` | one line per host: the live ticker — what the agent is probing, how often, and for how long — or `NOT-RUNNING` |
| `summarize` | collect and diagnose; `--grid DIR` for the N×N CSVs, `--overlay FILE` for the floor plan |
| `clean` | stop and remove every trace |
| `run --for N` | start, hold, summarize, stop |
| `collect` / `logs` | fetch reports or agent logs without analysing |
| `paths` | trace the route for sick pairs; `--compare` for divergence |
| `doctor` | ssh, the remote python, ping, tracepath, fd limits, and whether `--remote-dir` can be used |
| `selftest` | two agents on loopback: no ssh, no second host, no privileges |

`selftest` fails when a pair gets no replies, when its RTT is not one
loopback could have, or when it loses more than 5% of its probes. It judges
what `summarize` does, the report intervals both agents were running for, and
says what it left out: one agent is always up a moment before the other, and
the probes it sent into that moment are not loss. A run too short to have
such an interval, a second or two, counts every probe, and says so when it
fails.

`--dry-run` prints every ssh and scp command a verb would run, one per line
under the host it is for, and runs none of them. `start`, `check` and `run`
then say that no agent was started rather than counting agents that are not
running, and `check` does not wait out its `--for`.

### paths --compare

The genuinely useful hop analysis is **divergence**: when `a→b` is sick and
`a→c` is healthy, print the two hop lists side by side and mark the first
hop where they differ. That hop is where to look.

The two pairs must share a source or a destination. From one source, the
routes are lined up from the first hop, and each route's own destination is
left out: two routes to different hosts always differ at the last hop, and
that is the hosts, not the path. Into one destination, they are lined up
from the end, where they join. Hop counts count each hop once — tracepath
prints its first hop twice — and a hop that did not answer (`*`) is never
the difference.

### Which NIC: --bind

`start`, `run` and `agent` take `--bind` as `mx` and `iperf-orchestrator`
do: an interface name (`data`, `eth1`) or part of an address (`10.20.`),
matched against each host's own `ip -o -4 addr show`, or a whole IPv4
address taken as it is. For a fleet reached over a management NIC whose
probes should ride another:

```bash
netmesh run --mesh mesh.csv --for 60 --bind data
```

`start` looks the pattern up on every host before anything starts, and
stops naming any host where it matches nothing. Each host then gets a mesh
that names its peers by their matching addresses: binding a socket picks
the address probes leave from, not the route to a peer's management
address, so the peers' addresses have to change too. The mesh on disk
keeps the addresses ssh reaches the hosts at. An agent started by hand
whose `--bind` is not the address its mesh gives peers for it is refused,
since every probe would arrive where nothing is listening.

### The host list gen reads

`gen` and `check` take `[~]name[=addr[:port]]` tokens and expand ranges as
[`agree`](agree.md#host-lists), [`reachable`](reachable.md) and
[`dredge`](dredge.md) do: `node[01-24]`, `node[1,3,5-8]`,
`rack[a-c]-node[01-04]`, and `rack[a01-a04]` where both ends carry the same
letters. A range on both sides of the `=` pairs up in order,
`node[1-2]=10.0.0.[1-2]`, and sides that come to different counts are
refused in the sentence the other three use. Brackets that do not pair,
`node[1-2]=10.0.0.[1-2`, are refused by name, and so are brackets with
nothing between them, `node[]`. All of these exit 2 before anything is
written, as does a host listed twice.

One token is read differently here, on purpose. A range in the name alone,
`vip[1-2]=10.20.1.9`, is every name at the one address to the other three
tools: two names for one machine, each asked in turn. `gen` refuses it:

```text
netmesh: range in 'vip[1-2]=10.20.1.9' gives 2 names and 1 address: one address is one member of the mesh, so each name needs its own (node[1-2]=10.0.0.[1-2])
```

One address is one member of the mesh. Two names at it would be one machine
probing itself, and the grid would report that as a link between two hosts.
So a list written for `agree` that names one address twice has to give each
name its own address before `gen` will take it.

## The mesh file

Same grammar as `mx`'s `matrix.csv`, so anyone who knows one knows the
other:

```text
# netmesh mesh v1 -- rows probe, columns answer, cells are probes/sec
# size=64 port=5310 pmtu=1 mtu_ceiling=9000 pmtu_every=300
src\dst,web01=10.0.0.11,db01=10.0.0.21,~gw=10.0.0.1
web01=10.0.0.11,,10,10
db01=10.0.0.21,10,,10
~gw=10.0.0.1,,,
```

`netmesh check` writes one into a temp directory, uses it and deletes it.
`--keep-mesh PATH` graduates a one-shot into a repeatable run.

Addresses may be names: each agent resolves its peers **once at start**,
on its own box, and uses the numeric form from then on — replies are
attributed by source address, so the resolution has to happen where the
packets are. A name that does not resolve on the agent's box is a visible
per-row note (`cannot resolve ...`) with nothing sent, never silence.

## Exit status

| Code | Meaning |
|---|---|
| `0` | the verb did what it was asked on every host |
| `1` | it did not: a host that could not be reached, deployed to, collected from, stopped or cleaned, reports with nothing in them, or a `selftest` that failed |
| `2` | usage error, or a mesh file that cannot be used |
| `129` | `selftest`, `check` or `run` ended by SIGHUP |
| `130` | interrupted (Ctrl-C) |
| `143` | `selftest`, `check` or `run` ended by SIGTERM |

A summary that names sick links still exits 0: the report is the answer,
and the status says only whether netmesh could do what it was asked.

An interrupt is not the same thing to every verb. `selftest` stops the two
agents it started, removes its temporary directory and exits 130. `check`
and `run`, interrupted while they are probing, finish rather than abandon
the run: `check` prints `interrupted` and cleans every host; `run` prints
`interrupted -- summarizing what we have`, stops the command it was given
after `--` if that is still running, summarizes what was measured and stops
the agents. Each then exits 0 or 1 by the table above, not 130, so a script
cannot tell a `check` or `run` that was cut short from one that ran its
full `--for` by the status alone. A `run` interrupted before any agent has
written its first interval has nothing to summarize: it says so, stops the
agents and exits 1.

Interrupted earlier, while they are still deploying to the hosts or
starting the agents, both tidy up and then exit 130. `check` cleans the
hosts it had reached, exactly as it does at its end, and removes its
temporary mesh from this machine. `run` prints `interrupted -- stopping the
agents already started` and stops them; the directories stay on the hosts,
as they do after any `run`. Either waits first for the ssh and scp commands
it was in the middle of, so that it knows what they did. What can still be
left is a directory on a host whose ssh was itself cut off part way, which
a Ctrl-C at a terminal can do, since it reaches ssh as well: run the same
`check` again, which uses that directory and removes it at its end, or
write the mesh `check` no longer has and clean with it:

```bash
netmesh gen HOST HOST... --mesh /tmp/mesh.csv
netmesh clean --mesh /tmp/mesh.csv        # with the --remote-dir, --user and
                                          # --include-self the check was given
```

A second interrupt, while either verb is tidying up, ends it at once with
status 130 and nothing more stopped; `netmesh clean` is what puts that
right too.

SIGTERM, which is what `timeout`, `kill` and most supervisors send, is an
interrupt to `selftest`, `check` and `run`: each does exactly what it does
about a Ctrl-C, says `terminated` where it would have said `interrupted`,
and where that ends in 130 exits 143 instead. SIGHUP, which a closed
terminal or a dropped ssh session sends, is treated the same way: `hung up`
and 129. With the terminal gone there is nowhere to print to, and the hosts
are tidied all the same. A SIGHUP that was being ignored when netmesh
started stays ignored, so `nohup netmesh run ...` outlives its terminal as
it was asked to. The other verbs start nothing of their own to stop and are
simply ended by either signal.

Standard output closed while a verb is at work
(`netmesh check a b | head -3`) stops it as a Ctrl-C does, without a word,
there being nobody left to say it to: `check` cleans its hosts, `run` stops
its command and its agents, any other verb ends where it had got to, and
the exit status is 0.

The command after `--` is stopped with SIGTERM, and with SIGKILL five
seconds later if it has not gone; so is every process descended from it,
which netmesh finds in `/proc` before it stops the command, so a script
given as the command does not leave the load it started running. Two things
escape that: a process that had already lost its parent by then (a job a
script put in the background, when a terminal's Ctrl-C has ended the script
first, or one that made itself a daemon), and anything at all on a system
with no `/proc`, where the command alone is stopped. The command is started
as it always was, in netmesh's own process group and at its terminal, so a
Ctrl-C typed there reaches it directly and a `sudo` or `ssh` in it can
still ask for a password. The SIGTERM follows the interrupt at once: a
command that prints a summary of its own when interrupted has to do it on
SIGTERM as well.

## Leaves nothing behind

No package, no daemon, no dotdir, no sysctl. The agent is the tool's own
file, copied by scp and run from a working directory that `clean` removes —
`check` does that automatically.

`clean` removes only a directory netmesh made. `start` makes
`--remote-dir` (`/var/tmp/netmesh` by default) and writes a
`.netmesh-owned` file into it, holding the deploy's id, the moment it
exists; a later `start` uses a directory holding that mark again. A
directory that is already there without it — `~/bin`, `/var/tmp`, anything
with someone's files in it — is refused before a file is copied, and no
agent is started there. `clean` checks on the host that the path is not
`/`, `.` or empty and holds no `..`, that it is a real directory and not a
symlink, and that it holds the mark, a plain file holding a netmesh id; it
stops the agent either way, and removes the directory only when every check
holds. A refusal names the host and the reason, and `clean` exits 1.

With `--include-self` the hosts that are this machine each get a directory
of their own one level below `--remote-dir`, named after the host, since
several of them may be the same machine. `clean` removes those, and then
`--remote-dir` itself if a deploy of netmesh's made it and nothing else is
left in it. One that was there before netmesh came, or that holds anything
else by then, is left as it is. Directories above `--remote-dir` that had
to be made to hold it are left as well, here and on the hosts.

A directory left by a netmesh from before these marks (0.9.0 and earlier
— `run` leaves one on every host) has no mark, so `start` and `clean` both
refuse it once, with a message saying so. Look in it, and remove it by hand
if it is netmesh's. It needs no root, no `CAP_NET_RAW`, no
installed packages, and no inbound port beyond ssh and the agents' own UDP
port (`--port`, 5310 by default).
`stop` sends SIGTERM, and the agent flushes its current interval before
exiting rather than discarding everything measured since the last one.

A host that cannot be reached is **reported, not fatal**: the rest of the
mesh still measures. And every run is reproducible from `mesh.csv` alone.

### When the number is the card's timer

Receive interrupt coalescing (`rx-usecs`) is the one setting that can make
`netmesh`'s own answer wrong with nothing looking wrong. A card told to wait
200 µs before raising an interrupt **cannot report a round trip faster than
that**, so a p50 near the timer is a measurement of the timer:

```text
  MEASUREMENT   rx-usecs is 200us on web03 and its fastest pair p50 is
                210us, so that number is the card's coalescing timer
                rather than the path. `ethtool -C <iface> rx-usecs 0` on
                web03 before reading latency from this run -- and put it
                back afterwards, since coalescing is there to buy
                throughput.
```

This is the *say what was done to the data* convention turned on the
instrument itself, the same way `agree` discloses its normalizations and
ping-only rows are marked `probe=ping`.

The agent reads it once at start — it is a setting, not a measurement, and
shelling out every interval would cost a subprocess a second for a number
that does not move — and records it on its own `host` row as `rx_usecs`.
There is no sysfs for it, so `ethtool` is required; where `ethtool` is
absent the value is **blank and the note is simply absent**, rather than
being taken as "coalescing is off". The note only appears when the timer is
at least half the fastest measured p50, so it stays quiet on healthy runs.

## Which path did it take?

Every probe so far uses one source port, so it presents one 5-tuple to the
fabric and takes **one path** through any LAG or ECMP bundle. If a bundle
has four members and one of them is sick, a test either hashes onto it or
does not, and which one is luck.

That is the classic fault that will not reproduce. Some flows slow, most
fine, every retest disagreeing with the last — and the switch counters look
healthy, because three of the four members are.

`--flows N` sweeps the source port across `N` buckets and keeps each one's
results apart:

```bash
netmesh check web03 db01 --flows 8 --pps 80
```

```text
  PATH SPREAD  source-port buckets per pair, widest spread first

    web03 -> db01          8 flows  median p50 142us  slowest :40008 4.1ms (28.9x)  loss 3.20%
    web01 -> db01          8 flows  median p50 138us  slowest :40003 145us (1.1x)

    One path through the fabric is 28.9x slower than the rest on web03 ->
    db01: source port 40008 sees p50 4.1ms where the median flow sees
    142us. Same pair, same interval, same probe -- only the 5-tuple
    differs, so what differs is which member of a LAG or ECMP bundle the
    traffic hashes onto.
```

The reference is the **median** bucket rather than the fastest: with one
sick member out of eight the median is a healthy one, so the ratio says how
much worse that member is than the fabric's normal. `--flow-factor` moves
the line (default 3×).

Three is not timid. Two buckets of the *same* healthy loopback, 30 replies
each on a busy machine, came out 1.9× apart in testing — per-bucket p50s
are noisier than whole-pair p50s because each one rests on a fraction of
the samples. A finding at 2× would be that noise. Lower the factor only
alongside a longer run or a higher rate, so the buckets it compares are
built from enough replies to mean it.

### The rate is split, not multiplied

The buckets take turns within the rate you asked for. Eight flows at
`--pps 80` is eight buckets of 10/s, not 640 packets a second — a
measurement tool that multiplied its own load by eight when you asked it to
look harder would be causing the congestion it then reported.

The cost is per-bucket sample count, and it is why this is opt-in rather
than the default. A bucket needs 30 replies before its p50 is compared at
all; below that it is reported as thin rather than ranked, because saying
nothing would read as "the flows agree". Raise `--pps` or `--for` when the
report says so.

### One socket per bucket, not per pair

The 5-tuple already differs per peer in the destination address, so the
source port is the only part that has to vary. Eight buckets cost eight
sockets on the agent whatever the size of the mesh.

The ports are ephemeral, so they differ between runs. That is the honest
behaviour: what is sick is a member of the bundle, not a port number. The
port a bucket got is stable for the length of the run and recorded on every
row, so a finding can still be lined up against a switch's per-member
counters while the run is fresh.

### It composes with the baseline

With `--baseline`, a sick member gets split the same way everything else
does. A member that is slow idle *and* loaded is faulty — a bad optic, a
duplex mismatch, a dirty fibre. One that is only slow under load is not
broken at all: it is carrying more than its share, which is what an uneven
hash does to an otherwise healthy bundle. The two want different things
done about them, so they are reported as different findings.

## Did the path hold still?

`--flows` answers *which* path a probe took. This answers a different
question: whether the path a pair was measured over was the **same path
throughout**.

An ECMP rehash or a route flap partway through a run means the two halves
of a window went over different physical links. The window is still
reported as one measurement, so its average is an average of two
experiments — and the p50 belongs to neither.

Every reply carries the hop count it survived, in its IP TTL. `netmesh`
records it, and a change in it means the route moved:

```text
  PATH CHANGED  replies came back over more than one hop count

    b -> a                   TTL 58                 2 change(s)
    a -> b                   TTL 58, 60             1 change(s)
```

Two ways it is seen, and they are the same finding. A TTL that differs
**between** intervals is a route that moved during the run. One that
changed **within** an interval is counted by the agent as it happens, in
the `ttl_hops` column, because by report time the interval has already been
averaged.

**This is a trust rule, not a performance one.** Nothing in it says the
path got worse — `PATH CHANGED` says the numbers above it describe more
than one path, so read that pair per interval before believing its p50.
It is shaped like [`during`](during.md)'s `PEER_NOT_CONCURRENT`: a finding
about whether a measurement means what it appears to.

It needs no traceroute and no root — just `IP_RECVTTL` on the socket. Where
the platform does not have it, both columns are blank and the rule skips,
because blank means *not measured* and is not the same as *the route held*.

The TTL is read on **every** socket, including each `--flows` bucket. They
are the receive path too, and reading it off the main socket alone would
record the hop count for one probe in N and report it as the path.

## Latency under load

`netmesh` measures an **idle** network. `iperf_orchestrator` measures TCP
bandwidth and `matrix_orchestrator` measures packets per second, both under
load. Nothing measured **what the load did to the latency** — and that is
the number everything else sharing the path actually experiences.

```bash
netmesh run --mesh mesh.txt --baseline 20 -- ./iperf_orchestrator.sh all
```

Probe idle for twenty seconds, note the split, then keep probing while the
load runs. The report gains a section comparing the two windows:

```text
  UNDER LOAD   idle -> loaded, split at 14:22:31, load ended 14:23:40
               (intervals spanning either edge, and any after the end, are on neither side)

    web03 -> db01     p50    139us -> 8.4ms    (60x)   p99    210us -> 42.1ms  (200x)

    Latency under load rose 200x on web03 -> db01: p99 210us idle, 42.1ms
    loaded. That is the queue in front of the bottleneck filling up. The
    throughput number is real, and this is what everything else sharing
    the path paid for it -- an interactive session over this link is
    42.1ms of lag per round trip while the test runs.
```

A 9.4 Gbit/s result at 300 µs and a 9.4 Gbit/s result at 42 ms are
different results. Without this section they are the same number.

### Nothing extra is measured

The agents already write one row per interval with the timestamp on it, so
idle and loaded are two filters over rows that are on disk. That means a run
collected days ago can be re-split after the fact:

```bash
netmesh summarize --reports ./reports --load-split 1786741765
```

which is the same replay property `--from-facts` gives the diagnostic tools.

### The edges of the load

A row covers the interval before its stamp, so each agent's first row
stamped at or after the split began idle: it is counted on neither side.
And the agents go on probing after the load command exits, until the
reports are collected, so `run` also notes when the load ended
(`--load-end`): the row spanning the end, and every row after it, measured
an idle path again and are not counted as loaded. Counted, they watered a
20x rise in p99 down to 7x in the test that reproduces it. The idle side is
also only the span every agent was running, so the seconds the fleet took
to start do not read as idle loss and hide loss that appears under load.
To re-split a run by hand, pass both:

```bash
netmesh summarize --reports ./reports --load-split 1786741765 --load-end 1786741825
```

### Loss that only appears under load

A path that drops only when busy is a queue running out, not a broken link,
and it will not reproduce on an idle `check`. It gets its own finding for
that reason — it is the loss most likely to be dismissed as noise and then
rediscovered in production.

### When there is nothing to compare

A split with no rows on one side of it is reported as exactly that, rather
than as an idle baseline of zero and an infinite regression against it.
**Blank means not measured**, here as everywhere else in this package.

`--bloat-factor` moves the line (default 4×). It is a ratio rather than an
absolute, because 200 µs to 800 µs on a LAN and 20 ms to 80 ms across a WAN
are the same finding about the same queue.

## Where along the path did it queue?

[Latency under load](#latency-under-load) says a pair got slower. This says
**where**.

A queue forms in front of one interface. Everything downstream of it
inherits the wait, so knowing the path got slow does not tell you which
buffer filled — and that is the difference between "the network got slow"
and "the egress queue on the second hop is the one to fix".

`--hops N` (or `NETMESH_HOPS`) times the first `N` hops of each path
alongside the normal probes, on `check`, `start` and `run` alike:

```bash
netmesh check web03 db01 --hops 8 --pps 80
netmesh summarize --load-split $(date +%s)
```

```text
  QUEUE AT HOP  where the delay under load appeared

    a -> b                 hop 2   10.0.1.1         300us -> 2.4ms  (8.0x)
```

**The hop named is the first one that rose, not the worst.** Every hop past
a full buffer inherits its delay, so the largest riser is usually the far
end reporting somebody else's queue. The first riser is the interface to
look at.

A hop that stopped answering under load is not listed. It has been shown to
stop answering, not to be slow, and those want different things done about
them.

### How it works without root

A probe sent with a small TTL dies at a router, which says so with an ICMP
Time Exceeded. `IP_RECVERR` queues that error to the very socket that sent
the probe, readable with `MSG_ERRQUEUE` — the same mechanism `tracepath`
uses, and **no raw socket, no `CAP_NET_RAW`, no root**. A raw ICMP socket
would have been simpler and is not available to a fleet.

One socket carries the whole sweep. The kernel reports the destination port
of the datagram that provoked each error, so the TTL is encoded in that port
(`33434 + ttl`) and every hop is in flight at once, rather than holding
thirty sockets open or serialising the sweep behind a wait.

**It is off by default.** The sweep is one extra probe per hop per interval
— small beside the probe stream, but not nothing, and a tool that quietly
adds traffic to look harder causes the congestion it then reports.

## See also

- [`why-slow`](why-slow.md) — check the box before blaming the network
- [`reachable`](reachable.md) — make sure the host list is real first
- `matrix_orchestrator` (`mx`) and `iperf_orchestrator` — the same fleet
  under load, once this says the idle network is healthy
