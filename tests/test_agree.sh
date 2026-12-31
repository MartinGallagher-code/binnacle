#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher

# agree: host lists, fan-out, consensus grouping, normalization, safety.
#
# Everything runs through the fake ssh/scp shim, so no network and no
# second machine are involved.

set -u
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.bash"
AG="$BINNACLE_DIR/agree.py"

# The verb comes first, then flags -- so a verb-taking call passes the verb
# as $1 and this helper inserts the transports after it.
ag() { "$PY" "$AG" run --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp" "$@"; }
ag_verb() {
    local verb="$1"; shift
    "$PY" "$AG" "$verb" --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp" "$@"
}

seed() {
    install_fake_ssh
    for h in node01 node02 node03; do
        fake_host "$h"; echo "openssl-3.0.13" > "$FAKE_ROOT/$h/answer"
    done
    for h in node31 node47; do
        fake_host "$h"; echo "openssl-3.0.2" > "$FAKE_ROOT/$h/answer"
    done
    fake_host_unreachable node09
}

t_top_level_flags_survive_verb_defaulting() {
    # `agree -- cmd` defaults to the run verb, and that defaulting used to
    # swallow --version into a parser which has no such flag.
    out="$("$PY" "$AG" --version)"
    assert_contains "$out" "0."
    "$PY" "$AG" --help > /dev/null
    assert_status $? 0
    out="$("$PY" "$AG" help)"
    assert_contains "$out" "script"
    assert_contains "$out" "doctor"
}

t_ranges_expand() {
    out="$("$PY" "$AG" hosts -S 'node[01-03]')"
    assert_eq "$out" "$(printf 'node01\nnode02\nnode03')"
    out="$("$PY" "$AG" hosts -S 'rack[a-b]-n[1,3]')"
    assert_contains "$out" "racka-n1"
    assert_contains "$out" "rackb-n3"
}

t_a_range_on_both_sides_pairs_up_in_order() {
    # Expanded as one string, app[01-02]=10.20.1.[1-2] was each name at
    # each address, and the first address won for both names: two names,
    # one machine, compared with itself and found to agree.
    out="$("$PY" "$AG" hosts -S 'app[01-02]=10.20.1.[1-2]')"
    assert_eq "$out" "$(printf 'app01=10.20.1.1\napp02=10.20.1.2')"
    # A port rides along, and so does a second range on each side.
    out="$("$PY" "$AG" hosts -S 'app[1-2]=10.20.1.[1-2]:2222')"
    assert_eq "$out" "$(printf 'app1=10.20.1.1:2222\napp2=10.20.1.2:2222')"
    out="$("$PY" "$AG" hosts -S 'r[a-b]n[1-2]=10.0.[1-2].[1-2]')"
    assert_eq "$out" "$(printf 'ran1=10.0.1.1\nran2=10.0.1.2\nrbn1=10.0.2.1\nrbn2=10.0.2.2')"
    # From a file as well, and what it prints reads back as the same list.
    printf 'app[01-02]=10.20.1.[1-2]  # the pair\n' > "$TEST_TMPDIR/hosts.txt"
    out="$("$PY" "$AG" hosts --servers "$TEST_TMPDIR/hosts.txt")"
    assert_eq "$out" "$(printf 'app01=10.20.1.1\napp02=10.20.1.2')"
    assert_eq "$("$PY" "$AG" hosts -S "$(echo "$out" | paste -sd, -)")" "$out"
    # A range in the name alone is every name at the one address written.
    out="$("$PY" "$AG" hosts -S 'vip[1-2]=10.20.1.9')"
    assert_eq "$out" "$(printf 'vip1=10.20.1.9\nvip2=10.20.1.9')"
    # The run goes to both machines, and they are told apart.
    install_fake_ssh
    fake_host 10.20.1.1; echo "kernel 5.14" > "$FAKE_ROOT/10.20.1.1/answer"
    fake_host 10.20.1.2; echo "kernel 6.1" > "$FAKE_ROOT/10.20.1.2/answer"
    set +e
    out="$(ag -S 'app[01-02]=10.20.1.[1-2]' --quiet -- cat answer)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "app01"
    assert_contains "$out" "app02"
    assert_eq "$(grep -c '^ssh 10.20.1.1 ' "$FAKE_SSH_LOG")" "1"
    assert_eq "$(grep -c '^ssh 10.20.1.2 ' "$FAKE_SSH_LOG")" "1"
}

t_a_range_on_both_sides_of_different_lengths_is_refused() {
    # Nothing to pair the third name with, and no address to guess: the
    # token is refused by name before any host is contacted.
    install_fake_ssh
    for spec in 'app[01-03]=10.20.1.[1-2]' 'app[01-02]=10.20.1.[1-3]' \
                'app=10.20.1.[1-2]'; do
        for verb in hosts run; do
            set +e
            out="$(ag_verb "$verb" -S "$spec" -- true 2>&1)"; rc=$?
            set -e
            assert_status $rc 2
            assert_contains "$out" "range in '$spec'"
            assert_contains "$out" "same count"
        done
    done
    assert_eq "$(ssh_calls)" "0"
}

t_one_name_at_two_addresses_is_refused() {
    # Keeping the first address ran the command on one machine and never
    # said the other had been left out.  Refused by name, exit 2, before
    # any host is contacted.
    install_fake_ssh
    for spec in 'app01=10.0.0.1,app01=10.0.0.2' 'app01,app01=10.0.0.1' \
                'app01=10.0.0.1,app01=10.0.0.1:2222'; do
        for verb in hosts run; do
            set +e
            out="$(ag_verb "$verb" -S "$spec" -- true 2>&1)"; rc=$?
            set -e
            assert_status $rc 2
            assert_contains "$out" "host 'app01' is given twice with different addresses"
        done
    done
    assert_eq "$(ssh_calls)" "0"
    # From a file as well, and the refusal quotes both spellings.
    printf 'app01=10.0.0.1\ndb01\napp01=10.0.0.2\n' > "$TEST_TMPDIR/two.txt"
    set +e
    out="$("$PY" "$AG" hosts --servers "$TEST_TMPDIR/two.txt" 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "'app01=10.0.0.1' and 'app01=10.0.0.2'"
    # The same host written twice is still one host, said once.
    out="$("$PY" "$AG" hosts -S 'app01=10.0.0.1,db01,app01=10.0.0.1')"
    assert_eq "$out" "$(printf 'app01=10.0.0.1\ndb01')"
}

t_brackets_that_do_not_pair_are_refused() {
    # A range is only read between a [ and its ]: the half-written one
    # went on as text, and "10.0.0.[1-2" as the address of both hosts.
    install_fake_ssh
    for spec in 'app[1-2]=10.0.0.[1-2' 'app[1-2' 'app1-2]' 'app[[1,2]]'; do
        for verb in hosts run; do
            set +e
            out="$(ag_verb "$verb" -S "$spec" -- true 2>&1)"; rc=$?
            set -e
            assert_status $rc 2
            assert_contains "$out" "bad brackets in host token '$spec'"
        done
    done
    assert_eq "$(ssh_calls)" "0"
    # Brackets that do pair are untouched: a range, two ranges, an
    # IPv6 address with its port.
    out="$("$PY" "$AG" hosts -S 'r[a-b]n[1,2]=[fe80::1]:2222')"
    assert_eq "$(echo "$out" | wc -l | tr -d ' ')" "4"
    assert_contains "$out" "rbn2=[fe80::1]:2222"
}

t_empty_brackets_are_refused() {
    # A range is only read when something stands between its brackets,
    # so app[] went on as a host of that name.  Refused by name, exit 2,
    # before any host is contacted.
    install_fake_ssh
    for spec in 'app[]' 'app[]=10.0.0.1' 'app[1-2]=10.0.0.[]'; do
        for verb in hosts run; do
            set +e
            out="$(ag_verb "$verb" -S "$spec" -- true 2>&1)"; rc=$?
            set -e
            assert_status $rc 2
            assert_contains "$out" "empty brackets in host token '$spec'"
        done
    done
    assert_eq "$(ssh_calls)" "0"
}

t_names_that_are_one_address_are_said_once_on_stderr() {
    # vip[1-2]=ADDR is two names at one address, and is not refused: but
    # each name is then asked the same machine, and their agreeing says
    # nothing about a second one.  Said once, on stderr; the grouping,
    # the exit status and every document are what they were.
    seed
    cd "$TEST_TMPDIR"
    out="$(ag -S 'vip[1-2]=node01,node02' --csv r.csv --json r.json \
           -- cat answer 2> err)"
    assert_status $? 0
    assert_contains "$out" "3 hosts, 1 group, 3 agree"
    assert_not_contains "$out" "one address"
    assert_eq "$(grep -c 'one address' err)" 1
    assert_contains "$(cat err)" "2 names are one address (node01 is vip1, vip2): a machine answers once under each of its names, and agrees with itself"
    assert_not_contains "$(cat r.csv r.json)" "one address"
    # stdout still carries only the document it was asked for
    out="$(ag -S 'vip[1-2]=node01' --quiet --json - -- cat answer 2> err)"
    printf '%s' "$out" | "$PY" -c 'import json,sys; json.load(sys.stdin)'
    assert_contains "$(cat err)" "2 names are one address"
    # a bare name and another name for it, and two addresses at once
    out="$("$PY" "$AG" hosts -S 'node01,alias=node01,a=10.0.0.1:2222,b=10.0.0.1:2222' 2> err)"
    assert_eq "$(echo "$out" | wc -l | tr -d ' ')" "4"
    assert_contains "$(cat err)" "4 names are 2 addresses (node01 is node01, alias; 10.0.0.1:2222 is a, b)"
    # one address on two ports is two places, and a list where every
    # name has its own address says nothing; nor does what --first cut
    "$PY" "$AG" hosts -S 'a=10.0.0.1:2201,b=10.0.0.1:2202,node01,node02' \
        > /dev/null 2> err
    assert_eq "$(cat err)" ""
    "$PY" "$AG" hosts -S 'vip[1-2]=node01' --first 1 > /dev/null 2> err
    assert_eq "$(cat err)" ""
}

t_help_says_how_a_range_pairs_and_how_it_exits() {
    out="$("$PY" "$AG" --help)"
    assert_contains "$out" "app[01-02]=10.0.0.[1-2]"
    assert_contains "$out" "pairs up in order"
    assert_contains "$out" "Exit status"
    assert_contains "$out" "  3   a host failed"
    assert_contains "$out" "  130 interrupted"
}

t_host_file_comments_and_order() {
    printf '# a comment\nnode02\n\nnode01  # trailing\nnode02\n' \
        > "$TEST_TMPDIR/hosts.txt"
    out="$("$PY" "$AG" hosts --servers "$TEST_TMPDIR/hosts.txt")"
    # Input order preserved, duplicates dropped.
    assert_eq "$out" "$(printf 'node02\nnode01')"
}

t_the_old_inline_spelling_is_gone() {
    # -H named a machine inline; --server is that flag now, so that one
    # word covers naming a machine on the command line whichever
    # instrument you picked up. -H is not kept as a short form: it is the
    # spelling being retired, and -S is the one that matches --servers.
    mkdir -p "$TEST_TMPDIR/inline" && cd "$TEST_TMPDIR/inline" || return 1
    rc=0; out="$("$PY" "$AG" hosts -H node01 2>&1)" || rc=$?
    assert_status 2 "$rc" "-H is not an option any more"
    rc=0; out="$("$PY" "$AG" hosts --host node01 2>&1)" || rc=$?
    assert_status 2 "$rc" "--host never was agree's and still is not"
    # Both spellings it does answer to.
    out="$("$PY" "$AG" hosts -S node01,node02 2>/dev/null)"
    assert_eq "$out" "$(printf 'node01\nnode02')"
    out="$("$PY" "$AG" hosts --server 'node[01-02]' 2>/dev/null)"
    assert_eq "$out" "$(printf 'node01\nnode02')"
}

t_the_old_hosts_spelling_is_gone() {
    # --hosts was this flag's name and briefly its alias, and AGREE_HOSTS
    # the matching variable. Neither is read now: one name for one thing.
    #
    # The fixture is deliberately not called hosts.txt or servers.txt,
    # and it runs somewhere neither exists. collect_hosts falls back to
    # either of those in the working directory when nothing else names a
    # fleet, so a test sitting next to one cannot tell "the flag was
    # read" from "the fallback found it" -- which is how the first draft
    # of this test passed the AGREE_HOSTS case it was written to fail.
    mkdir -p "$TEST_TMPDIR/gone" && cd "$TEST_TMPDIR/gone" || return 1
    printf 'node02\nnode01\n' > "$TEST_TMPDIR/fleet.txt"
    rc=0; out="$("$PY" "$AG" hosts --hosts "$TEST_TMPDIR/fleet.txt" 2>&1)" || rc=$?
    assert_status 2 "$rc" "an option that does not exist is a usage error"
    assert_contains "$out" "--hosts"
    # The name it does answer to works.
    out="$("$PY" "$AG" hosts --servers "$TEST_TMPDIR/fleet.txt" 2>/dev/null)"
    assert_eq "$out" "$(printf 'node02\nnode01')"
    # AGREE_SERVERS is read; AGREE_HOSTS is not, and does not quietly
    # become a fleet of nothing either -- with no source at all, refuse.
    out="$(AGREE_SERVERS="$TEST_TMPDIR/fleet.txt" "$PY" "$AG" hosts 2>/dev/null)"
    assert_eq "$out" "$(printf 'node02\nnode01')"
    rc=0; out="$(env -u AGREE_SERVERS AGREE_HOSTS="$TEST_TMPDIR/fleet.txt" \
           "$PY" "$AG" hosts 2>&1)" || rc=$?
    assert_status 2 "$rc" "AGREE_HOSTS is not read any more"
    assert_contains "$out" "no hosts given"
}

t_majority_is_baseline_and_minority_is_diffed() {
    seed
    set +e
    out="$(ag -S 'node[01-03],node31,node47' --quiet -- cat answer)"
    rc=$?
    set -e
    assert_status $rc 1                      # divergence, no failures
    assert_contains "$out" "GROUP 1"
    assert_contains "$out" "<- baseline"
    assert_contains "$out" "node01 node02 node03"
    assert_contains "$out" "-openssl-3.0.13"
    assert_contains "$out" "+openssl-3.0.2"
}

t_unreachable_is_a_group_not_an_error() {
    seed
    set +e
    out="$(ag -S 'node[01-03],node09' --quiet -- cat answer)"
    rc=$?
    set -e
    assert_status $rc 3                      # a failure outranks divergence
    assert_contains "$out" "unreachable"
    assert_contains "$out" "node09"
    assert_contains "$out" "never answered"
}

t_unanimous_exits_zero() {
    seed
    set +e
    ag -S 'node[01-03]' --quiet -- cat answer >/dev/null
    rc=$?
    set -e
    assert_status $rc 0
}

t_same_output_different_exit_codes_split() {
    # Identical stdout but a different status is not the same answer.
    install_fake_ssh
    fake_host a; fake_host b
    printf 'echo same\n' > "$FAKE_ROOT/a/run.sh"
    printf 'echo same; exit 3\n' > "$FAKE_ROOT/b/run.sh"
    set +e
    out="$(ag -S a,b --quiet -- sh run.sh)"
    set -e
    assert_contains "$out" "GROUP 1"
    assert_contains "$out" "GROUP 2"
    assert_contains "$out" "exit:3"
}

t_order_is_host_list_order_not_completion() {
    install_fake_ssh
    fake_host slow; fake_host fast
    printf 'sleep 0.4; echo x\n' > "$FAKE_ROOT/slow/run.sh"
    printf 'echo x\n'            > "$FAKE_ROOT/fast/run.sh"
    # Run it twice; only the recorded order is under test.
    ag -S slow,fast --quiet --csv "$TEST_TMPDIR/1.csv" -- sh run.sh >/dev/null
    ag -S slow,fast --quiet --csv "$TEST_TMPDIR/2.csv" -- sh run.sh >/dev/null
    assert_eq "$(cut -d, -f1 < "$TEST_TMPDIR/1.csv")" \
              "$(cut -d, -f1 < "$TEST_TMPDIR/2.csv")"
    assert_contains "$(cat "$TEST_TMPDIR/1.csv")" "slow"
}

t_mask_hosts_makes_hostname_output_agree() {
    install_fake_ssh
    for h in n1 n2; do fake_host "$h"; done
    # Each host echoes its own name: byte-exact can never agree.
    set +e
    # The single quotes are the point: $PWD must expand on the
    # far side, not here.
    # shellcheck disable=SC2016
    strict="$(ag -S n1,n2 --quiet --strict -- 'echo $(basename $PWD)')"
    set -e
    assert_contains "$strict" "GROUP 2"
    # shellcheck disable=SC2016
    loose="$(ag -S n1,n2 --quiet --mask-hosts -- 'echo $(basename $PWD)')"
    assert_not_contains "$loose" "GROUP 2"
    assert_contains "$loose" "%HOST%"
}

t_normalizations_are_disclosed() {
    seed
    out="$(ag -S node01 --quiet --loose -- cat answer)"
    assert_contains "$out" "normalized:"
    assert_contains "$out" "mask-numbers"
    # And the report warns that masking numbers can manufacture agreement.
    assert_contains "$out" "you masked numbers"
}

t_sort_lines_ignores_order() {
    install_fake_ssh
    fake_host a; fake_host b
    printf 'printf "x\\ny\\n"\n' > "$FAKE_ROOT/a/run.sh"
    printf 'printf "y\\nx\\n"\n' > "$FAKE_ROOT/b/run.sh"
    set +e
    plain="$(ag -S a,b --quiet -- sh run.sh)"
    set -e
    assert_contains "$plain" "GROUP 2"
    sorted="$(ag -S a,b --quiet --sort-lines -- sh run.sh)"
    assert_not_contains "$sorted" "GROUP 2"
}

t_danger_guard_refuses_without_yes() {
    seed
    set +e
    out="$(ag -S node01 -- rm -rf /var/log 2>&1)"
    rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "refusing"
    assert_contains "$out" "--yes"
    assert_eq "$(ssh_calls)" "0"
}

t_dry_run_contacts_nobody() {
    seed
    out="$(ag -S 'node[01-03]' --dry-run -- uname -r)"
    assert_contains "$out" "BatchMode=yes"
    assert_eq "$(ssh_calls)" "0"
}

t_first_limits_the_blast_radius() {
    seed
    ag -S 'node[01-03]' --first 2 --quiet -- cat answer >/dev/null 2>&1 || true
    assert_eq "$(ssh_calls)" "2"
}

t_sudo_is_always_non_interactive() {
    seed
    ag -S node01 --sudo --dry-run -- id > "$TEST_TMPDIR/out" 2>&1
    assert_contains "$(cat "$TEST_TMPDIR/out")" "sudo -n id"
}

t_script_pushes_runs_and_cleans_up() {
    install_fake_ssh
    fake_host a
    printf '#!/bin/sh\necho hello from script\n' > "$TEST_TMPDIR/s.sh"
    chmod +x "$TEST_TMPDIR/s.sh"
    out="$(ag_verb script "$TEST_TMPDIR/s.sh" -S a --quiet --remote-dir agreetmp -- )"
    assert_contains "$out" "hello from script"
    log="$(cat "$FAKE_SSH_LOG")"
    assert_contains "$log" "scp a agreetmp/agree."
    assert_contains "$log" "chmod +x"
    # the run's own directory goes, through the guard, and --remote-dir,
    # which this run made, goes with it once it is empty
    assert_contains "$log" "refusing to remove agreetmp/agree."
    # shellcheck disable=SC2016  # the guard's own text, unexpanded
    assert_contains "$log" 'rm -rf -- "$w"'
    assert_not_contains "$log" "rm -rf agreetmp "
    assert_no_file "$FAKE_ROOT/a/agreetmp"
}

t_script_resolves_a_bundled_tool_name() {
    # `agree script why-slow` has to work from a pip install, where the
    # caller has no idea which site-packages directory holds why_slow.py.
    # The name is looked up next to agree.py itself, hyphens normalized.
    install_fake_ssh
    fake_host a
    out="$(ag_verb script why-slow -S a --quiet --remote-dir agreetmp \
        -- --explain SWAP_THRASH)"
    assert_contains "$out" "SWAP_THRASH"
    log="$(cat "$FAKE_SSH_LOG")"
    assert_contains "$log" "scp a agreetmp/agree."
    assert_contains "$log" "why_slow.py"
    assert_no_file "$FAKE_ROOT/a/agreetmp"
}

t_script_unknown_name_lists_the_bundled_tools() {
    # The failure has to teach: name what could have been meant.
    install_fake_ssh
    fake_host a
    set +e
    out="$(ag_verb script no-such-tool -S a --quiet -- 2>&1)"
    rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "no such script or bundled tool"
    assert_contains "$out" "why-slow"
    # An explicit path never falls back to the bundle lookup.
    set +e
    out="$(ag_verb script ./no/such/dir/why-slow -S a --quiet -- 2>&1)"
    rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "no such script:"
}

t_a_flooding_host_is_killed_not_grouped() {
    # One box caught in a log storm must not sink the whole fan-out: with
    # everything buffered, a single runaway host grew this process by the
    # size of whatever it printed, multiplied by --jobs.  Past --max-output
    # the host is killed and reported; its front half is not grouped,
    # because a truncated flood agreeing with anything means nothing.
    cat > "$TEST_TMPDIR/ssh_flood" <<'SHIM'
#!/bin/bash
head -c 2000000 /dev/zero | tr '\0' 'x'
SHIM
    chmod +x "$TEST_TMPDIR/ssh_flood"
    rc=0
    out="$("$PY" "$AG" run --ssh "$TEST_TMPDIR/ssh_flood" \
             -S node01 --max-output 100000 --timeout 30 -- uname 2>&1)" || rc=$?
    assert_status $rc 3
    assert_contains "$out" "exceeded --max-output"
    # the captured prefix must not appear as a group's output
    assert_not_contains "$out" "xxxxxxxxxx"
}

t_a_bad_argument_is_refused_before_the_fan_out() {
    # A regex that will not compile used to surface as a traceback from
    # inside the per-host normalizer once the fan-out was underway, and a
    # typo'd --servers path fell through to being a hostname -- a fleet of
    # one bogus host that then failed as "unreachable", blaming the
    # network for a typo.
    rc=0; out="$(ag -S n1 --grep '([unclosed' --quiet -- x 2>&1)" || rc=$?
    assert_status $rc 2
    assert_contains "$out" "bad --grep"
    assert_not_contains "$out" "Traceback"
    rc=0; out="$(ag -S n1 --scrub '*bad' --quiet -- x 2>&1)" || rc=$?
    assert_status $rc 2
    assert_contains "$out" "bad --scrub"
    rc=0; out="$(ag_verb hosts --servers ./no/such/hosts.txt 2>&1)" || rc=$?
    assert_status $rc 2
    assert_contains "$out" "no such host file"
    rc=0; out="$(ag_verb hosts --servers /tmp 2>&1)" || rc=$?
    assert_status $rc 2
    assert_contains "$out" "no such host file"
}

t_a_host_printing_junk_does_not_become_a_column() {
    # Aligning the merge by column name means every host's header joins
    # the merged one -- so a host that printed an error to stdout and
    # exited 0 could contribute its complaint as a *column*.  Version
    # skew is a partial overlap; sharing nothing with the schema is a
    # different tool's output, and is reported rather than merged.
    cat > "$TEST_TMPDIR/ssh_junk" <<'SHIM'
#!/bin/bash
case "$*" in
  *node01*) printf 'host,ts,rule_id,severity,title,detail,fix\nnode01,1,SWAP,critical,swapping,bad,add ram\n' ;;
  *node02*) printf 'why_slow.py: cannot read /proc/stat: Permission denied\n' ;;
