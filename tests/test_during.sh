#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher

# during: the analysis from synthetic sample series, the sampler for real.
#
# The whole diagnostic surface is a pure function of the sample series, so
# --from-samples drives it with no benchmark, no load and no waiting.  Only
# the handful of cases that are about the sampler itself -- wrapping a
# command, passing its status through, writing the series back out -- run
# anything.

set -u
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.bash"
DU="$BINNACLE_DIR/during.py"

du_() { "$PY" "$DU" "$@"; }

t_a_run_at_no_ceiling_says_the_box_was_not_the_bottleneck() {
    # The finding nothing else prints, and the one that saves the most time.
    during_samples "$TEST_TMPDIR/s.csv" 30
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv")"
    assert_contains "$out" "was not the bottleneck"
    assert_contains "$out" "load generator"
}

t_a_pinned_core_is_not_an_idle_box() {
    # 12% busy across 8 cores looks idle and is not: one core is at its
    # ceiling and the work is serialised, which no whole-box average shows.
    during_samples "$TEST_TMPDIR/s.csv" 30 cpu_busy_pct=12.5 \
        cpu_max_core_pct=99 cpu_cores=8
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv")"
    assert_contains "$out" "one core"
    assert_contains "$out" "serialised"
    assert_not_contains "$out" "was not the bottleneck"
    csv="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --csv)"
    assert_contains "$csv" "BOUND_BY"
}

t_a_saturated_box_is_cpu_bound_not_serialised() {
    during_samples "$TEST_TMPDIR/s.csv" 30 cpu_busy_pct=94 \
        cpu_max_core_pct=97 cpu_cores=8
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --quiet)"
    assert_contains "$out" "cpu for 100% of the run"
    assert_not_contains "$out" "one core"
}

t_trust_outranks_attribution_in_the_verdict() {
    # The box really was cpu bound, but the number cannot be believed, and
    # saying "cpu bound" first would send the reader off to tune it.
    during_samples "$TEST_TMPDIR/s.csv" 30 cpu_busy_pct=95 \
        cpu_max_core_pct=96 cpu_steal_pct=18
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv")"
    verdict="$(printf '%s' "$out" | grep -A2 VERDICT | head -3)"
    assert_contains "$verdict" "tenant"
    assert_not_contains "$verdict" "at the CPU"
    # ...and the bottleneck is still reported, just not as the headline.
    assert_contains "$out" "stolen"
}

t_warmup_is_separated_from_the_steady_window() {
    # A ramp for the first third, flat after: averaging the two together
    # reports a number the system never sustained.
    during_samples "$TEST_TMPDIR/s.csv" 30 \
        cpu_busy_pct=10,20,30,40,50,60,70,80,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90 \
        cpu_max_core_pct=12,24,36,48,60,72,84,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --all)"
    assert_contains "$out" "warmup"
    assert_contains "$out" "--settle"
}

t_a_steady_run_reports_no_warmup() {
    during_samples "$TEST_TMPDIR/s.csv" 30 cpu_busy_pct=90 cpu_max_core_pct=95
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --csv)"
    assert_not_contains "$out" "WARMUP"
    assert_not_contains "$out" "UNSTABLE"
}

t_an_interloper_is_named() {
    during_samples "$TEST_TMPDIR/s.csv" 30 cpu_busy_pct=90 \
        cpu_max_core_pct=95 \
        top_comm=,,,,,,,,,,,,,,,backup,backup,backup,,,,,,,,,,,,, \
        top_cpu_pct=,,,,,,,,,,,,,,,70,70,70,,,,,,,,,,,,,
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv")"
    assert_contains "$out" "backup"
    assert_contains "$out" "competing for this machine"
}

t_the_benchmark_itself_is_not_an_interloper() {
    # Present in every sample, so it is the workload rather than a surprise.
    during_samples "$TEST_TMPDIR/s.csv" 30 cpu_busy_pct=90 \
        cpu_max_core_pct=95 top_comm=bench top_cpu_pct=95
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --csv)"
    assert_not_contains "$out" "INTRUDER"
}

t_burst_exhaustion_is_not_just_a_busy_disk() {
    # Throughput collapses while utilisation stays pinned: a credit budget
    # running out, not a device getting busier.
    during_samples "$TEST_TMPDIR/s.csv" 30 disk_util_pct=95 \
        disk_mbps=250:40 disk_await_ms=8 cpu_busy_pct=20 psi_io_full=30
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv")"
    assert_contains "$out" "burst"
    assert_contains "$out" "baseline rate"
}

t_a_clock_that_falls_is_two_different_machines() {
    during_samples "$TEST_TMPDIR/s.csv" 30 cpu_busy_pct=95 \
        cpu_max_core_pct=96 cpu_ghz=3.4:2.2
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --csv)"
    assert_contains "$out" "CLOCK_DRIFT"
}

t_shares_are_exclusive_and_add_up() {
    during_samples "$TEST_TMPDIR/s.csv" 20 cpu_busy_pct=95 \
        cpu_max_core_pct=99 cpu_steal_pct=0
    total="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --json | "$PY" -c \
        'import json,sys; d=json.load(sys.stdin)["summary"]["bound.shares"]; print(round(sum(v for v in d.values() if v)))')"
    assert_eq "$total" "100"
}

t_a_short_window_refuses_to_conclude() {
    during_samples "$TEST_TMPDIR/s.csv" 3 cpu_busy_pct=95 cpu_max_core_pct=96
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv")"
    assert_contains "$out" "too short"
    verdict="$(printf '%s' "$out" | grep -A2 VERDICT | head -3)"
    assert_contains "$verdict" "too short"
}

t_a_baseline_difference_is_the_finding() {
    during_samples "$TEST_TMPDIR/base.csv" 30 cpu_busy_pct=90 cpu_max_core_pct=95
    during_samples "$TEST_TMPDIR/now.csv" 30 cpu_busy_pct=45 cpu_max_core_pct=95
    out="$(du_ --from-samples "$TEST_TMPDIR/now.csv" \
             --baseline "$TEST_TMPDIR/base.csv" --csv)"
    assert_contains "$out" "BASELINE_DRIFT"
}

t_missing_series_are_skipped_with_a_reason() {
    during_samples "$TEST_TMPDIR/s.csv" 30 cpu_ghz= cg_throttled_pct=
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --all)"
    assert_contains "$out" "skipped"
    assert_contains "$out" "no cpufreq information"
}

t_csv_header_matches_why_slow() {
    during_samples "$TEST_TMPDIR/s.csv" 30
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --csv | head -1)"
    assert_eq "$out" "host,ts,rule_id,severity,title,detail,fix"
}

t_rules_and_explain_are_generated() {
    out="$(du_ --rules)"
    assert_contains "$out" "NOT_BOUND"
    assert_contains "$out" "needs:"
    one="$(du_ --explain BOUND_BY)"
    assert_contains "$one" "ceiling for the longest"
    set +e
    du_ --explain NOT_A_RULE >/dev/null 2>&1; rc=$?
    set -e
    assert_status $rc 2
}

t_wrapping_passes_the_commands_status_through() {
    # A drop-in prefix has to be invisible to whatever runs it.
    set +e
    du_ --interval 0.2 -- sh -c 'sleep 0.7; exit 3' >/dev/null 2>&1; rc=$?
    set -e
    assert_status $rc 3
    set +e
    du_ --interval 0.2 -- sh -c 'sleep 0.7' >/dev/null 2>&1; rc=$?
    set -e
    assert_status $rc 0
}

t_exit_code_opts_into_severity_instead() {
    set +e
    du_ --interval 0.5 --exit-code -- sh -c 'sleep 1.2' >/dev/null 2>&1; rc=$?
    set -e
    # The interval is chosen so the severity does not depend on the machine.
    # At 0.2s this asked for 5-6 samples, and both routes to WARN sat on a
    # boundary: SHORT_RUN is WARN only below 5 samples (5-9 is INFO), and
    # NOT_BOUND only at 80% free share, which a loaded runner never reaches.
    # On a busy CI box everything landed at INFO and the status was 0.  At
    # 0.5s the window yields two samples, so SHORT_RUN is WARN whatever else
    # the box happens to be doing -- which is what this case is really
    # about: --exit-code carries the worst severity, and a command that
    # succeeded leaves the status free to do so.
    assert_status $rc 10
}

