# `muster`

**Who has which of these, and what is still outstanding?**

A muster list assigns every hand to a station and accounts for who is
present. This is that list, for work: a pool of items, handed out under a
lease, once each, with an honest answer to *how much is left*.

```bash
muster add 'web[01-40]'        # put the work in the pool
muster take 10 -o mine.txt     # lease 10, write the ticket
# ... do the work on the hosts in mine.txt ...
muster done mine.txt           # they are finished
muster status                  # what is done, held, left, stuck
```

## The problem it solves

Some jobs are a list and a promise: forty hosts to patch, nine hundred
files to re-encode, every switch in a rack to walk up to. The work gets
handed out to whoever is free, it must happen once each, and the thing
that actually goes wrong is never the work — it is the bookkeeping.

Two people take the same host. Somebody's laptop shuts and eleven items are
held by nobody, forever. At the end nobody can say which twelve of the forty
are left, so the whole list gets re-walked to be sure.

`muster` is the bookkeeping and nothing else. It does not do the work, does
not know what the work is, and never touches the items — they are strings to
it, hostnames or filenames or ticket numbers.

## The lease is the whole idea

`take` marks items held by you until a deadline. Finish, and `done` closes
them. Don't — the job died, the laptop shut, you went home — and the lease
simply runs out and the items are available again.

**Nothing has to notice this and nothing has to run.** An expired lease is
not a lease, and every command works that out from the timestamps as it
opens the pool. There is no daemon, no reaper, no cleanup step, which is
what keeps this inside the package's [stateless](../conventions.md) rule:
the only thing left behind is the pool file you named.

```bash
muster take 10 --lease 4h -o mine.txt
```

A `take` that finds nothing available still writes its ticket, empty, so a
ticket left at that path by an earlier take is not mistaken for this one, and
exits 1. That is what ends a loop:

```bash
while muster take 5 -o mine.txt; do
    for h in $(grep -v '^#' mine.txt); do patch "$h"; done
    muster done mine.txt
done
```

`take --item` is all or nothing. Naming items asks for that set, so if any of
them is held, done or not in the pool, none is taken: each refusal is named,
the ticket is written empty and the exit status is 1.

## Finishing late

If your lease lapsed while you were working, someone else may already hold
the item. Reporting it done is still accepted — the work did happen, and
refusing it would send the pool out to have it done twice more — but it is
reported as a `CONFLICT` naming both holders:

```text
  CONFLICT  web06 held by bob@box:222 since 2026-08-27T20:00:19Z -- your
            lease had lapsed; marked done anyway, their work is duplicate
[muster] a longer --lease is nearly always the fix for a CONFLICT
```

If the lease lapsed but nobody else took the item, that is a quieter
`LATE` — worth knowing, but nothing was done twice.

## Stuck items

`attempts` counts every time an item was taken. An item taken four times and
finished none of them is the thing `status` puts in front of you:

```text
  STUCK (taken and never finished)
    web07                    4 attempts   last held by bob@box:9930
```

That is not a scheduling problem. It is a host nobody can actually work on,
and it will absorb the pool forever unless someone is told.

## The percentage

`status` leads with it:

```text
  PROGRESS   12 of 40 done (30%), 3 held, 25 available
```

The rounding is deliberate. 399 of 400 prints as `>99%`, not `100%`, and 1
of 400 prints as `<1%`, not `0%` — either would report the job finished, or
never started, when neither is true, and this is exactly the number that
gets pasted into a status mail. `100%` is reserved for actually complete.

For something that will do arithmetic on it:

```bash
$ muster status --csv
pool,total,done,held,available,done_pct,stuck
muster.csv,40,12,3,25,30.00,1
```

The row goes to stdout in place of the page, which is not printed beside it;
the exit status is the one the page would have given.

## Sharing a pool between machines

The pool is one file. Put it on a shared filesystem and workers on any
number of hosts draw from it:

```bash
export MUSTER_POOL=/shared/patching.csv
host-a $ muster take 5 -o mine.txt
host-b $ muster take 5 -o mine.txt      # never the same five
```

Locking is an `O_EXCL` sentinel beside the pool rather than `flock`, because
flock over NFS is not dependable while `O_EXCL` create is the one primitive
NFS has always had to get right. Every write is a temporary file renamed into
place, so a reader never sees half a pool. A lock whose holder died is broken
after `--stale-lock` seconds rather than blocking the fleet forever.

Leases are wall-clock deadlines, so they assume the workers roughly agree
about the time. If they do not, leases expire early on the fast box and late
on the slow one — [`skew`](skew.md) is the tool for that question.

## The files

The pool is a CSV you can read, diff, and commit:

