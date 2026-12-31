#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher

# reachable: probing, file preservation, and the restore-on-recovery loop.

set -u
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.bash"
RE="$BINNACLE_DIR/reachable.py"

# Fake ssh/ping driven by two files the test writes: $TEST_TMPDIR/ssh_ok and
# ping_ok list the hosts that answer, so a case states the world it wants.
install_fake_probes() {
    cat > "$FAKE_BIN/ssh" <<'SHIM'
#!/bin/bash
host=""
while [ $# -gt 0 ]; do
  case "$1" in -o) shift 2;; -p) shift 2;;
    *) if [ -z "$host" ]; then host="${1#*@}"; fi; shift;;
  esac
done
if grep -qx "$host" "$TEST_TMPDIR/ssh_ok" 2>/dev/null; then exit 0; fi
if grep -qx "$host" "$TEST_TMPDIR/ssh_auth" 2>/dev/null; then
  echo "$host: Permission denied (publickey)." >&2; exit 255
fi
if grep -qx "$host" "$TEST_TMPDIR/ssh_refused" 2>/dev/null; then
  echo "ssh: connect to host $host port 22: Connection refused" >&2; exit 255
fi
if grep -qx "$host" "$TEST_TMPDIR/ssh_dns" 2>/dev/null; then
  echo "ssh: Could not resolve hostname $host: Name or service not known" >&2
  exit 255
fi
echo "ssh: connect to host $host port 22: Connection timed out" >&2
exit 255
SHIM
    cat > "$FAKE_BIN/ping" <<'SHIM'
#!/bin/bash
for a in "$@"; do host="$a"; done
grep -qx "$host" "$TEST_TMPDIR/ping_ok" 2>/dev/null && exit 0
exit 1
SHIM
    chmod +x "$FAKE_BIN/ssh" "$FAKE_BIN/ping"
    : > "$TEST_TMPDIR/ssh_ok"; : > "$TEST_TMPDIR/ping_ok"
    : > "$TEST_TMPDIR/ssh_auth"; : > "$TEST_TMPDIR/ssh_refused"
    : > "$TEST_TMPDIR/ssh_dns"
}

re() {
    "$PY" "$RE" --ssh "$FAKE_BIN/ssh" --ping "$FAKE_BIN/ping" "$@"
}

t_comments_out_only_the_failures() {
    install_fake_probes
    printf 'web01\nweb02\ndb07\n' > "$TEST_TMPDIR/h.txt"
    printf 'web01\nweb02\n' > "$TEST_TMPDIR/ssh_ok"
    set +e
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/out.txt" --quiet
    rc=$?
    set -e
    assert_status $rc 1                 # some host failed
    body="$(cat "$TEST_TMPDIR/out.txt")"
    assert_contains "$body" "web01"
    assert_contains "$body" "# db07"
    assert_contains "$body" "#[unreachable]"
    assert_not_contains "$body" "# web01"
}

t_all_reachable_exits_zero_and_changes_nothing() {
    install_fake_probes
    printf '# a note\n\nweb01\nweb02  # inline\n' > "$TEST_TMPDIR/h.txt"
    printf 'web01\nweb02\n' > "$TEST_TMPDIR/ssh_ok"
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/out.txt" --quiet
    assert_status $? 0
    assert_eq "$(cat "$TEST_TMPDIR/out.txt")" "$(cat "$TEST_TMPDIR/h.txt")"
}

t_preserves_comments_blanks_and_inline_notes() {
    install_fake_probes
    printf '# production tier\n\nweb01  # the fast one\ndb07\n\n# trailing note\n' \
        > "$TEST_TMPDIR/h.txt"
    printf 'web01\n' > "$TEST_TMPDIR/ssh_ok"
    set +e
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/out.txt" --quiet
    set -e
    body="$(cat "$TEST_TMPDIR/out.txt")"
    assert_contains "$body" "# production tier"
    assert_contains "$body" "web01  # the fast one"
    assert_contains "$body" "# trailing note"
    # The blank lines survive, so the file still reads the way it was written.
    assert_eq "$(grep -c '^$' "$TEST_TMPDIR/out.txt")" "2"
}