t_an_interrupt_reports_without_waiting_for_the_command() {
    # The docstring promises ^C still prints the report.  It did not: the
    # run blocked in wait() until the command finished, so a benchmark that
    # traps SIGINT -- make, a JVM, most test harnesses -- held the report
    # hostage for as long as it liked.
    # Not the du_ helper: backgrounding a shell function makes $! the
    # subshell, and the signal would go there instead of to the tool.
    # shellcheck disable=SC2016  # $1 is the inner sh's, not ours
    local started_then_sleep='trap "" INT; : > "$1"; exec sleep 20'
    # The command says when it has been started, so the signal cannot land
    # on an interpreter still coming up, however slow the machine; the
    # second after that is five sampling intervals, for the report to have
    # samples in it.
    "$PY" "$DU" --interval 0.2 -- \
        sh -c "$started_then_sleep" sh "$TEST_TMPDIR/cmd-started" \
        > "$TEST_TMPDIR/int.out" 2>&1 &
    local pid=$!
    wait_for_file "$TEST_TMPDIR/cmd-started" || { kill -9 "$pid" 2>/dev/null; return 1; }
    sleep 1
    kill -INT "$pid" 2>/dev/null
    # Bounded wait: the grace period is 2s, so 6 is generous and a hang
    # fails the case instead of stalling the suite.
    local i=0
    while [ $i -lt 60 ]; do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
        i=$((i + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -9 "$pid" 2>/dev/null
        _fail "still running 6s after the interrupt"
        return 1
    fi
    set +e
    wait "$pid"; rc=$?
    set -e
    assert_status $rc 130
    out="$(cat "$TEST_TMPDIR/int.out")"
    assert_contains "$out" "VERDICT"
    assert_contains "$out" "interrupted"
    # The command was not killed, so the report says where it went.
    assert_contains "$out" "still running as pid"
    # Stopped by the pid the report gives, not by its name: another run of
    # this suite on the same machine has a command of the same name.
    left="$(printf '%s\n' "$out" | sed -n 's/.*still running as pid \([0-9][0-9]*\).*/\1/p' | head -1)"
    [ -n "$left" ] || fail "the report does not say which pid"
    kill -9 "$left" 2>/dev/null || true
}

t_a_signalled_command_reports_what_a_shell_would() {
    # Popen gives -N for a signalled child, and returning that hands the
    # shell 256-N: 254 for a plain ^C, where running the command directly
    # would have given 130.  A drop-in prefix has to agree with the shell.
    set +e
    du_ --interval 0.2 -- sh -c 'sleep 0.7; kill -TERM $$' >/dev/null 2>&1
    rc=$?
    set -e
    assert_status $rc 143
}

t_corrupt_numbers_are_not_measurements() {
    # A NaN or an infinity in a numeric column is corrupt input, and
    # letting one through poisons every mean and threshold downstream.
    during_samples "$TEST_TMPDIR/s.csv" 30 cpu_busy_pct=95 \
        cpu_max_core_pct=97
    "$PY" - "$TEST_TMPDIR/s.csv" <<'EOF'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
for i, r in enumerate(rows):
    if i % 5 == 0:
        r["cpu_busy_pct"] = "1e400"          # inf once parsed
        r["cpu_max_core_pct"] = "nan"
w = csv.DictWriter(open(sys.argv[1], "w"), fieldnames=list(rows[0]),
                   lineterminator="\n")
w.writeheader()
w.writerows(rows)
EOF
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv")"
    assert_not_contains "$out" "inf"
    assert_not_contains "$out" "nan"
    # The samples that are real still carry the run.
    assert_contains "$out" "cpu"
}

t_a_series_without_a_hostname_says_so() {
    printf 'elapsed_s,cpu_busy_pct\n1.0,95\n2.0,95\n' > "$TEST_TMPDIR/n.csv"
    out="$(du_ --from-samples "$TEST_TMPDIR/n.csv" --quiet)"
    assert_contains "$out" "during.py -- ?"
    assert_not_contains "$out" "None"
}

t_a_long_run_still_fits_on_a_line() {
    # A ten-minute run at the default interval is 600 samples, and one
    # character per sample is a 600-character line: unreadable in a
    # terminal and unpasteable into a ticket.
    during_samples "$TEST_TMPDIR/long.csv" 600 cpu_busy_pct=95 \
        cpu_max_core_pct=97
    out="$(du_ --from-samples "$TEST_TMPDIR/long.csv")"
    widest="$(printf '%s' "$out" | awk '{ print length($0) }' | sort -n | tail -1)"
    assert_between "$widest" 0 90
    # The reader has to be told the columns are buckets, not samples.
    assert_contains "$out" "10 per column"
    # A short run is still one column per sample, with no note.
    during_samples "$TEST_TMPDIR/short.csv" 30 cpu_busy_pct=95 \
        cpu_max_core_pct=97
    short="$(du_ --from-samples "$TEST_TMPDIR/short.csv")"
    assert_not_contains "$short" "per column"
}

t_a_failed_command_outranks_a_severity() {
    # Reporting "warn" for a benchmark that never finished would hide a
    # build failure behind a diagnosis of it.
    set +e
    du_ --interval 0.2 --exit-code -- sh -c 'sleep 0.9; exit 7' \
        >/dev/null 2>&1; rc=$?
    set -e
    assert_status $rc 7
}

t_the_series_written_out_reads_back_in() {
    du_ --interval 0.2 --samples "$TEST_TMPDIR/run.csv" \
        -- sh -c 'sleep 1.2' >/dev/null 2>&1
    assert_file_exists "$TEST_TMPDIR/run.csv"
    head="$(head -1 "$TEST_TMPDIR/run.csv")"
    assert_contains "$head" "elapsed_s"
    assert_contains "$head" "cpu_max_core_pct"
    # The analysis is a pure function of the series, so the file alone must
    # reproduce a report with no machine in that state.
    again="$(du_ --from-samples "$TEST_TMPDIR/run.csv")"
    assert_contains "$again" "VERDICT"
}

t_a_window_shorter_than_one_interval_says_so() {
    # The warning is the finding here. It used to be the exit status too:
    # `return child_status or 1` read a successful command's 0 as "no
    # status at all", so a benchmark that got fast enough to finish
    # inside one interval started failing the pipeline this is meant to
    # prefix -- `during -- make bench && ./deploy` quietly stopped
    # deploying, with nothing in the message saying why. This tool is a
    # drop-in prefix or it is nothing: the command's status is the
    # command's, sampled or not.
    set +e
    out="$(du_ --interval 5 -- sh -c 'exit 0' 2>&1)"; rc=$?
    set -e
    assert_contains "$out" "shorter than one"
    # The message names this cause and no other.
    assert_contains "$out" "the first sample was due at 5s"
    assert_contains "$out" "lower --interval"
    assert_not_contains "$out" "--settle"
    assert_not_contains "$out" "interrupted"
    assert_status $rc 0
}

t_a_settle_that_swallows_the_window_is_named_as_the_cause() {
    # The one message used to blame the interval and say to lower it,
    # whatever had happened: with --settle longer than the run, lowering
    # --interval changes nothing.
    local out rc
    set +e
    out="$(du_ --interval 0.2 --settle 5 -- sh -c 'sleep 0.6' 2>&1)"; rc=$?
    set -e
    assert_status $rc 0
    assert_contains "$out" "nothing was sampled: --settle 5 swallowed the window"
    assert_contains "$out" "Shorten --settle, or give the benchmark longer"
    assert_not_contains "$out" "lower --interval"
    # A command gone before the first sample, inside --settle: still the
    # settle, because no interval would have been kept.
    set +e
    out="$(du_ --interval 5 --settle 9 -- sh -c 'exit 0' 2>&1)"; rc=$?
    set -e
    assert_status $rc 0
    assert_contains "$out" "--settle 9 swallowed the window"
}

t_an_interval_under_the_floor_is_a_usage_error() {
    # Two snapshots under 20 ms apart are dropped, so an --interval under
    # that ran the whole window, sampled nothing and exited 1 with advice
    # to lower --interval further.
    local out rc v
    cd "$TEST_TMPDIR"
    for v in 0 0.019 -1 nan inf; do
        set +e
        out="$(du_ --seconds 0.3 --interval "$v" 2>&1)"; rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "--interval"
        assert_contains "$out" "0.02"
        assert_not_contains "$out" "Traceback"
    done
    assert_contains "$(du_ --seconds 0.3 --interval 0 2>&1 || true)" \
        "--interval 0 is under the floor: the least is 0.02 (20 ms)"
    # Refused before the command is started, not after it has run.
    set +e
    out="$(du_ --interval 0 -- sh -c 'touch ran' 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_no_file ran
    # The environment's default is held to the same floor.
    set +e
    out="$(DURING_INTERVAL=0.001 "$PY" "$DU" --seconds 0.3 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "under the floor"
    # The floor itself is accepted, and samples.
    out="$(du_ --seconds 0.4 --interval 0.02 --no-procs --quiet)"
    assert_contains "$out" "VERDICT"
    # Nothing is sampled with --from-samples, --rules or --explain, so
    # the interval is not looked at there.
    during_samples s.csv 30
    out="$(du_ --from-samples s.csv --interval 0 --quiet)"
    assert_contains "$out" "VERDICT"
    assert_contains "$(DURING_INTERVAL=0 "$PY" "$DU" --rules)" "NOT_BOUND"
    assert_contains "$(du_ --help)" "seconds between samples, 0.02 at the least"
}

t_a_short_window_still_reports_a_command_that_failed() {
    # The other half of the same promise: nothing was sampled, and the
    # command's own failure still comes through rather than being
    # flattened to the generic 1.
    set +e
    out="$(du_ --interval 5 -- sh -c 'exit 7' 2>&1)"; rc=$?
    set -e
    assert_contains "$out" "shorter than one"
    assert_status $rc 7
}

t_a_window_with_nothing_sampled_and_no_command_exits_1() {
    # With no command there is no status to pass through, so a window
    # that left no sample is the one case that exits 1. --help names the
    # ways to get there, each is produced here, and the message names the
    # one it was: a --settle that swallows the window, an interrupt
    # before the first sample, and an interrupt inside --settle. An
    # interrupt after samples exist ends the window and reports, exit 0.
    local out rc
    set +e
    out="$(du_ --seconds 0.4 --interval 0.2 --settle 5 2>&1)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "nothing was sampled: --settle 5 swallowed the window"
    assert_contains "$out" "Shorten --settle, or give the window longer"
    assert_not_contains "$out" "lower --interval"
    assert_not_contains "$out" "VERDICT"
    # --exit-code has no finding to speak for either.
    set +e
    du_ --seconds 0.4 --interval 0.2 --settle 5 --exit-code >/dev/null 2>&1
    rc=$?
    set -e
    assert_status $rc 1
    # The signal comes from Python: a bash background job starts with
    # SIGINT ignored. Nothing here sleeps and hopes: /proc/stat is a FIFO,
    # which the sampler opens once per snapshot and only after its SIGINT
    # handler is in place, so a writer that got through has counted one
    # snapshot exactly, however slow the machine is.
    mkdir -p "$TEST_TMPDIR/proc"
    printf 'MemTotal: 1000000 kB\nMemAvailable: 900000 kB\n' \
        > "$TEST_TMPDIR/proc/meminfo"
    mkfifo "$TEST_TMPDIR/proc/stat"
    out="$("$PY" - "$DU" "$TEST_TMPDIR/proc" <<'EOF'
import errno, os, signal, subprocess, sys, time

FIFO = os.path.join(sys.argv[2], "stat")
STAT = (b"cpu  100 0 20 500 5 0 2 10 0 0\ncpu0 100 0 20 500 5 0 2 10 0 0\n"
        b"ctxt 100\nprocesses 5\nprocs_running 1\nprocs_blocked 0\n")


def reader(end):
    """A write end, once the sampler has the FIFO open; None at `end`."""
    while time.time() < end:
        try:
            return os.open(FIFO, os.O_WRONLY | os.O_NONBLOCK)
        except OSError as exc:
            if exc.errno != errno.ENXIO:
                raise
        time.sleep(0.01)
    return None


def snapshots(n, end):
    """Feed n snapshots, each a separate open by the sampler."""
    for _ in range(n):
        fd = reader(end)
        if fd is None:
            return False
        os.write(fd, STAT)
        os.close(fd)
        # ...and wait for that reader to go before counting another.
        while time.time() < end:
            try:
                os.close(os.open(FIFO, os.O_WRONLY | os.O_NONBLOCK))
            except OSError:
                break
            time.sleep(0.005)
    return True


def run(snaps, *flags):
    p = subprocess.Popen([sys.executable, sys.argv[1], "--seconds", "60",
                          "--no-procs", "--proc-root", sys.argv[2],
                          "--sys-root", os.path.join(sys.argv[2], "nosys")]
                         + list(flags),
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    end = time.time() + 30
    if not snapshots(snaps, end):
        p.kill()
        return "never read /proc/stat", p.communicate()[0].decode()
    p.send_signal(signal.SIGINT)
    # A snapshot already under way when the signal lands still has to be
    # fed, or it would wait on the FIFO for good.
    while p.poll() is None and time.time() < end:
        try:
            fd = os.open(FIFO, os.O_WRONLY | os.O_NONBLOCK)
            os.write(fd, STAT)
            os.close(fd)
        except OSError:
            pass
        time.sleep(0.01)
    if p.poll() is None:
        p.kill()
        return "never", p.communicate()[0].decode()
    return p.returncode, p.communicate()[0].decode("utf-8", "replace")

rc, said = run(1, "--interval", "30")
print("before=%s %s" % (rc, "nothing was sampled: interrupted" in said
                        and "before the first sample" in said
                        and "--interval is 30s" in said
                        and "--settle" not in said), said)
rc, said = run(3, "--interval", "0.2", "--settle", "50")
print("settling=%s %s" % (rc, "nothing was sampled: interrupted" in said
                          and "inside the --settle 50" in said
                          and "lower --interval" not in said), said)
rc, said = run(3, "--interval", "0.2")
print("after=%s %s" % (rc, "VERDICT" in said and "interrupted" in said))
EOF
)"
    assert_contains "$out" "before=1 True"
    assert_contains "$out" "settling=1 True"
    assert_contains "$out" "after=0 True"
    out="$(du_ --help)"
    assert_contains "$out" "  1    nothing was sampled: --settle swallowed the window, or Ctrl-C"
    assert_contains "$out" "  2    usage error (an --interval under 0.02 is one)"
}

# A /proc for --proc-root that says how it is mounted, as a real one does
# in self/mountinfo, with one process in it: this user's own, and idle.
#   hidden_proc DIR OPTIONS [CAPEFF]
hidden_proc() {
    local root="$1" opts="$2" cap="${3:-0000000000000000}"
    mkdir -p "$root/self" "$root/4242"
    printf 'cpu  100 0 20 500 5 0 2 10 0 0\ncpu0 100 0 20 500 5 0 2 10 0 0\nctxt 100\nprocesses 5\nprocs_running 1\nprocs_blocked 0\n' \
        > "$root/stat"
    printf 'MemTotal: 1000000 kB\nMemAvailable: 900000 kB\n' > "$root/meminfo"
    printf '4242 (mine) S 1 4242 4242 0 -1 4194304 10 0 0 0 7 3 0 0 20 0 1 0 100 1000 10\n' \
        > "$root/4242/stat"
    printf 'Name:\tpython3\nCapEff:\t%s\n' "$cap" > "$root/self/status"
    printf '22 1 0:21 / /proc rw,nosuid - proc proc rw\n83 57 0:42 / %s rw,relatime - proc proc %s\n' \
        "$(cd "$root" && pwd -P)" "$opts" > "$root/self/mountinfo"
}

# What the sampler makes of that mount: 1 hidden, 0 not, None unknown.
hidden_says() {
    "$PY" - "$DU" "$1" <<'EOF'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("du", sys.argv[1])
du = importlib.util.module_from_spec(spec); spec.loader.exec_module(du)
du.PROC = sys.argv[2]
print(du.procs_hidden())
EOF
}

t_a_proc_that_hides_other_users_is_not_a_clean_pass() {
    # On a /proc mounted hidepid=2 another user's process is not listed at
    # all. The sampler found nobody, wrote top_cpu_pct 0, and INTRUDER
    # passed, on a run that could not have seen it if something had.
    local p="$TEST_TMPDIR/proc" out
    # A group this user is not in: the mount's gid= group is exempt.
    hidden_proc "$p" "rw,gid=987654321,hidepid=invisible"
    cd "$TEST_TMPDIR"
    du_ --seconds 0.7 --interval 0.2 --proc-root "$p" --sys-root nosys \
        --samples hid.csv --json hid.json --all --no-timeline > hid.txt
    out="$(cat hid.txt)"
    assert_contains "$out" "skipped   something else ran"
    assert_contains "$out" "other users' processes could not be seen"
    assert_contains "$out" "hidepid"
    assert_eq "$("$PY" -c '
import json, sys
d = json.load(open(sys.argv[1]))
why = [s["reason"] for s in d["skipped"] if s["rule_id"] == "INTRUDER"]
print(len(why), "hidepid" in (why or [""])[0], d["summary"]["run.procs_hidden"],
      [f["rule_id"] for f in d["findings"]].count("INTRUDER"))' hid.json)" \
        "1 True True 0"
    # The series carries the fact, so re-analysing it says the same.
    assert_eq "$("$PY" -c '
import csv, sys
print(sorted(set(r["procs_hidden"] for r in csv.DictReader(open(sys.argv[1])))))' \
        hid.csv)" "['1']"
    out="$(du_ --from-samples hid.csv --all)"
    assert_contains "$out" "skipped   something else ran"
    assert_contains "$out" "hidepid"
    # The same directory mounted without hidepid: sampled, nobody found,
    # and that is a pass.
    hidden_proc "$p" "rw"
    du_ --seconds 0.7 --interval 0.2 --proc-root "$p" --sys-root nosys \
        --samples seen.csv --json seen.json --quiet >/dev/null
    assert_eq "$("$PY" -c '
import csv, json, sys
d = json.load(open(sys.argv[1]))
print([s["rule_id"] for s in d["skipped"]].count("INTRUDER"),
      d["summary"]["run.procs_hidden"],
      sorted(set(r["procs_hidden"] for r in csv.DictReader(open(sys.argv[2])))))' \
        seen.json seen.csv)" "0 False ['0']"
    # --no-procs looks at no process, so it has nothing to say about the
    # mount: the column is blank and the skip is the one it always was.
    hidden_proc "$p" "rw,gid=987654321,hidepid=invisible"
    du_ --seconds 0.7 --interval 0.2 --proc-root "$p" --sys-root nosys \
        --no-procs --samples off.csv --all > off.txt
    assert_contains "$(cat off.txt)" "no process was sampled"
    assert_not_contains "$(cat off.txt)" "hidepid"
}

t_a_hidden_proc_still_names_one_of_your_own() {
    # Hidden is not blind: this user's own processes are still listed, and
    # one that stands out is still a finding. Only "found nobody" stops
    # being a pass. A series from before the column existed has it blank,
    # and reads as it always did.
    cd "$TEST_TMPDIR"
    "$PY" - "$DU" <<'EOF'
import csv, importlib.util, sys
spec = importlib.util.spec_from_file_location("du", sys.argv[1])
du = importlib.util.module_from_spec(spec); spec.loader.exec_module(du)


def series(path, hidden, busy):
    with open(path, "w") as fh:
        w = csv.DictWriter(fh, fieldnames=du.SAMPLE_FIELDS, restval="",
                           lineterminator="\n")
        w.writeheader()
        for i in range(30):
            row = {"host": "box", "ts": 1000 + i, "elapsed_s": i + 1,
                   "cpu_busy_pct": "90.0", "cpu_max_core_pct": "95.0",
                   "cpu_cores": 8, "top_cpu_pct": "0.000",
                   "procs_hidden": hidden}
            if busy and 15 <= i < 18:
                row["top_comm"], row["top_cpu_pct"] = "backup", "70.000"
            elif busy is None:
                # Something of this user's, never enough to be a finding.
                row["top_comm"], row["top_cpu_pct"] = "sshd", "3.000"
            w.writerow(row)

series("mine.csv", 1, True)
series("quiet.csv", 1, None)
series("open.csv", 0, None)
series("old.csv", "", None)
EOF
    out="$(du_ --from-samples mine.csv --all)"
    assert_contains "$out" "backup took 70% CPU"
    assert_not_contains "$out" "skipped   something else ran"
    out="$(du_ --from-samples quiet.csv --all)"
    assert_contains "$out" "skipped   something else ran"
    assert_contains "$out" "hidepid"
    for f in open.csv old.csv; do
        out="$(du_ --from-samples "$f" --all)"
        assert_not_contains "$out" "skipped   something else ran"
        assert_not_contains "$out" "hidepid"
    done
}

t_hidden_is_read_from_the_mount_not_guessed_from_the_pid_list() {
    # Every way this could cry wolf, or stay quiet, on one page. The
    # fixture lists one process, this user's, and no pid 1: the ordinary
    # look of a container that runs everything as one user, and of a
    # hidepid mount seen from outside the exempt group.
    local p="$TEST_TMPDIR/proc" full=000001ffffffffff
    # Not a procfs this process can identify: nothing is claimed.
    mkdir -p "$p"
    assert_eq "$(hidden_says "$p")" "None"
    # An ordinary mount, with or without the option spelt out.
    hidden_proc "$p" "rw";                     assert_eq "$(hidden_says "$p")" "0"
    hidden_proc "$p" "rw,hidepid=0";           assert_eq "$(hidden_says "$p")" "0"
    hidden_proc "$p" "rw,hidepid=off";         assert_eq "$(hidden_says "$p")" "0"
    # Each spelling of each level, as old kernels and new ones print them.
    local mode
    for mode in 1 2 4 noaccess invisible ptraceable; do
        hidden_proc "$p" "rw,gid=987654321,hidepid=$mode"
        assert_eq "$(hidden_says "$p")" "1"
    done
    # The mount's gid= group is exempt...
    hidden_proc "$p" "rw,gid=$(id -g),hidepid=2"
    assert_eq "$(hidden_says "$p")" "0"
    # ...but not under hidepid=4, which asks only what could be ptraced.
    hidden_proc "$p" "rw,gid=$(id -g),hidepid=4"
    assert_eq "$(hidden_says "$p")" "1"
    # CAP_SYS_PTRACE is exempt where it reaches pid 1, and proves nothing
    # where it does not (a user namespace's capabilities stop at its edge).
    hidden_proc "$p" "rw,gid=987654321,hidepid=2" "$full"
    assert_eq "$(hidden_says "$p")" "1"
    mkdir -p "$p/1"
    printf '1 (init) S 0 1 1 0 -1 4194560 10 0 0 0 7 3 0 0 20 0 1 0 100 1000 10\n' \
        > "$p/1/stat"
    assert_eq "$(hidden_says "$p")" "0"
    # A pid 1 that can be read, and is this user's, without the
    # capability: a pid namespace of one's own, where "pid 1 is listed"
    # says nothing about anybody else. Still hidden.
    hidden_proc "$p" "rw,gid=987654321,hidepid=2"
    assert_eq "$(hidden_says "$p")" "1"
    # Some other procfs mounted hidepid is not this one.
    printf '83 57 0:42 / /somewhere/else rw - proc proc rw,hidepid=2\n' \
        > "$p/self/mountinfo"
    assert_eq "$(hidden_says "$p")" "None"
    # A mount point with a space in it is written with an octal escape.
    local sp="$TEST_TMPDIR/a b"
    hidden_proc "$sp" "rw,gid=987654321,hidepid=2"
    "$PY" - "$sp/self/mountinfo" <<'EOF'
import sys
text = open(sys.argv[1]).read().replace("a b", "a\\040b")
open(sys.argv[1], "w").write(text)
EOF
    assert_eq "$(hidden_says "$sp")" "1"
}

t_a_real_hidepid_mount_is_reported_and_an_ordinary_one_is_not() {
    # The same question asked of the kernel rather than of a fixture: a
    # second procfs mounted in a mount namespace of its own, read through
    # --proc-root by a user with no capability and no group. Needs root
    # and a kernel that lets it mount; anywhere else the fixtures above
    # are the test.
    local mnt="$TEST_TMPDIR/hp" sh="$TEST_TMPDIR/mounted.sh" out
    local as=(setpriv --reuid 65534 --regid 65534 --clear-groups)
    [ "$(id -u)" -eq 0 ] || return 0
    command -v unshare >/dev/null || return 0
    command -v setpriv >/dev/null || return 0
    mkdir -p "$mnt"
    chmod 755 "$TEST_TMPDIR" "$mnt"
    # mounted.sh OPTIONS COMMAND...: mount it, then run the command on it.
    cat > "$sh" <<EOF
mount -t proc -o "\$1" proc "$mnt" || exit 9
shift
[ \$# -gt 0 ] || exit 0
exec "\$@" --proc-root "$mnt" --seconds 0.7 --interval 0.2 --all --no-timeline
EOF
    unshare -m sh "$sh" hidepid=2 2>/dev/null || return 0
    "${as[@]}" "$PY" "$DU" --version >/dev/null 2>&1 || return 0
    "${as[@]}" test -x "$mnt" || return 0
    out="$(unshare -m sh "$sh" hidepid=2 "${as[@]}" "$PY" "$DU")"
    assert_contains "$out" "skipped   something else ran"
    assert_contains "$out" "hidepid"
    out="$(unshare -m sh "$sh" hidepid=1 "${as[@]}" "$PY" "$DU")"
    assert_contains "$out" "skipped   something else ran"
    # The same user, exempted by the mount's gid=, sees everybody.
    out="$(unshare -m sh "$sh" hidepid=2,gid=65534 "${as[@]}" "$PY" "$DU")"
    assert_not_contains "$out" "skipped   something else ran"
    # Root is in group 0, which a mount with no gid= exempts.
    out="$(unshare -m sh "$sh" hidepid=2 "$PY" "$DU")"
    assert_not_contains "$out" "skipped   something else ran"
    # And an ordinary mount hides nothing from anybody.
    out="$(unshare -m sh "$sh" hidepid=0 "${as[@]}" "$PY" "$DU")"
    assert_contains "$out" "VERDICT"
    assert_not_contains "$out" "skipped   something else ran"
    assert_not_contains "$out" "hidepid"
}

t_asking_for_neither_a_command_nor_a_window_is_a_usage_error() {
    set +e
    du_ >/dev/null 2>&1; rc=$?
    set -e
    assert_status $rc 2
}

t_a_device_whose_counters_reset_leaves_the_row_blank() {
    # A disk removed and re-added, or a veth recreated, keeps its name and
    # starts its counters again from zero. Subtracting anyway wrote a
    # negative utilisation and a negative Mb/s into the series, and the
    # analysis then read that sample as the quietest moment of the run.
    # Blank stays blank is the rule the CPU and swap counters already
    # follow.
    mkdir -p "$TEST_TMPDIR/proc/net"
    printf 'cpu  100 0 20 500 5 0 2 10 0 0\ncpu0 100 0 20 500 5 0 2 10 0 0\nctxt 100\nprocesses 5\nprocs_running 1\nprocs_blocked 0\n' \
        > "$TEST_TMPDIR/proc/stat"
    printf 'MemTotal: 1000000 kB\nMemAvailable: 900000 kB\n' \
        > "$TEST_TMPDIR/proc/meminfo"
    printf '   8 0 sda 900000 0 8000000 500000 700000 0 6000000 400000 0 900000 1400000\n' \
        > "$TEST_TMPDIR/proc/diskstats"
    # Built whole and moved into place: the sampler is reading this file
    # while the reset rewrites it, and three appends leave a window where
    # eth0 is simply absent -- which is a different fact from a reset.
    netdev() {
        {
            printf 'Inter-|   Receive                                |  Transmit\n'
            printf ' face |bytes packets errs drop fifo frame compressed multicast|bytes packets errs drop fifo colls carrier compressed\n'
            printf '  eth0: %s 0 0 0 0 0 0 %s 0 0 0 0 0 0\n' "$1 $2" "$3 $4"
        } > "$TEST_TMPDIR/proc/net/dev.new"
        mv "$TEST_TMPDIR/proc/net/dev.new" "$TEST_TMPDIR/proc/net/dev"
    }
    netdev 900000000 900000 800000000 800000
    # The reset lands a second in, with three seconds of sampling left
    # after it.  It used to land at 1.2s of a 2s run, which is fine on an
    # idle box and a coin toss on a loaded CI runner: the reset only has
    # to slip past the last sample for the case to see no straddling pair
    # at all.  Only one sample has to span it, so the slack is free.
    ( sleep 1
      printf '   8 0 sda 12 0 90 8 5 0 40 3 0 11 19\n' \
          > "$TEST_TMPDIR/proc/diskstats"
      netdev 500 5 400 4 ) &
    du_ --seconds 4 --interval 0.5 --proc-root "$TEST_TMPDIR/proc" \
        --sys-root "$TEST_TMPDIR/nosys" --no-procs \
        --samples "$TEST_TMPDIR/s.csv" --quiet >/dev/null 2>&1
    wait
    # Nothing in the series may be negative, and the pair that straddled
    # the reset carries no disk or network figure at all.
    assert_not_contains "$(cat "$TEST_TMPDIR/s.csv")" ",-"
    "$PY" -c "
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
blank = [r for r in rows if not r['disk_util_pct'] and not r['net_mbps']]
sys.exit(0 if blank else 1)" "$TEST_TMPDIR/s.csv" \
        || fail "the sample spanning the reset should carry no disk or net figure"
}

# One /proc/diskstats holding a disk of every kind of name, each row busy
# for MS of the second between two reads (0 where not named), and what the
# sampler then calls the busiest: the name, then every name it counted.
#   busiest_disk SYSROOT NAME=MS...
busiest_disk() {
    "$PY" - "$DU" "$TEST_TMPDIR/proc" "$@" <<'EOF'
import importlib.util, io, os, sys
spec = importlib.util.spec_from_file_location("du", sys.argv[1])
du = importlib.util.module_from_spec(spec); spec.loader.exec_module(du)
du.PROC, du.SYS = sys.argv[2], sys.argv[3]
busy = dict((a.split("=")[0], int(a.split("=")[1])) for a in sys.argv[4:])
names = ["sda", "sda1", "nvme0n1", "nvme0n1p1", "nvme0n10", "nvme0n10p2",
         "nvme1c1n1", "mmcblk0", "mmcblk0p1", "mmcblk0boot0", "dm-0",
         "loop0", "md0", "md0p1", "bcache0", "ubda1"]
names += sorted(set(busy) - set(names))


def write(moved):
    # major minor name reads merged sectors ms writes merged sectors ms
    # inflight io_ms weighted_ms
    with io.open(os.path.join(du.PROC, "diskstats"), "w") as f:
        for n in names:
            ms = 1000 + (busy.get(n, 0) if moved else 0)
            f.write(u"   0 0 %s %d 0 %d 0 0 0 0 0 0 %d %d\n"
                    % (n, ms, ms, ms, ms))


if not os.path.isdir(du.PROC):
    os.makedirs(du.PROC)
write(False)
prev = du.snapshot(False)
write(True)
cur = du.snapshot(False)
cur["t"] = prev["t"] + 1.0
print(du.derive(prev, cur, 1.0, "h")["disk"], " ".join(sorted(cur["disk"])))
EOF
}

t_the_busiest_disk_is_a_disk_not_one_of_its_partitions() {
    # A partition's line in diskstats is its disk's I/O over again, so only
    # the disk is counted. The test for one knew sda1 and took nvme0n1p1
    # and mmcblk0p1 for disks: the partition was counted beside its disk
    # and, the busier of the two by a tick, named instead of it.
    local out
    out="$(busiest_disk "$TEST_TMPDIR/nosys" sda=50 sda1=50 nvme0n1=100 nvme0n1p1=300)"
    assert_eq "${out%% *}" "nvme0n1"
    # Every name counted, with no /sys to ask: no partition, nothing built
    # on other disks (dm-0, md0), no one path of a multipath namespace.
    assert_eq "${out#* }" "bcache0 mmcblk0 mmcblk0boot0 nvme0n1 nvme0n10 sda ubda1"
}

t_the_tenth_nvme_namespace_is_a_disk() {
    # nvme0n10 is a namespace of its own. Read as "nvme0n1" and a partition
    # number, it was left out, and the busiest disk on the box was whichever
    # came second -- here its own partition, which was not left out.
    local out
    out="$(busiest_disk "$TEST_TMPDIR/nosys" sda=50 sda1=50 nvme0n10=300 nvme0n10p2=300)"
    assert_eq "${out%% *}" "nvme0n10"
}

t_an_mmc_partition_is_not_the_busiest_disk() {
    local out
    out="$(busiest_disk "$TEST_TMPDIR/nosys" sda=50 sda1=50 mmcblk0=100 mmcblk0p1=300)"
    assert_eq "${out%% *}" "mmcblk0"
    # The card's boot area is no partition of it: a device of its own,
    # whose I/O is counted nowhere else.
    out="$(busiest_disk "$TEST_TMPDIR/nosys" sda=50 mmcblk0boot0=300)"
    assert_eq "${out%% *}" "mmcblk0boot0"
}

t_a_raid_or_mapped_device_is_not_counted_over_its_disks() {
    # An md array or a device-mapper volume is the disks under it seen
    # again; the disk that is at its limit is the one to name.
    local out
    out="$(busiest_disk "$TEST_TMPDIR/nosys" sda=200 sda1=200 md0=300 md0p1=300 dm-0=300 nvme1c1n1=300)"
    assert_eq "${out%% *}" "sda"
}

t_sys_says_what_a_name_cannot() {
    # Where /sys has the device it is believed over the name: "partition"
    # marks a partition whatever it is called, and a device that lists
    # others under "slaves" is built on them.
    local s="$TEST_TMPDIR/sys/class/block" out
    mkdir -p "$s/sda" "$s/ubda1" "$s/bcache0/slaves/sda" "$s/weird9p9/slaves"
    : > "$s/ubda1/partition"
    out="$(busiest_disk "$TEST_TMPDIR/sys" sda=100 ubda1=300 bcache0=300 weird9p9=50)"
    assert_eq "${out%% *}" "sda"
    # weird9p9 is in /sys as a disk with nothing under it, so it is one,
    # though its name alone would have made it a partition.
    assert_eq "${out#* }" "mmcblk0 mmcblk0boot0 nvme0n1 nvme0n10 sda weird9p9"
}

t_going_quiet_for_a_moment_is_not_the_limit_moving() {
    # SHIFTED means the *kind* of limit changed -- cpu-bound early,
    # io-bound late -- and its advice is to benchmark the phases apart.
    # Counting stretches rather than distinct limits made one quiet sample
    # in the middle of a cpu-bound run read as cpu -> free -> cpu, so the
    # finding fired one line under a verdict naming a single bottleneck.
    cd "$TEST_TMPDIR"
    "$PY" - "$DU" > dip.csv <<'EOF'
import csv, importlib.util, sys
spec = importlib.util.spec_from_file_location("du", sys.argv[1])
du = importlib.util.module_from_spec(spec); spec.loader.exec_module(du)
w = csv.DictWriter(sys.stdout, fieldnames=du.SAMPLE_FIELDS, restval="",
                   lineterminator="\n")
w.writeheader()
for i in range(20):
    busy = 10.0 if i == 9 else 95.0          # one quiet sample in the middle
    w.writerow({"host": "box", "ts": 1000 + i, "elapsed_s": i,
                "cpu_busy_pct": "%.1f" % busy, "cpu_cores": 8})
EOF
    out="$(du_ --from-samples dip.csv)"
    assert_not_contains "$out" "the limit moved: "
    # ...and a run that really does change limits still says so.
    "$PY" - "$DU" > two.csv <<'EOF'
import csv, importlib.util, sys
spec = importlib.util.spec_from_file_location("du", sys.argv[1])
du = importlib.util.module_from_spec(spec); spec.loader.exec_module(du)
w = csv.DictWriter(sys.stdout, fieldnames=du.SAMPLE_FIELDS, restval="",
                   lineterminator="\n")
w.writeheader()
for i in range(20):
    row = {"host": "box", "ts": 1000 + i, "elapsed_s": i, "cpu_cores": 8}
    if i < 10:
        row["cpu_busy_pct"] = "95.0"
    else:
        row["cpu_busy_pct"] = "20.0"
        row["disk_util_pct"] = "97.0"
    w.writerow(row)
EOF
    out="$(du_ --from-samples two.csv)"
    assert_contains "$out" "the limit moved: "
}

echo "during"
t_a_foreign_csv_is_not_a_quiet_healthy_run() {
    # A file with none of the columns a sample carries is some other CSV.
    # Analysing it classified every row as "not bound" and printed a
    # confident "this box was not the bottleneck" from data that measured
    # nothing.
    printf 'a,b\n1,2\n' > "$TEST_TMPDIR/foreign.csv"
    rc=0
    out="$(du_ --from-samples "$TEST_TMPDIR/foreign.csv" 2>&1)" || rc=$?
    assert_status $rc 2
    assert_contains "$out" "none of the columns"
    assert_not_contains "$out" "not the bottleneck"
}

t_a_dash_is_stdout_not_a_file() {
    # `resolve --json -` once wrote a file called `-` in the current
    # directory, and one was committed to the repository by accident
    #.  `-` is stdout, as it is in reckon, and prints what the
    # bare flag prints.
    # during has three such flags: --samples is the third.
    during_samples "$TEST_TMPDIR/s.csv" 30
    cd "$TEST_TMPDIR"
    a="$(du_ --from-samples s.csv --samples -)"
    assert_contains "$a" "ts,"
    assert_not_contains "$a" "VERDICT"
    assert_eq "$a" "$(du_ --from-samples s.csv --samples)"
    a="$(du_ --from-samples s.csv --csv - | cut -d, -f1,3-)"
    assert_contains "$a" "host,rule_id,severity"
    assert_eq "$a" "$(du_ --from-samples s.csv --csv | cut -d, -f1,3-)"
    a="$(du_ --from-samples s.csv --json - | grep -v '"ts":')"
    assert_contains "$a" '"findings"'
    assert_eq "$a" "$(du_ --from-samples s.csv --json | grep -v '"ts":')"
    assert_no_file "$TEST_TMPDIR/-"
}


t_a_recorded_numa_node_of_zero_does_not_crash() {
    # a run read back from its CSV gives net_numa as the text "0",
    # and NIC_NUMA formatted it with %d: a traceback, not a finding.
    during_samples "$TEST_TMPDIR/s.csv" 30 net_if=eth0 net_numa=0
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --all)"
    assert_contains "$out" "NUMA node 0"
    assert_not_contains "$out" "Traceback"
}

# --- what the book found ------------------------------------------

# Thirty samples, the first eleven a ramp: 37% warmup, which is a WARN.
long_warmup() {
    during_samples "$1" 30 \
        cpu_busy_pct=10,16,22,28,34,40,46,52,58,64,70,76,82,88,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90 \
        cpu_max_core_pct=12,18,24,30,36,42,48,54,60,66,72,78,84,90,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95
}

t_environment_values_are_refused_by_name() {
    # DURING_INTERVAL=1s was float('1s'): a ValueError traceback, exit 1,
    # even for --help.  DURING_MIN_SEVERITY=warning got through argparse,
    # which never checks a default against its choices, and was a KeyError.
    for v in SECONDS INTERVAL SETTLE EXPECT_MBPS RTT_MS; do
        set +e
        out="$(env "DURING_$v=1s" "$PY" "$DU" --help 2>&1)"; rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "DURING_$v is not a number: '1s'"
        assert_not_contains "$out" "Traceback"
    done
    during_samples "$TEST_TMPDIR/s.csv" 10
    set +e
    out="$(DURING_MIN_SEVERITY=warning du_ --from-samples "$TEST_TMPDIR/s.csv" 2>&1)"
    rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "DURING_MIN_SEVERITY is not one of info, warn, critical"
    # Every one of them is in --help.
    help="$(du_ --help)"
    for v in SECONDS INTERVAL SETTLE MIN_SEVERITY EXPECT_MBPS RTT_MS PROC SYS; do
        assert_contains "$help" "DURING_$v"
    done
}

t_the_report_prints_beside_a_file() {
    # --csv FILE and --json FILE silenced the report although nothing else
    # was on stdout.  Only a document on stdout keeps it off.
    during_samples "$TEST_TMPDIR/s.csv" 30
    cd "$TEST_TMPDIR"
    out="$(du_ --from-samples s.csv --csv f.csv --json f.json)"
    assert_contains "$out" "VERDICT"
    assert_contains "$(head -1 f.csv)" "host,ts,rule_id"
    out="$(du_ --from-samples s.csv --csv)"
    assert_eq "$(printf '%s\n' "$out" | head -1)" "host,ts,rule_id,severity,title,detail,fix"
    assert_not_contains "$out" "VERDICT"
    out="$(du_ --from-samples s.csv --json f2.json --csv -)"
    assert_not_contains "$out" "VERDICT"
}

t_settle_applies_to_a_saved_series() {
    # --settle was ignored with --from-samples, so re-analysing a run with
    # its warmup cut, as WARMUP advises, reported the same warmup again.
    long_warmup "$TEST_TMPDIR/s.csv"
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --csv)"
    assert_contains "$out" "WARMUP"
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --settle 15 --csv)"
    assert_not_contains "$out" "WARMUP"
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --settle 15 --quiet)"
    assert_contains "$out" "16s window, 16 samples"
    set +e
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --settle 90 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "--settle 90 leaves nothing of"
}

