#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher

# netmesh: mesh file, real agents over loopback, and the fleet lifecycle
# through the fake ssh sandbox.

set -u
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.bash"
NM="$BINNACLE_DIR/netmesh.py"

nm() { "$PY" "$NM" "$@"; }

# port_pair: a UDP port N with N and N+1 both free, for a case's two agents.
# Not fixed numbers: two runs of this suite on one machine would then be
# two meshes on the same ports, each hearing the other's probes or failing
# to bind.  And drawn from below the range the kernel hands out to sockets
# that did not ask for a port (32768 up, on Linux), so nothing takes one in
# the moment between this looking and the agent binding it.
port_pair() {
    "$PY" - <<'EOF'
import random, socket

def free(port):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.bind(("", port))
    except OSError:
        return False
    finally:
        s.close()
    return True

rng = random.SystemRandom()
for _ in range(200):
    n = rng.randrange(20000, 32000, 2)
    if free(n) and free(n + 1):
        print(n)
        break
else:
    raise SystemExit("no pair of free UDP ports found")
EOF
}

t_cli_basics() {
    out="$(nm --version)"
    assert_contains "$out" "0."
    set +e
    nm nosuchverb >/dev/null 2>&1; rc=$?
    set -e
    assert_status $rc 2
    out="$(nm help)"
    assert_contains "$out" "check"
    assert_contains "$out" "selftest"
    assert_contains "$out" "summarize"
}

t_mesh_round_trip() {
    cd "$TEST_TMPDIR"
    nm gen a=127.0.0.1 b=127.0.0.2 --mesh m.csv --pps 5 >/dev/null
    assert_file_exists m.csv
    body="$(cat m.csv)"
    assert_contains "$body" "src\\dst"
    assert_contains "$body" "a=127.0.0.1"
    assert_contains "$body" "pps=5"
    # Reloading it must not change anything the agent depends on.
    set +e
    out="$(nm summarize --mesh m.csv --no-collect --reports nowhere 2>&1)"
    set -e
    assert_contains "$out" "no reports directory"
}

t_mesh_errors_name_the_cell() {
    cd "$TEST_TMPDIR"
    printf '# netmesh mesh v1\n# port=5310\nsrc\\dst,a=1.1.1.1,b=2.2.2.2\nc=3.3.3.3,,5\n' > bad.csv
    set +e
    out="$(nm status --mesh bad.csv 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    # The line number must be the one in the file, not the grid row index:
    # the user is editing the file.
    assert_contains "$out" "line 4"
    assert_contains "$out" "not in the header row"
}

t_ping_only_cannot_originate() {
    cd "$TEST_TMPDIR"
    printf '# netmesh mesh v1\n# port=5310\nsrc\\dst,a=1.1.1.1,~gw=2.2.2.2\n~gw=2.2.2.2,5,\n' > po.csv
    set +e
    out="$(nm status --mesh po.csv 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "ping-only"
}

t_ipv6_is_refused_clearly_not_misparsed() {
    cd "$TEST_TMPDIR"
    set +e
    out="$(nm gen 'a=[::1]:5310' --mesh v6.csv 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "IPv6"
}

t_selftest_passes_on_loopback() {
    # Real agents, real packets, no ssh and no second host.
    nmport="$(port_pair)"
    # What it said goes into the failure: a selftest that exits non-zero
    # has named the reason, and the case used to end without showing it.
    out="$(nm selftest --for 4 --port "$nmport" 2>&1)" \
        || { printf '%s\n' "$out"; fail "selftest exited non-zero"; return 1; }
    assert_contains "$out" "PASS"
    assert_contains "$out" "a -> b"
    assert_contains "$out" "b -> a"
}

# selftest_with: `netmesh selftest ARGS...`, its two agents started through a
# stand-in for the interpreter that can hold agent b back and can lose b's
# packets.  selftest starts its agents itself, a moment apart, and how far
# apart is the machine's to say: this says it.
#   SELFTEST_LATE=SECS  b starts SECS after a has bound its port
#   SELFTEST_DROP=N     every Nth datagram b sends is lost, all run long
# Each agent's whole report is left in whole/<host>.csv, which selftest's
# own directory, removed as it ends, cannot show.
selftest_with() {
    mkdir -p "$TEST_TMPDIR/whole"
    cat > "$TEST_TMPDIR/standin.py" <<'EOF'
import errno, os, runpy, shutil, socket, sys, time

argv = sys.argv[1:]
host = argv[argv.index("--host") + 1]
late = float(os.environ.get("SELFTEST_LATE") or 0)
drop = int(os.environ.get("SELFTEST_DROP") or 0)

def a_is_up():
    # Its port is taken: nothing an agent prints can be read from here.
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.bind(("127.0.0.1", int(os.environ["SELFTEST_PORT"])))
    except OSError as exc:
        return exc.errno == errno.EADDRINUSE
    finally:
        s.close()
    return False

if host == "b" and late:
    deadline = time.time() + 30
    while not a_is_up() and time.time() < deadline:
        time.sleep(0.02)
    time.sleep(late)

if host == "b" and drop:
    real = socket.socket

    class Lossy(real):
        count = 0

        def sendto(self, data, *rest):
            Lossy.count += 1
            if Lossy.count % drop == 0:
                return len(data)
            return real.sendto(self, data, *rest)
    socket.socket = Lossy

sys.argv = argv
try:
    runpy.run_path(argv[0], run_name="__main__")
finally:
    report = os.path.join(argv[argv.index("--dir") + 1], "report.csv")
    if os.path.exists(report):
        shutil.copy(report, os.path.join(os.environ["TEST_TMPDIR"], "whole",
                                         host + ".csv"))
EOF
    # shellcheck disable=SC2016  # expanded by the stand-in, not here
    printf '#!/bin/sh\nexec "$SELFTEST_PY" "$TEST_TMPDIR/standin.py" "$@"\n' \
        > "$TEST_TMPDIR/standin"
    chmod +x "$TEST_TMPDIR/standin"
    SELFTEST_PY="$PY" "$PY" - "$NM" selftest "$@" <<'EOF'
import os, runpy, sys

sys.executable = os.path.join(os.environ["TEST_TMPDIR"], "standin")
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")
EOF
}

# whole_loss SRC DST: the loss from SRC to DST over the whole of the reports
# selftest_with left, start-up and stop included, as a percentage.
whole_loss() {
    "$PY" - "$TEST_TMPDIR/whole/$1.csv" "$2" <<'EOF'
import csv, sys

sent = recv = 0
with open(sys.argv[1]) as f:
    for r in csv.DictReader(f):
        if r["dir"] == "tx" and r["peer"] == sys.argv[2] and not r["flow"]:
            sent += int(r["sent"] or 0)
            recv += int(r["recv"] or 0)
print("%.2f" % (100.0 * (sent - recv) / sent if sent else -1))
EOF
}

t_selftest_leaves_the_agents_start_out() {
    # One agent is always up before the other.  Half a second apart, a
    # tenth of a 4 s run is probes sent to an agent that was not there yet:
    # selftest counted them, and failed a healthy machine that was only
    # busy.  It judges what summarize does, the time both were running.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    out="$(SELFTEST_PORT="$nmport" SELFTEST_LATE=0.5 \
        selftest_with --for 4 --port "$nmport" 2>&1)" \
        || { printf '%s\n' "$out"; fail "selftest exited non-zero"; return 1; }
    assert_contains "$out" "selftest: PASS"
    assert_contains "$out" "a -> b"
    assert_contains "$out" "b -> a"
    assert_contains "$out" "measured while every agent was running"
    # And the start-up loss was there to be left out: over a's whole
    # report it is past the 5% selftest fails at.
    assert_between "$(whole_loss a b)" 5.01 60
}

t_selftest_still_fails_on_loss_while_both_run() {
    # Leaving the start out must not leave loss out: an agent that loses
    # every fourth packet it sends, from its first to its last, loses them
    # while both are running, and selftest says so.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    set +e
    out="$(SELFTEST_PORT="$nmport" SELFTEST_LATE=0.5 SELFTEST_DROP=4 \
        selftest_with --for 4 --port "$nmport" 2>&1)"; rc=$?
    set -e
    printf '%s\n' "$out"
    assert_status $rc 1
    assert_contains "$out" "lost"
    assert_contains "$out" "on loopback"
    assert_contains "$out" "selftest: FAIL"
    assert_contains "$out" "measured while every agent was running"
}

t_an_interrupted_selftest_stops_its_agents() {
    # A SIGINT to selftest alone -- `kill -INT`, a supervisor, anything
    # but a terminal's Ctrl-C, which reaches the whole process group --
    # used to end it with 130 and leave both agents probing until their
    # --duration ran out.  Sent from Python: a job bash puts in the
    # background starts with SIGINT ignored -- and so does everything
    # under it, this suite included when it is run in the background, so
    # selftest is started with the signal put back to its default.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    out="$(TMPDIR="$TEST_TMPDIR" "$PY" - "$NM" "$nmport" <<'EOF'
import os, signal, subprocess, sys, time

def agents():
    # /proc where there is one: a slim container has no ps.
    want = " agent --mesh " + os.environ["TEST_TMPDIR"]
    lines = []
    if os.path.isdir("/proc/self"):
        for pid in os.listdir("/proc"):
            if not pid.isdigit():
                continue
            try:
                with open("/proc/%s/cmdline" % pid, "rb") as f:
                    args = f.read().replace(b"\0", b" ")
            except (IOError, OSError):
                continue
            lines.append(" " + args.decode("utf-8", "replace"))
    else:
        ps = subprocess.check_output(["ps", "-eo", "pid=,args="])
        lines = ps.decode("utf-8", "replace").splitlines()
    return [line for line in lines if want in line]

def started():
    # How many agents, not how many processes: an agent that runs a
    # command is, for the instant between its fork and the exec, two
    # processes with the one command line.
    return len(set(agents()))

said = os.path.join(os.environ["TEST_TMPDIR"], "selftest.out")
with open(said, "w") as f:
    p = subprocess.Popen([sys.executable, sys.argv[1], "selftest",
                          "--for", "60", "--port", sys.argv[2]],
                         stdout=f, stderr=subprocess.STDOUT,
                         preexec_fn=lambda: signal.signal(signal.SIGINT,
                                                          signal.SIG_DFL))

def probing():
    # Its own word for it, printed once both agents have been started:
    # not a pause that guesses how long that takes.
    with open(said) as f:
        return "two agents probing" in f.read()

deadline = time.time() + 60
while not (started() >= 2 and probing()) and time.time() < deadline:
    time.sleep(0.1)
print("started=%d" % started())
print("probing=%d" % probing())
p.send_signal(signal.SIGINT)
try:
    print("rc=%d" % p.wait(timeout=30))
except subprocess.TimeoutExpired:
    p.kill()
    print("rc=never")
print("left=%d" % len(agents()))
EOF
)"
    assert_contains "$out" "started=2"
    assert_contains "$out" "probing=1"
    assert_contains "$out" "rc=130"
    assert_contains "$out" "left=0"
    # And the directory it worked in went with them.
    assert_eq "$(find "$TEST_TMPDIR" -maxdepth 1 -name 'netmesh-selftest-*' | wc -l | tr -d ' ')" "0"
}

# signalled SIG ARGS...: run `netmesh ARGS`, wait for its two agents, for
# netmesh to say they are running (and, with LOAD_TAG set, for the
# `sleep $LOAD_TAG` it was given after `--`), send it SIG alone and say what
# was left.  Prints started=, ready=, load_started=, rc=, left=, load_left=
# and then what netmesh said.  The wait is for those signs and for nothing
# else: no pause stands in for how long a start takes.  Everything it finds
# still running it stops, by pid.
#
# With IGNORE_HUP set netmesh starts with SIGHUP ignored, as under nohup.
# SIG may also be CTRL-C or HANGUP: netmesh then runs at a terminal of its
# own (a pty), and the key is typed there or the terminal is closed, so the
# signal comes from the terminal and reaches whatever it would reach.
# Prints only `no-pty` where no terminal can be made.
signalled() {
    TMPDIR="$TEST_TMPDIR" "$PY" - "$NM" "$@" <<'EOF'
import os, signal, subprocess, sys, time

TMP = os.environ["TEST_TMPDIR"]
TAG = os.environ.get("LOAD_TAG", "")

def procs():
    # /proc, not ps: a slim container has none.
    found = []
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            with open("/proc/%s/cmdline" % pid, "rb") as f:
                argv = f.read().decode("utf-8", "replace").split("\0")
            cwd = os.readlink("/proc/%s/cwd" % pid)
        except (IOError, OSError):
            continue
        found.append((int(pid), argv, cwd))
    return found

def agent_procs():
    # This case's own: started with a mesh under its directory (selftest)
    # or in a working directory under it (check and run, --remote-dir).
    return [(pid, argv) for pid, argv, cwd in procs()
            if "agent" in argv and "--mesh" in argv
            and (cwd.startswith(TMP) or any(a.startswith(TMP) for a in argv))]

def agents():
    return [pid for pid, _ in agent_procs()]

def started():
    # How many agents, by the host each is: an agent that runs a command
    # is, for the instant between its fork and the exec, two processes
    # with the one command line, and counted by pid that is three agents.
    return len(set(argv[argv.index("--host") + 1]
                   for _, argv in agent_procs()
                   if "--host" in argv[:-1]))

def load():
    return [pid for pid, argv, _ in procs()
            if TAG and argv[:2] == ["sleep", TAG]]

HOW = sys.argv[2]
cmd = [sys.executable, sys.argv[1]] + sys.argv[3:]
out = os.path.join(TMP, "signalled.out")
said = []
fd = None

def ignore_hup():
    # And SIGINT as netmesh finds it when a person starts it: not ignored,
    # which it would be if this suite were run in the background, since a
    # background job starts that way and hands it on.
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    if os.environ.get("IGNORE_HUP"):
        signal.signal(signal.SIGHUP, signal.SIG_IGN)

# What netmesh prints once the agents it started are up: selftest when it
# has started both, check and run when `start` has finished.  From then on
# the verb is holding, and a signal finds it there, not half way in.
READY = (b"two agents probing" if "selftest" in sys.argv[3:4]
         else b"agents running")

def ready():
    if fd is not None:
        return READY in b"".join(said)
    try:
        with open(out, "rb") as f:
            return READY in f.read()
    except (IOError, OSError):
        return False

def drain():
    # What netmesh has written to its terminal so far.
    import select
    while fd is not None and select.select([fd], [], [], 0)[0]:
        try:
            data = os.read(fd, 4096)
        except OSError:
            return
        if not data:
            return
        said.append(data)

if HOW in ("CTRL-C", "HANGUP"):
    import pty
    try:
        pid, fd = pty.fork()
    except OSError:
        print("no-pty")
        sys.exit(0)
    if pid == 0:
        try:
            signal.signal(signal.SIGINT, signal.SIG_DFL)
            os.execv(sys.executable, cmd)
        finally:
            os._exit(127)
else:
    with open(out, "w") as f:
        p = subprocess.Popen(cmd, stdout=f, stderr=subprocess.STDOUT,
                             preexec_fn=ignore_hup)
deadline = time.time() + 60
while time.time() < deadline:
    drain()
    if started() >= 2 and ready() and (not TAG or load()):
        break
    time.sleep(0.1)
print("started=%d" % started())
print("ready=%d" % ready())
print("load_started=%d" % len(load()))
drain()
if HOW == "CTRL-C":
    os.write(fd, b"\x03")
elif HOW == "HANGUP":
    os.close(fd)
    fd = None
else:
    p.send_signal(getattr(signal, HOW))
if HOW in ("CTRL-C", "HANGUP"):
    rc = "never"
    deadline = time.time() + 60
    while time.time() < deadline:
        drain()
        done, status = os.waitpid(pid, os.WNOHANG)
        if done:
            rc = (os.WEXITSTATUS(status) if os.WIFEXITED(status)
                  else -os.WTERMSIG(status))
            break
        time.sleep(0.1)
    if rc == "never":
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
    drain()
    print("rc=%s" % rc)
    with open(out, "wb") as f:
        f.write(b"".join(said).replace(b"\r\n", b"\n"))
else:
    try:
        print("rc=%d" % p.wait(timeout=60))
    except subprocess.TimeoutExpired:
        p.kill()
        print("rc=never")
left = agents() + load()
print("left=%d" % len(agents()))
print("load_left=%d" % len(load()))
for pid in left:
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
with open(out) as f:
    sys.stdout.write(f.read())
EOF
}

t_a_terminated_selftest_stops_its_agents() {
    # SIGTERM is what `timeout`, `kill` and a supervisor send first.  With
    # no handler it ended selftest there and then, agents still probing.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    out="$(signalled SIGTERM selftest --for 60 --port "$nmport")"
    assert_contains "$out" "started=2"
    assert_contains "$out" "ready=1"
    assert_contains "$out" "rc=143"
    assert_contains "$out" "left=0"
    assert_contains "$out" "terminated"
    assert_eq "$(find "$TEST_TMPDIR" -maxdepth 1 -name 'netmesh-selftest-*' | wc -l | tr -d ' ')" "0"
}

t_a_terminated_check_cleans_its_hosts() {
    # As a Ctrl-C while probing does: clean every host, exit by what was
    # done rather than by the signal.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    out="$(signalled SIGTERM check a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" \
             --include-self --for 60 --interval 2 --no-pmtu \
             --remote-dir "$TEST_TMPDIR/rd")"
    assert_contains "$out" "started=2"
    assert_contains "$out" "ready=1"
    assert_contains "$out" "rc=0"
    assert_contains "$out" "left=0"
    # It says which signal it was, here as on its last line elsewhere.
    assert_contains "$out" "] terminated"
    assert_not_contains "$out" "interrupted"
    assert_contains "$out" "clean on 2 hosts"
    # Each local host's working directory is gone, and the one given,
    # which the deploy made to hold them, with them.
    assert_no_file "$TEST_TMPDIR/rd"
    assert_eq "$(find "$TEST_TMPDIR" -maxdepth 1 -name 'netmesh-*' | wc -l | tr -d ' ')" "0"
}

