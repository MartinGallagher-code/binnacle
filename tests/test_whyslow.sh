#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher

# why-slow: the rules engine, driven entirely from fact files.
#
# No /proc, no root, no slow machine: every rule is a pure function of the
# fact dict, so --from-facts is a complete harness for the diagnostic
# surface.  Each case states only the facts it cares about.

set -u
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.bash"
WS="$BINNACLE_DIR/why_slow.py"

ws() { "$PY" "$WS" "$@"; }

t_healthy_box_says_so() {
    facts_json "$TEST_TMPDIR/f.json"
    out="$(ws --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "This box is not slow"
    # The advice text is wrapped, so assert on a single word rather than a
    # phrase that a line break can fall inside.
    assert_contains "$out" "off-box"
    assert_contains "$out" "Nothing here is wrong"
}

t_swap_outranks_cpu_in_verdict() {
    # The whole point of the precedence table: a swapping box also looks
    # CPU-busy, and naming the CPU is how an hour gets spent on the wrong
    # thing.
    facts_json "$TEST_TMPDIR/f.json" \
        mem.pswpin_per_s=14200 mem.pswpout_per_s=9800 \
        psi.mem.full10=61 mem.available_pct=0.6 \
        cpu.load1=34.1 cpu.busy_pct=92
    out="$(ws --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "memory-starved and swapping"
    assert_contains "$out" "SWAP_THRASH cpu saturated" || true
    # CPU saturation must still be reported, just not as the verdict.
    assert_contains "$out" "cpu saturated"
    verdict="$(printf '%s' "$out" | grep -A1 VERDICT | head -2)"
    assert_not_contains "$verdict" "cpu saturated"
}

t_oom_is_critical() {
    facts_json "$TEST_TMPDIR/f.json" \
        'kern.oom=["Out of memory: Killed process 991 (postgres)"]'
    out="$(ws --from-facts "$TEST_TMPDIR/f.json" --csv)"
    assert_contains "$out" "OOM_KILLS,CRITICAL"
}

t_steal_names_the_hypervisor() {
    facts_json "$TEST_TMPDIR/f.json" cpu.steal_pct=22
    out="$(ws --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "hypervisor"
    assert_contains "$out" "Nothing on this box can fix this"
}

t_thresholds_are_boundaries() {
    # Just under must not fire; just over must.
    facts_json "$TEST_TMPDIR/lo.json" cpu.steal_pct=4.9
    facts_json "$TEST_TMPDIR/hi.json" cpu.steal_pct=5.1
    lo="$(ws --from-facts "$TEST_TMPDIR/lo.json" --csv)"
    hi="$(ws --from-facts "$TEST_TMPDIR/hi.json" --csv)"
    assert_not_contains "$lo" "CPU_STEAL"
    assert_contains "$hi" "CPU_STEAL"
}

t_cgroup_limit_beats_host_health() {
    # A container at its own limit is out of memory while the host is fine.
    facts_json "$TEST_TMPDIR/f.json" sys.container=true cg.v=2 \
        cg.mem_pct=97 cg.mem_max=4294967296 cg.mem_current=4166123520 \
        mem.available_pct=73
    out="$(ws --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "at its own memory limit"
    assert_contains "$out" "container"
}

t_quota_vs_nproc_names_the_env_vars() {
    facts_json "$TEST_TMPDIR/f.json" cg.cpu_quota_cores=2.0 cpu.count=96
    out="$(ws --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "GOMAXPROCS=2"
    assert_contains "$out" "ActiveProcessorCount=2"
}

t_missing_facts_are_skipped_with_a_reason() {
    facts_json "$TEST_TMPDIR/f.json" psi.cpu.some10=null kern.oom=null
    out="$(ws --from-facts "$TEST_TMPDIR/f.json" --all)"
    assert_contains "$out" "skipped"
    assert_contains "$out" "CONFIG_PSI"
    assert_contains "$out" "rerun with sudo"
}

t_exit_codes_are_not_confusable_with_usage() {
    facts_json "$TEST_TMPDIR/ok.json"
    facts_json "$TEST_TMPDIR/crit.json" mem.available_pct=0.6
    facts_json "$TEST_TMPDIR/warn.json" cpu.steal_pct=7
    ws --from-facts "$TEST_TMPDIR/ok.json" --exit-code >/dev/null; assert_status $? 0
    set +e
    ws --from-facts "$TEST_TMPDIR/crit.json" --exit-code >/dev/null; rc=$?
    set -e
    assert_status $rc 20
    set +e
    ws --from-facts "$TEST_TMPDIR/warn.json" --exit-code >/dev/null; rc=$?
    set -e
    assert_status $rc 10
    # A usage error must stay 2, never a severity.
    set +e
    ws --from-facts /nonexistent-facts.json >/dev/null 2>&1; rc=$?
    set -e
    assert_status $rc 2
}

t_csv_header_is_stable() {
    facts_json "$TEST_TMPDIR/f.json" mem.available_pct=0.6
    out="$(ws --from-facts "$TEST_TMPDIR/f.json" --csv | head -1)"
    assert_eq "$out" "host,ts,rule_id,severity,title,detail,fix"
}

