# logtriage

**Which ten lines of this log matter?**

Masks the variable parts of every line to find its *shape*, counts the
shapes, and ranks them by what is new, severe and sudden — not by what is
frequent.

```bash
logtriage /var/log/syslog                    # what matters, ranked
logtriage /var/log/syslog --split-at 14:20   # what started at 14:20
logtriage /var/log/syslog --baseline yesterday.log
logtriage --mask 'LINE'                      # why two lines did not merge
logtriage /var/log/*.log --csv               # tidy output, for fleet use
```

## What it looks like

```text
logtriage -- /var/log/syslog, 2.1M lines, 1,847 templates, 04:00 -> 16:22
             baseline: everything before 10:11, buckets 30s

  #1  score 8.4   NEW   sev=error   1,204x   ▁▁▁▁▁▁▁▁▁▂▄██▇▅▃▂▁▁▁
      kernel: EXT4-fs error (device <PATH>): ext4_find_entry:<NUM>: inode #<NUM>
      first 14:21:06   last 16:22:41   burst 41x
      not seen before 14:21:06; 1,204 since

  #2  score 6.9   NEW   sev=crit    3x       ▁▁▁▁▁▁▁▁▁▁▁▁█▁▁▁▁▁▁▁
      kernel: Out of memory: Killed process <NUM> (java) total-vm:<NUM><UNIT>
      first 14:22:58   last 14:24:10

  #3  score 3.1         sev=error   88,204x  ▄▅▄▄▅▄▅▄▄▅▄▅▄▄▅▄▅▄▄▅
      sshd: Failed password for invalid user <STR> from <IP> port <NUM> ssh2
      first 04:00:02   last 16:22:58

  WHAT TO DO NEXT
    * #1 and #2 start within 2m of each other. Read them as one
      event rather than two: the filesystem started erroring, and the
      process blocked on it got killed. Start at the device, not at java.
      Earliest is at 14:21:06 -- start there.
    * #3 is 88,204 lines and steady across the whole window, so it is
      background, not your problem -- it is only listed because of its
      volume.
```

## Frequency is the wrong ranking

The most frequent line in any log is something like `session opened for user
root`, and it has never once been the answer. Sort by count and you get the
noise, every time.

What matters is what is **new**, what is **severe**, and what **suddenly
started**. So the score is:

```text
score = 3·(severity/3) + 3·novelty + 2·burst + 1·frequency
```

with the weights adjustable (`--weights sev=3,novel=3,burst=2,freq=1`) and
every component printed so you can see why something is at the top.

**Severity** is the level the record declares, when it declares one: `ERROR`,
`WARN`, `[error]`, `[core:warn]`, `level=error` among its first few words. A
`WARN` whose message names an `SQLException` is a warning, because that is
what its author said it was. Only a record with no level is ranked by the
words in it -- `panic`, `out of memory`, `failed`, `refused`, `timed out`,
`retrying`, `deprecated` -- and those are matched as words, so the kernel's
`__alloc_pages_slowpath` is not `slow`. Upper case is what makes a word a
level: `error` loose in a sentence is a word, `ERROR` at the front is a level.

The effect, measured on the test fixture: **3 OOM kills rank above 2,762
authentication failures.** That is the whole point of the tool.

## Templating

A log is not thousands of distinct events. It is a few hundred *shapes* with
the variable parts filled in differently. Masking those parts leaves the
shape, and the shape is what you want to count.

The substitutions run in a fixed order, and **the order is the algorithm**:

```text
 1. ANSI escapes  2. UUID          3. MAC           4. IPv6
 5-9. timestamps: ISO8601, syslog, Apache/CLF, dmesg monotonic, bare clock
10. IPv4         11. URL          12. email        13. pid
14. absolute path 15. hex blob    16. quoted str   17. one-word duration
18. size+unit    19. number       20. whitespace runs
```

The identifiers made of colons come before the clock, because the first
three octets of a MAC (`08:00:27`) are a valid-looking time. A duration
written as one word -- HikariCP's `1m4s818ms`, Go's `1h2m3.5s` -- has no
boundary inside it for the number rule to start at, so it has a rule of its
own and becomes `<DUR>`.

A UUID has to be caught before the hex rule would eat its pieces, an IPv4
before the number rule, and a timestamp before both. `--rule 'RE=>NAME'`
inserts your own patterns **ahead of all of them**, so you always win:

```bash
logtriage app.log --rule 'acct-\d+=>ACCT' --rule 'tenant=[a-z]+=>TENANT'
```

`--keep-paths`, `--keep-quoted` and `--keep-numbers` switch off individual
built-ins when the thing you care about is exactly what they mask.

### Why not Drain

