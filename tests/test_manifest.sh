#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher

# manifest: reading a .dc layout and answering "which servers are those".

set -u
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.bash"
MF="$BINNACLE_DIR/manifest.py"
# The caller's own layout and role must not change a result.
unset MANIFEST_LAYOUT MANIFEST_ROLE

mf() { "$PY" "$MF" "$@"; }

# A layout in the documented .dc format, written here rather than copied
# from the layout_visualizer repository: that repository carries no
# licence file, and this one is REUSE-compliant, so vendoring one of its
# examples would put an unlicensed file into a GPL tree.
#
# Two rooms x two rows x three racks x (1 switch + 4 servers), with flat
# hostnames, so 48 servers and 12 switches.  The row goes into the name
# because the rack numbers restart in every row here; leave it out and
# two machines in different rows answer to the same hostname, which is
# a layout bug rather than a tool one.
write_layout() {
    cat > "$TEST_TMPDIR/dc.dc" <<'EOF'
# A small floor, in the documented format.
dc SITE name="Site" +prod region=us-east

  room wr[01..02] +hall
    row A..B +compute
      rack r[01..03] u=42
        node tor at=42 role=tor +switch name={room}{row}{rack}tor
        node u[01..04] role=server name={room}{row}{rack}{id} +x86 model=r7625

net data label="Data" color=#4fa3ff
link data role=server role=tor scope=rack
EOF
}

# A floor whose racks are not all spelled the same way: r01..r02 in the
# hall and g01 in the GPU room.  `rack[1]` is both of them, which is the
# forgiving id match reaching further than it looks -- the layout the
# ambiguity report exists for.
write_mixed_layout() {
    cat > "$TEST_TMPDIR/mixed.dc" <<'EOF'
dc SITE
  room wr01
    row A
      rack r[01..02]
        node u[01..04] role=server name={room}{rack}{id}
  room gpu1 +gpu
    row A
      rack g01
        node u[01..02] role=server name={room}{rack}{id}
EOF
}

t_a_container_selector_means_everything_under_it() {
    # `rack[1-3]` is the servers in those racks, not the three rack
    # elements -- filtering those by role=server would leave nothing.
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(mf dc.dc 'rack[1-3]' --count 2>/dev/null)" "48"
    assert_eq "$(mf dc.dc 'rack[1]' --count 2>/dev/null)" "16"
    assert_eq "$(mf dc.dc 'room[1]' --count 2>/dev/null)" "24"
    assert_eq "$(mf dc.dc 'row[A]' --count 2>/dev/null)" "24"
}

t_selectors_and_together() {
    write_layout
    cd "$TEST_TMPDIR"
    # One room, one row, one rack: four servers.
    assert_eq "$(mf dc.dc 'room[1]' 'row[A]' 'rack[1]' --count 2>/dev/null)" "4"
}

t_commas_inside_one_selector_are_or() {
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(mf dc.dc 'rack[1,3]' --count 2>/dev/null)" "32"
    assert_eq "$(mf dc.dc 'row[A,B]' --count 2>/dev/null)" "48"
}

t_a_plural_kind_is_the_same_question() {
    write_layout
    cd "$TEST_TMPDIR"
    a="$(mf dc.dc 'rack[1-2]' --count 2>/dev/null)"
    b="$(mf dc.dc 'racks[1-2]' --count 2>/dev/null)"
    assert_eq "$a" "$b"
    assert_eq "$a" "32"
}

t_both_range_spellings_work() {
    # rack[1-3] is how the rest of this package writes a range; rack[1..3]
    # is how the layout file does. A reader should not have to know which
    # side of the fence they are standing on.
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(mf dc.dc 'rack[1-3]' --count 2>/dev/null)" \
              "$(mf dc.dc 'rack[1..3]' --count 2>/dev/null)"
}

t_an_id_is_matched_forgivingly() {
    # The racks are called r01..r03. `rack[1]` is the rack you mean.
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(mf dc.dc 'rack[1]' --count 2>/dev/null)" "16"
    assert_eq "$(mf dc.dc 'rack[01]' --count 2>/dev/null)" "16"
    assert_eq "$(mf dc.dc 'rack[r01]' --count 2>/dev/null)" "16"
}

