#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher

# resolve: the rules engine from fact files, the wire code against a real
# responder on loopback.
#
# The rules are pure functions of the fact dict, so --from-facts drives the
# whole diagnostic surface with nothing resolving.  The packet code cannot
# be tested that way, so a small UDP responder is started on 127.0.0.1 and
# queried for real -- it builds its replies independently of the tool, which
# is the point of writing it twice.

set -u
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.bash"
RS="$BINNACLE_DIR/resolve.py"

rs() { "$PY" "$RS" "$@"; }

t_healthy_dns_says_so() {
    resolve_facts_json "$TEST_TMPDIR/f.json"
    out="$(rs --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "DNS is not the problem here"
    assert_contains "$out" "Look at the box and the network next"
}

t_dead_first_resolver_outranks_the_slowness_it_causes() {
    # The whole reason this tool exists: everything still resolves, so every
    # single-server query says DNS is fine, and every lookup pays a timeout.
    resolve_facts_json "$TEST_TMPDIR/f.json" \
        'srv.dead=["10.0.0.53"]' 'srv.alive=["10.0.0.54"]' \
        srv.first_dead=true srv.fastest_ms=1.9 srv.slowest_ms=1.9 \
        srv.slowest=10.0.0.54 stub.slowest_ms=5002.0
    out="$(rs --from-facts "$TEST_TMPDIR/f.json")"
    # The verdict is wrapped, so assert on a fragment that cannot straddle
    # a line break rather than on a whole phrase.
    assert_contains "$out" "covering for"
    # The stub slowness must still be reported, just not as the verdict.
    assert_contains "$out" "getaddrinfo"
    verdict="$(printf '%s' "$out" | grep -A2 VERDICT | head -3)"
    assert_not_contains "$verdict" "getaddrinfo"
}

t_a_dead_first_server_is_worse_than_a_dead_second() {
    resolve_facts_json "$TEST_TMPDIR/first.json" \
        'srv.dead=["10.0.0.53"]' srv.first_dead=true
    resolve_facts_json "$TEST_TMPDIR/second.json" \
        'srv.dead=["10.0.0.54"]' srv.first_dead=false
    first="$(rs --from-facts "$TEST_TMPDIR/first.json" --csv)"
    second="$(rs --from-facts "$TEST_TMPDIR/second.json" --csv)"
    assert_contains "$first" "NS_DEAD,CRITICAL"
    assert_contains "$second" "NS_DEAD,WARN"
}

t_disagreement_names_both_answers() {
    resolve_facts_json "$TEST_TMPDIR/f.json" \
        'names.disagree=["db01.example.com"]' \
        'names.all={"db01.example.com": {"answers": {"10.0.0.53": ["10.0.0.7"], "10.0.0.54": ["192.0.2.9"]}, "hosts": null, "by_server": {}, "distinct": 2}}'
    out="$(rs --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "10.0.0.7"
    assert_contains "$out" "192.0.2.9"
    assert_contains "$out" "horizon"
}

t_all_dead_is_not_reported_as_some_dead() {
    resolve_facts_json "$TEST_TMPDIR/f.json" \
        'srv.dead=["10.0.0.53","10.0.0.54"]' 'srv.alive=[]' \
        srv.first_dead=true srv.slowest_ms=null srv.fastest_ms=null
    out="$(rs --from-facts "$TEST_TMPDIR/f.json" --csv)"
    assert_contains "$out" "NS_ALL_DEAD"
    assert_not_contains "$out" "NS_DEAD,"
}

t_thresholds_are_boundaries() {
    resolve_facts_json "$TEST_TMPDIR/lo.json" srv.slowest_ms=99
    resolve_facts_json "$TEST_TMPDIR/hi.json" srv.slowest_ms=101
    lo="$(rs --from-facts "$TEST_TMPDIR/lo.json" --csv)"
    hi="$(rs --from-facts "$TEST_TMPDIR/hi.json" --csv)"
    assert_not_contains "$lo" "NS_SLOW"
    assert_contains "$hi" "NS_SLOW"
}