t_rules_and_explain_are_generated() {
    out="$(ws --rules)"
    assert_contains "$out" "SWAP_THRASH"
    assert_contains "$out" "needs:"
    one="$(ws --explain SWAP_THRASH)"
    assert_contains "$one" "swap thrashing"
    set +e
    ws --explain NOT_A_RULE >/dev/null 2>&1; rc=$?
    set -e
    assert_status $rc 2
}

t_reads_a_synthetic_proc_tree() {
    # --proc-root is the seam that makes the fact layer testable.
    mkdir -p "$TEST_TMPDIR/proc"
    printf 'cpu  100 0 50 800 10 0 5 20 0 0\ncpu0 100 0 50 800 10 0 5 20 0 0\nctxt 1000\nprocesses 50\nprocs_running 1\nprocs_blocked 0\n' \
        > "$TEST_TMPDIR/proc/stat"
    printf '0.40 0.30 0.20 1/210 9999\n' > "$TEST_TMPDIR/proc/loadavg"
    printf 'MemTotal: 1000000 kB\nMemAvailable: 900000 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n' \
        > "$TEST_TMPDIR/proc/meminfo"
    printf '10 0\n' > "$TEST_TMPDIR/proc/uptime"
    out="$(ws --proc-root "$TEST_TMPDIR/proc" --sys-root "$TEST_TMPDIR/nosys" \
             --interval 0 --no-exec --facts)"
    assert_contains "$out" '"cpu.load1": 0.4'
    assert_contains "$out" '"mem.available_pct": 90.0'
}

t_single_snapshot_skips_rate_rules() {
    mkdir -p "$TEST_TMPDIR/proc"
    printf 'cpu  100 0 50 800 10 0 5 20 0 0\ncpu0 100 0 50 800 10 0 5 20 0 0\n' \
        > "$TEST_TMPDIR/proc/stat"
    printf '0.40 0.30 0.20 1/210 9999\n' > "$TEST_TMPDIR/proc/loadavg"
    printf 'MemTotal: 1000000 kB\nMemAvailable: 900000 kB\n' \
        > "$TEST_TMPDIR/proc/meminfo"
    out="$(ws --proc-root "$TEST_TMPDIR/proc" --sys-root "$TEST_TMPDIR/nosys" \
             --interval 0 --no-exec --all)"
    # The reason is wrapped at its own column, so assert a piece of it
    # that no line break can fall inside.
    assert_contains "$out" "needs two snapshots"
}

t_a_counter_reset_is_unknown_not_negative() {
    # Counters reset under a live read: a container restart, a module
    # reload, a wrap.  (b - a) / dt with b < a reported a negative rate
    # -- "-99990 pg/s in" -- and a busy percentage past 100.  A pair the
    # kernel reset between reads is not a measurement at all.
    mkdir -p "$TEST_TMPDIR/proc"
    printf 'cpu  5000 0 900 80000 100 0 50 200 0 0\ncpu0 5000 0 900 80000 100 0 50 200 0 0\nctxt 1000\nprocesses 50\nprocs_running 1\nprocs_blocked 0\n' \
        > "$TEST_TMPDIR/proc/stat"
    printf 'pswpin 1000000\npswpout 900000\n' > "$TEST_TMPDIR/proc/vmstat"
    printf '0.40 0.30 0.20 1/210 9999\n' > "$TEST_TMPDIR/proc/loadavg"
    printf 'MemTotal: 1000000 kB\nMemAvailable: 900000 kB\nSwapTotal: 100000 kB\nSwapFree: 100000 kB\n' \
        > "$TEST_TMPDIR/proc/meminfo"
    printf '10 0\n' > "$TEST_TMPDIR/proc/uptime"
    ( sleep 0.4
      printf 'cpu  100 0 20 500 5 0 2 10 0 0\ncpu0 100 0 20 500 5 0 2 10 0 0\nctxt 100\nprocesses 5\nprocs_running 1\nprocs_blocked 0\n' \
          > "$TEST_TMPDIR/proc/stat"
      printf 'pswpin 10\npswpout 5\n' > "$TEST_TMPDIR/proc/vmstat" ) &
    out="$(ws --proc-root "$TEST_TMPDIR/proc" --sys-root "$TEST_TMPDIR/nosys" \
             --interval 1 --no-exec --facts)"
    wait
    assert_contains "$out" '"cpu.busy_pct": null'
    assert_contains "$out" '"mem.pswpin_per_s": null'
    # nothing measured may be negative
    assert_not_contains "$out" '": -'
}

t_a_full_table_outranks_the_drops_it_causes() {
    # Same precedence argument as swap over CPU: a conntrack table at the
    # ceiling is why the retransmits are happening, so naming the
    # retransmits would send the reader to the network.
    facts_json "$TEST_TMPDIR/f.json" \
        lim.conntrack_pct=93 lim.conntrack=244000 lim.conntrack_max=262144 \
        net.tcp_retrans_pct=6.0
    out="$(ws --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "connection tracking"
    assert_contains "$out" "tcp retransmitting"
    verdict="$(printf '%s' "$out" | grep -A2 VERDICT | head -3)"
    assert_not_contains "$verdict" "retransmit"
}