t_the_window_is_what_the_samples_span() {
    # The header read the window off the last row's elapsed time, so a
    # series with its first rows cut still claimed the whole run.
    during_samples "$TEST_TMPDIR/all.csv" 60
    { head -1 "$TEST_TMPDIR/all.csv"; tail -30 "$TEST_TMPDIR/all.csv"; } \
        > "$TEST_TMPDIR/cut.csv"
    out="$(du_ --from-samples "$TEST_TMPDIR/cut.csv" --quiet)"
    assert_contains "$out" "30s window, 30 samples"
    out="$(du_ --from-samples "$TEST_TMPDIR/all.csv" --quiet)"
    assert_contains "$out" "60s window, 60 samples"
    during_samples "$TEST_TMPDIR/one.csv" 1
    out="$(du_ --from-samples "$TEST_TMPDIR/one.csv" --quiet)"
    assert_contains "$out" ", 1 sample"
    assert_not_contains "$out" "1 samples"
}

t_process_sampling_that_found_no_one_is_not_off() {
    # A sample where no other process was busy left top_cpu_pct blank,
    # exactly as --no-procs does, so --all said "per-process sampling is
    # off" on a run that sampled every process and found nobody.
    during_samples "$TEST_TMPDIR/s.csv" 30 top_cpu_pct=0.0
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --all)"
    assert_not_contains "$out" "sampling is off"
    assert_not_contains "$out" "no process was sampled"
    during_samples "$TEST_TMPDIR/off.csv" 30
    out="$(du_ --from-samples "$TEST_TMPDIR/off.csv" --all)"
    assert_contains "$out" "no process was sampled"
    # The sampler writes the zero itself.
    cd "$TEST_TMPDIR"
    du_ --interval 0.2 --samples live.csv --quiet -- sleep 1 >/dev/null
    assert_eq "$("$PY" -c 'import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
