#!/usr/bin/env bash
# NoteSnap RAM-only backup SELF-TEST (revision 4). Uses ONLY fake data in local,
# disposable Supabase stacks; it never connects to production and asks for no credentials.
# Run in a NEW terminal:   bash ~/notesnap-ram-selftest.sh
# The blocks between "BEGIN VERBATIM" and "END VERBATIM" are the exact proposed production blocks;
# the only lines between them are a few "(self-test)" echo lines that print what E3 created.
set -o pipefail
export SUPABASE_TELEMETRY_DISABLED=1   # Supabase CLI telemetry off for every command in this test
say() { printf '\n=== %s ===\n' "$*"; }
fail() { echo "SELF-TEST FAILED: $*" >&2; exit 1; }
ident() { stat -c %d:%i:%W "$1" 2>/dev/null; }   # device:inode:birth time - identifies one particular file or folder

say "S0. Preflight (nothing is created or deleted until every check passes)"
[ -z "${PGPASSWORD:-}" ] && [ -z "${DB_URL:-}" ] || fail "PGPASSWORD or DB_URL is set in this window; open a new terminal"
command -v supabase >/dev/null && command -v docker >/dev/null && command -v psql >/dev/null && command -v age >/dev/null && command -v findmnt >/dev/null || fail "supabase, docker, psql, age or findmnt is missing"
docker info >/dev/null 2>&1 || fail "Docker is not running"
[ ! -e "$HOME/.notesnap-run" ] || fail "~/.notesnap-run exists (an unfinished backup run); run block Z first; nothing was changed"
[ -z "$(ls -A "$HOME/notesnap-backup" 2>/dev/null)" ] || fail "~/notesnap-backup is not empty; nothing was changed"
for p in /dev/shm/notesnap-ram /dev/shm/notesnap-restore-files; do [ ! -e "$p" ] || fail "$p already exists; nothing was changed"; done
! (exec 3<>/dev/tcp/127.0.0.1/54322) 2>/dev/null || fail "something already listens on port 54322 (another Supabase project?); stop it first; nothing was changed"
if [ "$(id -u)" = 0 ]; then SUDO=""; elif sudo -n true 2>/dev/null; then SUDO="sudo -n"; else fail "needs passwordless sudo to search the disk (read-only); nothing was changed"; fi
command -v ss >/dev/null && command -v hostname >/dev/null || fail "ss or hostname is missing (needed to check network exposure); nothing was changed"
for p in 54321 54322 54323 54324 54327; do ! (exec 3<>/dev/tcp/127.0.0.1/$p) 2>/dev/null || fail "something already listens on port $p (another Supabase project?); stop it first; nothing was changed"; done
# A port can also be blocked for up to 60 s by a closed connection that used it (TCP TIME-WAIT); wait for that to clear.
ports_busy() { ss -Htan '( sport >= :54321 and sport <= :54327 )' | grep -q .; }
! ports_busy || { echo "waiting up to 70 seconds for ports 54321-54327 to be released by recently closed connections"; for i in $(seq 70); do ports_busy || break; sleep 1; done; }
! ports_busy || fail "ports 54321-54327 are still in use by: $(ss -Htan '( sport >= :54321 and sport <= :54327 )' | awk '{print $1, $4}' | sort -u | head -3 | tr '\n' ' '); nothing was changed"
echo "preflight OK: no backup run record, ~/notesnap-backup is empty or absent, no RAM folders, ports 54321-54327 free"

# Ownership. Every Docker resource this test creates carries a label with a random ID made now;
# every folder/file it creates is recorded by its identity (device:inode:birth time) at creation.
# Cleanup removes ONLY those. Names are never used to decide what to delete.
STID=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n'); SRCP="notesnap-selftest-src-${STID:0:8}"; STDIR="$HOME/notesnap-selftest-${STID:0:8}"
SRC="supabase_db_$SRCP"; SRCNET="notesnap-selftest-net-${STID:0:8}"; SRCURL='postgresql://postgres:postgres@127.0.0.1:54322/postgres'
ST_OWNED=()            # "identity path" of folders this test created (output files are recorded by the blocks themselves)
BEFORE_C=$(docker ps -aq --no-trunc | sort); BEFORE_V=$(docker volume ls -q | sort); BEFORE_N=$(docker network ls -q --no-trunc | sort)
[ -d "$HOME/notesnap-backup" ] && HAD_BACKUP_DIR=1 || HAD_BACKUP_DIR=0
START_EPOCH=$(date +%s)
tel_state() { [ -e "$HOME/.supabase/telemetry.json" ] || { echo absent; return; }; tr -d ' \t\r\n' < "$HOME/.supabase/telemetry.json" | grep -oE '"(consent|enabled|device_id|distinct_id)":("[^"]*"|true|false)' | sed 's/^"consent":"granted"$/"enabled":true/; s/^"consent":"denied"$/"enabled":false/' | sort; }  # the opt-in setting and identity only: with telemetry off, the CLI still refreshes the session fields of an existing file and rewrites its older format ("consent":"granted") as the newer one ("enabled":true)
TEL_BEFORE=$(tel_state)
DS_TMP=""; DS_INCOMPLETE=""
CANARY="NSCANARY$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
PASSED=""
echo "self-test id $STID: source project $SRCP, folder $STDIR"

