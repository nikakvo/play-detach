#!/bin/sh
# Play Detach - tests. Dependency-free POSIX sh: sh tests/run.sh
#
# Runs the declared syntax checks and drives the real module scripts (the
# play-detach command, service.sh, customize.sh) with stub Android commands
# on PATH and a fake data folder (PD_DATA_DIR, PD_STORAGE, PD_TERMUX_BIN).
# Checks that need bash, node, python3 or c++ are skipped when the tool
# is missing. Not part of the module zip (build.sh packs module/ only).
#
#   TMPDIR         where the scratch folder is made (default /tmp)
#   PD_TEST_STUBS  folder for the stub commands (default: inside the scratch folder)
#   PD_TEST_KEEP   set to keep the scratch folder for a look afterwards

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SH=${SH:-sh}
export LC_ALL=C
unset PD_BB PD_DATA_DIR PD_STORAGE PD_TERMUX_BIN

WORK=$(mktemp -d "${TMPDIR:-/tmp}/play-detach-test.XXXXXX") || exit 2
STUBS=${PD_TEST_STUBS:-$WORK/stubs}
mkdir -p "$STUBS" || exit 2
[ -n "$PD_TEST_KEEP" ] || trap 'rm -rf "$WORK"' EXIT
trap 'exit 1' INT TERM HUP

pass=0
fail=0
skip=0
ok() {
    pass=$((pass + 1))
    echo "ok   $1"
}
no() {
    fail=$((fail + 1))
    echo "FAIL $1"
}
skipped() {
    skip=$((skip + 1))
    echo "skip $1"
}
check() {
    name=$1
    shift
    if "$@"; then ok "$name"; else no "$name"; fi
}
have() { command -v "$1" >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
# Declared checks
# ---------------------------------------------------------------------------

for f in module/play-detach module/customize.sh module/post-fs-data.sh module/service.sh \
    module/uninstall.sh module/META-INF/com/google/android/update-binary; do
    check "sh -n $f" "$SH" -n "$ROOT/$f"
done
if have bash; then check "bash -n build.sh" bash -n "$ROOT/build.sh"; else skipped "bash -n build.sh (no bash)"; fi
for f in "$ROOT"/module/webroot/*.js; do
    if have node; then check "node --check ${f#"$ROOT"/}" node --check "$f"; else skipped "node --check ${f#"$ROOT"/} (no node)"; fi
done
if have python3; then
    check "json update.json" python3 -I -c 'import json,sys;json.load(open(sys.argv[1]))' "$ROOT/update.json"
else
    skipped "json check (no python3)"
fi

# ---------------------------------------------------------------------------
# Stub Android commands. Each call is logged to $WORK/calls.log.
# ---------------------------------------------------------------------------

stub() {
    {
        echo '#!/bin/sh'
        echo "echo \"$1 \$*\" >>\"$WORK/calls.log\""
        cat
    } >"$STUBS/$1"
    chmod 755 "$STUBS/$1"
}
stub id <<'EOF'
[ "$1" = -u ] && echo 0 || echo "uid=0(root) gid=0(root)"
EOF
for c in am cmd su magisk settings logcat getevent; do stub "$c" </dev/null; done
stub pidof <<'EOF'
exit 1
EOF
stub getprop <<'EOF'
[ "$1" = sys.boot_completed ] && echo 1
exit 0
EOF
stub dumpsys <<'EOF'
echo "    versionCode=84021 minSdk=29 targetSdk=35"
echo "    versionName=44.1.20-31"
EOF
# pm list packages -3 -i prints the lines of $PD_TEST_PM
# (PD_TEST_PM_FAIL: then it exits 1, as a pm cut off after part of its list)
stub pm <<'EOF'
[ -f "$PD_TEST_PM" ] && cat "$PD_TEST_PM"
[ -z "$PD_TEST_PM_FAIL" ] || exit 1
exit 0
EOF
# busybox --list / busybox inotifyd for service.sh: one /data/app event, then
# a harmless event every second while the fake module folder exists
stub busybox <<'EOF'
case "$1" in
    --list) echo inotifyd ;;
    inotifyd)
        # PD_TEST_INOTIFYD_DIES: an inotifyd that exits at once (no events)
        if [ -n "$PD_TEST_INOTIFYD_DIES" ]; then
            echo start >>"$PD_TEST_INOTIFYD_DIES"
            exit 1
        fi
        d=${4%:*}
        printf 'n\t/data/app\tcom.example.app\n'
        i=0
        while [ -d "$PD_TEST_MOD" ] && [ $i -lt 60 ]; do
            sleep 1
            printf 'y\t%s\tother\n' "$d"
            i=$((i + 1))
        done
        ;;
    *) exit 1 ;;
esac
EOF

# rm, rmdir and sort that can stop at a chosen moment, to stage a race:
# while <flag>.wait exists they wait (at most 30 s) after writing their pid
# to <flag>.reached. rm stops only for the path in PD_TEST_RM_BLOCK (flag
# PD_TEST_RM_FLAG), rmdir only for PD_TEST_RMDIR_BLOCK (PD_TEST_RMDIR_FLAG),
# sort only when PD_TEST_SORT_FLAG is set.
REAL_RM=$(command -v rm)
REAL_RMDIR=$(command -v rmdir)
REAL_SORT=$(command -v sort)
hold() { printf 'echo $$ >"$1.reached"; i=0; while [ -e "$1.wait" ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done\n'; }
{
    echo '#!/bin/sh'
    echo 'if [ -n "$PD_TEST_RM_BLOCK" ]; then for a; do [ "$a" = "$PD_TEST_RM_BLOCK" ] && {'
    hold | sed 's/\$1/$PD_TEST_RM_FLAG/g'
    echo 'break; }; done; fi'
    # PD_TEST_RM_REPLANT: after removing that path (or its name), a link to
    # PD_TEST_RM_LINK is put there again, as a racing owner of the folder could
    echo 'if [ -n "$PD_TEST_RM_REPLANT" ]; then for a; do if [ "$a" = "$PD_TEST_RM_REPLANT" ] || [ "$a" = "${PD_TEST_RM_REPLANT##*/}" ]; then'
    echo "    $REAL_RM \"\$@\"; ln -s \"\$PD_TEST_RM_LINK\" \"\$PD_TEST_RM_REPLANT\"; exit 0"
    echo 'fi; done; fi'
    echo "exec $REAL_RM \"\$@\""
} >"$STUBS/rm"
{
    echo '#!/bin/sh'
    echo 'if [ -n "$PD_TEST_RMDIR_BLOCK" ]; then for a; do [ "$a" = "$PD_TEST_RMDIR_BLOCK" ] && {'
    hold | sed 's/\$1/$PD_TEST_RMDIR_FLAG/g'
    echo 'break; }; done; fi'
    echo "exec $REAL_RMDIR \"\$@\""
} >"$STUBS/rmdir"
# mkdir that, once the installer's staging folder is made, moves it to
# PD_TEST_MKDIR_TO and leaves a link to it, as a racing owner of the folder could
REAL_MKDIR=$(command -v mkdir)
cat >"$STUBS/mkdir" <<EOF
#!/bin/sh
if [ -n "\$PD_TEST_MKDIR_TO" ]; then
    for a; do case "\${a##*/}" in .play-detach-install.*)
        $REAL_MKDIR "\$@" && $(command -v mv) "\$a" "\$PD_TEST_MKDIR_TO" && ln -s "\$PD_TEST_MKDIR_TO" "\$a"; exit; esac; done
fi
# PD_TEST_STAGE_TO: the same for the shared-storage staging folders
if [ -n "\$PD_TEST_STAGE_TO" ]; then
    for a; do case "\${a##*/}" in .play-detach-backup.* | .play-detach-folder.*)
        $REAL_MKDIR "\$@" && $(command -v mv) "\$a" "\$PD_TEST_STAGE_TO" && ln -s "\$PD_TEST_STAGE_TO" "\$a"; exit; esac; done
fi
# PD_TEST_STAGE_UID: the backup staging folder is made owned by that uid
if [ -n "\$PD_TEST_STAGE_UID" ]; then
    for a; do case "\${a##*/}" in .play-detach-backup.*)
        $REAL_MKDIR "\$@" && chown "\$PD_TEST_STAGE_UID" "\$a"; exit; esac; done
fi
# PD_TEST_MKDIR_FLAG: once the backup staging folder or the list lock is
# made, waits (hold)
if [ -n "\$PD_TEST_MKDIR_FLAG" ]; then
    for a; do case "\${a##*/}" in .play-detach-backup.* | list.lock)
        $REAL_MKDIR "\$@" || exit
        echo \$\$ >"\$PD_TEST_MKDIR_FLAG.reached"; i=0; while [ -e "\$PD_TEST_MKDIR_FLAG.wait" ] && [ \$i -lt 300 ]; do sleep 0.1; i=\$((i + 1)); done
        exit 0; esac; done
fi
exec $REAL_MKDIR "\$@"
EOF
chmod 755 "$STUBS/mkdir"
# chmod that swaps the file PD_TEST_CHMOD_SWAP for a link to
# PD_TEST_CHMOD_TO right before changing its mode
REAL_CHMOD=$(command -v chmod)
cat >"$STUBS/chmod" <<EOF
#!/bin/sh
if [ -n "\$PD_TEST_CHMOD_SWAP" ]; then
    for a; do [ "\$a" = "\$PD_TEST_CHMOD_SWAP" ] && $REAL_RM -rf "\$a" && ln -s "\$PD_TEST_CHMOD_TO" "\$a"; done
fi
exec $REAL_CHMOD "\$@"
EOF
{
    echo '#!/bin/sh'
    # PD_TEST_SORT_FAIL: a sort that fails (killed, no memory) with no output
    echo '[ -n "$PD_TEST_SORT_FAIL" ] && { cat >/dev/null; exit 1; }'
    echo 'if [ -n "$PD_TEST_SORT_FLAG" ]; then'
    hold | sed 's/\$1/$PD_TEST_SORT_FLAG/g'
    echo 'fi'
    echo "exec $REAL_SORT \"\$@\""
} >"$STUBS/sort"
# mv that, with PD_TEST_MV_LOG set, logs the full real path of its source
# (the folder it is in with links resolved)
REAL_MV=$(command -v mv)
cat >"$STUBS/mv" <<EOF
#!/bin/sh
if [ -n "\$PD_TEST_MV_LOG" ]; then
    src= prev=
    for a; do src=\$prev; prev=\$a; done
    case "\$src" in /*) ;; *) src="\$(pwd -P)/\$src" ;; esac
    src="\$(cd -P "\${src%/*}" 2>/dev/null && pwd -P)/\${src##*/}"
    echo "\$src" >>"\$PD_TEST_MV_LOG"
fi
# PD_TEST_MV_FLAG: waits like the rm, rmdir and sort above (hold)
if [ -n "\$PD_TEST_MV_FLAG" ]; then
    echo \$\$ >"\$PD_TEST_MV_FLAG.reached"; i=0; while [ -e "\$PD_TEST_MV_FLAG.wait" ] && [ \$i -lt 300 ]; do sleep 0.1; i=\$((i + 1)); done
fi
exec $REAL_MV "\$@"
EOF
chmod 755 "$STUBS/rm" "$STUBS/rmdir" "$STUBS/sort" "$STUBS/chmod" "$STUBS/mv"

# failing <folder> <command> [first argument [status]]: $STUBS/<folder>/<command>
# ends at once with status 1 (or the one given; grep: 2) and no output (a
# killed or broken stage of a pipe), for every call or only for calls with
# that first argument; other calls run the real command. Put the folder on
# PATH for one command: PATH="$STUBS/<folder>:$PATH" pd ...
failing() {
    mkdir -p "$STUBS/$1"
    printf '#!/bin/sh\nif [ -z "%s" ] || [ "$1" = "%s" ]; then exit %s; fi\nexec %s "$@"\n' \
        "$3" "$3" "${4:-1}" "$(command -v "$2")" >"$STUBS/$1/$2"
    "$REAL_CHMOD" 755 "$STUBS/$1/$2"
}

# A fresh fake phone for one test case
fresh() {
    C=$WORK/case
    rm -rf "$C"
    mkdir -p "$C/data" "$C/storage/Download" "$C/storage/Play-Detach"
    : >"$WORK/calls.log"
    PD_DATA_DIR=$C/data
    PD_STORAGE=$C/storage
    PD_TEST_PM=$C/pm.txt
    export PD_DATA_DIR PD_STORAGE PD_TEST_PM
}

# Runs the play-detach command; output in $C/out, error output in $C/err
pd() {
    PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" "$@" >"$C/out" 2>"$C/err"
}
list_is() {
    [ "$(cat "$PD_DATA_DIR/detach.list" 2>/dev/null)" = "$1" ]
}
out_has() { grep -qF -- "$1" "$C/out"; }
err_has() { grep -qF -- "$1" "$C/err"; }
not() { ! "$@"; }

# service.sh with an inotifyd that exits at once: the watcher must still
# scan (it falls back to the 3 s check). Started here and checked at the end,
# because its first wait is the 30 s boot delay.
DEAD=$WORK/dead
mkdir -p "$DEAD/mod" "$DEAD/data"
cp "$ROOT/module/service.sh" "$DEAD/mod/service.sh"
printf '#!/bin/sh\necho "$1" >>"%s"\n' "$DEAD/cli.log" >"$DEAD/mod/play-detach"
chmod 755 "$DEAD/mod/play-detach"
PATH="$STUBS:$PATH" PD_DATA_DIR=$DEAD/data PD_TEST_INOTIFYD_DIES=$DEAD/starts PD_TEST_MOD=$DEAD/mod \
    "$SH" "$DEAD/mod/service.sh" </dev/null >/dev/null 2>&1
DEAD_START=$(date +%s)

# ---------------------------------------------------------------------------
# play-detach command
# ---------------------------------------------------------------------------