esac
exit 0
SHIM
    chmod +x "$TEST_TMPDIR/ssh_junk"
    rc=0
    out="$("$PY" "$AG" run -S node01,node02 --ssh "$TEST_TMPDIR/ssh_junk" \
             --merge-csv "$TEST_TMPDIR/junk.csv" --quiet -- x --csv 2>&1)" || rc=$?
    assert_contains "$out" "not this CSV"
    assert_contains "$out" "node02"
    # the header is the schema, not the schema plus an error message
    assert_eq "$(head -1 "$TEST_TMPDIR/junk.csv")" \
        "ssh_host,host,ts,rule_id,severity,title,detail,fix"
    assert_eq "$(grep -c . "$TEST_TMPDIR/junk.csv")" "2"
}

t_mixed_tool_versions_merge_by_column_name() {
    # These tools get scp'd to machines and stay there, so a fleet runs
    # mixed versions.  Stacking an older host's rows positionally filed
    # its values under the wrong headers; aligning by name keeps every
    # value under its own column, blanks what a host does not have, and
    # says the skew out loud.
    cat > "$TEST_TMPDIR/ssh_skew" <<'SHIM'
#!/bin/bash
case "$*" in
  *node01*) printf 'host,ts,rule_id,severity,title,detail,fix\nnode01,1,SWAP,critical,swapping,bad,add ram\n' ;;
  *node02*) printf 'host,ts,severity,rule_id,title,detail\nnode02,2,critical,SWAP,swapping,bad\n' ;;
