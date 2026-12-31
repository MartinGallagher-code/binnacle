#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher

# logtriage: masking order, prefix parsing, ranking, multi-line, eviction.

set -u
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.bash"
LT="$BINNACLE_DIR/logtriage.py"

lt() { "$PY" "$LT" "$@"; }

t_mask_order_uuid_before_hex() {
    # A UUID must be caught before the hex rule would eat its pieces.
    out="$(lt --mask 'req 550e8400-e29b-41d4-a716-446655440000 done' | head -1)"
    assert_contains "$out" "<UUID>"
    assert_not_contains "$out" "<HEX>"
}

t_mask_timestamps_before_numbers() {
    out="$(lt --mask '2026-01-07T12:34:56Z started' | head -1)"
    assert_contains "$out" "<TS>"
    assert_not_contains "$out" "<NUM>-<NUM>"
}

t_mask_ip_and_path_and_quoted() {
    out="$(lt --mask 'conn from 10.0.0.5 file /var/log/app.log said "hello there"' | head -1)"
    assert_contains "$out" "<IP>"
    assert_contains "$out" "<PATH>"
    assert_contains "$out" "<STR>"
}

t_keep_numbers_disables_that_mask() {
    out="$(lt --mask 'retry 42 times' --keep-numbers | head -1)"
    assert_contains "$out" "42"
}

t_user_rule_wins_over_builtins() {
    out="$(lt --mask 'tenant acct-99887 failed' --rule 'acct-\d+=>ACCT' | head -1)"
    assert_contains "$out" "<ACCT>"
}

t_same_shape_same_id_across_runs() {
    # Determinism is what lets a fleet be compared at all.
    a="$(lt --mask 'user bob from 10.0.0.1' | tail -1)"
    b="$(lt --mask 'user bob from 10.9.9.9' | tail -1)"
    assert_eq "$a" "$b"
}

t_parse_each_prefix_format() {
    out="$(lt --parse 'Jan  7 12:34:56 web01 sshd[1234]: Failed password')"
    assert_contains "$out" "format:  syslog"
    assert_contains "$out" "program: sshd"
    assert_contains "$out" "pid:     1234"

    out="$(lt --parse '[  123.456789] EXT4-fs error')"
    assert_contains "$out" "format:  dmesg"
    assert_contains "$out" "program: kernel"

    out="$(lt --parse '{"time":"2026-01-07T12:00:00Z","level":"error","msg":"boom"}')"
    assert_contains "$out" "format:  json"
    assert_contains "$out" "ERROR boom"

    out="$(lt --parse 'just some text with no prefix')"
    assert_contains "$out" "format:  bare"
}

t_novel_beats_frequent() {
    # The planted structure: 3000 steady auth failures, 1200 novel kernel
    # errors, 3 novel OOM kills.  Frequency must NOT win.
    gen_log "$TEST_TMPDIR/test.log"
    out="$(lt "$TEST_TMPDIR/test.log" --csv)"
    first_sev="$(printf '%s' "$out" | sed -n '2p' | cut -d, -f7)"
    first_count="$(printf '%s' "$out" | sed -n '2p' | cut -d, -f3)"
    assert_eq "$first_sev" "crit"
    assert_eq "$first_count" "3"
    # And the 3000-count steady template must be ranked below the novel ones.
    rank_steady="$(printf '%s' "$out" | grep 'Failed password' | cut -d, -f2)"
    "$PY" -c "import sys; sys.exit(0 if int('$rank_steady') > 2 else 1)" \
        || _fail "steady 3000-count template ranked at $rank_steady, expected > 2"
}

t_counts_are_exact() {
    gen_log "$TEST_TMPDIR/test.log"
    out="$(lt "$TEST_TMPDIR/test.log" --csv)"
    ext4="$(printf '%s' "$out" | grep 'EXT4-fs error' | cut -d, -f3)"
    assert_eq "$ext4" "1200"
    auth="$(printf '%s' "$out" | grep 'Failed password' | cut -d, -f3)"
    assert_eq "$auth" "3000"
}

t_tracebacks_collapse_to_one_template() {
    # 40 tracebacks of 4 lines each must be 40 counts of ONE template, not
    # 160 orphan lines each looking novel.
    gen_log "$TEST_TMPDIR/test.log"
    out="$(lt "$TEST_TMPDIR/test.log" --csv)"
    n="$(printf '%s' "$out" | grep -c 'NullPointerException')"
    assert_eq "$n" "1"
    count="$(printf '%s' "$out" | grep 'NullPointerException' | cut -d, -f3)"
    assert_eq "$count" "40"
    assert_not_contains "$out" "com.example.Foo.bar,"
}