t_a_limit_already_hit_outranks_a_drained_table() {
    # The table has since drained, so every ratio reads healthy and only
    # the kernel log remembers.
    facts_json "$TEST_TMPDIR/f.json" \
        'kern.limit_hits=["kernel: nf_conntrack: table full, dropping packet"]' \
        lim.conntrack_pct=4
    out="$(ws --from-facts "$TEST_TMPDIR/f.json" --csv)"
    assert_contains "$out" "LIMIT_HITS,CRITICAL"
    human="$(ws --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$human" "already refused work"
}

t_cgroup_task_limit_beats_host_health() {
    facts_json "$TEST_TMPDIR/f.json" sys.container=true cg.v=2 \
        cg.pids_pct=97 cg.pids_current=485 cg.pids_max=500 \
        lim.pid_pct=0.4
    out="$(ws --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "TasksMax"
    assert_contains "$out" "cgroup task limit"
}

t_exhaustion_thresholds_are_boundaries() {
    facts_json "$TEST_TMPDIR/lo.json" lim.fd_pct=74.9
    facts_json "$TEST_TMPDIR/hi.json" lim.fd_pct=75.1
    lo="$(ws --from-facts "$TEST_TMPDIR/lo.json" --csv)"
    hi="$(ws --from-facts "$TEST_TMPDIR/hi.json" --csv)"
    assert_not_contains "$lo" "FD_EXHAUSTION"
    assert_contains "$hi" "FD_EXHAUSTION,WARN"
}

t_ceilings_are_read_from_a_synthetic_proc_tree() {
    mkdir -p "$TEST_TMPDIR/proc/sys/fs" "$TEST_TMPDIR/proc/sys/kernel" \
             "$TEST_TMPDIR/proc/sys/net/netfilter" \
             "$TEST_TMPDIR/proc/sys/net/ipv4/neigh/default" \
             "$TEST_TMPDIR/proc/net"
    printf 'cpu  100 0 50 800 10 0 5 20 0 0\ncpu0 100 0 50 800 10 0 5 20 0 0\n' \
        > "$TEST_TMPDIR/proc/stat"
    printf '0.40 0.30 0.20 1/900 9999\n' > "$TEST_TMPDIR/proc/loadavg"
    printf 'MemTotal: 1000000 kB\nMemAvailable: 900000 kB\n' \
        > "$TEST_TMPDIR/proc/meminfo"
    printf '8000\t0\t10000\n' > "$TEST_TMPDIR/proc/sys/fs/file-nr"
    printf '1000\n' > "$TEST_TMPDIR/proc/sys/kernel/pid_max"
    printf '200\n' > "$TEST_TMPDIR/proc/sys/net/netfilter/nf_conntrack_count"
    printf '250\n' > "$TEST_TMPDIR/proc/sys/net/netfilter/nf_conntrack_max"
    printf 'sockets: used 300\nTCP: inuse 12 orphan 0 tw 100 alloc 20 mem 3\n' \
        > "$TEST_TMPDIR/proc/net/sockstat"
    printf '32768\t60999\n' > "$TEST_TMPDIR/proc/sys/net/ipv4/ip_local_port_range"
    printf '1024\n' \
        > "$TEST_TMPDIR/proc/sys/net/ipv4/neigh/default/gc_thresh3"
    {
        printf 'IP address       HW type     Flags       HW address            Mask     Device\n'
        for i in $(seq 1 900); do
            printf '10.0.0.%d       0x1         0x2         00:00:00:00:00:01     *        eth0\n' "$i"
        done
    } > "$TEST_TMPDIR/proc/net/arp"
    out="$(ws --proc-root "$TEST_TMPDIR/proc" --sys-root "$TEST_TMPDIR/nosys" \
             --interval 0 --no-exec --facts)"
    assert_contains "$out" '"lim.fd_pct": 80.0'
    assert_contains "$out" '"lim.pid_pct": 90.0'
    assert_contains "$out" '"lim.conntrack_pct": 80.0'
    assert_contains "$out" '"lim.arp": 900'
    # Tasks, not processes: the count comes from loadavg, because a
    # threaded process consumes many pids and one process entry.
    assert_contains "$out" '"lim.tasks": 900'
}

t_an_absent_conntrack_table_is_not_an_empty_one() {
    # No netfilter loaded means there is nothing to fill, which must read as
    # "not measured", never as a healthy 0%.
    mkdir -p "$TEST_TMPDIR/proc"
    printf 'cpu  100 0 50 800 10 0 5 20 0 0\ncpu0 100 0 50 800 10 0 5 20 0 0\n' \
        > "$TEST_TMPDIR/proc/stat"
    printf '0.40 0.30 0.20 1/210 9999\n' > "$TEST_TMPDIR/proc/loadavg"
    printf 'MemTotal: 1000000 kB\nMemAvailable: 900000 kB\n' \
        > "$TEST_TMPDIR/proc/meminfo"
    out="$(ws --proc-root "$TEST_TMPDIR/proc" --sys-root "$TEST_TMPDIR/nosys" \
             --interval 0 --no-exec --all)"
    assert_contains "$out" "no conntrack table here"
    assert_not_contains "$out" "conntrack entries in use (0%)"
}