t_names_come_from_the_name_attribute() {
    # name={room}{row}{rack}{id} is what makes a flat hostname, and that
    # is what a fleet tool needs to be handed.  name= is not inherited,
    # so `name="Site"` on the dc line stays the site's name and does not
    # become forty-eight machines all called Site.
    write_layout
    cd "$TEST_TMPDIR"
    # Rack r01 exists in both rows of the room, so this is eight
    # machines, not four -- the rack numbers restart per row here.
    out="$(mf dc.dc 'room[1]' 'rack[1]' --sort 2>/dev/null)"
    assert_eq "$(printf '%s\n' "$out" | head -1)" "wr01Ar01u01"
    assert_eq "$(mf dc.dc 'rack[1-3]' 2>/dev/null | grep -c Site)" "0"
    assert_eq "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "8"
}

t_servers_by_name_directly() {
    write_layout
    cd "$TEST_TMPDIR"
    out="$(mf dc.dc 'wr01Ar01u01,wr01Br02u03,wr02Ar03u04' --sort 2>/dev/null)"
    assert_eq "$(printf '%s\n' "$out" | tr '\n' ' ')" \
              "wr01Ar01u01 wr01Br02u03 wr02Ar03u04 "
}

t_switches_are_not_servers() {
    # Every rack has a tor. The default question is about servers.
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(mf dc.dc --count 2>/dev/null)" "48"
    assert_eq "$(mf dc.dc --role tor --count 2>/dev/null)" "12"
    assert_contains "$(mf dc.dc --role tor 2>/dev/null)" "wr01Ar01tor"
}

t_tags_are_inherited_from_ancestors() {
    # +prod is on the dc line only; every machine carries it.
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(mf dc.dc +prod --count 2>/dev/null)" "48"
    assert_eq "$(mf dc.dc +compute --count 2>/dev/null)" "48"
    assert_eq "$(mf dc.dc +x86 --count 2>/dev/null)" "48"
}

t_attributes_are_matched_and_globbed() {
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(mf dc.dc 'model=r7625' --count 2>/dev/null)" "48"
    assert_eq "$(mf dc.dc 'model=r76*' --count 2>/dev/null)" "48"
    assert_eq "$(mf dc.dc 'model=nope*' --count 2>/dev/null)" "0"
}

t_brackets_that_do_not_pair_or_hold_nothing_are_refused() {
    # A range is only read between a [ and its ]: the half-written
    # rack[1-2 was looked up as a name and found nothing, and in a comma
    # list the other term answered without it, exit 0.  Refused by name,
    # exit 2, as the host-list tools refuse it.
    write_layout
    cd "$TEST_TMPDIR"
    for term in 'rack[1-2' 'rack]1-2[' 'wr01Ar01u0[1-2]]' 'rack[[1-2]]'; do
        for sel in "$term" "wr01Ar01u01,$term" "!$term"; do
            set +e
            out="$(mf dc.dc "$sel" 2>&1)"; rc=$?
            set -e
            assert_status $rc 2
            assert_contains "$out" "bad brackets in host token '$term'"
        done
    done
    set +e
    out="$(mf dc.dc 'wr01Ar01u01,rack[]' 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "empty brackets in host token 'rack[]'"
    # Brackets that pair are untouched: a kind's ids, a range of names,
    # a glob's class.
    assert_eq "$(mf dc.dc 'rack[1-2]' --count 2>/dev/null)" "32"
    assert_eq "$(mf dc.dc 'wr01Ar01u[01-02]' --count 2>/dev/null)" "2"
    assert_eq "$(mf dc.dc '*Ar01u0[12]' --count 2>/dev/null)" "4"
    # An attribute's value can hold anything, so its glob is not judged.
    set +e
    out="$(mf dc.dc 'model=r[7' --count 2>/dev/null)"; rc=$?
    set -e
    assert_status $rc 1
    assert_eq "$out" "0"
}

t_a_selector_can_be_negated() {
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(mf dc.dc '!room[1]' --count 2>/dev/null)" "24"
    assert_eq "$(mf dc.dc 'rack[1-3]' '!rack[3]' --count 2>/dev/null)" "32"
}

t_paths_are_printed_on_request() {
    write_layout
    cd "$TEST_TMPDIR"
    out="$(mf dc.dc 'room[1]' 'rack[1]' --path --sort 2>/dev/null | head -1)"
    assert_eq "$out" "SITE/wr01/A/r01/u01"
}