print(len([r for r in rows if r["top_cpu_pct"] == ""]))' live.csv)" "0"
}

t_a_long_warmup_is_a_reason_not_to_trust_the_number() {
    # WARMUP at WARN -- a third of the run or more -- was left out of the
    # verdict's trust lead, which went straight to the bottleneck.
    long_warmup "$TEST_TMPDIR/s.csv"
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --quiet)"
    verdict="$(printf '%s' "$out" | grep -A2 VERDICT | head -3)"
    assert_contains "$verdict" "Much of this run was warmup"
    # Below a third it is INFO, and the bottleneck still leads.
    during_samples "$TEST_TMPDIR/info.csv" 30 \
        cpu_busy_pct=10,20,30,40,50,60,70,80,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90,90 \
        cpu_max_core_pct=12,24,36,48,60,72,84,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95,95
    out="$(du_ --from-samples "$TEST_TMPDIR/info.csv" --quiet)"
    assert_not_contains "$out" "Much of this run was warmup"
}

t_min_severity_hides_findings_not_the_verdict() {
    # --min-severity shapes the printout only.  With every finding hidden,
    # the verdict still named the WARN and WHAT TO DO NEXT said "Nothing
    # about this run looks untrustworthy".
    long_warmup "$TEST_TMPDIR/s.csv"
    set +e
    out="$(du_ --from-samples "$TEST_TMPDIR/s.csv" --min-severity critical \
             --exit-code)"; rc=$?
    set -e
    assert_status $rc 10
    assert_contains "$out" "Much of this run was warmup"
    assert_contains "$out" "2 findings below CRITICAL not shown"
    assert_not_contains "$out" "looks untrustworthy"
    assert_contains "$(du_ --from-samples "$TEST_TMPDIR/s.csv" \
                         --min-severity critical --csv)" "WARMUP,WARN"
}