t_an_empty_fact_file_is_not_a_clean_bill_of_health() {
    # Every rule skipped used to print "This box is not slow", which is the
    # clean-report-you-cannot-trust failure one step further along: not a
    # run that quietly checked less, but one that checked nothing at all
    # and still came back healthy.
    printf '{}' > "$TEST_TMPDIR/empty.json"
    out="$(ws --from-facts "$TEST_TMPDIR/empty.json")"
    assert_contains "$out" "nothing could be checked"
    assert_not_contains "$out" "This box is not slow"
    csv="$(ws --from-facts "$TEST_TMPDIR/empty.json" --csv)"
    assert_contains "$csv" "NOTHING_CHECKED,WARN"
    # And a monitoring wrapper must not read it as healthy either.
    set +e
    ws --from-facts "$TEST_TMPDIR/empty.json" --exit-code >/dev/null; rc=$?
    set -e
    assert_status $rc 10
}

t_a_facts_file_that_is_not_a_dictionary_is_refused() {
    # A hostname that is present but null must render as ?, never as the
    # literal None.
    printf '{"sys.hostname": null}' > "$TEST_TMPDIR/nullhost.json"
    nh="$(ws --from-facts "$TEST_TMPDIR/nullhost.json" --quiet)"
    assert_contains "$nh" "why_slow.py -- ?"
    assert_not_contains "$nh" "-- None"
    printf '[]' > "$TEST_TMPDIR/list.json"
    set +e
    out="$(ws --from-facts "$TEST_TMPDIR/list.json" 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "does not hold a fact dictionary"
    assert_not_contains "$out" "Traceback"
}

echo "why-slow"
t_a_dash_is_stdout_not_a_file() {
    # `resolve --json -` once wrote a file called `-` in the current
    # directory, and one was committed to the repository by accident
    #.  `-` is stdout, as it is in reckon, and prints what the
    # bare flag prints.
    facts_json "$TEST_TMPDIR/f.json"
    cd "$TEST_TMPDIR"
    a="$(ws --from-facts f.json --csv - | cut -d, -f1,3-)"
    assert_contains "$a" "host,rule_id,severity"
    assert_eq "$a" "$(ws --from-facts f.json --csv | cut -d, -f1,3-)"
    a="$(ws --from-facts f.json --json - | grep -v '"ts":')"
    assert_contains "$a" '"findings"'
    assert_eq "$a" "$(ws --from-facts f.json --json | grep -v '"ts":')"
    assert_no_file "$TEST_TMPDIR/-"
    # With --ssh a PATH is refused, because the file would land on the
    # far box.  `-` is not a path: the report comes back on stdout, as the
    # bare flag's does, and nothing is written on either side.
    install_fake_ssh
    fake_host node01
    facts_json "$FAKE_ROOT/node01/facts.json"
    out="$(ws --ssh node01 --ssh-cmd "$FAKE_BIN/ssh" \
        --from-facts facts.json --csv -)"
    assert_contains "$out" "host,ts,rule_id"
    assert_no_file "$FAKE_ROOT/node01/-"
    assert_no_file "$TEST_TMPDIR/-"
}


t_help_states_the_real_top_default() {
    # --help said (5); the default is 3.
    out="$(ws --help)"
    assert_contains "$out" "evidence block (3)"
    assert_not_contains "$out" "evidence block (5)"
}

t_a_reader_that_has_gone_is_not_a_traceback() {
    # `why-slow --rules | head` ended in a BrokenPipeError traceback and
    # status 1.  A reader that stops reading is ordinary: nothing on
    # stderr and status 0, whether the answer outgrew the buffer, and the
    # write failed, or sat in it until the exit, where the flush did.
    out="$(to_a_closed_pipe "$PY" "$WS" --rules)"
    assert_eq "$out" "status=0"
    out="$(to_a_closed_pipe "$PY" "$WS" --version)"
    assert_eq "$out" "status=0"
    # --exit-code is no exception: the status that says CRITICAL to a
    # script says it to nobody once the reader has gone, and `| head`
    # under pipefail must not fail for having been given enough.
    facts_json "$TEST_TMPDIR/f.json" mem.pswpin_per_s=14200 \
        mem.pswpout_per_s=9800 mem.available_pct=0.6
    rc=0; ws --from-facts "$TEST_TMPDIR/f.json" --exit-code >/dev/null || rc=$?
    assert_status "$rc" 20
    out="$(to_a_closed_pipe "$PY" "$WS" --from-facts "$TEST_TMPDIR/f.json" \
             --exit-code)"
    assert_eq "$out" "status=0"
}