remove_source() {  # the fake source stack: only resources carrying this test's labels
  local x
  for x in $(docker ps -aq --no-trunc --filter "label=com.supabase.cli.project=$SRCP"); do docker rm -f "$x" >/dev/null; done
  for x in $(docker volume ls -q --filter "label=com.supabase.cli.project=$SRCP"; docker volume ls -q --filter "label=notesnap.selftest=$STID"); do docker volume rm -f "$x" >/dev/null; done
  for x in $( { docker network ls -q --no-trunc --filter "label=com.supabase.cli.project=$SRCP"; docker network ls -q --no-trunc --filter "label=notesnap.selftest=$STID"; } | sort -u); do docker network rm "$x" >/dev/null; done
}
ours_left() {  # count Docker resources that carry this test's or this backup run's labels
  local rid p; rid=${RUN_ID:-$(cat "$HOME/.notesnap-run/run-id" 2>/dev/null)}; p="notesnap-restore-${rid:0:8}"
  { docker ps -aq --filter "label=com.supabase.cli.project=$SRCP"; docker volume ls -q --filter "label=com.supabase.cli.project=$SRCP"; docker volume ls -q --filter "label=notesnap.selftest=$STID"; docker network ls -q --filter "label=com.supabase.cli.project=$SRCP"; docker network ls -q --filter "label=notesnap.selftest=$STID"
    if [ -n "$rid" ]; then docker ps -aq --filter "label=com.supabase.cli.project=$p"; docker volume ls -q --filter "label=com.supabase.cli.project=$p"; docker volume ls -q --filter "label=notesnap.run=$rid"; docker network ls -q --filter "label=com.supabase.cli.project=$p"; docker network ls -q --filter "label=notesnap.run=$rid"; fi; } | sort -u | grep -c .
}
run_block_Z() {  # the exact text of proposed block Z (generated from the same file), in a subshell
  (
unset PGPASSWORD DB_URL; cd "$HOME" || exit 1;
R="$HOME/.notesnap-run"; RID=$(cat "$R/run-id" 2>/dev/null);
if ! [[ "$RID" =~ ^[0-9a-f]{16}$ ]]; then echo "Z: no backup run record (~/.notesnap-run), so nothing is known to belong to a run; nothing was removed"; elif ! docker info >/dev/null 2>&1; then echo "Z: Docker is not responding; nothing was removed - start Docker (or restart the Codespace) and run Z again"; else
P="notesnap-restore-${RID:0:8}";
for c in $(docker ps -aq --no-trunc --filter "label=com.supabase.cli.project=$P"); do docker rm -f "$c" >/dev/null; done;
for v in $( { docker volume ls -q --filter "label=com.supabase.cli.project=$P"; docker volume ls -q --filter "label=notesnap.run=$RID"; } | sort -u); do docker volume rm -f "$v" >/dev/null; done;
for n in $( { docker network ls -q --no-trunc --filter "label=com.supabase.cli.project=$P"; docker network ls -q --no-trunc --filter "label=notesnap.run=$RID"; } | sort -u); do docker network rm "$n" >/dev/null; done;
left=0;
while read -r kind id path; do
case "$kind $path" in "dir /dev/shm/notesnap-ram"|"dir /dev/shm/notesnap-restore-files"|"dir $HOME/$P"|"file $HOME"/notesnap-backup/notesnap-db-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9].tar.age.partial) ;; "output "*|"intent "*) continue;; *) echo "Z: ignoring an unexpected record line"; continue;; esac;
[ -e "$path" ] || continue;
if [ "$(stat -c %d:%i:%W "$path")" = "$id" ]; then rm -rf -- "$path"; [ ! -e "$path" ] || { echo "Z: could not remove $path"; left=$((left+1)); }; else echo "Z: $path was not created by this run; not removed"; fi;
done < "$R/owned";
while read -r kind id path; do [ "$kind" = intent ] && [ -e "$path" ] || continue;
awk -v p="$path" '$1 != "intent" { s = $0; sub(/^[^ ]+ [^ ]+ /, "", s); if (s == p) f = 1 } END { exit !f }' "$R/owned" && continue;
echo "Z: NOTE $path exists but was never recorded as this run's: a step was interrupted right after creating it (it was still empty then) or someone else made it; not removed - if it is empty, delete it yourself";
done < "$R/owned";
dl=$( { docker ps -aq --filter "label=com.supabase.cli.project=$P"; docker volume ls -q --filter "label=com.supabase.cli.project=$P"; docker volume ls -q --filter "label=notesnap.run=$RID"; docker network ls -q --filter "label=com.supabase.cli.project=$P"; docker network ls -q --filter "label=notesnap.run=$RID"; } | sort -u | grep -c .);
if [ "$dl" = 0 ] && [ "$left" = 0 ]; then rm -rf -- "$R"; echo "Z done for run $RID: its Docker resources and folders are removed; run record deleted";
else echo "Z INCOMPLETE for run $RID: $dl Docker resources and $left folders/files left; run record kept - run Z again, then tell Claude"; fi;
fi;
  )
}
collect_outputs() {  # output files the blocks recorded in the run record (read before block Z deletes the record)
  local e id path
  [ -f "$HOME/.notesnap-run/owned" ] || return 0
  while read -r e id path; do [ "$e" = output ] && ! printf '%s\n' "${ST_OWNED[@]}" | grep -qxF "$id $path" && ST_OWNED+=("$id $path"); done < "$HOME/.notesnap-run/owned"
}
cleanup_selftest() {
  trap - EXIT INT TERM HUP; set +e
  local e id path unproven=""
  cd "$HOME" || cd /
  [ -n "$DS_TMP" ] && rm -rf -- "$DS_TMP"   # the disk search's own lists of file names (in RAM)
  remove_source
  # A backup run record can only have been made by this run's C2: preflight confirmed there was none.
  # Output files the blocks recorded (manifests, archive, checksums) are deliverables that Z keeps; the test removes them.
  collect_outputs
  [ -e "$HOME/.notesnap-run" ] && { echo "running block Z for this run's backup resources:"; run_block_Z; }
  for e in "${ST_OWNED[@]}"; do id=${e%% *}; path=${e#* }
    [ -e "$path" ] && { [ "$(ident "$path")" = "$id" ] && rm -rf -- "$path" || echo "NOTE: $path was replaced by something else; not removed"; }; done
  for path in "$HOME"/notesnap-backup/production-manifest-before.txt "$HOME"/notesnap-backup/production-manifest-after.txt "$HOME"/notesnap-backup/notesnap-db-*.tar.age "$HOME"/notesnap-backup/notesnap-db-*.tar.age.partial "$HOME"/notesnap-backup/SHA256SUMS "$HOME"/notesnap-backup/restored-manifest.txt "$HOME"/notesnap-backup/f3-result.txt; do
    [ -e "$path" ] && unproven="$unproven $path"; done
  [ -z "$unproven" ] || { echo "WARNING: not removed, because there is no record that this run created them:$unproven - check them and delete them yourself"; PASSED=""; }
  [ "$HAD_BACKUP_DIR" = 0 ] && rmdir "$HOME/notesnap-backup" 2>/dev/null   # only if empty
  local mc mv mn
  mc=$(comm -23 <(echo "$BEFORE_C") <(docker ps -aq --no-trunc | sort) | grep -c .); mv=$(comm -23 <(echo "$BEFORE_V") <(docker volume ls -q | sort) | grep -c .); mn=$(comm -23 <(echo "$BEFORE_N") <(docker network ls -q --no-trunc | sort) | grep -c .)
  if [ "$mc$mv$mn" = 000 ]; then echo "pre-existing Docker resources untouched: $(echo "$BEFORE_C" | grep -c .) containers, $(echo "$BEFORE_V" | grep -c .) volumes, $(echo "$BEFORE_N" | grep -c .) networks all still present"
  else echo "WARNING: pre-existing resources missing after the run: $mc containers, $mv volumes, $mn networks - tell Claude"; PASSED=""; fi
  local left; left=$(ours_left)
  [ "$left" = 0 ] || { echo "WARNING: $left Docker resources labelled for this test or its backup run were left behind - tell Claude"; PASSED=""; }
  [ ! -e "$HOME/.notesnap-run" ] && [ ! -e "$STDIR" ] && [ ! -e /dev/shm/notesnap-ram ] && [ ! -e /dev/shm/notesnap-restore-files ] || { echo "WARNING: a test folder or the run record was left behind - tell Claude"; PASSED=""; }
  if [ "$(tel_state)" != "$TEL_BEFORE" ]; then echo "WARNING: the Supabase CLI telemetry file was created, or changed beyond its session fields, during the test - tell Claude"; PASSED=""
  elif [ "$TEL_BEFORE" = absent ]; then echo "Supabase CLI telemetry file not created (telemetry was off)"
  else echo "Supabase CLI telemetry file: its setting and device ID are unchanged; the CLI only refreshed its session fields or format, as it does to an existing file even with telemetry off (telemetry was off)"; fi
  [ -n "$PASSED" ] && echo "SELF-TEST PASSED - all fake data and test resources removed" || echo "SELF-TEST DID NOT PASS - this test's resources were removed; send Claude the last STOP, FAILED, WARNING or NOTE line"
}
trap cleanup_selftest EXIT
trap 'echo "interrupted" >&2; exit 130' INT TERM HUP

ram_proof() {  # $1 = database container (its volume has the same name), $2 = connection URL
  [ "$(docker volume inspect -f '{{index .Options "type"}}' "$1" 2>/dev/null)" = tmpfs ] || fail "volume $1 is not tmpfs"
  [ "$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql/data"}}{{.Name}}{{end}}{{end}}' "$1")" = "$1" ] || fail "$1 does not keep its data on volume $1"
  [ "$(psql "$2" -X -A -t -c 'show data_directory')" = /var/lib/postgresql/data ] || fail "unexpected data directory in $1"
  [ "$(docker exec "$1" stat -f -c %T /var/lib/postgresql/data)" = tmpfs ] || fail "data directory of $1 is not on tmpfs"
  [ "$(docker exec "$1" stat -L -f -c %T /var/lib/postgresql/data/pg_wal)" = tmpfs ] || fail "WAL of $1 is not on tmpfs"
  [ "$(psql "$2" -X -A -t -c "select count(*) from pg_tablespace where spcname not in ('pg_default','pg_global')")" = 0 ] || fail "$1 has an extra tablespace"
  echo "RAM proof for $1: volume is tmpfs, data directory and WAL are on tmpfs, no other tablespaces"
}
ds_errors() {  # $1 = error output of find or grep. Files deleted while the search ran are listed apart; anything else is a PROBLEM.
  local line p
  while IFS= read -r line; do
    p=$(printf '%s\n' "$line" | sed -n "s/^find: '\(.*\)': No such file or directory\$/\1/p; s/^grep: \(.*\): No such file or directory\$/\1/p")
    [ -n "$p" ] || p=$(printf '%s\n' "$line" | sed -n "s/^grep: \(.*\): Invalid argument\$/\1/p")
    if [ -n "$p" ] && ! $SUDO test -e "$p"; then printf '%s\n' "$p" >> "$DS_TMP/vanished"
    elif [ -n "$p" ] && [ "$(findmnt -n -o FSTYPE,TARGET --mountpoint "$p" 2>/dev/null)" = "nsfs $p" ]; then printf '%s\n' "$p" >> "$DS_TMP/nsfs"   # a namespace handle bind-mounted as a file, not a file with contents
    else printf '%s\n' "$line" >> "$DS_TMP/problems"; fi
  done < "$1"
}
deleted_open_scan() {  # files deleted but still held open: /proc/<pid>/fd links whose target ends in " (deleted)". Sets DO_COUNT and DO_HITS; problems go to $DS_TMP.
  local f rc; DO_COUNT=0; DO_HITS=()
  $SUDO env LC_ALL=C find /proc/[0-9]*/fd -mindepth 1 -maxdepth 1 -lname '* (deleted)' -print0 > "$DS_TMP/list" 2> "$DS_TMP/err"; rc=$?
  ds_errors "$DS_TMP/err"; [ "$rc" = 0 ] || [ -s "$DS_TMP/err" ] || echo "find in /proc exited $rc without a message" >> "$DS_TMP/problems"
  DO_COUNT=$(tr -cd '\0' < "$DS_TMP/list" | wc -c)
  while IFS= read -r -d '' f; do
    $SUDO grep -q -F -- "$CANARY" "$f" 2>> "$DS_TMP/err2"; rc=$?
    [ "$rc" = 0 ] && DO_HITS+=("$f")
    [ "$rc" -le 1 ] || { $SUDO test -e "$f" && echo "cannot read $f" >> "$DS_TMP/problems" || echo "$f" >> "$DS_TMP/vanished"; }
  done < "$DS_TMP/list"
}
disk_search() {  # $1 = label. Searches every file on a disk-backed mount that was written or changed since the test began.
  local hits=0 fs src target opts loc desc f n=0 c rc checked=0 skipped=() locs=() mounts np nv
  DS_TMP=$(mktemp -d /dev/shm/notesnap-selftest-search.XXXXXX) || fail "$1: cannot make a RAM folder for the search's file lists"
  : > "$DS_TMP/vanished"; : > "$DS_TMP/problems"; : > "$DS_TMP/nsfs"; prune=()
  mounts=$(findmnt -n -r -o FSTYPE,SOURCE,TARGET,OPTIONS) && [ -n "$mounts" ] || fail "$1: could not list the mounts, so the disk search could not run"
  while read -r fs src target opts; do
    target=$(printf '%b' "$target"); src=$(printf '%b' "$src")
    case "$fs" in tmpfs|ramfs|devtmpfs|proc|sysfs|devpts|mqueue|cgroup|cgroup2|securityfs|pstore|bpf|debugfs|tracefs|configfs|fusectl|hugetlbfs|autofs|binfmt_misc|nsfs|efivarfs|selinuxfs|rpc_pipefs) skipped+=("$fs:$target"); prune+=(-path "$target" -o); continue;; esac
    # Overlays are searched through their own mount point (the merged view: writable layer + image layers).
    # The upperdir path in the mount options is a path in the namespace that made the mount; the same path
    # here can be a different folder, so it is never used.
    if [ "$fs" = overlay ]; then locs+=("$target	overlay at $target (merged view, includes its writable layer)"); continue; fi
    locs+=("$target	$fs $src at $target")
  done <<< "$mounts"
  prune+=(-false)
  printf '%s\n' "${locs[@]}" | grep -q $'^/\t' || fail "$1: the root filesystem is not among the disk-backed locations, so the search cannot be trusted"
  echo "disk search ($1): files written or changed since $(date -d "@$START_EPOCH" '+%H:%M:%S') on these disk-backed locations:"
  while IFS=$'\t' read -r loc desc; do
    [ -n "$loc" ] || continue; n=$((n+1))
    $SUDO env LC_ALL=C find "$loc" -xdev \( "${prune[@]}" \) -prune -o -type f -newerct "@$((START_EPOCH-1))" -print0 > "$DS_TMP/list" 2> "$DS_TMP/err"; rc=$?
    np=$(wc -l < "$DS_TMP/problems"); ds_errors "$DS_TMP/err"
    [ "$rc" = 0 ] || [ -s "$DS_TMP/err" ] || echo "find exited $rc without a message" >> "$DS_TMP/problems"
    c=$(tr -cd '\0' < "$DS_TMP/list" | wc -c); checked=$((checked+c))
    if [ "$c" -gt 0 ]; then
      $SUDO env LC_ALL=C xargs -0 -r sh -c 'grep -l -F -Z -- "$0" "$@"; [ "$?" -le 1 ]' "$CANARY" < "$DS_TMP/list" > "$DS_TMP/hits" 2> "$DS_TMP/err"; rc=$?
      ds_errors "$DS_TMP/err"
      [ "$rc" = 0 ] || [ -s "$DS_TMP/err" ] || echo "grep failed (exit $rc) without a message" >> "$DS_TMP/problems"
      while IFS= read -r -d '' f; do echo "  CANARY FOUND ON DISK: $f"; hits=$((hits+1)); done < "$DS_TMP/hits"
    fi
    echo "  searched: $desc - $c new or changed files$( [ "$(wc -l < "$DS_TMP/problems")" = "$np" ] || echo ", NOT COMPLETE")"
  done < <(printf '%s\n' "${locs[@]}" | sort -t $'\t' -u -k1,1)
  deleted_open_scan
  for f in "${DO_HITS[@]}"; do echo "  CANARY IN DELETED-BUT-OPEN FILE: $f"; hits=$((hits+1)); done
  echo "  searched: $DO_COUNT deleted-but-still-open files of running processes"
  echo "  not searched (RAM or kernel pseudo-filesystems, which never reach disk): $(printf '%s\n' "${skipped[@]}" | cut -d: -f1 | sort | uniq -c | awk '{printf "%s %s, ", $1, $2}' | sed 's/, $//')"
  np=$(grep -c . "$DS_TMP/problems"); nv=$(grep -c . "$DS_TMP/vanished")
  [ ! -s "$DS_TMP/nsfs" ] || echo "  skipped $(sort -u "$DS_TMP/nsfs" | grep -c .) namespace handles that appeared during the search (kernel objects mounted as files; they hold no file contents)"
  [ "$np" = 0 ] || { echo "  PROBLEMS ($np) - these places could not be searched:"; head -n 20 "$DS_TMP/problems" | sed 's/^/    /'; }
  [ "$nv" = 0 ] || { echo "  deleted while the search ran ($nv; their contents could not be checked):"; head -n 20 "$DS_TMP/vanished" | sed 's/^/    /'; }
  rm -rf -- "$DS_TMP"; DS_TMP=""
  [ "$hits" = 0 ] || fail "$1: fake production data reached the disk"
  if [ "$np" != 0 ]; then echo "disk search ($1): INCOMPLETE - $np problems above; this is NOT a clean result"; DS_INCOMPLETE="$DS_INCOMPLETE [$1]"; return 0; fi
  echo "disk search ($1): no fake data in the $checked new or changed files on $n locations, nor in deleted-but-open files. NOT covered: $nv files deleted while the search ran (listed above if any), files written and deleted before it, and storage outside this environment"
}
docker_log_search() {  # $1 = label
  local c n out total=0 bad=0
  for c in $(docker ps -aq); do out=$(docker logs "$c" 2>&1) || { echo "  PROBLEM: could not read the logs of container $c: $(printf '%s' "$out" | tail -n 1)"; bad=$((bad+1)); continue; }
    n=$(printf '%s\n' "$out" | grep -c -F -- "$CANARY"); total=$((total+n)); done
  [ "$total" = 0 ] || fail "$1: fake data found in Docker container logs"
  [ "$bad" = 0 ] || { echo "docker log search ($1): INCOMPLETE - $bad containers' logs could not be read; NOT a clean result"; DS_INCOMPLETE="$DS_INCOMPLETE [$1 logs]"; return 0; }
  echo "docker log search ($1): no fake data in the logs of $(docker ps -aq | wc -l) containers"
}
DROOT=$(docker info -f '{{.DockerRootDir}}' 2>/dev/null)
if [ -n "$DROOT" ] && $SUDO test -d "$DROOT"; then echo "Docker storage $DROOT is inside this environment, on $(findmnt -n -o FSTYPE,TARGET -T "$DROOT" | tr -s ' ' | sed 's/ / mounted at /'): the disk search covers it"
else echo "NOTE: Docker storage ($DROOT) is NOT visible here (Docker runs outside this environment); container logs are checked only with 'docker logs'"; fi