t_a_stub_resolver_is_declared_as_one() {
    resolve_facts_json "$TEST_TMPDIR/f.json" \
        'res.stub={"127.0.0.53": "systemd-resolved"}' \
        'res.upstreams=["10.0.0.53"]'
    out="$(rs --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "upstreams behind it were not measured"
    assert_contains "$out" "--server 10.0.0.53"
}

t_hosts_file_shadowing_is_reported() {
    resolve_facts_json "$TEST_TMPDIR/f.json" \
        'names.hosts_shadow=["db01.example.com"]' \
        'names.all={"db01.example.com": {"answers": {"10.0.0.53": ["10.0.0.7"]}, "hosts": ["192.168.9.9"], "by_server": {}, "distinct": 1}}'
    out="$(rs --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "192.168.9.9"
    assert_contains "$out" "hosts file wins"
}

t_missing_facts_are_skipped_with_a_reason() {
    resolve_facts_json "$TEST_TMPDIR/f.json" names.disagree=null \
        search.wasted=null
    out="$(rs --from-facts "$TEST_TMPDIR/f.json" --all)"
    assert_contains "$out" "skipped"
    # The reason wraps at its own column now; assert a piece of it that
    # no line break can fall inside.
    assert_contains "$out" "pass a name your"
}

t_csv_header_matches_why_slow() {
    # Same header as why-slow so `agree --merge-csv` can stack them.
    resolve_facts_json "$TEST_TMPDIR/f.json" srv.slowest_ms=800
    out="$(rs --from-facts "$TEST_TMPDIR/f.json" --csv | head -1)"
    assert_eq "$out" "host,ts,rule_id,severity,title,detail,fix"
}

t_exit_codes_are_not_confusable_with_usage() {
    resolve_facts_json "$TEST_TMPDIR/ok.json"
    resolve_facts_json "$TEST_TMPDIR/crit.json" 'srv.dead=["10.0.0.53","10.0.0.54"]'
    resolve_facts_json "$TEST_TMPDIR/warn.json" srv.slowest_ms=300
    rs --from-facts "$TEST_TMPDIR/ok.json" --exit-code >/dev/null
    assert_status $? 0
    set +e
    rs --from-facts "$TEST_TMPDIR/crit.json" --exit-code >/dev/null; rc=$?
    set -e
    assert_status $rc 20
    set +e
    rs --from-facts "$TEST_TMPDIR/warn.json" --exit-code >/dev/null; rc=$?
    set -e
    assert_status $rc 10
    set +e
    rs --from-facts /nonexistent-facts.json >/dev/null 2>&1; rc=$?
    set -e
    assert_status $rc 2
}

t_rules_and_explain_are_generated() {
    out="$(rs --rules)"
    assert_contains "$out" "NS_DISAGREE"
    assert_contains "$out" "needs:"
    one="$(rs --explain NS_DEAD)"
    assert_contains "$one" "in order"
    set +e
    rs --explain NOT_A_RULE >/dev/null 2>&1; rc=$?
    set -e
    assert_status $rc 2
}

t_resolv_conf_is_parsed_in_order() {
    printf '# managed by nothing\nnameserver 10.0.0.53\nnameserver 10.0.0.54\nsearch a.example.com b.example.com\noptions ndots:5 timeout:3 attempts:4 rotate\n' \
        > "$TEST_TMPDIR/resolv.conf"
    out="$(rs --resolv-conf "$TEST_TMPDIR/resolv.conf" --timeout 0.2 \
             --no-stub --facts)"
    assert_contains "$out" '"res.ndots": 5'
    assert_contains "$out" '"res.timeout": 3'
    assert_contains "$out" '"res.attempts": 4'
    assert_contains "$out" '"res.rotate": true'
    # Order is load-bearing: the first entry is the one that costs a
    # timeout on every lookup when it is dead.
    first="$(printf '%s' "$out" | "$PY" -c \
        'import json,sys; print(json.load(sys.stdin)["res.nameservers"][0])')"
    assert_eq "$first" "10.0.0.53"
    # 24 x timeout:3 x attempts:4 is what an application waits.
    assert_contains "$out" '"budget.worst_s": 24'
}