t_a_reader_that_has_gone_is_not_a_traceback() {
    # `during --rules | head` ended in a BrokenPipeError traceback and
    # status 1.  A reader that stops reading is ordinary: nothing on
    # stderr and status 0.
    out="$(to_a_closed_pipe "$PY" "$DU" --rules)"
    assert_eq "$out" "status=0"
    out="$(to_a_closed_pipe "$PY" "$DU" --version)"
    assert_eq "$out" "status=0"
    # ...and --exit-code is no exception: nobody is left to read what
    # the 10 would have been about.
    long_warmup "$TEST_TMPDIR/s.csv"
    rc=0; du_ --from-samples "$TEST_TMPDIR/s.csv" --exit-code >/dev/null || rc=$?
    assert_status "$rc" 10
    out="$(to_a_closed_pipe "$PY" "$DU" --from-samples "$TEST_TMPDIR/s.csv" \
             --exit-code)"
    assert_eq "$out" "status=0"
}

t_a_reader_that_has_gone_does_not_cost_the_command_its_status() {
    # during is a prefix: `during -- make bench | head` under pipefail
    # has to fail exactly when make did.  The command has run to its end
    # by the time the report finds nobody reading -- the marker is the
    # last thing it does -- and its status is still what during exits
    # with, --exit-code or not.
    cd "$TEST_TMPDIR"
    out="$(to_a_closed_pipe "$PY" "$DU" --interval 0.05 --exit-code -- \
             sh -c 'sleep 0.5; echo done > marker; exit 7')"
    assert_not_contains "$out" "Traceback"
    assert_not_contains "$out" "BrokenPipeError"
    assert_contains "$out" "status=7"
    assert_eq "$(cat marker)" "done"
}