say "S0b. Check that the deleted-but-open file search finds the canary (fake data, RAM only)"
DS_TMP=$(mktemp -d /dev/shm/notesnap-selftest-search.XXXXXX) || fail "cannot make a RAM folder for the deleted-but-open check"
: > "$DS_TMP/vanished"; : > "$DS_TMP/problems"; : > "$DS_TMP/nsfs"
printf 'x %s\n' "$CANARY" > "$DS_TMP/probe" && exec {PFD}< "$DS_TMP/probe" && rm -- "$DS_TMP/probe" || fail "could not open and delete the deleted-but-open test file"
echo "test file opened as /proc/$$/fd/$PFD, then deleted: $(readlink "/proc/$$/fd/$PFD")"
deleted_open_scan
printf '%s\n' "${DO_HITS[@]}" | grep -qxF "/proc/$$/fd/$PFD" || fail "the deleted-but-open search did NOT find the canary in a deleted file this test holds open ($DO_COUNT such files searched); its results cannot be trusted"
echo "  while open: searched $DO_COUNT deleted-but-open files; the canary was found in ${#DO_HITS[@]} of them, including /proc/$$/fd/$PFD"
exec {PFD}<&-
deleted_open_scan
[ "${#DO_HITS[@]}" = 0 ] || fail "the deleted-but-open search still finds the canary after the test file was closed: ${DO_HITS[*]}"
[ ! -s "$DS_TMP/problems" ] || fail "the deleted-but-open search had problems: $(head -n 3 "$DS_TMP/problems" | tr '\n' ' ')"
echo "  after closing: no canary in the $DO_COUNT deleted-but-open files searched, and no problems"
rm -rf -- "$DS_TMP"; DS_TMP=""

say "S1. Fake 'production' database (local stack, in RAM)"
mkdir -m 700 "$STDIR" && ST_OWNED+=("$(ident "$STDIR") $STDIR") || fail "cannot create $STDIR"
mkdir "$STDIR/$SRCP" || fail "cannot create the source project folder"
supabase init --workdir "$STDIR/$SRCP" >/dev/null 2>&1 || fail "supabase init failed"
echo "supabase init --workdir $STDIR/$SRCP created: $(cd "$STDIR/$SRCP" && find . -type f | sort | tr '\n' ' ')"
[ "$(ls -A "$STDIR/$SRCP/supabase" | grep -c '^config\.')" = 1 ] && grep -q "\"project_id\": \"$SRCP\"" "$STDIR/$SRCP/supabase/config.jsonc" || fail "supabase init did not create the expected supabase/config.jsonc"
echo "  $(grep -m1 '"project_id"' "$STDIR/$SRCP/supabase/config.jsonc" | sed 's/^ *//')"
docker volume create --driver local --opt type=tmpfs --opt device=tmpfs --opt o=size=1g,mode=0700 --label "notesnap.selftest=$STID" "$SRC" >/dev/null || fail "cannot create a tmpfs volume"
[ "$(docker volume inspect -f '{{index .Labels "notesnap.selftest"}}' "$SRC")" = "$STID" ] || fail "volume $SRC is not this test's"
docker network create --label "notesnap.selftest=$STID" --opt com.docker.network.bridge.host_binding_ipv4=127.0.0.1 "$SRCNET" >/dev/null || fail "cannot create the loopback-only Docker network"
[ "$(docker network inspect -f '{{index .Options "com.docker.network.bridge.host_binding_ipv4"}} {{index .Labels "notesnap.selftest"}}' "$SRCNET")" = "127.0.0.1 $STID" ] || fail "network $SRCNET is not this test's loopback-only network"
start_out=$(supabase start --workdir "$STDIR/$SRCP" --network-id "$SRCNET" 2>&1) || { printf '%s\n' "$start_out" | grep -v '^\s*$' | tail -n 8; fail "the self-test source stack did not start (its last messages are above; this happens before any fake data exists)"; }
[ "$(docker inspect -f '{{index .Config.Labels "com.supabase.cli.project"}}' "$SRC")" = "$SRCP" ] || fail "$SRC is not labelled for $SRCP"
echo "source stack: $(docker ps -q --filter "label=com.supabase.cli.project=$SRCP" | wc -l) containers, $(docker volume ls -q --filter "label=com.supabase.cli.project=$SRCP" | wc -l) labelled volumes, $(docker network ls -q --filter "label=com.supabase.cli.project=$SRCP" | wc -l) labelled network"
binds=$(docker ps -q --no-trunc --filter "label=com.supabase.cli.project=$SRCP" | xargs -r docker inspect -f '{{range $p, $b := .NetworkSettings.Ports}}{{range $b}}{{$.Name}} {{.HostIp}}:{{.HostPort}}{{println}}{{end}}{{end}}' | grep -v '^$' | sort)
echo "source stack published ports:"; printf '  %s\n' $binds | paste -d' ' - -
[ -n "$binds" ] && ! awk '$2 !~ /^127\.0\.0\.1:/' <<<"$binds" | grep -q . || fail "the source stack publishes a port on an address other than 127.0.0.1"
for port in $(awk -F: '{print $NF}' <<<"$binds"); do [ -z "$(ss -Hltn "sport = :$port" | awk -v p="127.0.0.1:$port" '$4 != p')" ] || fail "port $port is open on an address other than 127.0.0.1"
  for ip in $(hostname -I); do ! timeout 3 bash -c "exec 3<>/dev/tcp/$ip/$port" 2>/dev/null || fail "port $port can be reached at $ip"; done; done