t_a_domain_line_is_a_one_entry_search_list() {
    printf 'nameserver 10.0.0.53\ndomain corp.example.com\n' \
        > "$TEST_TMPDIR/resolv.conf"
    out="$(rs --resolv-conf "$TEST_TMPDIR/resolv.conf" --timeout 0.2 \
             --no-stub --facts)"
    assert_contains "$out" '"corp.example.com"'
}

t_a_mangled_reply_is_an_error_not_an_answer() {
    # A record whose rdlength runs past the end of the packet -- a broken
    # middlebox, a truncating proxy -- used to slice quietly and hand back
    # a one-byte "address".  That bogus value then fed the cross-server
    # comparison, which could report NS_DISAGREE off corruption.  Python
    # slicing never complains; the parser has to.
    "$PY" - "$RS" <<'PYEOF'
import importlib.util, struct, sys
spec = importlib.util.spec_from_file_location("resolve", sys.argv[1])
resolve = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resolve)

qid, name = 0x1234, "db01.example.com"
hdr = struct.pack(">HHHHHH", qid, 0x8180, 1, 1, 0, 0)
qname = b"".join(bytes([len(l)]) + l.encode() for l in name.split(".")) + b"\x00"
tail = b"\x00\x01\x00\x01"

# rdlength says 255 bytes; one byte follows
bad = hdr + qname + tail + b"\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\xff\x7f"
try:
    r = resolve.parse_response(bad, qid, name, 1)
    sys.exit("parsed a truncated record into %r" % (r["answers"],))
except resolve.DNSError:
    pass

# the same record with an honest length still parses
good = hdr + qname + tail + \
    b"\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04\x7f\x00\x00\x01"
r = resolve.parse_response(good, qid, name, 1)
assert r["answers"] == [("A", "127.0.0.1", 60)], r["answers"]
PYEOF
    assert_status $? 0
}

t_a_server_by_name_is_refused_with_the_reason() {
    # Naming a resolver requires resolving the name -- with the very stub
    # this tool is diagnosing.  And a typo'd address reported as "no
    # resolver answered" blames the fleet for a bad argument.
    rc=0
    out="$(rs --server dns1.corp.example --no-stub --timeout 0.2 2>&1)" || rc=$?
    assert_status $rc 2
    assert_contains "$out" "IP address"
    rc=0
    out="$(rs --server 999.1.2.3 --no-stub --timeout 0.2 2>&1)" || rc=$?
    assert_status $rc 2
    # bracketed v6 with a port is still a valid way to write one
    port="$(free_port)"
    start_fake_dns "$port" '{"records": {}}'
    rs --server "127.0.0.1:$port" --no-stub --timeout 1 > /dev/null
}

t_answers_a_real_query_on_loopback() {
    port="$(free_port)"
    start_fake_dns "$port" \
        '{"records": {"db01.example.com": {"A": ["10.0.0.7"], "AAAA": ["2001:db8::7"]}}}'
    out="$(rs --server "127.0.0.1:$port" --no-stub --timeout 2 \
             db01.example.com)"
    assert_contains "$out" "10.0.0.7"
    assert_contains "$out" "2001:db8::7"
    assert_contains "$out" "DNS is not the problem"
}

t_a_silent_server_is_dead_not_slow() {
    port="$(free_port)"
    start_fake_dns "$port" '{"records": {}}'
    # Point at a port nothing is on: no listener, so nothing ever answers.
    dead="$(free_port)"
    out="$(rs --server "127.0.0.1:$dead" --no-stub --timeout 0.3 --csv)"
    assert_contains "$out" "NS_ALL_DEAD"
}