t_ssh_beats_ping_when_icmp_is_blocked() {
    # A host answering ssh must be kept even with no ping: dropping it would
    # discard a working machine on any network that filters ICMP.
    install_fake_probes
    printf 'noicmp\n' > "$TEST_TMPDIR/h.txt"
    printf 'noicmp\n' > "$TEST_TMPDIR/ssh_ok"
    : > "$TEST_TMPDIR/ping_ok"
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/out.txt" --quiet
    assert_status $? 0
    assert_eq "$(cat "$TEST_TMPDIR/out.txt")" "noicmp"
}

t_restores_hosts_that_come_back() {
    install_fake_probes
    printf 'web01\ndb07\n' > "$TEST_TMPDIR/h.txt"
    printf 'web01\n' > "$TEST_TMPDIR/ssh_ok"
    set +e
    re "$TEST_TMPDIR/h.txt" -i --no-backup --quiet
    set -e
    assert_contains "$(cat "$TEST_TMPDIR/h.txt")" "# db07"

    # db07 comes back.
    printf 'web01\ndb07\n' > "$TEST_TMPDIR/ssh_ok"
    re "$TEST_TMPDIR/h.txt" -i --no-backup --quiet
    assert_status $? 0
    # Restored to exactly the original line, marker and all removed.
    assert_eq "$(cat "$TEST_TMPDIR/h.txt")" "$(printf 'web01\ndb07')"
}

t_restore_keeps_the_inline_comment() {
    install_fake_probes
    printf 'db07  # the important one\n' > "$TEST_TMPDIR/h.txt"
    : > "$TEST_TMPDIR/ssh_ok"
    set +e
    re "$TEST_TMPDIR/h.txt" -i --no-backup --quiet
    set -e
    printf 'db07\n' > "$TEST_TMPDIR/ssh_ok"
    re "$TEST_TMPDIR/h.txt" -i --no-backup --quiet
    assert_eq "$(cat "$TEST_TMPDIR/h.txt")" "db07  # the important one"
}

t_is_idempotent() {
    install_fake_probes
    printf 'web01\ndb07\nghost\n' > "$TEST_TMPDIR/h.txt"
    printf 'web01\n' > "$TEST_TMPDIR/ssh_ok"
    set +e
    re "$TEST_TMPDIR/h.txt" -i --no-backup --quiet
    cp "$TEST_TMPDIR/h.txt" "$TEST_TMPDIR/first.txt"
    re "$TEST_TMPDIR/h.txt" -i --no-backup --quiet
    set -e
    assert_eq "$(cat "$TEST_TMPDIR/h.txt")" "$(cat "$TEST_TMPDIR/first.txt")"
}

t_never_touches_a_hand_written_comment() {
    install_fake_probes
    # A commented host WITHOUT our marker is someone's deliberate note and
    # must be left exactly alone, never re-checked or uncommented.
    printf '# db07 is decommissioned, do not re-add\nweb01\n' \
        > "$TEST_TMPDIR/h.txt"
    printf 'web01\ndb07\n' > "$TEST_TMPDIR/ssh_ok"
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/out.txt" --quiet
    assert_contains "$(cat "$TEST_TMPDIR/out.txt")" \
        "# db07 is decommissioned, do not re-add"
    assert_not_contains "$(cat "$TEST_TMPDIR/out.txt")" "#[unreachable]"
}

t_outcomes_are_distinguished() {
    install_fake_probes
    printf 'auth01\nrefused1\nghost\ndown1\n' > "$TEST_TMPDIR/h.txt"
    printf 'auth01\n' > "$TEST_TMPDIR/ssh_auth"
    printf 'refused1\n' > "$TEST_TMPDIR/ssh_refused"
    printf 'ghost\n' > "$TEST_TMPDIR/ssh_dns"
    set +e
    re "$TEST_TMPDIR/h.txt" --csv "$TEST_TMPDIR/r.csv" --quiet \
        -o "$TEST_TMPDIR/out.txt"
    set -e
    body="$(cat "$TEST_TMPDIR/r.csv")"
    assert_contains "$body" "auth01,auth01,no,no,no,auth"
    assert_contains "$body" "refused"
    assert_contains "$body" "dns"
    # The reason is written into the file, so a later reader knows why.
    assert_contains "$(cat "$TEST_TMPDIR/out.txt")" "ssh refused your key"
    assert_contains "$(cat "$TEST_TMPDIR/out.txt")" "name does not resolve"
}