fresh
pd history
check "history: no history yet is not an error" [ $? = 0 ]
check "history: no history yet prints nothing" [ ! -s "$C/out" ]
pd add com.example.two com.example.app
check "add: exit 0" [ $? = 0 ]
check "add: list sorted" list_is "com.example.app
com.example.two"
check "add: list mode 600" [ "$(stat -c %a "$PD_DATA_DIR/detach.list")" = 600 ]
check "add: history logged" [ "$(grep -c ' detach user com.example.' "$PD_DATA_DIR/history.log")" = 2 ]
check "add: Play Store restarted" grep -q '^am force-stop com.android.vending' "$WORK/calls.log"
check "add: automatic backup" [ -s "$PD_STORAGE/Play-Detach/play-detach-auto.txt" ]
pd list
check "list: prints the list" [ "$(cat "$C/out")" = "com.example.app
com.example.two" ]

for bad in "../x" "com.example;touch $C/pwned" ".com.example" "com..example" "com example" ""; do
    pd add "$bad"
    check "add rejects '$bad'" [ $? = 1 ]
done
check "add: rejected names leave the list" list_is "com.example.app
com.example.two"
check "add: no command ran from a name" [ ! -e "$C/pwned" ]

pd remove com.example.two
check "remove: exit 0" [ $? = 0 ]
check "remove: list" list_is "com.example.app"
check "remove: history" grep -q ' reattach user com.example.two$' "$PD_DATA_DIR/history.log"
pd set com.example.b com.example.a
check "set: replaces the list" list_is "com.example.a
com.example.b"
pd clear
check "clear: empty list" list_is ""
check "clear: automatic backup kept" grep -qx com.example.b "$PD_STORAGE/Play-Detach/play-detach-auto.txt"
pd history 3
check "history: last lines" [ "$(wc -l <"$C/out")" = 3 ]
pd frobnicate
check "unknown command: exit 1" [ $? = 1 ]

# Two commands waiting on a stale list lock (left by a killed command):
# only one may take it over. B stops right before removing the stale lock;
# A takes the lock over and stops while holding it; then B goes on. B must
# not remove A's lock, so neither change is lost.
fresh
L=$PD_DATA_DIR/list.lock
mkdir "$L"
touch -t 200001010000 "$L"
: >"$C/b.wait"
: >"$C/a.wait"
PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_RM_BLOCK=$L PD_TEST_RM_FLAG=$C/b \
    "$SH" "$ROOT/module/play-detach" add com.example.b >"$C/b.out" 2>&1 &
bpid=$!
i=0
while [ ! -e "$C/b.reached" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_SORT_FLAG=$C/a \
    "$SH" "$ROOT/module/play-detach" add com.example.a >"$C/a.out" 2>&1 &
apid=$!
i=0
while [ ! -e "$C/a.reached" ] && [ $i -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
# A that did not take the lock over must not stop later: it may get the
# lock right after B removes the stale one, and B would then wait for it
[ -e "$C/a.reached" ] || "$REAL_RM" -f "$C/a.wait"
"$REAL_RM" -f "$C/b.wait"
wait $bpid
"$REAL_RM" -f "$C/a.wait"
wait $apid
check "stale list lock, two waiters: B stopped before the takeover" [ -e "$C/b.reached" ]
check "stale list lock, two waiters: no change lost" list_is "com.example.a
com.example.b"
check "stale list lock, two waiters: no lock left" [ -z "$(ls -a "$PD_DATA_DIR" | grep '^list\.lock')" ]

# The takeover folder name of older versions (<lock>.takeover) is used by
# nobody now: the next holder of that lock removes a leftover one
fresh
mkdir "$PD_DATA_DIR/list.lock.takeover"
pd add com.example.a
check "old-version takeover folder left: add works" list_is com.example.a
check "old-version takeover folder left: removed by the lock holder" [ ! -e "$PD_DATA_DIR/list.lock.takeover" ]
# A takeover folder of an earlier lock (another inode.time, left by a waiter
# killed while it held it) is removed by the next holder of that lock; the
# one named after the lock held now is kept (a waiter may be using it). The
# holder is stopped in its list change to make that one.
fresh
mkdir -p "$PD_DATA_DIR/list.lock.takeover.1.1700000000/x"
"$REAL_RM" -f "$C/o.reached"
: >"$C/o.wait"
PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_SORT_FLAG=$C/o "$SH" "$ROOT/module/play-detach" add com.example.a >"$C/o.out" 2>&1 &
opid=$!
i=0
while [ ! -e "$C/o.reached" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
own="$PD_DATA_DIR/list.lock.takeover.$(stat -c %i.%Y "$PD_DATA_DIR/list.lock")"
mkdir "$own"
"$REAL_RM" -f "$C/o.wait"
wait "$opid"
check "takeover folders of an earlier lock: add works" sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = com.example.a ]' sh $? "$PD_DATA_DIR/detach.list"
check "takeover folders of an earlier lock: removed by the next holder" [ ! -e "$PD_DATA_DIR/list.lock.takeover.1.1700000000" ]
check "takeover folder of the lock held: kept" [ -d "$own" ]
check "takeover folders: the holder stopped in its change" [ -e "$C/o.reached" ]
"$REAL_RM" -rf "$own"
# A waiter whose takeover folder is removed (with the stale lock) by the
# holder's cleanup right after it made it: it finds the lock gone, takes a
# new one quietly (no rmdir error). The mkdir wrapper does that removal.
fresh
mkdir "$PD_DATA_DIR/list.lock"
touch -t 200001010000 "$PD_DATA_DIR/list.lock"
mkdir -p "$WORK/gonestub"
printf '%s\n' '#!/bin/sh' "$REAL_MKDIR \"\$@\" || exit" \
    "case \"\$1\" in */list.lock.takeover.*) $REAL_RM -rf \"\${1%%.takeover.*}\" \"\$1\"; : >\"$C/gone.reached\" ;; esac" \
    >"$WORK/gonestub/mkdir"
chmod 755 "$WORK/gonestub/mkdir"
PATH="$WORK/gonestub:$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" add com.example.a >"$C/out" 2>"$C/err"
check "takeover folder removed under the waiter: add works" sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = com.example.a ]' sh $? "$PD_DATA_DIR/detach.list"
check "takeover folder removed under the waiter: no error printed" [ ! -s "$C/err" ]
check "takeover folder removed under the waiter: removal done" [ -e "$C/gone.reached" ]

# A command killed while taking a stale lock over leaves its takeover
# behind. Two waiters then: B stops right before it would remove that old
# takeover; A takes the lock over and stops right before removing the stale
# lock; B goes on and stops inside the list change if it gets the lock; then
# A goes on. A takeover must never remove a lock another command holds, so
# neither change is lost. (Each wait below ends early when its stop is
# reached or the command ended.)
fresh
L=$PD_DATA_DIR/list.lock
mkdir "$L"
touch -t 200001010000 "$L"
: >"$C/k.wait"
PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_RM_BLOCK=$L PD_TEST_RM_FLAG=$C/k \
    "$SH" "$ROOT/module/play-detach" add com.example.k >"$C/k.out" 2>&1 &
kpid=$!
i=0
while [ ! -s "$C/k.reached" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
kill -9 "$kpid" "$(cat "$C/k.reached")" 2>/dev/null
wait "$kpid" 2>/dev/null
"$REAL_RM" -f "$C/k.wait"
for g in "$L".takeover*; do [ -e "$g" ] && touch -t 200001010000 "$g"; done
: >"$C/b.wait"
: >"$C/bs.wait"
: >"$C/a.wait"
PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_RMDIR_BLOCK=$L.takeover PD_TEST_RMDIR_FLAG=$C/b PD_TEST_SORT_FLAG=$C/bs \
    "$SH" "$ROOT/module/play-detach" add com.example.b >"$C/b.out" 2>&1 &
bpid=$!
i=0
while [ ! -e "$C/b.reached" ] && [ ! -e "$C/bs.reached" ] && kill -0 "$bpid" 2>/dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_RM_BLOCK=$L PD_TEST_RM_FLAG=$C/a \
    "$SH" "$ROOT/module/play-detach" add com.example.a >"$C/a.out" 2>&1 &
apid=$!
i=0
while [ ! -e "$C/a.reached" ] && kill -0 "$apid" 2>/dev/null && [ $i -lt 20 ]; do sleep 0.1; i=$((i + 1)); done
"$REAL_RM" -f "$C/b.wait"
i=0
while [ ! -e "$C/bs.reached" ] && kill -0 "$bpid" 2>/dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
"$REAL_RM" -f "$C/a.wait"
i=0
while kill -0 "$apid" 2>/dev/null && [ $i -lt 20 ]; do sleep 0.1; i=$((i + 1)); done
"$REAL_RM" -f "$C/bs.wait"
wait $bpid
wait $apid
check "killed takeover, two waiters: no change lost" list_is "com.example.a
com.example.b"
check "killed takeover, two waiters: no lock left" [ -z "$(ls -a "$PD_DATA_DIR" | grep '^list\.lock')" ]

# A command ended by a signal exits non-zero and leaves no lock and no
# temporary file (here: TERM to scan while the sort that feeds seen.list
# is stopped; the shell runs the trap when that pipe has written it)
fresh
printf 'package:com.example.o1  installer=com.example.inst\n' >"$PD_TEST_PM"
: >"$C/t.wait"
PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_SORT_FLAG=$C/t "$SH" "$ROOT/module/play-detach" scan >"$C/t.out" 2>&1 &
tpid=$!
i=0
while [ ! -e "$C/t.reached" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
kill -TERM "$tpid" 2>/dev/null
"$REAL_RM" -f "$C/t.wait"
wait "$tpid"
check "scan ended by a signal: exit not 0" [ $? != 0 ]
check "scan ended by a signal: no lock left" [ -z "$(ls -a "$PD_DATA_DIR" | grep 'lock')" ]
check "scan ended by a signal: no temporary file left" [ -z "$(ls -a "$PD_DATA_DIR" | grep '\.tmp\.')" ]

# The same while scan looks for new apps (its loop splits on newlines
# only): the scan lock is still removed (TERM while grep is stopped)
mkdir -p "$STUBS/hold-grep"
{
    echo '#!/bin/sh'
    echo 'if [ -n "$PD_TEST_GREP_FLAG" ]; then'
    hold | sed 's/\$1/$PD_TEST_GREP_FLAG/g'
    echo 'fi'
    echo "exec $(command -v grep) \"\$@\""
} >"$STUBS/hold-grep/grep"
"$REAL_CHMOD" 755 "$STUBS/hold-grep/grep"
fresh
printf 'package:com.example.o1  installer=com.example.inst\n' >"$PD_TEST_PM"
pd autodetach on
: >"$C/g.wait"
PATH="$STUBS/hold-grep:$STUBS:$PATH" PD_BB=1 PD_TEST_GREP_FLAG=$C/g "$SH" "$ROOT/module/play-detach" scan >"$C/g.out" 2>&1 &
tpid=$!
i=0
while [ ! -e "$C/g.reached" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
kill -TERM "$tpid" 2>/dev/null
"$REAL_RM" -f "$C/g.wait"
wait "$tpid"
check "scan ended by a signal in its app loop: stopped there" [ -e "$C/g.reached" ]
check "scan ended by a signal in its app loop: no scan lock left" [ ! -e "$PD_DATA_DIR/scan.lock" ]
pd scan
check "scan ended by a signal in its app loop: next scan runs" [ $? = 0 ]

# A failed sort must keep the list and seen.list (its status was lost
# behind the cat that checks the write)
fresh
pd add com.example.keep
export PD_TEST_SORT_FAIL=1
pd add com.example.new
check "add, failed sort: exit 1" [ $? = 1 ]
check "add, failed sort: list kept" list_is com.example.keep
printf 'com.example.old\n' >"$PD_DATA_DIR/seen.list"
printf 'package:com.example.new  installer=com.google.android.packageinstaller\n' >"$PD_TEST_PM"
pd scan
unset PD_TEST_SORT_FAIL
check "scan, failed sort: seen.list kept" [ "$(cat "$PD_DATA_DIR/seen.list")" = com.example.old ]
# A list or backup file that cannot be read (tr or sed fails) is never taken
# as an empty one: nothing is changed and the command fails
failing fail-tr tr
failing fail-readsed sed -e
for f in fail-tr fail-readsed; do
    fresh
    pd add com.example.a com.example.b
    pd backup "$PD_STORAGE/Download/b.txt"
    printf 'com.example.x\n' >"$C/in.txt"
    PATH="$STUBS/$f:$PATH" pd add com.example.new
    check "add, list unreadable ($f): exit 1" [ $? = 1 ]
    PATH="$STUBS/$f:$PATH" pd remove com.example.a
    check "remove, list unreadable ($f): exit 1" [ $? = 1 ]
    PATH="$STUBS/$f:$PATH" pd import "$C/in.txt"
    check "import, unreadable ($f): exit 1" [ $? = 1 ]
    PATH="$STUBS/$f:$PATH" pd restore "$C/in.txt"
    check "restore, unreadable ($f): exit 1" [ $? = 1 ]
    check "add, remove, import, restore, unreadable ($f): list kept" list_is "com.example.a
com.example.b"
    PATH="$STUBS/$f:$PATH" pd backup "$PD_STORAGE/Download/b.txt"
    check "backup, list unreadable ($f): exit 1" [ $? = 1 ]
    check "backup, list unreadable ($f): old backup kept" [ "$(grep -vc '^#' "$PD_STORAGE/Download/b.txt")" = 2 ]
    PATH="$STUBS/$f:$PATH" pd list
    check "list, unreadable ($f): exit 1" [ $? = 1 ]
done
fresh
printf 'package:com.example.old  installer=com.google.android.packageinstaller\n' >"$PD_TEST_PM"
pd autodetach on
pd add com.example.a
printf 'package:com.example.old  installer=com.google.android.packageinstaller\npackage:com.example.new  installer=com.google.android.packageinstaller\n' >"$PD_TEST_PM"
PATH="$STUBS/fail-readsed:$PATH" pd scan
check "scan, list unreadable: list kept" list_is com.example.a
# A failed stage between the read and the write (grep in remove, sed in
# remove and restore) must not empty the list
failing fail-grepv grep -vxF 2
failing fail-blanksed sed '/^$/d'
fresh
pd add com.example.a com.example.b
printf 'com.example.x\n' >"$C/in.txt"
PATH="$STUBS/fail-grepv:$PATH" pd remove com.example.a
check "remove, failed grep: exit 1" [ $? = 1 ]
PATH="$STUBS/fail-blanksed:$PATH" pd remove com.example.a
check "remove, failed sed: exit 0, one name left" sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = com.example.b ]' sh $? "$PD_DATA_DIR/detach.list"
pd add com.example.a
PATH="$STUBS/fail-blanksed:$PATH" pd restore "$C/in.txt"
check "restore, failed sed: exit 0, file restored" sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = com.example.x ]' sh $? "$PD_DATA_DIR/detach.list"
PATH="$STUBS/fail-grepv:$PATH" pd remove com.example.x
check "remove, failed grep: list kept" list_is com.example.x
# A failed stage between the app list and seen.list (cut, sed) must keep
# seen.list: an emptied one makes every app look new at the next scan
failing fail-cut cut
for f in fail-cut fail-blanksed; do
    fresh
    printf 'package:com.example.o1  installer=com.example.inst\npackage:com.example.o2  installer=com.example.inst\n' >"$PD_TEST_PM"
    pd autodetach on
    printf 'package:com.example.o1  installer=com.example.inst\npackage:com.example.o2  installer=com.example.inst\npackage:com.example.n  installer=com.example.inst\n' >"$PD_TEST_PM"
    PATH="$STUBS/$f:$PATH" pd scan
    check "scan, failed stage ($f): seen.list kept" [ "$(cat "$PD_DATA_DIR/seen.list")" = "com.example.o1
com.example.o2" ]
done
# A seen.list or an auto-skip list that cannot be read must not make old
# apps, or apps of a skipped installer, look new: the scan stops and the
# next one tries again
failing fail-grepq grep -qxF 2
fresh
printf 'package:com.example.o1  installer=com.example.inst\npackage:com.example.o2  installer=com.example.inst\n' >"$PD_TEST_PM"
pd autodetach on
PATH="$STUBS/fail-grepq:$PATH" pd scan
check "scan, seen.list unreadable: old apps not detached" list_is ""
check "scan, seen.list unreadable: no scan lock left" [ ! -e "$PD_DATA_DIR/scan.lock" ]
pd scan
check "scan, seen.list unreadable: next scan runs" [ $? = 0 ]
check "scan, seen.list unreadable: next scan detaches nothing old" list_is ""
failing fail-skiptr tr '\n'
fresh
printf 'package:com.example.o1  installer=com.android.vending\n' >"$PD_TEST_PM"
pd autodetach on
pd autoskip add com.example.inst
printf 'package:com.example.o1  installer=com.android.vending\npackage:com.example.n  installer=com.example.inst\n' >"$PD_TEST_PM"
PATH="$STUBS/fail-skiptr:$PATH" pd scan
check "scan, auto-skip list unreadable: app of a skipped installer not detached" list_is ""
check "scan, auto-skip list unreadable: seen.list kept" [ "$(cat "$PD_DATA_DIR/seen.list")" = com.example.o1 ]
# pm that fails after part of its list (worker decision: a failed pm is not
# trusted): seen.list keeps the apps it did not print, and the next scan
# detaches none of them
fresh
printf 'package:com.example.o1  installer=com.example.inst\npackage:com.example.o2  installer=com.example.inst\n' >"$PD_TEST_PM"
pd autodetach on
printf 'package:com.example.o1  installer=com.example.inst\n' >"$PD_TEST_PM"
PD_TEST_PM_FAIL=1 pd scan
check "scan, pm failed after part of its list: seen.list kept" [ "$(cat "$PD_DATA_DIR/seen.list")" = "com.example.o1
com.example.o2" ]
printf 'package:com.example.o1  installer=com.example.inst\npackage:com.example.o2  installer=com.example.inst\n' >"$PD_TEST_PM"
pd scan
check "scan after a failed pm: old apps not detached" list_is ""
# Pruning auto.log of removed apps: whole names only (a name that is part
# of an installed one is removed), skip lines stay
fresh
printf 'package:com.example.o10  installer=com.example.inst\n' >"$PD_TEST_PM"
pd autodetach on
printf '1700000000 com.example.o1\n1700000001 example.o10\n1700000002 com.example.o10\n1700000003 skip 7\n' >"$PD_DATA_DIR/auto.log"
pd scan
check "scan: auto.log keeps installed apps and skip lines only" [ "$(cat "$PD_DATA_DIR/auto.log")" = "1700000002 com.example.o10
1700000003 skip 7" ]
# Pruning auto.log of removed apps: a failed cut or grep must not make an
# installed app look removed
for f in fail-cut fail-grepq; do
    fresh
    printf 'package:com.example.o1  installer=com.example.inst\n' >"$PD_TEST_PM"
    pd autodetach on
    printf '1700000000 com.example.o1\n1700000000 skip 7\n' >"$PD_DATA_DIR/auto.log"
    PATH="$STUBS/$f:$PATH" pd scan
    check "scan, failed stage ($f): auto.log entry of an installed app kept" grep -qx '1700000000 com.example.o1' "$PD_DATA_DIR/auto.log"
done
# mksh keeps a here-document in a temporary file. When that cannot be made
# after scan's first check of it (here: its folder goes away when the list
# is read), every later here-document prints nothing: seen.list must be kept.
mkdir -p "$STUBS/tmp-gone"
printf '#!/bin/sh\n[ -d "$PD_TEST_TMP" ] && %s "$PD_TEST_TMP" "$PD_TEST_TMP.gone"\nexec %s "$@"\n' \
    "$REAL_MV" "$(command -v tr)" >"$STUBS/tmp-gone/tr"
"$REAL_CHMOD" 755 "$STUBS/tmp-gone/tr"
if [ -n "$("$SH" -c 'echo "$KSH_VERSION"')" ]; then
    fresh
    printf 'package:com.example.o1  installer=com.example.inst\npackage:com.example.o2  installer=com.example.inst\n' >"$PD_TEST_PM"
    pd autodetach on
    pd add com.example.a
    printf '1700000000 com.example.o1\n' >"$PD_DATA_DIR/auto.log"
    printf 'package:com.example.o1  installer=com.example.inst\npackage:com.example.o2  installer=com.example.inst\npackage:com.example.n  installer=com.example.inst\n' >"$PD_TEST_PM"
    mkdir "$C/tmp"
    PATH="$STUBS/tmp-gone:$PATH" TMPDIR=$C/tmp PD_TEST_TMP=$C/tmp pd scan
    check "scan, here-document fails after the first check: the case ran (mksh)" [ -d "$C/tmp.gone" ]
    check "scan, here-document fails after the first check: seen.list kept" [ "$(cat "$PD_DATA_DIR/seen.list")" = "com.example.o1
com.example.o2" ]
    check "scan, here-document fails after the first check: list kept" list_is com.example.a
    check "scan, here-document fails after the first check: auto.log kept" [ "$(cat "$PD_DATA_DIR/auto.log")" = "1700000000 com.example.o1" ]
else
    skipped "scan, here-document fails after the first check (needs mksh)"
fi
# A list text longer than one command argument may be (an external printf
# in mksh) must still reach the size check, never an empty list
fresh
pd add com.example.keep
i=0
while [ $i -lt 3000 ]; do echo "com.example.app$i.longername.padding.abcdefghijkl"; i=$((i + 1)); done >"$C/big.txt"
# shellcheck disable=SC2046 # one argument per name
pd add $(cat "$C/big.txt")
check "add of a list over 128 KB: exit 1" [ $? = 1 ]
check "add of a list over 128 KB: list kept" list_is com.example.keep
fresh
pd autoskip add com.example.inst
pd autoskip add com.example.inst2
PD_TEST_SORT_FAIL=1 pd autoskip add com.example.more
check "autoskip add, failed sort: exit 1" [ $? = 1 ]
PD_TEST_SORT_FAIL=1 pd autoskip remove com.example.inst2
check "autoskip remove, failed sort: exit 1" [ $? = 1 ]
check "autoskip, failed sort: list kept" [ "$(cat "$PD_DATA_DIR/auto-skip")" = "com.example.inst
com.example.inst2" ]
# The other stages of the auto-skip change (reading the old list, sed, grep).
# cat is built into mksh: a cat on PATH cannot fail there.
failing fail-skipcat cat "$PD_DATA_DIR/auto-skip"
skipcat=fail-skipcat
case "$("$SH" -c 'command -v cat')" in
    /*) ;;
    *)
        skipcat=
        skipped "autoskip, failed read of the old list (cat is a shell builtin)"
        ;;
esac
for f in $skipcat fail-blanksed fail-grepv; do
    printf 'com.example.inst\ncom.example.inst2\n' >"$PD_DATA_DIR/auto-skip"
    if [ "$f" != fail-grepv ]; then
        PATH="$STUBS/$f:$PATH" pd autoskip add com.example.more
        check "autoskip add, failed stage ($f): exit 1" [ $? = 1 ]
    fi
    PATH="$STUBS/$f:$PATH" pd autoskip remove com.example.inst2
    check "autoskip remove, failed stage ($f): exit 1" [ $? = 1 ]
    check "autoskip, failed stage ($f): list kept" [ "$(cat "$PD_DATA_DIR/auto-skip")" = "com.example.inst
com.example.inst2" ]
done

# import / backup / restore
fresh
printf '# comment\r\n  com.example.one  \n\ncom.example.two\n' >"$C/in.txt"
pd import "$C/in.txt"
check "import: exit 0" [ $? = 0 ]
check "import: list" list_is "com.example.one
com.example.two"
printf 'com.example.one com.example.x\n' >"$C/bad.txt"
pd import "$C/bad.txt"
check "import: two names on a line rejected" [ $? = 1 ]
pd backup
check "backup: default file" [ -s "$PD_STORAGE/Play-Detach/play-detach-backup.txt" ]
check "backup: header and names" [ "$(grep -vc '^#' "$PD_STORAGE/Play-Detach/play-detach-backup.txt")" = 2 ]
pd clear
pd restore "$PD_STORAGE/Play-Detach/play-detach-backup.txt"
check "restore: exit 0" [ $? = 0 ]
check "restore: list back" list_is "com.example.one
com.example.two"
pd backup "$PD_STORAGE/Download/mine.txt"
pd restore "$PD_STORAGE/Download/mine.txt"
check "restore: message names the restored file" out_has "from $PD_STORAGE/Download/mine.txt"
pd restore "$C/missing.txt"
check "restore: missing file exit 1" [ $? = 1 ]
mkdir "$PD_STORAGE/Folder"
chmod 775 "$PD_STORAGE/Folder"
pd backup "$PD_STORAGE/Folder"
check "backup to a folder: refused" [ $? = 1 ]
check "backup to a folder: folder mode kept" [ "$(stat -c %a "$PD_STORAGE/Folder")" = 775 ]
check "backup to a folder: nothing put in it" [ -z "$(ls -A "$PD_STORAGE/Folder")" ]
rm -rf "$PD_STORAGE/Play-Detach"
pd backup
check "backup: falls back to Download" [ -s "$PD_STORAGE/Download/play-detach-backup.txt" ]

# Shared storage: root must follow no link planted there, at the temporary
# name ($$ is known when the command is started with exec), at the backup
# itself, or swapped in for the backup before its mode is set
fresh
pd add com.example.a
echo precious >"$C/victim"
"$REAL_CHMOD" 600 "$C/victim"
B=$PD_STORAGE/Download/b.txt
PATH="$STUBS:$PATH" PD_BB=1 "$SH" -c 'ln -s "$1" "$2.tmp.$$" && exec "$3" "$4" backup "$2"' \
    sh "$C/victim" "$B" "$SH" "$ROOT/module/play-detach" >"$C/out" 2>&1
check "backup, link at the temporary name: file behind it untouched" [ "$(cat "$C/victim")" = precious ]
check "backup, link at the temporary name: backup written" grep -qx com.example.a "$B"
"$REAL_RM" -f "$B" "$B".tmp.* "$C/victim"
echo precious >"$C/victim"
"$REAL_CHMOD" 600 "$C/victim"
ln -s "$C/victim" "$B"
pd backup "$B"
check "backup over a link: file behind it untouched" [ "$(cat "$C/victim")" = precious ]
check "backup over a link: backup is a file" sh -c '[ -f "$1" ] && [ ! -L "$1" ] && grep -qx com.example.a "$1"' sh "$B"
(
    PD_TEST_CHMOD_SWAP=$B PD_TEST_CHMOD_TO=$C/victim
    export PD_TEST_CHMOD_SWAP PD_TEST_CHMOD_TO
    pd backup "$B"
)
check "backup swapped for a link before chmod: file behind it keeps its mode" [ "$(stat -c %a "$C/victim")" = 600 ]
check "backup: no staging folder left" [ -z "$(ls -A "$PD_STORAGE/Download" | grep '^\.play-detach')" ]
# The staging folder swapped for a link to another folder right after it is
# made: refused, nothing is made through it
mkdir "$C/decoy"
(
    PD_TEST_STAGE_TO=$C/decoy/stage PD_TEST_MV_LOG=$C/mv.log
    export PD_TEST_STAGE_TO PD_TEST_MV_LOG
    pd backup "$B"
)
check "backup, staging folder swapped for a link: refused" [ $? = 1 ]
check "backup, staging folder swapped for a link: nothing made through it" sh -c '! grep -q "/decoy/" "$1" 2>/dev/null && [ -z "$(ls -A "$2")" ]' sh "$C/mv.log" "$C/decoy/stage"
"$REAL_RM" -f "$PD_STORAGE/Download"/.play-detach-backup.*
# A backup ended by a signal while its staging folder is in use (stopped in
# the mv that moves the backup out of it) fails and leaves no staging folder.
# TERM to a background command; INT to a foreground one (a background job
# has INT ignored), only where this shell delivers INT to its children.
stage_signal_check() {
    check "backup ended by $1 in its staging folder: stopped there" [ -e "$C/s.reached" ]
    check "backup ended by $1 in its staging folder: exit not 0" [ "$2" != 0 ]
    check "backup ended by $1 in its staging folder: no staging folder left" \
        [ -z "$(ls -A "$PD_STORAGE/Download" | grep '^\.play-detach')" ]
}
# kill_at <flag> <signal> <pid file>: in the background, sends the signal to
# the pid in the file once <flag>.reached exists, then ends the hold
kill_at() {
    (
        i=0
        while [ ! -e "$1.reached" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
        kill -"$2" "$(cat "$3")" 2>/dev/null
        "$REAL_RM" -f "$1.wait"
    ) &
}
"$REAL_RM" -f "$C/s.reached"
: >"$C/s.wait"
PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_MV_FLAG=$C/s "$SH" "$ROOT/module/play-detach" backup "$PD_STORAGE/Download/sig.txt" >"$C/s.out" 2>&1 &
echo $! >"$C/s.pid"
kill_at "$C/s" TERM "$C/s.pid"
killer=$!
wait "$(cat "$C/s.pid")"
src=$?
wait "$killer"
stage_signal_check TERM "$src"
"$SH" -c 'trap "exit 7" INT; kill -INT $$; exit 0'
if [ $? = 7 ]; then
    "$REAL_RM" -f "$C/s.reached" "$C/s.pid"
    : >"$C/s.wait"
    kill_at "$C/s" INT "$C/s.pid"
    killer=$!
    PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_MV_FLAG=$C/s "$SH" -c 'echo $$ >"$1"; shift; exec "$@"' sh "$C/s.pid" \
        "$SH" "$ROOT/module/play-detach" backup "$PD_STORAGE/Download/sig.txt" >"$C/s.out" 2>&1
    src=$?
    wait "$killer"
    stage_signal_check INT "$src"
else
    skipped "backup ended by INT in its staging folder (INT is ignored here)"
fi
# The same with the signal coming while the staging folder is being made:
# it is handled right after mkdir, before the folder is in use
"$REAL_RM" -f "$C/k.reached"
: >"$C/k.wait"
PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_MKDIR_FLAG=$C/k "$SH" "$ROOT/module/play-detach" backup "$PD_STORAGE/Download/sig.txt" >"$C/k.out" 2>&1 &
echo $! >"$C/k.pid"
kill_at "$C/k" TERM "$C/k.pid"
killer=$!
wait "$(cat "$C/k.pid")"
src=$?
wait "$killer"
check "backup ended by TERM while making its staging folder: stopped there" [ -e "$C/k.reached" ]
check "backup ended by TERM while making its staging folder: exit not 0" [ "$src" != 0 ]
check "backup ended by TERM while making its staging folder: no staging folder left" \
    [ -z "$(ls -A "$PD_STORAGE/Download" | grep '^\.play-detach')" ]
# A change ended by a signal while it makes the list lock (stopped in that
# mkdir, after the lock is made) fails and leaves no lock: TERM to a
# background command, INT to a foreground one where INT is delivered
lock_signal_check() {
    check "add ended by $1 while making the list lock: stopped there" [ -e "$C/m.reached" ]
    check "add ended by $1 while making the list lock: exit not 0" [ "$2" != 0 ]
    check "add ended by $1 while making the list lock: no lock left" [ ! -e "$PD_DATA_DIR/list.lock" ]
}
"$REAL_RM" -f "$C/m.reached"
: >"$C/m.wait"
PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_MKDIR_FLAG=$C/m "$SH" "$ROOT/module/play-detach" add com.example.m >"$C/m.out" 2>&1 &
echo $! >"$C/m.pid"
kill_at "$C/m" TERM "$C/m.pid"
killer=$!
wait "$(cat "$C/m.pid")"
src=$?
wait "$killer"
lock_signal_check TERM "$src"
"$SH" -c 'trap "exit 7" INT; kill -INT $$; exit 0'
if [ $? = 7 ]; then
    "$REAL_RM" -rf "$C/m.reached" "$C/m.pid" "$PD_DATA_DIR/list.lock"
    : >"$C/m.wait"
    kill_at "$C/m" INT "$C/m.pid"
    killer=$!
    PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_MKDIR_FLAG=$C/m "$SH" -c 'echo $$ >"$1"; shift; exec "$@"' sh "$C/m.pid" \
        "$SH" "$ROOT/module/play-detach" add com.example.m >"$C/m.out" 2>&1
    src=$?
    wait "$killer"
    lock_signal_check INT "$src"
else
    skipped "add ended by INT while making the list lock (INT is ignored here)"
fi
"$REAL_RM" -rf "$PD_DATA_DIR/list.lock"
# A relative backup path (the folder is resolved before the staging folder is used)
(cd "$PD_STORAGE/Download" && pd backup rel.txt)
check "backup to a relative path: written there" grep -qx com.example.a "$PD_STORAGE/Download/rel.txt"
# A backup path through the FUSE view of internal storage is written in the
# real folder (/data/media/<n>), where root owns what it makes; a path
# whose real folder does not exist is used as given (PD_FS_ROOT stands for /)
FR=$C/root
mkdir -p "$FR/data/media/0/Download" "$FR/data/media/10/Download" "$FR/sdcard/Download" "$FR/sdcard/Other" \
    "$FR/storage/self/primary/Download" "$FR/storage/emulated/10/Download"
for p in sdcard/Download/a.txt storage/self/primary/Download/b.txt; do
    PD_FS_ROOT=$FR pd backup "$FR/$p"
    check "backup to /$p: written in /data/media/0" sh -c 'grep -qx com.example.a "$1" && [ ! -e "$2" ]' sh "$FR/data/media/0/Download/${p##*/}" "$FR/$p"
done
PD_FS_ROOT=$FR pd backup "$FR/storage/emulated/10/Download/c.txt"
check "backup to /storage/emulated/10/...: written in /data/media/10" sh -c 'grep -qx com.example.a "$1" && [ ! -e "$2" ]' sh "$FR/data/media/10/Download/c.txt" "$FR/storage/emulated/10/Download/c.txt"
PD_FS_ROOT=$FR pd backup "$FR/sdcard/Other/d.txt"
check "backup to /sdcard/... without a real folder: written as given" grep -qx com.example.a "$FR/sdcard/Other/d.txt"
# Mapped by the real folder too, as on a phone where /sdcard and Termux's
# ~/storage/shared are links into /storage/emulated/0: a relative path from
# there, //sdcard, the Termux link. Look-alike names stay as given, and a
# refused backup names the path the user gave.
FL=$C/rootl
mkdir -p "$FL/data/media/0/Download" "$FL/storage/emulated/0/Download" "$FL/home/storage" \
    "$FL/sdcardX/Download" "$FL/storage/emulated/obb/Download" "$FL/storage/emulated/0x/Download" \
    "$FL/data/media/0x/Download" "$FL/data/media/obb/Download"
ln -s "$FL/storage/emulated/0" "$FL/sdcard"
ln -s "$FL/storage/emulated/0" "$FL/home/storage/shared"
(cd "$FL/sdcard/Download" && PD_FS_ROOT=$FL pd backup rel.txt)
PD_FS_ROOT=$FL pd backup "$FL//sdcard/Download/dbl.txt"
PD_FS_ROOT=$FL pd backup "$FL/home/storage/shared/Download/termux.txt"
for n in rel dbl termux; do
    check "backup through the FUSE view ($n): written in /data/media/0" \
        sh -c 'grep -qx com.example.a "$1" && [ ! -e "$2" ]' sh "$FL/data/media/0/Download/$n.txt" "$FL/storage/emulated/0/Download/$n.txt"
done
for p in sdcardX/Download storage/emulated/obb/Download storage/emulated/0x/Download; do
    PD_FS_ROOT=$FL pd backup "$FL/$p/n.txt"
    check "backup to /$p: written as given" sh -c 'grep -qx com.example.a "$1" && [ -z "$(ls -A "$2")" ] && [ -z "$(ls -A "$3")" ]' \
        sh "$FL/$p/n.txt" "$FL/data/media/0x/Download" "$FL/data/media/obb/Download"
done
# A secondary user's /sdcard (a link into /storage/emulated/10): the backup
# goes to that user's /data/media/10, never to user 0's folder
FU=$C/rootu
mkdir -p "$FU/data/media/0/Download" "$FU/data/media/10/Download" "$FU/storage/emulated/10/Download"
ln -s "$FU/storage/emulated/10" "$FU/sdcard"
PD_FS_ROOT=$FU pd backup "$FU/sdcard/Download/u.txt"
check "backup to /sdcard of user 10: written in /data/media/10" \
    sh -c 'grep -qx com.example.a "$1" && [ ! -e "$2" ] && [ ! -e "$3" ]' sh "$FU/data/media/10/Download/u.txt" "$FU/data/media/0/Download/u.txt" "$FU/storage/emulated/10/Download/u.txt"
# A secondary user's /sdcard whose real folder /data/media/10 is missing:
# written as given, never in user 0's /data/media/0
FV=$C/rootv
mkdir -p "$FV/data/media/0/Download" "$FV/storage/emulated/10/Download"
ln -s "$FV/storage/emulated/10" "$FV/sdcard"
PD_FS_ROOT=$FV pd backup "$FV/sdcard/Download/v.txt"
check "backup to /sdcard of user 10 without /data/media/10: written as given" \
    sh -c 'grep -qx com.example.a "$1" && [ ! -e "$2" ]' sh "$FV/storage/emulated/10/Download/v.txt" "$FV/data/media/0/Download/v.txt"
# The staging folder replaced by one of another owner (root only, and only
# where chown really changes the owner: the CI build cases stub it): refused
mkdir -p "$C/chown-probe"
if [ "$(id -u)" = 0 ] && PATH="$STUBS:$PATH" chown 1234 "$C/chown-probe" 2>/dev/null &&
    [ "$(stat -c %u "$C/chown-probe")" = 1234 ]; then
    OB=$PD_STORAGE/Download/own.txt
    (PD_TEST_STAGE_UID=1234; export PD_TEST_STAGE_UID; pd backup "$OB")
    check "backup, staging folder of another owner: refused" [ $? = 1 ]
    check "backup, staging folder of another owner: nothing written" [ ! -e "$OB" ]
else
    skipped "backup, staging folder of another owner (needs root and a working chown)"
fi
if [ "$(id -u)" != 0 ]; then
    mkdir -p "$FL/data/media/0/RO" "$FL/storage/emulated/0/RO"
    "$REAL_CHMOD" 555 "$FL/data/media/0/RO"
    PD_FS_ROOT=$FL pd backup "$FL/sdcard/RO/e.txt"
    check "backup refused in the real folder: exit 1, message names the given path" \
        sh -c '[ "$1" = 1 ] && grep -qF "cannot write $2" "$3" && ! grep -q "/data/media/" "$3"' sh $? "$FL/sdcard/RO/e.txt" "$C/err"
    "$REAL_CHMOD" 755 "$FL/data/media/0/RO"
else
    skipped "backup refused in the real folder (needs a non-root user)"
fi
# The staging folder's name is known too: a link planted there is refused,
# left alone and not followed
mkdir "$C/victimdir"
PATH="$STUBS:$PATH" PD_BB=1 "$SH" -c 'ln -s "$1" "${2%/*}/.play-detach-backup.$$" && exec "$3" "$4" backup "$2"' \
    sh "$C/victimdir" "$B" "$SH" "$ROOT/module/play-detach" >"$C/out" 2>&1
check "backup, link at the staging folder name: refused" [ $? = 1 ]
check "backup, link at the staging folder name: nothing written behind it" [ -z "$(ls -A "$C/victimdir")" ]
check "backup, link at the staging folder name: link left alone" [ -n "$(find "$PD_STORAGE/Download" -name '.play-detach-backup.*' -type l)" ]

# status
fresh
pd add com.example.app
echo "loaded=1700000000 packages=1" >"$PD_DATA_DIR/status"
echo "hook=ok api=35 at=1700000000" >"$PD_DATA_DIR/hook"
pd status
check "status: exit 0" [ $? = 0 ]
check "status: fields" out_has "loaded=1700000000"
check "status: hook" out_has "hook=ok"
check "status: detached count" out_has "detached=1"

# history clear and autolog clear
fresh
pd add com.example.app
echo "1700000000 com.example.app" >"$PD_DATA_DIR/auto.log"
pd autolog
check "autolog: prints the log" out_has "1700000000 com.example.app"
pd autolog clear
check "autolog clear: exit 0" [ $? = 0 ]
check "autolog clear: log empty" [ ! -s "$PD_DATA_DIR/auto.log" ]
check "autolog clear: list kept" list_is "com.example.app"
pd autolog frob
check "autolog: bad argument exit 1" [ $? = 1 ]
mkdir "$PD_DATA_DIR/scan.lock"
pd autolog clear
check "autolog clear: busy while a scan runs" [ $? = 1 ]
rmdir "$PD_DATA_DIR/scan.lock"
pd history clear
check "history clear: exit 0" [ $? = 0 ]
check "history clear: history empty" [ ! -s "$PD_DATA_DIR/history.log" ]
check "history clear: list kept" list_is "com.example.app"
pd remove com.example.app
check "history clear: new changes logged again" grep -q ' reattach user com.example.app$' "$PD_DATA_DIR/history.log"

# Hook undone by Zygisk after the start: a fake /proc with a Play Store
# process whose libbinder data page holds (or not) a pointer into the module
fake_proc() { # fake_proc <dir> <hooked|reverted> [<base address, hex>]
    P=$1/1234
    B=${3:-0}
    mkdir -p "$P"
    printf 'com.android.vending\0' >"$P/cmdline"
    # the addresses as the kernel prints them: at least 8 hex digits
    cat >"$P/maps" <<EOF
$(fp_addr 0x10000)-$(fp_addr 0x12000) r--p 00000000 fd:02 11 /system/lib64/libbinder.so
$(fp_addr 0x12000)-$(fp_addr 0x13000) r-xp 00002000 fd:02 11 /system/lib64/libbinder.so
$(fp_addr 0x13000)-$(fp_addr 0x14000) r--p 00000000 00:00 0
$(fp_addr 0x14000)-$(fp_addr 0x15000) rw-p 00004000 fd:02 11 /system/lib64/libbinder.so
$(fp_addr 0x20000)-$(fp_addr 0x22000) r-xp 00000000 fd:30 22 /data/adb/modules/play-detach/zygisk/arm64-v8a.so
$(fp_addr 0x22000)-$(fp_addr 0x23000) rw-p 00002000 fd:30 22 /data/adb/modules/play-detach/zygisk/arm64-v8a.so
EOF
    # mem is a sparse file: the offset is the address
    : >"$P/mem"
    # the pointer in the anonymous RELRO page at +0x13760 (little endian):
    # into the module when hooked, back into libbinder when undone
    if [ "$2" = hooked ]; then ptr=$(fp_sum 0x20a10 16); else ptr=$(fp_sum 0x12500 16); fi
    # bytes as octal escapes (dash printf has no \x)
    esc=
    i=15
    while [ "$i" -gt 0 ]; do
        esc="$esc\\$(printf '%03o' "0x$(echo "$ptr" | cut -c"$i"-"$((i + 1))")")"
        i=$((i - 2))
    done
    printf "$esc" |
        dd of="$P/mem" bs=1 seek="$(fp_sum 0x13760 dec)" conv=notrunc 2>/dev/null
    dd if=/dev/zero of="$P/mem" bs=1 count=1 seek="$(fp_sum 0x24fff dec)" conv=notrunc 2>/dev/null
}
fp_addr() { fp_sum "$1" 8; }
# fp_sum <offset, 0x hex> <hex width | dec>: base B (hex) + offset, summed in
# awk (the shell's arithmetic is 32-bit in mksh: real addresses wrap there)
fp_sum() {
    awk -v b="$B" -v o="${1#0x}" -v w="$2" '
        function h2n(h,  i, n) { n = 0; for (i = 1; i <= length(h); i++) n = n * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1; return n }
        BEGIN {
            n = h2n(b) + h2n(o); k = (w == "dec") ? 10 : 16; s = ""
            do { d = n % k; s = substr("0123456789abcdef", d + 1, 1) s; n = (n - d) / k } while (n > 0)
            if (w != "dec") while (length(s) < w) s = "0" s
            print s
        }'
}
LOGSTUB=$WORK/logcat-line
stub logcat <<EOF
[ -f "$LOGSTUB" ] && cat "$LOGSTUB"
EOF
# Small addresses, and real ones as on a phone (above 2^32: the shell's
# arithmetic is 32-bit in mksh, so addresses must not go through it)
for base in 0 7fd0600000; do
    for v in hooked reverted; do
        fresh
        pd add com.example.app
        now=$(date +%s)
        echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
        echo "$now.100 1234 1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" >"$LOGSTUB"
        rm -rf "$C/proc"
        fake_proc "$C/proc" "$v" "$base"
        PD_PROC=$C/proc pd status
        if [ "$v" = hooked ]; then
            check "status: hook in place = ok (base $base)" out_has "hook=ok"
        else
            check "status: hook undone = reverted (base $base)" out_has "hook=reverted"
            check "status: hook undone = problem line (base $base)" out_has "Problem: your Zygisk undid the module's hook in the Play Store. Update ReZygisk or use Zygisk Next."
            PD_PROC=$C/proc pd check
            check "check: hook undone = Zygisk notification (base $base)" grep -q "^su 2000 -c cmd notification post.*your Zygisk undid its hook" "$WORK/calls.log"
        fi
    done
done
# no Play Store process: cannot tell, stays ok
fresh
pd add com.example.app
now=$(date +%s)
echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
echo "$now.100 1234 1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" >"$LOGSTUB"
mkdir -p "$C/proc/1"
printf 'init\0' >"$C/proc/1/cmdline"
PD_PROC=$C/proc pd status
check "status: no Play Store process = ok" out_has "hook=ok"
# library not visible by name (memfd Zygisk): cannot tell, stays ok
fresh
pd add com.example.app
now=$(date +%s)
echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
echo "$now.100 1234 1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" >"$LOGSTUB"
fake_proc "$C/proc" reverted
sed -i 's|/data/adb/modules/play-detach/zygisk/arm64-v8a.so|/memfd:jit-cache (deleted)|' "$C/proc/1234/maps"
PD_PROC=$C/proc pd status
check "status: library not visible = ok" out_has "hook=ok"
rm -f "$LOGSTUB"

# scan and auto-detach
fresh
printf 'package:com.example.old  installer=com.android.vending\n' >"$PD_TEST_PM"
pd autodetach on
check "autodetach on: exit 0" [ $? = 0 ]
check "autodetach on: snapshot of current apps" grep -qx com.example.old "$PD_DATA_DIR/seen.list"
printf 'package:com.example.old  installer=com.android.vending\npackage:com.example.side  installer=com.google.android.packageinstaller\npackage:com.example.store  installer=com.android.vending\n' >"$PD_TEST_PM"
pd scan
check "scan: exit 0" [ $? = 0 ]
check "scan: new sideloaded app detached" list_is "com.example.side"
check "scan: auto history" grep -q ' detach auto com.example.side$' "$PD_DATA_DIR/history.log"
check "scan: Play Store version saved" grep -q '^code=84021 ' "$PD_DATA_DIR/store"
check "scan: notification posted" grep -q '^su 2000 -c cmd notification post' "$WORK/calls.log"
# history.log is cut to 200 lines by scan; list changes append to it under
# the list lock, so scan must not cut it while another command holds the lock
i=0
while [ $i -lt 250 ]; do
    echo "1700000000 detach user com.example.h$i"
    i=$((i + 1))
done >"$PD_DATA_DIR/history.log"
mkdir "$PD_DATA_DIR/list.lock"
pd scan
check "scan with the list busy: exit 0" [ $? = 0 ]
check "scan with the list busy: history not cut" [ "$(wc -l <"$PD_DATA_DIR/history.log")" = 250 ]
check "scan with the list busy: lock left alone" [ -d "$PD_DATA_DIR/list.lock" ]
rmdir "$PD_DATA_DIR/list.lock"
printf 'package:com.example.old  installer=com.android.vending\npackage:com.example.side  installer=com.google.android.packageinstaller\npackage:com.example.store  installer=com.android.vending\npackage:com.example.side2  installer=com.google.android.packageinstaller\n' >"$PD_TEST_PM"
pd scan
check "scan detaching with a long history: exit 0" [ $? = 0 ]
check "scan detaching with a long history: detached" grep -qx com.example.side2 "$PD_DATA_DIR/detach.list"
check "scan detaching with a long history: lock released" [ ! -d "$PD_DATA_DIR/list.lock" ]
check "scan detaching with a long history: history cut in the same scan" [ "$(wc -l <"$PD_DATA_DIR/history.log")" = 200 ]
pd scan
check "scan: history cut to 200 lines" [ "$(wc -l <"$PD_DATA_DIR/history.log")" = 200 ]
pd autoskip add com.example.inst
check "autoskip add" [ "$(cat "$C/out")" = com.example.inst ]
pd autoskip remove com.example.inst
check "autoskip remove" [ ! -s "$C/out" ]
pd autoskip add "bad;name"
check "autoskip rejects a bad name" [ $? = 1 ]
pd autoskip add com.example.inst
pd autoskip remove com.example.inst
check "autoskip remove of the last entry: exit 0" [ $? = 0 ]
check "autoskip remove of the last entry: empty list" [ ! -s "$PD_DATA_DIR/auto-skip" ]

# A full /data: with a file size limit of 0 and SIGXFSZ ignored every write
# fails with an error, as on a full disk. A failed write must never replace
# a state file.
nospace() { (trap '' XFSZ && ulimit -f 0 && pd "$@"); }
if (trap '' XFSZ && ulimit -f 0) 2>/dev/null; then
    fresh
    pd autoskip add com.example.inst
    pd autoskip add com.example.inst2
    nospace autoskip add com.example.more
    check "autoskip add, no space: exit 1" [ $? = 1 ]
    check "autoskip add, no space: list kept" [ "$(cat "$PD_DATA_DIR/auto-skip")" = "com.example.inst
com.example.inst2" ]
    nospace autoskip remove com.example.inst
    check "autoskip remove, no space: list kept" [ "$(cat "$PD_DATA_DIR/auto-skip")" = "com.example.inst
com.example.inst2" ]
    fresh
    printf 'package:com.example.oldside  installer=com.google.android.packageinstaller\n' >"$PD_TEST_PM"
    pd autodetach on
    printf '1700000000 com.example.gone\n1700000000 com.example.oldside\n' >"$PD_DATA_DIR/auto.log"
    printf 'package:com.example.oldside  installer=com.google.android.packageinstaller\npackage:com.example.new  installer=com.google.android.packageinstaller\n' >"$PD_TEST_PM"
    nospace scan
    check "scan, no space: seen.list kept" [ "$(cat "$PD_DATA_DIR/seen.list")" = com.example.oldside ]
    check "scan, no space: auto.log kept" [ "$(wc -l <"$PD_DATA_DIR/auto.log")" = 2 ]
    check "scan, no space: no temporary file left" [ -z "$(ls "$PD_DATA_DIR" | grep '\.tmp\.')" ]
    echo "loaded=$(($(date +%s) - 100)) packages=1" >"$PD_DATA_DIR/status"
    nospace status
    check "status, no space: no temporary file left" [ -z "$(ls "$PD_DATA_DIR" | grep '\.tmp\.')" ]
    pd scan
    check "scan after a full /data: only the new app detached" list_is com.example.new
    # A shell that keeps a here-document in a temporary file (mksh) cannot
    # write it on a full /data: the names must not be lost on the way
    fresh
    pd add com.example.app
    printf 'com.example.other\ncom.example.more\n' >"$C/in.txt"
    # (output to /dev/null: a failed write of the output would end it with 1)
    nospace_rc() {
        (trap '' XFSZ && ulimit -f 0 && PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" "$@" >/dev/null 2>&1
            echo $?)
    }
    check "restore, no space: exit 1" [ "$(nospace_rc restore "$C/in.txt")" = 1 ]
    check "restore, no space: list kept" list_is com.example.app
    pd clear
    check "import into an empty list, no space: exit 1" [ "$(nospace_rc import "$C/in.txt")" = 1 ]
    # busybox sort exits 0 when it cannot write a single line of output
    fresh
    check "first add, no space: exit 1" [ "$(nospace_rc add com.example.a)" = 1 ]
    pd add com.example.a com.example.b
    check "remove leaving one name, no space: exit 1" [ "$(nospace_rc remove com.example.b)" = 1 ]
    check "remove leaving one name, no space: list kept" list_is "com.example.a
com.example.b"
    printf 'package:com.example.oldside  installer=com.google.android.packageinstaller\n' >"$PD_TEST_PM"
    pd autodetach on
    printf 'package:com.example.new  installer=com.google.android.packageinstaller\n' >"$PD_TEST_PM"
    nospace scan
    check "scan of one app, no space: seen.list kept" [ "$(cat "$PD_DATA_DIR/seen.list")" = com.example.oldside ]
else
    skipped "full /data (no ulimit -f or trap XFSZ)"
fi

# ---------------------------------------------------------------------------
# service.sh: a /data/app event starts a scan; the watcher ends when the
# module folder is gone
# ---------------------------------------------------------------------------

fresh
MOD=$C/mod
mkdir -p "$MOD"
cp "$ROOT/module/service.sh" "$MOD/service.sh"
printf '#!/bin/sh\necho "$1" >>"%s"\n' "$C/cli.log" >"$MOD/play-detach"
chmod 755 "$MOD/play-detach"
PATH="$STUBS:$PATH" PD_TEST_MOD=$MOD "$SH" "$MOD/service.sh" </dev/null >/dev/null 2>&1
i=0
while [ $i -lt 20 ] && ! grep -qx scan "$C/cli.log" 2>/dev/null; do
    sleep 1
    i=$((i + 1))
done
# service.sh needs read -t (busybox ash and mksh run it on the phone; dash
# has no read -t, so the watcher cannot work there)
"$SH" -c 'read -t 1 x </dev/null' 2>/dev/null
if [ $? -le 1 ]; then
    check "service: event starts a scan" grep -qx scan "$C/cli.log"
    check "service: event pipe made" [ -p "$PD_DATA_DIR/events.fifo" ]
else
    skipped "service: event starts a scan ($SH has no read -t)"
fi
rm -rf "$MOD"
if have pgrep; then
    i=0
    while [ $i -lt 15 ] && pgrep -f "$MOD/service.sh" >/dev/null; do
        sleep 1
        i=$((i + 1))
    done
    check "service: watcher ends without the module" not pgrep -f "$MOD/service.sh"
    pkill -f "$MOD/service.sh" 2>/dev/null
else
    skipped "service: watcher end (no pgrep)"
fi

# An event pipe that cannot be opened (here: mode 000, as a non-root user)
# must make the watcher fall back to the 3 s check, not end it
if [ "$(id -u)" != 0 ] && have pgrep; then
    fresh
    MOD=$C/mod
    mkdir -p "$MOD"
    cp "$ROOT/module/service.sh" "$MOD/service.sh"
    printf '#!/bin/sh\necho "$1" >>"%s"\n' "$C/cli.log" >"$MOD/play-detach"
    chmod 755 "$MOD/play-detach"
    mkfifo -m 000 "$PD_DATA_DIR/events.fifo"
    PATH="$STUBS:$PATH" PD_TEST_MOD=$MOD "$SH" "$MOD/service.sh" </dev/null >/dev/null 2>&1
    sleep 4
    check "service: unopenable event pipe, watcher still runs" pgrep -f "$MOD/service.sh"
    rm -rf "$MOD"
    i=0
    while [ $i -lt 15 ] && pgrep -f "$MOD/service.sh" >/dev/null; do
        sleep 1
        i=$((i + 1))
    done
    pkill -f "$MOD/service.sh" 2>/dev/null
else
    skipped "service: unopenable event pipe (needs a non-root user and pgrep)"
fi

# The watcher with an inotifyd that exits at once (started at the top):
# within 75 s of its start it must have scanned, and stopped starting
# inotifyd after 3 tries. Without /data/app here, the scan of the 3 s check
# is the one for 10 minutes since the last scan, which needs an uptime of
# 10 minutes.
read -r up _ </proc/uptime
if [ "${up%.*}" -ge 600 ]; then
    while [ $(($(date +%s) - DEAD_START)) -lt 75 ] && ! grep -qx scan "$DEAD/cli.log" 2>/dev/null; do
        sleep 1
    done
    echo "     dying inotifyd: $(cat "$DEAD/cli.log" 2>/dev/null | grep -cx scan) scan(s), $(wc -l <"$DEAD/starts") start(s) in $(($(date +%s) - DEAD_START)) s"
    check "service: inotifyd that exits at once still gets scans" grep -qx scan "$DEAD/cli.log"
    check "service: inotifyd that exits at once is started 3 times only" [ "$(wc -l <"$DEAD/starts")" = 3 ]
else
    skipped "service: dying inotifyd (uptime under 10 minutes)"
fi
rm -rf "$DEAD/mod"
if have pgrep; then
    i=0
    while [ $i -lt 15 ] && pgrep -f "$DEAD/mod/service.sh" >/dev/null; do
        sleep 1
        i=$((i + 1))
    done
    check "service: watcher with a dying inotifyd ends without the module" not pgrep -f "$DEAD/mod/service.sh"
    pkill -f "$DEAD/mod/service.sh" 2>/dev/null
fi

# ---------------------------------------------------------------------------
# customize.sh (run the way the installer runs it: sourced, with its helpers)
# ---------------------------------------------------------------------------

# install_module [arch]: a copy of module/ as MODPATH; a file $C/detach.txt
# is put in it as detach.txt. Output in $C/install.log.
install_module() {
    rm -rf "$C/mp"
    cp -R "$ROOT/module" "$C/mp"
    [ -f "$C/detach.txt" ] && cp "$C/detach.txt" "$C/mp/detach.txt"
    # The installer runs $MODPATH/play-detach; its #!/system/bin/sh does not
    # exist here, so that copy starts the real script with $SH instead
    printf '#!/bin/sh\nexec %s "%s" "$@"\n' "$SH" "$ROOT/module/play-detach" >"$C/mp/play-detach"
    (
        ui_print() { echo "$1"; }
        abort() {
            echo "ABORT: $1"
            exit 1
        }
        set_perm() { chmod "$4" "$1"; }
        set_perm_recursive() { :; }
        MODPATH=$C/mp
        ARCH=${1:-arm64}
        API=34
        KSU=true
        PATH="$STUBS:$PATH"
        PD_TERMUX_BIN=${TBIN:-$C/termux/bin}
        export PD_TERMUX_BIN
        # shellcheck disable=SC1091
        . "$MODPATH/customize.sh"
    ) >"$C/install.log" 2>&1
}

fresh
mkdir -p "$C/termux/bin"
printf 'com.example.app\n' >"$C/detach.txt"
install_module
check "install: no abort" not grep -q ABORT "$C/install.log"
check "install: data folder 700" [ "$(stat -c %a "$PD_DATA_DIR")" = 700 ]
check "install: detach.txt imported" list_is "com.example.app"
check "install: detach.txt removed" [ ! -e "$C/mp/detach.txt" ]
check "install: Termux command" grep -qx 'exec su -c /data/adb/modules/play-detach/play-detach "$@"' "$C/termux/bin/play-detach"
check "install: Termux command mode 755" [ "$(stat -c %a "$C/termux/bin/play-detach")" = 755 ]
# The Termux folder belongs to Termux: a link planted as play-detach must not
# make the root installer write, chown or chmod the file it points to
fresh
mkdir -p "$C/termux/bin"
echo precious >"$C/victim"
chmod 600 "$C/victim"
ln -s "$C/victim" "$C/termux/bin/play-detach"
install_module
check "install: file behind a Termux link untouched" [ "$(cat "$C/victim")" = precious ]
check "install: file behind a Termux link keeps its mode" [ "$(stat -c %a "$C/victim")" = 600 ]
check "install: Termux link replaced by the command" \
    sh -c '[ -f "$1" ] && [ ! -L "$1" ] && grep -q "^exec su -c" "$1"' sh "$C/termux/bin/play-detach"
fresh
mkdir -p "$C/termux/bin"
ln -s "$C/nowhere" "$C/termux/bin/play-detach"
install_module
check "install: dangling Termux link not followed" [ ! -e "$C/nowhere" ]
fresh
mkdir -p "$C/termux/bin"
echo old >"$C/termux/bin/play-detach"
install_module
check "install: old Termux command replaced" grep -qx 'exec su -c /data/adb/modules/play-detach/play-detach "$@"' "$C/termux/bin/play-detach"
# The command is made inside the Termux folder (so it gets that folder's
# SELinux label and encryption policy on a phone) and only renamed there
fresh
mkdir -p "$C/termux/bin"
(
    PD_TEST_MV_LOG=$C/mv.log
    export PD_TEST_MV_LOG
    install_module
)
check "install: Termux command made inside the Termux folder" \
    sh -c 'tail -n 1 "$1" | grep -q "^$2/"' sh "$C/mv.log" "$(cd -P "$C/termux/bin" && pwd -P)"
check "install: no staging folder left" [ "$(ls -A "$C/termux/bin")" = play-detach ]
# A link among the Termux folders (here usr) must not move the command
# into the folder it points to
fresh
mkdir -p "$C/tx/files" "$C/else/usr/bin"
ln -s "$C/else/usr" "$C/tx/files/usr"
TBIN=$C/tx/files/usr/bin install_module
check "install: Termux usr folder as a link: nothing written behind it" [ ! -e "$C/else/usr/bin/play-detach" ]
# Termux swaps the new command for a link before its mode is set: the file
# behind the link must keep its mode
fresh
mkdir -p "$C/termux/bin"
echo precious >"$C/victim"
"$REAL_CHMOD" 600 "$C/victim"
(
    PD_TEST_CHMOD_SWAP=$C/termux/bin/play-detach PD_TEST_CHMOD_TO=$C/victim
    export PD_TEST_CHMOD_SWAP PD_TEST_CHMOD_TO
    install_module
)
check "install: command swapped for a link before chmod: file behind it keeps its mode" [ "$(stat -c %a "$C/victim")" = 600 ]
# Termux moves the new staging folder elsewhere and leaves a link to it:
# the command must not be put next to the moved folder
fresh
mkdir -p "$C/termux/bin" "$C/decoy"
(
    PD_TEST_MKDIR_TO=$C/decoy/stage
    export PD_TEST_MKDIR_TO
    install_module
)
check "install: staging folder swapped for a link: nothing written beside it" [ ! -e "$C/decoy/play-detach" ]
# Termux plants a link to a pipe again right after the old command is
# removed: root must not write through it
fresh
mkdir -p "$C/termux/bin"
mkfifo "$C/pipe"
timeout 10 cat "$C/pipe" >"$C/pipe.got" 2>/dev/null &
readpid=$!
(
    PD_TEST_RM_REPLANT=$C/termux/bin/play-detach PD_TEST_RM_LINK=$C/pipe
    export PD_TEST_RM_REPLANT PD_TEST_RM_LINK
    install_module
)
# ends the reader when nothing was written (bounded, the reader may be gone)
timeout 5 sh -c ': >"$1"' sh "$C/pipe" >/dev/null 2>&1 &
wait $readpid
check "install: link to a pipe planted after the remove: nothing written through it" [ ! -s "$C/pipe.got" ]
check "install: link to a pipe planted after the remove: command is a file" \
    sh -c '[ -f "$1" ] && [ ! -L "$1" ] && grep -q "^exec su -c" "$1"' sh "$C/termux/bin/play-detach"
# The backup folder in shared storage: made with the owner and mode of
# Download, and root follows no link swapped in for it while doing that
fresh
"$REAL_RM" -rf "$PD_STORAGE/Play-Detach"
"$REAL_CHMOD" 771 "$PD_STORAGE/Download"
install_module
check "install: backup folder made with the mode of Download" \
    sh -c '[ -d "$1" ] && [ ! -L "$1" ] && [ "$(stat -c %a "$1")" = 771 ]' sh "$PD_STORAGE/Play-Detach"
check "install: no staging folder left in storage" [ -z "$(ls -A "$PD_STORAGE" | grep '^\.play-detach')" ]
fresh
"$REAL_RM" -rf "$PD_STORAGE/Play-Detach"
"$REAL_CHMOD" 771 "$PD_STORAGE/Download"
mkdir "$C/victimdir"
"$REAL_CHMOD" 700 "$C/victimdir"
(
    PD_TEST_CHMOD_SWAP=$PD_STORAGE/Play-Detach PD_TEST_CHMOD_TO=$C/victimdir
    export PD_TEST_CHMOD_SWAP PD_TEST_CHMOD_TO
    install_module
)
check "install: backup folder swapped for a link before chmod: folder behind it keeps its mode" [ "$(stat -c %a "$C/victimdir")" = 700 ]
# A Play-Detach folder that is a link (worker decision: not used): no
# backup is written behind it, by the installer or automatically
fresh
"$REAL_RM" -rf "$PD_STORAGE/Play-Detach"
mkdir "$C/victimdir"
ln -s "$C/victimdir" "$PD_STORAGE/Play-Detach"
printf 'com.example.app\n' >"$C/detach.txt"
install_module
check "install: Play-Detach as a link: no backup behind it" [ -z "$(ls -A "$C/victimdir")" ]
pd add com.example.b
check "add: Play-Detach as a link: no automatic backup behind it" [ -z "$(ls -A "$C/victimdir")" ]
check "add: Play-Detach as a link: automatic backup in Download" grep -qx com.example.b "$PD_STORAGE/Download/play-detach-auto.txt"
"$REAL_RM" -rf "$PD_STORAGE/Play-Detach" "$PD_STORAGE/Download"
ln -s "$C/victimdir" "$PD_STORAGE/Download"
pd add com.example.c
check "add: Download as a link: no automatic backup behind it" [ -z "$(ls -A "$C/victimdir")" ]
# The installer's staging folder swapped for a link right after it is made:
# no Play-Detach is made through it
fresh
"$REAL_RM" -rf "$PD_STORAGE/Play-Detach"
mkdir "$C/decoy"
(
    PD_TEST_STAGE_TO=$C/decoy/stage PD_TEST_MV_LOG=$C/mv.log
    export PD_TEST_STAGE_TO PD_TEST_MV_LOG
    install_module
)
check "install: staging folder swapped for a link: nothing made through it" sh -c '! grep -q "/decoy/" "$1" 2>/dev/null && [ -z "$(ls -A "$2")" ]' sh "$C/mv.log" "$C/decoy/stage"
# A link planted at the installer's staging folder name (install_module
# runs it in a subshell of this script, so its $$ is ours)
fresh
"$REAL_RM" -rf "$PD_STORAGE/Play-Detach"
mkdir "$C/victimdir"
ln -s "$C/victimdir" "$PD_STORAGE/.play-detach-folder.$$"
install_module
check "install: link at the staging folder name: nothing made behind it" [ -z "$(ls -A "$C/victimdir")" ]
check "install: link at the staging folder name: link left alone" [ -L "$PD_STORAGE/.play-detach-folder.$$" ]
# SELinux labels: the root manager's busybox stat prints a plain "C" for
# %C, which must never reach chcon; a real label is copied with chcon -h
# (Play-Detach and its backups from Download, the Termux command from the
# Termux folder). Stubs: stat answers %C with $PD_TEST_CTX, chcon logs.
SEL=$WORK/selstub
mkdir -p "$SEL"
printf '#!/bin/sh\ncase " $* " in *%%C*) echo "$PD_TEST_CTX"; exit 0 ;; esac\nexec %s "$@"\n' "$(command -v stat)" >"$SEL/stat"
printf '#!/bin/sh\necho "$*" >>"$PD_TEST_CHCON_LOG"\n' >"$SEL/chcon"
chmod 755 "$SEL/stat" "$SEL/chcon"
for ctx in C u:object_r:media_rw_data_file:s0:c1,c2; do
    fresh
    "$REAL_RM" -rf "$PD_STORAGE/Play-Detach"
    mkdir -p "$C/termux/bin"
    : >"$C/chcon.log"
    (
        PATH="$SEL:$PATH" PD_TEST_CTX=$ctx PD_TEST_CHCON_LOG=$C/chcon.log
        export PATH PD_TEST_CTX PD_TEST_CHCON_LOG
        install_module
        pd add com.example.sel
        pd backup "$PD_STORAGE/Download/sel.txt"
    )
    if [ "$ctx" = C ]; then
        check "label: busybox stat answer 'C' never reaches chcon" [ ! -s "$C/chcon.log" ]
    else
        check "label: new Play-Detach gets the label of Download" grep -q "^-h $ctx .*Play-Detach\$" "$C/chcon.log"
        check "label: Termux command gets the label of its folder" grep -q "^-h $ctx play-detach\$" "$C/chcon.log"
        check "label: backup file gets the label of its folder" grep -q "^-h $ctx backup\$" "$C/chcon.log"
        check "label: backup written" grep -qx com.example.sel "$PD_STORAGE/Download/sel.txt"
    fi
done
# A Play-Detach made by an older version (wrong label) is relabelled, with
# its own backup files, by the next install
fresh
printf 'x\n' >"$PD_STORAGE/Play-Detach/play-detach-auto.txt"
: >"$C/chcon.log"
(
    PATH="$SEL:$PATH" PD_TEST_CTX=u:object_r:media_rw_data_file:s0:c1,c2 PD_TEST_CHCON_LOG=$C/chcon.log
    export PATH PD_TEST_CTX PD_TEST_CHCON_LOG
    install_module
)
check "label: existing Play-Detach relabelled" grep -q "^-h u:object_r:media_rw_data_file:s0:c1,c2 $PD_STORAGE/Play-Detach\$" "$C/chcon.log"
check "label: its backup files relabelled" grep -q "^-h u:object_r:media_rw_data_file:s0:c1,c2 play-detach-auto.txt\$" "$C/chcon.log"
# Play-Detach replaced by a link while its backups are relabelled (after
# the first one): the rest are relabelled in the folder checked, nothing
# behind the link (the chcon stub logs each path with its folder resolved,
# and swaps at its second call)
fresh
mkdir "$C/victimdir"
printf 'x\n' >"$C/victimdir/play-detach-b.txt"
printf 'x\n' >"$PD_STORAGE/Play-Detach/play-detach-a.txt"
printf 'x\n' >"$PD_STORAGE/Play-Detach/play-detach-b.txt"
mkdir -p "$WORK/racestub"
printf '%s\n' '#!/bin/sh' 'for p; do :; done' \
    'echo "$(cd -P "$(dirname "$p")" && pwd -P)/${p##*/}" >>"$PD_TEST_CHCON_LOG"' \
    "[ \"\$(wc -l <\"\$PD_TEST_CHCON_LOG\")\" -eq \"\${PD_TEST_SWAP_AT:-2}\" ] || exit 0" \
    "$(command -v mv) \"\$PD_STORAGE/Play-Detach\" \"\$PD_STORAGE/Play-Detach.real\" && $(command -v ln) -s \"\$PD_TEST_VICTIM\" \"\$PD_STORAGE/Play-Detach\"" \
    >"$WORK/racestub/chcon"
chmod 755 "$WORK/racestub/chcon"
: >"$C/chcon.log"
(
    PATH="$WORK/racestub:$SEL:$PATH" PD_TEST_CTX=u:object_r:media_rw_data_file:s0:c1,c2 PD_TEST_CHCON_LOG=$C/chcon.log PD_TEST_VICTIM=$C/victimdir
    export PATH PD_TEST_CTX PD_TEST_CHCON_LOG PD_TEST_VICTIM
    install_module
)
check "label: Play-Detach swapped for a link during relabelling (swap done)" [ -L "$PD_STORAGE/Play-Detach" ]
check "label: swapped Play-Detach: nothing behind the link relabelled" sh -c '! grep -q victimdir "$1"' sh "$C/chcon.log"
check "label: swapped Play-Detach: its other backup relabelled in the folder checked" grep -q "/Play-Detach.real/play-detach-b.txt\$" "$C/chcon.log"
# The same swap right after the folder's own relabel (first call), before
# its backups are looked at: the name is no longer the folder checked, so
# no backup is relabelled
fresh
mkdir "$C/victimdir"
printf 'x\n' >"$C/victimdir/play-detach-b.txt"
printf 'x\n' >"$PD_STORAGE/Play-Detach/play-detach-b.txt"
: >"$C/chcon.log"
(
    PATH="$WORK/racestub:$SEL:$PATH" PD_TEST_CTX=u:object_r:media_rw_data_file:s0:c1,c2 PD_TEST_CHCON_LOG=$C/chcon.log PD_TEST_VICTIM=$C/victimdir PD_TEST_SWAP_AT=1
    export PATH PD_TEST_CTX PD_TEST_CHCON_LOG PD_TEST_VICTIM PD_TEST_SWAP_AT
    install_module
)
check "label: Play-Detach swapped before its backups are looked at (swap done)" [ -L "$PD_STORAGE/Play-Detach" ]
check "label: swapped before its backups: only the folder itself relabelled" sh -c '[ "$(cat "$1")" = "$2" ]' sh "$C/chcon.log" "$(cd -P "$PD_STORAGE" && pwd -P)/Play-Detach"
fresh
install_module x86_64
check "install: abort on non-arm64" grep -q '^ABORT: ! Only arm64' "$C/install.log"

# ---------------------------------------------------------------------------
# WebUI logic (module/webroot/app.js), with node: the functions are taken by
# name from the real app.js and run with a fake root bridge (tests/webui.js)
# ---------------------------------------------------------------------------

if have node; then
    mkdir -p "$WORK/webui"
    node "$ROOT/tests/webui.js" "$ROOT" "$WORK/webui" >"$WORK/webui.out" 2>&1
    wrc=$?
    while read -r r n; do
        case "$r" in
            ok) ok "webui: $n" ;;
            FAIL) no "webui: $n" ;;
        esac
    done <"$WORK/webui.out"
    grep -q '^ok startDir: the Play-Detach folder$' "$WORK/webui.out" || no "webui: test ran"
    # a run that ended early (status not 0 and no FAIL line) has lost checks
    [ "$wrc" = 0 ] || grep -q '^FAIL' "$WORK/webui.out" || no "webui: test ended with $wrc"
else
    skipped "webui logic (no node)"
fi

# ---------------------------------------------------------------------------
# src/zygisk/main.cpp: the status file is written through a temporary file
# that is removed when the write or the rename fails. writeAll() and
# writeStatus() are copied out of the real main.cpp and built with the host
# C++ compiler (they need no Android headers); the module build is untouched.
# ---------------------------------------------------------------------------

if have c++; then
    NT=$WORK/native
    mkdir -p "$NT/run"
    awk '/^bool writeAll\(/, /^}/; /^void writeStatus\(/, /^}/' "$ROOT/src/zygisk/main.cpp" >"$NT/status_functions.inc"
    if [ "$(grep -c -e '^bool writeAll(' -e '^void writeStatus(' "$NT/status_functions.inc")" = 2 ] &&
        c++ -std=c++20 -Wall -Wextra -I "$NT" -o "$NT/native_status" "$ROOT/tests/native_status.cpp" >"$NT/build.log" 2>&1; then
        "$NT/native_status" "$NT/run" >"$NT/out" 2>&1
        nrc=$?
        while read -r r n; do
            case "$r" in
                ok) ok "native status file: $n" ;;
                FAIL) no "native status file: $n" ;;
            esac
        done <"$NT/out"
        grep -q '^ok status written$' "$NT/out" || no "native status file: test ran"
        [ "$nrc" = 0 ] || grep -q '^FAIL' "$NT/out" || no "native status file: test ended with $nrc"
    else
        sed 's/^/    /' "$NT/build.log" 2>/dev/null
        no "native status file: writeAll and writeStatus copied out of main.cpp and built"
    fi
else
    skipped "native status file (no c++)"
fi

# ---------------------------------------------------------------------------
# Hook undone after the self-check stored ok for this Play Store start
# (fake_proc, fp_sum, LOGSTUB and the logcat stub are defined above)
# ---------------------------------------------------------------------------

fresh
pd add com.example.app
now=$(date +%s)
echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
echo "$now.100 1234 1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" >"$LOGSTUB"
rm -rf "$C/proc"
fake_proc "$C/proc" hooked 7fd0600000
PD_PROC=$C/proc pd status
check "late undo: first read with the hook in place = ok" out_has "hook=ok"
rm -f "$LOGSTUB"
PD_PROC=$C/proc pd status
check "late undo: next read, hook still in place = ok (log not read again)" out_has "hook=ok"
rm -rf "$C/proc"
fake_proc "$C/proc" reverted 7fd0600000
PD_PROC=$C/proc pd status
check "late undo: hook undone later in the same start = reverted" out_has "hook=reverted"
check "late undo: reverted stored for this start" grep -q "^hook=reverted api=36 at=$now\$" "$PD_DATA_DIR/hook"
PD_PROC=$C/proc pd check
PD_PROC=$C/proc pd check
check "late undo: one Zygisk notification" [ "$(grep -c 'your Zygisk undid its hook' "$WORK/calls.log")" = 1 ]
rm -rf "$C/proc"
mkdir -p "$C/proc"
PD_PROC=$C/proc pd status
check "late undo: Play Store closed, stays reverted" out_has "hook=reverted"

# A Play Store process that ends while its memory is read: the first
# libbinder mapping gives bytes, the page with the hook pointer does not.
# That is a doubt, never "reverted": on the first read of a start and on a
# read with ok stored.
for base in 0 7fd0600000; do
    fresh
    pd add com.example.app
    now=$(date +%s)
    echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
    echo "$now.100 1234 1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" >"$LOGSTUB"
    rm -rf "$C/proc"
    fake_proc "$C/proc" hooked "$base"
    : >"$C/proc/1234/mem"
    dd if=/dev/zero of="$C/proc/1234/mem" bs=1 count=1 seek="$(fp_sum 0x11fff dec)" conv=notrunc 2>/dev/null
    PD_PROC=$C/proc pd status
    check "ended mid-read: first read of the start = ok (base $base)" out_has "hook=ok"
    rm -f "$LOGSTUB"
    PD_PROC=$C/proc pd status
    check "ended mid-read: read with ok stored = ok (base $base)" out_has "hook=ok"
done

# ---------------------------------------------------------------------------
# Lines and processes of other apps. Any app can log with the PlayDetach tag
# and give a process the Play Store's name; the self-check uses only lines
# of root (the module logs as root) or of the Play Store's uid, and only
# processes that run as the Play Store. The uid comes from scan (dumpsys).
# ---------------------------------------------------------------------------

# logcat: with "-v uid" the lines of $LOGSTUB_UID ("<time> <uid> <pid> <tid>
# <level> <tag>: <text>"), without it the same lines without the uid column;
# else $LOGSTUB as before
stub logcat <<EOF2
if [ -f "\$LOGSTUB_UID" ]; then
    case " \$* " in
        *" uid "*) cat "\$LOGSTUB_UID" ;;
        *) awk '{ \$2 = ""; sub(/  /, " "); print }' "\$LOGSTUB_UID" ;;
    esac
    exit 0
fi
[ -f "$LOGSTUB" ] && cat "$LOGSTUB"
EOF2
export LOGSTUB_UID="$WORK/logcat-uid"
# dumpsys: the Play Store's uid line when PD_TEST_STORE_UID is set
stub dumpsys <<'EOF2'
echo "    versionCode=84021 minSdk=29 targetSdk=35"
echo "    versionName=44.1.20-31"
[ -z "$PD_TEST_STORE_UID" ] || echo "    userId=$PD_TEST_STORE_UID"
EOF2
own_case() { # own_case <store file uid or ""> <log lines...>: a start now, its log
    fresh
    mkdir -p "$C/noproc"
    pd add com.example.app
    now=$(date +%s)
    echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
    echo "code=84021 name=44.1.20-31 changed=0${1:+ uid=$1}" >"$PD_DATA_DIR/store"
    shift
    : >"$LOGSTUB_UID"
    for l; do echo "$now.$l" >>"$LOGSTUB_UID"; done
    PD_PROC=$C/noproc pd status
}
own_case 10123 "100  root  1234  1234 E PlayDetach: libbinder.so is not mapped" \
    "200 10999  6666  6666 I PlayDetach: active in Play Store, 1 package(s) detached, API 36"
check "other app's log line: a later 'active' line of another app hides no failure" out_has "hook=binder"
own_case 10123 "100  root  1234  1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" \
    "200 1010999 6666  6666 E PlayDetach: PLT hook on IPCThreadState::transact failed"
check "other app's log line: a later error line of another app makes no false failure" out_has "hook=ok"
PD_PROC=$C/noproc pd check
check "other app's log line: no 'does not work' notification" not grep -q 'does not work' "$WORK/calls.log"
own_case 10123 "100  root  1234  1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" \
    "200 1010123 6666  6666 E PlayDetach: PLT hook on IPCThreadState::transact failed"
check "log line of the Play Store's uid (other user) counts" out_has "hook=plt"
own_case "" "100  root  1234  1234 E PlayDetach: libbinder.so is not mapped" \
    "200 10999  6666  6666 I PlayDetach: active in Play Store, 1 package(s) detached, API 36"
check "log lines, Play Store uid not known yet: the last line decides, as before" out_has "hook=ok"
rm -f "$LOGSTUB_UID"

# A process of another app named com.android.vending, read before the real
# Play Store (whose hook was undone), must not hide the undo
fresh
pd add com.example.app
now=$(date +%s)
echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
echo "code=84021 name=44.1.20-31 changed=0 uid=10123" >"$PD_DATA_DIR/store"
echo "$now.100 1234 1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" >"$LOGSTUB"
rm -rf "${C:?}/proc" "${C:?}/proc2"
fake_proc "$C/proc" reverted
printf 'Name:\tcom.android.vending\nUid:\t10123\t10123\t10123\t10123\n' >"$C/proc/1234/status"
fake_proc "$C/proc2" hooked
mv "$C/proc2/1234" "$C/proc/1111"
printf 'Name:\tcom.android.vending\nUid:\t10999\t10999\t10999\t10999\n' >"$C/proc/1111/status"
PD_PROC=$C/proc pd status
check "other app's process with the Play Store's name: the undone hook is found" out_has "hook=reverted"
rm -f "$LOGSTUB"
rm -rf "${C:?}/proc2"

# A process whose status cannot be read (gone, or not a file), Play Store
# uid known: it is taken as the Play Store, as before, so its undone hook
# is found
for how in missing folder; do
    fresh
    pd add com.example.app
    now=$(date +%s)
    echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
    echo "code=84021 name=44.1.20-31 changed=0 uid=10123" >"$PD_DATA_DIR/store"
    echo "$now.100 1234 1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" >"$LOGSTUB"
    rm -rf "${C:?}/proc"
    fake_proc "$C/proc" reverted
    [ "$how" = folder ] && mkdir "$C/proc/1234/status"
    PD_PROC=$C/proc pd status
    check "process status $how, Play Store uid known: the undone hook is found" out_has "hook=reverted"
    rm -f "$LOGSTUB"
done

# pidof names a process of another app: it is not the running Play Store
# (here the test's shell plays it, with its real uid from /proc)
stub pidof <<'EOF2'
[ -n "$PD_TEST_PIDOF" ] && { echo "$PD_TEST_PIDOF"; exit 0; }
exit 1
EOF2
my_uid=$(sed -n 's/^Uid:[[:space:]]*\([0-9]*\).*/\1/p' /proc/$$/status)
fresh
pd add com.example.app
touch -t 200001010000 "$PD_DATA_DIR/detach.list"
echo "loaded=946000000 packages=1" >"$PD_DATA_DIR/status"
echo "hook=unknown api=0 at=946000000" >"$PD_DATA_DIR/hook"
echo "code=84021 name=44.1.20-31 changed=0 uid=$((my_uid % 100000 + 1))" >"$PD_DATA_DIR/store"
PD_TEST_PIDOF=$$ pd status
check "pidof names another app's process: not taken for the Play Store" grep -qx not_loaded=0 "$C/out"
echo "code=84021 name=44.1.20-31 changed=0 uid=$my_uid" >"$PD_DATA_DIR/store"
PD_TEST_PIDOF=$$ pd status
check "pidof names a process of the Play Store's uid: running without the module" grep -qx not_loaded=1 "$C/out"

# scan saves the Play Store's uid, also into a store file of an older
# version that has none (same version: nothing else changes)
fresh
echo "code=84021 name=44.1.20-31 changed=0" >"$PD_DATA_DIR/store"
PD_TEST_STORE_UID=10123 pd scan
check "scan: the Play Store's uid saved into an older store file" grep -qx "code=84021 name=44.1.20-31 changed=0 uid=10123" "$PD_DATA_DIR/store"
pd status
check "status: the Play Store's uid" grep -qx store_uid=10123 "$C/out"

# ---------------------------------------------------------------------------
# autodetach on: only apps installed from then on are detached automatically.
# The apps installed now are remembered under the scan lock before the flag
# is set (a scan running meanwhile would take them for new ones); when they
# cannot be remembered, nothing is turned on.
# ---------------------------------------------------------------------------

ad_apps() { # ad_apps <package...>: the user apps pm lists, sideloaded
    for p; do echo "package:$p  installer=com.google.android.packageinstaller"; done >"$PD_TEST_PM"
}
fresh
ad_apps com.example.old
pd scan
ad_apps com.example.old com.example.new
mkdir "$PD_DATA_DIR/scan.lock"
PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" autodetach on >"$C/ad.out" 2>&1 &
adpid=$!
sleep 1
check "autodetach on while a scan runs: not on before the scan ends" [ ! -e "$PD_DATA_DIR/auto-detach" ]
rmdir "$PD_DATA_DIR/scan.lock"
wait "$adpid"
check "autodetach on while a scan runs: on once the scan ended" \
    sh -c '[ "$1" = 0 ] && grep -qx "Auto-detach: on" "$2" && [ -e "$3" ]' sh $? "$C/ad.out" "$PD_DATA_DIR/auto-detach"
pd scan
check "autodetach on while a scan runs: an app installed before is not detached" list_is ""
check "autodetach on while a scan runs: no scan lock left" [ ! -e "$PD_DATA_DIR/scan.lock" ]

fresh
ad_apps com.example.old
pd scan
ad_apps com.example.old com.example.new
(PD_TEST_PM_FAIL=1; export PD_TEST_PM_FAIL; pd autodetach on)
check "autodetach on, installed apps unreadable: exit 1, not on" sh -c '[ "$1" = 1 ] && [ ! -e "$2" ]' sh $? "$PD_DATA_DIR/auto-detach"
pd scan
check "autodetach on, installed apps unreadable: an app installed before is not detached" list_is ""
pd autodetach on
ad_apps com.example.old com.example.new com.example.newer
(PD_TEST_PM_FAIL=1; export PD_TEST_PM_FAIL; pd autodetach on)
check "autodetach on again, installed apps unreadable: exit 1, stays on" sh -c '[ "$1" = 1 ] && [ -e "$2" ]' sh $? "$PD_DATA_DIR/auto-detach"
# pm lists no user app (the package manager is not ready): no snapshot
fresh
"$REAL_RM" -f "$PD_TEST_PM"
pd autodetach on
check "autodetach on, no installed app listed: exit 1, not on" sh -c '[ "$1" = 1 ] && [ ! -e "$2" ]' sh $? "$PD_DATA_DIR/auto-detach"
# the remembered apps cannot be renamed into place: no snapshot either, and
# the old one is kept
failing fail-mv mv
fresh
ad_apps com.example.old
pd scan
ad_apps com.example.old com.example.new
# (ahead of $STUBS, whose mv would come first through pd)
PATH="$STUBS/fail-mv:$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" autodetach on >"$C/out" 2>"$C/err"
check "autodetach on, remembered apps not saved: exit 1, not on" sh -c '[ "$1" = 1 ] && [ ! -e "$2" ]' sh $? "$PD_DATA_DIR/auto-detach"
check "autodetach on, remembered apps not saved: old ones kept, no temporary file" \
    sh -c '[ "$(cat "$1/seen.list")" = com.example.old ] && [ -z "$(ls "$1" | grep "\.tmp\.")" ]' sh "$PD_DATA_DIR"

# A scan that does not end: autodetach on gives up, turns nothing on and
# leaves the scan's lock alone
fresh
ad_apps com.example.old
mkdir "$PD_DATA_DIR/scan.lock"
pd autodetach on
check "autodetach on, scan lock held: exit 1, not on" sh -c '[ "$1" = 1 ] && [ ! -e "$2" ]' sh $? "$PD_DATA_DIR/auto-detach"
check "autodetach on, scan lock held: the error says why" err_has "a scan is running, try again"
check "autodetach on, scan lock held: the lock left alone" [ -d "$PD_DATA_DIR/scan.lock" ]
rmdir "$PD_DATA_DIR/scan.lock"

# play-detach scan: a scan that stopped (the installed apps or seen.list
# cannot be read; the watcher tries again) exits 1 and never says done; a
# normal scan still says done
fresh
ad_apps com.example.old
pd autodetach on
PATH="$STUBS/fail-grepq:$PATH" pd scan
check "scan, seen.list unreadable: exit 1, not done" sh -c '[ "$1" = 1 ] && ! grep -q "Scan done" "$2"' sh $? "$C/out"
(PD_TEST_PM_FAIL=1; export PD_TEST_PM_FAIL; pd scan)
check "scan, installed apps unreadable: exit 1, not done" sh -c '[ "$1" = 1 ] && ! grep -q "Scan done" "$2"' sh $? "$C/out"
pd scan
check "scan after the stopped ones: exit 0, done" sh -c '[ "$1" = 0 ] && grep -q "Scan done" "$2"' sh $? "$C/out"
"$REAL_RM" -f "$PD_TEST_PM"
pd scan
check "scan, no installed app listed: exit 1, not done" sh -c '[ "$1" = 1 ] && ! grep -q "Scan done" "$2"' sh $? "$C/out"

# ---------------------------------------------------------------------------
# A scan that cannot change the list (full, or busy for the whole wait)
# does not remember the new apps: they stay new, and a later scan detaches
# them once it can
# ---------------------------------------------------------------------------

fresh
ad_apps com.example.old
pd autodetach on
i=0
while [ $i -lt 2048 ]; do echo "com.example.f$i"; i=$((i + 1)); done >"$PD_DATA_DIR/detach.list"
ad_apps com.example.old com.example.new
pd scan
check "scan, list full: exit 1, not done" sh -c '[ "$1" = 1 ] && ! grep -q "Scan done" "$2"' sh $? "$C/out"
check "scan, list full: the new app not remembered, no temporary file" \
    sh -c '[ "$(cat "$1/seen.list")" = com.example.old ] && [ -z "$(ls "$1" | grep "\.tmp\.")" ]' sh "$PD_DATA_DIR"
grep -vx com.example.f0 "$PD_DATA_DIR/detach.list" >"$C/list"
cat "$C/list" >"$PD_DATA_DIR/detach.list"
pd scan
check "scan, list full: detached once there is room" sh -c '[ "$1" = 0 ] && grep -qx com.example.new "$2"' sh $? "$PD_DATA_DIR/detach.list"
# the list lock stays busy (its 10 s wait)
fresh
ad_apps com.example.old
pd autodetach on
ad_apps com.example.old com.example.new
mkdir "$PD_DATA_DIR/list.lock"
pd scan
check "scan, list busy: exit 1, the new app not remembered, no temporary file" \
    sh -c '[ "$1" = 1 ] && [ "$(cat "$2/seen.list")" = com.example.old ] && [ -z "$(ls "$2" | grep "\.tmp\.")" ]' sh $? "$PD_DATA_DIR"
check "scan, list busy: the lock left alone" [ -d "$PD_DATA_DIR/list.lock" ]
rmdir "$PD_DATA_DIR/list.lock"
pd scan
check "scan, list busy: detached once the list is free" sh -c '[ "$1" = 0 ] && grep -qx com.example.new "$2"' sh $? "$PD_DATA_DIR/detach.list"

# ---------------------------------------------------------------------------
# src/zygisk/main.cpp detach core: the list parser (parseList, isDetached,
# countEntries) and the binder check (ParcelReader, maybeDetach), copied out
# of the real main.cpp with the constants and globals they use and built
# with the host C++ compiler (tests/native_detach.cpp); the module build is
# untouched
# ---------------------------------------------------------------------------

if have c++; then
    ND=$WORK/native-detach
    mkdir -p "$ND"
    awk '/^constexpr /; /^struct Pkg \{/, /^};/; /^char\* g_listBuf/, /^size_t g_pkgCount/
        /^bool isPkgChar\(/, /^}/; /^void parseList\(/, /^}/; /^bool isDetached\(/, /^}/
        /^size_t countEntries\(/, /^}/; /^struct RawParcel \{/, /^};/; /^class ParcelReader \{/, /^};/
        /^using TransactFn/, /^bool g_checkSyst/; /^void maybeDetach\(/, /^}/' \
        "$ROOT/src/zygisk/main.cpp" >"$ND/detach_functions.inc"
    if [ "$(grep -c -e '^void parseList(' -e '^bool isDetached(' -e '^size_t countEntries(' \
        -e '^class ParcelReader {' -e '^void maybeDetach(' "$ND/detach_functions.inc")" = 5 ] &&
        c++ -std=c++20 -Wall -Wextra -Wno-unused -I "$ND" -o "$ND/native_detach" "$ROOT/tests/native_detach.cpp" >"$ND/build.log" 2>&1; then
        "$ND/native_detach" >"$ND/out" 2>&1
        nrc=$?
        while read -r r n; do
            case "$r" in
                ok) ok "native detach: $n" ;;
                FAIL) no "native detach: $n" ;;
            esac
        done <"$ND/out"
        grep -q '^ok parcel API 30+: a detached app is blanked$' "$ND/out" || no "native detach: test ran"
        [ "$nrc" = 0 ] || grep -q '^FAIL' "$ND/out" || no "native detach: test ended with $nrc"
    else
        sed 's/^/    /' "$ND/build.log" 2>/dev/null
        no "native detach: the detach functions copied out of main.cpp and built"
    fi
else
    skipped "native detach (no c++)"
fi

# The companion (root) sends the list and writes the status only for the
# Play Store's own uid: any app can name a process com.android.vending.
# companionHandler and its helpers are copied out of the real main.cpp and
# built with the host C++ compiler (tests/native_companion.cpp)
if have c++; then
    NC=$WORK/native-companion
    mkdir -p "$NC/run"
    awk '/^bool readAll\(/, /^}/; /^bool writeAll\(/, /^}/; /^size_t countEntries\(/, /^}/
        /^void writeStatus\(/, /^}/; /^bool storeUid\(/, /^}/; /^void companionHandler\(/, /^}/' \
        "$ROOT/src/zygisk/main.cpp" >"$NC/companion_functions.inc"
    if [ "$(grep -c -e '^bool readAll(' -e '^bool writeAll(' -e '^size_t countEntries(' \
        -e '^void writeStatus(' -e '^void companionHandler(' "$NC/companion_functions.inc")" = 5 ] &&
        c++ -std=c++20 -Wall -Wextra -Wno-unused -I "$NC" -o "$NC/native_companion" "$ROOT/tests/native_companion.cpp" >"$NC/build.log" 2>&1; then
        "$NC/native_companion" "$NC/run" >"$NC/out" 2>&1
        nrc=$?
        while read -r r n; do
            case "$r" in
                ok) ok "native companion: $n" ;;
                FAIL) no "native companion: $n" ;;
            esac
        done <"$NC/out"
        grep -q '^ok the Play Store.s process gets the list$' "$NC/out" || no "native companion: test ran"
        [ "$nrc" = 0 ] || grep -q '^FAIL' "$NC/out" || no "native companion: test ended with $nrc"
    else
        sed 's/^/    /' "$NC/build.log" 2>/dev/null
        no "native companion: the companion functions copied out of main.cpp and built"
    fi