t_multiline_off_shatters_it() {
    # The negative control: with --multiline off the frames become their own
    # templates, which is exactly the ranking damage the default prevents.
    gen_log "$TEST_TMPDIR/test.log"
    out="$(lt "$TEST_TMPDIR/test.log" --multiline off --csv)"
    assert_contains "$out" "at com.example.Foo.bar"
}

t_split_at_sharpens_novelty() {
    gen_log "$TEST_TMPDIR/test.log"
    out="$(lt "$TEST_TMPDIR/test.log" --split-at 11:00 --top 3)"
    assert_contains "$out" "baseline: everything before 11:00"
    assert_contains "$out" "NEW"
}

t_baseline_file_marks_known_templates() {
    gen_log "$TEST_TMPDIR/test.log"
    lt "$TEST_TMPDIR/test.log" --save-templates "$TEST_TMPDIR/digest.csv" \
        >/dev/null
    assert_file_exists "$TEST_TMPDIR/digest.csv"
    # Compared against itself, nothing is novel any more.
    out="$(lt "$TEST_TMPDIR/test.log" \
             --baseline-templates "$TEST_TMPDIR/digest.csv")"
    assert_contains "$out" "Nothing here is new relative to the baseline"
}

t_eviction_is_reported_not_silent() {
    gen_log "$TEST_TMPDIR/test.log"
    out="$(lt "$TEST_TMPDIR/test.log" --max-templates 2)"
    assert_contains "$out" "evicted into <OTHER>"
    assert_contains "$out" "raise --max-templates"
}

t_reads_stdin_and_gzip() {
    gen_log "$TEST_TMPDIR/test.log"
    out="$(lt - --csv < "$TEST_TMPDIR/test.log" | wc -l)"
    "$PY" -c "import sys; sys.exit(0 if int('$out') > 3 else 1)" \
        || _fail "stdin produced only $out csv lines"
    gzip -c "$TEST_TMPDIR/test.log" > "$TEST_TMPDIR/test.log.gz"
    out="$(lt "$TEST_TMPDIR/test.log.gz" --csv | wc -l)"
    "$PY" -c "import sys; sys.exit(0 if int('$out') > 3 else 1)" \
        || _fail "gzip produced only $out csv lines"
}

t_no_timestamps_falls_back_to_line_numbers() {
    printf 'something broke\nsomething else broke\nfine\nfine\n' \
        > "$TEST_TMPDIR/plain.log"
    out="$(lt "$TEST_TMPDIR/plain.log")"
    assert_contains "$out" "no timestamps"
    assert_contains "$out" "ordering by line number"
}

t_csv_swallowing_the_log_is_diagnosed() {
    # `logtriage --csv /var/log/syslog` reads stdin and finds nothing, which
    # under ssh or a pipeline is not a terminal, so the help-on-no-input
    # guard never fires.  The bare "no records" message sends people to look
    # at the log; this one names the actual mistake.
    gen_log "$TEST_TMPDIR/syslog"
    set +e
    out="$(lt --csv "$TEST_TMPDIR/syslog" < /dev/null 2>&1)"; rc=$?
    set -e
    # Refused before stdin is read: a usage error, not an empty log.
    assert_status $rc 2
    assert_contains "$out" "taken as the output path"
    assert_contains "$out" "The file comes first"
    # ...and the log it was pointed at is still a log.
    assert_contains "$(head -1 "$TEST_TMPDIR/syslog")" "sshd"
}

t_an_address_is_masked_whole_or_not_at_all() {
    # Two lines differing only in an address have to reach the same
    # template -- that is the whole job. The v6 pattern could only start
    # at a `::`, so the leading group fell through to the number mask and
    # `2001:db8::1` templated as `<NUM>:db8<IP6>`.
    assert_eq "$(lt --mask 'peer 2001:db8::1 timed out' | head -1)" \
              "peer <IP6> timed out"
    assert_eq "$(lt --mask 'peer fe80::1234:5678%eth0 timed out' | head -1)" \
              "peer <IP6> timed out"
    assert_eq "$(lt --mask 'peer 2001:0db8:0000:0000:0000:ff00:0042:8329 timed out' | head -1)" \
              "peer <IP6> timed out"
    assert_eq "$(lt --mask 'peer ::1 timed out' | head -1)" \
              "peer <IP6> timed out"
}