t_keep_auth_keeps_provisioning_gaps() {
    install_fake_probes
    printf 'auth01\n' > "$TEST_TMPDIR/h.txt"
    printf 'auth01\n' > "$TEST_TMPDIR/ssh_auth"
    printf 'auth01\n' > "$TEST_TMPDIR/ping_ok"
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/out.txt" --quiet --keep-auth
    assert_status $? 0
    assert_eq "$(cat "$TEST_TMPDIR/out.txt")" "auth01"
}

t_require_modes() {
    install_fake_probes
    printf 'h1\n' > "$TEST_TMPDIR/h.txt"
    printf 'h1\n' > "$TEST_TMPDIR/ssh_ok"     # ssh yes, ping no
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/a.txt" --quiet --require ssh
    assert_status $? 0
    set +e
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/b.txt" --quiet --require ping
    rc=$?
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/c.txt" --quiet --require both
    rc2=$?
    set -e
    assert_status $rc 1
    assert_status $rc2 1
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/d.txt" --quiet --require any
    assert_status $? 0
}

t_range_with_mixed_results_expands() {
    # A range line cannot be half-commented, so it is expanded and each host
    # judged on its own -- anything else keeps dead hosts live or drops good
    # ones.
    install_fake_probes
    printf 'node[01-03]\n' > "$TEST_TMPDIR/h.txt"
    printf 'node02\n' > "$TEST_TMPDIR/ssh_ok"
    set +e
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/out.txt" --quiet
    set -e
    body="$(cat "$TEST_TMPDIR/out.txt")"
    assert_contains "$body" "# node01"
    assert_contains "$body" "# node03"
    assert_eq "$(grep -cx 'node02' "$TEST_TMPDIR/out.txt")" "1"
}

t_range_all_good_stays_compact() {
    install_fake_probes
    printf 'node[01-03]\n' > "$TEST_TMPDIR/h.txt"
    printf 'node01\nnode02\nnode03\n' > "$TEST_TMPDIR/ssh_ok"
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/out.txt" --quiet
    assert_eq "$(cat "$TEST_TMPDIR/out.txt")" "node[01-03]"
}

t_in_place_keeps_a_backup() {
    install_fake_probes
    printf 'web01\ndb07\n' > "$TEST_TMPDIR/h.txt"
    printf 'web01\n' > "$TEST_TMPDIR/ssh_ok"
    set +e
    re "$TEST_TMPDIR/h.txt" -i --quiet
    set -e
    assert_file_exists "$TEST_TMPDIR/h.txt.bak"
    assert_eq "$(cat "$TEST_TMPDIR/h.txt.bak")" "$(printf 'web01\ndb07')"
}

t_dry_run_contacts_nobody() {
    install_fake_probes
    printf 'web01\nnode[01-02]\n' > "$TEST_TMPDIR/h.txt"
    out="$(re "$TEST_TMPDIR/h.txt" --dry-run)"
    assert_eq "$out" "$(printf 'web01\nnode01\nnode02')"
}

t_name_equals_address_form() {
    install_fake_probes
    printf 'web01=10.0.0.5\n' > "$TEST_TMPDIR/h.txt"
    printf '10.0.0.5\n' > "$TEST_TMPDIR/ssh_ok"   # the address is contacted
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/out.txt" --quiet
    assert_status $? 0
    assert_eq "$(cat "$TEST_TMPDIR/out.txt")" "web01=10.0.0.5"
}

