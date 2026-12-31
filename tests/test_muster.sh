#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher

# muster: the pool, leases, expiry, conflicts and concurrency.

set -u
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.bash"
MU="$BINNACLE_DIR/muster.py"

mu() { "$PY" "$MU" "$@"; }

# The `done` verb is quoted throughout. It is a shell keyword, so the
# linter reads a bare one as a malformed loop (SC1010) and the CI lint
# does not tolerate warnings. Nothing is wrong with the command itself --
# bash only treats `done` specially where a loop is open -- so do not
# unquote these while tidying. (A comment here must not begin with the
# linter's own name either: that is read as a directive.)
items() { grep -v '^#' "$1"; }

t_no_path_argument_may_be_the_pool() {
    # Every verb takes a filename next to --pool, so naming the pool by
    # mistake is one keystroke away -- and each way of doing it went
    # wrong differently and quietly:
    #
    #   take -o POOL       overwrote the pool with the ticket, reporting
    #                      success, losing every item and completion
    #   take -o POOL.lock  left the lock holding ticket text, so it was
    #                      never released and the pool was jammed
    #   add POOL           read the pool's own schema back in as work:
    #                      item, state, holder became items
    #   done POOL          completed the whole pool at once, because
    #                      every row begins with its item name
    #
    # Fixing only -o would have left the other three.
    cd "$TEST_TMPDIR"
    mu add 'srv[01-20]' --pool p.csv >/dev/null 2>&1
    for bad in "add p.csv" "done p.csv" "release p.csv" "reset p.csv" \
               "take 1 -o p.csv" "take 1 -o p.csv.lock"; do
        set +e
        # shellcheck disable=SC2086
        out="$(mu $bad --pool p.csv 2>&1)"; rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "the pool"
    done
    # Untouched: still 20 items, still a pool, and no lock invented.
    assert_eq "$(mu list --pool p.csv --state any | tail -n +2 | wc -l | tr -d ' ')" "20"
    assert_eq "$(head -1 p.csv | cut -d, -f1)" "item"
    assert_no_file "p.csv.lock"
}

t_a_normal_ticket_path_still_works() {
    # The guard must not cost the ordinary case.
    cd "$TEST_TMPDIR"
    mu add 'srv[01-04]' --pool p.csv >/dev/null 2>&1
    mu take 2 -o fine.txt --pool p.csv >/dev/null 2>&1
    mu "done" fine.txt --pool p.csv >/dev/null 2>&1
    assert_status $? 0
    assert_eq "$(mu list --pool p.csv --state "done" | tail -n +2 | wc -l | tr -d ' ')" "2"
}

t_items_may_be_delimited_by_space_comma_or_newline() {
    cd "$TEST_TMPDIR"
    mu add 'a01 a02' >/dev/null 2>&1
    mu add 'b01,b02' >/dev/null 2>&1
    printf 'c01 c02,c03\nc04\tc05\n' | mu add - >/dev/null 2>&1
    body="$(mu list --state any | tail -n +2 | cut -d, -f1 | tr '\n' ' ')"
    for n in a01 a02 b01 b02 c01 c02 c03 c04 c05; do
        assert_contains "$body" "$n"
    done
    assert_eq "$(mu list --state any | tail -n +2 | wc -l | tr -d ' ')" "9"
}

t_a_comma_inside_a_range_still_belongs_to_the_range() {
    # node[1,3,5] is one range, not three items. The comma split has to
    # be bracket-aware, which is why agree's splitter is copied here.
    cd "$TEST_TMPDIR"
    mu add 'node[1,3,5]' >/dev/null 2>&1
    body="$(mu list --state any | tail -n +2 | cut -d, -f1 | tr '\n' ' ')"
    assert_contains "$body" "node1"
    assert_contains "$body" "node3"
    assert_contains "$body" "node5"
    assert_eq "$(mu list --state any | tail -n +2 | wc -l | tr -d ' ')" "3"
}

t_a_space_inside_a_range_is_refused_not_half_expanded() {
    # Whitespace splits first, so 'web[01-04, 06]' would otherwise leave a
    # literal item called 'web[01-04,' for somebody to find weeks later.
    cd "$TEST_TMPDIR"
    set +e
    out="$(mu add 'web[01-04, 06]' 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "unbalanced"
    assert_no_file "muster.csv"
}

t_brackets_that_do_not_pair_or_hold_nothing_are_not_added() {
    # As many [ as ] is not the same as paired: 'web]1-2[' went into the
    # pool as an item of that name, 'a[1-2]]b[' as two, and 'web[]' as
    # one.  Refused by name, exit 2, as the host-list tools refuse them.
    cd "$TEST_TMPDIR"
    for spec in 'web]1-2[' 'a[1-2]]b[' 'web[[1-2]]'; do
        set +e
        out="$(mu add "web01,$spec" 2>&1)"; rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "bad brackets in host token '$spec'"
    done
    set +e
    out="$(mu add 'web[]' 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "empty brackets in host token 'web[]'"
    printf 'web01\nweb[]\n' > list.txt
    set +e
    out="$(mu add list.txt 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_no_file "muster.csv"
    # Brackets that pair are untouched: a range, and an address in its own.
    mu add 'web[01-02]' '[::1]:22' >/dev/null 2>&1
    assert_eq "$(mu list --state any | tail -n +2 | wc -l | tr -d ' ')" "3"
    # A ticket or --item only names what the pool holds: a name it does
    # not hold is unknown, exit 1, as any other is.
    set +e
    out="$(mu take --item 'web]1[' 2>&1)"; rc=$?
    set -e
    assert_status $rc 1
}