t_two_servers_disagreeing_is_caught_on_the_wire() {
    p1="$(free_port)"
    p2="$(free_port)"
    start_fake_dns "$p1" '{"records": {"db01.example.com": {"A": ["10.0.0.7"]}}}'
    start_fake_dns "$p2" '{"records": {"db01.example.com": {"A": ["192.0.2.9"]}}}'
    out="$(rs --server "127.0.0.1:$p1" --server "127.0.0.1:$p2" \
             --no-stub --type A --timeout 2 db01.example.com --csv)"
    assert_contains "$out" "NS_DISAGREE,CRITICAL"
}

t_record_order_is_not_disagreement() {
    # A resolver rotating its records round-robin is healthy, and reporting
    # it as a disagreement would bury the real ones.
    p1="$(free_port)"
    p2="$(free_port)"
    start_fake_dns "$p1" \
        '{"records": {"web.example.com": {"A": ["10.0.0.1", "10.0.0.2"]}}}'
    start_fake_dns "$p2" \
        '{"records": {"web.example.com": {"A": ["10.0.0.2", "10.0.0.1"]}}}'
    out="$(rs --server "127.0.0.1:$p1" --server "127.0.0.1:$p2" \
             --no-stub --type A --timeout 2 web.example.com --csv)"
    assert_not_contains "$out" "NS_DISAGREE"
}

t_a_dropped_aaaa_is_a_black_hole_not_a_missing_record() {
    port="$(free_port)"
    start_fake_dns "$port" \
        '{"records": {"db01.example.com": {"A": ["10.0.0.7"]}}, "drop": ["AAAA"]}'
    out="$(rs --server "127.0.0.1:$port" --no-stub --timeout 0.3 \
             db01.example.com --csv)"
    assert_contains "$out" "AAAA_STALL"
}

t_truncation_with_no_tcp_is_reported() {
    port="$(free_port)"
    start_fake_dns "$port" \
        '{"records": {"big.example.com": {"A": ["10.0.0.7"]}}, "truncate": ["big.example.com"], "tcp": false}'
    out="$(rs --server "127.0.0.1:$port" --no-stub --type A --timeout 0.3 \
             big.example.com --csv)"
    assert_contains "$out" "TCP53_BLOCKED"
}

t_search_domains_cost_is_measured_not_assumed() {
    port="$(free_port)"
    start_fake_dns "$port" \
        '{"records": {"db01.c.example.com": {"A": ["10.0.0.7"]}}, "nxdomain": ["db01.a.example.com", "db01.b.example.com"]}'
    printf 'nameserver 127.0.0.1\nsearch a.example.com b.example.com c.example.com\n' \
        > "$TEST_TMPDIR/resolv.conf"
    out="$(rs --server "127.0.0.1:$port" --resolv-conf "$TEST_TMPDIR/resolv.conf" \
             --no-stub --type A --timeout 2 db01)"
    assert_contains "$out" "2 wasted queries"
}

t_csv_does_not_swallow_the_name() {
    # `--csv NAME` is the trap that argparse sets with an optional-argument
    # flag next to a positional: the name becomes the output path and the
    # run silently resolves nothing.
    set +e
    out="$(rs --csv db01.example.com 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "reads as a name rather than a file"
    assert_no_file "db01.example.com"
    # An ordinary output path is still an output path.
    resolve_facts_json "$TEST_TMPDIR/f.json"
    rs --from-facts "$TEST_TMPDIR/f.json" --csv "$TEST_TMPDIR/out.csv"
    assert_file_exists "$TEST_TMPDIR/out.csv"
}

t_a_duplicated_nameserver_still_counts_once() {
    # Results are held per server, so a repeated line used to leave
    # srv.count larger than the number of results -- and "every resolver
    # failed" could then never be true, however dead they all were.
    dead="$(free_port)"
    printf 'nameserver 127.0.0.1\nnameserver 127.0.0.1\noptions timeout:3 attempts:2\n' \
        > "$TEST_TMPDIR/resolv.conf"
    out="$(rs --server "127.0.0.1:$dead" --server "127.0.0.1:$dead" \
             --resolv-conf "$TEST_TMPDIR/resolv.conf" --no-stub \
             --timeout 0.3 --csv)"
    assert_contains "$out" "NS_ALL_DEAD"
    # The wait an application faces still counts the file as written,
    # duplicates and all, because the stub works down it in order.
    facts="$(rs --resolv-conf "$TEST_TMPDIR/resolv.conf" --no-stub \
               --timeout 0.3 --facts)"
    assert_contains "$facts" '"res.nameserver_count": 2'
    assert_contains "$facts" '"srv.count": 1'
    assert_contains "$facts" '"budget.worst_s": 12'
}