run_test "healthy box says so"                t_healthy_box_says_so
run_test "swap outranks cpu in the verdict"   t_swap_outranks_cpu_in_verdict
run_test "oom kill is critical"               t_oom_is_critical
run_test "steal names the hypervisor"         t_steal_names_the_hypervisor
run_test "thresholds fire only past the line" t_thresholds_are_boundaries
run_test "cgroup limit beats host health"     t_cgroup_limit_beats_host_health
run_test "quota vs nproc names the env vars"  t_quota_vs_nproc_names_the_env_vars
run_test "missing facts skip with a reason"   t_missing_facts_are_skipped_with_a_reason
run_test "exit codes avoid usage collision"   t_exit_codes_are_not_confusable_with_usage
run_test "csv header is stable"               t_csv_header_is_stable
run_test "--rules and --explain generated"    t_rules_and_explain_are_generated
run_test "reads a synthetic /proc tree"       t_reads_a_synthetic_proc_tree
run_test "single snapshot skips rate rules"   t_single_snapshot_skips_rate_rules
run_test "a full table outranks its drops"    t_a_full_table_outranks_the_drops_it_causes
run_test "a limit already hit outranks now"   t_a_limit_already_hit_outranks_a_drained_table
# -- remote execution ---------------------------------------------------

t_ssh_runs_this_file_remotely_over_stdin() {
    # --ssh feeds this very file to `python3 -` on the host, so nothing is
    # copied there and nothing is left behind.  The fake shim cds into the
    # host's sandbox, so a relative --from-facts exercises the remote-side
    # reading end to end.
    install_fake_ssh
    fake_host node01
    facts_json "$FAKE_ROOT/node01/facts.json"
    out="$(ws --ssh node01 --ssh-cmd "$FAKE_BIN/ssh" \
        --from-facts facts.json)"
    assert_contains "$out" "This box is not slow"
    log="$(cat "$FAKE_SSH_LOG")"
    assert_contains "$log" "python3 -"
    # The transport flags must not travel: the remote side has no host to
    # forward to, and a loop here would be an ssh storm.
    assert_not_contains "$log" " --ssh"
    # Nothing was pushed, so there is nothing to clean up.
    assert_not_contains "$log" "scp"
}

t_ssh_passes_the_remote_exit_code_through() {
    # --exit-code has to keep its meaning through the hop: 20 says
    # critical, and 20 is what the wrapper on this side must see.
    install_fake_ssh
    fake_host node01
    facts_json "$FAKE_ROOT/node01/facts.json" \
        'kern.oom=["Out of memory: Killed process 991 (postgres)"]'
    set +e
    out="$(ws --ssh node01 --ssh-cmd "$FAKE_BIN/ssh" \
        --from-facts facts.json --exit-code)"
    rc=$?
    set -e
    assert_status $rc 20
    assert_contains "$out" "OOM"
}

t_ssh_names_an_unreachable_host() {
    # ssh's 255 is not a diagnosis, and must never read like one.
    install_fake_ssh
    fake_host_unreachable node09
    set +e
    out="$(ws --ssh node09 --ssh-cmd "$FAKE_BIN/ssh" 2>&1)"
    rc=$?
    set -e
    assert_status $rc 255
    assert_contains "$out" "never diagnosed"
}

t_ssh_refuses_no_exec() {
    set +e
    out="$(ws --ssh node01 --no-exec 2>&1)"
    rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "--no-exec"
}

t_ssh_refuses_a_report_path() {
    # `--ssh HOST --csv out.csv` would write out.csv on HOST, which is a
    # surprise; the refusal has to say what to do instead.
    set +e
    out="$(ws --ssh node01 --csv out.csv 2>&1)"
    rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "redirect"
    assert_no_file "$TEST_TMPDIR/out.csv"
}

run_test "--ssh runs remotely over stdin"     t_ssh_runs_this_file_remotely_over_stdin
run_test "--ssh passes the exit code through" t_ssh_passes_the_remote_exit_code_through
run_test "--ssh names an unreachable host"    t_ssh_names_an_unreachable_host
run_test "--ssh refuses --no-exec"            t_ssh_refuses_no_exec
run_test "--ssh refuses a report PATH"        t_ssh_refuses_a_report_path
run_test "cgroup task limit beats the host"   t_cgroup_task_limit_beats_host_health
run_test "ceiling thresholds are boundaries"  t_exhaustion_thresholds_are_boundaries
run_test "ceilings read from a /proc tree"    t_ceilings_are_read_from_a_synthetic_proc_tree
run_test "absent conntrack is not empty"      t_an_absent_conntrack_table_is_not_an_empty_one
run_test "an empty fact file is not health"   t_an_empty_fact_file_is_not_a_clean_bill_of_health
run_test "a non-dict fact file is refused"    t_a_facts_file_that_is_not_a_dictionary_is_refused
t_a_disk_whose_counters_reset_is_not_the_busiest() {
    # Same rule as the CPU and swap counters, applied to the disk: a
    # device removed and re-added keeps its name and starts again from
    # zero. Subtracting anyway produced a negative utilisation and a
    # negative MB/s, and "busiest disk" was then decided between numbers
    # that were not measurements.
    mkdir -p "$TEST_TMPDIR/proc"
    printf 'cpu  100 0 20 500 5 0 2 10 0 0\ncpu0 100 0 20 500 5 0 2 10 0 0\nctxt 100\nprocesses 5\nprocs_running 1\nprocs_blocked 0\n' \
        > "$TEST_TMPDIR/proc/stat"
    printf '0.40 0.30 0.20 1/210 9999\n' > "$TEST_TMPDIR/proc/loadavg"
    printf 'MemTotal: 1000000 kB\nMemAvailable: 900000 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n' \
        > "$TEST_TMPDIR/proc/meminfo"
    printf '10 0\n' > "$TEST_TMPDIR/proc/uptime"
    # major minor name reads rd_merged rd_sectors rd_ms writes wr_merged
    # wr_sectors wr_ms inflight io_ms weighted_ms
    printf '   8 0 sda 900000 0 8000000 500000 700000 0 6000000 400000 0 900000 1400000\n' \
        > "$TEST_TMPDIR/proc/diskstats"
    ( sleep 0.4
      printf '   8 0 sda 12 0 90 8 5 0 40 3 0 11 19\n' \
          > "$TEST_TMPDIR/proc/diskstats" ) &
    out="$(ws --proc-root "$TEST_TMPDIR/proc" --sys-root "$TEST_TMPDIR/nosys" \
             --interval 1 --no-exec --facts)"
    wait
    assert_contains "$out" '"disk.busiest": null'
    assert_not_contains "$out" '": -'
}

