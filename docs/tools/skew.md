# skew

**Does this box know what time it is?**

Asks every configured time source directly, on the wire, compares them
against each other and against this box's clock, reads the hardware clock
alongside — and reports which of those is the problem, with the exact
command to run next.

```bash
skew                             # check the configured sources
skew --server 10.0.0.1           # ask one source instead
skew --csv                       # one row per finding, for fleet use
skew --explain NO_SYNC_SOURCE
```

## The failure it exists for

A crashed time daemon is already caught. `why-slow`'s `SYSTEMD_FAILED` rule
names it and says outright that every timestamp on the box has become a lie.

The failure nothing catches is the daemon running perfectly while the clock
is still wrong:

- its sources are unreachable, and it has nothing to steer towards
- no source was ever selected, because they all answer with stratum 16
- the machine resumed from a snapshot and the correction was never made
- someone ran `timedatectl set-ntp false` two years ago

`systemctl status chronyd` reports `active (running)` through every one of
those. Nothing on the box looks broken, and the clock is minutes out.

## Why a wrong clock is hard to see

Because it is never reported as a wrong clock. It arrives as:

- **logins failing** — Kerberos and AD reject a ticket more than five
  minutes out, so an authentication outage looks like an authentication
  problem
- **certificates that look expired** — or not yet valid, on a box whose
  clock is ahead
- **a distributed system disagreeing with itself** — leases expiring early,
  quorum flapping, "clock skew detected" buried in a log nobody reads
- **two hosts' logs that will not line up** — the one that costs the most
  time, because the person correlating them has no reason to doubt the
  timestamps

The rest of binnacle already works around this rather than checking it.
`logtriage --split-at 14:20` trusts a timestamp. `agree` has to mask the
`ts` column before any two hosts can agree about anything. `netmesh` is
built to read only the sender's clock, precisely so it never has to trust
two at once. Every one of those is a workaround for something nothing
measured — until this.

## What it measures

Each configured source is queried over SNTP and reported separately:

```text
skew -- node07, 3 sources, from /etc/chrony.conf

  VERDICT   Sources are configured and nothing is running to use them, so
            this clock is free-running.

  CRITICAL  no time daemon running     3 sources configured and no chronyd,
                                       ntpd or systemd-timesyncd running
  WARN      the clock is wrong         4m 12s behind the 3 sources that
                                       answered
  WARN      daemon reports not synchronised
                                       timedatectl reports
                                       NTPSynchronized=no
  ok        a long way from a real clock, a source not answering, a source
            says do not trust it, local time is not UTC, no source answered
            (+4)

  SOURCES
    10.0.0.1                    4m 12s     1.2ms  stratum 2
    10.0.0.2                    4m 12s     1.4ms  stratum 2
    10.0.0.3                    4m 12s     1.9ms  stratum 3

  CLOCK
    system vs sources        4m 12s behind
    timezone                 UTC

  WHAT TO DO NEXT
    * Nothing is acting on the configuration. Start and enable the daemon
      that owns /etc/chrony.conf. If it was running and is not now,
      why-slow's failed-unit rule will name the unit and the reason it
      stopped.
    * Every timestamp this box writes is 4m 12s behind, including the ones
      you are about to compare against another machine's.
    * The daemon knows it is not synchronised. Whatever the sources above
      say, it is not currently steering this clock towards them.
```

Note which finding is the verdict. The offset is the larger, more alarming
number, and it is a *consequence*: a box with nothing running to steer its
clock is diagnosed as having nothing running, because that is what someone
has to fix. **Causes outrank symptoms**, the same way `why-slow` puts
swapping above the CPU number it produces. A box whose sources cannot be
reached at all is `NO_SYNC_SOURCE` the same way; there is then no offset to
report, because nothing answered to measure it against.

The offset is the median over the sources that answered *and* are
synchronised. A source answering with stratum 16 or the leap alarm is
named by `SOURCE_UNUSABLE` and left out of the offset, the spread and the
furthest stratum, since it is not a source of time.

### Offset and delay, not just "ping the server"

The offset comes from the four-timestamp NTP calculation:

```text
offset = ((T2 - T1) + (T3 - T4)) / 2
delay  = (T4 - T1) - (T3 - T2)
```

`T1` and `T4` are read from this box's clock, `T2` and `T3` from the
source's. Subtracting the source's own turnaround leaves the network path,
and halving the remainder removes it from the offset — so a slow link shows
up as a large *delay* without making the clock look wrong. The best of
`--samples` queries is kept, chosen by lowest delay, because a single
sample over a congested link measures the congestion.