else
    skipped "native companion (no c++)"
fi

# ---------------------------------------------------------------------------
# Self-check and status: the step read from the module's log line, "unknown"
# once no line came for a minute, each status line, and the notification for
# a failed step (once per step, again after the module worked)
# ---------------------------------------------------------------------------

# pidof that prints $PD_TEST_PIDOF when set (a running Play Store)
stub pidof <<'EOF2'
[ -n "$PD_TEST_PIDOF" ] && { echo "$PD_TEST_PIDOF"; exit 0; }
exit 1
EOF2
for c in "api:E PlayDetach: unsupported Android API level 28" \
    "field:E PlayDetach: field TRANSACTION_getApplicationEnabledSetting not found" \
    "binder:E PlayDetach: libbinder.so is not mapped" \
    "plt:E PlayDetach: PLT hook on IPCThreadState::transact failed" \
    "list:E PlayDetach: could not read the detach list from the companion"; do
    fresh
    pd add com.example.app
    now=$(date +%s)
    echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
    echo "$now.100 1234 1234 ${c#*:}" >"$LOGSTUB"
    pd status
    check "status: log line '${c#*: }' = step ${c%%:*}" sh -c 'grep -qx "hook=$2" "$1" && grep -qx "Problem: the module could not start in the Play Store (step: $2)." "$1"' sh "$C/out" "${c%%:*}"