t_a_hung_up_check_cleans_its_hosts() {
    # SIGHUP is what a closed terminal and a dropped ssh session send.  With
    # no handler it ended check there and then: agents probing, directories
    # on every host, the temporary mesh on this one.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    out="$(signalled SIGHUP check a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" \
             --include-self --for 60 --interval 2 --no-pmtu \
             --remote-dir "$TEST_TMPDIR/rd")"
    assert_contains "$out" "started=2"
    assert_contains "$out" "ready=1"
    assert_contains "$out" "rc=0"
    assert_contains "$out" "left=0"
    assert_contains "$out" "] hung up"
    assert_contains "$out" "clean on 2 hosts"
    assert_no_file "$TEST_TMPDIR/rd"
    assert_eq "$(find "$TEST_TMPDIR" -maxdepth 1 -name 'netmesh-*' | wc -l | tr -d ' ')" "0"
}

t_a_closed_terminal_does_not_stop_check_cleaning() {
    # The same signal, sent the way it usually is: the terminal check was
    # typed at goes away.  Every line check prints after that fails to be
    # written, and none of them may be what stops the hosts being cleaned.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    out="$(signalled HANGUP check a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" \
             --include-self --for 60 --interval 2 --no-pmtu \
             --remote-dir "$TEST_TMPDIR/rd")"
    if [ "$out" = "no-pty" ]; then return 0; fi
    assert_contains "$out" "started=2"
    assert_contains "$out" "ready=1"
    assert_contains "$out" "rc=0"
    assert_contains "$out" "left=0"
    assert_no_file "$TEST_TMPDIR/rd"
    assert_eq "$(find "$TEST_TMPDIR" -maxdepth 1 -name 'netmesh-*' | wc -l | tr -d ' ')" "0"
}

t_a_hung_up_selftest_stops_its_agents_and_exits_129() {
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    out="$(signalled SIGHUP selftest --for 60 --port "$nmport")"
    assert_contains "$out" "started=2"
    assert_contains "$out" "ready=1"
    assert_contains "$out" "rc=129"
    assert_contains "$out" "left=0"
    assert_contains "$out" "hung up"
    assert_eq "$(find "$TEST_TMPDIR" -maxdepth 1 -name 'netmesh-selftest-*' | wc -l | tr -d ' ')" "0"
}

t_a_hangup_that_was_being_ignored_stays_ignored() {
    # `nohup netmesh selftest` asks for the run to outlive its terminal:
    # the handler must not take that away.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    out="$(IGNORE_HUP=1 signalled SIGHUP selftest --for 4 --port "$nmport")"
    assert_contains "$out" "started=2"
    assert_contains "$out" "ready=1"
    assert_contains "$out" "rc=0"
    assert_contains "$out" "selftest: PASS"
    assert_not_contains "$out" "hung up"
}

# run_signalled SIG PORT [CMD...]: `run -- sleep` on a two-agent loopback
# mesh, sent SIG as soon as the agents and the sleep are up.  CMD, if
# given, is run in place of the sleep, and is to start it.
run_signalled() {
    local sig="$1" port="$2"
    shift 2
    cd "$TEST_TMPDIR"
    nm gen a=127.0.0.1:"$port" b=127.0.0.1:"$((port + 1))" --mesh r.csv \
        --pps 40 --no-pmtu >/dev/null
    # A duration no other sleep on the box has, so the case finds its own.
    [ $# -gt 0 ] || set -- sleep "600.$$"
    LOAD_TAG="600.$$" signalled "$sig" run --mesh r.csv --include-self \
        --interval 2 --reports reports --remote-dir "$TEST_TMPDIR/rd" \
        -- "$@"
}

t_an_interrupted_run_stops_the_command_it_was_given() {
    # A SIGINT to run alone used to summarize, stop the agents and leave
    # the command after `--` running, under pid 1, for as long as it liked.
    nmport="$(port_pair)"
    out="$(run_signalled SIGINT "$nmport")"
    assert_contains "$out" "started=2"
    assert_contains "$out" "ready=1"
    assert_contains "$out" "load_started=1"
    assert_contains "$out" "load_left=0"
    assert_contains "$out" "interrupted -- summarizing what we have"
    # Interrupted before the agents had written an interval there is
    # nothing to summarize, and run says so and exits 1; the agents are
    # stopped all the same, where they used to be left probing.
    assert_not_contains "$out" "rc=never"
    assert_not_contains "$out" "rc=130"
    assert_contains "$out" "stop on 2 hosts"
    assert_contains "$out" "left=0"
}

t_a_terminated_run_stops_its_command_and_its_agents() {
    nmport="$(port_pair)"
    out="$(run_signalled SIGTERM "$nmport")"
    assert_contains "$out" "started=2"
    assert_contains "$out" "ready=1"
    assert_contains "$out" "load_started=1"
    assert_contains "$out" "load_left=0"
    assert_not_contains "$out" "rc=never"
    assert_not_contains "$out" "rc=143"
    assert_not_contains "$out" "rc=-15"
    assert_contains "$out" "terminated -- summarizing what we have"
    assert_not_contains "$out" "interrupted"
    assert_contains "$out" "stop on 2 hosts"
    assert_contains "$out" "left=0"
}

t_an_interrupted_run_stops_what_its_command_started() {
    # The command after `--` is often a script.  Stopped by its pid alone,
    # the shell went and the load it had started ran on.  Here the sleep
    # is the shell's child, in the background, where no signal sent to
    # the shell reaches it.
    local sig port
    port="$(port_pair)"
    for sig in SIGINT SIGTERM; do
        out="$(run_signalled "$sig" "$port" sh -c "sleep 600.$$ & wait")"
        assert_contains "$out" "started=2"
        assert_contains "$out" "ready=1"
        assert_contains "$out" "load_started=1"
        assert_contains "$out" "load_left=0"
        assert_not_contains "$out" "rc=never"
        assert_contains "$out" "stop on 2 hosts"
        assert_contains "$out" "left=0"
        rm -rf "$TEST_TMPDIR/rd" "$TEST_TMPDIR/reports"
        port=$((port + 2))
    done
}

t_a_hung_up_run_stops_its_command_and_its_agents() {
    nmport="$(port_pair)"
    out="$(run_signalled SIGHUP "$nmport")"
    assert_contains "$out" "started=2"
    assert_contains "$out" "ready=1"
    assert_contains "$out" "load_started=1"
    assert_contains "$out" "load_left=0"
    assert_not_contains "$out" "rc=never"
    assert_not_contains "$out" "rc=129"
    assert_not_contains "$out" "rc=-1"
    assert_contains "$out" "hung up -- summarizing what we have"
    assert_contains "$out" "stop on 2 hosts"
    assert_contains "$out" "left=0"
}

t_ctrl_c_at_a_terminal_still_stops_the_command_and_its_children() {
    # The command keeps netmesh's process group and its terminal, so a
    # Ctrl-C typed there reaches it, and what it is running, as it always
    # did; run then summarizes and stops the agents.
    nmport="$(port_pair)"
    out="$(run_signalled CTRL-C "$nmport" sh -c "sleep 600.$$; true")"
    if [ "$out" = "no-pty" ]; then return 0; fi
    assert_contains "$out" "started=2"
    assert_contains "$out" "ready=1"
    assert_contains "$out" "load_started=1"
    assert_contains "$out" "load_left=0"
    assert_contains "$out" "interrupted -- summarizing what we have"
    assert_not_contains "$out" "rc=never"
    assert_not_contains "$out" "rc=130"
    assert_contains "$out" "stop on 2 hosts"
    assert_contains "$out" "left=0"
}

t_a_command_that_ends_by_itself_is_reported_as_before() {
    # Nothing about how the command is started has changed: what it prints
    # goes where the report does, and run exits by what netmesh did.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    nm gen a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" --mesh r.csv --pps 40 \
        --no-pmtu >/dev/null
    set +e
    out="$(timeout 120 "$PY" "$NM" run --mesh r.csv --include-self \
             --interval 2 --reports reports --remote-dir "$TEST_TMPDIR/rd" \
             -- sh -c 'sleep 5; echo the-load-said-this; exit 7' 2>&1)"
    rc=$?
    set -e
    assert_status $rc 0
    assert_contains "$out" "the-load-said-this"
    assert_contains "$out" "stop on 2 hosts"
}

# stopped_while PHASE SIG VERB: `netmesh VERB` on two fake hosts, sent SIG
# while it is deploying (PHASE deploy: the command that makes a host's
# directory is held open) or starting (PHASE start: the one that starts an
# agent is).  The ssh shim writes a file when it is in that command and
# holds it until the signal has been sent, so nothing here is a guess at
# how long a step takes.  Prints rc=, each host's directory and whether an
# agent is running from it, and what is left in this machine's temporary
# directory; then what netmesh said.  An agent it finds it stops, by pid.
# All the while something that looks like another mesh's agent is running
# on the same machine: bystander= says whether it still is afterwards.
stopped_while() {
    install_fake_ssh
    for h in h1 h2; do fake_host "$h"; done
    cat > "$FAKE_BIN/slowssh" <<'SHIM'
#!/bin/bash
case "$*" in
  *"$HOLD_ON"*)
    : > "$TEST_TMPDIR/held"
    i=0
    while [ ! -e "$TEST_TMPDIR/sent" ] && [ "$i" -lt 200 ]; do
        sleep 0.1; i=$((i + 1))
    done
    sleep 0.3 ;;
esac
exec "$FAKE_BIN/ssh" "$@"
SHIM
    chmod +x "$FAKE_BIN/slowssh"
    cd "$TEST_TMPDIR"
    local hold="nohup"
    [ "$1" = deploy ] && hold="mkdir -- "
    HOLD_ON="$hold" TMPDIR="$TEST_TMPDIR" "$PY" - "$NM" "$2" "$3" <<'EOF'
import os, signal, subprocess, sys, time

TMP = os.environ["TEST_TMPDIR"]
BIN = os.environ["FAKE_BIN"]
nm = [sys.executable, sys.argv[1]]
if sys.argv[3] == "run":
    subprocess.check_call(nm + ["gen", "h1=h1", "h2=h2", "--mesh", "m.csv",
                                "--no-pmtu"], stdout=subprocess.DEVNULL)
    verb = ["run", "--mesh", "m.csv", "--reports", "reports"]
else:
    verb = ["check", "h1", "h2", "--no-pmtu"]
bystander = subprocess.Popen(
    [sys.executable, "-c", "import time; time.sleep(120)",
     "netmesh.py agent --mesh of-another-run"])
out = os.path.join(TMP, "stopped.out")
with open(out, "w") as f:
    p = subprocess.Popen(nm + verb + [
        "--for", "60", "--interval", "2", "--ssh", BIN + "/slowssh",
        "--scp", BIN + "/scp", "--remote-dir", "nmdir",
        "--python", sys.executable], stdout=f, stderr=subprocess.STDOUT,
        # Not ignored, as it would be were this suite in the background.
        preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
deadline = time.time() + 20
while not os.path.exists(TMP + "/held") and time.time() < deadline:
    time.sleep(0.05)
print("held=%d" % os.path.exists(TMP + "/held"))
p.send_signal(getattr(signal, sys.argv[2]))
with open(TMP + "/sent", "w"):
    pass
try:
    print("rc=%d" % p.wait(timeout=60))
except subprocess.TimeoutExpired:
    p.kill()
    print("rc=never")
for host in ("h1", "h2"):
    d = os.path.join(os.environ["FAKE_ROOT"], host, "nmdir")
    print("%s dir=%s" % (host, "left" if os.path.isdir(d) else "gone"))
    running = False
    try:
        with open(os.path.join(d, "agent.pid")) as f:
            pid = int(f.read())
        # /proc, not ps; and a zombie is not a running agent.
        with open("/proc/%d/stat" % pid) as f:
            running = f.read().rsplit(")", 1)[1].split()[0] != "Z"
    except (IOError, OSError, ValueError):
        pass
    print("%s agent=%s" % (host, "running" if running else "none"))
    if running:
        os.kill(pid, signal.SIGKILL)
print("local=%d" % len([n for n in os.listdir(TMP)
                        if n.startswith("netmesh-")]))
print("bystander=%s" % ("running" if bystander.poll() is None else "stopped"))
bystander.kill()
bystander.wait()
with open(out) as f:
    sys.stdout.write(f.read())
EOF
}

t_a_check_stopped_while_starting_cleans_what_it_deployed() {
    # It used to exit 130 from here with an agent running on every host,
    # its directory beside it, and the temporary mesh that `clean` would
    # have needed left on this machine.
    out="$(stopped_while start SIGINT check)"
    assert_contains "$out" "held=1"
    assert_contains "$out" "rc=130"
    assert_contains "$out" "clean on 2 hosts"
    assert_contains "$out" "h1 dir=gone"
    assert_contains "$out" "h2 dir=gone"
    assert_not_contains "$out" "agent=running"
    assert_contains "$out" "local=0"
}

t_a_check_terminated_while_deploying_cleans_what_it_deployed() {
    out="$(stopped_while deploy SIGTERM check)"
    assert_contains "$out" "held=1"
    assert_contains "$out" "rc=143"
    assert_contains "$out" "] terminated"
    assert_contains "$out" "h1 dir=gone"
    assert_contains "$out" "h2 dir=gone"
    assert_not_contains "$out" "agent=running"
    assert_contains "$out" "local=0"
    # No agent of this run's had been started, so there was none to look
    # for by name: the name finds every netmesh agent on a host, and here
    # they could only be another mesh's.
    assert_contains "$out" "bystander=running"
}

t_a_run_stopped_while_starting_stops_the_agents_it_started() {
    # run leaves its directories on the hosts, as it does when it ends by
    # itself; the agents in them are stopped.
    out="$(stopped_while start SIGINT run)"
    assert_contains "$out" "held=1"
    assert_contains "$out" "rc=130"
    assert_contains "$out" "interrupted -- stopping the agents already started"
    assert_contains "$out" "stop on 2 hosts"
    assert_contains "$out" "h1 dir=left"
    assert_not_contains "$out" "agent=running"
}

t_a_check_that_cannot_make_its_mesh_leaves_no_temporary_directory() {
    cd "$TEST_TMPDIR"
    set +e
    out="$(TMPDIR="$TEST_TMPDIR" "$PY" "$NM" check a=127.0.0.1 a=127.0.0.2 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_eq "$(find "$TEST_TMPDIR" -maxdepth 1 -name 'netmesh-*' | wc -l | tr -d ' ')" "0"
}

t_clean_removes_a_remote_dir_it_made_for_local_hosts() {
    # With --include-self each local host's directory is one level below
    # --remote-dir, and clean removed those and left the empty parent.  It
    # goes now, if a deploy of netmesh's made it and nothing else is in it.
    cd "$TEST_TMPDIR"
    local pa pb
    pa="$(free_port)"; pb="$(free_port)"
    nm gen a=127.0.0.1:"$pa" b=127.0.0.1:"$pb" --mesh p.csv --pps 20 \
        --no-pmtu >/dev/null
    local self=(--mesh p.csv --include-self --python "$PY")

    nm start "${self[@]}" --remote-dir made --interval 2 --duration 30 >/dev/null
    assert_file_exists made/a/.netmesh-owned
    nm clean "${self[@]}" --remote-dir made >/dev/null
    assert_no_file made

    # One that was there before netmesh came is not netmesh's to remove.
    mkdir mine
    nm start "${self[@]}" --remote-dir mine --interval 2 --duration 30 >/dev/null
    nm clean "${self[@]}" --remote-dir mine >/dev/null
    [ -d mine ] || fail "clean removed a --remote-dir netmesh did not make"
    assert_eq "$(find mine -mindepth 1 | wc -l | tr -d ' ')" "0"

    # Nor is one netmesh made that has since been given something else.
    nm start "${self[@]}" --remote-dir shared --interval 2 --duration 30 >/dev/null
    : > shared/notes
    nm clean "${self[@]}" --remote-dir shared >/dev/null
    assert_file_exists shared/notes
    assert_no_file shared/a
}

t_help_gives_the_exit_statuses() {
    out="$(nm --help)"
    assert_contains "$out" "Exit status"
    assert_contains "$out" "129  selftest, check or run ended by SIGHUP"
    assert_contains "$out" "130  interrupted"
    assert_contains "$out" "143  selftest, check or run ended by SIGTERM"
}

t_agent_writes_documented_columns() {
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    nm gen a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" --mesh m.csv --pps 40 \
        --no-pmtu >/dev/null
    mkdir -p da db
    nm agent --mesh m.csv --host a --dir da --interval 2 --duration 4 \
        --bind 127.0.0.1 &
    p1=$!
    nm agent --mesh m.csv --host b --dir db --interval 2 --duration 4 \
        --bind 127.0.0.1 &
    p2=$!
    wait $p1 $p2
    assert_file_exists da/report.csv
    header="$(head -1 da/report.csv)"
    assert_eq "$header" "ts,host,dir,peer,probe,size,target_pps,sent,recv,loss_pct,rtt_min_us,rtt_avg_us,rtt_p50_us,rtt_p99_us,rtt_max_us,jitter_us,path_mtu,mtu_state,agent_cpu_pct,note,rx_usecs,flow,reply_ttl,ttl_hops,hop_ttl,hop_addr,seq_min,seq_max"
    body="$(cat da/report.csv)"
    assert_contains "$body" ",tx,b,"
    assert_contains "$body" ",rx,b,"
    assert_contains "$body" ",host,*,"
    # Loopback RTT must be plausible, not zero and not a second.
    rtt="$("$PY" - <<'EOF'
import csv, sys
vals = [float(r["rtt_avg_us"]) for r in csv.DictReader(open("da/report.csv"))
        if r["dir"] == "tx" and r["rtt_avg_us"]]
print(sum(vals) / len(vals) if vals else 0)
EOF
)"
    assert_between "$rtt" 1 200000
}

t_hostname_addresses_measure_not_100pc_loss() {
    # A mesh may carry names rather than IPs -- a bare token is its own
    # address.  Replies are attributed by source address, and recvfrom
    # only ever reports numbers, so a name left unresolved matched no
    # reply: every probe went out, every echo came back, and every pair
    # read 100% loss while the network carried every packet.  The agent
    # now resolves each peer once at start.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    nm gen a=localhost:"$nmport" b=localhost:"$((nmport + 1))" --mesh m.csv --pps 40 \
        --no-pmtu >/dev/null
    mkdir -p da db
    nm agent --mesh m.csv --host a --dir da --interval 2 --duration 4 \
        --bind 127.0.0.1 &
    p1=$!
    nm agent --mesh m.csv --host b --dir db --interval 2 --duration 4 \
        --bind 127.0.0.1 &
    p2=$!
    wait $p1 $p2
    got="$("$PY" - <<'EOF'
import csv
rows = [r for r in csv.DictReader(open("da/report.csv")) if r["dir"] == "tx"]
sent = sum(int(r["sent"] or 0) for r in rows)
recv = sum(int(r["recv"] or 0) for r in rows)
print("ok" if sent > 0 and recv > sent * 0.9 else
      "bad: sent=%d recv=%d" % (sent, recv))
EOF
)"
    assert_eq "$got" "ok"
}

