# resolve

**Is it DNS, and which resolver is wrong?**

Queries every configured nameserver *separately*, on the wire, compares what
they say, times the path your application actually takes, and reports which
of those is the problem — with the exact command to run next.

```bash
resolve                          # check the configured resolvers
resolve db01.example.com         # ...and what each of them says about a name
resolve --server 10.0.0.53 api   # ask one resolver instead
resolve --csv                    # one row per finding, for fleet use
resolve --explain NS_DEAD
```

## Why not dig

`dig`, `host` and `nslookup` ask **one** resolver **one** question and print
what came back. That is not the shape of the problem.

A box with three nameservers where the first one is dead resolves everything
correctly, and slowly, for ever. The stub tries the nameservers in order, so
every lookup waits out a full timeout before the second server answers
properly. Nothing is broken; everything is late. And every `dig` you run
against the working server says DNS is fine — because it is, on that server.

That failure is invisible to any tool that asks one question, and it is the
single most common DNS fault on a long-lived machine.

## What it looks like

```text
resolve -- node07, 3 resolvers, 1 name, from /etc/resolv.conf

  VERDICT   A configured resolver is dead and the others are covering for
            it. Everything still works, and every lookup pays a timeout to
            find that out.

  CRITICAL  a resolver not answering   1 of 3 resolvers did not answer:
                                       10.0.0.53 -- including the first one
                                       tried
  WARN      getaddrinfo is the slow part
                                       getaddrinfo took 5002ms where the
                                       fastest resolver answered in 1.9ms
  ok        a name does not resolve, a resolver is slow, aaaa queries
            dropped, no resolver answered, no resolvers configured (+5)

  RESOLVERS
    10.0.0.53              no answer  (timed out after 2.0s) <- tried first
    10.0.0.54                 1.9ms  NOERROR
    10.0.0.55                 2.1ms  NOERROR
                           search example.com  ndots:1

  NAMES
    db01                   10.0.0.54          10.0.0.7  (as db01.example.com)
    db01                   10.0.0.55          10.0.0.7  (as db01.example.com)
    db01                   getaddrinfo        10.0.0.7  (5002ms)

  WHAT TO DO NEXT
    * Resolution still works, which is exactly why this survives for months.
      The dead server is first in the list, so every lookup on this box
      waits 5 seconds for it before asking the one that works. That is your
      latency, and no query against the working server will ever show it.
      Remove it from /etc/resolv.conf, or fix it -- and if that file is
      generated, fix whatever generates it.
    * The resolver is not the slow part -- the path to it is fine and the
      library is still slow, so the cost is in the configuration. The
      findings above name the specific one: a dead server earlier in the
      list, the search-domain walk, or an unanswered AAAA. This line is the
      total your application actually pays.
```

The `5002ms` on the last line is the point: the resolvers that answered are
fast, and the library is still five seconds slow. That gap is the cost of
the configuration rather than of the network.

`(as db01.example.com)` is the search list at work: `db01` has no dots, so
it was asked for with each search domain first, the way `getaddrinfo` asks,
and that is the name the resolvers answered for.

The verdict names the **cause** rather than the biggest number, in the same
voice as the rest of binnacle.

## The rules

Thirteen, each a pure function of a fact dictionary, same as
[`why-slow`](why-slow.md). `--rules` prints them all with what each needs
and its reasoning; `--explain ID` prints one. The thresholds are in the
table below.

| Rule | Fires when | Why it matters |
|---|---|---|
| `NO_NAMESERVERS` | resolv.conf lists none | nothing resolves; usually a container whose runtime failed to write the file |
| `NS_ALL_DEAD` | no resolver answered | every downstream timeout starts here |
| `NS_DEAD` | some answered, some did not | **critical if it is the first one tried** — every lookup pays its timeout |
| `NS_DISAGREE` | resolvers return different answers | split horizon or a stale cache; which answer you get is a race |
| `NAME_FAILS` | a name resolves nowhere, or only somewhere | the partial case is the one that reads as flakiness |
| `TCP53_BLOCKED` | truncated reply, TCP retry refused | only names with large answers fail; everything else works |
| `AAAA_STALL` | A answers, AAAA never does | glibc waits for both, so every lookup is right and slow |
| `NS_SLOW` | slowest resolver ≥ 100 ms | paid before every request the box makes |
| `TIMEOUT_BUDGET` | timeout × attempts × servers ≥ 20 s | longer than any client will wait, so DNS faults surface as app timeouts |
| `SEARCH_COST` | wasted queries before the real one | measured, not assumed — Kubernetes ships `ndots:5` |
| `HOSTS_SHADOW` | hosts file disagrees with DNS | beats DNS silently, on this box alone |
| `STUB_SLOW` | getaddrinfo ≫ the fastest resolver | the gap is configuration cost, not network cost |
| `RESOLV_STUB` | resolv.conf points at a local stub | says what was *not* measured |

## Measured, not assumed