t_a_range_on_both_sides_pairs_up_in_order() {
    # app[01-02]=10.20.1.[1-2] is two hosts, each name at its own address.
    # Expanded as one string it was four: each name at each address.
    install_fake_probes
    printf 'app[01-02]=10.20.1.[1-2]\n' > "$TEST_TMPDIR/h.txt"
    out="$(re "$TEST_TMPDIR/h.txt" --dry-run)"
    assert_eq "$out" "$(printf 'app01=10.20.1.1\napp02=10.20.1.2')"
    # All good: the line stays as written.
    printf '10.20.1.1\n10.20.1.2\n' > "$TEST_TMPDIR/ssh_ok"
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/out.txt" --quiet
    assert_status $? 0
    assert_eq "$(cat "$TEST_TMPDIR/out.txt")" "app[01-02]=10.20.1.[1-2]"
    # Mixed: one line per pair, and only the pair that failed is out.
    printf '10.20.1.2\n' > "$TEST_TMPDIR/ssh_ok"
    set +e
    re "$TEST_TMPDIR/h.txt" -i --no-backup --quiet; rc=$?
    set -e
    assert_status $rc 1
    body="$(cat "$TEST_TMPDIR/h.txt")"
    assert_contains "$body" "#[split] app[01-02]=10.20.1.[1-2]"
    assert_contains "$body" "# app01=10.20.1.1  #[unreachable]"
    assert_eq "$(grep -cx 'app02=10.20.1.2' "$TEST_TMPDIR/h.txt")" "1"
    assert_eq "$(wc -l < "$TEST_TMPDIR/h.txt" | tr -d ' ')" "3"
    # Healed: the range is put back as it was written.
    printf '10.20.1.1\n10.20.1.2\n' > "$TEST_TMPDIR/ssh_ok"
    re "$TEST_TMPDIR/h.txt" -i --no-backup --quiet
    assert_status $? 0
    assert_eq "$(cat "$TEST_TMPDIR/h.txt")" "app[01-02]=10.20.1.[1-2]"
    # A range in the name alone is every name at the one address written.
    printf 'vip[1-2]=10.20.1.9\n' > "$TEST_TMPDIR/v.txt"
    out="$(re "$TEST_TMPDIR/v.txt" --dry-run)"
    assert_eq "$out" "$(printf 'vip1=10.20.1.9\nvip2=10.20.1.9')"
}

t_a_range_on_both_sides_of_different_lengths_is_refused() {
    # Refused by name, exit 2, before anything is probed or rewritten.
    install_fake_probes
    : > "$TEST_TMPDIR/probed"
    for spec in 'app[01-03]=10.20.1.[1-2]' 'app=10.20.1.[1-2]'; do
        printf 'web01\n%s\n' "$spec" > "$TEST_TMPDIR/h.txt"
        cp "$TEST_TMPDIR/h.txt" "$TEST_TMPDIR/orig.txt"
        set +e
        out="$(re "$TEST_TMPDIR/h.txt" -i 2>&1)"; rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "range in '$spec'"
        assert_contains "$out" "same count"
        assert_eq "$(cat "$TEST_TMPDIR/h.txt")" "$(cat "$TEST_TMPDIR/orig.txt")"
        assert_no_file "$TEST_TMPDIR/h.txt.bak"
    done
}

t_brackets_that_do_not_pair_are_refused() {
    # A range is only read between a [ and its ]: the half-written one
    # was probed as the address "10.20.1.[1-2".  Refused by name, exit 2,
    # before anything is probed or rewritten.
    install_fake_probes
    for spec in 'app[1-2]=10.20.1.[1-2' 'app[1-2' 'app1-2]'; do
        printf 'web01\n%s  # a note [sic\n' "$spec" > "$TEST_TMPDIR/h.txt"
        cp "$TEST_TMPDIR/h.txt" "$TEST_TMPDIR/orig.txt"
        set +e
        out="$(re "$TEST_TMPDIR/h.txt" -i 2>&1)"; rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "bad brackets in host token '$spec'"
        assert_eq "$(cat "$TEST_TMPDIR/h.txt")" "$(cat "$TEST_TMPDIR/orig.txt")"
        assert_no_file "$TEST_TMPDIR/h.txt.bak"
    done
    # Nor is a range read with nothing between its brackets: app[] was
    # probed as a host of that name.
    for spec in 'app[]' 'app[]=10.20.1.1'; do
        printf 'web01\n%s\n' "$spec" > "$TEST_TMPDIR/h.txt"
        cp "$TEST_TMPDIR/h.txt" "$TEST_TMPDIR/orig.txt"
        set +e
        out="$(re "$TEST_TMPDIR/h.txt" -i 2>&1)"; rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "empty brackets in host token '$spec'"
        assert_eq "$(cat "$TEST_TMPDIR/h.txt")" "$(cat "$TEST_TMPDIR/orig.txt")"
        assert_no_file "$TEST_TMPDIR/h.txt.bak"
    done
    # A bracket in a comment is nobody's range.
    printf 'web01  # see [the note\n# and ] this one\n' > "$TEST_TMPDIR/c.txt"
    out="$(re "$TEST_TMPDIR/c.txt" --dry-run)"
    assert_eq "$out" "web01"
}