t_a_peer_answering_from_another_address_is_measured() {
    # The same 100%-loss shape as the hostname bug, from the other end.
    # A peer answers from whichever of its addresses the route back
    # selects, which need not be the one the mesh names: a multi-homed
    # box, or a name resolving to a different interface than the return
    # route picks. Replies were attributed by source address, so every
    # one was discarded -- 100% loss on a link carrying every packet,
    # while the peer's own rx count (attributed by index) showed them all
    # arriving. Forward loss near zero against 100% total is that bug.
    #
    # Reproduced here by naming b at 127.0.0.2 and letting it answer
    # unbound, so the kernel sources its replies from 127.0.0.1.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    nm gen a=127.0.0.1:"$nmport" b=127.0.0.2:"$((nmport + 1))" --mesh m.csv --pps 40 \
        --no-pmtu >/dev/null
    mkdir -p da db
    nm agent --mesh m.csv --host a --dir da --interval 2 --duration 4 &
    p1=$!
    nm agent --mesh m.csv --host b --dir db --interval 2 --duration 4 &
    p2=$!
    wait $p1 $p2
    got="$("$PY" - <<'EOF'
import csv
rows = [r for r in csv.DictReader(open("da/report.csv"))
        if r["dir"] == "tx" and not r["flow"]]
sent = sum(int(r["sent"] or 0) for r in rows)
recv = sum(int(r["recv"] or 0) for r in rows)
print("ok" if sent > 0 and recv > sent * 0.9 else
      "bad: sent=%d recv=%d" % (sent, recv))
EOF
)"
    assert_eq "$got" "ok"
}

t_path_mtu_converges_to_a_peer_on_another_address() {
    # The path-MTU echo matched on the source address too, so the same
    # peer never converged: every size read as a black hole and the pair
    # reported no path MTU at all.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    nm gen a=127.0.0.1:"$nmport" b=127.0.0.2:"$((nmport + 1))" --mesh m.csv --pps 40 \
        >/dev/null
    mkdir -p da db
    nm agent --mesh m.csv --host a --dir da --interval 3 --duration 6 &
    p1=$!
    nm agent --mesh m.csv --host b --dir db --interval 3 --duration 6 &
    p2=$!
    wait $p1 $p2
    got="$("$PY" - <<'EOF'
import csv
rows = [r for r in csv.DictReader(open("da/report.csv"))
        if r["dir"] == "tx" and not r["flow"]]
states = set(r["mtu_state"] for r in rows if r["mtu_state"])
print("ok" if "confirmed" in states else "bad: %s" % (sorted(states) or "none"))
EOF
)"
    assert_eq "$got" "ok"
}

t_an_unresolvable_peer_is_a_note_not_silence() {
    # A name that does not resolve on the agent's box must say so on the
    # row, with nothing sent -- a quiet row of blanks reads as "measured
    # and clean", and 100% loss reads as the network's fault.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    nm gen a=127.0.0.1:"$nmport" b=no-such-host.invalid:"$((nmport + 1))" --mesh m.csv \
        --pps 40 --no-pmtu >/dev/null
    mkdir -p da
    nm agent --mesh m.csv --host a --dir da --interval 1 --duration 2 \
        --bind 127.0.0.1 >/dev/null 2>&1
    body="$(cat da/report.csv)"
    assert_contains "$body" "cannot resolve no-such-host.invalid"
    got="$("$PY" - <<'EOF'
import csv
rows = [r for r in csv.DictReader(open("da/report.csv")) if r["dir"] == "tx"]
print("ok" if rows and all(int(r["sent"] or 0) == 0 for r in rows) else "bad")
EOF
)"
    assert_eq "$got" "ok"
}

t_loss_columns_go_blank_not_zero_when_peer_dies() {
    # A pair whose replies dried up must write no RTT at all: averaging a
    # blank in as zero would flatter the baseline.
    #
    # The port pair here is this test's alone (port_pair), and every other
    # agent test in this file has its own. An agent is bounded by
    # --duration rather than killed, so one can outlive the test that
    # started it; while two tests shared 5430/5431 this one intermittently
    # got real replies from the other's agent on 5431 and failed, which
    # reads as a flake and is a fixture collision.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    nm gen a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" --mesh m.csv --pps 40 \
        --no-pmtu >/dev/null
    mkdir -p da
    nm agent --mesh m.csv --host a --dir da --interval 1 --duration 3 \
        --bind 127.0.0.1 >/dev/null 2>&1
    # b never ran, so every probe from a is lost.
    body="$(cat da/report.csv)"
    blank="$("$PY" - <<'EOF'
import csv
rows = [r for r in csv.DictReader(open("da/report.csv")) if r["dir"] == "tx"]
sent = sum(int(r["sent"] or 0) for r in rows)
recv = sum(int(r["recv"] or 0) for r in rows)
rtts = [r["rtt_avg_us"] for r in rows]
print("ok" if sent > 0 and recv == 0 and all(v == "" for v in rtts) else "bad")
EOF
)"
    assert_eq "$blank" "ok"
}

t_fleet_lifecycle_through_fake_ssh() {
    install_fake_ssh
    for h in h1 h2; do fake_host "$h"; done
    cd "$TEST_TMPDIR"
    nm gen h1=h1 h2=h2 --mesh m.csv --pps 20 --no-pmtu >/dev/null

    set +e
    nm start --mesh m.csv --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp" \
        --remote-dir nmdir --interval 2 --duration 6 --python "$PY" \
        >/dev/null 2>&1
    set -e
    log="$(cat "$FAKE_SSH_LOG")"
    assert_contains "$log" "scp h1 nmdir"
    assert_contains "$log" "scp h2 nmdir"
    assert_file_exists "$FAKE_ROOT/h1/nmdir/agent.pid"

    out="$(nm status --mesh m.csv --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp" \
             --remote-dir nmdir 2>&1)"
    assert_contains "$out" "RUNNING"

    # Starting twice must be refused, not silently stacked.
    set +e
    out="$(nm start --mesh m.csv --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp" \
             --remote-dir nmdir --python "$PY" --keep-going 2>&1)"
    set -e
    assert_contains "$out" "already-running"

    nm stop --mesh m.csv --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp" \
        --remote-dir nmdir >/dev/null 2>&1
    assert_file_exists "$FAKE_ROOT/h1/nmdir/report.csv"
    assert_no_file "$FAKE_ROOT/h1/nmdir/agent.pid"

    nm clean --mesh m.csv --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp" \
        --remote-dir nmdir --quiet >/dev/null 2>&1
    assert_no_file "$FAKE_ROOT/h1/nmdir"
}

# Whether a process is running: not gone, and not a zombie left for a
# parent that has not reaped it yet -- kill -0 succeeds on those. Read from
# /proc, not ps: a slim container has no procps.
running() {
    [ -r "/proc/$1/status" ] && ! grep -q '^State:[[:space:]]*Z' "/proc/$1/status" 2>/dev/null
}

# Two meshes on the same hosts, out of different --remote-dirs and on
# different ports: two tests at once. Stopping one stops its own agents by
# their pid, and leaves the other's probing.
t_stopping_one_mesh_leaves_another_running() {
    install_fake_ssh
    for h in h1 h2; do fake_host "$h"; done
    cd "$TEST_TMPDIR"
    local pa pb
    pa="$(free_port)"; pb="$(free_port)"
    nm gen h1=h1 h2=h2 --mesh a.csv --pps 20 --no-pmtu --port "$pa" >/dev/null
    nm gen h1=h1 h2=h2 --mesh b.csv --pps 20 --no-pmtu --port "$pb" >/dev/null
    local fleet=(--ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp")
    set +e
    nm start --mesh a.csv "${fleet[@]}" --remote-dir nm-a --interval 2 --duration 40 --python "$PY" >/dev/null 2>&1
    nm start --mesh b.csv "${fleet[@]}" --remote-dir nm-b --interval 2 --duration 40 --python "$PY" >/dev/null 2>&1
    set -e
    local pids="" pid h
    for h in h1 h2; do
        assert_file_exists "$FAKE_ROOT/$h/nm-b/agent.pid"
        pids="$pids $(cat "$FAKE_ROOT/$h/nm-b/agent.pid")"
    done
    nm stop --mesh a.csv "${fleet[@]}" --remote-dir nm-a >/dev/null 2>&1
    assert_no_file "$FAKE_ROOT/h1/nm-a/agent.pid"
    for pid in $pids; do
        running "$pid" || { nm stop --mesh b.csv "${fleet[@]}" --remote-dir nm-b >/dev/null 2>&1;
            fail "stopping a.csv killed b.csv's agent ($pid)"; return 1; }
    done
    nm stop --mesh b.csv "${fleet[@]}" --remote-dir nm-b >/dev/null 2>&1
    for pid in $pids; do
        if running "$pid"; then fail "b.csv's agent ($pid) outlived its own stop"; return 1; fi
    done
}

# wait_gone PID...: until none of them is there at all, or fail after 30 s.
# Asked with kill -0, as `stop` asks it of a pid file: an agent that has
# ended but has not been reaped yet still answers, and `stop` would find
# it by its pid.
wait_gone() {
    local i=0 pid left
    while [ "$i" -lt 300 ]; do
        left=""
        for pid in "$@"; do
            if kill -0 "$pid" 2>/dev/null; then left="$left $pid"; fi
        done
        [ -z "$left" ] && return 0
        sleep 0.1; i=$((i + 1))
    done
    fail "still there after 30 s:$left"
}

# The same two meshes, but the one being stopped has no agent of its own
# left to find by pid: it ran out its --duration, or its pid file was lost.
# `stop` then looked for an agent by name, and the name is the same for
# every mesh on the box, so it stopped the other mesh's.  It may stop only
# an agent running out of its own directory.
t_stopping_a_mesh_whose_agents_have_gone_leaves_another_running() {
    install_fake_ssh
    for h in h1 h2; do fake_host "$h"; done
    cd "$TEST_TMPDIR"
    local pa pb
    pa="$(free_port)"; pb="$(free_port)"
    nm gen h1=h1 h2=h2 --mesh a.csv --pps 20 --no-pmtu --port "$pa" >/dev/null
    nm gen h1=h1 h2=h2 --mesh b.csv --pps 20 --no-pmtu --port "$pb" >/dev/null
    local fleet=(--ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp")
    local stop_b=(stop --mesh b.csv "${fleet[@]}" --remote-dir nm-b)
    nm start --mesh a.csv "${fleet[@]}" --remote-dir nm-a --interval 1 --duration 2 --python "$PY" >/dev/null 2>&1
    nm start --mesh b.csv "${fleet[@]}" --remote-dir nm-b --interval 2 --duration 60 --python "$PY" >/dev/null 2>&1
    local apids="" bpids="" pid h
    for h in h1 h2; do
        assert_file_exists "$FAKE_ROOT/$h/nm-a/agent.pid"
        assert_file_exists "$FAKE_ROOT/$h/nm-b/agent.pid"
        apids="$apids $(cat "$FAKE_ROOT/$h/nm-a/agent.pid")"
        bpids="$bpids $(cat "$FAKE_ROOT/$h/nm-b/agent.pid")"
    done
    for pid in $bpids; do
        running "$pid" || { fail "b.csv's agent ($pid) never ran"; return 1; }
    done
    # shellcheck disable=SC2086  # a list of pids
    wait_gone $apids || { nm "${stop_b[@]}" >/dev/null 2>&1; return 1; }

    # a.csv's agents ended by themselves; its directories are still there.
    out="$(nm stop --mesh a.csv "${fleet[@]}" --remote-dir nm-a 2>&1)" || true
    for pid in $bpids; do
        running "$pid" || { nm "${stop_b[@]}" >/dev/null 2>&1;
            fail "stopping a.csv, whose agents had ended, killed b.csv's agent ($pid): $out"; return 1; }
    done

    # An agent whose pid file was lost is still found, by the directory it
    # runs from, and is the only one stopped.  (Looked for with pgrep, so
    # only where there is one: a slim container has no procps.)
    if command -v pgrep >/dev/null 2>&1; then
        nm start --mesh a.csv "${fleet[@]}" --remote-dir nm-a --interval 2 --duration 60 --python "$PY" >/dev/null 2>&1
        apids=""
        for h in h1 h2; do
            apids="$apids $(cat "$FAKE_ROOT/$h/nm-a/agent.pid")"
            rm -f "$FAKE_ROOT/$h/nm-a/agent.pid"
        done
        out="$(nm stop --mesh a.csv "${fleet[@]}" --remote-dir nm-a 2>&1)" || true
        for pid in $apids; do
            if running "$pid"; then
                kill "$pid" 2>/dev/null
                nm "${stop_b[@]}" >/dev/null 2>&1
                fail "a.csv's agent ($pid), its pid file lost, outlived its stop: $out"; return 1
            fi
        done
        assert_contains "$out" "stopped"
        for pid in $bpids; do
            running "$pid" || { nm "${stop_b[@]}" >/dev/null 2>&1;
                fail "stopping a.csv by its directory killed b.csv's agent ($pid)"; return 1; }
        done
    fi

    nm "${stop_b[@]}" >/dev/null 2>&1
    for pid in $bpids; do
        if running "$pid"; then fail "b.csv's agent ($pid) outlived its own stop"; return 1; fi
    done
}

# --bind as mx and iperf-orchestrator read it: an interface name or part of
# an address, matched against each host's own `ip -o -4 addr show`. A fake
# `ip` answers per host from that host's sandbox, with loopback addresses
# real enough for two agents to probe each other on.
fake_ip() {
    cat > "$FAKE_BIN/ip" <<'SHIM'
#!/bin/bash
d="$PWD"
while [ "$(dirname "$d")" != "$FAKE_ROOT" ] && [ "$d" != / ]; do d="$(dirname "$d")"; done
cat "$d/ip-addrs" 2>/dev/null
SHIM
    chmod +x "$FAKE_BIN/ip"
    export PATH="$FAKE_BIN:$PATH"
}

t_bind_names_a_nic_on_every_host() {
    install_fake_ssh
    fake_ip
    for h in h1 h2; do fake_host "$h"; done
    printf '1: lo    inet 127.0.0.1/8 scope host lo\n2: data    inet 127.0.0.41/24 scope global data\n' > "$FAKE_ROOT/h1/ip-addrs"
    printf '1: lo    inet 127.0.0.1/8 scope host lo\n2: data    inet 127.0.0.42/24 scope global data\n' > "$FAKE_ROOT/h2/ip-addrs"
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    nm gen h1=h1 h2=h2 --mesh m.csv --pps 20 --no-pmtu --port "$nmport" >/dev/null

    out="$(nm start --mesh m.csv --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp" \
             --remote-dir nmdir --interval 2 --duration 4 --python "$PY" \
             --bind data 2>&1)"
    assert_contains "$out" "--bind 'data': each host's mesh names its peers' matching addresses (2 of 2 changed)"
    # Each host gets a mesh of its peers' data addresses; the one on disk
    # keeps the names ssh reaches them by.
    deployed="$(cat "$FAKE_ROOT/h1/nmdir/mesh.csv")"
    assert_contains "$deployed" "h1=127.0.0.41"
    assert_contains "$deployed" "h2=127.0.0.42"
    assert_contains "$(cat m.csv)" "h1=h1"
    # Until both agents have run out their four seconds and gone, however
    # long that takes here.
    # shellcheck disable=SC2046  # two pids
    wait_gone $(cat "$FAKE_ROOT/h1/nmdir/agent.pid" "$FAKE_ROOT/h2/nmdir/agent.pid")
    # And the agents, bound to those addresses, heard each other.
    recv="$("$PY" - "$FAKE_ROOT/h1/nmdir/report.csv" <<'PYEOF'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
print(sum(int(r.get("recv") or 0) for r in rows if r.get("peer") == "h2"))
PYEOF
)"
    [ "$recv" -gt 0 ] || fail "h1 heard nothing from h2 over the bound addresses (recv=$recv)"
    nm clean --mesh m.csv --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp" \
        --remote-dir nmdir --quiet >/dev/null 2>&1
}

t_bind_that_matches_nothing_starts_nothing() {
    install_fake_ssh
    fake_ip
    for h in h1 h2; do fake_host "$h"; done
    printf '2: data    inet 127.0.0.41/24 scope global data\n' > "$FAKE_ROOT/h1/ip-addrs"
    printf '2: mgmt    inet 127.0.0.52/24 scope global mgmt\n' > "$FAKE_ROOT/h2/ip-addrs"
    cd "$TEST_TMPDIR"
    nm gen h1=h1 h2=h2 --mesh m.csv --pps 20 --no-pmtu >/dev/null
    set +e
    out="$(nm start --mesh m.csv --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp" \
             --remote-dir nmdir --python "$PY" --bind data 2>&1)"; rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "start went ahead with a host --bind matches nothing on"
    assert_contains "$out" "--bind 'data' matches no interface on 1 host(s): h2"
    assert_no_file "$FAKE_ROOT/h1/nmdir/agent.pid"
}

t_hand_run_agent_bound_where_peers_do_not_send_is_refused() {
    fake_ip
    mkdir -p "$FAKE_ROOT/solo"
    printf '2: data    inet 127.0.0.43/24 scope global data\n' > "$FAKE_ROOT/solo/ip-addrs"
    cd "$FAKE_ROOT/solo"
    nmport="$(port_pair)"
    nm gen a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" --mesh m.csv --pps 20 --no-pmtu >/dev/null
    set +e
    out="$(nm agent --mesh m.csv --host a --dir . --duration 1 --bind data 2>&1)"; rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "an agent listening where no peer sends was started"
    assert_contains "$out" "--bind data is 127.0.0.43 here, but the mesh tells peers to reach a at 127.0.0.1"
    # A whole address is taken as it is, as ever.
    nm agent --mesh m.csv --host a --dir . --interval 1 --duration 1 --bind 127.0.0.1 >/dev/null 2>&1 \
        || fail "--bind 127.0.0.1 stopped working"
}