done
rm -f "$LOGSTUB"
# No module line: nothing is stored during the first minute after the
# start, then "unknown", so the log is not read again
fresh
pd add com.example.app
now=$(date +%s)
echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
pd status
check "status: no log line yet, nothing stored" sh -c 'grep -qx hook=unknown "$1" && [ ! -e "$2" ]' sh "$C/out" "$PD_DATA_DIR/hook"
echo "loaded=$((now - 100)) packages=1" >"$PD_DATA_DIR/status"
pd status
check "status: no log line after a minute, unknown stored" grep -qx "hook=unknown api=0 at=$((now - 100))" "$PD_DATA_DIR/hook"

# The status lines (the self-check result of the start is stored, no Play
# Store process in the fake /proc)
status_line() { # status_line <expected line>: pd status prints it
    PD_PROC=$C/noproc pd status && grep -qxF -- "$1" "$C/out"
}
fresh
mkdir -p "$C/noproc"
pd add com.example.app
pd status
check "status: no Play Store start yet" status_line "The Play Store has not loaded the list yet."
lt=$(stat -c %Y "$PD_DATA_DIR/detach.list")
echo "loaded=$lt packages=1" >"$PD_DATA_DIR/status"
echo "hook=ok api=36 at=$lt" >"$PD_DATA_DIR/hook"
check "status: started after the list was saved = active" status_line "Active: the Play Store uses the current list."
echo "loaded=$((lt - 100)) packages=1" >"$PD_DATA_DIR/status"
echo "hook=ok api=36 at=$((lt - 100))" >"$PD_DATA_DIR/hook"
check "status: list saved after the start = applies at the next start" status_line "The list changed, it applies when the Play Store opens."
echo "code=84021 name=44.1 changed=$((lt - 50))" >"$PD_DATA_DIR/store"
check "status: Play Store updated after the start" status_line "The Play Store was updated, the module is checked when it opens."
check "status: Play Store version and update time" sh -c 'grep -qx store_version=44.1 "$1" && grep -qx "store_changed=$2" "$1"' sh "$C/out" "$((lt - 50))"
# A Play Store that runs (here: this test's shell) and started after the
# list was saved, with no module report from that start: not loaded
fresh
pd add com.example.app
touch -t 200001010000 "$PD_DATA_DIR/detach.list"
echo "loaded=946000000 packages=1" >"$PD_DATA_DIR/status"
echo "hook=unknown api=0 at=946000000" >"$PD_DATA_DIR/hook"
PD_TEST_PIDOF=$$ pd status
check "status: Play Store running without the module = not loaded" sh -c 'grep -qx not_loaded=1 "$1" && grep -qxF "Problem: the module did not load in the running Play Store. Is Zygisk active?" "$1"' sh "$C/out"
pd status
check "status: no Play Store running = not_loaded 0" grep -qx not_loaded=0 "$C/out"