t_one_name_at_two_addresses_is_two_entries() {
    # Each entry of the list is probed and judged on its own line, so a
    # name written at two addresses is two checks, not one kept and one
    # dropped.
    printf 'app01=10.0.0.1\napp01=10.0.0.2\n' > "$TEST_TMPDIR/two.txt"
    out="$(re "$TEST_TMPDIR/two.txt" --dry-run)"
    assert_eq "$out" "$(printf 'app01=10.0.0.1\napp01=10.0.0.2')"
}

t_help_says_how_a_range_pairs_and_how_it_exits() {
    out="$("$PY" "$RE" --help)"
    assert_contains "$out" "app[01-02]=10.0.0.[1-2]"
    assert_contains "$out" "pairs up in order"
    assert_contains "$out" "Exit status"
    assert_contains "$out" "  1   at least one host checked is not usable"
    assert_contains "$out" "  130 interrupted"
}

t_recheck_only_touches_commented_lines() {
    install_fake_probes
    printf 'web01\n# db07  #[unreachable] no ping, no ssh - 2026-01-01\n' \
        > "$TEST_TMPDIR/h.txt"
    printf 'db07\n' > "$TEST_TMPDIR/ssh_ok"    # web01 would fail if checked
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/out.txt" --quiet --recheck-only
    body="$(cat "$TEST_TMPDIR/out.txt")"
    assert_contains "$body" "db07"
    assert_not_contains "$body" "#[unreachable]"
    # web01 was never contacted, so it stays exactly as written.
    assert_contains "$body" "web01"
    assert_not_contains "$body" "# web01"
}

t_ipv6_entries_are_probed_not_mangled() {
    # This tool rewrites the file it is given, so mis-parsing "::1" into
    # the address ":" meant commenting out working hosts on the strength
    # of a parse bug.
    printf 'web01\n::1\nv6=[fe80::1]:2222\n' > "$TEST_TMPDIR/hosts.txt"
    out="$(re "$TEST_TMPDIR/hosts.txt" --dry-run 2>&1)"
    assert_contains "$out" "::1"
    assert_contains "$out" "v6=[fe80::1]:2222"
    # --dry-run contacts nobody and leaves the file exactly as it was.
    assert_eq "$(cat "$TEST_TMPDIR/hosts.txt")" \
        "$(printf 'web01\n::1\nv6=[fe80::1]:2222')"
    # An address that is not an address still stops the run up front.
    printf 'web01\n2001:db8::1::2\n' > "$TEST_TMPDIR/bad.txt"
    set +e
    bad="$(re "$TEST_TMPDIR/bad.txt" --dry-run 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$bad" "not a valid IPv6 address"
}

t_an_inline_comment_survives_a_split_range() {
    # A range line with mixed results is expanded to one line per host,
    # and each carries the original inline comment across verbatim --
    # spacing included, since this tool promises to comment and uncomment
    # a file rather than to reformat it.
    install_fake_probes
    printf 'web[01-03]  # the slow ones\n' > "$TEST_TMPDIR/h.txt"
    printf 'web01\nweb02\n' > "$TEST_TMPDIR/ssh_ok"
    set +e
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/out.txt" --quiet
    set -e
    body="$(cat "$TEST_TMPDIR/out.txt")"
    assert_contains "$body" "web01  # the slow ones"
    assert_not_contains "$body" "#the slow ones"
}

t_a_port_outside_the_range_is_refused() {
    # This tool rewrites the file it is given on the strength of the
    # probe, so a port that cannot be connected to would comment out every
    # entry carrying it for a reason that was never on the network.
    install_fake_probes
    printf 'web01=10.0.0.1:99999\n' > "$TEST_TMPDIR/h.txt"
    set +e
    out="$(re "$TEST_TMPDIR/h.txt" --quiet 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "out of range"
}

# -- the rough edges the book found ---------------------------------