t_a_path_or_its_suffix_selects() {
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(mf dc.dc 'SITE/wr01/A/r01/u01' --count 2>/dev/null)" "1"
    # A suffix may name more than one: both rooms have A/r01/u01.
    assert_eq "$(mf dc.dc 'A/r01/u01' --count 2>/dev/null)" "2"
}

t_csv_carries_where_each_one_is() {
    write_layout
    cd "$TEST_TMPDIR"
    out="$(mf dc.dc 'room[1]' 'rack[1]' --csv --sort 2>/dev/null)"
    assert_eq "$(printf '%s\n' "$out" | head -1)" \
        "name,path,kind,role,room,row,rack,slot"
    assert_contains "$out" "wr01Ar01u01,SITE/wr01/A/r01/u01,node,server,wr01,A,r01,u01"
}

t_net_and_link_lines_are_not_elements() {
    # They describe cabling. A tool answering "which machines" reads past
    # them rather than inventing two elements called data.
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(mf dc.dc data --role any --count 2>/dev/null)" "0"
}

t_a_layout_with_no_roles_still_answers() {
    # Filtering by role= would answer nothing however the question was
    # asked, so the leaf nodes are taken as the machines and it says so.
    cd "$TEST_TMPDIR"
    printf 'dc D1\n  room R1\n    rack rk[1..2]\n      node n[1..3]\n' > plain.dc
    out="$(mf plain.dc 'rack[1]' 2>&1)"
    assert_contains "$out" "n1"
    assert_contains "$out" "sets no role="
    assert_eq "$(mf plain.dc 'rack[1]' --count 2>/dev/null)" "3"
}

t_nothing_matched_is_exit_one() {
    write_layout
    cd "$TEST_TMPDIR"
    set +e
    out="$(mf dc.dc 'rack[99]' 2>&1)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "nothing matched"
}

t_matching_only_containers_says_so() {
    # `--role server` over a selector that only picks switches is a real
    # question with an empty answer; the way out is named -- the role they
    # do have, and --role any.
    write_layout
    cd "$TEST_TMPDIR"
    set +e
    out="$(mf dc.dc 'role=tor' --role server 2>&1)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "--role any"
    assert_contains "$out" "--role tor"
    assert_contains "$out" "12 elements matched"
}

t_a_missing_layout_is_refused() {
    cd "$TEST_TMPDIR"
    set +e
    out="$(mf nosuch.dc 'rack[1]' 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "no such layout file"
}

t_the_layout_may_come_from_the_environment() {
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(MANIFEST_LAYOUT=dc.dc mf 'rack[1]' --count 2>/dev/null)" "16"
}

t_attributes_inherit_but_layout_keys_do_not() {
    # region= is on the dc line, so every machine is in a thing that has
    # it.  u=42 is the rack's own height: it is not copied onto the
    # machines, but a selector names elements and the answer is the
    # machines at or under them, so `u=42` is still the machines in the
    # 42U racks.  That is one rule, not an exception for attributes.
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(mf dc.dc 'region=us-east' --count 2>/dev/null)" "48"
    assert_eq "$(mf dc.dc 'u=42' --count 2>/dev/null)" "48"
    # ...and the racks are the only things carrying it: drop the ancestor
    # that has u= and nothing is left.
    assert_eq "$(mf dc.dc 'u=42' '!rack[1-3]' --count 2>/dev/null)" "0"
}

t_it_contacts_nothing() {
    # This reads a file and prints. If it shelled out anywhere, the shim
    # would have logged it.
    write_layout
    cd "$TEST_TMPDIR"
    install_fake_ssh
    PATH="$FAKE_BIN:$PATH" mf dc.dc 'rack[1-3]' >/dev/null 2>&1
    assert_eq "$(wc -c < "$FAKE_SSH_LOG" | tr -d ' ')" "0"
}

t_the_layout_file_is_never_modified() {
    write_layout
    cd "$TEST_TMPDIR"
    before="$(cksum < dc.dc)"
    mf dc.dc 'rack[1-3]' >/dev/null 2>&1
    mf dc.dc --role any --csv >/dev/null 2>&1
    assert_eq "$(cksum < dc.dc)" "$before"
}