run_test "no ceiling means not the bottleneck" t_a_run_at_no_ceiling_says_the_box_was_not_the_bottleneck
run_test "a pinned core is not an idle box"    t_a_pinned_core_is_not_an_idle_box
run_test "a saturated box is cpu bound"        t_a_saturated_box_is_cpu_bound_not_serialised
run_test "trust outranks attribution"          t_trust_outranks_attribution_in_the_verdict
run_test "warmup separated from steady"        t_warmup_is_separated_from_the_steady_window
run_test "a steady run reports no warmup"      t_a_steady_run_reports_no_warmup
run_test "an interloper is named"              t_an_interloper_is_named
t_traffic_that_was_not_yours_is_a_finding() {
    # The CPU equivalent (INTRUDER) has always been checked; the link was
    # not, and a backup stream through the same interface leaves no trace
    # in the benchmark's own output.
    during_samples "$TEST_TMPDIR/run.csv" 40 net_mbps=4200
    out="$(du_ --from-samples "$TEST_TMPDIR/run.csv" --expect-mbps 1000)"
    assert_contains "$out" "traffic that was not yours"
    assert_contains "$out" "4200 Mbit/s"
    # Trust outranks attribution: a contaminated window leads the verdict.
    # Short fragment -- the verdict is wrapped at 76 columns.
    assert_contains "$out" "measurement of both"
}

t_a_link_carrying_what_you_sent_is_not_a_finding() {
    during_samples "$TEST_TMPDIR/run.csv" 40 net_mbps=1020
    assert_not_contains "$(du_ --from-samples "$TEST_TMPDIR/run.csv" \
        --expect-mbps 1000 --csv)" "NET_INTRUDER"
}

t_the_intruder_severity_scales_with_how_much_was_not_yours() {
    during_samples "$TEST_TMPDIR/some.csv" 40 net_mbps=1400
    during_samples "$TEST_TMPDIR/lots.csv" 40 net_mbps=2500
    assert_contains "$(du_ --from-samples "$TEST_TMPDIR/some.csv" \
        --expect-mbps 1000 --csv)" "NET_INTRUDER,INFO"
    assert_contains "$(du_ --from-samples "$TEST_TMPDIR/lots.csv" \
        --expect-mbps 1000 --csv)" "NET_INTRUDER,WARN"
}

t_without_an_expectation_the_link_check_says_why_it_skipped() {
    during_samples "$TEST_TMPDIR/run.csv" 40 net_mbps=4200
    out="$(du_ --from-samples "$TEST_TMPDIR/run.csv" --all)"
    assert_contains "$out" "--expect-mbps"
}