esac
SHIM
    chmod +x "$TEST_TMPDIR/ssh_skew"
    rc=0
    out="$("$PY" "$AG" run -S node01,node02 --ssh "$TEST_TMPDIR/ssh_skew" \
             --merge-csv "$TEST_TMPDIR/skew.csv" --quiet -- x --csv 2>&1)" || rc=$?
    assert_contains "$out" "column skew"
    assert_contains "$out" "node02"
    # node02 reordered severity and rule_id, and lacks fix: the merged row
    # must keep SWAP under rule_id and critical under severity anyway.
    row2="$(grep '^node02' "$TEST_TMPDIR/skew.csv")"
    assert_eq "$row2" "node02,node02,2,SWAP,critical,swapping,bad,"
}

t_merge_csv_stacks_and_prefixes_ssh_host() {
    install_fake_ssh
    for h in a b; do
        fake_host "$h"
        printf 'printf "host,rule\\n%s,OK\\n"\n' "$h" > "$FAKE_ROOT/$h/run.sh"
    done
    # Hosts a and b give different answers, so agree exits 1 by design.
    ag -S a,b --quiet --merge-csv "$TEST_TMPDIR/m.csv" -- sh run.sh \
        >/dev/null 2>&1 || true
    body="$(cat "$TEST_TMPDIR/m.csv")"
    assert_eq "$(head -1 "$TEST_TMPDIR/m.csv")" "ssh_host,host,rule"
    assert_contains "$body" "a,a,OK"
    assert_contains "$body" "b,b,OK"
    # The header must appear exactly once, not once per host.
    assert_eq "$(grep -c 'ssh_host' "$TEST_TMPDIR/m.csv")" "1"
}