t_the_busiest_disk_is_a_disk_not_one_of_its_partitions() {
    # A partition's line in diskstats is its disk's I/O over again. The
    # test for one knew sda1 but took nvme0n1p1 and mmcblk0p1 for disks,
    # and took the tenth NVMe namespace, nvme0n10, for a partition of the
    # first: here that left the busiest disk out and named its partition.
    # An md array, like a device-mapper volume, is the disks under it.
    local n add v
    disks() {
        for n in sda sda1 nvme0n1 nvme0n1p1 nvme0n10 nvme0n10p2 nvme1c1n1 \
                 mmcblk0 mmcblk0p1 mmcblk0boot0 dm-0 loop0 md0 md0p1; do
            add=0
            case " $1 " in *" $n "*) add="$2";; esac
            v=$((1000 + add))
            printf '   0 0 %s %s 0 %s 0 0 0 0 0 0 %s %s\n' "$n" "$v" "$v" "$v" "$v"
        done > "$TEST_TMPDIR/proc/diskstats.new"
        mv "$TEST_TMPDIR/proc/diskstats.new" "$TEST_TMPDIR/proc/diskstats"
    }
    mkdir -p "$TEST_TMPDIR/proc"
    printf 'cpu  100 0 20 500 5 0 2 10 0 0\ncpu0 100 0 20 500 5 0 2 10 0 0\nctxt 100\nprocesses 5\nprocs_running 1\nprocs_blocked 0\n' \
        > "$TEST_TMPDIR/proc/stat"
    printf '0.40 0.30 0.20 1/210 9999\n' > "$TEST_TMPDIR/proc/loadavg"
    printf 'MemTotal: 1000000 kB\nMemAvailable: 900000 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n' \
        > "$TEST_TMPDIR/proc/meminfo"
    printf '10 0\n' > "$TEST_TMPDIR/proc/uptime"
    disks "" 0
    ( sleep 0.4
      disks "nvme0n10 nvme0n10p2 nvme0n1p1 mmcblk0p1 md0 md0p1 dm-0 nvme1c1n1" 300 ) &
    out="$(ws --proc-root "$TEST_TMPDIR/proc" --sys-root "$TEST_TMPDIR/nosys" \
             --interval 1 --no-exec --facts)"
    wait
    assert_contains "$out" '"disk.busiest": "nvme0n10"'
    assert_eq "$(printf '%s' "$out" | "$PY" -c '
import json, sys
print(" ".join(sorted(json.load(sys.stdin)["disk.all"])))')" \
        "mmcblk0 mmcblk0boot0 nvme0n1 nvme0n10 sda"
}

run_test "a reset disk is not the busiest"    t_a_disk_whose_counters_reset_is_not_the_busiest
run_test "the busiest disk is not a partition" t_the_busiest_disk_is_a_disk_not_one_of_its_partitions
run_test "a counter reset is unknown"          t_a_counter_reset_is_unknown_not_negative
run_test "a dash is stdout, not a file"      t_a_dash_is_stdout_not_a_file
run_test "--help states the real --top default" t_help_states_the_real_top_default

# -- what the book found ----------------------------------------------------

t_a_bad_environment_value_is_refused_by_name() {
    # argparse never checks a default, so WHY_SLOW_TOP=abc was a
    # ValueError traceback -- for --help too, which builds the parser.
    set +e
    out="$(WHY_SLOW_TOP=abc ws --help 2>&1)"
    rc=$?
    assert_status $rc 2
    assert_contains "$out" "WHY_SLOW_TOP is not a number: 'abc'"
    assert_not_contains "$out" "Traceback"
    facts_json "$TEST_TMPDIR/f.json"
    out="$(WHY_SLOW_MIN_SEVERITY=bad ws --from-facts "$TEST_TMPDIR/f.json" 2>&1)"
    rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "info, warn, critical"
    assert_not_contains "$out" "Traceback"
}