t_a_mac_is_not_eaten_by_the_clock_mask() {
    # The first three octets of a MAC are very often a valid-looking
    # time -- 08:00:27 is VirtualBox's prefix -- and with the time masks
    # running first this templated as `<TS>:aa:bb:cc`, so two machines'
    # MACs were two templates.
    assert_eq "$(lt --mask 'saw 08:00:27:aa:bb:cc on eth0' | head -1)" \
              "saw <MAC> on eth0"
    assert_eq "$(lt --mask 'saw 08:00:27:dd:ee:ff on eth0' | head -1)" \
              "saw <MAC> on eth0"
}

t_the_timestamps_still_mask() {
    # Nothing is lost by claiming addresses first: a timestamp has no
    # `::` and never eight colon-separated groups.
    assert_eq "$(lt --mask 'Aug 15 03:14:07 web01 sshd: hi' | head -1)" \
              "<TS> web01 sshd: hi"
    assert_eq "$(lt --mask '2026-08-15T03:14:07.123+01:00 done' | head -1)" \
              "<TS> done"
    assert_eq "$(lt --mask 'took 12:34:56 to finish' | head -1)" \
              "took <TS> to finish"
    assert_eq "$(lt --mask '[   12.345678] kernel thing' | head -1)" \
              "<TS> kernel thing"
}

t_records_a_window_cannot_filter_are_disclosed() {
    # A window only applies to records that carry a time. Untimestamped
    # ones are kept -- dropping them would lose the stack traces and the
    # dmesg tail that are the reason to run this -- but kept silently they
    # outranked the records the window did apply to, marked NEW against a
    # baseline they were never in, under a header claiming a one-second
    # span.
    cd "$TEST_TMPDIR"
    {
      echo "Aug 15 03:55:01 web01 app: inside the window"
      echo "Aug 15 03:14:07 web01 app: outside the window"
      echo "a bare line with no timestamp"
      echo "a bare line with no timestamp"
    } > mix.log
    touch -d "2026-08-15 04:00:00" mix.log
    out="$(lt mix.log --since 2026-08-15T03:50:00)"
    assert_contains "$out" "carry no timestamp"
    assert_contains "$out" "could not be applied"
    # Nothing extra is said when no window was asked for.
    out="$(lt mix.log)"
    assert_not_contains "$out" "could not be applied"
}


t_a_split_outside_the_log_is_refused() {
    # --split is a fraction of the log. Outside 0..1 it put the baseline
    # boundary outside the log's own time range and said so in a
    # perfectly plausible line -- "baseline: everything before 23:59:36"
    # for a log ending at 13:59:48 -- making the whole file baseline, so
    # every NEW mark vanished and the findings that matter quietly lost
    # the score that comes with being new.
    gen_log "$TEST_TMPDIR/l.log"
    for v in 2 -1 0 1; do
        set +e
        out="$(lt --split "$v" "$TEST_TMPDIR/l.log" 2>&1)"
        rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "--split is a fraction"
    done
    # And a real fraction still splits.
    out="$(lt --split 0.5 "$TEST_TMPDIR/l.log" 2>&1)"
    assert_contains "$out" "NEW"
}

echo "logtriage"
t_a_dash_is_stdout_not_a_file() {
    # `resolve --json -` once wrote a file called `-` in the current
    # directory, and one was committed to the repository by accident
    #.  `-` is stdout, as it is in reckon, and prints what the
    # bare flag prints.
    gen_log "$TEST_TMPDIR/test.log"
    cd "$TEST_TMPDIR"
    a="$(lt test.log --csv -)"
    assert_contains "$a" "template_id,rank,count"
    assert_eq "$a" "$(lt test.log --csv)"
    a="$(lt test.log --json -)"
    assert_contains "$a" '"templates"'
    assert_eq "$a" "$(lt test.log --json)"
    # With no input named, the log is still read from stdin.
    assert_eq "$(lt --csv - < test.log)" "$(lt - --csv < test.log)"
    assert_no_file "$TEST_TMPDIR/-"
}


t_mask_sizes_run_into_kb() {
    # 38204206kB has a lowercase k, which the unit rule missed, so
    # every OOM kill was a template of its own.
    out="$(lt --mask 'Killed process 1 total-vm:38204206kB, anon-rss:287kB 4KiB 5MB' | head -1)"
    assert_contains "$out" "total-vm:<NUM><UNIT>, anon-rss:<NUM><UNIT> <NUM><UNIT> <NUM><UNIT>"
}