t_an_empty_fact_file_is_not_a_clean_bill_of_health() {
    printf '{}' > "$TEST_TMPDIR/empty.json"
    out="$(rs --from-facts "$TEST_TMPDIR/empty.json")"
    assert_contains "$out" "nothing could be checked"
    assert_not_contains "$out" "DNS is not the problem"
    printf '[]' > "$TEST_TMPDIR/list.json"
    set +e
    out2="$(rs --from-facts "$TEST_TMPDIR/list.json" 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out2" "does not hold a fact dictionary"
}

t_the_budget_arithmetic_adds_up() {
    # The stub works down resolv.conf as written, duplicates and all, so
    # the budget is counted from the configured list -- but the line was
    # printing the distinct servers probed, so "timeout:5 x attempts:2 x 2
    # servers" sat next to a total of 30. The multiplication has to come
    # to the number beside it, and the repeated line is worth naming since
    # it is the reason for the wait.
    resolve_facts_json "$TEST_TMPDIR/f.json" res.timeout=5 res.attempts=2 \
        'res.nameservers=["10.0.0.53","10.0.0.53","10.0.0.54"]' \
        res.nameserver_count=3 res.duplicates=1 srv.count=2 \
        budget.worst_s=30
    out="$(rs --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "timeout:5 x attempts:2 x 3 servers"
    assert_contains "$out" "repeated line"
    assert_not_contains "$out" "attempts:2 x 2 servers"
}


t_a_query_budget_of_zero_is_refused_not_answered() {
    # A zero timeout is not a fast query, it is no query -- and every
    # resolver then "failed to answer", so this tool announced that no
    # resolver on the box was answering, CRITICAL, about a box whose DNS
    # was fine. skew refuses the same two flags in the same words.
    port="$(free_port)"
    start_fake_dns "$port" '{}'
    for pair in "--timeout 0" "--attempts 0" "--timeout -1"; do
        set +e
        # shellcheck disable=SC2086  # deliberate: a flag and its value
        out="$(rs --server "127.0.0.1:$port" $pair example.com 2>&1)"
        rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "must be positive"
        assert_not_contains "$out" "no resolver"
    done
}


t_ndots_zero_is_a_setting_not_an_absent_one() {
    # `options ndots:0` is the standard fix for search-list latency --
    # try every name absolute, never walk the list -- and `or 1` read
    # that 0 as "not set". So a box that had already solved the problem
    # was told it still had it, and the measurement went out and sent
    # the queries to prove it: search.wasted came back 2 on a resolver
    # that would never have sent them.
    port="$(free_port)"
    start_fake_dns "$port" '{}'
    printf 'nameserver 127.0.0.1\nsearch corp.example lab.example\noptions ndots:0\n' \
        > "$TEST_TMPDIR/rc0"
    set +e
    rs --resolv-conf "$TEST_TMPDIR/rc0" --server "127.0.0.1:$port" \
        --json "$TEST_TMPDIR/o0.json" www >/dev/null 2>&1
    set -e
    got="$("$PY" -c "
import json, sys
f = json.load(open(sys.argv[1]))
f = f.get('facts', f)
print('%s %s' % (f.get('res.ndots'), f.get('search.wasted')))" "$TEST_TMPDIR/o0.json")"
    # ndots survives as 0, and nothing was counted as wasted.
    assert_eq "$got" "0 None"

    # ndots:1, the default, still measures the cost it always did.
    printf 'nameserver 127.0.0.1\nsearch corp.example lab.example\noptions ndots:1\n' \
        > "$TEST_TMPDIR/rc1"
    set +e
    rs --resolv-conf "$TEST_TMPDIR/rc1" --server "127.0.0.1:$port" \
        --json "$TEST_TMPDIR/o1.json" www >/dev/null 2>&1
    set -e
    got="$("$PY" -c "
import json, sys
f = json.load(open(sys.argv[1]))
f = f.get('facts', f)
print('%s %s' % (f.get('res.ndots'), f.get('search.wasted')))" "$TEST_TMPDIR/o1.json")"
    assert_eq "$got" "1 2"
}