t_mask_hosts_masks_names_not_substrings() {
    # A plain substring replace turns a host called "sql" into %HOST%
    # inside "postgresql", which corrupts the comparison it was meant to
    # enable -- and does it differently on each host, producing exactly the
    # spurious groups it exists to remove.
    install_fake_ssh
    for h in sql db; do
        fake_host "$h"
        printf 'echo "postgresql restarted on %s, adb loaded"\n' "$h" \
            > "$FAKE_ROOT/$h/run.sh"
    done
    out="$(ag -S sql,db --quiet --mask-hosts -- sh run.sh 2>&1 || true)"
    assert_contains "$out" "postgresql"
    assert_contains "$out" "adb"
    assert_contains "$out" "%HOST%"
}

t_mask_hosts_handles_addresses_and_fqdns() {
    # \b is defined against word characters, and half these tokens do not
    # start with one -- \b::1\b can never match, so an IPv6 address would
    # silently stop being masked.  A bare name must still mask the first
    # label of its own FQDN, since that is the part that differs.
    install_fake_ssh
    for h in node01 node02; do
        fake_host "$h"
        printf 'echo "%s.example.com bound ::1 and 10.0.0.9"\n' "$h" \
            > "$FAKE_ROOT/$h/run.sh"
    done
    out="$(ag -S node01,node02 --quiet --mask-hosts -- sh run.sh 2>&1 || true)"
    assert_contains "$out" "%HOST%.example.com"
    assert_not_contains "$out" "node01.example.com"
    # The two hosts differ only in their own name, so they must now agree.
    assert_not_contains "$out" "GROUP 2"
    # An address must not be masked where it is only a fragment of a
    # longer one: \b treats a dot as a boundary, so \b10.0.0.9\b matches
    # inside 192.10.0.0.9 and would mask a different machine's address.
    fake_host 10.0.0.9
    printf 'echo "peers 10.0.0.9 and 192.10.0.0.9"\n' \
        > "$FAKE_ROOT/10.0.0.9/run.sh"
    frag="$(ag -S 10.0.0.9 --quiet --mask-hosts -- sh run.sh 2>&1 || true)"
    assert_contains "$frag" "peers %HOST% and 192.10.0.0.9"
}

t_ipv6_is_parsed_not_mangled() {
    # Splitting on the last colon turned "::1" into the address ":" on port
    # 1, so every v6 host in a list collapsed to the same nonsense entry.
    # The bracket form carries a port; a bare literal has none.
    assert_eq "$("$PY" "$AG" hosts -S '::1')" "::1"
    assert_eq "$("$PY" "$AG" hosts -S 'v6=[fe80::1]:2222')" "v6=[fe80::1]:2222"
    assert_eq "$("$PY" "$AG" hosts -S '10.0.0.9:2222')" "10.0.0.9=10.0.0.9:2222"
    # This verb exists to be fed to something else, so its output has to
    # read back as the same host -- "fe80::1:2222" would be a different
    # address, and a valid one.
    out="$("$PY" "$AG" hosts -S 'v6=[fe80::1]:2222')"
    assert_eq "$("$PY" "$AG" hosts -S "$out")" "$out"
    # A bracketed address is not a range, however much it looks like one.
    assert_eq "$("$PY" "$AG" hosts -S '[::1]')" "::1"
    assert_eq "$("$PY" "$AG" hosts -S 'node[01-02]')" "$(printf 'node01\nnode02')"
    # Garbage is refused where it is written, not where it fails to connect.
    set +e
    out="$("$PY" "$AG" hosts -S '2001:db8::1::2' 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "not a valid IPv6 address"
}

t_ipv6_reaches_ssh_bare_and_scp_bracketed() {
    # ssh takes `user@::1`; scp splits on the last colon to find the path,
    # so it needs `[::1]:path` or the address loses its tail.
    install_fake_ssh
    fake_host "::1"
    printf '#!/bin/sh\necho v6 ok\n' > "$TEST_TMPDIR/s.sh"
    chmod +x "$TEST_TMPDIR/s.sh"
    out="$(ag_verb script "$TEST_TMPDIR/s.sh" -S '::1' --quiet \
             --remote-dir agreetmp -- )"
    assert_contains "$out" "v6 ok"
    log="$(cat "$FAKE_SSH_LOG")"
    assert_contains "$log" "ssh ::1"
    assert_contains "$log" "scp ::1 agreetmp"
}

t_mask_times_covers_the_machine_readable_one() {
    # Every tool in this package stamps its CSV with epoch seconds, so two
    # hosts answering either side of a tick would otherwise never agree.
    install_fake_ssh
    fake_host a
    printf 'echo "node,1786741765,OK"\n' > "$FAKE_ROOT/a/run.sh"
    fake_host b
    printf 'echo "node,1786741766,OK"\n' > "$FAKE_ROOT/b/run.sh"
    out="$(ag -S a,b --quiet --mask-times -- sh run.sh 2>&1 || true)"
    assert_contains "$out" "1 group"
    assert_contains "$out" "<TS>"
    # An ordinary ten-digit number is not a date and must survive.
    fake_host c
    printf 'echo "bytes 9876543210"\n' > "$FAKE_ROOT/c/run.sh"
    plain="$(ag -S c --quiet --mask-times -- sh run.sh 2>&1 || true)"
    assert_contains "$plain" "9876543210"
}

t_a_port_outside_the_range_is_refused() {
    # The address is validated here rather than left to fail later as a
    # connection error naming the wrong cause, and a port of 0 or 70000 is
    # no more a port than "2001:db8::1::2" is an address.
    set +e
    out="$("$PY" "$AG" hosts -S 'web01=10.0.0.1:99999' 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "out of range"
    # ...and a real one still parses.
    out="$("$PY" "$AG" hosts -S 'web01=10.0.0.1:2222')"
    assert_contains "$out" "2222"
}


t_a_pull_that_brings_nothing_back_is_reported() {
    # --pull exists to bring the files back. Its exit code was thrown
    # away, so a glob that matched nothing, an scp that failed, or a
    # pull-dir that could not be made all looked exactly like success:
    # the report said the fleet agreed, and the directory was empty.
    install_fake_ssh
    fake_host web01
    fake_host web02
    mkdir -p "$FAKE_ROOT/web02/var/tmp/agree"
    printf 'the answer\n' > "$FAKE_ROOT/web02/var/tmp/agree/out.csv"
    set +e
    out="$(ag -S web01,web02 --pull 'out.csv' --pull-dir "$TEST_TMPDIR/got" \
        --quiet -- echo hi 2>&1)"
    rc=$?
    set -e
    # web02 had the file; web01 did not, and that is the finding.
    assert_contains "$out" "PULL FAILED"
    assert_contains "$out" "web01"
    assert_status $rc 3
    assert_file_exists "$TEST_TMPDIR/got/web02/out.csv"
}

t_a_pull_that_works_is_not_a_finding() {
    install_fake_ssh
    for h in web01 web02; do
        fake_host "$h"
        mkdir -p "$FAKE_ROOT/$h/var/tmp/agree"
        printf 'the answer\n' > "$FAKE_ROOT/$h/var/tmp/agree/out.csv"
    done
    out="$(ag -S web01,web02 --pull 'out.csv' --pull-dir "$TEST_TMPDIR/got" \
        --quiet -- echo hi 2>&1)"
    assert_status $? 0
    assert_not_contains "$out" "PULL FAILED"
    assert_file_exists "$TEST_TMPDIR/got/web01/out.csv"
    assert_file_exists "$TEST_TMPDIR/got/web02/out.csv"
}

t_an_unmakeable_pull_dir_does_not_end_the_run() {
    # os.makedirs happens in a worker thread, where an OSError travels up
    # through the pool and replaces the whole report with a traceback --
    # over one host's directory.
    install_fake_ssh
    fake_host web01
    mkdir -p "$FAKE_ROOT/web01/var/tmp/agree"
    printf 'the answer\n' > "$FAKE_ROOT/web01/var/tmp/agree/out.csv"
    # A regular file where the per-host directory has to go.
    mkdir -p "$TEST_TMPDIR/got"
    printf 'in the way\n' > "$TEST_TMPDIR/got/web01"
    set +e
    out="$(ag -S web01 --pull 'out.csv' --pull-dir "$TEST_TMPDIR/got" \
        --quiet -- echo hi 2>&1)"
    rc=$?
    set -e
    assert_status $rc 3
    assert_contains "$out" "PULL FAILED"
    assert_not_contains "$out" "Traceback"
}