```text
item,state,holder,lease_id,taken_ts,expires_ts,done_ts,attempts,note
web01,done,alice@box:4211,,1787853404,,1787853500,1,
web07,held,bob@box:9930,646aff6a,1787853500,1787857100,4,
web12,available,,,,,,0,
```

A ticket is one item per line, so it is already the input to whatever does
the work:

```bash
for h in $(grep -v '^#' mine.txt); do patch "$h"; done
```

with the lease recorded in comments above it, which `done` reads to tell your
completion from somebody else's.

A hand-written list of names, or `--item`, works too. With no lease line there
is nothing to check a completion against, so `done` accepts it quietly.
`release` does not: without a ticket the holder recorded on the row decides,
so releasing an item somebody else still holds is refused rather than done
silently -- that is the one thing the lease exists to prevent.

Without `--as`, an item held by your user on this host counts as yours. The
default holder is `user@host:pid`, and the pid is the one of the `take` that
recorded it, which no later command can share, so it is the user and host
that are compared. With `--as`, the holder must match it exactly; a holder
that was named with `--as` at `take` needs the same `--as` to release. Or use
`reset`, which puts an item back regardless of who holds it.

## Naming items, and writing a list of them

A newline, a space and a comma all separate one item from the next, so these
are the same command:

```bash
muster add hosts.txt              # one per line
muster add 'web01 web02 web03'    # quoted, space separated
muster add web01,web02,web03      # comma separated
muster add 'web[01-40]'           # a range
```

That works because **an item name never contains whitespace or a comma** —
those are the delimiters, which is also what makes a ticket unambiguously one
item per line. `--item` takes a delimited list too, so `--item 'web01,web02'`
and `--item web01 --item web02` mean the same thing.

Commas are split outside brackets only, so `node[1,3,5]` is still one range. A
space *inside* a range is refused rather than half-expanded — `web[01-04, 06]`
would otherwise leave a literal item called `web[01-04,` for somebody to find
weeks later. `add` holds what goes into the pool to the pairing
[`agree`](agree.md#host-lists) holds a host to: brackets that do not pair
(`web]1-2[`) and brackets with nothing between them (`web[]`) are refused by
name with exit status 2 rather than added as items of those names. The
refusal calls the item a host token, in the words the host-list tools use.

Everything else is fine: a name may hold dots, colons, slashes or non-ASCII, so
hostnames, paths and ticket numbers all work.

A ticket and a list of items are read as UTF-8, on standard input too. A byte
order mark at the head of one, which Notepad adds, is dropped. A byte that is
not UTF-8 is refused where it is in a name, with exit status 2 and the file
and line, before the pool is touched: with the byte swapped for a placeholder
the name would be one the pool does not hold, or one nobody wrote. In a
comment it costs nothing.

## Verbs

| Verb | What it does |
|---|---|
| `add` | put items in the pool — a file, `-` for stdin, or a name/range |
| `take` | lease `N` items, or `--item NAME`; writes the ticket |
| `done` | the work on these is finished |
| `release` | give them back, unfinished |
| `reset` | force items back to available, including completed ones |
| `status` | the page, or `--csv` for one row of numbers |
| `list` | the rows, as CSV, filtered by `--state` |

## Exit status

| Code | Meaning |
|---|---|
| `0` | nothing wrong |
| `1` | something worth seeing: a conflict, an unknown item, a stuck item, a take that took nothing |
| `2` | usage error, a ticket or list with a name that is not UTF-8, or the pool could not be locked |
| `130` | interrupted (Ctrl-C): a run stopped while it waited for the pool lock leaves that lock, and the pool, as they were |

`muster status` exiting 1 on a stuck item makes it usable as a cron check.
An expired lease going back in the pile is routine and is reported in the
page rather than in the exit code.

`--quiet` drops the one-line summaries on stderr (`took 10 item(s)...`) and
nothing else: the ticket, the rows, a `CONFLICT` or `not taken` line and the
exit status are the same with it or without it.

## Environment

Each variable stands in for its flag; the flag, when given, replaces it.

| Variable | Flag | Default |
|---|---|---|
| `MUSTER_POOL` | `--pool` | `muster.csv` here |
| `MUSTER_LEASE` | `--lease` | `1h` |
| `MUSTER_AS` | `--as` | `user@host:pid` |
| `MUSTER_LOCK_TIMEOUT` | `--lock-timeout` | `30` seconds |
| `MUSTER_STALE_LOCK` | `--stale-lock` | `120` seconds |

A value that is not a number is refused by name, with exit status 2,
before anything else runs, `--help` included. `MUSTER_LEASE` is the
exception: only `take` reads it, so one that is not a duration is refused
by name, with exit status 2, by a `take` that gives no `--lease`, and
passes every other verb unread.