t_output_feeds_the_other_tools() {
    # The whole point of one per line: muster takes it, agree takes it.
    write_layout
    cd "$TEST_TMPDIR"
    mf dc.dc 'rack[1]' > hosts.txt 2>/dev/null
    assert_eq "$(wc -l < hosts.txt | tr -d ' ')" "16"
    "$PY" "$BINNACLE_DIR/muster.py" add hosts.txt --pool p.csv >/dev/null 2>&1
    assert_eq "$("$PY" "$BINNACLE_DIR/muster.py" list --pool p.csv --state any \
                 | tail -n +2 | wc -l | tr -d ' ')" "16"
}

t_a_closed_pipe_is_not_an_error() {
    write_layout
    cd "$TEST_TMPDIR"
    out="$(mf dc.dc 'rack[1-3]' 2>/dev/null | head -2)"
    assert_eq "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "2"
    assert_not_contains "$out" "BrokenPipeError"
}

t_a_kind_the_layout_lacks_is_named() {
    # "nothing matched" would leave someone checking their rack numbers.
    # The layout is the authority on what kinds exist, so it says which.
    write_layout
    cd "$TEST_TMPDIR"
    set +e
    err="$(mf dc.dc 'cage[1]' 2>&1 >/dev/null)"
    set -e
    assert_contains "$err" "no cage"
    assert_contains "$err" "rack"
    # ...but only as a report, since one branch of an OR may legitimately
    # name a kind this particular floor does not have.
    assert_eq "$(mf dc.dc 'rack[1],cage[2]' --count 2>/dev/null)" "16"
}

t_a_range_larger_than_a_building_is_refused() {
    # A filter, not a list of things to create: expanding a mistyped zero
    # would eat the memory before it could say anything.
    write_layout
    cd "$TEST_TMPDIR"
    set +e
    out="$(mf dc.dc 'rack[1-90000000]' 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "zero too many"
}

t_a_directory_is_not_a_layout() {
    write_layout
    cd "$TEST_TMPDIR"
    mkdir -p adir
    set +e
    out="$(mf adir 'rack[1]' 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "is a directory"
}

t_a_big_range_gives_the_same_answer() {
    # The wanted ids are indexed rather than scanned; the answer must not
    # depend on how wide the range around them was written.
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(mf dc.dc 'rack[1-3]' --count 2>/dev/null)" \
              "$(mf dc.dc 'rack[1-500]' --count 2>/dev/null)"
    assert_eq "$(mf dc.dc 'rack[1-3]' --sort 2>/dev/null | cksum)" \
              "$(mf dc.dc 'rack[1-500]' --sort 2>/dev/null | cksum)"
    # A glob among the wants still works, and still only matches its own.
    assert_eq "$(mf dc.dc 'rack[r0*]' --count 2>/dev/null)" "48"
    set +e
    assert_eq "$(mf dc.dc 'rack[u0*]' --count 2>/dev/null)" "0"
    set -e
}

t_sample_prints_a_layout_to_start_from() {
    # The point of it: you have no layout yet, so it must not need one.
    cd "$TEST_TMPDIR"
    out="$(mf --sample)"
    assert_status $? 0
    assert_contains "$out" "dc IAD1"
    assert_contains "$out" "room wr[01..02]"
}

t_the_sample_is_a_layout_this_tool_reads() {
    # A sample that does not parse is worse than none: it teaches the
    # format wrong and the first thing anyone does is feed it back in.
    cd "$TEST_TMPDIR"
    mf --sample > floor.dc 2>/dev/null
    assert_eq "$(mf floor.dc '*' --count 2>/dev/null)" "328"
    assert_eq "$(mf floor.dc --role tor --count 2>/dev/null)" "18"
    # Every construct the file's own comments claim, exercised:
    assert_eq "$(mf floor.dc 'rack[1-4]' --count 2>/dev/null)" "168"
    assert_eq "$(mf floor.dc 'room[gpu1]' --count 2>/dev/null)" "8"
    assert_eq "$(mf floor.dc '+gpu' --count 2>/dev/null)" "8"
    assert_eq "$(mf floor.dc 'model=hgx*' --count 2>/dev/null)" "8"
    # x2 steps by two, so the gpu chassis land on odd Us only.
    assert_eq "$(mf floor.dc 'rack[g01]' --sort 2>/dev/null | tr '\n' ' ')" \
              "gpu1g01u01 gpu1g01u03 gpu1g01u05 gpu1g01u07 "
    # ...and the counts its footer states are the counts it produces.
    assert_contains "$(cat floor.dc)" "328 servers and 18 switches"
}