t_summarize_reads_fixtures_without_a_network() {
    # Fixture-driven: this is what catches regressions in the analysis.
    cd "$TEST_TMPDIR"
    mkdir -p reports
    hdr="ts,host,dir,peer,probe,size,target_pps,sent,recv,loss_pct,rtt_min_us,rtt_avg_us,rtt_p50_us,rtt_p99_us,rtt_max_us,jitter_us,path_mtu,mtu_state,agent_cpu_pct,note"
    {
        echo "$hdr"
        echo "100,a,tx,b,udp,64,10,100,99,1.000,200,220,220,400,900,15,9000,confirmed,,"
        echo "100,a,rx,b,udp,,,99,100,,,,,,,,,,,"
    } > reports/a.csv
    {
        echo "$hdr"
        echo "100,b,tx,a,udp,64,10,100,100,0.000,1800,1900,1900,8200,9000,600,1500,blackhole,,"
        echo "100,b,rx,a,udp,,,100,100,,,,,,,,,,,"
    } > reports/b.csv
    out="$(nm summarize --no-collect --reports reports --mesh nonexistent.csv)"
    assert_contains "$out" "BASELINE"
    assert_contains "$out" "WORST PAIRS"
    assert_contains "$out" "ASYMMETRY"
    assert_contains "$out" "BLACKHOLE"
    assert_contains "$out" "WHAT TO DO NEXT"
    # b -> a is the slow direction, so it must be named as the egress side.
    assert_contains "$out" "b -> a is"

    nm summarize --no-collect --reports reports --mesh nonexistent.csv \
        --grid grids >/dev/null
    assert_file_exists grids/asym_grid.csv
    # The asymmetry grid is antisymmetric by construction.
    anti="$("$PY" - <<'EOF'
import csv
rows = list(csv.reader(open("grids/asym_grid.csv")))
hdr = rows[0][1:]
m = {}
for r in rows[1:]:
    for h, v in zip(hdr, r[1:]):
        if v:
            m[(r[0], h)] = float(v)
print("ok" if all(abs(m[(a, b)] + m.get((b, a), 0)) < 1e-6
                  for (a, b) in m if (b, a) in m) else "bad")
EOF
)"
    assert_eq "$anti" "ok"
}

t_clean_run_says_the_network_is_fine() {
    cd "$TEST_TMPDIR"
    mkdir -p reports
    hdr="ts,host,dir,peer,probe,size,target_pps,sent,recv,loss_pct,rtt_min_us,rtt_avg_us,rtt_p50_us,rtt_p99_us,rtt_max_us,jitter_us,path_mtu,mtu_state,agent_cpu_pct,note"
    {
        echo "$hdr"
        echo "100,a,tx,b,udp,64,10,100,100,0.000,90,100,100,140,200,5,9000,confirmed,,"
        echo "100,a,rx,b,udp,,,100,100,,,,,,,,,,,"
    } > reports/a.csv
    out="$(nm summarize --no-collect --reports reports --mesh nonexistent.csv)"
    assert_contains "$out" "the network is not your problem"
    # What to do next names tools that are here (why-slow, netmesh run).
    assert_contains "$out" "why-slow"
    assert_contains "$out" "run --baseline"
}

t_a_p50_that_is_really_the_cards_timer_says_so() {
    # The one setting that can make netmesh's own answer wrong with
    # nothing looking wrong: a card told to wait 200us cannot report a
    # round trip faster than that.
    netmesh_reports "$TEST_TMPDIR/reports" 2000000 210 400 210 400 0 0 200
    out="$(nm summarize --reports "$TEST_TMPDIR/reports" --no-collect \
             --mesh /nonexistent)"
    assert_contains "$out" "MEASUREMENT"
    assert_contains "$out" "coalescing timer"
    assert_contains "$out" "ethtool -C"
}

t_coalescing_well_under_the_measurement_is_not_mentioned() {
    # 10us against a 210us p50 is not what you are measuring, and saying
    # so anyway would be noise on every healthy run.
    netmesh_reports "$TEST_TMPDIR/reports" 2000000 210 400 210 400 0 0 10
    assert_not_contains "$(nm summarize --reports "$TEST_TMPDIR/reports" \
        --no-collect --mesh /nonexistent)" "coalescing timer"
}

t_without_the_setting_the_note_is_absent_not_zero() {
    # Blank means not measured: a report from an agent that could not run
    # ethtool must not read as "coalescing is off".
    netmesh_reports "$TEST_TMPDIR/reports" 2000000 210 400 210 400
    assert_not_contains "$(nm summarize --reports "$TEST_TMPDIR/reports" \
        --no-collect --mesh /nonexistent)" "MEASUREMENT"
}


# --- latency under load ----------------------------------------------------
#
# The measurement neither half of the toolchain had: iperf_orchestrator says
# what the link carried and netmesh says what it costs idle, and until now
# nothing said what the carrying did to the latency.

t_latency_under_load_is_reported_against_the_idle_baseline() {
    netmesh_reports "$TEST_TMPDIR/reports" 2000000 139 210 8400 42100
    out="$(nm summarize --reports "$TEST_TMPDIR/reports" --no-collect \
             --mesh /nonexistent --load-split 2000000)"
    assert_contains "$out" "UNDER LOAD"
    assert_contains "$out" "139us"
    assert_contains "$out" "42.1ms"
    assert_contains "$out" "(200x)"
    assert_contains "$out" "queue in front of the bottleneck"
}

t_a_link_that_held_up_says_so_plainly() {
    # A clean run must not read like breakage: the same rule the rest of
    # the package follows.
    netmesh_reports "$TEST_TMPDIR/reports" 2000000 139 210 145 240
    out="$(nm summarize --reports "$TEST_TMPDIR/reports" --no-collect \
             --mesh /nonexistent --load-split 2000000)"
    assert_contains "$out" "Latency held up under load"
    assert_not_contains "$out" "queue in front of the bottleneck"
}

t_the_bloat_threshold_moves() {
    netmesh_reports "$TEST_TMPDIR/reports" 2000000 100 100 100 300
    # 3x is under the default factor of 4 and over a factor of 2.
    assert_contains "$(nm summarize --reports "$TEST_TMPDIR/reports" \
        --no-collect --mesh /nonexistent --load-split 2000000)" \
        "Latency held up"
    assert_contains "$(nm summarize --reports "$TEST_TMPDIR/reports" \
        --no-collect --mesh /nonexistent --load-split 2000000 \
        --bloat-factor 2)" "rose 3x"
}

t_loss_that_only_appears_under_load_is_its_own_finding() {
    netmesh_reports "$TEST_TMPDIR/reports" 2000000 100 200 110 220 0 4
    out="$(nm summarize --reports "$TEST_TMPDIR/reports" --no-collect \
             --mesh /nonexistent --load-split 2000000)"
    assert_contains "$out" "Loss appeared under load"
    # Short fragment: the finding is wrapped at 76 columns.
    assert_contains "$out" "a queue running out"
}

t_a_split_with_nothing_on_one_side_is_not_a_comparison() {
    # Blank means not measured: a one-sided split must say so rather than
    # report an idle baseline of zero and a huge regression against it.
    netmesh_reports "$TEST_TMPDIR/reports" 2000000 139 210 8400 42100
    out="$(nm summarize --reports "$TEST_TMPDIR/reports" --no-collect \
             --mesh /nonexistent --load-split 1000000)"
    assert_contains "$out" "leaves one side of it empty"
    assert_not_contains "$out" "queue in front of the bottleneck"
}

t_without_a_split_the_report_is_unchanged() {
    netmesh_reports "$TEST_TMPDIR/reports" 2000000 139 210 8400 42100
    out="$(nm summarize --reports "$TEST_TMPDIR/reports" --no-collect \
             --mesh /nonexistent)"
    assert_not_contains "$out" "UNDER LOAD"
}

t_two_pairs_tied_on_asymmetry_do_not_crash() {
    # Ranked lists must never sort on tuples that carry objects.  Two pairs
    # with the same asymmetry delta made the sort fall through to comparing
    # PairStat against PairStat, which has no ordering: summarize died with
    # a TypeError on a report it had already finished measuring.  Rounding
    # p50s to whole microseconds makes the tie ordinary, not exotic.
    cd "$TEST_TMPDIR"
    mkdir -p tied
    hdr="ts,host,dir,peer,probe,size,target_pps,sent,recv,loss_pct,rtt_min_us,rtt_avg_us,rtt_p50_us,rtt_p99_us,rtt_max_us,jitter_us,path_mtu,mtu_state,agent_cpu_pct,note"
    {
        echo "$hdr"
        # a <-> b and c <-> d, both asymmetric by exactly 200us.
        echo "100,a,tx,b,udp,64,10,100,100,0.000,100,100,100,200,200,10,,,,"
        echo "100,b,tx,a,udp,64,10,100,100,0.000,300,300,300,600,600,10,,,,"
        echo "100,c,tx,d,udp,64,10,100,100,0.000,500,500,500,1000,1000,10,,,,"
        echo "100,d,tx,c,udp,64,10,100,100,0.000,700,700,700,1400,1400,10,,,,"
    } > tied/r.csv
    rc=0
    out="$(nm summarize --no-collect --reports tied --mesh /nonexistent 2>&1)" \
        || rc=$?
    assert_status $rc 0
    assert_not_contains "$out" "TypeError"
    assert_contains "$out" "ASYMMETRY"
    # Both tied pairs survive the cut, and the order is stable by name.
    assert_contains "$out" "b -> a is"
    assert_contains "$out" "d -> c is"
}

t_a_reply_ttl_is_recorded_for_every_bucket_not_just_one() {
    # The trap this feature is built around: --flows N gives each bucket
    # its own socket, so reading the TTL off the main socket alone would
    # record it for one probe in N and call that the path.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    nm gen a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" --mesh mt.csv --pps 40 \
        --no-pmtu --flows 3 >/dev/null
    mkdir -p ta tb
    nm agent --mesh mt.csv --host a --dir ta --interval 2 --duration 4 \
        --bind 127.0.0.1 &
    p1=$!
    nm agent --mesh mt.csv --host b --dir tb --interval 2 --duration 4 \
        --bind 127.0.0.1 &
    p2=$!
    wait $p1 $p2
    assert_file_exists ta/report.csv
    check="$("$PY" - <<'EOF'
import csv
agg = buckets = 0
for r in csv.DictReader(open("ta/report.csv")):
    if r["dir"] != "tx" or r["peer"] != "b" or not int(r["recv"] or 0):
        continue
    if r["flow"]:
        buckets += 1 if r["reply_ttl"] else 0
    else:
        agg += 1 if r["reply_ttl"] else 0
# Every bucket that received anything carries a TTL, not just the
# aggregate row above them.
print("agg=%d buckets=%d" % (agg, buckets))
EOF
)"
    assert_contains "$check" "agg="
    assert_not_contains "$check" "buckets=0"
}

t_a_steady_path_reports_no_change() {
    # Loopback never rehashes, so a clean run must not raise the finding.
    # A rule that fires on a path that did not move would make every
    # report untrustworthy in the direction that matters least.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    nm gen a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" --mesh ms.csv --pps 40 \
        --no-pmtu >/dev/null
    mkdir -p sa sb
    nm agent --mesh ms.csv --host a --dir sa --interval 1 --duration 3 \
        --bind 127.0.0.1 &
    p1=$!
    nm agent --mesh ms.csv --host b --dir sb --interval 1 --duration 3 \
        --bind 127.0.0.1 &
    p2=$!
    wait $p1 $p2
    cp sa/report.csv sb/report.csv reports_steady_a.csv 2>/dev/null || true
    mkdir -p rs && cp sa/report.csv rs/a.csv && cp sb/report.csv rs/b.csv
    out="$(nm summarize --no-collect --reports rs --mesh nonexistent.csv)"
    assert_not_contains "$out" "PATH CHANGED"
    # ...and the TTL really was measured, so this is not a pass by absence.
    assert_contains "$(cat rs/a.csv)" ",64,"
}

t_a_moved_route_is_reported_as_a_path_change() {
    # Off a fixture, because an ECMP rehash cannot be arranged on
    # loopback. Both ways of seeing it: the hop count differing between
    # intervals, and the agent counting a change within one.
    cd "$TEST_TMPDIR"
    mkdir -p rc
    hdr="ts,host,dir,peer,probe,size,target_pps,sent,recv,loss_pct,rtt_min_us,rtt_avg_us,rtt_p50_us,rtt_p99_us,rtt_max_us,jitter_us,path_mtu,mtu_state,agent_cpu_pct,note,rx_usecs,flow,reply_ttl,ttl_hops"
    {
        echo "$hdr"
        # between intervals: 58 then 60
        echo "100,a,tx,b,udp,64,10,100,100,0.000,200,220,220,400,900,15,9000,confirmed,,,,,58,0"
        echo "102,a,tx,b,udp,64,10,100,100,0.000,200,220,220,400,900,15,9000,confirmed,,,,,60,0"
    } > rc/a.csv
    {
        echo "$hdr"
        # within one interval: the agent counted two flaps itself
        echo "100,b,tx,a,udp,64,10,100,100,0.000,200,220,220,400,900,15,9000,confirmed,,,,,58,2"
    } > rc/b.csv
    out="$(nm summarize --no-collect --reports rc --mesh nonexistent.csv)"
    assert_contains "$out" "PATH CHANGED"
    assert_contains "$out" "a -> b"
    assert_contains "$out" "b -> a"
    # It says what it means: not slower, but two paths in one average.
    assert_contains "$out" "more than one path"
}

t_a_platform_without_the_ttl_is_not_a_clean_path() {
    # Blank means not measured. A report with no TTL column values must
    # not read as "the route held" -- that would be inventing the
    # measurement that was skipped.
    cd "$TEST_TMPDIR"
    mkdir -p rn
    hdr="ts,host,dir,peer,probe,size,target_pps,sent,recv,loss_pct,rtt_min_us,rtt_avg_us,rtt_p50_us,rtt_p99_us,rtt_max_us,jitter_us,path_mtu,mtu_state,agent_cpu_pct,note,rx_usecs,flow,reply_ttl,ttl_hops"
    {
        echo "$hdr"
        echo "100,a,tx,b,udp,64,10,100,100,0.000,200,220,220,400,900,15,9000,confirmed,,,,,,"
        echo "102,a,tx,b,udp,64,10,100,100,0.000,200,220,220,400,900,15,9000,confirmed,,,,,,"
    } > rn/a.csv
    out="$(nm summarize --no-collect --reports rn --mesh nonexistent.csv)"
    assert_not_contains "$out" "PATH CHANGED"
    # The rest of the report still works without it.
    assert_contains "$out" "WHAT TO DO NEXT"
}

t_the_hop_sweep_is_off_unless_asked_for() {
    # It is extra probes on the fabric being measured. A tool that
    # quietly adds traffic to look harder causes what it then reports.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    nm gen a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" --mesh mq.csv --pps 40 \
        --no-pmtu >/dev/null
    assert_contains "$(cat mq.csv)" "hops=0"
    mkdir -p qa qb
    nm agent --mesh mq.csv --host a --dir qa --interval 1 --duration 2 \
        --bind 127.0.0.1 &
    p1=$!
    nm agent --mesh mq.csv --host b --dir qb --interval 1 --duration 2 \
        --bind 127.0.0.1 &
    p2=$!
    wait $p1 $p2
    assert_file_exists qa/report.csv
    assert_not_contains "$(cat qa/report.csv)" ",hop,"
}

t_the_queue_is_placed_at_the_first_hop_that_rose() {
    # The point of the whole feature. A queue forms in front of one
    # interface and every hop past it inherits the wait, so the answer is
    # the FIRST riser -- hop 3 rose further here and is the wrong answer.
    cd "$TEST_TMPDIR"
    mkdir -p qr
    hdr="ts,host,dir,peer,probe,size,target_pps,sent,recv,loss_pct,rtt_min_us,rtt_avg_us,rtt_p50_us,rtt_p99_us,rtt_max_us,jitter_us,path_mtu,mtu_state,agent_cpu_pct,note,rx_usecs,flow,reply_ttl,ttl_hops,hop_ttl,hop_addr"
    {
        echo "$hdr"
        echo "100,a,tx,b,udp,64,10,100,100,0.000,200,220,220,400,900,15,9000,confirmed,,,,,64,0,,"
        echo "100,a,hop,b,udp,,,1,1,,150,150,150,,150,,,,,,,,,,1,10.0.0.1"
        echo "100,a,hop,b,udp,,,1,1,,300,300,300,,300,,,,,,,,,,2,10.0.1.1"
        echo "100,a,hop,b,udp,,,1,1,,450,450,450,,450,,,,,,,,,,3,10.0.2.1"
        echo "200,a,tx,b,udp,64,10,100,100,0.000,900,980,980,2200,4000,80,9000,confirmed,,,,,64,0,,"
        # Two interfaces queue, not one. Hop 2 is the FIRST to rise
        # (4.3x); hop 3 has its own queue on top of the one it inherits
        # and rises FURTHEST (9.9x). Picking the worst would answer hop 3
        # and send someone to the second interface while the first is
        # still filling -- so the fixture has to tell the two apart.
        echo "200,a,hop,b,udp,,,1,1,,160,160,160,,160,,,,,,,,,,1,10.0.0.1"
        echo "200,a,hop,b,udp,,,1,1,,1300,1300,1300,,1300,,,,,,,,,,2,10.0.1.1"
        echo "200,a,hop,b,udp,,,1,1,,4450,4450,4450,,4450,,,,,,,,,,3,10.0.2.1"
        # The row stamped 200 covers 100..200 and so spans the split at
        # 150: it is counted on neither side.  This one is all load.
        echo "300,a,tx,b,udp,64,10,100,100,0.000,900,980,980,2200,4000,80,9000,confirmed,,,,,64,0,,"
        echo "300,a,hop,b,udp,,,1,1,,160,160,160,,160,,,,,,,,,,1,10.0.0.1"
        echo "300,a,hop,b,udp,,,1,1,,1300,1300,1300,,1300,,,,,,,,,,2,10.0.1.1"
        echo "300,a,hop,b,udp,,,1,1,,4450,4450,4450,,4450,,,,,,,,,,3,10.0.2.1"
    } > qr/a.csv
    out="$(nm summarize --no-collect --reports qr --mesh nope.csv --load-split 150)"
    assert_contains "$out" "QUEUE AT HOP"
    assert_contains "$out" "hop 2"
    assert_contains "$out" "10.0.1.1"
    assert_not_contains "$out" "hop 3"
    # And it says why the first riser is the answer.
    assert_contains "$out" "inherits"
}