# The notification for a failed step: once per step, and again after the
# module worked in between
fresh
mkdir -p "$C/noproc"
pd add com.example.app
now=$(date +%s)
echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
step_notes() { grep -c "^su 2000 -c cmd notification post.*(step: $1)" "$WORK/calls.log"; }
echo "hook=field api=0 at=$now" >"$PD_DATA_DIR/hook"
PD_PROC=$C/noproc pd check
check "check: a failed step is notified" [ "$(step_notes field)" = 1 ]
PD_PROC=$C/noproc pd check
check "check: the same step is not notified again" [ "$(step_notes field)" = 1 ]
echo "hook=plt api=0 at=$now" >"$PD_DATA_DIR/hook"
PD_PROC=$C/noproc pd check
check "check: another step is notified" [ "$(step_notes plt)" = 1 ]
echo "hook=ok api=36 at=$now" >"$PD_DATA_DIR/hook"
PD_PROC=$C/noproc pd check
check "check: working again clears the note" [ ! -e "$PD_DATA_DIR/notified" ]
echo "hook=plt api=0 at=$now" >"$PD_DATA_DIR/hook"
PD_PROC=$C/noproc pd check
check "check: the step after the module worked is notified again" [ "$(step_notes plt)" = 2 ]

# ---------------------------------------------------------------------------
# post-fs-data.sh: on Magisk the Play Store leaves the DenyList (Zygisk does
# not load modules into apps on it); KernelSU and APatch have none
# ---------------------------------------------------------------------------