Drain-style prefix-tree clustering tolerates messages whose token *count*
varies, which regex masking does not. It costs a tree, a depth parameter, a
similarity threshold, and — the deciding factor — **order dependence**: the
same log fed in a different order can produce different cluster ids.

Deterministic ids are what let a fleet be compared. Because the template id
is a hash of the masked shape, the same line produces the same id on every
machine, so [`agree`](agree.md) can group hosts by *which templates they are
emitting*. A tree cannot promise that.

The honest cost: `retrying in 3s (attempt 4 of 10)` and `retrying now` stay
separate templates. That is stated rather than hidden, and
`logtriage --mask 'LINE'` shows you exactly which rules fired on any line,
so you can see why two lines did not merge.

## Novelty needs a baseline

By default the log is **split in half** and the first half is the baseline.
That answers "what changed" with no state, no config file and no second
file — which is the common case at 3am.

```bash
logtriage syslog                       # first half is the baseline
logtriage syslog --split 0.75          # move the cut
logtriage syslog --split-at 14:20      # what started at 14:20
logtriage syslog --split-at -30m       # what started in the last half hour
logtriage syslog --baseline yesterday.log
logtriage syslog --save-templates today.csv
logtriage syslog --baseline-templates yesterday.csv
```

`--split-at` is the sharp one, and worth reaching for: give it the time the
pager went off and the report tells you what began then. It is worked out
once the log has been read, so it counts from the log: `14:20` is 14:20 on
the day of the log's last record, and `-30m` is half an hour before that
record. `--since` and `--until` cannot do that -- they are applied as the log
is read, before its end is known -- so they go by this machine's clock: `14:20`
is today's 14:20 and `-30m` is half an hour before now. For yesterday's log,
give them a date (`--since 2026-01-07T14:20`). A window that leaves out every
record says so, and says why, rather than calling the log empty.

**NEW** means what it says: not seen at all before the cut, or not in the
baseline. **RISING** means seen before and now at least twice as often --
compared as a *rate*, per second on each side of the cut, because the two
sides are rarely the same length: forty before and ten after a cut at `-30m`
in a day-long log is a rise of twelve times, not a fall. A template seen once
before the cut and 186 times after it is RISING, scored almost as high as a
new one, and not called new. Against `--baseline` or `--baseline-templates`
the counts are compared as they are, so give it a baseline about as long as
the log.

The template-digest files (`--save-templates` / `--baseline-templates`) are
opt-in explicit state — a file you name, in a place you chose. Not a dotdir,
and never automatic.

## Multi-line records

A Java or Python traceback is **one event**, not forty. Left alone it
manufactures forty fake templates, and that does not merely add noise — it
destroys the ranking, because every fragment looks novel.

So continuation lines (`\tat com.example...`, `Caused by:`,
`File "...", line N`, `... 14 more`, frame addresses) attach to the record
above, and the template is built from the first line plus a frame
signature. Two `NullPointerException`s from different call sites stay
separate; 400 from one site are one finding.

Logback, log4j and Python's `logging` print the exception's own name flush
left, between the timed line that logged it and the indented frames:

```text
2026-01-07 12:10:00.456 [http-1] ERROR c.e.Handler - Request failed
java.lang.OutOfMemoryError: Java heap space
        at com.example.Foo.bar(Foo.java:42)
```

That line -- a class named `...Exception`, `...Error` or `...Throwable`, or
`Exception in thread "..."` -- joins the record above it when that record
carried a time and the line carries no prefix of its own, so the frames go
with the ERROR line rather than with a timeless record of their own. In a log
with no times at all nothing says which record a flush-left line belongs to,
and it is left as its own.

`--multiline off` disables it, mostly to demonstrate the damage.

## Scale

One streaming pass, bounded memory, fine on a multi-gigabyte file.

- Time buckets start at 1 second and **double** whenever the span outgrows
  4096 buckets, rebucketing what is already counted. A 30-day log lands on
  ~1024-second buckets after eleven doublings, all cheap. You never have to
  know the span in advance.
- `--max-templates` (default 20,000) caps memory. On overflow the coldest
  tenth are pooled into `<OTHER>` — and the tool **keeps admitting new
  ones**, because the late arrival is exactly what you came for.
- Eviction is reported, never silent:

```text
  12,403 templates were evicted into <OTHER> (48,102 records) -- raise
  --max-templates to see them
```

## Input

Files, globs, `-` for stdin, and `.gz` / `.bz2` / `.xz` read directly.
Eight prefix formats are parsed: syslog, RFC5424, journalctl, dmesg,
`dmesg -T`, Apache/CLF, JSON lines, and bare (no prefix at all).