t_a_short_answer_to_a_reader_that_has_gone_is_quiet() {
    # A write that fails was already caught.  An answer short enough to
    # sit in the buffer was not: Python found the closed pipe itself, on
    # its way out, said "Exception ignored ... BrokenPipeError" and
    # exited 120.
    printf 'Jan  7 04:00:00 web01 sshd[1]: error: x\n' > "$TEST_TMPDIR/w.log"
    out="$(to_a_closed_pipe "$PY" "$LT" --version)"
    assert_eq "$out" "status=0"
    out="$(to_a_closed_pipe "$PY" "$LT" "$TEST_TMPDIR/w.log")"
    assert_eq "$out" "status=0"
}

run_test "--csv swallowing the log is caught" t_csv_swallowing_the_log_is_diagnosed
run_test "uuid masked before hex"             t_mask_order_uuid_before_hex
run_test "timestamps masked before numbers"   t_mask_timestamps_before_numbers
run_test "ip, path and quoted string masked"  t_mask_ip_and_path_and_quoted
run_test "--keep-numbers disables that mask"  t_keep_numbers_disables_that_mask
run_test "user --rule wins over built-ins"    t_user_rule_wins_over_builtins
run_test "same shape gives the same id"       t_same_shape_same_id_across_runs
run_test "every prefix format parses"         t_parse_each_prefix_format
run_test "novel+severe beats frequent"        t_novel_beats_frequent
run_test "counts are exact"                   t_counts_are_exact
run_test "tracebacks collapse to one"         t_tracebacks_collapse_to_one_template
run_test "multiline off shatters them"        t_multiline_off_shatters_it
run_test "--split-at sharpens novelty"        t_split_at_sharpens_novelty
run_test "saved digest works as a baseline"   t_baseline_file_marks_known_templates

t_new_years_eve_does_not_reverse_the_log() {
    # Syslog lines carry no year, and a log crosses New Year's Eve every
    # year it survives long enough.  Stamping every line with the file's
    # year put "Dec 31" eleven months into the future: the span printed
    # backwards, the midnight incident fell into the baseline, and a
    # routine heartbeat outranked it.
    {
        for m in 50 51 52 53 54 55 56 57 58 59; do
            echo "Dec 31 23:${m}:00 web01 app[1]: routine heartbeat ok"
        done
        echo "Jan  1 00:00:01 web01 app[1]: error: payment gateway unreachable"
        echo "Jan  1 00:00:02 web01 app[1]: error: payment gateway unreachable"
        echo "Jan  1 00:00:03 web01 app[1]: error: payment gateway unreachable"
    } > "$TEST_TMPDIR/newyear.log"
    # The mtime is the anchor: the file was last written just after
    # midnight, so its December lines belong to the year before.
    touch -d "2026-01-01 00:10" "$TEST_TMPDIR/newyear.log"

    out="$(lt "$TEST_TMPDIR/newyear.log")"
    # the span runs forward through midnight, not eleven months backwards
    # -- and, crossing a day, carries the dates that say so
    assert_contains "$out" "2025-12-31 23:50:00 -> 2026-01-01 00:00:03"
    # and the incident outranks the heartbeat
    first_ranked="$(printf '%s\n' "$out" | grep -m1 '#1' -A 1 | tail -1)"
    assert_contains "$first_ranked" "payment gateway"

    # The absolute year matters too: relative order can be repaired while
    # every December line still sits in the wrong year.  The mtime is the
    # anchor, so December belongs to the year before it.
    dec_epoch="$(lt "$TEST_TMPDIR/newyear.log" --csv \
                   | awk -F, '/heartbeat/ {print $5}')"
    assert_eq "$(date -d "@$dec_epoch" +%Y)" "2025"
}

run_test "eviction is reported, not silent"   t_eviction_is_reported_not_silent
run_test "reads stdin and gzip"               t_reads_stdin_and_gzip
run_test "no timestamps degrades cleanly"     t_no_timestamps_falls_back_to_line_numbers
run_test "new year does not reverse the log"  t_new_years_eve_does_not_reverse_the_log
run_test "an address masks whole"             t_an_address_is_masked_whole_or_not_at_all
run_test "a mac is not eaten by the clock"    t_a_mac_is_not_eaten_by_the_clock_mask
run_test "the timestamps still mask"          t_the_timestamps_still_mask
run_test "an unfilterable record is disclosed" t_records_a_window_cannot_filter_are_disclosed
run_test "a split outside the log is refused" t_a_split_outside_the_log_is_refused
run_test "a dash is stdout, not a file" t_a_dash_is_stdout_not_a_file
run_test "sizes ending kB are masked" t_mask_sizes_run_into_kb
# --- what the book found ---------------------------------------------------