t_item_flags_take_a_delimited_list_too() {
    cd "$TEST_TMPDIR"
    mu add 'srv[01-06]' >/dev/null 2>&1
    mu take --item 'srv01,srv02' -o mine.txt >/dev/null 2>&1
    assert_eq "$(items mine.txt | wc -l | tr -d ' ')" "2"
    mu "done" --item 'srv01 srv02' >/dev/null 2>&1
    assert_eq "$(mu list --state "done" | tail -n +2 | wc -l | tr -d ' ')" "2"
}

t_a_malformed_duration_is_refused_not_a_traceback() {
    # "." and "1.2.3" are runs of digits and dots that are not numbers;
    # both reached float() and raised a bare ValueError at the user.
    cd "$TEST_TMPDIR"
    mu add 'a[1-2]' >/dev/null 2>&1
    for bad in . 1.2.3s; do
        set +e
        out="$(mu take 1 --lease "$bad" 2>&1)"; rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "bad duration"
        assert_not_contains "$out" "Traceback"
        assert_not_contains "$out" "ValueError"
    done
}

t_the_shared_flags_work_before_the_verb_too() {
    # `muster --pool p.csv status` is what people type. It used to fail
    # with argparse blaming the verb for an invalid choice.
    cd "$TEST_TMPDIR"
    mu add 'a[1-3]' --pool mine.csv >/dev/null 2>&1
    out="$(mu --pool mine.csv status)"
    assert_contains "$out" "3 item(s)"
    # And one given after the verb still wins over one given before.
    mu add 'b[1-5]' --pool other.csv >/dev/null 2>&1
    out="$(mu --pool mine.csv status --pool other.csv)"
    assert_contains "$out" "5 item(s)"
}

t_a_ticket_that_cannot_be_written_puts_the_items_back() {
    # The pool is written before the ticket, so a failed ticket left the
    # items leased to somebody with no record of which ones -- stuck for
    # the whole lease. A typo'd -o is enough to hit it.
    cd "$TEST_TMPDIR"
    mu add 'a[1-3]' >/dev/null 2>&1
    set +e
    out="$(mu take 2 -o /nonexistent-dir/t.txt 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "put back"
    assert_eq "$(mu list --state held | tail -n +2 | wc -l | tr -d ' ')" "0"
    assert_eq "$(mu list --state available | tail -n +2 | wc -l | tr -d ' ')" "3"
}

t_a_hash_inside_a_name_is_part_of_the_name() {
    # Splitting on a bare "#" turned file#1 and file#2 into two copies of
    # "file": one item where there were two, and the other never worked
    # on. A comment opens the line or follows whitespace.
    cd "$TEST_TMPDIR"
    printf 'file#1\nfile#2\nreal   # a comment\n# whole line\n' > in.txt
    mu add in.txt >/dev/null 2>&1
    body="$(mu list --state any)"
    assert_contains "$body" "file#1"
    assert_contains "$body" "file#2"
    assert_contains "$body" "real"
    assert_not_contains "$body" "a comment"
    assert_not_contains "$body" "whole line"
    assert_eq "$(mu list --state any | tail -n +2 | wc -l | tr -d ' ')" "3"
}

t_a_directory_is_not_a_list_of_items() {
    cd "$TEST_TMPDIR"
    mkdir -p somedir
    set +e
    out="$(mu add somedir 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "is a directory"
    assert_no_file "muster.csv"
}

t_a_held_row_with_no_deadline_is_not_a_lease() {
    # Nothing could ever free it, so the item was held forever -- and the
    # report counted down from the epoch: "next expires in -20692d23h".
    cd "$TEST_TMPDIR"
    printf 'item,state,holder,lease_id,taken_ts,expires_ts,done_ts,attempts,note\n' > p.csv
    printf 'x1,held,someone,abc,,,,1,\n' >> p.csv
    out="$(mu status --pool p.csv)"
    assert_not_contains "$out" "-20692d"
    assert_contains "$out" "RECLAIMED"
    assert_eq "$(mu list --pool p.csv --state available | tail -n +2 | wc -l | tr -d ' ')" "1"
}

t_two_rows_for_one_item_are_refused() {
    # add() cannot make these and writes are locked, so a duplicate means
    # a hand edit or a merge. The rows disagree about state, every count
    # is wrong, and only one would ever be updated again.
    cd "$TEST_TMPDIR"
    printf 'item,state,holder,lease_id,taken_ts,expires_ts,done_ts,attempts,note\n' > p.csv
    printf 'y1,available,,,,,,0,\ny1,done,me,,,,111,1,\n' >> p.csv
    set +e
    out="$(mu status --pool p.csv 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "twice"
    assert_contains "$out" "y1"
}

t_a_pool_error_does_not_strand_the_lock() {
    # The caller's finally is not in force until _open has returned, so a
    # pool that would not parse left its lock behind -- and every later
    # run then waited out --stale-lock. On a shared pool that is the
    # whole fleet stopped by one bad row.
    #
    # Triggered with a file that is not a pool at all, rather than with
    # the duplicate rows above: that refusal is itself a fix from this
    # same round, so using it here would have made this case pass
    # against the very code it is meant to catch.
    cd "$TEST_TMPDIR"
    printf 'web01\nweb02\n' > notapool.txt
    mu status --pool notapool.txt >/dev/null 2>&1 || true
    assert_no_file "notapool.txt.lock"
}

t_add_expands_ranges_and_ignores_duplicates() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-05]' >/dev/null 2>&1
    assert_eq "$(mu list --state available | tail -n +2 | wc -l | tr -d ' ')" "5"
    # Adding the same range again must not double the pool.
    mu add 'web[01-05]' >/dev/null 2>&1
    assert_eq "$(mu list --state any | tail -n +2 | wc -l | tr -d ' ')" "5"
}