t_a_hop_that_went_quiet_is_not_called_slow() {
    # A router that stopped answering under load has been shown to stop
    # answering, not to be slow. Naming it would send someone to the
    # wrong interface.
    cd "$TEST_TMPDIR"
    mkdir -p qq
    hdr="ts,host,dir,peer,probe,size,target_pps,sent,recv,loss_pct,rtt_min_us,rtt_avg_us,rtt_p50_us,rtt_p99_us,rtt_max_us,jitter_us,path_mtu,mtu_state,agent_cpu_pct,note,rx_usecs,flow,reply_ttl,ttl_hops,hop_ttl,hop_addr"
    {
        echo "$hdr"
        echo "100,a,tx,b,udp,64,10,100,100,0.000,200,220,220,400,900,15,9000,confirmed,,,,,64,0,,"
        echo "100,a,hop,b,udp,,,1,1,,150,150,150,,150,,,,,,,,,,1,10.0.0.1"
        echo "100,a,hop,b,udp,,,1,1,,300,300,300,,300,,,,,,,,,,2,10.0.1.1"
        echo "200,a,tx,b,udp,64,10,100,100,0.000,900,980,980,2200,4000,80,9000,confirmed,,,,,64,0,,"
        echo "200,a,hop,b,udp,,,1,1,,155,155,155,,155,,,,,,,,,,1,10.0.0.1"
        echo "200,a,hop,b,udp,,,1,0,,,,,,,,,,,,,,,,2,10.0.1.1"
        # As above: 200 spans the split, so the loaded window is 300.
        echo "300,a,tx,b,udp,64,10,100,100,0.000,900,980,980,2200,4000,80,9000,confirmed,,,,,64,0,,"
        echo "300,a,hop,b,udp,,,1,1,,155,155,155,,155,,,,,,,,,,1,10.0.0.1"
        echo "300,a,hop,b,udp,,,1,0,,,,,,,,,,,,,,,,2,10.0.1.1"
    } > qq/a.csv
    out="$(nm summarize --no-collect --reports qq --mesh nope.csv --load-split 150)"
    assert_not_contains "$out" "QUEUE AT HOP"
}

t_flow_buckets_break_the_rate_down_they_do_not_multiply_it() {
    # The one property that matters for trusting these numbers: turning
    # flow spreading on must not put more traffic on the fabric being
    # measured.  The buckets are a breakdown of the same probes.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    nm gen a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" --mesh mf.csv --pps 40 \
        --no-pmtu --flows 4 >/dev/null
    assert_contains "$(cat mf.csv)" "flows=4"
    mkdir -p fa fb
    nm agent --mesh mf.csv --host a --dir fa --interval 2 --duration 4 \
        --bind 127.0.0.1 &
    p1=$!
    nm agent --mesh mf.csv --host b --dir fb --interval 2 --duration 4 \
        --bind 127.0.0.1 &
    p2=$!
    wait $p1 $p2
    assert_file_exists fa/report.csv
    # Four distinct source ports, and each interval's buckets add up to
    # exactly the aggregate row above them -- never to more.
    check="$("$PY" - <<'EOF'
import collections, csv
agg, flows = collections.Counter(), collections.defaultdict(dict)
for r in csv.DictReader(open("fa/report.csv")):
    if r["dir"] != "tx" or r["peer"] != "b":
        continue
    if r["flow"]:
        flows[r["ts"]][r["flow"]] = int(r["sent"])
    else:
        agg[r["ts"]] = int(r["sent"])
ports = set()
for ts in flows:
    ports |= set(flows[ts])
sums_match = all(sum(flows[ts].values()) == agg[ts] for ts in flows)
print("%d %s" % (len(ports), "match" if sums_match else "mismatch"))
EOF
)"
    assert_eq "$check" "4 match"
    # The peer's own rate is untouched: the split is across the buckets.
    assert_contains "$(grep ',tx,b,' fa/report.csv | head -1)" ",udp,64,40,"
}

t_one_slow_flow_is_named_as_a_bundle_member() {
    # A single sick member of a LAG: seven flows fine, one 30x worse.
    # Nothing else in the package can see this, because every other
    # measurement takes one path and hits it or misses it by luck.
    netmesh_flow_reports "$TEST_TMPDIR/reports" 8 7 140 4200 50 3.0
    out="$(nm summarize --reports "$TEST_TMPDIR/reports" --no-collect \
             --mesh /nonexistent)"
    assert_contains "$out" "PATH SPREAD"
    assert_contains "$out" ":40008"
    # Short fragments: the finding is wrapped at 76 columns.
    assert_contains "$out" "5-tuple"
    assert_contains "$out" "bundle"
}

t_flows_that_agree_are_not_a_finding() {
    # Every bucket the same: a single-link path spreads nowhere, and
    # saying so is not the same as reporting a fault.
    netmesh_flow_reports "$TEST_TMPDIR/reports" 8 -1 140 140 50
    out="$(nm summarize --reports "$TEST_TMPDIR/reports" --no-collect \
             --mesh /nonexistent)"
    assert_contains "$out" "PATH SPREAD"
    assert_contains "$out" "agrees:"
    assert_not_contains "$out" "5-tuple"
}

t_the_flow_threshold_moves() {
    # 140us against 266us is 1.9x, which is what two buckets of the same
    # healthy loopback measured on a busy machine: a bucket's p50 rests on
    # a fraction of the samples a pair's does, so this much spread is
    # noise and the default must not call it a finding.
    netmesh_flow_reports "$TEST_TMPDIR/reports" 8 7 140 266 50
    quiet="$(nm summarize --reports "$TEST_TMPDIR/reports" --no-collect \
               --mesh /nonexistent)"
    assert_not_contains "$quiet" "5-tuple"
    loud="$(nm summarize --reports "$TEST_TMPDIR/reports" --no-collect \
              --mesh /nonexistent --flow-factor 1.5)"
    assert_contains "$loud" "5-tuple"
}

t_flows_too_thin_to_compare_are_not_ranked() {
    # Blank means not measured, and so does thin: the rate is split across
    # the buckets, so a short run leaves each one with too few replies to
    # rank.  Saying nothing would read as "the flows agree".
    netmesh_flow_reports "$TEST_TMPDIR/reports" 8 7 140 4200 4
    out="$(nm summarize --reports "$TEST_TMPDIR/reports" --no-collect \
             --mesh /nonexistent)"
    assert_contains "$out" "PATH SPREAD"
    assert_contains "$out" "compared."
    assert_not_contains "$out" "5-tuple"
}

t_a_sick_member_only_under_load_is_a_different_finding() {
    # Composes with --baseline: a member that only misbehaves when the
    # link is busy is congested, not broken, and the two want different
    # things done about them.
    netmesh_flow_reports "$TEST_TMPDIR/reports" 8 7 140 4200 50 0 2000000
    out="$(nm summarize --reports "$TEST_TMPDIR/reports" --no-collect \
             --mesh /nonexistent --load-split 2000000)"
    assert_contains "$out" "PATH SPREAD"
    # Sick in both windows, so it is the member itself, not congestion.
    assert_contains "$out" "faulty"
}

t_without_flows_there_is_no_spread_section() {
    # The feature is opt-in, and a report with no flow rows must look
    # exactly as it did before it existed.
    netmesh_reports "$TEST_TMPDIR/reports" 2000000 139 210 8400 42100
    out="$(nm summarize --reports "$TEST_TMPDIR/reports" --no-collect \
             --mesh /nonexistent)"
    assert_not_contains "$out" "PATH SPREAD"
}


# --- the default route ------------------------------------------------------

# /proc/net/route holds one row per route; a default is destination and
# mask both zero. Written as fixtures rather than read from the box, since
# the runner's own routing table is not something a test can arrange.
write_route() {
    printf 'Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n' \
        > "$TEST_TMPDIR/route"
    for row in "$@"; do printf '%s\n' "$row" >> "$TEST_TMPDIR/route"; done
}

default_iface_of() {
    "$PY" - "$NM" "$TEST_TMPDIR/route" <<'EOF'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("nm", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
sys.stdout.write(str(mod.default_iface(sys.argv[2])))
EOF
}

t_a_downed_default_route_is_not_the_egress() {
    # A decommissioned interface keeps its row. Taking the first zero
    # destination named it, and the coalescing timer read off that card
    # then belonged to a card carrying nothing.
    write_route \
        "eth1	00000000	0102A8C0	0002	0	0	0	00000000	0	0	0" \
        "eth0	00000000	010200C0	0003	0	0	0	00000000	0	0	0"
    assert_eq "$(default_iface_of)" "eth0"
}

t_the_lowest_metric_default_wins() {
    # Two uplinks, both up: the kernel would use the lower metric, so the
    # measurement has to be labelled with that one.
    write_route \
        "wlan0	00000000	010200C0	0003	0	0	600	00000000	0	0	0" \
        "eth0	00000000	010200C0	0003	0	0	100	00000000	0	0	0"
    assert_eq "$(default_iface_of)" "eth0"
}

t_a_point_to_point_default_still_counts() {
    # `default dev tun0` carries no GATEWAY flag. Requiring one would
    # report no egress on exactly the boxes worth naming.
    write_route "tun0	00000000	00000000	0001	0	0	50	00000000	0	0	0"
    assert_eq "$(default_iface_of)" "tun0"
}

t_a_zero_destination_that_is_not_a_default() {
    # Destination zero with a non-zero mask is a route to 0.0.0.0/8, not
    # the default route.
    write_route "eth0	00000000	00000000	0001	0	0	0	000000FF	0	0	0"
    assert_eq "$(default_iface_of)" "None"
}

t_a_port_outside_the_range_is_refused() {
    # int() is happy with -5 and 99999, and the socket error that follows
    # names the port without naming the mesh row it came from.
    cd "$TEST_TMPDIR"
    set +e
    out="$(nm gen 'web01=10.0.0.1:99999' --mesh bad.tsv 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "out of range"
    set +e
    out="$(nm gen 'web01=10.0.0.1:-5' --mesh bad.tsv 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "out of range"
    # ...and a real one still builds a mesh.
    nm gen 'web01=10.0.0.1:2222' 'web02=10.0.0.2' --mesh ok.tsv >/dev/null 2>&1
    assert_contains "$(cat ok.tsv)" "2222"
}

t_a_garbled_config_line_is_refused_here() {
    # The `# key=value` line above the grid is the one thing the whole
    # fleet shares. A typo in it used to reach every agent and kill each
    # one with a traceback in its own log, leaving `status` to report a
    # fleet that would not start -- so it is checked when the mesh is
    # read, on the box of whoever edited it.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    nm gen a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" --mesh m.csv >/dev/null 2>&1
    for bad in "size=big" "hops=xx" "port=abc"; do
        key="${bad%%=*}"
        sed "s/${key}=[^ ]*/${bad}/" m.csv > bad.csv
        set +e
        out="$(nm agent --mesh bad.csv --host a --dir . 2>&1)"; rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "is not a number"
        assert_not_contains "$out" "Traceback"
    done
    # A port that cannot exist is caught the same way.
    sed 's/port=[^ ]*/port=99999/' m.csv > big.csv
    set +e
    out="$(nm agent --mesh big.csv --host a --dir . 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "out of range"
}


t_a_verb_that_could_not_reach_a_host_says_so_in_its_status() {
    # Every one of these already counted the failures and printed
    # "FAILED on N/M hosts" -- and then returned a hardcoded 0, telling a
    # script the opposite of what it had just printed. doctor is the
    # sharpest: it exists to answer "can this fleet be reached?", so
    # `netmesh doctor && netmesh start` ran against a fleet doctor had
    # just called broken.
    install_fake_ssh
    fake_host h1
    fake_host_unreachable h2
    cd "$TEST_TMPDIR"
    nm gen h1=h1 h2=h2 --mesh m.csv --pps 20 --no-pmtu >/dev/null

    for verb in doctor status stop clean logs; do
        set +e
        out="$(nm "$verb" --mesh m.csv --ssh "$FAKE_BIN/ssh" \
                 --scp "$FAKE_BIN/scp" --remote-dir nmdir 2>&1)"
        rc=$?
        set -e
        assert_contains "$out" "FAILED"
        if [ "$rc" -eq 0 ]; then
            _fail "$verb printed FAILED and still exited 0"
        fi
    done
}

t_a_verb_that_reached_every_host_still_exits_zero() {
    # The other half: a fleet that answers must not start failing.
    install_fake_ssh
    for h in h1 h2; do fake_host "$h"; done
    cd "$TEST_TMPDIR"
    nm gen h1=h1 h2=h2 --mesh m.csv --pps 20 --no-pmtu >/dev/null
    for verb in status clean; do
        set +e
        out="$(nm "$verb" --mesh m.csv --ssh "$FAKE_BIN/ssh" \
                 --scp "$FAKE_BIN/scp" --remote-dir nmdir 2>&1)"
        rc=$?
        set -e
        assert_not_contains "$out" "FAILED"
        assert_status $rc 0
    done
}


t_numbers_that_cannot_mean_anything_are_refused() {
    # Both of these reach the whole fleet, which is the argument the
    # CFG_NUMERIC comment already makes about the mesh config line.
    #
    # --pps 0 or less: every cell comes out empty, gen still reports
    # success ("2 ordered pairs, -5 probes/s each"), and every later
    # command refuses the file it wrote, naming empty cells -- true, and
    # not the cause.
    #
    # --interval 0: the agent's report loop has no wait left in it and
    # writes a row per pass. A three-second run produced 247,637 rows and
    # 11.7 MB, which start would have deployed to every host.
    cd "$TEST_TMPDIR"
    # --pps is gen's, and a bad one must not leave a mesh behind.
    for bad in "0" "-5"; do
        set +e
        out="$(nm gen a=1.1.1.1 b=2.2.2.2 --mesh m.csv --pps "$bad" 2>&1)"
        rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "--pps wants a positive number"
        assert_no_file "m.csv"
    done
    nm gen a=127.0.0.1 b=127.0.0.1 --mesh m.csv --pps 20 --no-pmtu >/dev/null
    assert_file_exists "m.csv"

    # --interval is the agent's, and reaches every host via start.
    for bad in "0" "-1"; do
        set +e
        out="$(nm agent --mesh m.csv --host a --dir d --interval "$bad" \
                 --duration 1 2>&1)"
        rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "--interval wants a positive number"
    done

    # A negative duration is not a short run, it is not a run.
    set +e
    out="$(nm agent --mesh m.csv --host a --dir d --interval 1 \
             --duration -5 2>&1)"
    rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "--duration cannot be negative"
}

t_the_report_interval_bounds_what_the_agent_writes() {
    # The measurement behind the case above: one agent, three seconds,
    # loopback. A sane interval writes a handful of rows.
    cd "$TEST_TMPDIR"
    nm gen a=127.0.0.1 b=127.0.0.1 --mesh ok.csv --pps 20 --no-pmtu >/dev/null
    nm agent --mesh ok.csv --host a --dir d1 --interval 1 --duration 3 \
        >/dev/null 2>&1
    rows="$(( $(wc -l < d1/report.csv) - 1 ))"
    # Twelve on this machine; the bound that matters is "not thousands".
    if [ "$rows" -gt 200 ]; then
        _fail "a 3s run at --interval 1 wrote $rows report rows"
    fi
    if [ "$rows" -lt 1 ]; then
        _fail "a 3s run at --interval 1 wrote nothing"
    fi
}


# --- paths: the traceroute verb, and what it concludes ---------------------

# A mesh whose host names are their own addresses, so the fake ssh shim
# finds each host's sandbox: fleet.sh connects to the address.
paths_mesh() {
    install_fake_ssh
    for h in "$@"; do fake_host "$h"; done
    cd "$TEST_TMPDIR"
    local spec=""
    for h in "$@"; do spec="$spec $h=$h"; done
    # shellcheck disable=SC2086  # deliberate: a built host list
    nm gen $spec --mesh m.csv --pps 20 --no-pmtu >/dev/null
}

# Put a fake tracepath on HOST that prints the rest of the arguments.
fake_tracepath() {
    local host="$1"; shift
    mkdir -p "$FAKE_ROOT/$host/bin"
    { echo '#!/bin/sh'
      for line in "$@"; do printf "printf '%%s\\\\n' %s\n" "$(printf '%q' "$line")"; done
    } > "$FAKE_ROOT/$host/bin/tracepath"
    chmod +x "$FAKE_ROOT/$host/bin/tracepath"
}

t_a_trace_is_parsed_into_hops() {
    # tracepath's own shape: a 1?: local-MTU line that is not a hop, an
    # unanswered hop, and a final one that reached.
    paths_mesh h1 h2
    fake_tracepath h1 \
        '1?: [LOCALHOST]                      pmtu 1500' \
        ' 1:  192.168.1.1                      0.123ms' \
        ' 2:  10.0.0.1                         1.500ms' \
        ' 3:  no reply' \
        ' 4:  10.0.0.9                         9.000ms reached'
    PATH="$FAKE_ROOT/h1/bin:$PATH" nm paths --mesh m.csv --pairs h1:h2 \
        --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp" --output out >/dev/null 2>&1
    assert_status $? 0
    got="$(tail -n +2 out/hops.csv)"
    # Four hops; the 1?: line is tracepath's MTU note, not a hop.
    assert_eq "$(printf '%s\n' "$got" | wc -l | tr -d ' ')" "4"
    # ms are recorded as microseconds, and an unanswered hop is a star.
    assert_contains "$got" "h1,h2,1,192.168.1.1,123,,"
    assert_contains "$got" "h1,h2,2,10.0.0.1,1500,,"
    assert_contains "$got" "h1,h2,3,*,,,"
}

t_a_trace_that_could_not_run_is_not_a_route_with_no_hops() {
    # The ssh never landed, so there is no route to report on. It used to
    # come back as "0 hops" with the note "unparsed" and exit 0 -- a fact
    # about the network, and the wrong one.
    paths_mesh h1 h2
    # h2 stops answering after the mesh is built.
    fake_host_unreachable h2
    set +e
    out="$(nm paths --mesh m.csv --pairs h2:h1 --ssh "$FAKE_BIN/ssh" \
             --scp "$FAKE_BIN/scp" --output out2 2>&1)"
    rc=$?
    set -e
    assert_status $rc 1
    assert_contains "$out" "could not run the trace"
    assert_contains "$out" "FAILED to trace"
    assert_contains "$(cat out2/hops.csv)" "could not run the trace"
    assert_not_contains "$(cat out2/hops.csv)" "unparsed"
}

t_two_routes_that_came_back_empty_are_not_a_finding() {
    # Two things nobody could trace compare equal, and "they do not
    # diverge" is a conclusion -- it sends you to look at load on a path
    # that was never traced.
    paths_mesh h1 h2
    fake_host_unreachable h2
    set +e
    out="$(nm paths --mesh m.csv --compare h2:h1,h2:h1 --ssh "$FAKE_BIN/ssh" \
             --scp "$FAKE_BIN/scp" --output out3 2>&1)"
    set -e
    assert_contains "$out" "Nothing to compare"
    assert_not_contains "$out" "do not diverge"
}

t_compare_takes_two_pairs_and_says_so() {
    # The flag's own help says two. A third used to be traced and then
    # dropped without a word.
    paths_mesh h1 h2 h3
    set +e
    out="$(nm paths --mesh m.csv --compare h1:h2,h1:h3,h3:h2 \
             --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp" --output out4 2>&1)"
    rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "--compare takes two pairs"
    # It refused before tracing anything.
    assert_no_file "out4/hops.csv"
}