t_a_java_trace_stays_with_its_error_line() {
    # Logback prints the exception's name flush left, between the timed
    # ERROR line and the indented frames. It matched no continuation
    # pattern, so it became a record of its own -- no time, sev=info,
    # carrying the frames -- and the ERROR line that logged it got none.
    cat > "$TEST_TMPDIR/app.log" <<'LOG'
2026-01-07 12:00:00.123 [main] INFO  c.e.App - started
2026-01-07 12:10:00.456 [http-1] ERROR c.e.Handler - Request failed
java.lang.OutOfMemoryError: Java heap space
	at com.example.Foo.bar(Foo.java:42)
	at com.example.Baz.qux(Baz.java:17)
2026-01-07 12:10:05.000 [main] INFO  c.e.App - still serving
LOG
    out="$(lt "$TEST_TMPDIR/app.log" --csv)"
    row="$(printf '%s\n' "$out" | grep 'Request failed')"
    assert_contains "$row" "OutOfMemoryError"
    assert_contains "$row" "Foo.bar"
    assert_contains "$row" ",error,"
    # It has a time, so its first_seen is a moment and not blank.
    assert_eq "$(printf '%s' "$row" | cut -d, -f5 | grep -c '^[0-9]')" "1"
    # ...and the exception is not a template of its own as well.
    n="$(printf '%s\n' "$out" | "$PY" -c '
import csv, sys
print(sum("OutOfMemoryError" in r["template"] for r in csv.DictReader(sys.stdin)))')"
    assert_eq "$n" "1"
    # Untimed lines have nothing to say which record a flush-left line
    # belongs to, so they are left as the records they were.
    printf 'starting up\nKeyError: missing\n' > "$TEST_TMPDIR/bare.log"
    assert_eq "$(lt "$TEST_TMPDIR/bare.log" --csv | tail -n +2 | wc -l | tr -d ' ')" "2"
}

t_an_impossible_split_time_is_refused() {
    # 25:00 has the shape of a time and reached the clock arithmetic,
    # which answered with a traceback and the site-packages path.
    gen_log "$TEST_TMPDIR/l.log"
    set +e
    out="$(lt "$TEST_TMPDIR/l.log" --split-at 25:00 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "cannot understand time"
    assert_not_contains "$out" "Traceback"
}

t_an_output_never_goes_over_a_log() {
    # `logtriage --csv app.log` with a log on stdin took app.log as the
    # place to write, and wrote the CSV over it.
    gen_log "$TEST_TMPDIR/app.log"
    gen_log "$TEST_TMPDIR/other.log"
    cp "$TEST_TMPDIR/app.log" "$TEST_TMPDIR/app.orig"
    set +e
    out="$(lt --csv "$TEST_TMPDIR/app.log" < "$TEST_TMPDIR/other.log" 2>&1)"
    rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "The file comes first"
    cmp -s "$TEST_TMPDIR/app.log" "$TEST_TMPDIR/app.orig" \
        || _fail "the log was written over"
    # Named as the input as well as the output.
    set +e
    lt "$TEST_TMPDIR/app.log" --json "$TEST_TMPDIR/app.log" >/dev/null 2>&1
    rc=$?
    set -e
    assert_status $rc 2
    cmp -s "$TEST_TMPDIR/app.log" "$TEST_TMPDIR/app.orig" \
        || _fail "the log was written over by its own report"
    # A report from the last run is still replaced, from stdin or a file.
    lt --csv "$TEST_TMPDIR/r.csv" < "$TEST_TMPDIR/other.log" >/dev/null
    lt --csv "$TEST_TMPDIR/r.csv" < "$TEST_TMPDIR/other.log" >/dev/null
    assert_contains "$(head -1 "$TEST_TMPDIR/r.csv")" "template_id"
}

t_a_zone_on_a_time_is_honoured() {
    # `Z` and offsets were dropped, so 12:00Z was read as noon here and
    # the same log gave different times on boxes in different zones.
    printf '2026-01-07T12:00:00Z app: one\n2026-01-07T12:00:00+01:00 app: two\n' \
        > "$TEST_TMPDIR/z.log"
    for zone in UTC America/New_York Asia/Kolkata; do
        out="$(TZ=$zone lt "$TEST_TMPDIR/z.log" --csv)"
        assert_eq "$(printf '%s\n' "$out" | grep ',app,' | grep 'one' | cut -d, -f5)" \
                  "1767787200"
        assert_eq "$(printf '%s\n' "$out" | grep ',app,' | grep 'two' | cut -d, -f5)" \
                  "1767783600"
    done
}