t_add_reads_a_file_and_stdin() {
    cd "$TEST_TMPDIR"
    printf 'alpha\nbravo   # a comment\n\ncharlie\n' > in.txt
    mu add in.txt >/dev/null 2>&1
    printf 'delta\n' | mu add - >/dev/null 2>&1
    body="$(mu list --state any)"
    for n in alpha bravo charlie delta; do assert_contains "$body" "$n"; done
    # The comment is stripped, not kept as part of the name.
    assert_not_contains "$body" "a comment"
}

t_a_mistyped_path_is_not_silently_an_item() {
    # `muster add ./hosts.tzt` must not add an item called "./hosts.tzt"
    # and report success -- that is found weeks later, if ever.
    cd "$TEST_TMPDIR"
    set +e
    out="$(mu add ./nope.txt 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "no such file"
}

t_the_pool_is_a_csv_with_the_documented_header() {
    cd "$TEST_TMPDIR"
    mu add 'a[1-3]' >/dev/null 2>&1
    assert_eq "$(head -1 muster.csv)" \
        "item,state,holder,lease_id,taken_ts,expires_ts,done_ts,attempts,note"
}

t_take_writes_a_ticket_and_holds_the_items() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-10]' >/dev/null 2>&1
    mu take 4 -o mine.txt >/dev/null 2>&1
    assert_eq "$(items mine.txt | wc -l | tr -d ' ')" "4"
    assert_eq "$(mu list --state held | tail -n +2 | wc -l | tr -d ' ')" "4"
    assert_eq "$(mu list --state available | tail -n +2 | wc -l | tr -d ' ')" "6"
    # The ticket is item-per-line for whatever does the work, with the
    # lease recorded in comments above it.
    assert_contains "$(cat mine.txt)" "# lease "
    assert_eq "$(items mine.txt | head -1)" "web01"
}

t_take_a_named_item() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-10]' >/dev/null 2>&1
    mu take --item web07 -o mine.txt >/dev/null 2>&1
    assert_eq "$(items mine.txt)" "web07"
}

t_taking_a_held_item_is_refused_not_stolen() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-05]' >/dev/null 2>&1
    mu take --item web02 --as first -o a.txt >/dev/null 2>&1
    set +e
    out="$(mu take --item web02 --as second -o b.txt 2>&1)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "held by first"
    assert_eq "$(items b.txt | wc -l | tr -d ' ')" "0"
}

t_done_completes_and_reports_the_percentage() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-10]' >/dev/null 2>&1
    mu take 4 -o mine.txt >/dev/null 2>&1
    mu "done" mine.txt >/dev/null 2>&1
    assert_status $? 0
    out="$(mu status)"
    assert_contains "$out" "4 of 10 done (40%)"
}

t_a_percentage_never_rounds_into_a_lie() {
    # 399 of 400 is not 100%: that reads as finished when one is left.
    cd "$TEST_TMPDIR"
    mu add 'n[001-400]' >/dev/null 2>&1
    mu take 399 -o mine.txt >/dev/null 2>&1
    mu "done" mine.txt >/dev/null 2>&1
    out="$(mu status)"
    assert_contains "$out" "399 of 400 done (>99%)"
    assert_not_contains "$out" "(100%)"
}

t_one_of_many_is_not_zero_percent() {
    cd "$TEST_TMPDIR"
    mu add 'n[001-400]' >/dev/null 2>&1
    mu take --item n001 -o mine.txt >/dev/null 2>&1
    mu "done" mine.txt >/dev/null 2>&1
    assert_contains "$(mu status)" "1 of 400 done (<1%)"
}

t_all_done_really_is_100_percent() {
    cd "$TEST_TMPDIR"
    mu add 'web[1-4]' >/dev/null 2>&1
    mu take 4 -o mine.txt >/dev/null 2>&1
    mu "done" mine.txt >/dev/null 2>&1
    out="$(mu status)"
    assert_contains "$out" "4 of 4 done (100%)"
    assert_contains "$out" "Every item is done"
}

t_status_csv_is_one_row_of_numbers() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-12]' >/dev/null 2>&1
    mu take 5 -o mine.txt >/dev/null 2>&1
    mu "done" mine.txt >/dev/null 2>&1
    out="$(mu status --csv)"
    assert_eq "$(printf '%s\n' "$out" | head -1)" \
        "pool,total,done,held,available,done_pct,stuck"
    row="$(printf '%s\n' "$out" | tail -1)"
    assert_contains "$row" "muster.csv,12,5,0,7,41.67,0"
}

t_a_lease_is_never_shorter_than_it_was_asked_for() {
    # The deadline used to be int(now + lease), which threw the fraction
    # away and made every lease up to a second short -- a 1s lease
    # measured 0.93s, so a take could come back already expired. Short is
    # the dangerous direction: the item goes to somebody else while the
    # first worker is still on it.
    #
    # Measured against the wall clock, not against taken_ts: that is
    # truncated too, so expires-taken hides the error exactly. The clock
    # is read before the take, so the deadline must be at least that
    # plus the lease however long the take itself took.
    cd "$TEST_TMPDIR"
    mu add 'w[1-2]' >/dev/null 2>&1
    before="$("$PY" -c 'import time; print(repr(time.time()))')"
    mu take 1 --lease 60s -o t.txt >/dev/null 2>&1
    got="$("$PY" - "$before" <<'EOF'
import csv, sys
before = float(sys.argv[1])
for r in csv.DictReader(open("muster.csv")):
    if r["state"] == "held":
        short = (before + 60.0) - int(r["expires_ts"])
        print("ok" if short <= 0 else "bad: %.3fs short of the 60s asked"
              % short)
        break
else:
    print("bad: nothing held")
EOF
)"
    assert_eq "$got" "ok"
}