t_the_sample_is_the_only_thing_printed() {
    # It is a file being written, so a summary on stderr is fine but a
    # stray line on stdout would corrupt it.
    cd "$TEST_TMPDIR"
    mf --sample > floor.dc 2>err.txt
    assert_eq "$(head -1 floor.dc)" "# A small site, in the .dc format manifest reads."
    assert_eq "$(wc -l < err.txt | tr -d ' ')" "0"
    # A layout argument alongside it is ignored rather than read: the
    # flag answers "I have no layout".
    mf --sample nosuch.dc >/dev/null 2>&1
    assert_status $? 0
}

t_version_matches_the_house_format() {
    out="$(mf --version)"
    assert_contains "$out" "Copyright (C) 2026 Martin J. Gallagher"
    assert_contains "$out" "License: GPL-3.0-or-later"
}

t_a_bare_number_that_crosses_spellings_is_reported() {
    # `rack[1]` is r01 and also g01, because a bare number ignores the
    # letters.  Answering with the GPU room and saying nothing is how a
    # fan-out reaches a rack nobody meant to touch.
    write_mixed_layout
    cd "$TEST_TMPDIR"
    err="$(mf mixed.dc 'rack[1]' 2>&1 >/dev/null)"
    assert_contains "$err" "more than one spelling"
    assert_contains "$err" "g01"
    assert_contains "$err" "r01"
    # A report, not a refusal: the answer is still both.
    assert_eq "$(mf mixed.dc 'rack[1]' --count 2>/dev/null)" "6"
}

t_naming_the_spelling_is_quiet_and_narrower() {
    # The way out the report names: say the letters, or give a path.
    write_mixed_layout
    cd "$TEST_TMPDIR"
    err="$(mf mixed.dc 'rack[r01]' 2>&1 >/dev/null)"
    assert_not_contains "$err" "more than one spelling"
    assert_eq "$(mf mixed.dc 'rack[r01]' --count 2>/dev/null)" "4"
    assert_eq "$(mf mixed.dc wr01/A/r01 --count 2>/dev/null)" "4"
}

t_an_unambiguous_number_is_not_reported() {
    # Every rack here is r01..r03, so `rack[1]` is exactly what it looks
    # like -- the forgiveness working, and nothing to say about it.
    write_layout
    cd "$TEST_TMPDIR"
    err="$(mf dc.dc 'rack[1]' 2>&1 >/dev/null)"
    assert_not_contains "$err" "more than one spelling"
}

t_explain_shows_what_each_selector_named() {
    # The count that surprises you, explained without a --csv and an awk.
    write_mixed_layout
    cd "$TEST_TMPDIR"
    err="$(mf mixed.dc 'rack[1]' --explain --count 2>&1 >/dev/null)"
    assert_contains "$err" "explain"
    assert_contains "$err" "rack[1]"
    # The elements it named, by path, and the servers left at the end.
    assert_contains "$err" "SITE/wr01/A/r01"
    assert_contains "$err" "SITE/gpu1/A/g01"
    assert_contains "$err" "6 servers"
}

t_explain_is_stderr_only() {
    # The data still pipes: an explanation on stdout would end up in
    # somebody's host list.
    write_mixed_layout
    cd "$TEST_TMPDIR"
    out="$(mf mixed.dc 'rack[r01]' --explain 2>/dev/null)"
    assert_eq "$out" "$(printf 'wr01r01u01\nwr01r01u02\nwr01r01u03\nwr01r01u04')"
    # ...and it is asked for outright, so --quiet does not silence it.
    err="$(mf mixed.dc 'rack[r01]' --explain --quiet 2>&1 >/dev/null)"
    assert_contains "$err" "explain"
}

t_explain_names_a_selector_that_matched_nothing() {
    # Which of three selectors emptied the answer is the whole question
    # when a fan-out comes back with no hosts.
    write_mixed_layout
    cd "$TEST_TMPDIR"
    set +e
    err="$(mf mixed.dc 'rack[r01]' '+gpu' --explain 2>&1 >/dev/null)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$err" "nothing carries that"
    assert_contains "$err" "0 servers"
}