Two of those deserve calling out, because the tool goes and checks rather
than reasoning from the configuration file:

- **The search list.** An unqualified name is tried against every search
  domain in turn. `resolve` walks that list, asking for every `--type`, and
  counts the names that come back empty before the real answer, so the
  finding is *"2 wasted queries, costing 41ms"* rather than *"your search
  list is long"*. The cost is measured on the first resolver that answered,
  deliberately: that is the one the stub asks first, so it is the cost an
  application pays. The queries for one name go out side by side, as the
  stub sends them, so its time is the slowest of them rather than their sum.
- **AAAA.** A dropped AAAA query and a name with no AAAA record look
  identical in every log. They are distinguished here by asking for both and
  seeing whether one never comes back at all.

## Names are asked for the way the stub asks

A name is not sent to the resolvers only as typed. Like `getaddrinfo`, a
name with fewer dots than `ndots` is tried with each search domain first and
as typed last; one with at least that many is tried as typed first and then
with each search domain; a trailing dot means exactly the name written.
Each resolver is walked that way until a name has an answer, so `resolve
db01` finds `db01.example.com` where `getaddrinfo` would, instead of
reporting that `db01` resolves nowhere. `--no-search` asks for each name as
typed and nothing else, which also means no search-list cost is measured.

## Round-robin is not disagreement

Answer sets are compared **sorted**. A resolver rotating its records is
normal, healthy load balancing, and comparing them in wire order would
report every load-balanced name in the estate as a disagreement — burying
the handful that are real.

## A reply has to be the answer to this query

Replies whose id or question does not match the query are discarded and the
wait continues, so a late reply to an earlier query can never be counted as
this one's answer.

## Not measured is not zero

A fact that could not be measured is `None`, never `0`, and any rule that
needed it is reported as skipped with the reason — `--all` lists them.

It needs no root, no packages and no `dig`: the queries are built and parsed
by the tool itself, standard library only, Python 3.6+.

## A local stub is named as one

If `resolv.conf` points at `127.0.0.53`, everything measured describes the
`systemd-resolved` cache on this box and says nothing whatever about the
servers behind it. A fast stub in front of a sick upstream looks perfect
here until the cache misses, so the report says so outright and offers the
upstreams to measure directly:

```text
  INFO      measuring a local stub     127.0.0.53 is systemd-resolved -- the
                                       upstreams behind it were not
                                       measured; it forwards to 10.0.0.53
```

## For fleets

`--csv` emits the same header as `why-slow`, so the two stack in one file:

```bash
agree script ./resolve.py --servers prod.txt --fleet-csv --merge-csv dns.csv -- db01.example.com --csv
```

That groups hosts by **what they think a name means** — which is how a
single resolver with a stale zone, or one rack pointed at the wrong server,
shows up as its own group instead of as intermittent application errors.

`--csv` and `--json` each write to stdout when the path is left out or
is `-`, and then stdout carries that document alone, ready for a pipe.
Given a file, they write it and the report still prints on stdout as it
would without them.

## What the printing flags change

`--min-severity` and `--quiet` shape only what is printed. `--min-severity
L` leaves out the findings below `L`; `--quiet` prints the verdict, the
findings and what to do next, without the resolver and name tables. Neither
changes the verdict, the CSV, the JSON or `--exit-code`, which count every
finding.

## The environment

`RESOLVE_SERVERS` (a comma-separated list, used as if each were given with
`--server`), `RESOLVE_TYPES`, `RESOLVE_TIMEOUT`, `RESOLVE_ATTEMPTS`,
`RESOLVE_MIN_SEVERITY`, `RESOLVE_CONF` and `RESOLVE_HOSTS` supply defaults.
A flag replaces the environment's value and never adds to it: `--server
10.0.0.53` asks that one resolver, whatever `RESOLVE_SERVERS` holds. A value
that is not a number, or a severity that is not `info`, `warn` or
`critical`, is refused by name with status `2`.

## Exit codes

`0` whatever was found, so it is safe in a pipeline by default; only the
tool's own failure is anything else (`2` for a usage error or a file that
could not be read or written, `130` when interrupted). Severity is opt-in
via `--exit-code`: `0` ok / `10` warn / `20` critical.

## Testing

Every rule is a pure function of the fact dictionary, so `--from-facts`
reproduces any diagnosis with nothing resolving at the time. The rules are
driven from JSON fixtures that way:

```bash
resolve --facts > facts.json
resolve --from-facts facts.json
```

The packet code cannot be tested that way, so the suite starts a small UDP
responder on loopback and queries it for real — including a server that
drops AAAA, one that truncates and refuses the TCP retry, and two that
disagree. The responder builds its replies independently of the tool's own
packet code, which is the point of writing it twice.

## See also

- [`why-slow`](why-slow.md) — when the resolvers are fine and the box may
  not be
- [`netmesh`](netmesh.md) — when the resolver is slow and you need to know
  whether the path to it is
- [`agree`](agree.md) — to run this across a fleet