t_a_lease_that_runs_out_puts_the_item_back() {
    # Nothing runs to make this happen: an expired lease is simply not a
    # lease, worked out from the deadline as the pool is opened.
    #
    # The lease and the sleep have a whole second of margin between them:
    # rounding the deadline up means a "1s" lease really runs 1-2s, and
    # every check here is a separate process launch, which under the 3.6
    # container is not free.
    cd "$TEST_TMPDIR"
    mu add 'web[01-04]' >/dev/null 2>&1
    mu take 2 --lease 1s --as gone -o gone.txt >/dev/null 2>&1
    assert_eq "$(mu list --state held | tail -n +2 | wc -l | tr -d ' ')" "2"
    sleep 3
    assert_eq "$(mu list --state available | tail -n +2 | wc -l | tr -d ' ')" "4"
}

t_a_reclaimed_item_can_be_taken_by_someone_else() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-02]' >/dev/null 2>&1
    mu take 2 --lease 1s --as alice -o alice.txt >/dev/null 2>&1
    sleep 3
    out="$(mu take 2 --as bob -o bob.txt 2>&1 >/dev/null)"
    assert_contains "$out" "expired lease"
    assert_eq "$(items bob.txt | wc -l | tr -d ' ')" "2"
}

t_finishing_after_the_lease_lapsed_is_a_conflict() {
    # The chosen policy: the work did happen, so it counts -- but two
    # people on one host is what the lease existed to prevent, so it is
    # reported loudly rather than absorbed.
    cd "$TEST_TMPDIR"
    mu add 'web[01-02]' >/dev/null 2>&1
    mu take 2 --lease 1s --as alice -o alice.txt >/dev/null 2>&1
    sleep 3
    mu take 2 --as bob -o bob.txt >/dev/null 2>&1

    set +e
    out="$(mu "done" alice.txt --as alice 2>&1)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "CONFLICT"
    assert_contains "$out" "held by bob"
    assert_contains "$out" "their work is duplicate"
    assert_contains "$out" "longer --lease"
    # Accepted, not refused: the pool must not send it out a third time.
    assert_eq "$(mu list --state "done" | tail -n +2 | wc -l | tr -d ' ')" "2"
}

t_finishing_late_with_nobody_else_holding_is_quieter() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-02]' >/dev/null 2>&1
    mu take 2 --lease 1s --as alice -o alice.txt >/dev/null 2>&1
    sleep 3
    set +e
    out="$(mu "done" alice.txt --as alice 2>&1)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "LATE"
    assert_contains "$out" "nothing was done twice"
    assert_not_contains "$out" "CONFLICT"
}

t_done_twice_is_a_finding_not_a_silent_no_op() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-03]' >/dev/null 2>&1
    mu take 3 -o mine.txt >/dev/null 2>&1
    mu "done" mine.txt >/dev/null 2>&1
    set +e
    out="$(mu "done" mine.txt 2>&1)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "ALREADY"
}

t_release_gives_items_back_without_completing_them() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-05]' >/dev/null 2>&1
    mu take 3 -o mine.txt >/dev/null 2>&1
    mu release mine.txt >/dev/null 2>&1
    assert_eq "$(mu list --state available | tail -n +2 | wc -l | tr -d ' ')" "5"
    assert_eq "$(mu list --state "done" | tail -n +2 | wc -l | tr -d ' ')" "0"
}

t_release_does_not_take_an_item_from_its_holder() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-02]' >/dev/null 2>&1
    mu take 2 --lease 1s --as alice -o alice.txt >/dev/null 2>&1
    sleep 3
    mu take 2 --as bob -o bob.txt >/dev/null 2>&1
    set +e
    out="$(mu release alice.txt --as alice 2>&1)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "CONFLICT"
    assert_contains "$out" "left alone"
    assert_eq "$(mu list --state held | tail -n +2 | wc -l | tr -d ' ')" "2"
}

t_reset_undoes_a_completion() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-03]' >/dev/null 2>&1
    mu take 3 -o mine.txt >/dev/null 2>&1
    mu "done" mine.txt >/dev/null 2>&1
    mu reset --item web02 >/dev/null 2>&1
    assert_eq "$(mu list --state "done" | tail -n +2 | wc -l | tr -d ' ')" "2"
    assert_eq "$(mu list --state available | tail -n +2 | wc -l | tr -d ' ')" "1"
}

t_an_unknown_item_is_named_not_ignored() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-02]' >/dev/null 2>&1
    printf 'web01\nnot-in-the-pool\n' > hand.txt
    set +e
    out="$(mu "done" hand.txt 2>&1)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "UNKNOWN"
    assert_contains "$out" "not-in-the-pool"
}

t_a_hand_written_list_works_as_a_ticket() {
    # The ticket is item-per-line on purpose: a list somebody typed is
    # still a valid input, it only loses the conflict detection.
    cd "$TEST_TMPDIR"
    mu add 'web[01-04]' >/dev/null 2>&1
    mu take 4 -o real.txt >/dev/null 2>&1
    printf 'web01\nweb03\n' > hand.txt
    mu "done" hand.txt >/dev/null 2>&1
    assert_status $? 0
    assert_eq "$(mu list --state "done" | tail -n +2 | wc -l | tr -d ' ')" "2"
}

t_repeatedly_taken_and_never_finished_is_stuck() {
    # Not a scheduling problem: an item three workers picked up and none
    # closed is a host that cannot be worked on, and it would absorb the
    # pool forever unless somebody is told.
    cd "$TEST_TMPDIR"
    mu add 'web[01-02]' >/dev/null 2>&1
    for i in 1 2 3; do
        mu take --item web01 --lease 1s --as "w$i" -o /dev/null >/dev/null 2>&1
        sleep 2.5
    done
    set +e
    out="$(mu status)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "STUCK"
    assert_contains "$out" "web01"
    assert_contains "$out" "3 attempts"
}