t_a_word_that_is_no_kind_is_a_range_of_names() {
    # `web[05-08]` is how every other tool here writes four hosts.  With
    # no kind called web in the layout, reading it as kind[ids] could only
    # ever answer nothing; it is a range of names instead.
    write_layout
    cd "$TEST_TMPDIR"
    out="$(mf dc.dc 'wr01Ar01u[02-04]' 2>/dev/null)"
    assert_eq "$(printf '%s\n' "$out" | tr '\n' ' ')" \
        "wr01Ar01u02 wr01Ar01u03 wr01Ar01u04 "
    # A kind the layout has is still kind[ids], forgiveness and all.
    assert_eq "$(mf dc.dc 'rack[1]' --count 2>/dev/null)" "16"
    # Names that are not there say both halves: no such kind, and
    # nothing by those names either.
    set +e
    err="$(mf dc.dc 'web[05-08]' 2>&1 >/dev/null)"; rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$err" "no web in dc.dc"
    assert_contains "$err" "named web[05-08]"
}

t_a_range_may_carry_letters() {
    # rack[r01-r02] is a range of r-numbered racks, as rack[r01,r02] is a
    # list of them; the letters were refused before they were read.
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(mf dc.dc 'rack[r01-r02]' --count 2>/dev/null)" "32"
    assert_eq "$(mf dc.dc 'rack[r01..r02]' --count 2>/dev/null)" "32"
    assert_eq "$(mf dc.dc 'rack[r01,r02]' --count 2>/dev/null)" "32"
    # Different letters at the two ends are not one range.
    set +e
    out="$(mf dc.dc 'rack[a01-b02]' 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "cannot expand range"
}

t_a_layout_given_first_wins_over_the_environment() {
    # MANIFEST_LAYOUT is a default.  A .dc file named first is the layout
    # meant, not a selector that names nothing in some other building.
    write_layout
    write_mixed_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(MANIFEST_LAYOUT=mixed.dc mf dc.dc 'rack[1]' --count 2>/dev/null)" \
              "16"
    assert_eq "$(MANIFEST_LAYOUT=mixed.dc mf 'rack[1]' --count 2>/dev/null)" "6"
    # Two layouts given outright is a question about which one.
    set +e
    out="$(mf --layout mixed.dc dc.dc 'rack[1]' 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "two layouts"
}

t_count_says_why_it_is_zero() {
    # A 0 is the answer a script stops on; the reason belongs beside it,
    # on stderr, the same as without --count.
    write_layout
    cd "$TEST_TMPDIR"
    set +e
    out="$(mf dc.dc 'cage[1]' --count 2>/dev/null)"; rc=$?
    err="$(mf dc.dc 'cage[1]' --count 2>&1 >/dev/null)"
    set -e
    assert_status $rc 1
    assert_eq "$out" "0"
    assert_contains "$err" "no cage in dc.dc"
    set +e
    err="$(mf dc.dc 'rack[99]' --count 2>&1 >/dev/null)"
    set -e
    assert_contains "$err" "nothing matched"
}

t_a_role_selector_says_which_role_counts() {
    # `role=tor` is the question --role tor asks; filtering what it
    # picked by the default role as well would leave nothing.
    write_layout
    cd "$TEST_TMPDIR"
    assert_eq "$(mf dc.dc 'role=tor' --count 2>/dev/null)" "12"
    assert_eq "$(mf dc.dc 'role=tor' --sort 2>/dev/null)" \
              "$(mf dc.dc --role tor --sort 2>/dev/null)"
    assert_eq "$(mf dc.dc 'room[1]' 'role=t*' --count 2>/dev/null)" "6"
    # It answers in place of MANIFEST_ROLE, which is only a default...
    assert_eq "$(MANIFEST_ROLE=server mf dc.dc 'role=tor' --count 2>/dev/null)" "12"
    # ...and a negated one only excludes: the default still counts.
    assert_eq "$(mf dc.dc '!role=tor' --count 2>/dev/null)" "48"
}

echo "manifest"