t_a_guard_that_reads_zero_as_unset_is_not_a_guard() {
    # --first is the canary you run before the fleet and --limit is the
    # refusal that stops a wide fan-out. Both were `if args.X`, so a zero
    # -- an unset variable in a script, usually -- read as "not given":
    # --first 0 ran every host instead of one, and --limit 0 waved the
    # whole fleet through.
    install_fake_ssh
    for h in web01 web02 web03; do fake_host "$h"; done
    for v in 0 -1; do
        set +e
        out="$(ag -S web01,web02,web03 --first "$v" --quiet -- echo hi 2>&1)"
        rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "--first wants at least 1"
    done
    set +e
    out="$(ag -S web01,web02,web03 --limit 0 --quiet -- echo hi 2>&1)"
    rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "--limit wants at least 1"
}

t_the_canary_still_limits_when_it_is_given_a_number() {
    install_fake_ssh
    for h in web01 web02 web03; do fake_host "$h"; done
    out="$(ag -S web01,web02,web03 --first 2 --quiet -- echo hi 2>&1)"
    assert_contains "$out" "2 hosts"
    # And the wide-run guard still refuses above its number.
    set +e
    out="$(ag -S web01,web02,web03 --limit 2 --quiet -- echo hi 2>&1)"
    rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "refusing to run across 3 hosts"
}

t_other_numbers_that_cannot_mean_anything_are_refused() {
    install_fake_ssh
    fake_host web01
    for pair in "--jobs 0" "--max-output 0" "--timeout 0"; do
        set +e
        # shellcheck disable=SC2086  # deliberate: a flag and its value
        out="$(ag -S web01 $pair --quiet -- echo hi 2>&1)"
        rc=$?
        set -e
        assert_status $rc 2
    done
}


t_hosts_that_agree_on_nothing_are_not_unanimous() {
    # The failure this tool exists to prevent, arrived at from the other
    # side: a normalization that removes every line leaves every host
    # holding the same empty string, and the report used to call that
    # unanimity -- "Every host gave the same answer. Nothing to chase
    # here." -- about a fleet nobody had compared. --grep for a line that
    # is absent everywhere is not a typo, it is the ordinary case where
    # its absence is the finding.
    install_fake_ssh
    for h in web01 web02 web03; do
        fake_host "$h"
        printf 'i am %s\n' "$h" > "$FAKE_ROOT/$h/who"
    done
    # Without the filter they genuinely disagree: three groups. That is
    # exit 1 on its own, so it must not abort the case.
    set +e
    out="$(ag -S web01,web02,web03 --quiet -- cat who 2>&1)"
    set -e
    assert_contains "$out" "3 groups"

    set +e
    out="$(ag -S web01,web02,web03 --grep zzz-absent --quiet -- cat who 2>&1)"
    rc=$?
    set -e
    assert_contains "$out" "NOTHING LEFT"
    assert_contains "$out" "agree on nothing"
    assert_not_contains "$out" "Nothing to chase here"
    assert_status $rc 1
}

t_a_fleet_that_really_is_silent_still_agrees() {
    # A command that prints nothing everywhere is an answer, and hosts
    # agreeing on it agree. Only output that was there and was removed
    # counts as a comparison that did not happen.
    install_fake_ssh
    for h in web01 web02 web03; do fake_host "$h"; done
    out="$(ag -S web01,web02,web03 --quiet -- true 2>&1)"
    assert_status $? 0
    assert_contains "$out" "Nothing to chase here"
    assert_not_contains "$out" "NOTHING LEFT"
}

t_slices_that_can_only_empty_the_comparison_are_refused() {
    # --field is 1-based, so --field 0 is an off-by-one that handed back
    # an empty string for every line. A negative --tail is quieter: it
    # slices to lines[1:], dropping the first line rather than keeping
    # the last N.
    install_fake_ssh
    fake_host web01
    for pair in "--field 0" "--field -1" "--tail -1" "--head -1" "--tail 0"; do
        set +e
        # shellcheck disable=SC2086  # deliberate: a flag and its value
        out="$(ag -S web01 $pair --quiet -- hostname 2>&1)"
        rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "wants at least 1"
    done
    # The real thing still slices.
    out="$(ag -S web01 --tail 1 --full --quiet -- 'printf "a\nb\n"' 2>&1)"
    assert_contains "$out" "b"
    assert_not_contains "$out" "    a"
}

# -- what a host's login shell prints before the command ----------
#
# sshd runs the command through the user's login shell, which reads its
# startup files first.  A host with a .bashrc in its sandbox (fake_login_rc)
# has its bash read that before the command, so it prints ahead of it on
# stdout and stderr, as a chatty ~/.bashrc does under a real sshd.

GREETING='Welcome to node7 -- scheduled maintenance Friday'
WARNING='bash: warning: setlocale: LC_ALL: cannot change locale (en_US.UTF-8)'
NOISY="echo '$GREETING'; echo '$WARNING' >&2"

# agree.Runner on fake hosts, for what the CLI does not show: each host's
# answer byte for byte, and how many bytes of what came were its login
# shell's.  The command is $CASE_CMD, more flags $CASE_FLAGS, a file to
# push $CASE_PUSH.  One JSON line per host, this run's mark as <MARK>.
write_runner() {
    cat > "$TEST_TMPDIR/runner.py" <<'PYEOF'
import json, os, shlex, sys
sys.path.insert(0, sys.argv[1])
import agree

args = agree.build_parser()[0].parse_args(
    ["run", "--ssh", os.environ["FAKE_BIN"] + "/ssh",
     "--scp", os.environ["FAKE_BIN"] + "/scp", "--timeout", "20"]
    + shlex.split(os.environ.get("CASE_FLAGS", "")))
r = agree.Runner(args)
push = [os.environ["CASE_PUSH"]] if os.environ.get("CASE_PUSH") else None
for name in sys.argv[2:]:
    x = r.run_one(agree.Host(name, name), os.environ["CASE_CMD"], push=push)
    print(json.dumps({"outcome": x.outcome, "rc": int(x.rc),
                      "out": x.stdout.replace(r.mark, "<MARK>"),
                      "err": x.stderr.replace(r.mark, "<MARK>"),
                      "cut": x.preamble}))
PYEOF
}
answers() { "$PY" "$TEST_TMPDIR/runner.py" "$BINNACLE_DIR" "$@"; }
# the answer without the count of what was cut
answer_only() { sed 's/, "cut": [0-9]*}$/}/'; }

t_a_login_shell_greeting_does_not_split_the_fleet() {
    # The ticket's reproduction: both hosts answered Linux, and 0.11.0
    # reported two groups and told the owner to fix the quiet one.
    install_fake_ssh
    fake_host node7; fake_host node8
    fake_login_rc node7 "$NOISY"
    out="$(ag -S node7,node8 --csv "$TEST_TMPDIR/r.csv" \
             --json "$TEST_TMPDIR/r.json" -- uname -s 2> "$TEST_TMPDIR/err")"
    assert_status $? 0
    assert_contains "$out" "2 hosts, 1 group, 2 agree"
    assert_contains "$out" "Nothing to chase here"
    assert_not_contains "$out" "Welcome"
    assert_not_contains "$out" "setlocale"
    assert_not_contains "$(cat "$TEST_TMPDIR/r.json")" "Welcome"
    # the host is not flagged: ok, in the one group, with the command's
    # own byte counts
    assert_contains "$(cat "$TEST_TMPDIR/r.json")" '"outcome": "ok"'
    assert_not_contains "$(cat "$TEST_TMPDIR/r.json")" '"outcome": "failed"'
    assert_eq "$(cut -d, -f3,7,8 "$TEST_TMPDIR/r.csv" | sed 1d | sort -u)" "ok,6,0"
    # said once, on stderr, naming the host; the text itself is not said
    err="$(cat "$TEST_TMPDIR/err")"
    assert_eq "$(grep -c 'printed before the command' "$TEST_TMPDIR/err")" 1
    assert_contains "$err" "1 host's login shell printed before the command (node7): dropped from its answer (--keep-preamble keeps it)"
    assert_not_contains "$err" "Welcome"
    # --stderr merge puts stderr in the answer: not the warning, though
    out="$(ag -S node7,node8 --stderr merge -- uname -s 2> /dev/null)"
    assert_contains "$out" "1 group, 2 agree"
    # several hosts are counted, and a quiet fleet says nothing
    fake_host node9
    fake_login_rc node9 "$NOISY"
    ag -S node7,node8,node9 -- uname -s > /dev/null 2> "$TEST_TMPDIR/err"
    assert_contains "$(cat "$TEST_TMPDIR/err")" "2 hosts' login shells printed before the command (node7, node9): dropped from their answers"
    ag -S node8 -- uname -s > /dev/null 2> "$TEST_TMPDIR/err"
    assert_eq "$(cat "$TEST_TMPDIR/err")" ""
}

