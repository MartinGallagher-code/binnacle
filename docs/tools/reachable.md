# reachable

**Which entries in this server list are still real?**

Pings and ssh's every entry in a host list and comments out the ones that
failed, leaving a file the other tools can still read.

```bash
reachable prod.txt                 # report; the result goes to stdout
reachable prod.txt -o pruned.txt   # write it somewhere new
reachable prod.txt -i              # rewrite in place (keeps a .bak)
reachable prod.txt --recheck-only  # only retry the ones already commented out
reachable prod.txt --csv           # one row per host, for a record
```

## What it does to the file

Given this:

```text
# production web tier
web01
db07
cache02  # the slow one

# odds and ends
auth01
ghost
noicmp   # ICMP blocked here by policy
node[01-03]
```

you get this:

```text
# production web tier
web01
# db07  #[unreachable] pings but ssh does not answer - 2026-08-15
cache02  # the slow one

# odds and ends
# auth01  #[unreachable] ssh refused your key - 2026-08-15
# ghost  #[unreachable] name does not resolve - 2026-08-15
noicmp   # ICMP blocked here by policy
#[split] node[01-03]
# node01  #[unreachable] no route to host - 2026-08-15
node02
# node03  #[unreachable] no route to host - 2026-08-15
```

Blank lines, your comments, inline notes and the order of entries all
survive. The only changes are a leading `#` on failures and a marker saying
why, and since when: the date is the day the line was first commented out,
and stays while it is out, so a list run from cron does not change from one
day to the next with nothing in the fleet changed. The reason is the latest
run's. (`node[01-03]` was a range with mixed results; see
[Ranges](#ranges).)

## Why it exists

A server list rots. Boxes get decommissioned, renamed, rebuilt without your
key, or moved behind a firewall — and the list goes on naming them until
some later run fans out to 200 hosts and quietly does nothing on eleven of
them. You do not find out from the fan-out, because a tool that skips a host
looks exactly like a tool that had nothing to say about it.

## ssh is the gate, ping is the explanation

The two probes answer different questions, and conflating them gets the
answer wrong.

**ssh decides.** It is what the fleet tools actually need. A host that
answers ssh is kept **even when it does not answer ping**, because plenty of
networks drop ICMP by policy and commenting those out would throw away
working machines. The example above has `noicmp` for exactly this.

**ping explains.** It separates *pings but ssh does not answer* — a key or
firewall problem, on a machine that is up — from *no ping, no ssh*, which is
off or gone. That difference is the difference between a ten-minute fix and
a decommissioning, and it is written into the file so a later reader knows
which they are looking at.

Outcomes are distinguished rather than lumped into "failed":

| Outcome | Meaning |
|---|---|
| `auth` | up, sshd running, **your key is not on it** — a provisioning gap |
| `refused` | up, but sshd refused the connection — check the service |
| `dns` | the name never resolved, so nothing was contacted |
| `no-route` | no route to the host |
| `timeout` | ssh timed out |
| `down` | no ping and no ssh |
| `no-ping` | answers ssh but not ping, under `--require ping` or `both` |

A probe that **could not be run** is reported as unknown, never as a
failure: if `ping` is missing on this machine, that is said, not silently
treated as a down host.

`--require` changes the gate: `ssh` (default), `ping`, `both`, or `any`.
`--keep-auth` keeps hosts whose only problem is your key, since those are a
provisioning gap rather than dead boxes.

Under `--require ping` or `both`, a host that answers ssh but not ping is
commented out as `no-ping` (`answers ssh, not ping (--require both)` in the
file), and one whose ping could not be run as `unknown`; the summary lists
it, and the advice says `--require ssh` keeps it, rather than counting it
among the hosts kept because ICMP is blocked. `--require ping` or `both`
with `--no-ping`, or with no `ping` on this machine, is refused (exit 2):
every host would fail on a probe that never ran.

## Running it again is the point

Entries this tool commented out are **re-tested on the next run and
uncommented when they come back**:

```bash
reachable prod.txt -i     # db07 is down, gets commented out
# ... db07 is repaired ...
reachable prod.txt -i     # db07 comes back, comment removed
```

The restored line is exactly what you originally wrote, inline comment and
all. So the list **converges on the truth** instead of decaying in one
direction, which makes it safe to run on a schedule. Running it twice with
no change to the fleet produces a byte-identical file.

`--recheck-only` narrows a run to just the already-commented entries, which
is the cheap version to run often. On a list with nothing commented out it
has nothing to do, says so and exits 0.

## Your comments are never touched

Only lines carrying the `#[unreachable]` marker are managed by this tool.
A note you wrote by hand:

```text
# db07 is decommissioned, do not re-add
```

is left exactly alone — never re-checked, never uncommented, never annotated.
That is a tested guarantee, because the alternative (a tool that resurrects
a host you deliberately retired) would make it unusable on a schedule.

## Ranges

`node[01-24]`, `node[1,3,5-8]` and `rack[a-c]-node[01-04]` are expanded and
checked. If a range comes back **mixed**, the line is expanded into one line
per host so the failures can be commented individually:

```text
node[01-03]     ->    #[split] node[01-03]
                      # node01  #[unreachable] no route to host - 2026-08-15
                      node02
                      # node03  #[unreachable] no route to host - 2026-08-15
```

A range cannot be half-commented, and the alternatives are both wrong:
leaving it live keeps dead hosts in the fan-out, and commenting the whole
line drops a working one. If every host in the range is fine, the line stays
compact.

The `#[split]` line above the hosts is the range as you wrote it, inline
comment and all -- a comment to every other tool that reads the list. It is
how a later run puts the range back: once every host in it answers again,
the block becomes the one line it was; while they are still mixed, it is
written out the same way again, byte for byte; if they all fail, it is one
commented-out range. `--recheck-only` re-tests only the hosts in it that
are commented out. A block you have edited since -- a host moved or added,
a note on one line -- is left as the lines it now is, and its `#[split]`
line is then only a comment.

A range on both sides of the `=` pairs up in order, as
[`netmesh gen`](netmesh.md) and [`agree`](agree.md) read it:
`app[01-02]=10.20.1.[1-2]` is `app01=10.20.1.1` and `app02=10.20.1.2`, two
hosts, not each name at each address. The two sides must come to the same
count: `app[01-03]=10.20.1.[1-2]` is refused by name with exit status 2,
before anything is probed or written. A range in the name alone,
`vip[1-2]=10.20.1.9`, is every name at the one address written, each its
own entry (`netmesh gen`
[refuses that token](netmesh.md#the-host-list-gen-reads): there one address
is one member of the mesh). A range may carry letters in front of its
numbers, `rack[a01-a04]`, when both ends carry the same ones. Brackets that
do not pair, `app[1-2]=10.20.1.[1-2`, are refused by name with exit status
2, before anything is probed or written, rather than probed as the address
`10.20.1.[1-2`. So are brackets with nothing between them, `app[]`, rather
than probed as a host of that name.

Every entry is probed and judged on its own line, so a name written at two
addresses is two entries and two checks. A host written twice the same way
is probed once and counted once, and both of its lines are kept and given
that one verdict: the list that comes out is the list that went in.
[`agree`](agree.md#host-lists) refuses a name at two addresses and drops a
second identical mention; [`dredge`](dredge.md) refuses any name given
twice.

## Writing safely

- Default output is **stdout**, so nothing is modified unless you ask.
- `-o FILE` writes elsewhere; `-i` rewrites in place and keeps a `.bak`
  (`--no-backup` to skip it).
- All writes are atomic — temp file plus rename. A half-written server list
  is worse than none, and a crash mid-run leaves the original intact.
- Output order is the input order, so two runs diff cleanly.
- It needs no root and no packages. ssh runs with `BatchMode=yes`, so it can
  never sit waiting for a password.

## Output and exit codes

`--csv` gives one row per host:

```text
host,addr,ping,ssh,usable,outcome,detail,duration_s
```

`--json` adds a summary block. Both write to stdout when the path is left
out or is `-`, and to the file named otherwise. On stdout, the document
takes the list's place there; written to a file, the list still goes to
stdout as usual (and with `-o` or `-i` it goes to its file either way).

Exit `0` if everything is usable, `1` if anything was not, `2` for a usage
error -- a list with no host entries in it included -- or a file that
could not be read or written, so cron can tell the difference. `--dry-run`
exits `0`, as does a `--recheck-only` with nothing commented out to
recheck; an interrupted run exits `130`. `reachable --help` lists the same
statuses.

The summary and the advice go to stderr, and `--quiet` leaves them out
along with the progress lines. It changes nothing else: the list, the
files and the exit status are the same with it.

The summary groups failures by outcome and says what to do about each:

```text
  4 of 10 usable
    dns       ghost
    no-route  node01 node03
    auth      auth01

  WHAT TO DO NEXT
    * Hosts under 'auth' are up and running sshd -- your key is not on them.
      They are a provisioning gap, not dead boxes; --keep-auth keeps them.
    * 1 host answered ssh but not ping -- kept, because ICMP is blocked on
      plenty of healthy networks.
```

## Environment

`REACHABLE_JOBS` (`--jobs`), `REACHABLE_TIMEOUT` (`--timeout`),
`REACHABLE_USER` (`--user`), `REACHABLE_SSH` (`--ssh`) and
`REACHABLE_PING` (`--ping`) are the defaults for their flags; a flag given
replaces its variable. A value that is not a number where a number belongs
is refused by name, with exit status 2, before anything else -- `--help`
included.

## In a pipeline

`reachable` reads and writes the same `servers.txt` grammar that
[`agree`](agree.md), `netmesh`, `iperf_orchestrator` and `matrix_orchestrator`
consume, so pruning is a step in the same pipeline rather than a separate
chore:

```bash
reachable prod.txt -i
agree script ./why_slow.py --servers prod.txt --fleet-csv --merge-csv triage.csv -- --csv
```

## IPv6

Supported, in the bracket form when a port is involved:

```text
::1                    a bare literal, no port
[fe80::1]:2222         bracketed, because the port needs a separator
v6=[2001:db8::1]:22    named, like any other entry
```

A host token is `name[=addr[:port]]`, so the last colon means a port — which
is why a bare `::1` once became the address `:` on port 1, and why the
brackets are not optional once a port is involved. Addresses are validated
with `inet_pton` where they are written, so `2001:db8::1::2` is refused
there rather than surfacing later as a connection error naming the wrong
cause. `ssh` is given the address bare and `scp` gets it bracketed, since
`scp` splits its argument on the last colon to find the path.

`[::1]` is an address, not a range: the expander leaves any bracketed group
containing a colon alone.

**`netmesh` still refuses IPv6** — its agents bind sockets, echo UDP and
walk path MTU, so the family reaches much further into it than a host list.

## See also

- [`agree doctor`](agree.md) — a deeper check (python3, sudo, writable
  `/var/tmp`) on hosts you already know are reachable
- [`netmesh`](netmesh.md) — when the question is not "is it up" but "is the
  path between them healthy"