# --- the other end ---------------------------------------------------------

t_a_generator_at_its_ceiling_is_what_the_test_measured() {
    # The composing guide has described this case since before anything
    # computed it: a generator at a ceiling while the target idles means
    # the benchmark measured the generator.
    during_samples "$TEST_TMPDIR/gen.csv" 30 host=loadgen cpu_busy_pct=97 \
        cpu_max_core_pct=99
    during_samples "$TEST_TMPDIR/tgt.csv" 30 host=target
    out="$(du_ --from-samples "$TEST_TMPDIR/tgt.csv" \
             --peer-samples "$TEST_TMPDIR/gen.csv")"
    # Short fragments only: the report wraps at 76 columns, so anything
    # longer straddles a line break and never matches.
    assert_contains "$out" "loadgen was, at its"
    assert_contains "$out" "The result describes that machine"
}

t_a_bound_box_does_not_blame_the_peer() {
    # This end at a ceiling is this end's finding, whatever the peer did.
    during_samples "$TEST_TMPDIR/peer.csv" 30 host=peerbox cpu_busy_pct=97 \
        cpu_max_core_pct=99
    during_samples "$TEST_TMPDIR/me.csv" 30 host=mine cpu_busy_pct=96 \
        cpu_max_core_pct=98
    out="$(du_ --from-samples "$TEST_TMPDIR/me.csv" \
             --peer-samples "$TEST_TMPDIR/peer.csv" --csv)"
    assert_not_contains "$out" "PEER_WAS_THE_LIMIT"
}

t_neither_end_bound_is_a_finding_neither_could_reach() {
    during_samples "$TEST_TMPDIR/peer.csv" 30 host=peerbox
    during_samples "$TEST_TMPDIR/me.csv" 30 host=mine
    out="$(du_ --from-samples "$TEST_TMPDIR/me.csv" \
             --peer-samples "$TEST_TMPDIR/peer.csv")"
    assert_contains "$out" "Neither this box nor peerbox"
    assert_contains "$out" "between them or inside the application"
}

t_two_runs_that_did_not_overlap_cannot_be_compared() {
    # Trust outranks attribution again: comparing two windows that never
    # coincided says nothing about which end was the limit.
    during_samples "$TEST_TMPDIR/peer.csv" 30 host=peerbox \
        cpu_busy_pct=97 cpu_max_core_pct=99 "ts=1000000..1000030"
    during_samples "$TEST_TMPDIR/me.csv" 30 host=mine "ts=2000000..2000030"
    out="$(du_ --from-samples "$TEST_TMPDIR/me.csv" \
             --peer-samples "$TEST_TMPDIR/peer.csv")"
    assert_contains "$out" "not watched over the same window"
    assert_contains "$(du_ --from-samples "$TEST_TMPDIR/me.csv" \
        --peer-samples "$TEST_TMPDIR/peer.csv" --csv)" \
        "PEER_NOT_CONCURRENT,CRITICAL"
}

t_a_partial_overlap_is_a_warning_not_a_refusal() {
    during_samples "$TEST_TMPDIR/peer.csv" 30 host=peerbox \
        "ts=1000000..1000030"
    during_samples "$TEST_TMPDIR/me.csv" 30 host=mine "ts=1000020..1000050"
    assert_contains "$(du_ --from-samples "$TEST_TMPDIR/me.csv" \
        --peer-samples "$TEST_TMPDIR/peer.csv" --csv)" \
        "PEER_NOT_CONCURRENT,WARN"
}

t_loss_at_the_far_end_is_not_the_paths_loss() {
    during_samples "$TEST_TMPDIR/peer.csv" 30 host=peerbox \
        net_rx_missed_per_s=2500
    during_samples "$TEST_TMPDIR/me.csv" 30 host=mine
    out="$(du_ --from-samples "$TEST_TMPDIR/me.csv" \
             --peer-samples "$TEST_TMPDIR/peer.csv")"
    assert_contains "$out" "peerbox missed"
    assert_contains "$out" "not in the network"
}

t_without_a_peer_the_two_ended_rules_say_why_they_skipped() {
    during_samples "$TEST_TMPDIR/me.csv" 30
    out="$(du_ --from-samples "$TEST_TMPDIR/me.csv" --all)"
    assert_contains "$out" "--peer-samples"
    assert_contains "$out" "the other end of the test"
}


# --- the receive path ------------------------------------------------------

t_a_box_pinned_in_softirq_is_not_an_idle_box() {
    # The failure a whole-box average is structurally unable to show: one
    # core saturated in receive processing while the machine reports 12%.
    during_samples "$TEST_TMPDIR/run.csv" 40 cpu_busy_pct=12 \
        softirq_max_core_pct=96 net_mbps=6000
    out="$(du_ --from-samples "$TEST_TMPDIR/run.csv")"
    assert_contains "$out" "one core pinned in softirq"
    assert_contains "$out" "RSS"
}

t_softirq_on_a_busy_box_is_not_the_same_finding() {
    # Half a core in softirq only means something while the rest idle; on
    # a box that is genuinely busy it is just work.
    during_samples "$TEST_TMPDIR/busy.csv" 40 cpu_busy_pct=85 \
        softirq_max_core_pct=60
    assert_not_contains "$(du_ --from-samples "$TEST_TMPDIR/busy.csv" --csv)" \
        "SOFTIRQ_BOUND"
    during_samples "$TEST_TMPDIR/idle.csv" 40 cpu_busy_pct=10 \
        softirq_max_core_pct=60
    assert_contains "$(du_ --from-samples "$TEST_TMPDIR/idle.csv" --csv)" \
        "SOFTIRQ_BOUND,WARN"
}

t_the_cause_outranks_the_state_it_produces() {
    # A box pinned in softirq is why the run looks network bound.  Naming
    # the state as the verdict sends someone to the switch.
    during_samples "$TEST_TMPDIR/run.csv" 40 cpu_busy_pct=12 \
        softirq_max_core_pct=97 net_mbps=9900 net_link_mbps=10000
    out="$(du_ --from-samples "$TEST_TMPDIR/run.csv")"
    # Assert on the verdict's own words rather than on nearby lines: the
    # finding list sits directly below it and would match by accident.
    assert_contains "$out" "could not pick packets up fast enough"
    assert_contains "$out" "host limit rather than a network one"
}

t_packets_the_card_dropped_are_not_the_networks_loss() {
    during_samples "$TEST_TMPDIR/run.csv" 40 net_rx_missed_per_s=4200
    out="$(du_ --from-samples "$TEST_TMPDIR/run.csv")"
    assert_contains "$out" "the card dropped packets"
    assert_contains "$out" "not in the network"
    assert_contains "$(du_ --from-samples "$TEST_TMPDIR/run.csv" --csv)" \
        "RING_OVERFLOW,CRITICAL"
}

t_a_ring_overflow_is_worst_of_not_mean_of() {
    # Ten seconds of overflow in a long run dropped packets; averaging it
    # towards zero would report a clean run.
    during_samples "$TEST_TMPDIR/run.csv" 40 \
        "net_rx_missed_per_s=0,0,0,0,0,0,0,0,0,5000"
    assert_contains "$(du_ --from-samples "$TEST_TMPDIR/run.csv" --csv)" \
        "RING_OVERFLOW"
}

t_backlog_and_squeeze_are_separate_findings() {
    during_samples "$TEST_TMPDIR/run.csv" 40 softnet_drop_per_s=90 \
        time_squeeze_per_s=450
    out="$(du_ --from-samples "$TEST_TMPDIR/run.csv" --csv)"
    assert_contains "$out" "BACKLOG_DROPS,WARN"
    assert_contains "$out" "TIME_SQUEEZE,WARN"
}

t_a_window_limited_run_measured_the_buffer() {
    # 10 Gbit at 40ms is a 50 MB BDP; a 6 MB rmem cannot fill it, so the
    # run's number is about the buffer and not about the path.
    during_samples "$TEST_TMPDIR/run.csv" 40 net_link_mbps=10000 \
        net_rmem_max_kb=6144
    out="$(du_ --from-samples "$TEST_TMPDIR/run.csv" --rtt-ms 40)"
    assert_contains "$out" "the receive window capped it"
    assert_contains "$out" "Mbit/s"
    # The figures are bytes over 1,024 and were labelled kB.  The numbers
    # and the column they come from keep their names; the unit is KiB.
    assert_contains "$out" "rmem_max 6144 KiB against a 48828 KiB"
    # The advice names a sysctl, and that sysctl is set in bytes: the
    # figure to type is the byte one, with the KiB beside it.
    assert_contains "$out" "which is set in bytes"
    assert_contains "$out" "past 50000000 (48828 KiB)"
    csv="$(du_ --from-samples "$TEST_TMPDIR/run.csv" --rtt-ms 40 --csv)"
    assert_contains "$csv" "past 50000000 (48828 KiB)"
    assert_contains "$(du_ --from-samples "$TEST_TMPDIR/run.csv" \
        --rtt-ms 40 --json)" "past 50000000 (48828 KiB)"
    assert_not_contains "$out" " kB"
    assert_contains "$(du_ --from-samples "$TEST_TMPDIR/run.csv" \
        --rtt-ms 40 --json)" '"net.bdp_kb": 48828.125'
    # Trust outranks attribution: this has to be the verdict, not the
    # bottleneck the run appeared to have.
    verdict="$(printf '%s' "$out" | grep -A3 VERDICT | head -4)"
    assert_contains "$verdict" "window"
}

t_a_window_big_enough_is_not_a_finding() {
    during_samples "$TEST_TMPDIR/run.csv" 40 net_link_mbps=1000 \
        net_rmem_max_kb=6144
    assert_not_contains "$(du_ --from-samples "$TEST_TMPDIR/run.csv" \
        --rtt-ms 1 --csv)" "WINDOW_LIMITED"
}