echo "every published port of the source stack is bound to 127.0.0.1 only and unreachable at $(hostname -I | xargs | sed 's/ /, /g')"
ram_proof "$SRC" "$SRCURL"
docker exec "$SRC" psql -U supabase_admin -d postgres -X -q -v ON_ERROR_STOP=1 -c "ALTER ROLE postgres SET log_min_messages = 'panic'" -c "ALTER ROLE postgres SET log_min_error_statement = 'panic'" -c "ALTER ROLE postgres SET log_statement = 'none'" || fail "could not switch off logging in the source database"
psql "$SRCURL" -X -q -v ON_ERROR_STOP=1 -c "create schema drizzle; create table drizzle.__drizzle_migrations (id serial primary key, hash text not null, created_at bigint); create table public.selftest_notes (id uuid primary key default gen_random_uuid(), owner uuid, body text not null); alter table public.selftest_notes enable row level security; create policy selftest_owner on public.selftest_notes for select using (owner = auth.uid());" || fail "could not create the fake schema"
docker exec "$SRC" psql -U supabase_admin -d postgres -X -q -v ON_ERROR_STOP=1 -c "do \$\$ begin if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then alter publication supabase_realtime add table public.selftest_notes; end if; end \$\$;" || fail "could not add the fake table to the realtime publication"
{ printf "SET log_min_messages = 'panic'; SET log_min_error_statement = 'panic';\nCOPY auth.users (instance_id, id, aud, role, email, encrypted_password, created_at, updated_at) FROM stdin;\n"
  for i in 1 2 3; do printf '00000000-0000-0000-0000-000000000000\t%s\tauthenticated\tauthenticated\t%s-user%s@example.invalid\t$2a$10$%sabcdefghijklmnopqrstuv\t2026-01-01 00:00:00+00\t2026-01-01 00:00:00+00\n' "$(cat /proc/sys/kernel/random/uuid)" "$CANARY" "$i" "$CANARY"; done
  printf '\\.\n'; } | docker exec -i "$SRC" psql -U supabase_admin -d postgres -X -q -v ON_ERROR_STOP=1 || fail "could not load fake users"
{ printf 'COPY drizzle.__drizzle_migrations (hash, created_at) FROM stdin;\n0f1e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f0\t1700000000000\n\\.\nCOPY public.selftest_notes (body) FROM stdin;\n'
  for i in $(seq 1 2000); do printf '%s private study note %s\n' "$CANARY" "$i"; done
  printf '\\.\n'; } | psql "$SRCURL" -X -q -v ON_ERROR_STOP=1 || fail "could not load fake data"
SRC_COUNTS=$(psql "$SRCURL" -X -A -t -F ' ' -c "select 'auth.users', count(*) from auth.users union all select 'drizzle.__drizzle_migrations', count(*) from drizzle.__drizzle_migrations union all select 'public.selftest_notes', count(*) from public.selftest_notes union all select 'storage.objects', count(*) from storage.objects")
[ "$(awk '$1 == "storage.objects" {print $2}' <<<"$SRC_COUNTS")" = 0 ] || fail "the fake source unexpectedly has Storage objects"
echo "fake data loaded (3 users with fake emails and password hashes, 1 migration, 2000 private notes, 0 Storage objects)"
docker_log_search "source stack after loading"