t_a_log_over_two_days_prints_dates() {
    # "23:50 -> 00:03" could be thirteen minutes or a day and thirteen.
    printf '2026-01-06T23:50:00 app: late\n2026-01-07T00:03:00 app: early\n' \
        > "$TEST_TMPDIR/d.log"
    out="$(lt "$TEST_TMPDIR/d.log")"
    assert_contains "$out" "2026-01-06 23:50:00 -> 2026-01-07 00:03:00"
    # One day needs no date.
    printf '2026-01-07T10:00:00 app: a\n2026-01-07T11:00:00 app: b\n' \
        > "$TEST_TMPDIR/one.log"
    assert_contains "$(lt "$TEST_TMPDIR/one.log")" "10:00:00 -> 11:00:00"
}

t_a_width_prints_in_a_unit_a_person_reads() {
    gen_log "$TEST_TMPDIR/l.log"
    out="$(lt "$TEST_TMPDIR/l.log" --bucket 512)"
    assert_contains "$out" "buckets 8m32s"
    assert_not_contains "$out" "8.53333m"
}

t_severity_comes_from_the_level_word() {
    # A WARN that names an exception is the warning its author said it
    # was; `slowpath` is not the word `slow`.
    {
      echo "2026-01-07 12:00:00.000 [main] WARN  c.z.h.p.PoolBase - Failed to validate (java.sql.SQLException: closed)"
      echo "Jan  7 12:00:01 web01 kernel: [<ffffffff81>] __alloc_pages_slowpath+0x6b/0x7c0"
      echo "Jan  7 12:00:02 web01 app[1]: INFO connection refused, retrying"
    } > "$TEST_TMPDIR/sev.log"
    out="$(lt "$TEST_TMPDIR/sev.log" --csv)"
    assert_contains "$(printf '%s\n' "$out" | grep 'PoolBase')" ",warn,"
    assert_contains "$(printf '%s\n' "$out" | grep 'alloc_pages')" ",info,"
    assert_contains "$(printf '%s\n' "$out" | grep 'retrying')" ",info,"
    # With no level, the words still decide.
    printf 'Jan  7 12:00:03 web01 sshd[1]: Failed password for bob\n' \
        > "$TEST_TMPDIR/words.log"
    assert_contains "$(lt "$TEST_TMPDIR/words.log" --csv)" ",error,"
}

t_the_report_cuts_where_max_template_len_says() {
    long="$("$PY" -c "print('word ' * 60 + 'ENDMARK')")"
    printf 'Jan  7 12:00:00 web01 app: %s\n' "$long" > "$TEST_TMPDIR/long.log"
    assert_contains "$(lt "$TEST_TMPDIR/long.log")" "ENDMARK"
    assert_not_contains "$(lt "$TEST_TMPDIR/long.log" --max-template-len 100)" \
        "ENDMARK"
}

t_sparklines_share_one_time_axis() {
    # Each one ran from its own template's first occurrence to its last,
    # so a burst at midnight and one at noon drew the same shape.
    {
      for m in 0 1 2 3 4 5; do
          echo "2026-01-07T00:0$m:00 app: early burst"
      done
      for m in 0 1 2 3 4 5; do
          echo "2026-01-07T23:5$m:00 app: late burst"
      done
    } > "$TEST_TMPDIR/axis.log"
    out="$(lt "$TEST_TMPDIR/axis.log" --ascii)"
    late="$(printf '%s\n' "$out" | grep -B1 'app: late burst' | head -1 | awk '{print $NF}')"
    early="$(printf '%s\n' "$out" | grep -B1 'app: early burst' | head -1 | awk '{print $NF}')"
    assert_contains "$late" "....."
    assert_eq "${late:0:5}" "....."
    assert_eq "${early: -5}" "....."
}

t_new_means_not_seen_before() {
    # Seen once before the cut and 186 times after was NEW, "not seen
    # before" the once. And a rise was raw counts, so a rate that went up
    # tenfold in the last half hour of a day read as a fall.
    "$PY" - "$TEST_TMPDIR/n.log" <<'PYEOF'
import sys
from datetime import datetime, timedelta
base = datetime(2026, 1, 7)
rows = []
def at(t, msg):
    rows.append((t, "%s app: %s" % (t.strftime("%Y-%m-%dT%H:%M:%S"), msg)))
for i in range(240):
    at(base + timedelta(minutes=6 * i), "heartbeat ok")
at(base + timedelta(hours=2), "cache miss storm")
for i in range(186):
    at(base + timedelta(hours=13, seconds=20 * i), "cache miss storm")
for i in range(23):
    at(base + timedelta(hours=i, minutes=10), "query took long")
for i in range(10):
    at(base + timedelta(hours=23, minutes=31 + 2 * i), "query took long")
rows.sort()
open(sys.argv[1], "w").write("\n".join(r[1] for r in rows) + "\n")
PYEOF
    out="$(lt "$TEST_TMPDIR/n.log")"
    storm="$(printf '%s\n' "$out" | grep -B1 'cache miss storm' | head -1)"
    assert_not_contains "$storm" "NEW"
    assert_contains "$storm" "RISING"
    assert_not_contains "$out" "not seen before 02:00:00"
    out="$(lt "$TEST_TMPDIR/n.log" --split-at -30m)"
    assert_contains "$(printf '%s\n' "$out" | grep -B1 'query took long' | head -1)" \
        "RISING"
}