t_without_an_rtt_the_window_check_says_why_it_skipped() {
    # A round trip needs two machines and during watches one, so the fact
    # is absent rather than assumed -- and the skip has to name the fix.
    during_samples "$TEST_TMPDIR/run.csv" 40
    out="$(du_ --from-samples "$TEST_TMPDIR/run.csv" --all)"
    assert_contains "$out" "--rtt-ms"
    assert_contains "$out" "netmesh"
}

t_the_receive_path_columns_survive_a_round_trip() {
    during_samples "$TEST_TMPDIR/run.csv" 10 softirq_max_core_pct=44
    out="$(du_ --from-samples "$TEST_TMPDIR/run.csv" --samples \
             "$TEST_TMPDIR/again.csv" >/dev/null && head -1 \
             "$TEST_TMPDIR/again.csv")"
    assert_contains "$out" "softirq_max_core_pct"
    assert_contains "$out" "net_rx_missed_per_s"
    assert_contains "$out" "net_cc"
}


t_help_says_what_the_exit_statuses_are() {
    # The option's line gave 0, 10 and 20; nothing said what a usage
    # error, a signalled command or an interrupt exits with.
    local out rc
    out="$(du_ --help)"
    assert_contains "$out" "Exit status"
    assert_contains "$out" "128+N if signal N killed it"
    assert_contains "$out" "10  a warning    20  critical"
    assert_contains "$out" "  2    usage error"
    assert_contains "$out" "  130  interrupted"
    rc=0
    du_ --no-such-flag >/dev/null 2>&1 || rc=$?
    assert_status "$rc" 2
}

t_one_sample_in_a_second_bound_state_is_the_limit_moving() {
    # There is no minimum share: 99 cpu-bound samples and one io-bound
    # one fire SHIFTED.  The rule's own text has to say so, because the
    # finding sits beside a verdict that names one bottleneck.
    cd "$TEST_TMPDIR"
    "$PY" - "$DU" > one.csv <<'EOF'
import csv, importlib.util, sys
spec = importlib.util.spec_from_file_location("du", sys.argv[1])
du = importlib.util.module_from_spec(spec); spec.loader.exec_module(du)
w = csv.DictWriter(sys.stdout, fieldnames=du.SAMPLE_FIELDS, restval="",
                   lineterminator="\n")
w.writeheader()
for i in range(100):
    row = {"host": "box", "ts": 1000 + i, "elapsed_s": i, "cpu_cores": 8,
           "cpu_busy_pct": "95.0"}
    if i == 50:
        row["disk_util_pct"] = "97.0"
    w.writerow(row)
EOF
    out="$(du_ --from-samples one.csv)"
    assert_contains "$out" "the limit moved: cpu 99%, io 1%"
    out="$(du_ --explain SHIFTED | tr '\n' ' ')"
    assert_contains "$out" "One sample in a second bound state is enough"
    assert_contains "$out" "no minimum share"
    assert_contains "$(du_ --rules | tr '\n' ' ' | tr -s ' ')" "no minimum share"
}

run_test "the benchmark is not an interloper"  t_the_benchmark_itself_is_not_an_interloper
run_test "burst exhaustion is not a busy disk" t_burst_exhaustion_is_not_just_a_busy_disk
run_test "a falling clock is two machines"     t_a_clock_that_falls_is_two_different_machines
run_test "shares are exclusive and add up"     t_shares_are_exclusive_and_add_up
run_test "a short window refuses to conclude"  t_a_short_window_refuses_to_conclude
run_test "a baseline difference is a finding"  t_a_baseline_difference_is_the_finding
run_test "missing series skip with a reason"   t_missing_series_are_skipped_with_a_reason
run_test "csv header matches why-slow"         t_csv_header_matches_why_slow
run_test "--rules and --explain generated"     t_rules_and_explain_are_generated
run_test "wrapping passes status through"      t_wrapping_passes_the_commands_status_through
run_test "--exit-code opts into severity"      t_exit_code_opts_into_severity_instead
run_test "a failed command outranks severity" t_a_failed_command_outranks_a_severity
run_test "an interrupt reports immediately"   t_an_interrupt_reports_without_waiting_for_the_command
run_test "a signalled command reports 128+N"  t_a_signalled_command_reports_what_a_shell_would
run_test "a long run still fits on a line"    t_a_long_run_still_fits_on_a_line
run_test "corrupt numbers are not measured"   t_corrupt_numbers_are_not_measurements
run_test "a series with no hostname says ?"   t_a_series_without_a_hostname_says_so
run_test "the series reads back in"            t_the_series_written_out_reads_back_in
run_test "a too-short window says so"          t_a_window_shorter_than_one_interval_says_so
run_test "a short window keeps the failure"    t_a_short_window_still_reports_a_command_that_failed
run_test "a swallowing --settle is named"      t_a_settle_that_swallows_the_window_is_named_as_the_cause
run_test "an interval under the floor: exit 2" t_an_interval_under_the_floor_is_a_usage_error
run_test "nothing sampled, no command: exit 1" t_a_window_with_nothing_sampled_and_no_command_exits_1
run_test "a /proc that hides is not a pass"    t_a_proc_that_hides_other_users_is_not_a_clean_pass
run_test "a hidden /proc names your own"      t_a_hidden_proc_still_names_one_of_your_own
run_test "hidden is read from the mount"      t_hidden_is_read_from_the_mount_not_guessed_from_the_pid_list
run_test "a real hidepid mount, and a plain one" t_a_real_hidepid_mount_is_reported_and_an_ordinary_one_is_not
run_test "neither command nor window errors"   t_asking_for_neither_a_command_nor_a_window_is_a_usage_error
run_test "a foreign csv is refused"           t_a_foreign_csv_is_not_a_quiet_healthy_run
run_test "softirq pinning is not an idle box"  t_a_box_pinned_in_softirq_is_not_an_idle_box
run_test "softirq on a busy box differs"       t_softirq_on_a_busy_box_is_not_the_same_finding
run_test "the cause outranks its state"        t_the_cause_outranks_the_state_it_produces
run_test "card drops are not network loss"     t_packets_the_card_dropped_are_not_the_networks_loss
run_test "ring overflow is worst-of"           t_a_ring_overflow_is_worst_of_not_mean_of
run_test "backlog and squeeze are separate"    t_backlog_and_squeeze_are_separate_findings
run_test "a window-limited run measured rmem"  t_a_window_limited_run_measured_the_buffer
run_test "a big enough window is not a finding" t_a_window_big_enough_is_not_a_finding
run_test "no rtt says why it skipped"          t_without_an_rtt_the_window_check_says_why_it_skipped
run_test "receive columns survive a round trip" t_the_receive_path_columns_survive_a_round_trip
run_test "a generator at its ceiling"          t_a_generator_at_its_ceiling_is_what_the_test_measured
run_test "a bound box does not blame the peer" t_a_bound_box_does_not_blame_the_peer
run_test "neither end bound is a finding"      t_neither_end_bound_is_a_finding_neither_could_reach
run_test "runs that did not overlap"           t_two_runs_that_did_not_overlap_cannot_be_compared
run_test "a partial overlap warns"             t_a_partial_overlap_is_a_warning_not_a_refusal
run_test "far-end loss is not the path's"      t_loss_at_the_far_end_is_not_the_paths_loss
run_test "no peer says why it skipped"         t_without_a_peer_the_two_ended_rules_say_why_they_skipped
run_test "traffic that was not yours"          t_traffic_that_was_not_yours_is_a_finding
run_test "a link carrying yours is not"        t_a_link_carrying_what_you_sent_is_not_a_finding
run_test "intruder severity scales"            t_the_intruder_severity_scales_with_how_much_was_not_yours
run_test "no expectation says why it skipped"  t_without_an_expectation_the_link_check_says_why_it_skipped
run_test "a reset device leaves it blank"     t_a_device_whose_counters_reset_leaves_the_row_blank
run_test "the busiest disk is not a partition" t_the_busiest_disk_is_a_disk_not_one_of_its_partitions
run_test "nvme0n10 is a disk"                 t_the_tenth_nvme_namespace_is_a_disk
run_test "an mmc partition is not a disk"     t_an_mmc_partition_is_not_the_busiest_disk
run_test "raid is not counted over its disks" t_a_raid_or_mapped_device_is_not_counted_over_its_disks
run_test "/sys says what a name cannot"       t_sys_says_what_a_name_cannot
run_test "a quiet sample is not a shift"      t_going_quiet_for_a_moment_is_not_the_limit_moving
run_test "a dash is stdout, not a file"      t_a_dash_is_stdout_not_a_file
run_test "a numa node of 0 does not crash" t_a_recorded_numa_node_of_zero_does_not_crash
run_test "env values refused by name"         t_environment_values_are_refused_by_name
run_test "the report prints beside a file"    t_the_report_prints_beside_a_file
run_test "--settle applies to a saved series" t_settle_applies_to_a_saved_series
run_test "the window is what samples span"    t_the_window_is_what_the_samples_span
run_test "found no one is not sampling off"   t_process_sampling_that_found_no_one_is_not_off
run_test "a long warmup leads the verdict"    t_a_long_warmup_is_a_reason_not_to_trust_the_number
run_test "--min-severity keeps the verdict"   t_min_severity_hides_findings_not_the_verdict
run_test "--help says what it exits with" t_help_says_what_the_exit_statuses_are
run_test "one stray sample is the limit moving" t_one_sample_in_a_second_bound_state_is_the_limit_moving
run_test "a reader that has gone is no traceback" t_a_reader_that_has_gone_is_not_a_traceback
run_test "no reader, the command's status stands" t_a_reader_that_has_gone_does_not_cost_the_command_its_status
finish