echo "resolve"
t_a_dash_is_stdout_not_a_file() {
    # `resolve --json -` once wrote a file called `-` in the current
    # directory, and one was committed to the repository by accident
    #.  `-` is stdout, as it is in reckon, and prints what the
    # bare flag prints.
    resolve_facts_json "$TEST_TMPDIR/f.json"
    cd "$TEST_TMPDIR"
    # The CSV's ts column and the JSON's meta.ts are the clock, so they
    # are left out of the comparison.
    a="$(rs --from-facts f.json --csv - | cut -d, -f1,3-)"
    assert_contains "$a" "host,rule_id,severity"
    assert_eq "$a" "$(rs --from-facts f.json --csv | cut -d, -f1,3-)"
    a="$(rs --from-facts f.json --json - | grep -v '"ts":')"
    assert_contains "$a" '"findings"'
    assert_eq "$a" "$(rs --from-facts f.json --json | grep -v '"ts":')"
    assert_no_file "$TEST_TMPDIR/-"
    # After a name, `-` is still stdout: the check that refuses a value
    # reading as a hostname must not take it for one.
    port="$(free_port)"
    start_fake_dns "$port" \
        '{"records": {"db01.example.com": {"A": ["10.0.0.7"]}}}'
    out="$(rs db01.example.com --server "127.0.0.1:$port" --no-stub \
             --type A --timeout 2 --json -)"
    assert_contains "$out" "10.0.0.7"
    assert_no_file "$TEST_TMPDIR/-"
}

t_a_reader_that_has_gone_is_not_a_traceback() {
    # `resolve --rules | head` ended in a BrokenPipeError traceback and
    # status 1.  A reader that stops reading is ordinary: nothing on
    # stderr and status 0, whether the answer outgrew the buffer, and the
    # write failed, or sat in it until the exit, where the flush did.
    out="$(to_a_closed_pipe "$PY" "$RS" --rules)"
    assert_eq "$out" "status=0"
    out="$(to_a_closed_pipe "$PY" "$RS" --version)"
    assert_eq "$out" "status=0"
}