t_a_duration_written_as_one_word_is_masked() {
    a="$(lt --mask 'Connection not available, request timed out after 1m4s818ms' | head -1)"
    b="$(lt --mask 'Connection not available, request timed out after 30s2ms' | head -1)"
    assert_contains "$a" "<DUR>"
    assert_eq "$a" "$b"
}

t_the_hints_count_what_they_name() {
    # Two that start together are "one event rather than two"; one that
    # happened once is "1 occurrence".
    {
      for m in 0 1 2 3; do echo "2026-01-07T0$m:00:00 app: heartbeat ok"; done
      echo "2026-01-07T05:00:00 app: disk quota exceeded"
      echo "2026-01-07T05:00:30 app: write failed"
      for m in 6 7; do echo "2026-01-07T0$m:00:00 app: heartbeat ok"; done
    } > "$TEST_TMPDIR/h.log"
    out="$(lt "$TEST_TMPDIR/h.log")"
    assert_contains "$out" "rather than two"
    {
      for m in 0 1 2 3; do echo "2026-01-07T0$m:00:00 app: heartbeat ok"; done
      echo "2026-01-07T05:00:00 app: disk quota exceeded"
      for m in 6 7; do echo "2026-01-07T0$m:00:00 app: heartbeat ok"; done
    } > "$TEST_TMPDIR/one.log"
    out="$(lt "$TEST_TMPDIR/one.log")"
    assert_contains "$out" "(1 occurrence from"
    # Nothing new in the top N is not nothing new.
    out="$(lt "$TEST_TMPDIR/one.log" --top 1 --weights novel=0,sev=0,burst=0)"
    assert_not_contains "$out" "Nothing here is new"
    assert_contains "$out" "--top 2 shows it"
    # And a --split-at already given is not suggested back.
    out="$(lt "$TEST_TMPDIR/one.log" --split-at 05:30)"
    assert_contains "$out" "Nothing here is new"
    assert_not_contains "$out" "--split-at HH:MM"
}

t_mask_gives_the_id_the_report_gives() {
    # The id was the whole masked line with no program, which matched a
    # CSV's template_id only under --by none, and only for a bare line.
    line='Jan  7 12:34:56 web01 sshd[1234]: Failed password for bob'
    printf '%s\n' "$line" > "$TEST_TMPDIR/s.log"
    want="$(lt "$TEST_TMPDIR/s.log" --csv | sed -n 2p | cut -d, -f1)"
    assert_eq "$(lt --mask "$line" | tail -1)" "id: $want"
    want="$(lt "$TEST_TMPDIR/s.log" --by none --csv | sed -n 2p | cut -d, -f1)"
    assert_eq "$(lt --mask "$line" --by none | tail -1)" "id: $want"
}

t_an_untimed_first_seen_is_blank() {
    # Blank means not measured; a record number in a column of epoch
    # seconds reads as a moment in 1970.
    printf 'something broke\nfine\n' > "$TEST_TMPDIR/plain.log"
    row="$(lt "$TEST_TMPDIR/plain.log" --csv | grep 'something broke')"
    assert_eq "$(printf '%s' "$row" | cut -d, -f5,6)" ","
}

t_a_saved_digest_baseline_is_named_in_the_header() {
    gen_log "$TEST_TMPDIR/test.log"
    lt "$TEST_TMPDIR/test.log" --save-templates "$TEST_TMPDIR/d.csv" >/dev/null
    out="$(lt "$TEST_TMPDIR/test.log" --baseline-templates "$TEST_TMPDIR/d.csv")"
    assert_contains "$out" "baseline: the templates saved in"
    assert_not_contains "$out" "first 50%"
}