t_a_login_shell_warning_is_not_the_commands_error() {
    # The first stderr line is a failed host's error: the command's own,
    # not the setlocale warning its login shell printed first.
    install_fake_ssh
    fake_host node7; fake_host node8
    fake_login_rc node7 "echo '$WARNING' >&2"
    set +e
    out="$(ag -S node7,node8 -- 'echo "widget: no such widget" >&2; exit 4' 2> /dev/null)"
    rc=$?
    set -e
    assert_status $rc 3
    assert_contains "$out" "2 hosts, 1 group"
    assert_contains "$out" "exit:4"
    assert_contains "$out" "    widget: no such widget"
    assert_not_contains "$out" "setlocale"
    # agree's own commands go after the line too: a push that fails says
    # why, not what the login shell said
    echo x > "$TEST_TMPDIR/x"
    set +e
    out="$(ag -S node7 --push "$TEST_TMPDIR/x" --remote-dir /dev/null/agree \
             -- true 2> /dev/null)"
    set -e
    assert_contains "$out" "push-failed"
    assert_contains "$out" "    mkdir"
    assert_not_contains "$out" "setlocale"
}

t_keep_preamble_keeps_the_raw_stream() {
    install_fake_ssh
    fake_host node7; fake_host node8
    fake_login_rc node7 "$NOISY"
    set +e
    out="$(ag -S node7,node8 --keep-preamble -- uname -s 2> "$TEST_TMPDIR/err")"
    rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "2 hosts, 2 groups, 1 agree"
    assert_contains "$out" "$GREETING"
    assert_eq "$(cat "$TEST_TMPDIR/err")" ""
    # AGREE_KEEP_PREAMBLE=1 is the same, and =0 does not mean keep it
    set +e
    out="$(AGREE_KEEP_PREAMBLE=1 ag -S node7,node8 -- uname -s 2> /dev/null)"
    set -e
    assert_contains "$out" "2 groups, 1 agree"
    out="$(AGREE_KEEP_PREAMBLE=0 ag -S node7,node8 -- uname -s 2> /dev/null)"
    assert_contains "$out" "1 group, 2 agree"
    # byte for byte what 0.11.0 kept: the greeting before the answer, the
    # warning before the command's stderr, and only the line taken off
    write_runner
    CASE_FLAGS=--keep-preamble \
        CASE_CMD='printf "a\tb\n\nc"; printf "e1\ne2\n" >&2; exit 3' \
        answers node7 > "$TEST_TMPDIR/got"
    assert_eq "$(cat "$TEST_TMPDIR/got")" "{\"outcome\": \"failed\", \"rc\": 3, \"out\": \"$GREETING\\na\\tb\\n\\nc\", \"err\": \"$WARNING\\ne1\\ne2\\n\", \"cut\": 0}"
    # and it goes out as 0.11.0 sent it: the line on stderr only
    : > "$FAKE_SSH_LOG"
    ag -S node8 --keep-preamble -- true > /dev/null
    assert_eq "$(grep -o 'echo agree[.]' "$FAKE_SSH_LOG" | wc -l | tr -d ' ')" 1
    : > "$FAKE_SSH_LOG"
    ag -S node8 -- true > /dev/null
    assert_eq "$(grep -o 'echo agree[.]' "$FAKE_SSH_LOG" | wc -l | tr -d ' ')" 2
}

t_without_the_line_nothing_is_cut() {
    install_fake_ssh
    fake_host node7
    write_runner
    # a startup file that ends the shell before the command runs: the line
    # never comes, so all of it is kept, and nothing is said
    fake_login_rc node7 "echo Welcome; echo 'going away' >&2; exit 0"
    CASE_CMD='echo Linux' answers node7 > "$TEST_TMPDIR/got"
    assert_eq "$(cat "$TEST_TMPDIR/got")" '{"outcome": "ok", "rc": 0, "out": "Welcome\n", "err": "going away\n", "cut": 0}'
    ag -S node7 -- echo Linux > /dev/null 2> "$TEST_TMPDIR/err"
    assert_eq "$(cat "$TEST_TMPDIR/err")" ""
    # one that hands the session to something else
    fake_login_rc node7 'exec echo hijacked'
    CASE_CMD='echo Linux' answers node7 > "$TEST_TMPDIR/got"
    assert_eq "$(cat "$TEST_TMPDIR/got")" '{"outcome": "ok", "rc": 0, "out": "hijacked\n", "err": "", "cut": 0}'
    # more than 64 KiB before the line, on either stream: kept whole, and
    # the line itself still taken off when it comes
    fake_login_rc node7 'head -c 70000 /dev/zero | tr "\0" g; echo; head -c 70000 /dev/zero | tr "\0" w >&2; echo >&2'
    CASE_CMD='echo Linux; echo oops >&2' answers node7 > "$TEST_TMPDIR/got"
    "$PY" - "$TEST_TMPDIR/got" <<'PYEOF'
import json, sys
x = json.loads(open(sys.argv[1]).read())
assert x["out"] == "g" * 70000 + "\nLinux\n", repr(x["out"][-60:])
assert x["err"] == "w" * 70000 + "\noops\n", repr(x["err"][-60:])
assert x["cut"] == 0, x["cut"]
PYEOF
}

t_the_commands_own_output_is_never_cut() {
    install_fake_ssh
    fake_host node7; fake_host node8
    fake_login_rc node7 "$NOISY"
    write_runner
    # the noisy host answers exactly what the quiet one does, whatever the
    # command prints: nothing, no final newline, bytes that are not UTF-8,
    # blank lines, a byte order mark, a line slowly, in pieces
    # shellcheck disable=SC2016  # commands for the far side
    for cmd in 'true' 'printf "no newline"' \
               'printf "\377\376abc\n"; printf "\377x" >&2' \
               'echo; echo; echo' 'printf "\357\273\277bom\n"' \
               'for c in L i n u x; do printf $c; sleep 0.05; done; echo' \
               'echo out; echo err >&2; exit 7'; do
        CASE_CMD="$cmd" answers node7 node8 > "$TEST_TMPDIR/got"
        noisy="$(sed -n 1p "$TEST_TMPDIR/got" | answer_only)"
        quiet="$(sed -n 2p "$TEST_TMPDIR/got" | answer_only)"
        assert_eq "$noisy" "$quiet"
        assert_contains "$(sed -n 1p "$TEST_TMPDIR/got")" '"cut": 118}'
        assert_contains "$(sed -n 2p "$TEST_TMPDIR/got")" '"cut": 0}'
    done
    # text just like the line, printed by the command, is the command's:
    # this run's own (it knows the run's id from $AGREE_DIR) and another's
    echo x > "$TEST_TMPDIR/x"
    # shellcheck disable=SC2016
    CASE_FLAGS="--remote-dir rd" CASE_PUSH="$TEST_TMPDIR/x" CASE_CMD='m="${AGREE_DIR##*/}.pgid"; echo "$m 1 1"; echo "$m 2 2" >&2; echo "agree.000000000000.pgid 3 3"' \
        answers node7 > "$TEST_TMPDIR/got"
    assert_eq "$(cat "$TEST_TMPDIR/got")" '{"outcome": "ok", "rc": 0, "out": "<MARK> 1 1\nagree.000000000000.pgid 3 3\n", "err": "<MARK> 2 2\n", "cut": 118}'
    # a startup file that prints slowly, in pieces, with no newline at the
    # end of what it says
    fake_login_rc node7 'printf Wel; sleep 0.3; printf come; printf warn >&2; sleep 0.3; printf ing >&2'
    CASE_CMD='echo Linux' answers node7 > "$TEST_TMPDIR/got"
    assert_eq "$(cat "$TEST_TMPDIR/got")" '{"outcome": "ok", "rc": 0, "out": "Linux\n", "err": "", "cut": 14}'
}

# -- the rough edges the book found ---------------------------------

answer_hosts() {
    # answer_hosts TEXT HOST... -- each HOST answers `cat answer` with TEXT
    local text="$1"; shift
    for h in "$@"; do
        fake_host "$h"; echo "$text" > "$FAKE_ROOT/$h/answer"
    done
}

t_a_host_out_of_reach_is_unreachable_even_with_a_push() {
    # `agree script` pushes first, and the push's first step is an ssh
    # like any other -- so a host that could not be reached at all was
    # reported as a failed copy ("Could not copy files to node09"), a
    # problem on a host that answered, rather than one that never did.
    seed
    printf '#!/bin/sh\necho hi\n' > "$TEST_TMPDIR/s.sh"
    set +e
    out="$(ag_verb script "$TEST_TMPDIR/s.sh" -S node01,node09 --quiet \
           --remote-dir rd -- )"
    rc=$?
    set -e
    assert_status $rc 3
    assert_contains "$out" "unreachable"
    assert_contains "$out" "node09 never answered"
    assert_not_contains "$out" "push-failed"
    assert_not_contains "$out" "Could not copy"
}