t_require_ping_says_why_and_never_says_kept() {
    # Under --require ping or both, a host that answers ssh and not ping is
    # commented out -- and was written up as ssh saw it: "reachable" as
    # the reason in the file, no line in the summary (which has none for
    # ok), and counted in the advice among the hosts that were "kept".
    install_fake_probes
    printf 'web01\nweb07\n' > "$TEST_TMPDIR/h.txt"
    printf 'web01\nweb07\n' > "$TEST_TMPDIR/ssh_ok"
    printf 'web01\n' > "$TEST_TMPDIR/ping_ok"
    for req in ping both; do
        set +e
        err="$(re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/out.txt" \
               --require "$req" 2>&1 >/dev/null)"
        rc=$?
        set -e
        assert_status $rc 1
        body="$(cat "$TEST_TMPDIR/out.txt")"
        assert_contains "$body" "# web07  #[unreachable] answers ssh, not ping (--require $req)"
        assert_not_contains "$body" "] reachable"
        assert_contains "$err" "no-ping   web07"
        assert_not_contains "$err" "kept"
    done
    # A gate on a probe that cannot run would comment out every host.
    rc=0; err="$(re "$TEST_TMPDIR/h.txt" --require ping --no-ping 2>&1)" \
        || rc=$?
    assert_status $rc 2
    assert_contains "$err" "--require ping needs ping"
}

t_the_date_says_since_when() {
    # The date on a commented-out line was rewritten to today on every
    # run, so a file run from cron changed daily with nothing in the
    # fleet changed, and never said how long a host had been gone.
    install_fake_probes
    printf 'web01\n# db07  #[unreachable] no ping, no ssh - 2026-01-01\n' \
        > "$TEST_TMPDIR/h.txt"
    printf 'web01\n' > "$TEST_TMPDIR/ssh_ok"
    set +e
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/out.txt" --quiet
    set -e
    assert_contains "$(cat "$TEST_TMPDIR/out.txt")" \
        "# db07  #[unreachable] no ping, no ssh - 2026-01-01"
}

t_a_split_range_is_put_back_when_it_heals() {
    # A range with mixed results is split into one line per host, and was
    # never put back: once every host answered again the file still held
    # three lines where the user had written one range.
    install_fake_probes
    printf '# web tier\nnode[01-03]  # the slow ones\ndb01\n' \
        > "$TEST_TMPDIR/h.txt"
    cp "$TEST_TMPDIR/h.txt" "$TEST_TMPDIR/orig.txt"
    printf 'node02\ndb01\n' > "$TEST_TMPDIR/ssh_ok"
    set +e
    re "$TEST_TMPDIR/h.txt" -i --no-backup --quiet
    set -e
    body="$(cat "$TEST_TMPDIR/h.txt")"
    assert_contains "$body" "#[split] node[01-03]  # the slow ones"
    assert_eq "$(grep -cx 'node02  # the slow ones' "$TEST_TMPDIR/h.txt")" "1"
    assert_contains "$body" "# node01  # the slow ones  #[unreachable]"
    # still mixed: the same file again, byte for byte
    cp "$TEST_TMPDIR/h.txt" "$TEST_TMPDIR/split.txt"
    set +e
    re "$TEST_TMPDIR/h.txt" -i --no-backup --quiet
    set -e
    assert_eq "$(cat "$TEST_TMPDIR/h.txt")" "$(cat "$TEST_TMPDIR/split.txt")"
    # --recheck-only tries the two that are out, and not node02
    printf 'node01\nnode03\ndb01\n' > "$TEST_TMPDIR/ssh_ok"
    re "$TEST_TMPDIR/h.txt" -o "$TEST_TMPDIR/re.txt" --quiet --recheck-only
    assert_eq "$(cat "$TEST_TMPDIR/re.txt")" "$(cat "$TEST_TMPDIR/orig.txt")"
    # all three back: the range is put back as it was written
    printf 'node01\nnode02\nnode03\ndb01\n' > "$TEST_TMPDIR/ssh_ok"
    err="$(re "$TEST_TMPDIR/h.txt" -i --no-backup 2>&1)"
    assert_eq "$(cat "$TEST_TMPDIR/h.txt")" "$(cat "$TEST_TMPDIR/orig.txt")"
    assert_contains "$err" "restored 2 that came back: node01 node03"
    # a block edited since is left as the lines it now is
    printf '#[split] web[01-02]\nweb01  # rebooted\n# web02  #[unreachable] ssh timed out - 2026-01-01\n' \
        > "$TEST_TMPDIR/e.txt"
    printf 'web01\nweb02\n' > "$TEST_TMPDIR/ssh_ok"
    re "$TEST_TMPDIR/e.txt" -o "$TEST_TMPDIR/eo.txt" --quiet
    assert_eq "$(cat "$TEST_TMPDIR/eo.txt")" \
        "$(printf '#[split] web[01-02]\nweb01  # rebooted\nweb02')"
}