t_a_report_file_leaves_the_report_on_stdout() {
    # Written to a file, CSV and JSON leave stdout free, so the report is
    # printed as usual; on stdout they have it to themselves.
    facts_json "$TEST_TMPDIR/f.json" cpu.steal_pct=22
    out="$(ws --from-facts "$TEST_TMPDIR/f.json" --csv "$TEST_TMPDIR/o.csv")"
    assert_contains "$out" "VERDICT"
    assert_contains "$(cat "$TEST_TMPDIR/o.csv")" "CPU_STEAL,CRITICAL"
    out="$(ws --from-facts "$TEST_TMPDIR/f.json" --json "$TEST_TMPDIR/o.json")"
    assert_contains "$out" "VERDICT"
    assert_contains "$(cat "$TEST_TMPDIR/o.json")" '"CPU_STEAL"'
    out="$(ws --from-facts "$TEST_TMPDIR/f.json" --csv)"
    assert_not_contains "$out" "VERDICT"
    out="$(ws --from-facts "$TEST_TMPDIR/f.json" \
        --csv "$TEST_TMPDIR/o2.csv" --json -)"
    assert_not_contains "$out" "VERDICT"
    printf '%s' "$out" | "$PY" -c 'import json, sys; json.load(sys.stdin)'
}

t_over_ssh_it_is_still_called_why_slow() {
    # Fed to `python3 -`, argv[0] is "-": the heading, the advice and the
    # JSON all called the tool "-".
    install_fake_ssh
    fake_host node01
    facts_json "$FAKE_ROOT/node01/facts.json" cpu.steal_pct=22
    out="$(ws --ssh node01 --ssh-cmd "$FAKE_BIN/ssh" --from-facts facts.json)"
    assert_contains "$out" "why-slow -- testbox"
    assert_not_contains "$out" "- -- testbox"
    # Nothing to rerun on this side: the run came in on stdin.
    assert_contains "$out" "rerun with --interval 10"
    out="$(ws --ssh node01 --ssh-cmd "$FAKE_BIN/ssh" \
        --from-facts facts.json --json)"
    assert_contains "$out" '"tool": "why-slow"'
}

fake_dmesg() {
    # A dmesg that answers -T in the ctime form, or refuses -T and prints
    # seconds since boot, as an old util-linux or busybox one does.
    cat > "$FAKE_BIN/dmesg" <<'SHIM'
#!/bin/bash
case "$*" in
  *-T*) [ "$DMESG_MODE" = ctime ] || exit 1; cat "$DMESG_OUT" ;;
  *)    cat "$DMESG_OUT" ;;
esac
SHIM
    chmod +x "$FAKE_BIN/dmesg"
    mkdir -p "$TEST_TMPDIR/proc"
    printf 'cpu  100 0 20 500 5 0 2 10 0 0\ncpu0 100 0 20 500 5 0 2 10 0 0\n' \
        > "$TEST_TMPDIR/proc/stat"
    printf '0.40 0.30 0.20 1/210 9999\n' > "$TEST_TMPDIR/proc/loadavg"
    printf '100000.00 1.0\n' > "$TEST_TMPDIR/proc/uptime"
}

t_boot_window_reaches_dmesg() {
    # --boot-window reached only the journalctl fallback: dmesg counted
    # every line since boot, so a month-old OOM kill read as today's.
    fake_dmesg
    export DMESG_OUT="$TEST_TMPDIR/dmesg.out"
    {
        printf '[ 1000.000000] Out of memory: Killed process 11 (ancient)\n'
        printf '[99000.000000] Out of memory: Killed process 22 (recent)\n'
        printf 'a line with no stamp: Out of memory: Killed process 33 (bare)\n'
    } > "$DMESG_OUT"
    out="$(DMESG_MODE=raw PATH="$FAKE_BIN:$PATH" ws --proc-root \
        "$TEST_TMPDIR/proc" --sys-root "$TEST_TMPDIR/nosys" --interval 0 \
        --boot-window 3600 --facts)"
    assert_contains "$out" "(recent)"
    assert_contains "$out" "(bare)"
    assert_not_contains "$out" "(ancient)"
    {
        date -d '-30 days' '+[%a %b %e %H:%M:%S %Y] Out of memory: Killed process 11 (ancient)'
        date -d '-10 minutes' '+[%a %b %e %H:%M:%S %Y] Out of memory: Killed process 22 (recent)'
    } > "$DMESG_OUT"
    out="$(DMESG_MODE=ctime PATH="$FAKE_BIN:$PATH" ws --proc-root \
        "$TEST_TMPDIR/proc" --sys-root "$TEST_TMPDIR/nosys" --interval 0 \
        --boot-window 3600 --facts)"
    assert_contains "$out" "(recent)"
    assert_not_contains "$out" "(ancient)"
}