for mgr in magisk KSU APATCH; do
    fresh
    case "$mgr" in
        magisk) (unset KSU APATCH; PATH="$STUBS:$PATH" "$SH" "$ROOT/module/post-fs-data.sh") ;;
        KSU) PATH="$STUBS:$PATH" KSU=true "$SH" "$ROOT/module/post-fs-data.sh" ;;
        APATCH) PATH="$STUBS:$PATH" APATCH=true "$SH" "$ROOT/module/post-fs-data.sh" ;;
    esac
    if [ "$mgr" = magisk ]; then
        check "post-fs-data: Magisk, Play Store removed from the DenyList" grep -qx 'magisk --denylist rm com.android.vending' "$WORK/calls.log"
    else
        check "post-fs-data: $mgr, Magisk not called" not grep -q '^magisk' "$WORK/calls.log"
    fi
done

# ---------------------------------------------------------------------------
# autobackup: show, off (no automatic backup after a change), on (back on
# and saved right away), a wrong argument
# ---------------------------------------------------------------------------

fresh
AB=$PD_STORAGE/Play-Detach/play-detach-auto.txt
pd autobackup
check "autobackup: on by default, names the file" sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Automatic backup: on, $3" ]' sh $? "$C/out" "$AB"
pd autobackup off
check "autobackup off: exit 0, says off" sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Automatic backup: off" ]' sh $? "$C/out"
pd add com.example.app
check "autobackup off: a change saves no automatic backup" [ ! -e "$AB" ]
pd autobackup
check "autobackup: off is remembered" grep -qx "Automatic backup: off" "$C/out"
pd autobackup on
check "autobackup on: exit 0, says on" sh -c '[ "$1" = 0 ] && grep -qx "Automatic backup: on, $3" "$2"' sh $? "$C/out" "$AB"
check "autobackup on: the list is saved right away" grep -qx com.example.app "$AB"
pd autobackup maybe
check "autobackup: a wrong argument is refused" sh -c '[ "$1" = 1 ] && grep -qF "use: autobackup [on|off]" "$2"' sh $? "$C/err"
# the setting cannot be changed: exit 1 with the setting named, and it
# stays as it was (the WebUI puts its switch back on exit 1)
failing fail-rm rm
failing fail-touch touch
pd autobackup off
PATH="$STUBS/fail-rm:$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" autobackup on >"$C/out" 2>"$C/err"
check "autobackup on, flag not removed: exit 1, stays off" \
    sh -c '[ "$1" = 1 ] && grep -qF "autobackup on: cannot remove" "$2" && [ -e "$3" ]' sh $? "$C/err" "$PD_DATA_DIR/no-auto-backup"