t_comparing_two_routes_names_where_they_part() {
    paths_mesh h1 h2 h3
    fake_tracepath h1 \
        ' 1:  192.168.1.1                      0.100ms' \
        ' 2:  10.0.0.1                         1.000ms' \
        ' 3:  10.0.0.2                         2.000ms'
    set +e
    out="$(PATH="$FAKE_ROOT/h1/bin:$PATH" nm paths --mesh m.csv \
             --compare h1:h2,h1:h3 --ssh "$FAKE_BIN/ssh" \
             --scp "$FAKE_BIN/scp" --output out5 2>&1)"
    set -e
    assert_contains "$out" "PATH COMPARISON"
    # Both traces come from h1 and are identical, so the finding is that
    # the difference is not topological.
    assert_contains "$out" "do not diverge"
}


# --- the two orchestrating verbs, end to end ------------------------------
#
# check and run are what the README leads with, and neither was exercised
# past its argument parsing: the suite covered the verbs they call rather
# than the calling. Both take --include-self, which makes every host local
# and cuts ssh out entirely -- so these are real agents, real packets, two
# ports on loopback, and no second machine. The ports are this case's
# alone (port_pair), and so is the directory the agents work in: left to
# its default, /var/tmp/netmesh, two runs of this suite on one machine
# deployed into, and cleaned, each other's.

t_check_runs_start_to_clean_and_says_what_it_found() {
    cd "$TEST_TMPDIR"
    set +e
    nmport="$(port_pair)"
    out="$(timeout 120 "$PY" "$NM" check a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" \
             --include-self --for 4 --interval 2 --no-pmtu \
             --remote-dir "$TEST_TMPDIR/rd" 2>&1)"
    rc=$?
    set -e
    assert_status $rc 0
    # It went through the whole lifecycle...
    assert_contains "$out" "agents running"
    assert_contains "$out" "WHAT TO DO NEXT"
    # ...measured both directions of the pair...
    assert_contains "$out" "a            -> b"
    assert_contains "$out" "b            -> a"
    # ...and cleaned up after itself, which is the half that is easy to
    # forget: check makes a temp directory and is meant to leave nothing.
    assert_contains "$out" "clean on 2 hosts"
}

t_run_measures_an_existing_mesh_and_stops_the_agents() {
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    "$PY" "$NM" gen a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" --mesh r.csv \
        --pps 40 --no-pmtu >/dev/null
    set +e
    out="$(timeout 120 "$PY" "$NM" run --mesh r.csv --include-self --for 4 \
             --interval 2 --reports reports \
             --remote-dir "$TEST_TMPDIR/rd" 2>&1)"
    rc=$?
    set -e
    assert_status $rc 0
    assert_contains "$out" "WHAT TO DO NEXT"
    # run leaves the reports where it was told to put them, unlike check.
    assert_file_exists "reports/a.csv"
    assert_file_exists "reports/b.csv"
    # And the agents are stopped, not left probing into the next run.
    assert_contains "$out" "stop on 2 hosts"
}


# --- the span every agent was running ---------------------------------------
#
# `start` and `stop` reach the hosts over ssh, --jobs at a time, and `run
# --for` agents each stop --duration after their own start, so a fleet's
# agents come up and go down seconds apart.  A probe to a peer not yet up,
# or already gone, is counted sent by its sender and never answered -- and
# the peer, not running, writes no row to say it never arrived.  Summed
# over the whole report, those seconds read as forward loss on a network
# that lost nothing.

loss_line() { printf '%s\n' "$1" | grep '^  LOSS'; }

t_agents_that_start_and_stop_apart_are_not_loss() {
    # One agent of three starts one 5 s interval late and stops one early,
    # on a minute that lost nothing.  Counted whole, that read as 5.88%
    # loss overall and 16.67% on each pair into c -- and blamed c's NIC.
    netmesh_fleet_reports "$TEST_TMPDIR/r" a:0:60 b:0:60 c:5:55
    out="$(nm summarize --reports "$TEST_TMPDIR/r" --no-collect \
             --mesh /nonexistent)"
    assert_contains "$(loss_line "$out")" "LOSS       0.00% overall"
    assert_not_contains "$out" "ingress"
    assert_contains "$out" "the network is not your problem"
    # Say what was done to the data.
    assert_contains "$out" "measured while every agent was running"
    assert_contains "$out" "left out: the first 10s, while the agents started"
    assert_contains "$out" "the last 10s, while they stopped"
    json="$(nm summarize --reports "$TEST_TMPDIR/r" --no-collect \
              --mesh /nonexistent --json 2>/dev/null)"
    # With --json, stdout is the JSON and nothing else.
    got="$(printf '%s' "$json" | "$PY" -c '
import json, sys
d = json.load(sys.stdin)
w = d["window"]
print(d["loss_pct"], w["left_out_start_s"], w["left_out_stop_s"])')"
    assert_eq "$got" "0.0 10 10"
}

t_a_host_that_dies_mid_run_still_shows_its_loss() {
    # c stops 30 s before the rest: that is not the fleet stopping, it is a
    # host that died, and the loss to it is the finding.  Only the
    # fleet's own last interval is left out, not c's thirty seconds, and
    # the 20% stays.
    netmesh_fleet_reports "$TEST_TMPDIR/r" a:0:60 b:0:60 c:0:30
    out="$(nm summarize --reports "$TEST_TMPDIR/r" --no-collect \
             --mesh /nonexistent)"
    assert_contains "$(loss_line "$out")" "LOSS       20.00% overall"
    assert_contains "$out" "Every slow pair ends at c"
    assert_contains "$out" "the last 5s, while they stopped"
}

t_a_fleet_started_seconds_apart_splits_no_loss_either_way() {
    # Agents a second or two apart, so every host writes its rows on its
    # own phase.  The receiver's row and the sender's row then describe
    # different seconds, and a window cut across both would book a whole
    # interval of the difference as loss one way or the other.
    netmesh_fleet_reports "$TEST_TMPDIR/r" a:0:60 b:1:61 c:3:63
    out="$(nm summarize --reports "$TEST_TMPDIR/r" --no-collect \
             --mesh /nonexistent)"
    assert_contains "$(loss_line "$out")" \
        "0.00% overall  (0.00% forward, 0.00% on the way back)"
}

t_start_up_loss_is_not_counted_as_idle_loss() {
    # With --baseline the fleet starts inside the idle window, so the
    # seconds before c was up read as 16.67% idle loss on a -> c, and the
    # 2% it really lost under load looked like an improvement.
    netmesh_fleet_reports "$TEST_TMPDIR/r" a:0:60 b:0:60 c:5:60 \
        "loss=a>c:35:60:2"
    out="$(nm summarize --reports "$TEST_TMPDIR/r" --no-collect \
             --mesh /nonexistent --load-split 1700000032)"
    assert_contains "$out" "Loss appeared under load on a -> c"
    assert_contains "$out" "0.00% idle, 2.00%"
}

t_the_loaded_window_is_only_the_load() {
    # The row that straddles the split began idle, and the rows written
    # after the load command ended are idle again; counted as loaded they
    # watered a 20x rise down to 7x.
    netmesh_fleet_reports "$TEST_TMPDIR/r" a:0:60 b:0:60 \
        "p99=a>b:35:45:8000"
    out="$(nm summarize --reports "$TEST_TMPDIR/r" --no-collect \
             --mesh /nonexistent --load-split 1700000032 \
             --load-end 1700000048)"
    assert_contains "$out" "(20x)"
    assert_contains "$out" "rose 20x on a -> b"
    assert_contains "$out" "load ended"
}

t_real_agents_started_apart_read_no_loss() {
    # The same, end to end: real agents over loopback, one started two
    # seconds after the other, so each spends two of its eight seconds
    # probing a peer that is not there.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    nm gen a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" --mesh m.csv --pps 40 \
        --no-pmtu >/dev/null
    mkdir -p da db reports
    nm agent --mesh m.csv --host a --dir da --interval 1 --duration 8 \
        --bind 127.0.0.1 > a.log 2>&1 &
    p1=$!
    # The two seconds are counted from when a says it is probing, not from
    # when it was asked to start: on a loaded machine the interpreter can
    # take seconds to come up, and b would then start beside a, or first.
    wait_for_file a.log "a: probing" || { cat a.log; kill "$p1" 2>/dev/null; return 1; }
    sleep 2
    nm agent --mesh m.csv --host b --dir db --interval 1 --duration 8 \
        --bind 127.0.0.1 > b.log 2>&1 &
    p2=$!
    wait $p1 $p2
    cat a.log b.log
    cp da/report.csv reports/a.csv
    cp db/report.csv reports/b.csv
    out="$(nm summarize --reports reports --no-collect --mesh /nonexistent)"
    assert_contains "$out" "measured while every agent was running"
    got="$(loss_line "$out" | "$PY" -c '
import re, sys
m = re.search(r"([\d.]+)% overall", sys.stdin.read())
print("ok" if m and float(m.group(1)) < 2.0 else "bad: %s" % (m and m.group(1)))')"
    assert_eq "$got" "ok"
}

echo "netmesh"

t_gen_reads_stdin_and_expands_ranges() {
    # `manifest ... | netmesh gen --servers -` was refused
    # ("server list not found: -"), and node[03-04] was read as one host.
    cd "$TEST_TMPDIR"
    printf 'node[01-03]\n# a comment\nweb1 ~vip=10.0.0.9\n' \
        | nm gen --servers - --mesh m.csv --pps 5 >/dev/null
    body="$(cat m.csv)"
    assert_contains "$body" "node02=node02"
    assert_contains "$body" "node03=node03"
    assert_contains "$body" "web1=web1"
    assert_contains "$body" "~vip=10.0.0.9"
    assert_not_contains "$body" "node[01-03]"
    nm gen 'n[1-2]=10.0.0.[1-2]' x --mesh p.csv >/dev/null
    assert_contains "$(cat p.csv)" "n2=10.0.0.2"
    set +e
    out="$(nm gen 'n[1-3]=10.0.0.[1-2]' x --mesh q.csv 2>&1)"; rc=$?
    out2="$(: | nm gen --servers - --mesh r.csv 2>&1)"; rc2=$?
    set -e
    assert_status $rc 2
    # The sentence agree, reachable and dredge refuse it in.
    assert_contains "$out" "gives 3 names and 2 addresses"
    assert_contains "$out" "same count"
    [ "$rc2" -ne 0 ] || fail "an empty stdin list was accepted"
    assert_contains "$out2" "stdin lists no hosts"
}

t_gen_reads_a_host_list_as_the_other_tools_do() {
    # One list has to mean the same hosts whichever tool is handed it.
    cd "$TEST_TMPDIR"
    # rack[a01-a02] carries its letters, as agree and reachable read it.
    nm gen 'rack[a01-a02]' x --mesh a.csv >/dev/null
    assert_contains "$(cat a.csv)" "racka01=racka01,racka02=racka02,x=x"
    # Brackets that do not pair are a typing slip, refused by name.
    for spec in 'n[1-2]=10.0.0.[1-2' 'n[1-2' '~n1-2]'; do
        set +e
        out="$(nm gen "$spec" x --mesh b.csv 2>&1)"; rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "bad brackets in host token '$spec'"
    done
    # Nor is a range read with nothing between its brackets: n[] was a
    # member of the mesh under that name.
    for spec in 'n[]' '~n[]=10.0.0.1'; do
        set +e
        out="$(nm gen "$spec" x --mesh b.csv 2>&1)"; rc=$?
        set -e
        assert_status $rc 2
        assert_contains "$out" "empty brackets in host token '$spec'"
    done
    # The one place gen differs, and says why: a range in the name alone
    # is every name at the one address elsewhere, and here one address
    # is one member of the mesh.
    set +e
    out="$(nm gen 'vip[1-2]=10.20.1.9' x --mesh c.csv 2>&1)"; rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "gives 2 names and 1 address:"
    assert_contains "$out" "one member of the mesh"
    assert_no_file b.csv
    assert_no_file c.csv
}

t_summarize_writes_a_floor_plan_overlay() {
    # netmesh had no floor-plan export; --overlay writes the
    # viewer's results format, every test named netmesh_.
    cd "$TEST_TMPDIR"
    mkdir -p reports
    hdr="ts,host,dir,peer,probe,size,target_pps,sent,recv,loss_pct,rtt_min_us,rtt_avg_us,rtt_p50_us,rtt_p99_us,rtt_max_us,jitter_us,path_mtu,mtu_state,agent_cpu_pct,note"
    {
        echo "$hdr"
        echo "100,a,tx,b,udp,64,10,100,99,1.000,200,220,220,400,900,15,9000,confirmed,,"
        echo "100,a,rx,b,udp,,,99,100,,,,,,,,,,,"
    } > reports/a.csv
    {
        echo "$hdr"
        echo "100,b,tx,a,udp,64,10,100,100,0.000,1800,1900,1900,8200,9000,600,1500,blackhole,,"
        echo "100,b,rx,a,udp,,,100,100,,,,,,,,,,,"
    } > reports/b.csv
    out="$(nm summarize --no-collect --reports reports --mesh nonexistent.csv \
             --overlay o.tsv --overlay-run idle)"
    assert_contains "$out" "overlay written to o.tsv"
    body="$(cat o.tsv)"
    assert_contains "$body" "$(printf '!test\tnetmesh_rtt_p50_out\tunit=us')"
    assert_contains "$body" "$(printf 'netmesh_rtt_p50_out\ta\t220\tpeers=1\trun=idle')"
    assert_contains "$body" "$(printf 'netmesh_rtt_p50_in\ta\t1900')"
    assert_contains "$body" "$(printf 'netmesh_loss_out\ta\t1.00')"
    assert_contains "$body" "$(printf 'netmesh_path_mtu\tb\t1500')"
    assert_contains "$body" "$(printf 'netmesh_peer_rtt_p50\tb\t1900\tpeer=a\trun=idle')"
    # Every sample line names a test the file declares.
    bad="$(awk -F'\t' '/^!test/{d[$2]=1; next} /^#/{next} !($1 in d){print}' o.tsv)"
    assert_eq "$bad" ""
}


# --- what the book found ------------------------------------------

# pair_reports DIR SRC>DST:P50:P99:LOSS ... -- one tx row per pair, and the
# receiver's rx row for it, each pair's numbers as given.  Every host named
# gets a report, so a pair can be healthy, slow or lossy by its own spec.
pair_reports() {
    "$PY" - "$@" <<'EOF'
import csv, io, os, sys
d = sys.argv[1]
FIELDS = ["ts", "host", "dir", "peer", "probe", "size", "target_pps",
          "sent", "recv", "loss_pct", "rtt_min_us", "rtt_avg_us",
          "rtt_p50_us", "rtt_p99_us", "rtt_max_us", "jitter_us",
          "path_mtu", "mtu_state", "agent_cpu_pct", "note"]
rows = {}
for spec in sys.argv[2:]:
    pair, p50, p99, loss = spec.split(":")
    src, dst = pair.split(">")
    sent = 1000
    recv = int(round(sent * (100.0 - float(loss)) / 100.0))
    rows.setdefault(src, []).append({
        "ts": 100, "host": src, "dir": "tx", "peer": dst, "probe": "udp",
        "size": 64, "target_pps": 10, "sent": sent, "recv": recv,
        "loss_pct": "%.3f" % float(loss), "rtt_avg_us": p50,
        "rtt_p50_us": p50, "rtt_p99_us": p99, "rtt_max_us": p99,
        "jitter_us": 10})
    rows.setdefault(dst, []).append({
        "ts": 100, "host": dst, "dir": "rx", "peer": src, "probe": "udp",
        "sent": recv, "recv": recv})
os.makedirs(d, exist_ok=True)
for host, rs in rows.items():
    with io.open(os.path.join(d, host + ".csv"), "w", newline="",
                 encoding="utf-8") as fh:
        w = csv.DictWriter(fh, fieldnames=FIELDS, restval="",
                           lineterminator="\n")
        w.writeheader()
        for r in rs:
            w.writerow(r)
EOF
}

t_check_carries_hops_into_its_mesh() {
    # check built its run config without hops, so `check --hops 8` and
    # NETMESH_HOPS were accepted and changed nothing.  The kept mesh is the
    # run config every agent read.
    cd "$TEST_TMPDIR"
    nm check a=127.0.0.1:5512 b=127.0.0.1:5513 --dry-run --for 1 \
        --hops 4 --keep-mesh flag.csv >/dev/null
    assert_contains "$(grep '^# size=' flag.csv)" "hops=4"
    NETMESH_HOPS=6 nm check a=127.0.0.1:5512 b=127.0.0.1:5513 --dry-run \
        --for 1 --keep-mesh env.csv >/dev/null
    assert_contains "$(grep '^# size=' env.csv)" "hops=6"
}