run_test "healthy dns says so"                 t_healthy_dns_says_so
run_test "dead resolver outranks its slowness" t_dead_first_resolver_outranks_the_slowness_it_causes
run_test "first dead server is worse"          t_a_dead_first_server_is_worse_than_a_dead_second
run_test "disagreement names both answers"     t_disagreement_names_both_answers
run_test "all dead is its own finding"         t_all_dead_is_not_reported_as_some_dead
run_test "thresholds fire only past the line"  t_thresholds_are_boundaries
run_test "a stub resolver is declared"         t_a_stub_resolver_is_declared_as_one
run_test "hosts file shadowing is reported"    t_hosts_file_shadowing_is_reported
run_test "missing facts skip with a reason"    t_missing_facts_are_skipped_with_a_reason
run_test "csv header matches why-slow"         t_csv_header_matches_why_slow
run_test "exit codes avoid usage collision"    t_exit_codes_are_not_confusable_with_usage
run_test "--rules and --explain generated"     t_rules_and_explain_are_generated
run_test "resolv.conf parsed in order"         t_resolv_conf_is_parsed_in_order
run_test "domain line is a search list"        t_a_domain_line_is_a_one_entry_search_list
run_test "answers a real query on loopback"    t_answers_a_real_query_on_loopback
run_test "a silent server is dead, not slow"   t_a_silent_server_is_dead_not_slow
run_test "disagreement caught on the wire"     t_two_servers_disagreeing_is_caught_on_the_wire
run_test "record order is not disagreement"    t_record_order_is_not_disagreement
run_test "a dropped AAAA is a black hole"      t_a_dropped_aaaa_is_a_black_hole_not_a_missing_record
run_test "truncation with no tcp reported"     t_truncation_with_no_tcp_is_reported
run_test "search cost is measured"             t_search_domains_cost_is_measured_not_assumed
run_test "--csv does not swallow the name"     t_csv_does_not_swallow_the_name
run_test "a duplicated nameserver counts once" t_a_duplicated_nameserver_still_counts_once
run_test "an empty fact file is not health"    t_an_empty_fact_file_is_not_a_clean_bill_of_health
run_test "a mangled reply is an error"         t_a_mangled_reply_is_an_error_not_an_answer
run_test "a server by name is refused"         t_a_server_by_name_is_refused_with_the_reason
run_test "the budget arithmetic adds up"      t_the_budget_arithmetic_adds_up
run_test "a zero query budget is refused"     t_a_query_budget_of_zero_is_refused_not_answered
run_test "ndots:0 is a setting, not absent"   t_ndots_zero_is_a_setting_not_an_absent_one
run_test "a dash is stdout, not a file"      t_a_dash_is_stdout_not_a_file

# -- what the book found ----------------------------------------------------

# fact KEY -- one fact from a --facts run on stdin, as Python prints it.
fact() { "$PY" -c 'import json, sys; print(json.load(sys.stdin).get(sys.argv[1]))' "$1"; }

t_a_server_flag_replaces_the_environment_list() {
    # -S was an append action defaulting to RESOLVE_SERVERS, so the flag
    # added to the list instead of replacing it.
    port="$(free_port)"
    dead="$(free_port)"
    start_fake_dns "$port" '{}'
    out="$(RESOLVE_SERVERS="127.0.0.1:$dead" rs --server "127.0.0.1:$port" \
        --no-stub --timeout 0.3 --facts)"
    assert_eq "$(printf '%s' "$out" | fact srv.count)" "1"
    assert_eq "$(printf '%s' "$out" | fact srv.list)" "['127.0.0.1:$port']"
    # Without the flag the environment's list is the one asked.
    out="$(RESOLVE_SERVERS="127.0.0.1:$port,127.0.0.1:$dead" rs --no-stub \
        --timeout 0.3 --facts)"
    assert_eq "$(printf '%s' "$out" | fact srv.count)" "2"
}

t_a_bad_environment_value_is_refused_by_name() {
    set +e
    out="$(RESOLVE_TIMEOUT=abc rs --help 2>&1)"
    rc=$?
    assert_status $rc 2
    assert_contains "$out" "RESOLVE_TIMEOUT is not a number: 'abc'"
    assert_not_contains "$out" "Traceback"
    resolve_facts_json "$TEST_TMPDIR/f.json"
    out="$(RESOLVE_MIN_SEVERITY=bad rs --from-facts "$TEST_TMPDIR/f.json" 2>&1)"
    rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "info, warn, critical"
    assert_not_contains "$out" "Traceback"
}

t_a_report_file_leaves_the_report_on_stdout() {
    resolve_facts_json "$TEST_TMPDIR/f.json" srv.slowest_ms=800
    out="$(rs --from-facts "$TEST_TMPDIR/f.json" --csv "$TEST_TMPDIR/o.csv")"
    assert_contains "$out" "VERDICT"
    assert_contains "$(cat "$TEST_TMPDIR/o.csv")" "NS_SLOW,CRITICAL"
    out="$(rs --from-facts "$TEST_TMPDIR/f.json" --json "$TEST_TMPDIR/o.json")"
    assert_contains "$out" "VERDICT"
    out="$(rs --from-facts "$TEST_TMPDIR/f.json" --json)"
    assert_not_contains "$out" "VERDICT"
}