pd autobackup on
PATH="$STUBS/fail-touch:$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" autobackup off >"$C/out" 2>"$C/err"
check "autobackup off, flag not written: exit 1, stays on" \
    sh -c '[ "$1" = 1 ] && grep -qF "autobackup off: cannot write" "$2" && [ ! -e "$3" ]' sh $? "$C/err" "$PD_DATA_DIR/no-auto-backup"
: >"$PD_DATA_DIR/auto-detach"
PATH="$STUBS/fail-rm:$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" autodetach off >"$C/out" 2>"$C/err"
check "autodetach off, flag not removed: exit 1, stays on" \
    sh -c '[ "$1" = 1 ] && grep -qF "autodetach off: cannot remove" "$2" && [ -e "$3" ]' sh $? "$C/err" "$PD_DATA_DIR/auto-detach"
"$REAL_RM" -f "$PD_DATA_DIR/auto-detach"

# ---------------------------------------------------------------------------
# Installer language: the one chosen in the WebUI (lang file), else the
# phone's (system_locales, then persist.sys.locale); its messages and the
# module description in the root manager follow it, and the description is
# the one the WebUI writes (module_description in i18n.js)
# ---------------------------------------------------------------------------

# settings and getprop that answer a locale when asked to
stub settings <<'EOF2'
[ "$*" = "get system system_locales" ] && [ -n "$PD_TEST_LOCALES" ] && echo "$PD_TEST_LOCALES"
exit 0
EOF2
stub getprop <<'EOF2'
case "$1" in
    sys.boot_completed) echo 1 ;;
    persist.sys.locale) [ -z "$PD_TEST_PROP_LOCALE" ] || echo "$PD_TEST_PROP_LOCALE" ;;