t_concurrent_takes_never_hand_out_the_same_item() {
    # The whole point of the lock. A pool shared over NFS is the stated
    # use, so this must hold with no coordination but the file itself.
    cd "$TEST_TMPDIR"
    mu add 'n[001-060]' >/dev/null 2>&1
    for i in $(seq 1 6); do
        ( mu take 10 --as "w$i" -o "t$i.txt" >/dev/null 2>&1 ) &
    done
    wait
    cat t*.txt | grep -v '^#' | sort > all.txt
    assert_eq "$(wc -l < all.txt | tr -d ' ')" "60"
    assert_eq "$(sort -u all.txt | wc -l | tr -d ' ')" "60"
    assert_eq "$(mu list --state held | tail -n +2 | wc -l | tr -d ' ')" "60"
}

t_the_lock_is_not_left_behind() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-02]' >/dev/null 2>&1
    mu take 1 -o mine.txt >/dev/null 2>&1
    assert_no_file "muster.csv.lock"
}

t_a_stale_lock_is_broken_not_waited_on_forever() {
    # A worker killed mid-write must not stop the fleet.
    cd "$TEST_TMPDIR"
    mu add 'web[01-02]' >/dev/null 2>&1
    printf 'someone-who-died 00000000\n1\n' > muster.csv.lock
    touch -d '1970-01-01' muster.csv.lock 2>/dev/null || touch -t 197001010000 muster.csv.lock
    out="$(mu take 1 --stale-lock 5 -o mine.txt 2>&1 >/dev/null)"
    assert_contains "$out" "breaking a stale lock"
    assert_eq "$(items mine.txt | wc -l | tr -d ' ')" "1"
}

t_a_fresh_lock_is_waited_for_then_refused() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-02]' >/dev/null 2>&1
    printf 'someone-alive 00000000\n%s\n' "$(date +%s)" > muster.csv.lock
    set +e
    out="$(mu take 1 --lock-timeout 1 --stale-lock 3600 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "could not lock"
}

t_an_interrupt_exits_130_and_leaves_the_pool_alone() {
    # Ctrl-C while muster waits for somebody else's lock: 130, one word on
    # stderr, and neither the lock (which is not ours) nor the pool is
    # touched. --help has to list the status it exits with. The signal is
    # sent from Python because a bash background job starts with SIGINT
    # ignored -- as does everything under one, this suite included when it
    # is run in the background, so muster is started with the signal put
    # back to its default.
    #
    # It is sent once muster is waiting, and muster waiting for a lock
    # says nothing and writes nothing.  The one thing it does is sleep
    # between tries, so its interpreter is given a time.sleep that leaves
    # a file the first time it is called (a sitecustomize, on PYTHONPATH):
    # the sign is muster's own first wait, not a guess at when it comes.
    cd "$TEST_TMPDIR"
    mu add 'web[01-02]' >/dev/null 2>&1
    printf 'someone-alive 00000000\n%s\n' "$(date +%s)" > muster.csv.lock
    cp muster.csv before.csv
    cp muster.csv.lock before.lock
    mkdir sign
    cat > sign/sitecustomize.py <<'EOF'
import os, time

_sleep = time.sleep


def _sleep_and_say(seconds):
    with open(os.environ["MUSTER_WAITING"], "w"):
        pass
    _sleep(seconds)


time.sleep = _sleep_and_say
EOF
    out="$("$PY" - "$MU" <<'EOF'
import os, signal, subprocess, sys, time

env = dict(os.environ, PYTHONPATH=os.path.abspath("sign"),
           MUSTER_WAITING=os.path.abspath("waiting"))
p = subprocess.Popen([sys.executable, sys.argv[1], "take", "1",
                      "--lock-timeout", "120", "--stale-lock", "3600"],
                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env,
                     preexec_fn=lambda: signal.signal(signal.SIGINT,
                                                      signal.SIG_DFL))
deadline = time.time() + 60
while not os.path.exists("waiting") and time.time() < deadline:
    time.sleep(0.05)
print("waiting=%d" % os.path.exists("waiting"))
p.send_signal(signal.SIGINT)
try:
    out, err = p.communicate(timeout=30)
    print("rc=%d" % p.returncode)
    print("out=%r" % out)
    print("err=%r" % err)
except subprocess.TimeoutExpired:
    p.kill()
    print("rc=never")
EOF
)"
    assert_contains "$out" "waiting=1"
    assert_contains "$out" "rc=130"
    assert_contains "$out" "out=b''"
    assert_contains "$out" "interrupted"
    assert_not_contains "$out" "Traceback"
    cmp -s muster.csv before.csv || fail "the pool changed"
    cmp -s muster.csv.lock before.lock || fail "the lock changed"
    assert_contains "$(mu --help)" "  130 interrupted"
}

t_an_item_with_a_control_character_is_refused() {
    # A control character in a name would come back from the CSV as
    # something else. Whitespace ones are not the case to test any more
    # -- a tab is a delimiter now, so "bad\tone" is legitimately two
    # items -- so this uses one that no splitter consumes.
    cd "$TEST_TMPDIR"
    printf 'good\nbad\001one\n' > in.txt
    set +e
    out="$(mu add in.txt 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "control character"
    assert_no_file "muster.csv"
}

t_taking_from_an_empty_pile_says_so() {
    # ...and exits 1. It exited 0, so `while muster take -o t; do ...;
    # done` never stopped. The empty ticket is still written, so one
    # left from an earlier take is not mistaken for this one.
    cd "$TEST_TMPDIR"
    mu add 'web[01-02]' >/dev/null 2>&1
    mu take 2 -o all.txt >/dev/null 2>&1
    echo web01 > more.txt
    rc=0
    out="$(mu take 5 -o more.txt 2>&1 >/dev/null)" || rc=$?
    assert_contains "$out" "no available items"
    assert_eq "$(items more.txt | wc -l | tr -d ' ')" "0"
    assert_status "$rc" 1
}