Only this box's clock is read twice, and the source's twice, which is what
makes the result independent of the path being symmetric in throughput.

A reply whose originate timestamp does not echo the transmit timestamp that
was sent is discarded and the wait continues, so neither a late reply to an
earlier query nor an off-path forgery can be counted as this one's answer.

### Where the sources are read from

With no `--server`, the sources come from the first configuration that
names any: chrony's (`/etc/chrony/chrony.conf` or `/etc/chrony.conf`), then
ntp's, then timesyncd's. Each is read the way its daemon reads it, as plain
files:

- **chrony** — `include`, `confdir` (`*.conf`) and `sourcedir`
  (`*.sources`) are followed, so Debian's and Ubuntu's stock layout, which
  keeps the sources in `/etc/chrony/sources.d` and DHCP's in
  `/run/chrony-dhcp`, is read whole.
- **timesyncd** — `timesyncd.conf`, then the drop-ins in
  `timesyncd.conf.d` under `/etc`, `/run`, `/usr/local/lib` and `/usr/lib`
  (or `FILE.d` beside a `--timesyncd-conf FILE`), in name order; an empty
  `NTP=` empties the list, as it does for systemd.
- **timesyncd with nothing configured** — Ubuntu's stock `timesyncd.conf`
  is every line commented out, and timesyncd then uses the servers compiled
  into it. That is a working configuration, not a missing one: the report
  says `(built-in servers)`, asks `timedatectl show-timesync` which servers
  those are, and does not fire `NO_SYNC_CONFIGURED`. When another daemon is
  the one running, timesyncd's defaults are not what it follows, and an
  empty configuration is still reported.

A daemon is looked for in the process table. If that table cannot be read
whole — `/proc` unreadable, or mounted `hidepid` so other users' processes
are hidden — not finding one is unknown rather than "none running", and
`NO_SYNC_DAEMON` is skipped with that reason instead of firing.

### A source that answers is not necessarily a source of time

Stratum 16, or the leap indicator set to alarm, is a server reporting
*itself* unsynchronised. It answers every ping, passes every port check,
and provides no time. It sits in configs for years. `SOURCE_UNUSABLE`
separates that from both "reachable" and "dead", because it is neither.

### Sources are compared against each other

Two sources that differ by more than the network could explain means one of
them is lying, and nothing on the box knows which. The daemon may well have
picked the liar. `SOURCES_DISAGREE` reports the spread; the per-source
offsets above it show which one is the outlier — usually a box someone
stood up as a local time server that lost its own upstream.

### The hardware clock, separately

The RTC keeps running when the box is off, and it is what the box comes
back with. A system clock corrected daily on a machine whose RTC is an hour
out boots wrong every time.

A delta of almost exactly a whole number of hours is not drift — it is an
RTC kept in local time rather than UTC, which is normal on anything that
has dual-booted. `RTC_DRIFT` says so rather than sending you after a CMOS
battery that is fine.

## Across a fleet

The tool earns its place here. One command, and you find out that six boxes
in one rack have been quietly four minutes out for a week:

```bash
agree script skew --servers prod.txt --fleet-csv \
    --scrub '[0-9]+[.][0-9]+' -- --csv
```

```text
  GROUP 1  40 hosts  ok        in sync
  GROUP 2   6 hosts  WARN      (+CLOCK_OFFSET)
  GROUP 3   2 hosts  CRITICAL  (+NO_SYNC_SOURCE)
```

The `--scrub` is doing real work: findings carry measured numbers, so two
boxes wrong by different amounts are different rows and would land in
different groups. Scrubbing the magnitudes collapses "4m 12s" and "3m 51s"
onto the same finding, leaving the *shape* of the fleet — in sync,
drifting, or with nothing to sync against.

Timezone is reported for the same reason. `TZ_NOT_UTC` is INFO and not a
fault; across a fleet it is how you find the one box that was built from a
different image, whose logs will never line up with the rest by eye.

`--csv` and `--json` each write to stdout when the path is left out or
is `-`, and then stdout carries that document alone, ready for a pipe.
Given a file, they write it and the report still prints on stdout as it
would without them.

## Rules

`skew --rules` prints all of them with what each needs and why it exists;
`skew --explain RULE_ID` prints one. The thresholds are in this table. In
verdict precedence order:

| Rule | Severity | Fires when |
|---|---|---|
| `NO_SYNC_CONFIGURED` | CRITICAL | no `server`, `pool` or `peer` line anywhere, and not timesyncd on its built-in servers |
| `SYNC_DISABLED` | CRITICAL | `timedatectl` reports `NTP=no` |
| `NO_SYNC_DAEMON` | CRITICAL | sources configured, nothing running to use them (skipped when the process table cannot be read whole) |
| `NO_SYNC_SOURCE` | CRITICAL | every configured source unreachable |
| `CLOCK_OFFSET` | CRITICAL / WARN | past `--max-offset` (300s) / `--warn-offset` (1s) |
| `SOURCES_DISAGREE` | WARN | synchronised sources span more than a second |
| `SOURCE_UNUSABLE` | WARN | a source reports itself unsynchronised |
| `NOT_SYNCHRONIZED` | WARN | `timedatectl` reports `NTPSynchronized=no` |
| `SOURCE_DEAD` | WARN | some, not all, sources unreachable |
| `STRATUM_HIGH` | WARN | furthest synchronised source is stratum 10+ |
| `RTC_DRIFT` | WARN | hardware clock more than a minute from the system clock |
| `SINGLE_SOURCE` | INFO | one source, so it cannot be checked against anything |
| `TZ_NOT_UTC` | INFO | local time is not UTC |

The two offset thresholds are where they are for concrete reasons. Five
minutes is where Kerberos and AD stop accepting a ticket, so it is the
point at which the clock is breaking things rather than merely being wrong.
One second is where correlating this box's logs against another's stops
being safe. Both move with a flag or an environment variable.

Past a minute out, the advice says how long chronyd will take: it slews any
offset, at no more than 83ms a second, and steps only where `makestep`
allows, which stock configurations limit to the first few updates after it
starts. So four minutes out is at least fifty minutes of slewing, and
`chronyc makestep` closes it at once. ntpd steps by itself, but refuses an
offset over 1000 seconds unless started with `-g`.

## What it needs, and what it guarantees

- **No root, no packages, no `ntpdate`.** The queries are built and parsed
  here, standard library only, Python 3.6+.
- **A fact that could not be measured is `None`, never 0**, and any rule
  that needed it is reported as skipped with the reason (`--all` lists
  them).
- **Every rule is a pure function of the fact dictionary**, so
  `--from-facts` reproduces any diagnosis with no clock being read at the
  time — which is also how the rules are tested.
- **Exit status is 0 whatever was found, unless you ask for
  `--exit-code`** (`10` for a warning, `20` for critical), so it is safe in
  a pipeline by default. Only the tool's own failure is anything else: `2`
  for a usage error or a file that could not be read or written, `130`
  when interrupted.
- **`--min-severity` and `--quiet` shape only what is printed.**
  `--min-severity L` leaves out the findings below `L`; `--quiet` prints the
  verdict, the findings and what to do next, without the sources and clock
  tables. Neither changes the verdict, the CSV, the JSON or `--exit-code`,
  which count every finding.
- **Defaults can come from the environment:** `SKEW_SERVERS` (a
  comma-separated list, used as if each were given with `--server`),
  `SKEW_TIMEOUT`, `SKEW_ATTEMPTS`, `SKEW_SAMPLES`, `SKEW_MAX_OFFSET`,
  `SKEW_WARN_OFFSET`, `SKEW_MIN_SEVERITY`, `SKEW_CHRONY_CONF`,
  `SKEW_NTP_CONF`, `SKEW_TIMESYNCD_CONF`, `SKEW_PROC` and `SKEW_RTC`. A flag
  replaces the environment's value and never adds to it: `--server
  10.0.0.1` asks that one source, whatever `SKEW_SERVERS` holds. A value
  that is not a number, or a severity that is not `info`, `warn` or
  `critical`, is refused by name with status `2`.

## Where it does not help

- **It does not set the clock.** Nothing in binnacle changes the machine it
  is diagnosing, and a tool that stepped a clock as a side effect of being
  run would be the worst possible thing to put in a cron job.
- **It measures against the sources this box is configured to follow.** If
  the whole site's time is wrong together, every source agrees, the offset
  is near zero, and this reports a healthy clock — correctly, since it is
  answering "does this box agree with what it was told to follow". Pass
  `--server` with something external to ask a different question.
- **PTP is not NTP.** A box taking time from a PTP daemon or a hypervisor
  may legitimately have no NTP source at all. `NO_SYNC_CONFIGURED` will
  fire; the fix text says so rather than assuming a fault.