say "S2. PART C - verbatim proposed blocks (C1, RAM checks, C2, Block 0-6, C8, C9, C9b)"
# ---- BEGIN VERBATIM C1 + RAM checks + C2 ----
set -o pipefail; umask 077;
stop() { echo "STOP: $*" >&2; unset PGPASSWORD DB_URL; exit 1; };
unset HISTFILE; export SUPABASE_TELEMETRY_DISABLED=1;
ident() { local i; i=$(stat -c %d:%i:%W "$1" 2>/dev/null) && [ "${i##*:}" -gt 0 ] 2>/dev/null && echo "$i"; };
newfile() { local i; i=$(ident "$2") && grep -qxF "$1 $i $2" "$HOME/.notesnap-run/owned" && return 0; [ ! -e "$2" ] && echo "intent - $2" >> "$HOME/.notesnap-run/owned" && ( set -C; : > "$2" ) 2>/dev/null && i=$(ident "$2") && echo "$1 $i $2" >> "$HOME/.notesnap-run/owned"; };
echo "protected shell ready (Supabase CLI telemetry is off in this window)";
[ "$(supabase --version)" = 3.6.0 ] || { stop "Supabase CLI is not version 3.6.0 (the tested version)"; };
[ -z "${SUPABASE_WORKDIR:-}" ] || { stop "SUPABASE_WORKDIR is set; open a new window"; };
[ "$(stat -f -c %T /dev/shm 2>/dev/null)" = tmpfs ] || { stop "/dev/shm is not a RAM (tmpfs) filesystem"; };
shm_free=$(df -Pm /dev/shm | awk 'NR == 2 {print $4}');
[ "${shm_free:-0}" -ge 32 ] || { stop "/dev/shm has only ${shm_free:-0} MB free; at least 32 MB is required"; };
[ "$(awk 'NR > 1' /proc/swaps | wc -l)" = 0 ] || { stop "swap is enabled, so RAM contents could be written to disk - do not continue, tell Claude"; };
command -v prlimit >/dev/null && command -v perl >/dev/null || { stop "prlimit or perl is missing, so crash dumps cannot be switched off and checked - do not continue, tell Claude"; };
crashtest() { prlimit --core="$1" perl -e 'my $p = fork; defined $p or exit 2; if (!$p) { exec "sleep", "30"; exit 3 } select(undef, undef, undef, 0.3); kill "SEGV", $p; waitpid($p, 0); print(($? & 127), " ", (($? & 128) ? 1 : 0), "\n")'; };
cdump="crash dumps off (core size limit 1 byte)";
case "$(cat /proc/sys/kernel/core_pattern)" in '@'*) stop "crash dumps are sent to a socket handler ($(cut -c1-30 /proc/sys/kernel/core_pattern)) - do not continue, tell Claude";; '|'*) r0=$(crashtest 0:0); r1=$(crashtest 1:1); [ "$r0" = "11 1" ] || stop "could not confirm how this system handles crash dumps sent to a crash handler (test crash with limit 0 gave: ${r0:-nothing}) - do not continue, tell Claude"; [ -n "$r1" ] || stop "could not run the test crash with a 1-byte limit - do not continue, tell Claude"; [ "$r1" = "11 0" ] || stop "this system sends crash dumps to the crash handler even with a 1-byte limit (test crash gave: ${r1:-nothing}), so they cannot be prevented here - do not continue, tell Claude"; cdump="crash dumps off: a test crash of 'sleep' reached the crash handler with limit 0 and was stopped by the kernel with limit 1";; esac;
prlimit --pid $$ --core=1:1 || { stop "could not switch off crash dumps"; };
[ "$(prlimit --pid $$ --core --noheadings --raw -o SOFT,HARD)" = "1 1" ] || { stop "crash dumps are still switched on"; };
echo "RAM SAFETY CHECKS PASSED: /dev/shm is RAM with ${shm_free} MB free, no swap, $cdump";
R="$HOME/.notesnap-run";
for d in "$HOME" /dev/shm; do [ "$(stat -c %W "$d")" -gt 0 ] 2>/dev/null || { stop "$d does not report file creation times, which cleanup needs to recognise this run's files; nothing was created - tell Claude"; }; done;
[ ! -e "$R" ] || { stop "~/.notesnap-run exists: an earlier backup run was not cleaned up; run cleanup block Z first"; };
mkdir -p "$HOME/notesnap-backup" || { stop "cannot create ~/notesnap-backup"; };
[ -z "$(ls -A "$HOME/notesnap-backup")" ] || { stop "~/notesnap-backup is not empty; move the old files somewhere else first"; };
[ ! -e /dev/shm/notesnap-ram ] || { stop "/dev/shm/notesnap-ram already exists but is not recorded as this run's; tell Claude"; };
mkdir -m 700 "$R" && od -An -N8 -tx1 /dev/urandom | tr -d ' \n' > "$R/run-id" && : > "$R/owned" || { stop "cannot create the run record ~/.notesnap-run"; };
grep -qxE '[0-9a-f]{16}' "$R/run-id" || { stop "the run record is invalid"; };
echo "intent - /dev/shm/notesnap-ram" >> "$R/owned" && mkdir -m 700 /dev/shm/notesnap-ram && i=$(ident /dev/shm/notesnap-ram) && echo "dir $i /dev/shm/notesnap-ram" >> "$R/owned" && cd /dev/shm/notesnap-ram || { stop "cannot create the RAM folder"; };
[ "$(stat -f -c %T "$PWD")" = tmpfs ] || { stop "the RAM folder is not on tmpfs"; };
echo "backup folders ready: plaintext goes only to $PWD (RAM); encrypted archive and manifests go to ~/notesnap-backup; run record $(cat "$R/run-id")";
# ---- END VERBATIM ----
RUN_ID=$(cat "$HOME/.notesnap-run/run-id"); echo "(self-test) backup run record created by C2: run $RUN_ID"
# Self-test stand-ins for C3 and C4 (local fake database instead of production):
DB_URL='postgresql://postgres@127.0.0.1:54322/postgres'; export PGPASSWORD=postgres
T0=$(date +%s)
# ---- BEGIN VERBATIM Block 0 - Block 6 ----
[ "$PWD" = /dev/shm/notesnap-ram ] || { stop "not in /dev/shm/notesnap-ram; start Part C again"; };
[ "$(stat -f -c %T "$PWD")" = tmpfs ] || { stop "the current folder is not in RAM"; };
[ -z "${SUPABASE_WORKDIR:-}" ] || { stop "SUPABASE_WORKDIR is set; the CLI could use another folder"; };
for d in /dev/shm/notesnap-ram /dev/shm /dev /; do ! ls "$d"/supabase/config.* >/dev/null 2>&1 || { stop "found $d/supabase/config.* - the CLI could use another folder"; }; done;
echo "output location OK: dump files will be written only to $PWD (RAM)";
SUPABASE_EXPERIMENTAL_STACK_ENABLED=1 DOCKER_HOST=unix:///nonexistent/notesnap-no-docker.sock supabase db dump --remote="${DB_URL:?not set - start Part C again}" -f /dev/shm/notesnap-ram/roles.sql --role-only || { rm -f /dev/shm/notesnap-ram/roles.sql; stop "roles dump failed"; };
[ "$(grep -v '^[[:space:]]*$' roles.sql | tail -n 1)" = "RESET ALL;" ] || { rm -f roles.sql; stop "roles.sql is incomplete"; };
echo "roles.sql OK";
SUPABASE_EXPERIMENTAL_STACK_ENABLED=1 DOCKER_HOST=unix:///nonexistent/notesnap-no-docker.sock supabase db dump --remote="${DB_URL:?not set - start Part C again}" -f /dev/shm/notesnap-ram/schema.sql || { rm -f /dev/shm/notesnap-ram/schema.sql; stop "schema dump failed"; };
grep -q '^CREATE TABLE IF NOT EXISTS "public"' schema.sql || { rm -f schema.sql; stop "schema.sql has no public tables"; };
echo "schema.sql OK";
newfile output "$HOME/notesnap-backup/production-manifest-before.txt" || { stop "production-manifest-before.txt already exists or cannot be created"; };
psql "${DB_URL:?not set - start Part C again}" -X -A -t -q -v ON_ERROR_STOP=1 -f "$HOME/notesnap-kit/verify.sql" > "$HOME/notesnap-backup/production-manifest-before.txt" || { rm -f "$HOME/notesnap-backup/production-manifest-before.txt"; stop "manifest (before) failed"; };
grep -q '^drizzle_migration|' "$HOME/notesnap-backup/production-manifest-before.txt" || { stop "manifest (before) is incomplete"; };
echo "production-manifest-before.txt OK";
SUPABASE_EXPERIMENTAL_STACK_ENABLED=1 DOCKER_HOST=unix:///nonexistent/notesnap-no-docker.sock supabase db dump --remote="${DB_URL:?not set - start Part C again}" -f /dev/shm/notesnap-ram/data.sql --use-copy --data-only -x "storage.buckets_vectors" -x "storage.vector_indexes" || { rm -f /dev/shm/notesnap-ram/data.sql; stop "data dump failed"; };
[ "$(grep -v '^[[:space:]]*$' data.sql | tail -n 1)" = "RESET ALL;" ] || { rm -f data.sql; stop "data.sql is incomplete"; };
grep -q '^COPY "auth"."users"' data.sql || { rm -f data.sql; stop "data.sql has no auth.users data"; };
grep -q '^COPY "drizzle"."__drizzle_migrations"' data.sql || { rm -f data.sql; stop "data.sql has no migration history"; };
grep -q '^COPY "storage"."objects"' data.sql || { rm -f data.sql; stop "data.sql has no storage.objects table"; };
objects=$("$HOME/notesnap-kit/count-backup-rows.sh" data.sql | awk -F'|' '$1=="storage.objects"{print $2}');
[ "$objects" = 0 ] || { stop "production has $objects Storage files; their contents are NOT in this backup - do not continue, tell Claude"; };
echo "data.sql OK: $(grep -c '^COPY ' data.sql) tables; auth.users rows: $("$HOME/notesnap-kit/count-backup-rows.sh" data.sql | awk -F'|' '$1=="auth.users"{print $2}'); Storage files: $objects";
newfile output "$HOME/notesnap-backup/production-manifest-after.txt" || { stop "production-manifest-after.txt already exists or cannot be created"; };
psql "${DB_URL:?not set - start Part C again}" -X -A -t -q -v ON_ERROR_STOP=1 -f "$HOME/notesnap-kit/verify.sql" > "$HOME/notesnap-backup/production-manifest-after.txt" || { rm -f "$HOME/notesnap-backup/production-manifest-after.txt"; stop "manifest (after) failed"; };
grep -q '^drizzle_migration|' "$HOME/notesnap-backup/production-manifest-after.txt" || { stop "manifest (after) is incomplete"; };
echo "production-manifest-after.txt OK";
unset PGPASSWORD DB_URL;
[ -z "${PGPASSWORD:-}" ] && [ -z "${DB_URL:-}" ] && echo "password and URL cleared";
# ---- END VERBATIM ----
[ "$(docker events --since "$T0" --until "$(date +%s)" --filter type=container --filter event=create --format x | wc -l)" = 0 ] || fail "a Docker container was created during the dumps"
echo "no Docker container was created during the dumps (pg_dump ran natively)"
# Point 5: prove the data dump holds the managed-schema data, from the RAM copy, printing only counts.
EXP_COUNTS=$("$HOME/notesnap-kit/count-backup-rows.sh" /dev/shm/notesnap-ram/data.sql)
for want in 'auth.users|3' 'drizzle.__drizzle_migrations|1' 'public.selftest_notes|2000' 'storage.objects|0' 'storage.buckets|0'; do grep -qxF "$want" <<<"$EXP_COUNTS" || fail "data.sql does not contain $want"; done
emails=$(awk '/^COPY "auth"."users" /{inside=1; next} inside && $0 == "\\."{inside=0} inside' /dev/shm/notesnap-ram/data.sql | grep -c -F -- "$CANARY-user")
[ "$emails" = 3 ] || fail "the fake emails are not inside the auth.users data"
! grep -q '^COPY "vault"\|^COPY "realtime"\|^COPY "supabase_migrations"\|^COPY "auth"."schema_migrations"\|^COPY "storage"."migrations"' /dev/shm/notesnap-ram/data.sql || fail "data.sql contains schemas or tables the CLI should exclude"
echo "data.sql proof: COPY blocks in the exported data.sql hold auth.users 3 rows (all 3 fake emails inside), drizzle.__drizzle_migrations 1, public.selftest_notes 2000, storage.objects 0, storage.buckets 0; platform-managed tables excluded"
echo "schemas with data in data.sql: $(grep -o '^COPY "[^"]*"' /dev/shm/notesnap-ram/data.sql | cut -d'"' -f2 | sort -u | tr '\n' ' ')"
echo "auth/storage tables defined in schema.sql: $(grep -cE '^CREATE TABLE (IF NOT EXISTS )?"?(auth|storage)"?\.' /dev/shm/notesnap-ram/schema.sql)"
echo; echo ">>> age will now ask for a passphrase: type a THROWAWAY one such as selftest-only (not your real one) <<<"
# ---- BEGIN VERBATIM C8, C9, C9b ----
cd /dev/shm/notesnap-ram || { stop "cannot open the RAM folder"; };
A="$HOME/notesnap-backup/notesnap-db-$(date +%Y%m%d).tar.age";
[ ! -e "$A" ] && [ ! -e "$A.partial" ] || { stop "$(basename "$A") or its .partial already exists; see C9-retry"; };
need=$(( $(du -sm /dev/shm/notesnap-ram | cut -f1) * 2 + 8 )); shm_free=$(df -Pm /dev/shm | awk 'NR == 2 {print $4}');
[ "$shm_free" -ge "$need" ] || { stop "/dev/shm has ${shm_free} MB free but the archive check needs ${need} MB"; };
sha256sum roles.sql schema.sql data.sql > SHA256SUMS || { stop "checksums failed"; };
newfile file "$A.partial" || { stop "cannot create the archive file"; };
tar -cf - roles.sql schema.sql data.sql SHA256SUMS | age -p > "$A.partial" || { rm -f "$A.partial"; stop "encryption failed (tar or age); partial archive deleted"; };
[ -s "$A.partial" ] || { rm -f "$A.partial"; stop "encrypted file is empty"; };
echo "encrypted to $(basename "$A").partial (not yet verified)";
cd /dev/shm/notesnap-ram || { stop "cannot open the RAM folder"; };
rm -rf .verify && mkdir -m 700 .verify || { stop "cannot create .verify"; };
age -d "${A:?not set - see C9-retry}.partial" | tar -xf - -C .verify || { rm -rf .verify "$A.partial"; stop "archive could not be decrypted or unpacked; deleted"; };
cmp -s .verify/SHA256SUMS SHA256SUMS && (cd .verify && sha256sum -c --quiet SHA256SUMS) || { rm -rf .verify "$A.partial"; stop "archive contents do not match; deleted"; };
rm -rf .verify && newfile output "$HOME/notesnap-backup/SHA256SUMS" && cp SHA256SUMS "$HOME/notesnap-backup/SHA256SUMS" && mv "$A.partial" "$A" && i=$(ident "$A") && echo "output $i $A" >> "$HOME/.notesnap-run/owned" || { stop "could not finish the archive; see C9-retry"; };
echo "BACKUP ARCHIVE VERIFIED: $(basename "$A")";
[ -s "${A:?not set}" ] && [ -s "$HOME/notesnap-backup/SHA256SUMS" ] || { stop "the verified archive is missing - do not delete the RAM copy, tell Claude"; };
cd "$HOME/notesnap-backup" && rm -rf /dev/shm/notesnap-ram || { stop "could not delete the RAM copy; run cleanup block Z"; };
[ ! -e /dev/shm/notesnap-ram ] || { stop "the RAM copy still exists; run cleanup block Z"; };
echo "RAM copy of the dumps deleted; only the encrypted archive holds the data now";
# ---- END VERBATIM ----
docker_log_search "source stack after the dumps"
disk_search "after Part C"
remove_source
[ -z "$(docker ps -aq --filter "label=com.supabase.cli.project=$SRCP")" ] || fail "the source stack did not stop"
echo "fake source stack removed (by its labels)"

say "S3. PART E and F - verbatim proposed blocks (E1, RAM checks, E2-E5, F1-F3)"
# ---- BEGIN VERBATIM E1 + RAM checks + E2 - E5 + F1 - F3 ----
set -o pipefail; umask 077;
stop() { echo "STOP: $*" >&2; exit 1; };
unset HISTFILE; export SUPABASE_TELEMETRY_DISABLED=1;
ident() { local i; i=$(stat -c %d:%i:%W "$1" 2>/dev/null) && [ "${i##*:}" -gt 0 ] 2>/dev/null && echo "$i"; };
newfile() { local i; i=$(ident "$2") && grep -qxF "$1 $i $2" "$HOME/.notesnap-run/owned" && return 0; [ ! -e "$2" ] && echo "intent - $2" >> "$HOME/.notesnap-run/owned" && ( set -C; : > "$2" ) 2>/dev/null && i=$(ident "$2") && echo "$1 $i $2" >> "$HOME/.notesnap-run/owned"; };
! env | grep -qE '^(PGPASSWORD|DB_URL)=' || { stop "this window has production variables; open a new window"; };
[ -z "${SUPABASE_EXPERIMENTAL_STACK_ENABLED:-}" ] || { stop "SUPABASE_EXPERIMENTAL_STACK_ENABLED is set; open a new window"; };
command -v ss >/dev/null && command -v hostname >/dev/null || { stop "ss or hostname is missing; they are needed to check that the restore database is reachable only from this machine"; };
R="$HOME/.notesnap-run";
for d in "$HOME" /dev/shm; do [ "$(stat -c %W "$d")" -gt 0 ] 2>/dev/null || { stop "$d does not report file creation times, which cleanup needs to recognise this run's files; nothing was created - tell Claude"; }; done;
ls "$HOME"/notesnap-backup/notesnap-db-*.tar.age >/dev/null 2>&1 || { stop "no verified archive in ~/notesnap-backup; finish Part C first"; };
[ -e "$R" ] || { mkdir -m 700 "$R" && od -An -N8 -tx1 /dev/urandom | tr -d ' \n' > "$R/run-id" && : > "$R/owned" && echo "new run record for this restore attempt"; } || { stop "cannot create the run record ~/.notesnap-run"; };
RID=$(cat "$R/run-id" 2>/dev/null); [[ "$RID" =~ ^[0-9a-f]{16}$ ]] || { stop "the run record ~/.notesnap-run is invalid; tell Claude"; };
P="notesnap-restore-${RID:0:8}"; PDIR="$HOME/$P"; DBC="supabase_db_$P"; NET="notesnap-net-${RID:0:8}";
LOCAL=""; # set in E4 (or E6) with a random password made for this run
echo "local-only shell ready; restore project $P";
[ "$(supabase --version)" = 3.6.0 ] || { stop "Supabase CLI is not version 3.6.0 (the tested version)"; };
[ -z "${SUPABASE_WORKDIR:-}" ] || { stop "SUPABASE_WORKDIR is set; open a new window"; };
[ "$(stat -f -c %T /dev/shm 2>/dev/null)" = tmpfs ] || { stop "/dev/shm is not a RAM (tmpfs) filesystem"; };
shm_free=$(df -Pm /dev/shm | awk 'NR == 2 {print $4}');
[ "${shm_free:-0}" -ge 32 ] || { stop "/dev/shm has only ${shm_free:-0} MB free; at least 32 MB is required"; };
[ "$(awk 'NR > 1' /proc/swaps | wc -l)" = 0 ] || { stop "swap is enabled, so RAM contents could be written to disk - do not continue, tell Claude"; };
command -v prlimit >/dev/null && command -v perl >/dev/null || { stop "prlimit or perl is missing, so crash dumps cannot be switched off and checked - do not continue, tell Claude"; };
crashtest() { prlimit --core="$1" perl -e 'my $p = fork; defined $p or exit 2; if (!$p) { exec "sleep", "30"; exit 3 } select(undef, undef, undef, 0.3); kill "SEGV", $p; waitpid($p, 0); print(($? & 127), " ", (($? & 128) ? 1 : 0), "\n")'; };
cdump="crash dumps off (core size limit 1 byte)";
case "$(cat /proc/sys/kernel/core_pattern)" in '@'*) stop "crash dumps are sent to a socket handler ($(cut -c1-30 /proc/sys/kernel/core_pattern)) - do not continue, tell Claude";; '|'*) r0=$(crashtest 0:0); r1=$(crashtest 1:1); [ "$r0" = "11 1" ] || stop "could not confirm how this system handles crash dumps sent to a crash handler (test crash with limit 0 gave: ${r0:-nothing}) - do not continue, tell Claude"; [ -n "$r1" ] || stop "could not run the test crash with a 1-byte limit - do not continue, tell Claude"; [ "$r1" = "11 0" ] || stop "this system sends crash dumps to the crash handler even with a 1-byte limit (test crash gave: ${r1:-nothing}), so they cannot be prevented here - do not continue, tell Claude"; cdump="crash dumps off: a test crash of 'sleep' reached the crash handler with limit 0 and was stopped by the kernel with limit 1";; esac;
prlimit --pid $$ --core=1:1 || { stop "could not switch off crash dumps"; };
[ "$(prlimit --pid $$ --core --noheadings --raw -o SOFT,HARD)" = "1 1" ] || { stop "crash dumps are still switched on"; };
echo "RAM SAFETY CHECKS PASSED: /dev/shm is RAM with ${shm_free} MB free, no swap, $cdump";
[ ! -e /dev/shm/notesnap-restore-files ] || { stop "/dev/shm/notesnap-restore-files already exists; run cleanup block Z first"; };
echo "intent - /dev/shm/notesnap-restore-files" >> "$R/owned" && mkdir -m 700 /dev/shm/notesnap-restore-files && i=$(ident /dev/shm/notesnap-restore-files) && echo "dir $i /dev/shm/notesnap-restore-files" >> "$R/owned" && cd /dev/shm/notesnap-restore-files || { stop "cannot create the RAM restore folder"; };
[ "$(stat -f -c %T "$PWD")" = tmpfs ] || { stop "the restore folder is not in RAM"; };
age -d "$HOME"/notesnap-backup/notesnap-db-*.tar.age | tar -xf - || { stop "decryption failed"; };
sha256sum -c SHA256SUMS || { stop "checksums do not match"; };
cmp -s SHA256SUMS "$HOME/notesnap-backup/SHA256SUMS" || { stop "the archive does not match the checksums recorded in C9"; };
echo "decrypted into RAM: $PWD";
[ ! -e "$PDIR" ] || { stop "$PDIR already exists; run cleanup block Z first"; };
[ -z "$(docker ps -aq --filter "label=com.supabase.cli.project=$P"; docker volume ls -q --filter "label=com.supabase.cli.project=$P"; docker volume ls -q --filter "label=notesnap.run=$RID"; docker network ls -q --filter "label=com.supabase.cli.project=$P"; docker network ls -q --filter "label=notesnap.run=$RID")" ] || { stop "Docker resources of an earlier restore attempt exist; run cleanup block Z first"; };
! docker volume inspect "$DBC" >/dev/null 2>&1 || { stop "a volume named $DBC exists but is not this run's; tell Claude"; };
! docker network inspect "$NET" >/dev/null 2>&1 || { stop "a Docker network named $NET exists but is not this run's; tell Claude"; };
[ -z "$(ss -Htan '( sport = :54322 )')" ] || { echo "waiting up to 70 seconds for port 54322 to be released"; for i in $(seq 70); do [ -z "$(ss -Htan '( sport = :54322 )')" ] && break; sleep 1; done; };
[ -z "$(ss -Htan '( sport = :54322 )')" ] || { stop "port 54322 is in use (another Supabase project or program?); stop it first"; };
echo "intent - $PDIR" >> "$R/owned" && mkdir -m 700 "$PDIR" && i=$(ident "$PDIR") && echo "dir $i $PDIR" >> "$R/owned" && cd "$PDIR" || { stop "cannot create $PDIR"; };
supabase init --workdir "$PDIR" || { stop "supabase init failed"; };
[ "$(ls -A "$PDIR/supabase" | grep -c '^config\.')" = 1 ] && grep -q "\"project_id\": \"$P\"" "$PDIR/supabase/config.jsonc" || { stop "supabase init did not create the expected supabase/config.jsonc"; };
docker volume create --driver local --opt type=tmpfs --opt device=tmpfs --opt o=size=2g,mode=0700 --label "notesnap.run=$RID" "$DBC" >/dev/null || { stop "could not create the RAM volume"; };
[ "$(docker volume inspect -f '{{index .Options "type"}} {{index .Labels "notesnap.run"}}' "$DBC")" = "tmpfs $RID" ] || { stop "the restore volume is not this run's RAM volume"; };
docker network create --label "com.supabase.cli.project=$P" --label "notesnap.run=$RID" --opt com.docker.network.bridge.host_binding_ipv4=127.0.0.1 "$NET" >/dev/null || { stop "could not create the loopback-only Docker network"; };
[ "$(docker network inspect -f '{{index .Options "com.docker.network.bridge.host_binding_ipv4"}} {{index .Labels "notesnap.run"}}' "$NET")" = "127.0.0.1 $RID" ] || { stop "the Docker network is not this run's loopback-only network"; };
supabase start --workdir "$PDIR" --network-id "$NET" -x realtime,imgproxy,kong,mailpit,postgrest,postgres-meta,studio,edge-runtime,logflare,vector,supavisor || { stop "the local stack did not start"; };
echo "(self-test) supabase init --workdir $PDIR created: $(cd "$PDIR" && find . -type f | sort | tr "\n" " ")"; echo "(self-test) $(grep -m1 "\"project_id\"" "$PDIR/supabase/config.jsonc" | sed "s/^ *//")"; echo "(self-test) restore stack: $(docker ps -q --filter "label=com.supabase.cli.project=$P" | wc -l) containers labelled $P, on network $NET (host binding $(docker network inspect -f "{{index .Options \"com.docker.network.bridge.host_binding_ipv4\"}}" "$NET"))"
command -v ss >/dev/null && ips=$(hostname -I) || { stop "the tools to check network exposure (ss, hostname) are missing"; };
[ "$(docker inspect -f '{{index .Config.Labels "com.supabase.cli.project"}} {{.HostConfig.NetworkMode}}' "$DBC")" = "$P $NET" ] || { stop "$DBC is not this run's database on its loopback-only network"; };
[ "$(docker port "$DBC" 5432/tcp)" = 127.0.0.1:54322 ] || { stop "the database port is not published on 127.0.0.1 only"; };
[ "$(docker ps -q --no-trunc --filter "label=com.supabase.cli.project=$P" | xargs -r docker inspect -f '{{range $p, $b := .NetworkSettings.Ports}}{{range $b}}{{$.Name}} {{.HostIp}}:{{.HostPort}}{{println}}{{end}}{{end}}' | grep -v '^$')" = "/$DBC 127.0.0.1:54322" ] || { stop "the restore stack publishes a port other than 127.0.0.1:54322"; };
[ -z "$(ss -Hltn 'sport = :54322' | awk '$4 != "127.0.0.1:54322"')" ] || { stop "port 54322 is open on an address other than 127.0.0.1"; };
for ip in $ips; do ! timeout 3 bash -c "exec 3<>/dev/tcp/$ip/54322" 2>/dev/null || { stop "the database can be reached at $ip, not only at 127.0.0.1"; }; done;
for c in $(docker ps -q --no-trunc --filter "label=com.supabase.cli.project=$P"); do [ "$(docker inspect -f '{{.Name}}' "$c")" = "/$DBC" ] || docker stop "$c" >/dev/null || { stop "could not stop a helper container of the restore stack"; }; done;
[ "$(docker ps -q --filter "label=com.supabase.cli.project=$P" | wc -l)" = 1 ] || { stop "helper containers of the restore stack are still running"; };
command -v setpriv >/dev/null && sudo -n true || { stop "setpriv or passwordless sudo is missing, so the database's crash dumps cannot be switched off - do not continue, tell Claude"; };
[ "$(tr '\0' ' ' < "/proc/$(docker inspect -f '{{.State.Pid}}' "$DBC")/cmdline")" = "$(docker exec "$DBC" cat /proc/1/cmdline | tr '\0' ' ')" ] || { stop "the database's processes are not visible from this Codespace, so its crash dumps cannot be switched off - do not continue, tell Claude"; };
for r in 1 2; do for p in $(docker top "$DBC" -eo pid | awk 'NR > 1'); do e1=$(sudo -n prlimit --pid "$p" --core=1:1 2>&1) && continue; u=$(awk '/^Uid:/ {print $2}' "/proc/$p/status" 2>/dev/null); g=$(awk '/^Gid:/ {print $2}' "/proc/$p/status" 2>/dev/null); e2=$([ -n "$u" ] && [ -n "$g" ] && sudo -n setpriv --reuid="$u" --regid="$g" --clear-groups prlimit --pid "$p" --core=1:1 2>&1) && continue; [ -d "/proc/$p" ] || continue; l=$(awk '/^Max core file size/ {print $5, $6}' "/proc/$p/limits" 2>/dev/null); stop "could not switch off crash dumps for database process $p ($(cat "/proc/$p/comm" 2>/dev/null), core limit soft/hard: ${l:-unknown})$([ "${l#* }" = 0 ] && echo "; its hard limit is 0, and raising it to 1 needs the CAP_SYS_RESOURCE capability, which was refused here") - as root: ${e1:-no message}; as its own user: ${e2:-not tried} - do not continue, tell Claude"; done; done;
dbn=0; for p in $(docker top "$DBC" -eo pid | awk 'NR > 1'); do l=$(awk '/^Max core file size/ {print $5, $6}' "/proc/$p/limits" 2>/dev/null) || { [ ! -d "/proc/$p" ] || { stop "could not read the crash-dump limit of database process $p"; }; continue; }; [ "$l" = "1 1" ] || { stop "database process $p can still write crash dumps"; }; dbn=$((dbn+1)); done;
[ "$dbn" -gt 0 ] || { stop "no database processes found to switch off crash dumps for"; };
LPW=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n'); [[ "$LPW" =~ ^[0-9a-f]{32}$ ]] || { stop "could not make a random password"; };
printf "ALTER ROLE postgres PASSWORD '%s';\nDO \$\$ DECLARE r text; BEGIN FOR r IN SELECT rolname FROM pg_roles WHERE rolcanlogin AND rolname <> 'postgres' LOOP EXECUTE format('ALTER ROLE %%I PASSWORD NULL', r); END LOOP; END \$\$;\n" "$LPW" | docker exec -i "$DBC" psql -U supabase_admin -d postgres -X -q -v ON_ERROR_STOP=1 || { stop "could not set this run's database password"; };
LOCAL="postgresql://postgres:$LPW@127.0.0.1:54322/postgres";
for r in $(docker exec "$DBC" psql -U supabase_admin -d postgres -X -A -t -c "select rolname from pg_roles where rolcanlogin"); do ! psql "postgresql://$r:postgres@127.0.0.1:54322/postgres" -X -A -t -c 'select 1' >/dev/null 2>&1 || { stop "database role $r still accepts the default password"; }; done;
[ "$(docker volume inspect -f '{{index .Options "type"}} {{index .Labels "notesnap.run"}}' "$DBC")" = "tmpfs $RID" ] || { stop "the restore volume is not this run's RAM volume"; };
[ "$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql/data"}}{{.Name}}{{end}}{{end}}' "$DBC")" = "$DBC" ] || { stop "the database does not store its data on the RAM volume"; };
[ "$(psql "$LOCAL" -X -A -t -c 'show data_directory')" = /var/lib/postgresql/data ] || { stop "unexpected database folder"; };
[ "$(docker exec "$DBC" stat -f -c %T /var/lib/postgresql/data)" = tmpfs ] || { stop "the database files are not in RAM"; };
[ "$(docker exec "$DBC" stat -L -f -c %T /var/lib/postgresql/data/pg_wal)" = tmpfs ] || { stop "the database write-ahead log is not in RAM"; };
[ "$(psql "$LOCAL" -X -A -t -c "select count(*) from pg_tablespace where spcname not in ('pg_default','pg_global')")" = 0 ] || { stop "the database has an extra tablespace outside RAM"; };
[ "$(psql "$LOCAL" -X -A -t -c "select count(*) from pg_tables where schemaname in ('public','drizzle')")" = 0 ] || { stop "the database on 54322 is not empty"; };
[ "$(psql "$LOCAL" -X -A -t -c "select current_setting('server_version_num')::int >= 170000")" = t ] || { stop "the local database is not Postgres 17"; };
docker exec "$DBC" psql -U supabase_admin -d postgres -X -q -v ON_ERROR_STOP=1 -c "ALTER ROLE postgres SET log_min_messages = 'panic'" -c "ALTER ROLE postgres SET log_min_error_statement = 'panic'" -c "ALTER ROLE postgres SET log_statement = 'none'" -c "ALTER ROLE postgres SET log_min_duration_statement = -1" -c "ALTER ROLE postgres SET pgaudit.log = 'none'" || { stop "could not switch off database logging"; };
[ "$(psql "$LOCAL" -X -A -t -c "select string_agg(current_setting(s), ',' order by s) from unnest(array['log_min_duration_statement','log_min_error_statement','log_min_messages','log_statement','pgaudit.log']) s")" = "-1,panic,panic,none,none" ] || { stop "database logging is still on"; };
psql "$LOCAL" -X -q -v ON_ERROR_STOP=1 -c "COMMENT ON DATABASE postgres IS 'notesnap-disposable-restore'" || { stop "could not mark the disposable database"; };
is_restore_db() { [ "$(psql "$LOCAL" -X -A -t -c "select shobj_description(oid,'pg_database') from pg_database where datname = current_database()")" = notesnap-disposable-restore ] && [ "$(docker port "$DBC" 5432/tcp)" = 127.0.0.1:54322 ]; };
is_restore_db && echo "LOCAL DISPOSABLE DATABASE CONFIRMED, MARKED, IN RAM, LOGGING OFF, LISTENING ON 127.0.0.1 ONLY, PER-RUN PASSWORD SET, CRASH DUMPS OFF FOR ITS $dbn PROCESSES";
echo "(self-test) after E4: running restore containers: $(docker ps --filter "label=com.supabase.cli.project=$P" --format "{{.Names}} {{.Ports}}" | tr "\n" " "); listeners on 54322: $(ss -Hltn "sport = :54322" | awk "{print \$4}" | tr "\n" " ")"
is_restore_db || { stop "not the marked disposable database"; };
psql "$LOCAL" -X -q -v ON_ERROR_STOP=1 -c 'ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM anon, authenticated;' || { stop "default privileges step failed"; };
psql --single-transaction --variable ON_ERROR_STOP=1 --variable VERBOSITY=sqlstate --file /dev/shm/notesnap-restore-files/roles.sql --file /dev/shm/notesnap-restore-files/schema.sql --command 'SET session_replication_role = replica' --file /dev/shm/notesnap-restore-files/data.sql --dbname "$LOCAL" > /dev/shm/notesnap-restore-files/restore.log 2>&1 || { stop "restore failed (nothing was kept): $(grep -m1 'ERROR' /dev/shm/notesnap-restore-files/restore.log)"; };
! grep -q 'ERROR' /dev/shm/notesnap-restore-files/restore.log || { stop "restore.log contains errors: $(grep -m1 'ERROR' /dev/shm/notesnap-restore-files/restore.log)"; };
is_restore_db && echo "RESTORE COMPLETED into the marked disposable database";
is_restore_db || { stop "not the marked disposable database"; };
"$HOME/notesnap-kit/check-restore.sh" /dev/shm/notesnap-restore-files/data.sql "$LOCAL" || { stop "row check failed"; };
is_restore_db || { stop "not the marked disposable database"; };
newfile output "$HOME/notesnap-backup/restored-manifest.txt" || { stop "restored-manifest.txt exists but was not made by this run"; };
psql "$LOCAL" -X -A -t -q -v ON_ERROR_STOP=1 -v expect_marker=notesnap-disposable-restore -f "$HOME/notesnap-kit/verify.sql" > "$HOME/notesnap-backup/restored-manifest.txt" || { stop "verify.sql failed or refused"; };
cd "$HOME/notesnap-backup" || { stop "cannot open ~/notesnap-backup"; };
structure() { grep -vE '^(rows|ids|sequence)\|' "$1"; };
cmp -s <(structure production-manifest-before.txt) <(structure production-manifest-after.txt) || { stop "production's structure changed during the backup (a deploy or migration ran?) - do not continue, tell Claude"; };
if ! cmp -s <(structure production-manifest-after.txt) <(structure restored-manifest.txt); then echo "Structure checks that differ (names only):"; diff <(structure production-manifest-after.txt) <(structure restored-manifest.txt) | grep -E '^[<>]' | cut -c3- | cut -d'|' -f1 | sort -u; stop "restored structure differs from production"; fi;
echo "STRUCTURE MATCHES PRODUCTION";
is_restore_db || { stop "not the marked disposable database"; };
newfile output "$HOME/notesnap-backup/restored-manifest.txt" && newfile output "$HOME/notesnap-backup/f3-result.txt" || { stop "an output file exists but was not made by this run"; };
psql "$LOCAL" -X -A -t -q -v ON_ERROR_STOP=1 -v expect_marker=notesnap-disposable-restore -f "$HOME/notesnap-kit/verify.sql" > "$HOME/notesnap-backup/restored-manifest.txt" || { stop "verify.sql failed or refused"; };
cd "$HOME/notesnap-backup" || { stop "cannot open ~/notesnap-backup"; };
awk -F'|' 'FNR == 1 { f++ } $1 !~ /^(rows|ids|sequence)$/ { next } { k = $1 "|" $2 } f == 1 { pre[k] = $0; next } f == 2 { post[k] = $0; next } f == 3 { res[k] = $0 } END { for (k in post) { split(k, n, "|"); if (!(k in pre) || pre[k] != post[k]) print "changed\t" n[2]; else if (res[k] != post[k]) print "mismatch\t" n[2] } for (k in pre) if (!(k in post)) { split(k, n, "|"); print "changed\t" n[2] } for (k in res) if (!(k in post) && !(k in pre)) { split(k, n, "|"); print "mismatch\t" n[2] } }' production-manifest-before.txt production-manifest-after.txt restored-manifest.txt | sort -u > f3-result.txt || { stop "F3 comparison failed"; };
changed=$(awk -F'\t' '$1 == "changed" { printf "%s ", $2 }' f3-result.txt);
mismatch=$(awk -F'\t' '$1 == "mismatch" { printf "%s ", $2 }' f3-result.txt);
[ -z "$changed" ] || echo "Changed in production during the backup (expected, not compared): $changed";
[ -z "$mismatch" ] || { stop "restored data differs for tables that did NOT change during the backup: $mismatch"; };
echo "DATA MATCHES PRODUCTION for every table that did not change during the backup";
# ---- END VERBATIM ----
ram_proof "$DBC" "$LOCAL"
grep -q -F -- "$CANARY" /dev/shm/notesnap-restore-files/data.sql || fail "the fake data is not in the decrypted RAM copy"
[ "$(psql "$LOCAL" -X -A -t -c "select count(*) from public.selftest_notes where body like '${CANARY}%'")" = 2000 ] || fail "the fake notes were not restored"
[ "$(psql "$LOCAL" -X -A -t -c "select count(*) from auth.users where email like '${CANARY}-user%'")" = 3 ] || fail "the fake users were not restored"
RES_COUNTS=$(psql "$LOCAL" -X -A -t -F ' ' -c "select 'auth.users', count(*) from auth.users union all select 'drizzle.__drizzle_migrations', count(*) from drizzle.__drizzle_migrations union all select 'public.selftest_notes', count(*) from public.selftest_notes union all select 'storage.objects', count(*) from storage.objects")
printf '%-30s %8s %8s %8s\n' table source exported restored
for t in auth.users drizzle.__drizzle_migrations public.selftest_notes storage.objects; do
  s=$(awk -v t="$t" '$1 == t {print $2}' <<<"$SRC_COUNTS"); x=$(awk -F'|' -v t="$t" '$1 == t {print $2}' <<<"$EXP_COUNTS"); r=$(awk -v t="$t" '$1 == t {print $2}' <<<"$RES_COUNTS")
  printf '%-30s %8s %8s %8s\n' "$t" "$s" "${x:-0}" "$r"; [ "$s" = "${x:-0}" ] && [ "$x" = "$r" ] || fail "$t: source, exported and restored counts differ"