With no timestamps anywhere, ordering falls back to line number and the
report says so once, at the top, rather than silently pretending.

A time with `Z` or an offset (`+01:00`, Apache's `+0000`) is read as the moment
it names; one without is local time on this machine, which is what a log
written here means. A line that opens with an ISO time and goes on in its own
shape -- Logback's `2026-01-07 12:00:00.123 [main] ERROR ...`, or Python's
comma before the milliseconds -- has that time too.

Times print as `HH:MM:SS`, and with the date in front when the log's first and
last records fall on different days. Bucket widths print the way a person
reads a duration: `32s`, `8m32s`, `1h08m`.

By default templates from different programs are kept apart (`--by program`):
"connection refused" from `sshd` and from `postfix` are different findings.

## Output

`--csv` gives one row per template:

```text
template_id,rank,count,pct,first_seen,last_seen,severity,program,novel,
burst_factor,score,template,example
```

`first_seen` and `last_seen` are epoch seconds, and blank for a template whose
records carry no time.

`--min-count` and `--min-severity` are filters on the templates: the CSV and
JSON lose the same templates the report does. That is unlike the
`--min-severity` of the tools with a verdict, where it shapes only what is
printed -- `logtriage` has no verdict and no exit code for it to protect, and
`--min-severity error --csv` is how you ask for a table of the errors.
`--top` is the one that shapes only the report: the CSV and JSON carry every
template.

The report prints each template whole, up to `--max-template-len` (512
characters by default), and each row's sparkline is drawn on one time axis --
the log's first record to its last -- so a burst at 03:00 and one at 14:21 sit
at different ends of their rows. Each row's height is its own.

`--json` adds the per-bucket counts. Both are deterministic, so
[`agree`](agree.md) can group hosts by which templates they emit:

```bash
agree script ./logtriage.py --servers prod.txt --fleet-csv -- /var/log/syslog --csv
```

Both write to stdout when the path is left out or is `-`, and then stdout
carries that document and nothing else. Written to a file, they leave stdout
to the report, which prints as it would without them. Both at once on stdout
is refused. A `-` among the inputs is still stdin: `logtriage - --csv`.

**A log is never written over.** `--csv` takes an optional path, so
`logtriage --csv app.log` names `app.log` as the place to write and reads the
log from stdin -- and with anything on stdin, the CSV used to go over
`app.log`. Now an output path is refused when it is also one of the inputs,
when it already holds what reads as a log, or -- with no input file named --
when it holds anything this tool did not write. The refusal says which file
comes first. A CSV, JSON or digest from an earlier run is replaced as usual.
(Reading an existing `--csv` path as the log instead was considered and not
done: run twice, `tail x | logtriage --csv report.csv` would then read the
last run's report as its log.)

With `LANG` set to `C` or `POSIX`, or unset, the output is pure ASCII,
like the rest of these tools: the sparklines are drawn with plain
characters instead of block glyphs. `--ascii` forces the same anywhere.

## Debugging the tool itself

Two seams, documented rather than hidden, because they are also how you work
out why two lines did not merge:

```bash
logtriage --mask 'Jan  7 12:34:56 web01 sshd[1234]: Failed password for bob'
# <TS> web01 sshd<PID>: Failed password for bob
# template: sshd: Failed password for bob
# id: edc81e2c9a

logtriage --parse 'Jan  7 12:34:56 web01 sshd[1234]: Failed password'
# format:  syslog
# ts:      12:34:56
# program: sshd
# pid:     1234
```

`--mask` prints the whole line masked, then -- when the line has a prefix --
the template the report would count it under, and the id that template has
in `--csv`, worked out the same way: from the message with its prefix parsed
off and, under `--by program`, the program's name.

## Environment

`LOGTRIAGE_TOP`, `LOGTRIAGE_BASELINE`, `LOGTRIAGE_BUCKET`, `LOGTRIAGE_WEIGHTS`
and `LOGTRIAGE_MAX_TEMPLATES` set the defaults of the flags they are named
for. A flag on the command line replaces the variable's value. A value that
is not a number (or, for `LOGTRIAGE_WEIGHTS`, not `k=v` pairs) is refused by
name, with exit status 2 -- `--help` included.

## Exit codes

`0` when the report was made, whatever it found: there is no `--exit-code`
here, because a ranking has no severity to answer with. `1` when there were
no log records to rank: the input was empty, or none of it fell inside
`--since`/`--until`. `2` for a usage error, a file that could not be read
or written, or a run on a terminal with no input, which prints the help.
`130` when interrupted.

## See also

- [`why-slow`](why-slow.md) — the machine's state now, rather than its history
- [`agree`](agree.md) — to fan this out and group hosts by what they log