t_a_dry_run_prints_every_command_and_starts_nothing() {
    # A dry run printed no ssh or scp command for start, check or collect
    # -- they were swallowed as routine output -- and then said "2/2
    # agents running".
    install_fake_ssh
    for h in h1 h2; do fake_host "$h"; done
    cd "$TEST_TMPDIR"
    nm gen h1=h1 h2=h2 --mesh m.csv --pps 20 --no-pmtu >/dev/null
    local fleet=(--mesh m.csv --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp"
                 --remote-dir nmdir --python "$PY")
    out="$(nm start "${fleet[@]}" --dry-run 2>&1)"
    assert_not_contains "$out" "agents running"
    assert_contains "$out" "no agent was started"
    # Per host: the directory claim and the start over ssh, the agent and
    # the mesh over scp.
    assert_eq "$(printf '%s\n' "$out" | grep -c 'h1  DRY-RUN ')" "4"
    assert_eq "$(printf '%s\n' "$out" | grep -c 'DRY-RUN .*scp .*h2:nmdir/')" "2"
    out="$(nm collect "${fleet[@]}" --dry-run 2>&1)"
    assert_contains "$out" "h1  DRY-RUN "
    assert_contains "$out" "h2:nmdir/report.csv"
    out="$(nm check h1=h1 h2=h2 --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp" \
             --remote-dir nmdir --dry-run --for 1 2>&1)"
    assert_not_contains "$out" "agents running"
    assert_not_contains "$out" "no rows"
    # deploy 3 + start 1 + collect 1 + clean 1, on each of two hosts
    assert_eq "$(printf '%s\n' "$out" | grep -c ' DRY-RUN ')" "12"
    out="$(nm run "${fleet[@]}" --dry-run --baseline 5 -- sleep 30 2>&1)"
    assert_contains "$out" "would run, probing all the while: sleep 30"
    assert_eq "$(printf '%s\n' "$out" | grep -c ' DRY-RUN ')" "12"
    out="$(nm doctor "${fleet[@]}" --dry-run 2>&1)"
    assert_contains "$out" "h2  DRY-RUN "
    # And nothing reached a host.
    assert_eq "$(cat "$FAKE_SSH_LOG")" ""
    assert_no_file "$FAKE_ROOT/h1/nmdir"
}

t_doctor_checks_the_remote_dir_it_was_given() {
    # doctor asked whether /var/tmp was writable whatever --remote-dir
    # said, and printed this machine's Python version and the absolute
    # path of this file -- neither of which any answer depends on.
    install_fake_ssh
    for h in h1 h2; do fake_host "$h"; done
    mkdir -p "$FAKE_ROOT/h1/nmdir"
    cd "$TEST_TMPDIR"
    nm gen h1=h1 h2=h2 --mesh m.csv --pps 20 --no-pmtu >/dev/null
    out="$(nm doctor --mesh m.csv --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp" \
             --remote-dir nmdir --python "$PY" 2>&1)"
    assert_contains "$out" "h1  remote-dir=nmdir already there and NOT netmesh's"
    assert_contains "$out" "h2  remote-dir=nmdir can be made"
    assert_not_contains "$out" "/var/tmp"
    # The remote interpreter by its version, the one that will run.
    assert_contains "$out" "h1  python=3."
    assert_not_contains "$out" "$BINNACLE_DIR"
}

t_status_shows_what_the_agent_is_doing() {
    # status prints the pid and the last line of the agent's log, and a
    # healthy agent wrote nothing to its log: "RUNNING pid=4242" and no more.
    install_fake_ssh
    for h in h1 h2; do fake_host "$h"; done
    cd "$TEST_TMPDIR"
    local pa pb
    pa="$(free_port)"; pb="$(free_port)"
    nm gen "h1=h1:$pa" "h2=h2:$pb" --mesh m.csv --pps 20 --no-pmtu >/dev/null
    local fleet=(--mesh m.csv --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp"
                 --remote-dir nmdir)
    set +e
    nm start "${fleet[@]}" --interval 2 --duration 20 --python "$PY" >/dev/null 2>&1
    set -e
    # The agent logs once its sockets are open: wait for that line, however
    # long a slow box takes to write it, then ask.
    wait_for_file "$FAKE_ROOT/h1/nmdir/agent.log" "h1: probing" \
        || { nm stop "${fleet[@]}" >/dev/null 2>&1; return 1; }
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        out="$(nm status "${fleet[@]}" 2>&1)"
        case "$out" in *"h1: probing"*) break ;; esac
        sleep 0.5
    done
    nm stop "${fleet[@]}" >/dev/null 2>&1
    assert_contains "$out" "RUNNING pid="
    assert_contains "$out" "h1: probing 1 peer, a report every 2s, for 20s"
    assert_contains "$(cat "$FAKE_ROOT/h2/nmdir/agent.log")" "h2: stopped after"
}

t_json_is_the_whole_of_stdout() {
    # --json was appended after the human report on stdout, so the output
    # was not JSON.  The report goes to stderr instead.
    cd "$TEST_TMPDIR"
    pair_reports reports 'a>b:220:400:0' 'b>a:1900:8200:0'
    nm summarize --no-collect --reports reports --mesh none.csv --json \
        >out.json 2>err.txt
    "$PY" -c 'import json, sys; d = json.load(open(sys.argv[1])); print(d["pairs"])' \
        out.json >pairs.txt || fail "stdout is not one JSON document"
    assert_eq "$(cat pairs.txt)" "2"
    assert_contains "$(cat err.txt)" "WORST PAIRS"
}

t_worst_pairs_says_how_it_ranks() {
    # The header said "ranked by p99" over p99 + loss x 1e6, so a pair
    # with a 400us p99 and 1% loss sat above one at 40ms with none.
    cd "$TEST_TMPDIR"
    pair_reports reports 'a>b:300:40000:0' 'b>a:200:400:1'
    out="$(nm summarize --no-collect --reports reports --mesh none.csv)"
    assert_contains "$out" "WORST PAIRS (of 2, by loss, then p99)"
    first="$(printf '%s\n' "$out" | grep -A1 'WORST PAIRS' | tail -1)"
    assert_contains "$first" "b            -> a"
}

t_slow_pairs_between_two_groups_name_the_path() {
    # _subnet() returned the host's own name, so no two hosts were ever in
    # one group and this diagnosis could not fire.  Hosts group by the /24
    # of their address in the mesh.
    cd "$TEST_TMPDIR"
    nm gen a1=10.0.1.1 a2=10.0.1.2 b1=10.0.2.1 b2=10.0.2.2 --mesh m.csv \
        >/dev/null
    pair_reports reports \
        'a1>a2:150:300:0' 'a2>a1:150:300:0' 'b1>b2:150:300:0' 'b2>b1:150:300:0' \
        'a1>b1:2000:5000:0' 'a1>b2:2000:5000:0' 'a2>b1:2000:5000:0' \
        'a2>b2:2000:5000:0' 'b1>a1:2000:5000:0' 'b2>a2:2000:5000:0'
    out="$(nm summarize --no-collect --reports reports --mesh m.csv)"
    assert_contains "$out" "cross between 10.0.1.x and 10.0.2.x"
    # Without a mesh there are no addresses to group by, and it says only
    # what it can.
    out="$(nm summarize --no-collect --reports reports --mesh none.csv)"
    assert_contains "$out" "do not share a single source"
}

t_compare_counts_hops_once_and_not_the_destination() {
    # tracepath prints its first hop twice, which read as one hop more than
    # the route has; and two routes to different hosts always differ at
    # the last hop -- the hosts -- which was reported as "the routes
    # diverge there.  That hop is where to look first."
    install_fake_ssh
    for h in 10.9.0.1 10.9.0.2 10.9.0.3 10.9.0.4; do fake_host "$h"; done
    cd "$TEST_TMPDIR"
    nm gen h1=10.9.0.1 h2=10.9.0.2 h3=10.9.0.3 h4=10.9.0.4 --mesh m.csv \
        --pps 20 --no-pmtu >/dev/null
    mkdir -p "$FAKE_ROOT/10.9.0.1/bin"
    # tracepath -n DEST: h2 and h3 by the same routers, h4 by another.
    cat > "$FAKE_ROOT/10.9.0.1/bin/tracepath" <<'SH'
#!/bin/sh
via=10.1.0.1
[ "$2" = 10.9.0.4 ] && via=10.2.0.1
printf '%s\n' ' 1?: [LOCALHOST]                      pmtu 1500' \
    ' 1:  192.168.1.1                      0.300ms' \
    ' 1:  192.168.1.1                      0.250ms' \
    " 2:  $via                         1.000ms" \
    " 3:  $2                         2.000ms reached" \
    '     Resume: pmtu 1500 hops 3 back 3'
SH
    chmod +x "$FAKE_ROOT/10.9.0.1/bin/tracepath"
    local fleet=(--mesh m.csv --ssh "$FAKE_BIN/ssh" --scp "$FAKE_BIN/scp")
    out="$(PATH="$FAKE_ROOT/10.9.0.1/bin:$PATH" nm paths "${fleet[@]}" \
             --compare h1:h2,h1:h3 --output same 2>&1)"
    assert_contains "$out" "h1 -> h2: 3 hops"
    assert_not_contains "$out" "where to look first"
    assert_contains "$out" "do not diverge"
    assert_eq "$(grep -c '^h1,h2,1,' same/hops.csv)" "1"
    # Where they really part, that is still the finding.
    out="$(PATH="$FAKE_ROOT/10.9.0.1/bin:$PATH" nm paths "${fleet[@]}" \
             --compare h1:h2,h1:h4 --output apart 2>&1)"
    assert_contains "$out" "the same up to hop 1 (192.168.1.1)"
    assert_contains "$out" "10.1.0.1 on one, 10.2.0.1 on the other"
    # Two pairs that share neither end have nothing to line up.
    set +e
    out="$(nm paths "${fleet[@]}" --compare h1:h2,h3:h4 --output none 2>&1)"
    rc=$?
    set -e
    assert_status $rc 2
    assert_contains "$out" "share neither"
}

t_what_to_do_next_names_only_tools_that_are_here() {
    # The advice named `mx run` and `iperf_orchestrator.sh`, which are not
    # part of binnacle and are not on the box that reads it.
    cd "$TEST_TMPDIR"
    pair_reports clean 'a>b:100:140:0' 'b>a:100:140:0'
    pair_reports sick 'a>b:2000:9000:0' 'b>a:100:140:0'
    for d in clean sick; do
        out="$(nm summarize --no-collect --reports "$d" --mesh none.csv)"
        assert_not_contains "$out" "mx run"
        assert_not_contains "$out" "iperf"
        assert_contains "$out" "why-slow"
        assert_contains "$out" "run --baseline 20 -- CMD"
    done
}

t_clocks_that_disagree_do_not_make_forward_loss() {
    # Each agent stamps its rows with its own wall clock, and the forward/
    # return split lines the two ends' rows up by those stamps.  One host a
    # minute ahead read as 32% forward loss on a network that lost nothing.
    cd "$TEST_TMPDIR"
    netmesh_fleet_reports reports a:0:120 b:0:120 c:0:120
    "$PY" - reports/c.csv <<'EOF'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
for r in rows:
    r["ts"] = str(int(r["ts"]) + 60)
w = csv.DictWriter(open(sys.argv[1], "w", newline=""),
                   fieldnames=list(rows[0]), lineterminator="\n")
w.writeheader()
w.writerows(rows)
EOF
    out="$(nm summarize --no-collect --reports reports --mesh none.csv)"
    assert_contains "$out" "(0.00% forward, 0.00% on the way back)"
    assert_contains "$out" "No forward/return split for 4 pairs"
    assert_contains "$out" "skew"
}

# the window that leaves out the fleet's start and stop was cut at
# each host's row stamps, compared with every other host's: a host whose
# clock was out had probes cut, or kept, at the wrong place, and that read
# as loss.  The window is placed by the probes' sequence numbers now, so
# the same run gives the same loss figures whatever the clocks say.

# shift_clock REPORT SECONDS [FROM]: every row stamp of one host's report
# moved by SECONDS -- its clock is out -- or only the rows from FROM seconds
# after its first: its clock was stepped mid-run.
shift_clock() {
    "$PY" - "$@" <<'EOF'
import csv, sys
path, off = sys.argv[1], int(sys.argv[2])
at = int(sys.argv[3]) if len(sys.argv) > 3 else None
rows = list(csv.DictReader(open(path)))
t0 = int(rows[0]["ts"])
for r in rows:
    if at is None or int(r["ts"]) - t0 >= at:
        r["ts"] = str(int(r["ts"]) + off)
w = csv.DictWriter(open(path, "w", newline=""), fieldnames=list(rows[0]),
                   lineterminator="\n")
w.writeheader()
w.writerows(rows)
EOF
}

# loss_figures DIR: the loss grid `summarize --grid` writes for the reports
# in DIR, then the loss figures of its --json, one pair to a line.
loss_figures() {
    nm summarize --reports "$1" --no-collect --mesh /nonexistent \
        --grid "$1.grid" >/dev/null 2>&1
    cat "$1.grid/loss_grid.csv"
    nm summarize --reports "$1" --no-collect --mesh /nonexistent --json \
        2>/dev/null | "$PY" -c '
import json, sys
d = json.load(sys.stdin)
print("overall %s" % d["loss_pct"])
for p in sorted(d["detail"], key=lambda p: (p["src"], p["dst"])):
    print(p["src"], p["dst"], p["sent"], p["recv"], p["loss_pct"])'
}

t_a_clock_a_minute_out_moves_no_loss() {
    # One mesh three times: as it ran, with c's clock a minute ahead, and
    # a minute behind.  a -> b lost 2% for a minute, nothing else lost
    # anything.  Cut by the stamps, c ahead read 1.74% on b -> a, and c
    # behind 3.48% on a -> c and c -> a.
    cd "$TEST_TMPDIR"
    for d in same ahead behind; do
        netmesh_fleet_reports "$d" a:0:120 b:2:122 c:4:124 "loss=a>b:30:90:2"
    done
    shift_clock ahead/c.csv 60
    shift_clock behind/c.csv -60
    want="$(loss_figures same)"
    assert_eq "$(loss_figures ahead)" "$want"
    assert_eq "$(loss_figures behind)" "$want"
    # And they are the right figures: 12 of a's probes to b lost, nothing
    # else, over the 23 intervals a ran while b and c were both up.
    assert_contains "$want" "a,,1.043,0.000"
    assert_contains "$want" "b,0.000,,0.000"
    assert_contains "$want" "c,0.000,0.000,"
    assert_contains "$want" "a b 1150 1138"
    # The forward/return split still reads the stamps, and still says so
    # rather than printing what the clocks made up.
    out="$(nm summarize --reports ahead --no-collect --mesh /nonexistent)"
    assert_contains "$out" "No forward/return split for 4 pairs"
    assert_contains "$out" "skew"
    assert_contains "$out" "left out: the first 5s"
}

t_a_clock_a_day_out_moves_no_loss() {
    # There is no limit to how far out a clock may be: a day either way,
    # far longer than the run, is the same run.  Cut by the stamps, c a
    # day out read 9.09% on every pair into it.
    cd "$TEST_TMPDIR"
    for d in same ahead behind; do
        netmesh_fleet_reports "$d" a:0:60 b:0:60 c:5:55
    done
    shift_clock ahead/c.csv 86400
    shift_clock behind/c.csv -86400
    want="$(loss_figures same)"
    assert_contains "$want" "overall 0.0"
    assert_eq "$(loss_figures ahead)" "$want"
    assert_eq "$(loss_figures behind)" "$want"
}

t_a_clock_stepped_mid_run_moves_no_loss() {
    # c's clock steps 90 s back thirty seconds in (an NTP step), or a
    # minute forward fifty seconds in.  Its stamps then disagree with
    # themselves, and the window cut by them read up to 3.48% on pairs
    # that lost nothing.
    cd "$TEST_TMPDIR"
    for d in same back fwd; do
        netmesh_fleet_reports "$d" a:0:120 b:2:122 c:4:124 "loss=a>b:30:90:2"
    done
    shift_clock back/c.csv -90 30
    shift_clock fwd/c.csv 60 50
    want="$(loss_figures same)"
    assert_eq "$(loss_figures back)" "$want"
    assert_eq "$(loss_figures fwd)" "$want"
}

t_a_host_with_nothing_in_the_window_is_named_not_lost() {
    # c starts four seconds late and stops with the rest: none of its 5 s
    # intervals had every agent running.  Its rows are left out, and the
    # summary says so, rather than counting what it saw as loss -- which,
    # with c's clock a day behind, the stamps made 40% on a -> c and b -> c.
    cd "$TEST_TMPDIR"
    netmesh_fleet_reports same a:0:12 b:0:12 c:4:12
    netmesh_fleet_reports behind a:0:12 b:0:12 c:4:12
    shift_clock behind/c.csv -86400
    want="$(loss_figures same)"
    assert_contains "$want" "overall 0.0"
    assert_eq "$(loss_figures behind)" "$want"
    out="$(nm summarize --reports behind --no-collect --mesh /nonexistent)"
    assert_contains "$(loss_line "$out")" "LOSS       0.00% overall"
    assert_contains "$out" "Nothing from c is counted"
    assert_contains "$out" "left out rather than counted as loss"
    got="$(nm summarize --reports behind --no-collect --mesh /nonexistent \
             --json 2>/dev/null | "$PY" -c '
import json, sys
d = json.load(sys.stdin)
w = d["window"]
print(w["placed_by"], w["hosts_left_out"], w["hosts"]["c"], len(d["window_notes"]))')"
    assert_eq "$got" "sequence ['c'] None 1"
}

t_a_run_too_short_to_trim_says_so() {
    # Ten seconds of 5 s intervals with c up for seven: no interval had
    # every agent running, so there is no window, every row is counted --
    # the seconds c was not up among them -- and the summary says so.
    cd "$TEST_TMPDIR"
    netmesh_fleet_reports r a:0:10 b:0:10 c:3:10
    out="$(nm summarize --reports r --no-collect --mesh /nonexistent)"
    assert_contains "$out" "Every row is counted"
    assert_contains "$out" "shorter --interval"
    assert_not_contains "$out" "measured while every agent was running"
    got="$(nm summarize --reports r --no-collect --mesh /nonexistent \
             --json 2>/dev/null | "$PY" -c '
import json, sys
d = json.load(sys.stdin)
print(d["window"], len(d["window_notes"]), d["window_notes"][0][:20])')"
    assert_eq "$got" "None 1 Every row is counted"
}