t_the_advice_names_every_group_and_every_host() {
    # WHAT TO DO NEXT went into two differing groups and named the first
    # three hosts of each, in the very line meant to be pasted: a fix
    # pasted from it missed the rest of the group, and a third group was
    # not in the advice at all.
    install_fake_ssh
    answer_hosts same a1 a2 a3 a4 a5 a6
    answer_hosts other b1 b2 b3 b4
    answer_hosts third c1
    answer_hosts fourth d1
    answer_hosts fifth cache01
    set +e
    out="$(ag -S 'a[1-6],b[1-4],c1,d1,cache01' --quiet -- cat answer)"
    set -e
    hints="${out#*WHAT TO DO NEXT}"
    assert_contains "$hints" "b1, b2, b3 and 1 more differ from the other 6"
    assert_contains "$hints" "-S b1,b2,b3,b4 -- <the fix>"
    assert_contains "$hints" "c1 differs"
    assert_contains "$hints" "that is the one to fix"
    assert_contains "$hints" "cache01 (GROUP 5)"
}

t_stderr_separate_is_not_the_same_as_ignore() {
    # Three modes, two behaviours: separate and ignore both compared
    # stdout and both threw stderr away, so a host that answered and
    # warned on the way looked like one that only answered.
    install_fake_ssh
    fake_host a; fake_host b
    printf 'echo same; echo "disk 97%% full" >&2\n' > "$FAKE_ROOT/a/run.sh"
    printf 'echo same\n' > "$FAKE_ROOT/b/run.sh"
    out="$(ag -S a,b --quiet -- sh run.sh)"
    assert_contains "$out" "1 group"
    assert_contains "$out" "stderr (1 of 2 hosts): disk 97% full"
    out="$(ag -S a,b --quiet --stderr ignore -- sh run.sh)"
    assert_contains "$out" "1 group"
    assert_not_contains "$out" "disk 97%"
    # merge still compares the two together
    set +e
    out="$(ag -S a,b --quiet --stderr merge -- sh run.sh)"
    set -e
    assert_contains "$out" "2 groups"
}

t_scrub_alone_is_not_called_masking_numbers() {
    # A unanimous run with only --scrub said "you masked numbers to get
    # there", which it had not.
    seed
    out="$(ag -S 'node[01-03]' --quiet --scrub 'openssl' -- cat answer)"
    assert_contains "$out" "scrubbed text with --scrub"
    assert_contains "$out" "what --scrub replaced"
    assert_not_contains "$out" "masked numbers"
    # --loose masks numbers and says that, as before
    out="$(ag -S 'node[01-03]' --quiet --loose -- cat answer)"
    assert_contains "$out" "you masked numbers"
}

t_one_of_anything_is_singular() {
    # "1 hosts", "1 jobs", "(+1 more lines)".
    install_fake_ssh
    fake_host a
    out="$(ag -S a --quiet --jobs 1 --max-diff-lines 1 -- printf 'x\\ny\\n')"
    assert_contains "$out" "1 host, 1 group, 1 agrees"
    assert_contains "$out" "1 job"
    assert_contains "$out" "(1 more line, --full)"
    assert_not_contains "$out" "1 hosts"
    assert_not_contains "$out" "1 jobs"
}

t_doctor_compares_its_own_lines_byte_for_byte() {
    # doctor set --strict after the presets had been applied, so it did
    # nothing and the heading said strip-ansi, trim.
    install_fake_ssh
    fake_host a
    out="$(ag_verb doctor -S a --quiet)"
    assert_contains "$out" "[normalized: none (byte-exact)]"
}

t_doctor_does_not_split_a_fleet_by_the_clock() {
    # doctor's uptime line held the time, the uptime and the load, which
    # differ on every host: every doctor came back one group per host.
    # Here each host's uptime says which host it is, so any line of it in
    # the comparison splits them.
    install_fake_ssh
    for h in a b c; do fake_host "$h"; done
    mkdir -p "$TEST_TMPDIR/pathbin"
    # shellcheck disable=SC2016  # expanded by the fake uptime, not here
    printf '#!/bin/sh\necho " 10:00:01 up %s"\n' '$(basename "$PWD")' \
        > "$TEST_TMPDIR/pathbin/uptime"
    chmod +x "$TEST_TMPDIR/pathbin/uptime"
    rc=0
    out="$(PATH="$TEST_TMPDIR/pathbin:$PATH" ag_verb doctor -S a,b,c --quiet)" \
        || rc=$?
    assert_contains "$out" "3 hosts, 1 group, 3 agree"
    assert_contains "$out" "python3="
    assert_status $rc 0
}

t_every_variable_it_reads_is_in_help() {
    out="$("$PY" "$AG" --help)"
    for v in AGREE_SERVERS AGREE_JOBS AGREE_TIMEOUT AGREE_MAX_OUTPUT \
             AGREE_USER SSH_USER AGREE_SSH AGREE_SCP AGREE_KEEP_PREAMBLE \
             AGREE_REMOTE_DIR AGREE_LIMIT; do
        assert_contains "$out" "$v"
    done
}

t_a_dash_is_stdout_and_stdout_carries_only_that() {
    # `--csv -` wrote a file called `-`, against the convention every
    # other tool here keeps; and stdout carries only the document then,
    # while to a file the report still prints.
    seed
    cd "$TEST_TMPDIR"
    out="$(ag -S node01,node02 --quiet --csv - -- cat answer)"
    assert_eq "$(printf '%s\n' "$out" | head -1)" \
        "host,group_id,outcome,exit_code,duration_s,digest,stdout_bytes,stderr_bytes,is_baseline"
    assert_not_contains "$out" "GROUP"
    out="$(ag -S node01,node02 --quiet --json - -- cat answer)"
    printf '%s' "$out" | "$PY" -c 'import json,sys; json.load(sys.stdin)'
    # shellcheck disable=SC2016  # for the far side
    printf 'echo "host,v"; echo "$(basename "$PWD"),1"\n' \
        > "$FAKE_ROOT/node01/c.sh"
    cp "$FAKE_ROOT/node01/c.sh" "$FAKE_ROOT/node02/c.sh"
    # each host's row names it, so they differ: exit 1, which is not
    # what is under test
    out="$(ag -S node01,node02 --quiet --merge-csv - -- sh c.sh 2>/dev/null)" \
        || true
    assert_eq "$out" "$(printf 'ssh_host,host,v\nnode01,node01,1\nnode02,node02,1')"
    assert_no_file "$TEST_TMPDIR/-"
    # to a file, the report is printed as usual
    out="$(ag -S node01,node02 --quiet --csv r.csv -- cat answer)"
    assert_contains "$out" "GROUP 1"
    assert_file_exists "$TEST_TMPDIR/r.csv"
    # and watch's baseline and findings: `-b -` out, then back in
    "$PY" "$AG" watch record --ssh "$FAKE_BIN/ssh" --quiet -b - \
        -S node01,node02 --no-defaults --probe 'k = cat answer' > base.json
    assert_contains "$(cat base.json)" "agree-watch-baseline/1"
    out="$("$PY" "$AG" watch check --ssh "$FAKE_BIN/ssh" --quiet -b - \
           --json - < base.json)"
    assert_contains "$out" '"not_checked"'
    assert_not_contains "$out" "no drift"
    assert_no_file "$TEST_TMPDIR/-"
}

t_trim_is_accepted_as_its_help_says() {
    install_fake_ssh
    fake_host a
    out="$(ag -S a --quiet --trim -- echo x)"
    assert_contains "$out" "trim"
    # the later flag wins, as with every on/off pair
    out="$(ag -S a --quiet --trim --no-trim -- echo x)"
    assert_not_contains "$out" "trim"
}

t_a_command_that_exits_124_itself_answered() {
    # 124 is what timeout(1) exits with, and agree's own timeout says the
    # same number -- so a command that exited 124 by itself, in a second,
    # was reported as "timeout" and "never answered".
    install_fake_ssh
    fake_host a
    set +e
    out="$(ag -S a --quiet -- 'echo partial; exit 124')"
    rc=$?
    set -e
    assert_status $rc 3
    assert_contains "$out" "exit:124"
    assert_not_contains "$out" "never answered"
    assert_not_contains "$out" "timeout"
}

t_a_flag_replaces_agree_servers() {
    # AGREE_SERVERS was the default of an `append`, so --servers and -S
    # added to it: the profile's fleet and the one typed both ran.  And
    # `watch check` took the profile's list over the baseline's own.
    install_fake_ssh
    mkdir -p "$TEST_TMPDIR/w" && cd "$TEST_TMPDIR/w"
    printf 'node02\nnode01\n' > "$TEST_TMPDIR/fleet.txt"
    printf 'node07\n' > "$TEST_TMPDIR/other.txt"
    export AGREE_SERVERS="$TEST_TMPDIR/fleet.txt"
    assert_eq "$("$PY" "$AG" hosts)" "$(printf 'node02\nnode01')"
    assert_eq "$("$PY" "$AG" hosts -S node03)" "node03"
    assert_eq "$("$PY" "$AG" hosts --servers "$TEST_TMPDIR/other.txt")" \
        "node07"
    answer_hosts x a b node07
    unset AGREE_SERVERS
    "$PY" "$AG" watch record --ssh "$FAKE_BIN/ssh" --quiet -b base.json \
        -S a,b --no-defaults --probe 'k = cat answer' > /dev/null
    : > "$FAKE_SSH_LOG"
    out="$(AGREE_SERVERS="$TEST_TMPDIR/other.txt" "$PY" "$AG" watch check \
           --ssh "$FAKE_BIN/ssh" --quiet -b base.json)"
    assert_contains "$out" "2 hosts, 1 probe"
    assert_not_contains "$(cat "$FAKE_SSH_LOG")" "node07"
}