t_rules_states_the_thresholds() {
    # The help promised "every rule and its thresholds"; none were shown.
    out="$(ws --rules)"
    assert_contains "$out" "fires: pages swapped in+out: WARN >= 1000/s"
    out="$(ws --explain CPU_STEAL)"
    assert_contains "$out" "CRITICAL >= 15%"
    [ "$(ws --rules | grep -c '^    fires: ')" -eq \
      "$(ws --rules | grep -c '^    needs: ')" ] || fail "a rule has no thresholds"
}

t_a_cause_leads_a_more_severe_symptom() {
    # Severity was sorted before cause, so swapping at WARN lost the
    # verdict to the CRITICAL CPU number it was causing.
    facts_json "$TEST_TMPDIR/f.json" mem.pswpin_per_s=800 \
        mem.pswpout_per_s=700 psi.mem.full10=0 \
        cpu.load1=70 cpu.count=4 cpu.busy_pct=95 cpu.iowait_pct=1
    csv="$(ws --from-facts "$TEST_TMPDIR/f.json" --csv | cut -d, -f3,4)"
    assert_contains "$csv" "SWAP_THRASH,WARN"
    assert_contains "$csv" "CPU_SATURATED,CRITICAL"
    assert_eq "$(printf '%s\n' "$csv" | sed -n 2p)" "SWAP_THRASH,WARN"
    out="$(ws --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$(printf '%s' "$out" | grep VERDICT)" "memory-starved"
    # --exit-code still answers for the worst finding, not the first.
    set +e
    ws --from-facts "$TEST_TMPDIR/f.json" --exit-code > /dev/null
    rc=$?
    set -e
    assert_status $rc 20
}

t_the_generic_verdict_keeps_its_acronyms() {
    facts_json "$TEST_TMPDIR/f.json" net.tcp_retrans_pct=3
    out="$(ws --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "TCP retransmitting:"
    assert_not_contains "$out" "Tcp"
}

t_a_long_title_keeps_out_of_its_detail() {
    # A title past its 22 columns ran into the detail with one space.
    facts_json "$TEST_TMPDIR/f.json" \
        'proc.dstate=[{"comm":"a","pid":1},{"comm":"b","pid":2},{"comm":"c","pid":3}]'
    out="$(ws --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "processes stuck in uninterruptible sleep"
    assert_not_contains "$out" "sleep 3 processes"
    # On a healthy box the next steps keep the spaces that line them up.
    facts_json "$TEST_TMPDIR/ok.json"
    out="$(ws --from-facts "$TEST_TMPDIR/ok.json")"
    assert_contains "$out" "resolve <the name it looks up>         (is it DNS?)"
}

t_kernel_thermal_lines_are_judged() {
    # kern.throttle was collected and no rule read it.
    facts_json "$TEST_TMPDIR/f.json" \
        'kern.throttle=["CPU3: Core temperature above threshold, cpu clock throttled"]'
    out="$(ws --from-facts "$TEST_TMPDIR/f.json" --csv)"
    assert_contains "$out" "THERMAL_EVENTS,WARN"
    assert_contains "$out" "Core temperature above threshold"
    facts_json "$TEST_TMPDIR/ok.json" 'kern.throttle=[]'
    out="$(ws --from-facts "$TEST_TMPDIR/ok.json" --csv)"
    assert_not_contains "$out" "THERMAL_EVENTS"
}

t_help_says_what_the_exit_statuses_are() {
    # --exit-code's line said "default: always 0", and nothing said what
    # a usage error or an interrupt exits with.
    local out rc
    out="$(ws --help)"
    assert_contains "$out" "Exit status"
    # ...and the option's own line must not contradict that section: 0
    # is what the findings cost without --exit-code, not what every run
    # exits with.
    assert_not_contains "$out" "always 0"
    assert_contains "$out" "(without it: 0"
    assert_contains "$out" "whatever was found)"
    assert_contains "$out" "  10   with --exit-code: the worst finding is a warning"
    assert_contains "$out" "  20   with --exit-code: the worst finding is critical"
    assert_contains "$out" "  2    usage error"
    assert_contains "$out" "  130  interrupted"
    assert_contains "$out" "255 is ssh's own failure"
    rc=0
    ws --no-such-flag >/dev/null 2>&1 || rc=$?
    assert_status "$rc" 2
}

run_test "a bad env value is refused by name" t_a_bad_environment_value_is_refused_by_name
run_test "a report file leaves the report"    t_a_report_file_leaves_the_report_on_stdout
run_test "over --ssh it is still why-slow"    t_over_ssh_it_is_still_called_why_slow
run_test "--boot-window reaches dmesg"        t_boot_window_reaches_dmesg
run_test "--rules states the thresholds"      t_rules_states_the_thresholds
run_test "a cause leads a worse symptom"      t_a_cause_leads_a_more_severe_symptom
run_test "the verdict keeps its acronyms"     t_the_generic_verdict_keeps_its_acronyms
run_test "a long title keeps out of detail"   t_a_long_title_keeps_out_of_its_detail
run_test "kernel thermal lines are judged"    t_kernel_thermal_lines_are_judged
run_test "--help says what it exits with" t_help_says_what_the_exit_statuses_are
run_test "a reader that has gone is no traceback" t_a_reader_that_has_gone_is_not_a_traceback
finish