esac
exit 0
EOF2
# lang_case <lang file or -> <system_locales> <persist.sys.locale> <expected en|ru|zh>
lang_case() {
    fresh
    [ "$1" = - ] || echo "$1" >"$PD_DATA_DIR/lang"
    (
        PD_TEST_LOCALES=${2#-} PD_TEST_PROP_LOCALE=${3#-}
        export PD_TEST_LOCALES PD_TEST_PROP_LOCALE
        install_module
    )
    case "$4" in
        en) line="Stops Play Store updates for the apps you choose" ;;
        ru) line="Не даёт Play Маркету обновлять выбранные приложения" ;;
        zh) line="阻止 Play 商店更新你选择的应用" ;;
    esac
    desc=$(sed -n 's/^description=//p' "$C/mp/module.prop")
    if [ "$4" = en ]; then want=$(sed -n 's/^description=//p' "$ROOT/module/module.prop"); else
        want=$(awk -v l="$4" '$0 ~ "^  const " l " = \\{" { in_l = 1 } in_l && /^    module_description: "/ { sub(/^    module_description: "/, ""); sub(/",$/, ""); print; exit }' "$ROOT/module/webroot/i18n.js")
    fi
    check "install language ($1, $2, $3): messages in $4" grep -qxF "  $line" "$C/install.log"
    check "install language ($1, $2, $3): description in $4" sh -c '[ -n "$1" ] && [ "$1" = "$2" ]' sh "$desc" "$want"
}
lang_case ru en-US - ru
lang_case zh - - zh
lang_case en zh-CN - en
lang_case - zh-CN,en-US - zh
lang_case - null ru-RU ru
lang_case xx en-US - en

# ---------------------------------------------------------------------------
# Messages of add, remove and import say what happened: an app already
# detached, one that was not on the list, import without a file (the exit
# status and the list change stay as before)
# ---------------------------------------------------------------------------

fresh
pd add com.example.a
pd add com.example.a com.example.b
check "add: already detached is said, the new one detached" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Already detached: com.example.a
Detached: com.example.b" ]' sh $? "$C/out"
check "add: list after an already detached app" list_is "com.example.a
com.example.b"
pd remove com.example.b com.example.x
check "remove: not on the list is said, the listed one re-attached" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Re-attached: com.example.b
Not on the list: com.example.x" ]' sh $? "$C/out"
check "remove: list after an app not on the list" list_is com.example.a
pd clear
pd remove com.example.a
check "remove from an empty list: not on the list" sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Not on the list: com.example.a" ]' sh $? "$C/out"
pd import
check "import without a file: usage, exit 1" sh -c '[ "$1" = 1 ] && grep -qxF "Error: use: import <file>" "$2"' sh $? "$C/err"

echo "passed $pass, failed $fail, skipped $skip"
[ "$fail" = 0 ]