t_no_verb_is_the_question_people_have() {
    cd "$TEST_TMPDIR"
    mu add 'web[01-02]' >/dev/null 2>&1
    assert_contains "$(mu)" "PROGRESS"
}

t_an_empty_pool_says_what_to_do() {
    cd "$TEST_TMPDIR"
    out="$(mu status)"
    assert_contains "$out" "pool is empty"
}

t_a_pool_that_is_not_one_is_refused() {
    cd "$TEST_TMPDIR"
    printf 'web01\nweb02\n' > hosts.txt
    set +e
    out="$(mu status --pool hosts.txt 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "not a muster pool"
}

t_version_matches_the_house_format() {
    out="$(mu --version)"
    assert_contains "$out" "Copyright (C) 2026 Martin J. Gallagher"
    assert_contains "$out" "License: GPL-3.0-or-later"
}

t_help_prints_every_verbs_flags() {
    out="$(mu help)"
    for verb in add take "done" release reset status list; do
        assert_contains "$out" "muster.py $verb"
    done
}

t_release_by_name_does_not_steal_either() {
    # The same guarantee as through a ticket. Without one there is nothing
    # to prove the lease is ours, so the holder on the row decides --
    # `--item` used to skip the check entirely and hand a live lease to
    # the next worker without a word.
    cd "$TEST_TMPDIR"
    mu add 'web[01-02]' >/dev/null 2>&1
    mu take 2 --as alice -o alice.txt >/dev/null 2>&1
    set +e
    out="$(mu release --item web01 --as bob 2>&1)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "CONFLICT"
    assert_contains "$out" "left alone"
    assert_eq "$(mu list --state held | tail -n +2 | wc -l | tr -d ' ')" "2"
    # ...and the holder itself can still put its own items back by name.
    mu release --item web01 --as alice >/dev/null 2>&1
    assert_eq "$(mu list --state held | tail -n +2 | wc -l | tr -d ' ')" "1"
    # reset is the way past it, and still is.
    mu reset --item web02 >/dev/null 2>&1
    assert_eq "$(mu list --state held | tail -n +2 | wc -l | tr -d ' ')" "0"
}

t_a_refused_release_does_not_blame_the_lease_length() {
    # "a longer --lease is nearly always the fix" is the answer for a
    # done that arrived late. An item belonging to somebody else is not a
    # lease that was too short.
    cd "$TEST_TMPDIR"
    mu add web01 >/dev/null 2>&1
    mu take 1 --as alice -o alice.txt >/dev/null 2>&1
    set +e
    out="$(mu release --item web01 --as bob 2>&1)"
    set -e
    assert_not_contains "$out" "longer --lease"
}

t_every_variable_it_reads_is_in_help() {
    # MUSTER_LOCK_TIMEOUT and MUSTER_STALE_LOCK were read but never
    # mentioned, so a lock that timed out at 5s did not say why.
    local out
    out="$(mu --help)"
    assert_contains "$out" "MUSTER_POOL"
    assert_contains "$out" "MUSTER_LEASE"
    assert_contains "$out" "MUSTER_AS"
    assert_contains "$out" "MUSTER_LOCK_TIMEOUT"
    assert_contains "$out" "MUSTER_STALE_LOCK"
}

t_a_variable_that_is_not_a_number_is_refused_by_name() {
    # It was a traceback before anything else ran, --help included.
    cd "$TEST_TMPDIR"
    local out rc
    rc=0
    out="$(MUSTER_LOCK_TIMEOUT=soon mu --help 2>&1)" || rc=$?
    assert_status "$rc" 2
    assert_contains "$out" "MUSTER_LOCK_TIMEOUT is not a number: 'soon'"
    assert_not_contains "$out" "Traceback"
    rc=0
    out="$(MUSTER_STALE_LOCK=2m mu status 2>&1)" || rc=$?
    assert_status "$rc" 2
    assert_contains "$out" "MUSTER_STALE_LOCK is not a number: '2m'"
    # A lease is a duration, not a bare number, and is refused by name
    # too -- "bad duration: forever" did not say where it came from.
    mu add 'web[01-02]' >/dev/null 2>&1
    rc=0
    out="$(MUSTER_LEASE=forever mu take 2>&1)" || rc=$?
    assert_status "$rc" 2
    assert_contains "$out" "MUSTER_LEASE is not a duration: 'forever'"
    # --lease replaces it, so a bad one there is not read at all.
    MUSTER_LEASE=forever mu take --lease 5m -o t.txt >/dev/null 2>&1
    assert_eq "$(items t.txt | wc -l | tr -d ' ')" "1"
}

t_release_by_name_without_as_is_your_own() {
    # The default holder is user@host:pid, and the pid was this
    # process's, which no take ever recorded: every item was refused.
    # Without --as, this user on this host is what "mine" means.
    cd "$TEST_TMPDIR"
    mu add 'web[01-04]' >/dev/null 2>&1
    USER=tester mu take 2 -o mine.txt >/dev/null 2>&1
    rc=0
    out="$(USER=tester mu release --item web01 2>&1)" || rc=$?
    assert_status "$rc" 0
    assert_contains "$out" "released 1 item(s)"
    assert_eq "$(mu list --state held | tail -n +2 | wc -l | tr -d ' ')" "1"
    # Another user's take, or a holder named with --as, is still not.
    USER=other mu take --item web03 -o other.txt >/dev/null 2>&1
    mu take --item web04 --as alice -o alice.txt >/dev/null 2>&1
    rc=0
    out="$(USER=tester mu release --item web03,web04 2>&1)" || rc=$?
    assert_status "$rc" 1
    assert_contains "$out" "held by other@"
    assert_contains "$out" "held by alice"
    assert_eq "$(mu list --state held | tail -n +2 | wc -l | tr -d ' ')" "3"
}