t_an_empty_list_is_a_usage_error() {
    # A list with no hosts in it exited 1 -- the status cron reads as
    # "something is down".  And --recheck-only on a list with nothing
    # commented out is nothing to do, not a failure.
    install_fake_probes
    printf '# nothing here yet\n\n' > "$TEST_TMPDIR/empty.txt"
    rc=0; out="$(re "$TEST_TMPDIR/empty.txt" 2>&1)" || rc=$?
    assert_status $rc 2
    assert_contains "$out" "no host entries"
    printf 'web01\n' > "$TEST_TMPDIR/h.txt"
    rc=0; out="$(re "$TEST_TMPDIR/h.txt" --recheck-only 2>/dev/null)" || rc=$?
    assert_status $rc 0
    assert_eq "$out" "web01"
}

t_a_variable_that_is_not_a_number_is_refused_by_name() {
    for v in REACHABLE_JOBS REACHABLE_TIMEOUT; do
        rc=0; out="$(env "$v=lots" "$PY" "$RE" --help 2>&1)" || rc=$?
        assert_status $rc 2
        assert_contains "$out" "$v is not a"
        assert_contains "$out" "'lots'"
        assert_not_contains "$out" "Traceback"
    done
}

t_a_csv_written_to_a_file_leaves_the_list_on_stdout() {
    # With --csv FILE the list vanished from stdout, though only stdout
    # going to the CSV is a reason for it to.
    install_fake_probes
    printf 'web01\nweb02\n' > "$TEST_TMPDIR/h.txt"
    printf 'web01\nweb02\n' > "$TEST_TMPDIR/ssh_ok"
    out="$(re "$TEST_TMPDIR/h.txt" --quiet --csv "$TEST_TMPDIR/r.csv")"
    assert_eq "$out" "$(printf 'web01\nweb02')"
    assert_contains "$(cat "$TEST_TMPDIR/r.csv")" "web02,web02,"
    out="$(re "$TEST_TMPDIR/h.txt" --quiet --json "$TEST_TMPDIR/r.json")"
    assert_eq "$out" "$(printf 'web01\nweb02')"
    # and to stdout, the CSV is all there is
    out="$(re "$TEST_TMPDIR/h.txt" --quiet --csv)"
    assert_eq "$(printf '%s\n' "$out" | head -1)" \
        "host,addr,ping,ssh,usable,outcome,detail,duration_s"
    assert_eq "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "3"
}

echo "reachable"
t_rewriting_keeps_the_file_it_was_given() {
    # This is the one tool that edits a file you already had, so the file
    # has to come back as itself.  Temp-file-plus-rename loses two things
    # unless they are carried across: a 0600 inventory came back 0644,
    # publishing the name of every box in it, and a symlink -- how an
    # inventory usually points into a shared checkout -- was replaced by
    # a regular file while the file everyone else reads stayed stale.
    install_fake_probes
    printf 'web01\ndb07\n' > "$TEST_TMPDIR/private.txt"
    chmod 600 "$TEST_TMPDIR/private.txt"
    re "$TEST_TMPDIR/private.txt" -i --no-ping --quiet > /dev/null 2>&1 || true
    assert_eq "$(stat -c '%a' "$TEST_TMPDIR/private.txt")" "600"

    mkdir -p "$TEST_TMPDIR/shared"
    printf 'web01\n' > "$TEST_TMPDIR/shared/hosts.txt"
    ln -s shared/hosts.txt "$TEST_TMPDIR/inventory"
    re "$TEST_TMPDIR/inventory" -i --no-ping --quiet > /dev/null 2>&1 || true
    if [ ! -L "$TEST_TMPDIR/inventory" ]; then
        fail "the symlink was replaced by a regular file"
    fi
    # and the edit landed on the file the link points at, not beside it
    assert_contains "$(cat "$TEST_TMPDIR/shared/hosts.txt")" "#[unreachable]"
}