t_a_tie_names_no_side_to_fix() {
    # Four against four is not a majority and a minority.  The group that
    # answered first became the baseline, and the advice told you to fix
    # the other half -- which may be the half that is right.
    install_fake_ssh
    answer_hosts openssl-3.0.13 a1 a2 a3 a4
    answer_hosts openssl-3.0.2 b1 b2 b3 b4
    set +e
    out="$(ag -S 'a[1-4],b[1-4]' --quiet --csv "$TEST_TMPDIR/t.csv" \
           -- cat answer)"
    rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "No majority"
    assert_contains "$out" "tied, no majority"
    assert_not_contains "$out" "<- baseline"
    assert_not_contains "$out" "ones to fix"
    # the other half is still diffed, against the first, named as such
    assert_contains "$out" "--- group 1"
    assert_not_contains "$(tail -n +2 "$TEST_TMPDIR/t.csv" | cut -d, -f9)" "1"
}

t_a_variable_that_is_not_a_number_is_refused_by_name() {
    # Read while the parser is built, so a word where a number belongs
    # was a traceback before anything else could happen -- --help too.
    for v in AGREE_JOBS AGREE_TIMEOUT AGREE_MAX_OUTPUT AGREE_LIMIT; do
        rc=0; out="$(env "$v=lots" "$PY" "$AG" --help 2>&1)" || rc=$?
        assert_status $rc 2
        assert_contains "$out" "$v"
        assert_contains "$out" "'lots'"
        assert_not_contains "$out" "Traceback"
    done
    rc=0; out="$(AGREE_TIMEOUT=soon "$PY" "$AG" hosts -S a 2>&1)" || rc=$?
    assert_status $rc 2
    assert_contains "$out" "AGREE_TIMEOUT is not a number: 'soon'"
}

echo "agree"

t_a_reader_that_has_gone_is_not_a_traceback() {
    # `agree help | head` ended in a BrokenPipeError traceback and
    # status 1.  A reader that stops reading is ordinary: nothing on
    # stderr and status 0, whether the answer outgrew the buffer, and the
    # write failed, or sat in it until the exit, where the flush did.
    out="$(to_a_closed_pipe "$PY" "$AG" help)"
    assert_eq "$out" "status=0"
    out="$(to_a_closed_pipe "$PY" "$AG" --version)"
    assert_eq "$out" "status=0"
    out="$(to_a_closed_pipe "$PY" "$AG" hosts -S 'node[01-40]')"
    assert_eq "$out" "status=0"
}

run_test "top-level flags survive defaulting"  t_top_level_flags_survive_verb_defaulting
run_test "ranges expand"                       t_ranges_expand
run_test "a range on both sides pairs up"      t_a_range_on_both_sides_pairs_up_in_order
run_test "unequal sides of a range are refused" t_a_range_on_both_sides_of_different_lengths_is_refused
run_test "--help has pairing and exit status"  t_help_says_how_a_range_pairs_and_how_it_exits
run_test "host file: comments, order, dedup"   t_host_file_comments_and_order
run_test "one name at two addresses is refused" t_one_name_at_two_addresses_is_refused
run_test "brackets that do not pair are refused" t_brackets_that_do_not_pair_are_refused
run_test "empty brackets are refused"       t_empty_brackets_are_refused
run_test "names at one address are said once" t_names_that_are_one_address_are_said_once_on_stderr
run_test "the old --hosts is gone"             t_the_old_hosts_spelling_is_gone
run_test "the old -H is gone too"              t_the_old_inline_spelling_is_gone
run_test "majority baseline, minority diffed"  t_majority_is_baseline_and_minority_is_diffed
run_test "unreachable is a group"              t_unreachable_is_a_group_not_an_error
run_test "unanimous exits 0"                   t_unanimous_exits_zero
run_test "same output, different rc, splits"   t_same_output_different_exit_codes_split
run_test "output in host-list order"           t_order_is_host_list_order_not_completion
run_test "--mask-hosts makes hostnames agree"  t_mask_hosts_makes_hostname_output_agree
run_test "--mask-hosts masks names not text"   t_mask_hosts_masks_names_not_substrings
run_test "--mask-hosts handles addresses"      t_mask_hosts_handles_addresses_and_fqdns
run_test "ipv6 is parsed, not mangled"         t_ipv6_is_parsed_not_mangled
run_test "ipv6 reaches ssh and scp correctly"  t_ipv6_reaches_ssh_bare_and_scp_bracketed
run_test "--mask-times covers epoch seconds"   t_mask_times_covers_the_machine_readable_one
run_test "normalizations are disclosed"        t_normalizations_are_disclosed
run_test "--sort-lines ignores order"          t_sort_lines_ignores_order
run_test "danger guard refuses without --yes"  t_danger_guard_refuses_without_yes
run_test "--dry-run contacts nobody"           t_dry_run_contacts_nobody
run_test "--first limits the blast radius"     t_first_limits_the_blast_radius
run_test "sudo is always -n"                   t_sudo_is_always_non_interactive
run_test "script pushes, runs, cleans up"      t_script_pushes_runs_and_cleans_up
run_test "script resolves a bundled tool name" t_script_resolves_a_bundled_tool_name
run_test "unknown tool name lists the bundle"  t_script_unknown_name_lists_the_bundled_tools
run_test "--merge-csv stacks with ssh_host"    t_merge_csv_stacks_and_prefixes_ssh_host
run_test "a flooding host is killed, not grouped" t_a_flooding_host_is_killed_not_grouped
run_test "mixed versions merge by column name" t_mixed_tool_versions_merge_by_column_name
run_test "junk output is not a column"        t_a_host_printing_junk_does_not_become_a_column
run_test "bad arguments are refused up front"  t_a_bad_argument_is_refused_before_the_fan_out
run_test "a port outside the range is refused" t_a_port_outside_the_range_is_refused
run_test "a pull that brings nothing is named" t_a_pull_that_brings_nothing_back_is_reported
run_test "a pull that works is not a finding" t_a_pull_that_works_is_not_a_finding
run_test "an unmakeable pull dir is survived" t_an_unmakeable_pull_dir_does_not_end_the_run
run_test "a zero guard is not a guard"        t_a_guard_that_reads_zero_as_unset_is_not_a_guard
run_test "the canary still limits"            t_the_canary_still_limits_when_it_is_given_a_number
run_test "other impossible numbers refused"   t_other_numbers_that_cannot_mean_anything_are_refused
run_test "agreeing on nothing is not agreeing" t_hosts_that_agree_on_nothing_are_not_unanimous
run_test "a really silent fleet still agrees" t_a_fleet_that_really_is_silent_still_agrees
run_test "slices that only empty are refused" t_slices_that_can_only_empty_the_comparison_are_refused
run_test "a login greeting does not split"     t_a_login_shell_greeting_does_not_split_the_fleet
run_test "a shell warning is not the error"   t_a_login_shell_warning_is_not_the_commands_error
run_test "--keep-preamble keeps it raw"       t_keep_preamble_keeps_the_raw_stream
run_test "no line, no cut"                    t_without_the_line_nothing_is_cut
run_test "the command's output is never cut"  t_the_commands_own_output_is_never_cut
run_test "unreachable, even behind a push"     t_a_host_out_of_reach_is_unreachable_even_with_a_push
run_test "the advice names every group"       t_the_advice_names_every_group_and_every_host
run_test "--stderr separate is not ignore"    t_stderr_separate_is_not_the_same_as_ignore
run_test "--scrub is not masking numbers"     t_scrub_alone_is_not_called_masking_numbers
run_test "one of anything is singular"        t_one_of_anything_is_singular
run_test "doctor compares byte for byte"      t_doctor_compares_its_own_lines_byte_for_byte
run_test "doctor does not split on the clock" t_doctor_does_not_split_a_fleet_by_the_clock
run_test "every variable is in --help"        t_every_variable_it_reads_is_in_help
run_test "- is stdout, and only that"         t_a_dash_is_stdout_and_stdout_carries_only_that
run_test "--trim is accepted"                 t_trim_is_accepted_as_its_help_says
run_test "exit 124 is not a timeout"          t_a_command_that_exits_124_itself_answered
run_test "a flag replaces AGREE_SERVERS"      t_a_flag_replaces_agree_servers
run_test "a tie names no side to fix"         t_a_tie_names_no_side_to_fix
run_test "a non-numeric variable is refused"  t_a_variable_that_is_not_a_number_is_refused_by_name
run_test "a reader that has gone is no traceback" t_a_reader_that_has_gone_is_not_a_traceback
finish