t_reports_with_no_sequence_numbers_are_cut_by_the_clocks() {
    # An agent older than the sequence columns wrote them: there is
    # nothing to place its host by but its clock.  The window is cut as it
    # always was, and the summary says that a clock that is out moves it.
    cd "$TEST_TMPDIR"
    netmesh_fleet_reports r a:0:60 b:0:60 c:5:55
    for f in r/*.csv; do
        "$PY" - "$f" <<'EOF'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
keep = [k for k in rows[0] if k not in ("seq_min", "seq_max")]
w = csv.DictWriter(open(sys.argv[1], "w", newline=""), fieldnames=keep,
                   extrasaction="ignore", lineterminator="\n")
w.writeheader()
w.writerows(rows)
EOF
    done
    out="$(nm summarize --reports r --no-collect --mesh /nonexistent)"
    assert_contains "$(loss_line "$out")" "LOSS       0.00% overall"
    assert_contains "$out" "left out: the first 10s, while the agents started"
    assert_contains "$out" "placed by each host's clock"
    assert_contains "$out" "\`skew\` checks the"
    got="$(nm summarize --reports r --no-collect --mesh /nonexistent \
             --json 2>/dev/null | "$PY" -c '
import json, sys
print(json.load(sys.stdin)["window"]["placed_by"])')"
    assert_eq "$got" "clock"
}

t_real_agents_a_minute_apart_on_the_clock_read_no_loss() {
    # End to end: two real agents over loopback, b started two seconds
    # after a, run twice -- once as they are, once with b's wall clock a
    # minute ahead (time.time moved under it by a sitecustomize).  Cut by
    # the stamps, the second read 18% loss on a network of one machine.
    cd "$TEST_TMPDIR"
    mkdir -p clock
    printf 'import time\n_wall = time.time\ntime.time = lambda: _wall() + 60\n' \
        > clock/sitecustomize.py
    for run in same ahead; do
        mkdir -p "$run/da" "$run/db" "$run/reports"
        port="$(port_pair)"
        nm gen "a=127.0.0.1:$port" "b=127.0.0.1:$((port + 1))" \
            --mesh "$TEST_TMPDIR/$run/m.csv" --pps 40 --no-pmtu >/dev/null
        nm agent --mesh "$TEST_TMPDIR/$run/m.csv" --host a --dir "$run/da" \
            --interval 1 --duration 8 --bind 127.0.0.1 > "$run/a.log" 2>&1 &
        p1=$!
        # Two seconds after a says it is probing, not after it was asked to.
        wait_for_file "$run/a.log" "a: probing" || { cat "$run/a.log"; kill "$p1" 2>/dev/null; return 1; }
        sleep 2
        if [ "$run" = ahead ]; then
            PYTHONPATH="$TEST_TMPDIR/clock" nm agent \
                --mesh "$TEST_TMPDIR/$run/m.csv" --host b --dir "$run/db" \
                --interval 1 --duration 8 --bind 127.0.0.1 2>/dev/null &
        else
            nm agent --mesh "$TEST_TMPDIR/$run/m.csv" --host b \
                --dir "$run/db" --interval 1 --duration 8 \
                --bind 127.0.0.1 2>/dev/null &
        fi
        p2=$!
        wait $p1 $p2
        cp "$run/da/report.csv" "$run/reports/a.csv"
        cp "$run/db/report.csv" "$run/reports/b.csv"
    done
    # b's clock really was a minute ahead in the second run.
    got="$("$PY" -c '
import csv, sys
first = lambda p: int(next(csv.DictReader(open(p)))["ts"])
print(first(sys.argv[2]) - first(sys.argv[1]) >= 55)' \
        ahead/reports/a.csv ahead/reports/b.csv)"
    assert_eq "$got" "True"
    for run in same ahead; do
        out="$(nm summarize --reports "$run/reports" --no-collect \
                 --mesh /nonexistent --grid "$run/grid")"
        assert_contains "$out" "measured while every agent was running"
        assert_not_contains "$out" "placed by each host's clock"
        got="$("$PY" -c '
import csv, sys
cells = [float(c) for row in list(csv.reader(open(sys.argv[1])))[1:]
         for c in row[1:] if c]
print("ok" if len(cells) == 2 and max(cells) < 2.0 else "bad: %s" % cells)' \
            "$run/grid/loss_grid.csv")"
        assert_eq "$got" "ok"
    done
}

t_a_reader_that_has_gone_is_not_a_traceback() {
    # `netmesh help | head` ended in a BrokenPipeError traceback and
    # status 1.
    out="$(to_a_closed_pipe "$PY" "$NM" help)"
    assert_eq "$out" "status=0"
    out="$(to_a_closed_pipe "$PY" "$NM" --version)"
    assert_eq "$out" "status=0"
    cd "$TEST_TMPDIR"
    out="$(to_a_closed_pipe "$PY" "$NM" gen a=127.0.0.1 b=127.0.0.2 \
             --mesh m.csv)"
    assert_eq "$out" "status=0"
}

t_a_reader_that_leaves_mid_check_still_has_its_hosts_cleaned() {
    # The progress lines go to stdout, so `netmesh check a b | head -3`
    # closes it while the agents are probing.  The next line written was
    # a BrokenPipeError, and the clean that should have followed died of
    # the same one: agents left probing and a directory left on every
    # host.  A reader that has gone stops the verb as a Ctrl-C does, and
    # what was started is tidied all the same.
    cd "$TEST_TMPDIR"
    nmport="$(port_pair)"
    out="$(TMPDIR="$TEST_TMPDIR" env -u PYTHONUNBUFFERED "$PY" - "$PY" "$NM" \
             check a=127.0.0.1:"$nmport" b=127.0.0.1:"$((nmport + 1))" \
             --include-self --for 2 --interval 1 --no-pmtu \
             --remote-dir "$TEST_TMPDIR/rd" <<'EOF'
import os, subprocess, sys

def agents():
    want = (" agent --mesh ", os.environ["TEST_TMPDIR"])
    n = 0
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            with open("/proc/%s/cmdline" % pid, "rb") as f:
                line = f.read().replace(b"\0", b" ").decode("utf-8", "replace")
        except (IOError, OSError):
            continue
        if want[0] in line and want[1] in line and "netmesh.py" in line:
            n += 1
    return n

p = subprocess.Popen(sys.argv[1:], stdout=subprocess.PIPE,
                     stderr=subprocess.PIPE)
seen = False
while True:
    line = p.stdout.readline()
    if not line:
        break
    if b"probing for" in line:
        seen = True
        break
print("probing=%d" % seen)
print("agents_then=%d" % agents())
p.stdout.close()
err = p.stderr.read().decode("utf-8", "replace")
print("rc=%d" % p.wait())
print("left=%d" % agents())
sys.stdout.write(err)
EOF
)"
    assert_contains "$out" "probing=1"
    assert_contains "$out" "rc=0"
    assert_contains "$out" "left=0"
    assert_not_contains "$out" "Traceback"
    assert_not_contains "$out" "BrokenPipeError"
    assert_no_file "$TEST_TMPDIR/rd"
    assert_eq "$(find "$TEST_TMPDIR" -maxdepth 1 -name 'netmesh-*' | wc -l | tr -d ' ')" "0"
}

t_a_server_list_on_stdin_loses_its_byte_order_mark() {
    # `gen --servers -` read a BOM that came down the pipe as part of the
    # first host's name, where a file's was dropped: the mesh was written
    # for a host called <BOM>a, which nothing resolves.
    cd "$TEST_TMPDIR"
    printf '\xef\xbb\xbfa=127.0.0.1\nb=127.0.0.2\n' \
        | nm gen --servers - --mesh m.csv >/dev/null
    assert_status $? 0
    od -An -c m.csv | grep -q "357 273 277" \
        && fail "the BOM is in the mesh"
    assert_contains "$(grep -v '^#' m.csv)" "
a=127.0.0.1,"
    # A byte that is not UTF-8 costs a character, as it does in a file,
    # and not the run.
    out="$(printf 'a=127.0.0.1  # caf\xe9\nb=127.0.0.2\n' \
             | nm gen --servers - --mesh m2.csv 2>&1)"
    assert_status $? 0
    assert_not_contains "$out" "Traceback"
    return 0
}

run_test "cli basics and generated help"       t_cli_basics
run_test "mesh file round trip"                t_mesh_round_trip
run_test "mesh errors name the cell"           t_mesh_errors_name_the_cell
run_test "ping-only cannot originate"          t_ping_only_cannot_originate
run_test "ipv6 refused, not misparsed"         t_ipv6_is_refused_clearly_not_misparsed
run_test "selftest passes on loopback"         t_selftest_passes_on_loopback
run_test "selftest leaves the agents' start out" t_selftest_leaves_the_agents_start_out
run_test "selftest still fails on loss in the run" t_selftest_still_fails_on_loss_while_both_run
run_test "interrupted selftest stops its agents" t_an_interrupted_selftest_stops_its_agents
run_test "terminated selftest stops its agents" t_a_terminated_selftest_stops_its_agents
run_test "terminated check cleans its hosts"   t_a_terminated_check_cleans_its_hosts
run_test "interrupted run stops its command"   t_an_interrupted_run_stops_the_command_it_was_given
run_test "terminated run stops command and agents" t_a_terminated_run_stops_its_command_and_its_agents
run_test "hung-up check cleans its hosts"      t_a_hung_up_check_cleans_its_hosts
run_test "a closed terminal: check still cleans" t_a_closed_terminal_does_not_stop_check_cleaning
run_test "hung-up selftest stops agents, exits 129" t_a_hung_up_selftest_stops_its_agents_and_exits_129
run_test "an ignored hangup stays ignored"     t_a_hangup_that_was_being_ignored_stays_ignored
run_test "interrupted run stops what its command started" t_an_interrupted_run_stops_what_its_command_started
run_test "hung-up run stops command and agents" t_a_hung_up_run_stops_its_command_and_its_agents
run_test "Ctrl-C at a terminal stops the command" t_ctrl_c_at_a_terminal_still_stops_the_command_and_its_children
run_test "a command that ends by itself, as before" t_a_command_that_ends_by_itself_is_reported_as_before
run_test "check stopped while starting cleans" t_a_check_stopped_while_starting_cleans_what_it_deployed
run_test "check terminated while deploying cleans" t_a_check_terminated_while_deploying_cleans_what_it_deployed
run_test "run stopped while starting stops agents" t_a_run_stopped_while_starting_stops_the_agents_it_started
run_test "check with no mesh leaves no temp dir" t_a_check_that_cannot_make_its_mesh_leaves_no_temporary_directory
run_test "clean removes a remote dir it made"  t_clean_removes_a_remote_dir_it_made_for_local_hosts
run_test "help gives the exit statuses"        t_help_gives_the_exit_statuses
run_test "agent writes documented columns"     t_agent_writes_documented_columns
run_test "hostname mesh measures, not 100% loss" t_hostname_addresses_measure_not_100pc_loss
run_test "unresolvable peer is a note"         t_an_unresolvable_peer_is_a_note_not_silence
run_test "dead peer leaves rtt blank not 0"    t_loss_columns_go_blank_not_zero_when_peer_dies
run_test "fleet lifecycle through fake ssh"    t_fleet_lifecycle_through_fake_ssh
run_test "stopping one mesh leaves another"  t_stopping_one_mesh_leaves_another_running
run_test "stopping a mesh with no agent left spares another" t_stopping_a_mesh_whose_agents_have_gone_leaves_another_running
run_test "--bind names a NIC on every host"    t_bind_names_a_nic_on_every_host
run_test "--bind matching nothing starts nothing" t_bind_that_matches_nothing_starts_nothing
run_test "a hand-run agent bound wrong is refused" t_hand_run_agent_bound_where_peers_do_not_send_is_refused
run_test "an unreachable host reaches the rc"  t_a_verb_that_could_not_reach_a_host_says_so_in_its_status
run_test "a reachable fleet still exits zero"  t_a_verb_that_reached_every_host_still_exits_zero
run_test "impossible numbers are refused"      t_numbers_that_cannot_mean_anything_are_refused
run_test "the report interval bounds output"   t_the_report_interval_bounds_what_the_agent_writes
run_test "a trace is parsed into hops"         t_a_trace_is_parsed_into_hops
run_test "a trace that could not run says so"  t_a_trace_that_could_not_run_is_not_a_route_with_no_hops
run_test "two empty routes are not a finding"  t_two_routes_that_came_back_empty_are_not_a_finding
run_test "--compare takes two pairs"           t_compare_takes_two_pairs_and_says_so
run_test "comparing names where they part"     t_comparing_two_routes_names_where_they_part
run_test "check runs start to clean"           t_check_runs_start_to_clean_and_says_what_it_found
run_test "run measures and stops the agents"   t_run_measures_an_existing_mesh_and_stops_the_agents
run_test "summarize runs from fixtures"        t_summarize_reads_fixtures_without_a_network
run_test "clean run says so plainly"           t_clean_run_says_the_network_is_fine
run_test "latency under load vs the baseline"   t_latency_under_load_is_reported_against_the_idle_baseline
run_test "a link that held up says so"         t_a_link_that_held_up_says_so_plainly
run_test "the bloat threshold moves"           t_the_bloat_threshold_moves
run_test "load-only loss is its own finding"   t_loss_that_only_appears_under_load_is_its_own_finding
run_test "a one-sided split is not compared"   t_a_split_with_nothing_on_one_side_is_not_a_comparison
run_test "without a split nothing changes"     t_without_a_split_the_report_is_unchanged
run_test "a p50 that is really the timer"      t_a_p50_that_is_really_the_cards_timer_says_so
run_test "small coalescing is not mentioned"   t_coalescing_well_under_the_measurement_is_not_mentioned
run_test "no setting means absent, not zero"   t_without_the_setting_the_note_is_absent_not_zero
run_test "tied asymmetry does not crash"     t_two_pairs_tied_on_asymmetry_do_not_crash
run_test "the hop sweep is opt-in"             t_the_hop_sweep_is_off_unless_asked_for
run_test "queue placed at the first riser"     t_the_queue_is_placed_at_the_first_hop_that_rose
run_test "a quiet hop is not called slow"      t_a_hop_that_went_quiet_is_not_called_slow
run_test "reply ttl on every bucket"           t_a_reply_ttl_is_recorded_for_every_bucket_not_just_one
run_test "a steady path is not a finding"      t_a_steady_path_reports_no_change
run_test "a moved route is a path change"      t_a_moved_route_is_reported_as_a_path_change
run_test "no ttl is not a clean path"          t_a_platform_without_the_ttl_is_not_a_clean_path
run_test "flow buckets split, not multiply"    t_flow_buckets_break_the_rate_down_they_do_not_multiply_it
run_test "one slow flow names the member"      t_one_slow_flow_is_named_as_a_bundle_member
run_test "flows that agree are not a finding"  t_flows_that_agree_are_not_a_finding
run_test "the flow threshold moves"            t_the_flow_threshold_moves
run_test "thin flows are not ranked"           t_flows_too_thin_to_compare_are_not_ranked
run_test "sick only under load differs"        t_a_sick_member_only_under_load_is_a_different_finding
run_test "without flows, no spread section"    t_without_flows_there_is_no_spread_section
run_test "a peer on another address measures"  t_a_peer_answering_from_another_address_is_measured
run_test "path mtu converges on that peer"     t_path_mtu_converges_to_a_peer_on_another_address
run_test "a downed default is not egress"      t_a_downed_default_route_is_not_the_egress
run_test "the lowest metric default wins"      t_the_lowest_metric_default_wins
run_test "a point-to-point default counts"     t_a_point_to_point_default_still_counts
run_test "zero dest with a mask is not it"     t_a_zero_destination_that_is_not_a_default
run_test "a bad port is refused"               t_a_port_outside_the_range_is_refused
run_test "a garbled config line is refused"    t_a_garbled_config_line_is_refused_here
run_test "agents started apart are not loss"   t_agents_that_start_and_stop_apart_are_not_loss
run_test "a host that died keeps its loss"     t_a_host_that_dies_mid_run_still_shows_its_loss
run_test "phase-shifted agents split cleanly"  t_a_fleet_started_seconds_apart_splits_no_loss_either_way
run_test "start-up loss is not idle loss"      t_start_up_loss_is_not_counted_as_idle_loss
run_test "the loaded window is only the load"  t_the_loaded_window_is_only_the_load
run_test "real agents started apart, no loss"  t_real_agents_started_apart_read_no_loss
run_test "gen reads stdin, expands ranges"   t_gen_reads_stdin_and_expands_ranges
run_test "gen reads a list as the others do" t_gen_reads_a_host_list_as_the_other_tools_do
run_test "summarize writes an overlay"       t_summarize_writes_a_floor_plan_overlay
run_test "check carries --hops"                t_check_carries_hops_into_its_mesh
run_test "a dry run prints every command"     t_a_dry_run_prints_every_command_and_starts_nothing
run_test "doctor checks the --remote-dir"     t_doctor_checks_the_remote_dir_it_was_given
run_test "status shows what the agent does"   t_status_shows_what_the_agent_is_doing
run_test "--json is the whole of stdout"      t_json_is_the_whole_of_stdout
run_test "worst pairs says how it ranks"      t_worst_pairs_says_how_it_ranks
run_test "slow pairs between two groups"      t_slow_pairs_between_two_groups_name_the_path
run_test "compare counts hops once"           t_compare_counts_hops_once_and_not_the_destination
run_test "next steps name tools that are here" t_what_to_do_next_names_only_tools_that_are_here
run_test "disagreeing clocks are not loss"    t_clocks_that_disagree_do_not_make_forward_loss
run_test "a clock a minute out moves no loss"  t_a_clock_a_minute_out_moves_no_loss
run_test "a clock a day out moves no loss"     t_a_clock_a_day_out_moves_no_loss
run_test "a clock stepped mid-run, no loss"    t_a_clock_stepped_mid_run_moves_no_loss
run_test "a host left out is named, not lost"  t_a_host_with_nothing_in_the_window_is_named_not_lost
run_test "a run too short to trim says so"     t_a_run_too_short_to_trim_says_so
run_test "old reports are cut by the clocks"   t_reports_with_no_sequence_numbers_are_cut_by_the_clocks
run_test "real agents, a clock out, no loss"   t_real_agents_a_minute_apart_on_the_clock_read_no_loss
run_test "a reader that has gone is no traceback" t_a_reader_that_has_gone_is_not_a_traceback
run_test "a reader gone mid-check: hosts cleaned" t_a_reader_that_leaves_mid_check_still_has_its_hosts_cleaned
run_test "a BOM on stdin is not a host's name"    t_a_server_list_on_stdin_loses_its_byte_order_mark
finish