t_take_by_name_is_all_or_nothing() {
    # Naming items asks for that set. The rest used to be taken anyway,
    # so the worker held part of a set it could not act on.
    cd "$TEST_TMPDIR"
    mu add 'web[01-03]' >/dev/null 2>&1
    mu take --item web02 --as first -o a.txt >/dev/null 2>&1
    rc=0
    out="$(mu take --item 'web01,web02,web03' --as second -o b.txt 2>&1)" \
        || rc=$?
    assert_status "$rc" 1
    assert_contains "$out" "not taken: web02 -- held by first"
    assert_contains "$out" "took nothing"
    assert_eq "$(items b.txt | wc -l | tr -d ' ')" "0"
    assert_eq "$(mu list --state held | tail -n +2 | wc -l | tr -d ' ')" "1"
    # An item that is not in the pool stops the take the same way.
    rc=0
    out="$(mu take --item 'web01,web99' --as second -o c.txt 2>&1)" || rc=$?
    assert_status "$rc" 1
    assert_eq "$(mu list --state held | tail -n +2 | wc -l | tr -d ' ')" "1"
}


echo "muster"

t_a_short_answer_to_a_reader_that_has_gone_is_quiet() {
    # A write that fails was already caught.  An answer short enough to
    # sit in the buffer was not: Python found the closed pipe itself, on
    # its way out, said "Exception ignored ... BrokenPipeError" and
    # exited 120.
    out="$(to_a_closed_pipe "$PY" "$MU" --version)"
    assert_eq "$out" "status=0"
    cd "$TEST_TMPDIR"
    mu --pool p.csv add 'web[01-03]' --quiet
    out="$(to_a_closed_pipe "$PY" "$MU" --pool p.csv take 2 --quiet)"
    assert_eq "$out" "status=0"
}

t_a_byte_order_mark_is_not_part_of_a_name() {
    # Notepad puts one at the head of a file.  In `add`'s SOURCE it
    # became the first character of the first item; in a ticket it hid
    # the first line's `#`, so "# muster ticket -- 2 item(s)" was read as
    # six items nobody had heard of.
    cd "$TEST_TMPDIR"
    printf '\xef\xbb\xbfweb01\r\nweb02\r\n' > src.txt
    mu --pool p.csv add src.txt --quiet
    assert_eq "$(sed -n 2p p.csv | cut -d, -f1)" "web01"
    printf '\xef\xbb\xbfweb03\n' | mu --pool p.csv add - --quiet
    assert_eq "$(sed -n 4p p.csv | cut -d, -f1)" "web03"
    mu --pool p.csv take 3 -o t.txt --quiet
    { printf '\xef\xbb\xbf'; cat t.txt; } > bom.txt
    rc=0
    out="$(mu --pool p.csv "done" bom.txt 2>&1)" || rc=$?
    assert_status "$rc" 0
    assert_not_contains "$out" "UNKNOWN"
    assert_contains "$out" "completed 3 item(s)"
}

t_a_name_that_is_not_utf8_is_refused_by_file_and_line() {
    # A ticket was read as strict UTF-8 with nothing to catch it: one
    # stray byte was a UnicodeDecodeError traceback.  Swapping the byte
    # for a placeholder, as a log is read, would be worse here -- the
    # name would be one the pool does not hold -- so a name that is not
    # UTF-8 is refused, before the pool is touched.  In a comment the
    # same byte costs nothing.
    cd "$TEST_TMPDIR"
    mu --pool p.csv add web01 web02 --quiet
    mu --pool p.csv take 2 -o t.txt --quiet
    before="$(cat p.csv)"
    { cat t.txt; printf 'web\xff03\n'; } > bad.txt
    rc=0
    out="$(mu --pool p.csv "done" bad.txt 2>&1)" || rc=$?
    assert_status "$rc" 2
    assert_not_contains "$out" "Traceback"
    assert_contains "$out" "bad.txt, line $(wc -l < bad.txt | tr -d ' ')"
    assert_contains "$out" "not UTF-8"
    assert_eq "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "1"
    assert_eq "$(cat p.csv)" "$before"
    assert_no_file p.csv.lock

    printf 'web\xff04\n' > src.txt
    rc=0; out="$(mu --pool p.csv add src.txt 2>&1)" || rc=$?
    assert_status "$rc" 2
    assert_contains "$out" "src.txt, line 1"
    rc=0; out="$(printf 'web05\nweb\xff06\n' | mu --pool p.csv add - 2>&1)" \
        || rc=$?
    assert_status "$rc" 2
    assert_not_contains "$out" "Traceback"
    assert_contains "$out" "standard input, line 2"
    assert_eq "$(cat p.csv)" "$before"

    { cat t.txt; printf '# checked by Ren\xe9\n'; } > note.txt
    rc=0
    out="$(mu --pool p.csv "done" note.txt 2>&1)" || rc=$?
    assert_status "$rc" 0
    assert_contains "$out" "completed 2 item(s)"
    printf 'web07  # Ren\xe9 asked for it\n' > src2.txt
    mu --pool p.csv add src2.txt --quiet
    assert_contains "$(cat p.csv)" "web07,available"
}

t_a_lock_that_is_not_text_is_not_a_traceback() {
    # The lock is read back before it is removed, to see that it is still
    # ours.  Whatever took its place need not be UTF-8, and reading it as
    # such raised out of the release, past the pool that had been written.
    cd "$TEST_TMPDIR"
    "$PY" - "$BINNACLE_DIR" <<'EOF'
import sys
sys.path.insert(0, sys.argv[1])
import muster
lock = muster.PoolLock("p.csv", 1, 600, quiet=True)
with lock:
    with open("p.csv.lock", "wb") as fh:
        fh.write(b"\xff\xfe somebody else\n")
EOF
    assert_status $? 0
    # Not ours any more, so it is left for whoever it belongs to.
    assert_file_exists p.csv.lock
}