t_a_short_name_is_tried_with_the_search_list() {
    # `resolve app01` asked every resolver for "app01" alone and reported
    # a CRITICAL "resolved on no server at all" while getaddrinfo, walking
    # the search list, found it.
    port="$(free_port)"
    start_fake_dns "$port" \
        '{"records": {"app01.corp.example": {"A": ["10.0.0.7"]}}, "nxdomain": ["app01.lab.example"]}'
    printf 'nameserver 127.0.0.1\nsearch lab.example corp.example\n' \
        > "$TEST_TMPDIR/rc"
    out="$(rs --resolv-conf "$TEST_TMPDIR/rc" --server "127.0.0.1:$port" \
        --no-stub --timeout 1 app01)"
    assert_not_contains "$out" "resolved on no server"
    assert_contains "$out" "10.0.0.7  (as app01.corp.example)"
    # One search domain came back empty before the one that answered:
    # one name, asked for A and AAAA.
    assert_contains "$out" "2 wasted queries"
    # --no-search asks for the name as typed and nothing else.
    out="$(rs --resolv-conf "$TEST_TMPDIR/rc" --server "127.0.0.1:$port" \
        --no-stub --timeout 1 --no-search app01 --csv)"
    assert_contains "$out" "NAME_FAILS,CRITICAL"
}

t_the_search_walk_asks_every_type() {
    # The search-cost walk asked only for A, so a domain holding only an
    # AAAA record counted as a miss and the walk ran on past the answer.
    port="$(free_port)"
    start_fake_dns "$port" \
        '{"records": {"db01.b.example.com": {"AAAA": ["fd00::7"]}}, "nxdomain": ["db01.a.example.com"]}'
    printf 'nameserver 127.0.0.1\nsearch a.example.com b.example.com c.example.com\n' \
        > "$TEST_TMPDIR/rc"
    out="$(rs --resolv-conf "$TEST_TMPDIR/rc" --server "127.0.0.1:$port" \
        --no-stub --timeout 1 db01 --facts)"
    assert_eq "$(printf '%s' "$out" | fact search.wasted)" "1"
    assert_eq "$(printf '%s' "$out" | fact search.wasted_queries)" "2"
}

t_small_times_and_long_titles_read_cleanly() {
    # A 0.3ms resolver printed as "0ms", and a 28-character title ran into
    # its detail with one space.
    resolve_facts_json "$TEST_TMPDIR/f.json" stub.slowest_ms=400 \
        srv.fastest_ms=0.31
    out="$(rs --from-facts "$TEST_TMPDIR/f.json")"
    assert_contains "$out" "answered in 0.31ms"
    assert_not_contains "$out" "slow part getaddrinfo"
    # On a healthy run the next steps keep the spaces that line them up.
    resolve_facts_json "$TEST_TMPDIR/ok.json"
    out="$(rs --from-facts "$TEST_TMPDIR/ok.json")"
    assert_contains "$out" "why-slow                               (is it the box?)"
}

t_help_says_what_the_exit_statuses_are() {
    # --exit-code's line said "default: always 0", and nothing said what
    # a usage error or an interrupt exits with.
    local out rc
    out="$(rs --help)"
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
    rc=0
    rs --no-such-flag >/dev/null 2>&1 || rc=$?
    assert_status "$rc" 2
}

run_test "--server replaces RESOLVE_SERVERS"  t_a_server_flag_replaces_the_environment_list
run_test "a bad env value is refused by name" t_a_bad_environment_value_is_refused_by_name
run_test "a report file leaves the report"    t_a_report_file_leaves_the_report_on_stdout
run_test "a short name walks the search list" t_a_short_name_is_tried_with_the_search_list
run_test "the search walk asks every type"    t_the_search_walk_asks_every_type
run_test "small times, long titles read well" t_small_times_and_long_titles_read_cleanly
run_test "--help says what it exits with" t_help_says_what_the_exit_statuses_are
run_test "a reader that has gone is no traceback" t_a_reader_that_has_gone_is_not_a_traceback
finish