t_a_short_answer_to_a_reader_that_has_gone_is_quiet() {
    # A write that fails was already caught.  An answer short enough to
    # sit in the buffer was not: Python found the closed pipe itself, on
    # its way out, said "Exception ignored ... BrokenPipeError" and
    # exited 120.
    write_layout
    out="$(to_a_closed_pipe "$PY" "$MF" --version)"
    assert_eq "$out" "status=0"
    out="$(to_a_closed_pipe "$PY" "$MF" "$TEST_TMPDIR/dc.dc" 'rack[1-3]' \
             --quiet)"
    assert_eq "$out" "status=0"
}

run_test "a container means everything under" t_a_container_selector_means_everything_under_it
run_test "selectors AND together"             t_selectors_and_together
run_test "commas in one selector are OR"      t_commas_inside_one_selector_are_or
run_test "a plural kind is the same"          t_a_plural_kind_is_the_same_question
run_test "both range spellings work"          t_both_range_spellings_work
run_test "an id is matched forgivingly"       t_an_id_is_matched_forgivingly
run_test "names come from name="              t_names_come_from_the_name_attribute
run_test "servers by name directly"           t_servers_by_name_directly
run_test "switches are not servers"           t_switches_are_not_servers
run_test "tags inherit from ancestors"        t_tags_are_inherited_from_ancestors
run_test "attributes match and glob"          t_attributes_are_matched_and_globbed
run_test "bad brackets are refused"           t_brackets_that_do_not_pair_or_hold_nothing_are_refused
run_test "a selector can be negated"          t_a_selector_can_be_negated
run_test "paths on request"                   t_paths_are_printed_on_request
run_test "a path or its suffix selects"       t_a_path_or_its_suffix_selects
run_test "csv carries where each one is"      t_csv_carries_where_each_one_is
run_test "net and link are not elements"      t_net_and_link_lines_are_not_elements
run_test "a layout with no roles answers"     t_a_layout_with_no_roles_still_answers
run_test "nothing matched is exit 1"          t_nothing_matched_is_exit_one
run_test "only containers matched says so"    t_matching_only_containers_says_so
run_test "a missing layout is refused"        t_a_missing_layout_is_refused
run_test "the layout may come from env"       t_the_layout_may_come_from_the_environment
run_test "attrs inherit, layout keys do not"  t_attributes_inherit_but_layout_keys_do_not
run_test "it contacts nothing"                t_it_contacts_nothing
run_test "the layout is never modified"       t_the_layout_file_is_never_modified
run_test "output feeds the other tools"       t_output_feeds_the_other_tools
run_test "a closed pipe is not an error"      t_a_closed_pipe_is_not_an_error
run_test "an absent kind is named"            t_a_kind_the_layout_lacks_is_named
run_test "a range past any building"          t_a_range_larger_than_a_building_is_refused
run_test "a directory is not a layout"        t_a_directory_is_not_a_layout
run_test "a wide range answers the same"      t_a_big_range_gives_the_same_answer
run_test "--sample prints a layout"           t_sample_prints_a_layout_to_start_from
run_test "the sample parses as a layout"      t_the_sample_is_a_layout_this_tool_reads
run_test "the sample is all that is printed"  t_the_sample_is_the_only_thing_printed
run_test "a crossed spelling is reported"      t_a_bare_number_that_crosses_spellings_is_reported
run_test "naming the spelling is quiet"       t_naming_the_spelling_is_quiet_and_narrower
run_test "an unambiguous number is quiet"     t_an_unambiguous_number_is_not_reported
run_test "--explain shows what was named"     t_explain_shows_what_each_selector_named
run_test "--explain stays on stderr"          t_explain_is_stderr_only
run_test "--explain names the empty step"     t_explain_names_a_selector_that_matched_nothing
run_test "--version matches the house format" t_version_matches_the_house_format
run_test "no such kind is a range of names"   t_a_word_that_is_no_kind_is_a_range_of_names
run_test "a range may carry letters"          t_a_range_may_carry_letters
run_test "a layout given first wins"          t_a_layout_given_first_wins_over_the_environment
run_test "--count says why it is zero"        t_count_says_why_it_is_zero
run_test "role= says which role counts"       t_a_role_selector_says_which_role_counts
run_test "a short answer to no reader is quiet"  t_a_short_answer_to_a_reader_that_has_gone_is_quiet
finish