t_the_report_still_prints_beside_a_written_file() {
    # A CSV or JSON written to a file leaves stdout to the report; one on
    # stdout has it to itself.
    gen_log "$TEST_TMPDIR/test.log"
    out="$(lt "$TEST_TMPDIR/test.log" --csv "$TEST_TMPDIR/o.csv")"
    assert_contains "$out" "WHAT TO DO NEXT"
    assert_contains "$(head -1 "$TEST_TMPDIR/o.csv")" "template_id"
    out="$(lt "$TEST_TMPDIR/test.log" --json "$TEST_TMPDIR/o.json")"
    assert_contains "$out" "WHAT TO DO NEXT"
    out="$(lt "$TEST_TMPDIR/test.log" --csv "$TEST_TMPDIR/o.csv" --json)"
    assert_not_contains "$out" "WHAT TO DO NEXT"
    assert_contains "$out" '"templates"'
    set +e
    lt "$TEST_TMPDIR/test.log" --csv --json >/dev/null 2>&1; rc=$?
    set -e
    assert_status $rc 2
}

t_a_bad_environment_number_is_refused_by_name() {
    # Read while the parser is built, so a bad one was a traceback -- even
    # for --help.
    for var in TOP MAX_TEMPLATES BUCKET; do
        set +e
        out="$(env "LOGTRIAGE_$var=lots" "$PY" "$LT" --help 2>&1)"; rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "LOGTRIAGE_$var"
        assert_not_contains "$out" "Traceback"
    done
    gen_log "$TEST_TMPDIR/l.log"
    set +e
    out="$(LOGTRIAGE_WEIGHTS=heavy lt "$TEST_TMPDIR/l.log" 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "LOGTRIAGE_WEIGHTS"
    # The weights are refused under --help too, as the numbers are.
    set +e
    out="$(env LOGTRIAGE_WEIGHTS=heavy "$PY" "$LT" --help 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "LOGTRIAGE_WEIGHTS"
    assert_not_contains "$out" "usage:"
}

t_a_window_that_misses_the_log_says_why() {
    # --since is read before the log, by this machine's clock: 12:00 is
    # today's noon, and a log from 2020 has nothing after it.
    printf '2020-03-01T12:30:00 app: old news\n' > "$TEST_TMPDIR/old.log"
    set +e
    out="$(lt "$TEST_TMPDIR/old.log" --since 12:00 2>&1)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "this machine's"
    assert_contains "$out" "clock"
}

t_help_says_what_the_exit_statuses_are() {
    # 1 for a log with no records in it was in the manual and not here.
    local out rc
    out="$(lt --help)"
    assert_contains "$out" "Exit status"
    assert_contains "$out" "  1    no log records"
    assert_contains "$out" "  2    usage error"
    assert_contains "$out" "  130  interrupted"
    rc=0
    : | lt >/dev/null 2>&1 || rc=$?
    assert_status "$rc" 1
    rc=0
    lt --no-such-flag >/dev/null 2>&1 || rc=$?
    assert_status "$rc" 2
}

run_test "a java trace stays with its line"   t_a_java_trace_stays_with_its_error_line
run_test "an impossible split time is refused" t_an_impossible_split_time_is_refused
run_test "an output never goes over a log"    t_an_output_never_goes_over_a_log
run_test "a zone on a time is honoured"       t_a_zone_on_a_time_is_honoured
run_test "a log over two days prints dates"   t_a_log_over_two_days_prints_dates
run_test "a width prints in a human unit"     t_a_width_prints_in_a_unit_a_person_reads
run_test "severity comes from the level word" t_severity_comes_from_the_level_word
run_test "the report follows the template cut" t_the_report_cuts_where_max_template_len_says
run_test "sparklines share one time axis"     t_sparklines_share_one_time_axis
run_test "NEW means not seen before"          t_new_means_not_seen_before
run_test "a one-word duration is masked"      t_a_duration_written_as_one_word_is_masked
run_test "the hints count what they name"     t_the_hints_count_what_they_name
run_test "--mask gives the report's id"       t_mask_gives_the_id_the_report_gives
run_test "an untimed first_seen is blank"     t_an_untimed_first_seen_is_blank
run_test "a digest baseline is named"         t_a_saved_digest_baseline_is_named_in_the_header
run_test "the report prints beside a file"    t_the_report_still_prints_beside_a_written_file
run_test "a bad env number is named"          t_a_bad_environment_number_is_refused_by_name
run_test "a window that misses says why"      t_a_window_that_misses_the_log_says_why
run_test "--help says what it exits with" t_help_says_what_the_exit_statuses_are
run_test "a short answer to no reader is quiet"  t_a_short_answer_to_a_reader_that_has_gone_is_quiet
finish