done
echo "restored database contains exactly the fake users, migration and notes that were exported"
say "S4. Failure-logging test: a deliberately failing COPY with fake data in the bad value"
printf 'COPY public.selftest_notes (id) FROM stdin;\n%s-bad-uuid\n\\.\n' "$CANARY" | psql "$LOCAL" -X -q -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate > /dev/shm/notesnap-restore-files/fail-test.log 2>&1 && fail "the deliberate error did not happen"
grep -q -F -- "$CANARY" /dev/shm/notesnap-restore-files/fail-test.log && fail "psql printed the fake value despite VERBOSITY=sqlstate"
echo "psql printed only: $(head -1 /dev/shm/notesnap-restore-files/fail-test.log)"
sleep 2; docker_log_search "restore stack, after a deliberate error"
disk_search "restore stack running"
say "S5. PART G - verbatim proposed block Z, then cleanup check G"
collect_outputs   # Z keeps the backup outputs and deletes the run record; remember them so the test can remove its fake ones
# ---- BEGIN VERBATIM Z + G ----
unset PGPASSWORD DB_URL; cd "$HOME" || exit 1;
R="$HOME/.notesnap-run"; RID=$(cat "$R/run-id" 2>/dev/null);
if ! [[ "$RID" =~ ^[0-9a-f]{16}$ ]]; then echo "Z: no backup run record (~/.notesnap-run), so nothing is known to belong to a run; nothing was removed"; elif ! docker info >/dev/null 2>&1; then echo "Z: Docker is not responding; nothing was removed - start Docker (or restart the Codespace) and run Z again"; else
P="notesnap-restore-${RID:0:8}";
for c in $(docker ps -aq --no-trunc --filter "label=com.supabase.cli.project=$P"); do docker rm -f "$c" >/dev/null; done;
for v in $( { docker volume ls -q --filter "label=com.supabase.cli.project=$P"; docker volume ls -q --filter "label=notesnap.run=$RID"; } | sort -u); do docker volume rm -f "$v" >/dev/null; done;
for n in $( { docker network ls -q --no-trunc --filter "label=com.supabase.cli.project=$P"; docker network ls -q --no-trunc --filter "label=notesnap.run=$RID"; } | sort -u); do docker network rm "$n" >/dev/null; done;
left=0;
while read -r kind id path; do
case "$kind $path" in "dir /dev/shm/notesnap-ram"|"dir /dev/shm/notesnap-restore-files"|"dir $HOME/$P"|"file $HOME"/notesnap-backup/notesnap-db-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9].tar.age.partial) ;; "output "*|"intent "*) continue;; *) echo "Z: ignoring an unexpected record line"; continue;; esac;
[ -e "$path" ] || continue;
if [ "$(stat -c %d:%i:%W "$path")" = "$id" ]; then rm -rf -- "$path"; [ ! -e "$path" ] || { echo "Z: could not remove $path"; left=$((left+1)); }; else echo "Z: $path was not created by this run; not removed"; fi;
done < "$R/owned";
while read -r kind id path; do [ "$kind" = intent ] && [ -e "$path" ] || continue;
awk -v p="$path" '$1 != "intent" { s = $0; sub(/^[^ ]+ [^ ]+ /, "", s); if (s == p) f = 1 } END { exit !f }' "$R/owned" && continue;
echo "Z: NOTE $path exists but was never recorded as this run's: a step was interrupted right after creating it (it was still empty then) or someone else made it; not removed - if it is empty, delete it yourself";
done < "$R/owned";
dl=$( { docker ps -aq --filter "label=com.supabase.cli.project=$P"; docker volume ls -q --filter "label=com.supabase.cli.project=$P"; docker volume ls -q --filter "label=notesnap.run=$RID"; docker network ls -q --filter "label=com.supabase.cli.project=$P"; docker network ls -q --filter "label=notesnap.run=$RID"; } | sort -u | grep -c .);
if [ "$dl" = 0 ] && [ "$left" = 0 ]; then rm -rf -- "$R"; echo "Z done for run $RID: its Docker resources and folders are removed; run record deleted";
else echo "Z INCOMPLETE for run $RID: $dl Docker resources and $left folders/files left; run record kept - run Z again, then tell Claude"; fi;
fi;
[ ! -e "$HOME/.notesnap-run" ] || { stop "cleanup is incomplete (see the Z line above); run Z again, then tell Claude"; };
[ ! -e /dev/shm/notesnap-restore-files ] && [ ! -e /dev/shm/notesnap-ram ] && [ ! -e "$PDIR" ] || { stop "a restore folder still exists; tell Claude"; };
[ -z "$(docker ps -aq --filter "label=com.supabase.cli.project=$P"; docker volume ls -q --filter "label=notesnap.run=$RID"; docker network ls -q --filter "label=notesnap.run=$RID")" ] || { stop "a restore container, volume or network still exists; tell Claude"; };
! ls "$HOME"/notesnap-backup/*.sql >/dev/null 2>&1 || { stop "plaintext .sql files found in ~/notesnap-backup - tell Claude"; };
echo "CLEANUP COMPLETE"; ls -l "$HOME/notesnap-backup";
# ---- END VERBATIM ----
[ ! -e "$HOME/.notesnap-run" ] && [ ! -e /dev/shm/notesnap-ram ] && [ ! -e /dev/shm/notesnap-restore-files ] && [ ! -e "$PDIR" ] || fail "run record or folders left after Z and G"
[ "$(ours_left)" = 0 ] || fail "resources labelled for this test were left after Z and G"
disk_search "after cleanup"
[ -z "$DS_INCOMPLETE" ] || fail "these disk or log searches were INCOMPLETE:$DS_INCOMPLETE - the result cannot be called clean (see their PROBLEM lines)"
PASSED=1