run_test "no path argument may be the pool"  t_no_path_argument_may_be_the_pool
run_test "a normal ticket path still works"  t_a_normal_ticket_path_still_works
run_test "space, comma or newline delimits"  t_items_may_be_delimited_by_space_comma_or_newline
run_test "a comma in a range is the range's" t_a_comma_inside_a_range_still_belongs_to_the_range
run_test "a space in a range is refused"     t_a_space_inside_a_range_is_refused_not_half_expanded
run_test "bad brackets are not added"        t_brackets_that_do_not_pair_or_hold_nothing_are_not_added
run_test "--item takes a delimited list"     t_item_flags_take_a_delimited_list_too
run_test "a malformed duration is refused"    t_a_malformed_duration_is_refused_not_a_traceback
run_test "shared flags work before the verb" t_the_shared_flags_work_before_the_verb_too
run_test "an unwritable ticket puts back"    t_a_ticket_that_cannot_be_written_puts_the_items_back
run_test "a hash in a name is part of it"    t_a_hash_inside_a_name_is_part_of_the_name
run_test "a directory is not a list"         t_a_directory_is_not_a_list_of_items
run_test "a held row with no deadline"       t_a_held_row_with_no_deadline_is_not_a_lease
run_test "two rows for one item are refused" t_two_rows_for_one_item_are_refused
run_test "a pool error strands no lock"      t_a_pool_error_does_not_strand_the_lock
run_test "add expands ranges, skips dupes"    t_add_expands_ranges_and_ignores_duplicates
run_test "add reads a file and stdin"         t_add_reads_a_file_and_stdin
run_test "a mistyped path is not an item"     t_a_mistyped_path_is_not_silently_an_item
run_test "the pool header is documented"      t_the_pool_is_a_csv_with_the_documented_header
run_test "take writes a ticket, holds items"  t_take_writes_a_ticket_and_holds_the_items
run_test "take a named item"                  t_take_a_named_item
run_test "a held item is refused, not stolen" t_taking_a_held_item_is_refused_not_stolen
run_test "done completes and reports percent" t_done_completes_and_reports_the_percentage
run_test "a percentage never rounds to a lie" t_a_percentage_never_rounds_into_a_lie
run_test "one of many is not zero percent"    t_one_of_many_is_not_zero_percent
run_test "all done really is 100 percent"     t_all_done_really_is_100_percent
run_test "status --csv is one row of numbers" t_status_csv_is_one_row_of_numbers
run_test "a lease is never short-changed"     t_a_lease_is_never_shorter_than_it_was_asked_for
run_test "an expired lease puts it back"      t_a_lease_that_runs_out_puts_the_item_back
run_test "someone else can take it after"     t_a_reclaimed_item_can_be_taken_by_someone_else
run_test "finishing after the lease lapsed"   t_finishing_after_the_lease_lapsed_is_a_conflict
run_test "late with nobody else is quieter"   t_finishing_late_with_nobody_else_holding_is_quieter
run_test "done twice is a finding"            t_done_twice_is_a_finding_not_a_silent_no_op
run_test "release gives items back"           t_release_gives_items_back_without_completing_them
run_test "release by name does not steal" t_release_by_name_does_not_steal_either
run_test "a refused release blames nothing" t_a_refused_release_does_not_blame_the_lease_length
run_test "release does not steal"             t_release_does_not_take_an_item_from_its_holder
run_test "reset undoes a completion"          t_reset_undoes_a_completion
run_test "an unknown item is named"           t_an_unknown_item_is_named_not_ignored
run_test "a hand-written list is a ticket"    t_a_hand_written_list_works_as_a_ticket
run_test "taken and never finished is stuck"  t_repeatedly_taken_and_never_finished_is_stuck
run_test "concurrent takes never overlap"     t_concurrent_takes_never_hand_out_the_same_item
run_test "the lock is not left behind"        t_the_lock_is_not_left_behind
run_test "a stale lock is broken"             t_a_stale_lock_is_broken_not_waited_on_forever
run_test "a fresh lock is waited for"         t_a_fresh_lock_is_waited_for_then_refused
run_test "a control character is refused"     t_an_item_with_a_control_character_is_refused
run_test "an empty pile says so, exits 1"    t_taking_from_an_empty_pile_says_so
run_test "no verb is the question people ask" t_no_verb_is_the_question_people_have
run_test "an empty pool says what to do"      t_an_empty_pool_says_what_to_do
run_test "a pool that is not one is refused"  t_a_pool_that_is_not_one_is_refused
run_test "--version matches the house format" t_version_matches_the_house_format
run_test "help prints every verb's flags"     t_help_prints_every_verbs_flags
run_test "every variable is in --help"       t_every_variable_it_reads_is_in_help
run_test "a non-numeric variable is refused" t_a_variable_that_is_not_a_number_is_refused_by_name
run_test "release --item without --as works" t_release_by_name_without_as_is_your_own
run_test "take --item is all or nothing"     t_take_by_name_is_all_or_nothing
run_test "an interrupt exits 130, pool intact" t_an_interrupt_exits_130_and_leaves_the_pool_alone
run_test "a short answer to no reader is quiet"  t_a_short_answer_to_a_reader_that_has_gone_is_quiet
run_test "a BOM is not part of a name"        t_a_byte_order_mark_is_not_part_of_a_name
run_test "a name not UTF-8 is refused"        t_a_name_that_is_not_utf8_is_refused_by_file_and_line
run_test "a lock that is not text is no crash" t_a_lock_that_is_not_text_is_not_a_traceback
finish