t_a_dash_is_stdout_not_a_file() {
    # `resolve --json -` once wrote a file called `-` in the current
    # directory, and one was committed to the repository by accident
    #.  `-` is stdout, as it is in reckon, and prints what the
    # bare flag prints.
    install_fake_probes
    printf 'web01\nweb02\n' > "$TEST_TMPDIR/h.txt"
    printf 'web01\nweb02\n' > "$TEST_TMPDIR/ssh_ok"
    cd "$TEST_TMPDIR"
    # duration_s is the clock, so only the columns before it are compared.
    a="$(re h.txt --quiet --csv - | cut -d, -f1-7)"
    assert_contains "$a" "web02,web02,"
    assert_eq "$a" "$(re h.txt --quiet --csv | cut -d, -f1-7)"
    a="$(re h.txt --quiet --json -)"
    assert_contains "$a" '"summary"'
    assert_no_file "$TEST_TMPDIR/-"
}

t_a_reader_that_has_gone_is_not_a_traceback() {
    # `reachable hosts.txt --dry-run | head` ended in a BrokenPipeError traceback and
    # status 1.  A reader that stops reading is ordinary: nothing on
    # stderr and status 0, whether the answer outgrew the buffer, and the
    # write failed, or sat in it until the exit, where the flush did.
    printf 'web[01-40]\n' > "$TEST_TMPDIR/hosts.txt"
    out="$(to_a_closed_pipe "$PY" "$RE" "$TEST_TMPDIR/hosts.txt" --dry-run)"
    assert_eq "$out" "status=0"
    out="$(to_a_closed_pipe "$PY" "$RE" --version)"
    assert_eq "$out" "status=0"
}

run_test "ipv6 entries are probed"             t_ipv6_entries_are_probed_not_mangled
run_test "comments out only the failures"      t_comments_out_only_the_failures
run_test "all reachable: exit 0, no change"    t_all_reachable_exits_zero_and_changes_nothing
run_test "preserves comments, blanks, notes"   t_preserves_comments_blanks_and_inline_notes
run_test "ssh beats ping when icmp is blocked" t_ssh_beats_ping_when_icmp_is_blocked
run_test "restores hosts that come back"       t_restores_hosts_that_come_back
run_test "restore keeps the inline comment"    t_restore_keeps_the_inline_comment
run_test "is idempotent"                       t_is_idempotent
run_test "never touches a hand-written note"   t_never_touches_a_hand_written_comment
run_test "outcomes are distinguished"          t_outcomes_are_distinguished
run_test "--keep-auth keeps provisioning gaps" t_keep_auth_keeps_provisioning_gaps
run_test "--require modes"                     t_require_modes
run_test "mixed range expands"                 t_range_with_mixed_results_expands
run_test "all-good range stays compact"        t_range_all_good_stays_compact
run_test "-i keeps a backup"                   t_in_place_keeps_a_backup
run_test "--dry-run contacts nobody"           t_dry_run_contacts_nobody
run_test "name=address form"                   t_name_equals_address_form
run_test "a range on both sides pairs up"      t_a_range_on_both_sides_pairs_up_in_order
run_test "brackets that do not pair are refused" t_brackets_that_do_not_pair_are_refused
run_test "one name at two addresses is two entries" t_one_name_at_two_addresses_is_two_entries
run_test "unequal sides of a range are refused" t_a_range_on_both_sides_of_different_lengths_is_refused
run_test "--help has pairing and exit status"  t_help_says_how_a_range_pairs_and_how_it_exits
run_test "--recheck-only is narrow"            t_recheck_only_touches_commented_lines
run_test "rewriting keeps the file given"     t_rewriting_keeps_the_file_it_was_given
run_test "inline comment survives a split" t_an_inline_comment_survives_a_split_range
run_test "a port outside the range is refused" t_a_port_outside_the_range_is_refused
run_test "a dash is stdout, not a file" t_a_dash_is_stdout_not_a_file
run_test "--require ping says why, not kept"  t_require_ping_says_why_and_never_says_kept
run_test "the date says since when"           t_the_date_says_since_when
run_test "a healed split range is put back"   t_a_split_range_is_put_back_when_it_heals
run_test "an empty list is a usage error"     t_an_empty_list_is_a_usage_error
run_test "a non-numeric variable is refused"  t_a_variable_that_is_not_a_number_is_refused_by_name
run_test "--csv FILE leaves the list"         t_a_csv_written_to_a_file_leaves_the_list_on_stdout
run_test "a reader that has gone is no traceback" t_a_reader_that_has_gone_is_not_a_traceback
finish
