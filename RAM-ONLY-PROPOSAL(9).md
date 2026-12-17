# NoteSnap backup: RAM-only variant of Rev 5 — revision 4.4 (for review)

Status: **proposal only.**
- Nothing here has been run against production.
- No credentials were requested.
- The four Rev 5 kit files are unchanged. Their SHA-256 hashes were re-checked after all testing:
  - `BACKUP-PROCEDURE.md` f5d4743345b3bbe6d79c68b0f5056c76017935c94fb51a97392ca3ea66ee9879
  - `check-restore.sh` 8a9e4026a4b67254376d22409745a3934c28ed0e86c5afde236db3de00ae5b88
  - `count-backup-rows.sh` e56fffb445ccc095767591f812d02b4294f4ad1de543e2001ec8bbe24e4df234
  - `verify.sql` 318746939c67f19fbaec5fea9f2285191a1941253c7a1f9b0b0ef845cd439010
- Every block below is byte-for-byte the text the self-test runs; both are generated from the same block files.
- Revision 4 changes only what your five points required, plus one fix for a cause found while testing (the occasional start failure, point 6 below). The procedure, its order and every Rev 5 check are unchanged.

Files:
- `RAM-ONLY-PROPOSAL.md` (this document)
- `notesnap-ram-selftest.sh`, SHA-256 `f19a3c163a2508c139bdb0075e174bbc8b3fcb952940186504cabb84ab0ffcec`

## 0. Answers to your five points

### Point 1 — network exposure (the blocker)

**What CLI 3.6.0 does by default.** It creates each container with `-p <host port>:<container port>` and no address (`docker-create-args.ts`), so Docker publishes on every interface. I found no bind-address setting in the 3.6.0 `start` code path. (The only loopback publishing in the source is in the experimental stack package, which `start` doesn't use, and E1 refuses the experimental variable.) Measured on the default network: `0.0.0.0:54322`.

The CLI always prints "All services bind to 0.0.0.0 (network-accessible, not just localhost)". This is fixed text in `start.format.ts`, printed whatever the actual binding is. With revision 4 it is no longer true, as the measurements below show.

**Fix 1: loopback-only publishing, enforced by Docker.**
- E3 creates a per-run Docker network (`notesnap-net-<8 hex>`) with Docker's bridge option `com.docker.network.bridge.host_binding_ipv4=127.0.0.1`. That option sets the default host address for every port published by a container on that network.
- The network carries this run's labels (`com.supabase.cli.project=<project>` and `notesnap.run=<run id>`).
- E3 passes it to `supabase start --network-id`. In the CLI source (`ensureNetwork`), an existing network is used as-is and not recreated; the `--network-id` flag takes precedence over `SUPABASE_NETWORK_ID`.
- The self-test's fake source stack uses the same method, with its own labelled network.

**Fix 2: only the database publishes a port, and only it keeps running.**
- The restore stack was already limited to Postgres, Auth and Storage. Auth and Storage publish no ports: in 3.6.0 they are reached only through Kong, which isn't started.
- After setup, E4 now stops every container of the project except the database. Their work, creating the `auth` and `storage` schemas, is finished by then.

**Fix 3: the database accepts no known password.** Loopback binding blocks the network, but Codespaces port forwarding runs inside the Codespace and can forward loopback ports. A script can neither see nor change forwarding.
- E4 therefore sets the `postgres` role's password to a random 128-bit value. The value exists only in that terminal's `LOCAL` variable.
- E4 removes the password of every other login role (`PASSWORD NULL`). There were 9 such roles, 7 of which accepted `postgres` before; with no password, none of them can log in over TCP.
- Roles restored from `roles.sql` have no passwords: the CLI dumps them with `--no-role-passwords`.
- If you open a new window (E6), it sets a new random password. The old window's password stops working; this was tested.

**What E4 verifies before anything is restored** (each failure stops):
1. The database container belongs to this run's project and is on this run's network.
2. `docker port` for 5432 shows exactly `127.0.0.1:54322`.
3. Across all of the project's containers, the only published binding is that one.
4. `ss` shows no socket on port 54322 except `127.0.0.1:54322`.
5. A TCP connection to port 54322 fails on every address from `hostname -I` (all non-loopback addresses).
6. All other containers of the project are stopped.
7. After the password change, every login role refuses the password `postgres` over TCP.

**Measured in the clean environment.** After E4, with only fake data, a separate probe found:
```text
  docker port: 127.0.0.1:54322 | running in project: supabase_db_notesnap-restore-ea2850f5 | listeners on 54322: 127.0.0.1:54322
  default password refused for postgres, supabase_etl_admin, supabase_admin, authenticator, pgbouncer,
      supabase_auth_admin, supabase_storage_admin, supabase_replication_admin, supabase_read_only_user, supabase_functions_admin
  this window's per-run password: works
  refused at 192.0.2.2:54322, 172.17.0.1:54322, 172.18.0.1:54322 … (all 7 non-loopback addresses)
[new window: E1 + E6]
  window 1 password: no longer works
  (same results as above)
```
The self-test's source stack (all services, fake data) printed `every published port of the source stack is bound to 127.0.0.1 only and unreachable at <all 7 addresses>` for ports 54321, 54322, 54323, 54324 and 54327. In a separate check, a container on Docker's default bridge network could not connect to the restore database either.

**Negative tests.** Each of these STOPped:
- E4 against a stack started *without* the loopback network: "is not this run's database on its loopback-only network". Here the database was on `0.0.0.0:54322`.
- E4 with an extra container of the project publishing `0.0.0.0:54399`: "publishes a port other than 127.0.0.1:54322".
- E3 when a network with this run's name already exists, unlabelled: refused, and Z kept that network.

**What this does and doesn't cover** (section 12):
- A Codespaces forwarded port is **Private** by default and opens only after a GitHub sign-in as you. Making it Public takes a manual change in the Ports panel.
- If a port were forwarded and made Public, the restore database would still need the per-run password, which never leaves your terminal.
- I couldn't test GitHub's forwarding itself. Glancing at the Ports panel during Part E remains good practice, but the protection no longer depends on it.
- The self-test's fake source stack runs all services, with Supabase's well-known demo keys, on loopback only. It holds only fake data, so its passwords aren't changed.

### Point 2 — disk-search failures are visible

Revision 3 discarded the errors of `find` and `grep` (`2>/dev/null`, `grep -s`). Capturing them showed this was hiding real gaps. In the first revision 4 run, 72 to 98 errors per search had been silently skipped:
- `grep: /run/docker/netns/<id>: Invalid argument` (kernel namespace handles mounted as files);
- `find: '/proc/<pid>/net': Invalid argument`, because the deleted-file search walked into `/proc/<pid>/net`.

**Now:**
- `find` and `grep` run with `LC_ALL=C`. Their exit status and every error line are captured into a temporary folder **in RAM**, which the self-test's exit cleanup also removes. Each error is classified:
  - **deleted while the search ran**: the path no longer exists. Listed and counted under "NOT covered", because its contents couldn't be checked.
  - **namespace handle**: the path is a `nsfs` mount point. These are kernel objects with no file contents. Mount points known in advance are excluded from the search; ones that appear during it are listed.
  - **anything else** (permission denied, I/O errors, a non-zero exit without a message, an unreadable deleted-but-open file): a **PROBLEM**.
- Each location prints `searched: … - N new or changed files`, with `, NOT COMPLETE` added if it had a problem.
- With any PROBLEM, the result line reads `disk search (<label>): INCOMPLETE - N problems above; this is NOT a clean result`. The self-test then **cannot pass**: it ends with `SELF-TEST FAILED: these disk or log searches were INCOMPLETE: …`.
- If the mount list can't be read, or `/` is missing from it, the self-test fails at once.
- `docker logs` failures (for example a container whose log driver can't be read) are PROBLEMs too, and make the result INCOMPLETE.
- The deleted-but-open search now looks only at `/proc/<pid>/fd`.

**Tested:**
- positive control: canary found in 6 of 6 disk places, not flagged in `/dev/shm`;
- a new root-only file searched without `sudo`: `INCOMPLETE … NOT a clean result`, naming the file;
- a container with an unreadable log: `INCOMPLETE`;
- `findmnt` failing: `SELF-TEST FAILED: … could not list the mounts`;
- `/` missing from the list: `SELF-TEST FAILED: … root filesystem is not among the disk-backed locations`.

In every full run of the final file, all searches completed with 0 problems.

### Point 3 — the interruption window in `newfile`, and birth times

**Revision 3 behaviour.** `newfile` created the file exclusively, then appended its identity to the run record. If the shell was killed between those two steps, an empty (0-byte), unrecorded file remained:
- Z silently ignored it, because it wasn't recorded.
- The next run's preflight then refused because the folder wasn't empty.

No data could be in that file: data is written only after `newfile` returns.

**Revision 4:**
- `newfile` first appends `intent - <path>`, then creates the file exclusively, then appends `<kind> <identity> <path>`.
- The folders created in C2, E2 and E3 follow the same order.
- After a kill inside the window, Z finds an `intent` line with no identity line and prints, for example:
  `Z: NOTE ~/notesnap-backup/production-manifest-before.txt exists but was never recorded as this run's: a step was interrupted right after creating it (it was still empty then) or someone else made it; not removed - if it is empty, delete it yourself`
- Z still doesn't delete such a file, because it can't prove the file is this run's: another process could have created that path if this run's exclusive create failed.
- A G check that follows stops if it was one of the RAM folders. If it was a file in `~/notesnap-backup`, the next C2 refuses until you move it.

**Tested exactly:** the shell was killed with `kill -9` after the file was created and before its record line. Result: a 0-byte file and an `intent` line only; Z printed the NOTE, kept the file, and finished.

**Birth times.**
- Identities now use `ident`, which refuses a birth time of 0 (meaning the filesystem doesn't report creation times).
- C2 and E1 check, **before creating anything**, that the home folder and `/dev/shm` report creation times. Otherwise they STOP with "does not report file creation times, which cleanup needs to recognise this run's files; nothing was created".
- In the clean environment, home (overlay) and `/dev/shm` (tmpfs) report creation times.
- With creation times simulated as 0, C2 and E1 both stopped, and no run record or folder was created.
- Whether your Codespace reports them is checked at run time, so an unsupported system stops safely.

### Point 4 — telemetry is switched off in the blocks

- C1 and E1 now `export SUPABASE_TELEMETRY_DISABLED=1`, and the self-test sets it before its first command.
- In the CLI 3.6.0 source, `cli-settings.layer.ts` reads `SUPABASE_TELEMETRY_DISABLED`, and `getEffectiveConsent` returns "denied" when it is `1`. This comes before any saved setting is consulted.

**Tested with a logging proxy that records every host the CLI connects to**, in a home folder with no `~/.supabase`:

| | Hosts contacted | `~/.supabase/telemetry.json` |
|---|---|---|
| default | `eu.i.posthog.com` (twice), `api.github.com` | written |
| `SUPABASE_TELEMETRY_DISABLED=1` | `api.github.com` only (the CLI's version check, saved as `cli-latest`) | not written |

Every self-test run also checks that `~/.supabase/telemetry.json` was not created, and that an existing file's setting and device ID did not change (revision 4.2: the CLI refreshes an existing file's session fields and format even with telemetry off). The test environment itself did **not** set the variable, so the blocks' own setting was tested.

### Point 5 — Rev 5 files, production

- The four Rev 5 files are unchanged (hashes above, re-checked after testing).
- Nothing connected to production. No credentials were requested. PR #176 wasn't touched.

### 6. Also fixed: the occasional "stack did not start"

Revision 3 listed 2 unexplained start failures in 24 runs. Revision 4 prints the CLI's last messages, and two more occurred while I was testing:
`failed to bind host port 127.0.0.1:54324/tcp: address already in use`, with nothing listening on that port.

**Cause, reproduced exactly:**
- Linux picks a client connection's own port from 32768–60999, a range that includes 54321–54327.
- After such a connection closes, its port stays in TCP TIME-WAIT for about 60 seconds.
- Docker 29 refuses to bind a port in that state. I created one closed connection with local port 54324: Docker failed with the identical message; 62 seconds later it bound.

**Fix:**
- E3 waits up to 70 seconds while any socket still uses port 54322, printing "waiting up to 70 seconds for port 54322 to be released". If the port is still in use after that, it stops.
- The self-test preflight does the same for 54321–54327.
- In the self-test, E3 now regularly waits briefly, because the fake source stack has just released 54322. No start failure occurred afterwards.

### Revision 4.4: "could not switch off crash dumps for database process …" in your Codespace

**Cause, reproduced exactly.** Revision 4.3 set each database process's limit while acting as that process's own user (`sudo setpriv … prlimit`). That drops every capability. The kernel then allows *lowering* a limit, but not *raising* the hard limit (`kernel/sys.c`, `do_prlimit`: `if (new_rlim->rlim_max > rlim->rlim_max && !capable(CAP_SYS_RESOURCE)) retval = -EPERM;`).
- In my environment Docker started the database with core limit `0 unlimited`, so `1 1` lowered the hard limit, and it worked.
- When I started the same image with a hard core limit of **0** (`--ulimit core=0:0`), revision 4.3's lines stopped with your exact message: `STOP: could not switch off crash dumps for database process <pid>`. The error they discarded was `prlimit: failed to set the CORE resource limit: Operation not permitted`.
- A hard limit of 0 does **not** protect against your crash handler, because piped dumps ignore every limit except 1. The limit still has to become 1, and raising it from 0 needs `CAP_SYS_RESOURCE`.

I can't see your Codespace's limits, so this is the explanation I reproduced, not one I observed there. The other way this call can fail is a security module such as AppArmor refusing a process without `CAP_SYS_RESOURCE`. The correction below covers that too, and if it still fails, the new message names the cause.

**Correction (E4 only).** For each database process:
1. First try as root: `sudo prlimit --pid <pid> --core=1:1`. Root with `CAP_SYS_RESOURCE` may raise a hard limit and change any user's process, and a privileged Codespace (needed to run Docker inside it) normally has that capability.
2. Only if that fails, try the revision 4.3 way (the process's own user), which is enough when the hard limit only needs lowering.
3. If both fail, STOP with the process name, its current limits and both error messages. For a hard limit of 0, it adds that raising it needs `CAP_SYS_RESOURCE`, which was refused.

The check afterwards is unchanged: every database process must read exactly `1 1`, or E4 stops. Nothing else changed.

### Revision 4.3: why a 1-byte limit stops piped crash dumps although core(5) says the limit is ignored, and a check that proves it in your Codespace

**The discrepancy.** core(5) says: "RLIMIT_CORE will be ignored if the system is configured to pipe core dumps to a program." That is true for every value but one, and the manual doesn't mention the exception. In the kernel's own code (`fs/coredump.c`, the pipe branch of `do_coredump`), identical in every version I checked (4.15, 5.4, 5.15, 6.1, 6.2, 6.5, 6.8, 6.11, 6.12, 6.14, 6.16):
```c
if (cprm.limit == 1) {
        /* See umh_pipe_setup() which sets RLIMIT_CORE = 1.
         *
         * Normally core limits are irrelevant to pipes, since
         * we're not writing to the file system, but we use
         * cprm.limit of 1 here as a special value, this is a
         * consistent way to catch recursive crashes. ... */
        printk(KERN_WARNING "Process %d(%s) has RLIMIT_CORE set to 1\n", ...);
        printk(KERN_WARNING "Aborting core\n");
        goto fail_unlock;
}
cprm.limit = RLIM_INFINITY;
```
- Any other limit (0, 4096, unlimited) is replaced by "infinity". That is the documented "ignored", and it is why revision 4.1's `ulimit -c 0` let 466,944 bytes through in my test.
- A limit of exactly 1 byte makes the kernel stop before it starts the handler. The kernel uses this value to stop a crash handler from crashing into itself (it sets it on the handler process); any process with that limit gets the same treatment.
- My revision 4.2 measurements match the code, not a contradiction: limit 0 and 4096 reached the handler; limit 1 did not, and the kernel logged the abort.

**What can't be guaranteed in advance:** your Codespace runs on Microsoft's kernel, not one I tested. It is very likely to contain this code, which was identical in every version I checked from 2018 (4.15) to 2025 (6.16), but a modified kernel could lack it. So revision 4.3 no longer assumes it. It **tests it in your Codespace, in every RAM check** (C1b and E1b), before any production data exists in that terminal:
1. **Control:** a throwaway `sleep` is crashed with limit 0. The kernel must report it as "core dumped", which shows that a crash handler is configured and reached on this system.
2. **Test:** a second `sleep` is crashed with limit 1. The kernel must report it as **not** dumped.
3. Only then does the terminal take the 1-byte limit. E4 gives the database processes the same limit and checks each one, as in revision 4.2.

The flag is the "core dumped" bit the kernel puts in the exit status (`WCOREDUMP`). `perl` reads it, because bash can't; `perl` is part of every Ubuntu system. On this kernel the flag was set whenever the handler was started, including one that exits without reading the dump, and clear when the kernel aborted.

If either result is wrong, the block stops:
- `could not confirm how this system handles crash dumps sent to a crash handler`;
- `this system sends crash dumps to the crash handler even with a 1-byte limit …, so they cannot be prevented here`.

That is the explicit answer if your Codespace's kernel lacks the exception: **piped crash dumps could then not be prevented from inside the Codespace, and the procedure must not continue there.** If `core_pattern` is an ordinary file name, no test crash is made: the file limit applies as documented, and 1 byte is below the smallest possible dump.

**The cost of the check.** Each RAM check sends one crash report of the throwaway `sleep` to your Codespace's crash handler (apport, which runs on the host machine, outside your Codespace). That process holds no data. The self-test runs the RAM check twice, and so does the real procedure (C1b, E1b).

### Revision 4.2: the two results from your Codespace

Your Revision 4.1 self-test in GitHub Codespaces stopped with `STOP: crash dumps are sent to a crash handler or a fixed folder (|/usr/share/apport/apport -p%p)` and warned `the Supabase CLI telemetry file changed during the test`. Both are explained below, and both causes were reproduced in my environment.

**1. Crash dumps: the STOP was correct, and the risk was real.**
- Your Codespace's kernel setting `/proc/sys/kernel/core_pattern` pipes every crash to Ubuntu's crash reporter, apport. A Codespace is a container, and this setting belongs to the host kernel, so it can't be changed from inside the Codespace. The handler runs on the host VM, outside your Codespace.
- Revision 4.1 switched core dumps off with `ulimit -c 0`. **That does not stop piped crash dumps.** I set the same kind of pipe handler in my test kernel:
  - a crashing process with `ulimit -c 0` still delivered its whole memory image (466,944 bytes) to the handler;
  - a crashing Postgres backend in the Supabase database image delivered **186 MB**. That container's processes don't inherit the terminal's setting at all: they started with a limit of 0 soft and unlimited hard.
- The kernel ignores the core limit for piped dumps, with one exception: a limit of exactly **1 byte**, which it treats as "abort the core" (revision 4.3 explains this against core(5) and adds a check that proves it on your system) (`coredump: … RLIMIT_CORE is set to 1, aborting core`). For a core file on disk, a 1-byte limit is also below the minimum dump size, so no file is written. Both cases were tested.

**The correction:**
- **C1b/E1b (RAM safety checks):** set the terminal's core limit to 1 byte (soft and hard) with `prlimit`, check it reads exactly `1 1`, and accept a crash handler or folder in `core_pattern`, because nothing reaches either one now. Every program started from that terminal inherits the limit: the CLI, its `pg_dump`, `psql`, `age`, `tar`. Only the kernel's socket handler (`@…`), which I could not test, still stops.
- **E4:** before any data is restored, set the same limit on every process of the restore database container, then check each one reads `1 1`. The image has no `prlimit`, so this runs from the Codespace. It uses `sudo setpriv` to take each process's own user and group, the permission the kernel requires, then `prlimit --pid`. New Postgres processes started later inherit the limit from the main process.
- E4 stops if:
  - `sudo` or `setpriv` is missing;
  - the container's processes aren't visible from the Codespace (Docker running outside it);
  - any limit doesn't read `1 1`.
- **E6** (a new window) re-checks the limit on every database process.
- Part C needs no container change: production data in Part C passes only through programs started from Terminal P.

**2. The telemetry warning: telemetry was off; the self-test's check was too strict.**
- Your Codespace already had `~/.supabase/telemetry.json` from earlier CLI runs, made before telemetry was switched off. My test home had none.
- With `SUPABASE_TELEMETRY_DISABLED=1`, CLI 3.6.0 still updates an existing file. In the source (`telemetry-state.layer.ts`): "While telemetry is disabled, updates an existing file but never creates one".
- In my reproduction, `supabase db dump` and `supabase stop` rewrote it:
  - from `{"consent": "granted", "device_id": …, "session_id": …, "session_last_active": <number>}`
  - to `{"enabled":true,"device_id":<same>,"session_id":<new>,"session_last_active":"<time>","schema_version":1}`.
- Through a proxy that logs every connection, the same commands with telemetry off contacted only `api.github.com` (the version check). The control run, with the same commands and telemetry not disabled, contacted `eu.i.posthog.com` three times.

**The correction (self-test only):** compare only the opt-in setting and identity: `consent`/`enabled` (treating `"consent":"granted"` as `"enabled":true`), `device_id` and `distinct_id`. A new file, a changed setting or a changed identity still makes the test fail.

### Revision 4.1: the deleted-but-open file search (self-test only)

No production block changed. In the self-test:
- The `find` pattern is now `-lname '* (deleted)'`, the kernel's exact suffix. **The revision 4 pattern `'*(deleted)'` was not broken:** in `find -lname`, `(` and `)` are ordinary characters, so it already matched `… (deleted)`. In my tests both patterns matched the same file (GNU findutils 4.9.0), and the revision 4 positive control found its canary through `/proc/<pid>/fd/7`. The new pattern is stricter: a link target merely ending in `(deleted)` without the space no longer matches.
- The scan is now one function, `deleted_open_scan`, used both by every disk search and by a new step S0b. S0b opens a file in RAM holding the canary, deletes it while keeping it open, and requires the scan to find it. After closing the file, it requires the scan to find no canary and report no problems. If either check fails, the self-test fails before anything is created.

### What changed in the blocks since revision 3

| Block | Change |
|---|---|
| C1 | `export SUPABASE_TELEMETRY_DISABLED=1`; new `ident` (identity, refusing a missing birth time); `newfile` writes an `intent` line before creating. |
| C2 | First checks that home and `/dev/shm` report creation times; writes an `intent` line before creating the RAM folder. |
| C9 | Records the archive through `ident`. |
| E1 | As C1 (telemetry, `ident`, `newfile`); requires `ss` and `hostname`; checks creation times; defines `NET`; `LOCAL` stays empty until E4 sets it. |
| E2 | `intent` line before creating the RAM restore folder. |
| E3 | Refuses if a network with this run's name exists or a network carries this run's label; waits up to 70 s for port 54322 to be released; creates the labelled loopback-only network; `supabase start --network-id`. |
| E4 | Network checks 1–5, stops the helper containers, sets the per-run password, checks every role refuses the default; `is_restore_db` requires exactly `127.0.0.1:54322`. |
| E6 | Checks the container, network and binding; sets a new per-run password for the new window. |
| Z | Also removes networks labelled with this run's ID; reports `intent` paths that were never recorded (NOTE, not removed); no duplicate removals. |
| G | Also checks for networks labelled with this run's ID. |
| unchanged | RAMCHECK, B0–B6, C8, C9-retry, C9b, E5, F1, F2, F3 |


## 1. Why Rev 5 cannot be used as written

Rev 5 writes plaintext production data to persistent disk in four places:
1. `~/notesnap-backup/*.sql`
2. Docker's log of the `pg_dump` container. This happens even when the dump is streamed straight into `age`; I measured it.
3. `.verify/` during C9.
4. `~/notesnap-restore-files/` and the restore database's Docker volume.

## 2. Summary of the RAM-only design

| Rev 5 | RAM-only variant |
|---|---|
| — | RAM safety checks at the start of Terminals P and L (CLI 3.6.0, `/dev/shm` is tmpfs with at least 32 MB free, no swap, crash dumps off: core limit 1 byte, which also stops piped crash handlers such as apport; E4 sets the same limit on the restore database's processes) |
| — | Run record `~/.notesnap-run` (random ID and the identity of everything the run creates; no data, no secrets) |
| Dumps on disk | Dumps in `/dev/shm/notesnap-ram` (mode 700), using absolute `-f` paths |
| `pg_dump` in a Docker container | The CLI's built-in `pg_dump` (`SUPABASE_EXPERIMENTAL_STACK_ENABLED=1`). Docker is made unreachable (`DOCKER_HOST` points at a socket that doesn't exist), so a fallback to Docker fails without writing anything |
| `.verify` on disk | `.verify` in RAM; C8 first checks there is enough RAM for it; C9b deletes the RAM dumps once the archive is verified |
| Decrypt to disk | Decrypt to `/dev/shm/notesnap-restore-files`, and compare with the C9 checksums |
| Restore database on a disk volume, fixed project name | Per-run project `notesnap-restore-<id>`; volume pre-created as tmpfs and labelled; E4 proves the data directory and WAL are on tmpfs; only Postgres, Auth and Storage are started |
| Restore database on all interfaces, password `postgres` | Per-run loopback-only Docker network; E4 proves the only published port is `127.0.0.1:54322` and it is unreachable on every other address; Auth and Storage are stopped after setup; random per-run password, every other login role without a password |
| CLI telemetry on by default | `SUPABASE_TELEMETRY_DISABLED=1` in C1 and E1 |
| Postgres logs failing rows | E4 switches off server logging for the `postgres` role; E5 shows only error codes (`VERBOSITY=sqlstate`); `restore.log` stays in RAM |
| F4 sign-in | Skip it (Auth would log the account's email to disk; it also needs the API gateway, which isn't started) |
| — | Block Z: removes only this run's resources |

## 3. Step 0: the self-test (fake data only; for later — please don't run it yet)

When you decide to run it:
1. Create `~/notesnap-ram-selftest.sh` in the Codespace editor and paste in the file. Check it (expected `f19a3c163a2508c139bdb0075e174bbc8b3fcb952940186504cabb84ab0ffcec`):
```bash
sha256sum ~/notesnap-ram-selftest.sh
```
2. In a **new** terminal:
```bash
bash ~/notesnap-ram-selftest.sh
```
3. `age` asks for a passphrase 4 times. Use a **throwaway** one.
4. Requirements:
   - passwordless `sudo`, used only for read-only disk searches;
   - no `~/.notesnap-run`;
   - `~/notesnap-backup` empty or absent;
   - no `/dev/shm/notesnap-ram` or `/dev/shm/notesnap-restore-files`;
   - nothing using ports 54321–54327 (it waits up to 70 seconds for recently closed connections to release them);
   - `ss` and `hostname` installed (standard in Codespaces images).

   If any of these fails, it stops before creating anything.
5. The first run downloads the Supabase images (several GB) and the CLI's built-in Postgres client (about 380 MB).
6. It must end with `SELF-TEST PASSED - all fake data and test resources removed`. Before that it must say `pre-existing Docker resources untouched: …` and a `Supabase CLI telemetry file …` line ending `(telemetry was off)`, and every `disk search (…)` result line must begin `no fake data`. A line saying `INCOMPLETE` means the test did not pass.
7. It takes about 5 minutes after the first download (E3 may wait up to 70 seconds for port 54322).

## 4. Part C — Terminal P (`bash --noprofile --norc`)

**C1.**
<!-- run:P -->
```bash
set -o pipefail; umask 077;
stop() { echo "STOP: $*" >&2; unset PGPASSWORD DB_URL; exit 1; };
unset HISTFILE; export SUPABASE_TELEMETRY_DISABLED=1;
ident() { local i; i=$(stat -c %d:%i:%W "$1" 2>/dev/null) && [ "${i##*:}" -gt 0 ] 2>/dev/null && echo "$i"; };
newfile() { local i; i=$(ident "$2") && grep -qxF "$1 $i $2" "$HOME/.notesnap-run/owned" && return 0; [ ! -e "$2" ] && echo "intent - $2" >> "$HOME/.notesnap-run/owned" && ( set -C; : > "$2" ) 2>/dev/null && i=$(ident "$2") && echo "$1 $i $2" >> "$HOME/.notesnap-run/owned"; };
echo "protected shell ready (Supabase CLI telemetry is off in this window)";
```

**C1b. RAM safety checks.**
<!-- run:P -->
```bash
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
```

**C2. Run record and RAM folder.**
<!-- run:P -->
```bash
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
```

**C3 and C4:** unchanged from Rev 5.

**Block 0.**
<!-- run:P -->
```bash
[ "$PWD" = /dev/shm/notesnap-ram ] || { stop "not in /dev/shm/notesnap-ram; start Part C again"; };
[ "$(stat -f -c %T "$PWD")" = tmpfs ] || { stop "the current folder is not in RAM"; };
[ -z "${SUPABASE_WORKDIR:-}" ] || { stop "SUPABASE_WORKDIR is set; the CLI could use another folder"; };
for d in /dev/shm/notesnap-ram /dev/shm /dev /; do ! ls "$d"/supabase/config.* >/dev/null 2>&1 || { stop "found $d/supabase/config.* - the CLI could use another folder"; }; done;
echo "output location OK: dump files will be written only to $PWD (RAM)";
```

**Block 1. Roles.**
<!-- run:P -->
```bash
SUPABASE_EXPERIMENTAL_STACK_ENABLED=1 DOCKER_HOST=unix:///nonexistent/notesnap-no-docker.sock supabase db dump --remote="${DB_URL:?not set - start Part C again}" -f /dev/shm/notesnap-ram/roles.sql --role-only || { rm -f /dev/shm/notesnap-ram/roles.sql; stop "roles dump failed"; };
[ "$(grep -v '^[[:space:]]*$' roles.sql | tail -n 1)" = "RESET ALL;" ] || { rm -f roles.sql; stop "roles.sql is incomplete"; };
echo "roles.sql OK";
```

**Block 2. Schema.**
<!-- run:P -->
```bash
SUPABASE_EXPERIMENTAL_STACK_ENABLED=1 DOCKER_HOST=unix:///nonexistent/notesnap-no-docker.sock supabase db dump --remote="${DB_URL:?not set - start Part C again}" -f /dev/shm/notesnap-ram/schema.sql || { rm -f /dev/shm/notesnap-ram/schema.sql; stop "schema dump failed"; };
grep -q '^CREATE TABLE IF NOT EXISTS "public"' schema.sql || { rm -f schema.sql; stop "schema.sql has no public tables"; };
echo "schema.sql OK";
```

**Block 3. Production manifest BEFORE.**
<!-- run:P -->
```bash
newfile output "$HOME/notesnap-backup/production-manifest-before.txt" || { stop "production-manifest-before.txt already exists or cannot be created"; };
psql "${DB_URL:?not set - start Part C again}" -X -A -t -q -v ON_ERROR_STOP=1 -f "$HOME/notesnap-kit/verify.sql" > "$HOME/notesnap-backup/production-manifest-before.txt" || { rm -f "$HOME/notesnap-backup/production-manifest-before.txt"; stop "manifest (before) failed"; };
grep -q '^drizzle_migration|' "$HOME/notesnap-backup/production-manifest-before.txt" || { stop "manifest (before) is incomplete"; };
echo "production-manifest-before.txt OK";
```

**Block 4. Data dump** (all Rev 5 checks, including the Storage guard).
<!-- run:P -->
```bash
SUPABASE_EXPERIMENTAL_STACK_ENABLED=1 DOCKER_HOST=unix:///nonexistent/notesnap-no-docker.sock supabase db dump --remote="${DB_URL:?not set - start Part C again}" -f /dev/shm/notesnap-ram/data.sql --use-copy --data-only -x "storage.buckets_vectors" -x "storage.vector_indexes" || { rm -f /dev/shm/notesnap-ram/data.sql; stop "data dump failed"; };
[ "$(grep -v '^[[:space:]]*$' data.sql | tail -n 1)" = "RESET ALL;" ] || { rm -f data.sql; stop "data.sql is incomplete"; };
grep -q '^COPY "auth"."users"' data.sql || { rm -f data.sql; stop "data.sql has no auth.users data"; };
grep -q '^COPY "drizzle"."__drizzle_migrations"' data.sql || { rm -f data.sql; stop "data.sql has no migration history"; };
grep -q '^COPY "storage"."objects"' data.sql || { rm -f data.sql; stop "data.sql has no storage.objects table"; };
objects=$("$HOME/notesnap-kit/count-backup-rows.sh" data.sql | awk -F'|' '$1=="storage.objects"{print $2}');
[ "$objects" = 0 ] || { stop "production has $objects Storage files; their contents are NOT in this backup - do not continue, tell Claude"; };
echo "data.sql OK: $(grep -c '^COPY ' data.sql) tables; auth.users rows: $("$HOME/notesnap-kit/count-backup-rows.sh" data.sql | awk -F'|' '$1=="auth.users"{print $2}'); Storage files: $objects";
```

**Block 5. Production manifest AFTER.**
<!-- run:P -->
```bash
newfile output "$HOME/notesnap-backup/production-manifest-after.txt" || { stop "production-manifest-after.txt already exists or cannot be created"; };
psql "${DB_URL:?not set - start Part C again}" -X -A -t -q -v ON_ERROR_STOP=1 -f "$HOME/notesnap-kit/verify.sql" > "$HOME/notesnap-backup/production-manifest-after.txt" || { rm -f "$HOME/notesnap-backup/production-manifest-after.txt"; stop "manifest (after) failed"; };
grep -q '^drizzle_migration|' "$HOME/notesnap-backup/production-manifest-after.txt" || { stop "manifest (after) is incomplete"; };
echo "production-manifest-after.txt OK";
```

**Block 6. Clear the password and URL.**
<!-- run:P -->
```bash
unset PGPASSWORD DB_URL;
[ -z "${PGPASSWORD:-}" ] && [ -z "${DB_URL:-}" ] && echo "password and URL cleared";
```

**C8. Encrypt** (your real passphrase, twice).
<!-- run:P -->
```bash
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
```

**C9. Verify the archive** (unpacked in RAM).
<!-- run:P -->
```bash
cd /dev/shm/notesnap-ram || { stop "cannot open the RAM folder"; };
rm -rf .verify && mkdir -m 700 .verify || { stop "cannot create .verify"; };
age -d "${A:?not set - see C9-retry}.partial" | tar -xf - -C .verify || { rm -rf .verify "$A.partial"; stop "archive could not be decrypted or unpacked; deleted"; };
cmp -s .verify/SHA256SUMS SHA256SUMS && (cd .verify && sha256sum -c --quiet SHA256SUMS) || { rm -rf .verify "$A.partial"; stop "archive contents do not match; deleted"; };
rm -rf .verify && newfile output "$HOME/notesnap-backup/SHA256SUMS" && cp SHA256SUMS "$HOME/notesnap-backup/SHA256SUMS" && mv "$A.partial" "$A" && i=$(ident "$A") && echo "output $i $A" >> "$HOME/.notesnap-run/owned" || { stop "could not finish the archive; see C9-retry"; };
echo "BACKUP ARCHIVE VERIFIED: $(basename "$A")";
```

**C9b. Delete the RAM copy.**
<!-- run:P -->
```bash
[ -s "${A:?not set}" ] && [ -s "$HOME/notesnap-backup/SHA256SUMS" ] || { stop "the verified archive is missing - do not delete the RAM copy, tell Claude"; };
cd "$HOME/notesnap-backup" && rm -rf /dev/shm/notesnap-ram || { stop "could not delete the RAM copy; run cleanup block Z"; };
[ ! -e /dev/shm/notesnap-ram ] || { stop "the RAM copy still exists; run cleanup block Z"; };
echo "RAM copy of the dumps deleted; only the encrypted archive holds the data now";
```

**C9-retry** (only if C8 or C9 stopped). In a new protected shell, run C1, C1b, then this block, then C8, C9 and C9b:
<!-- run:Pretry -->
```bash
R="$HOME/.notesnap-run";
grep -qxE '[0-9a-f]{16}' "$R/run-id" 2>/dev/null || { stop "no run record (~/.notesnap-run); run cleanup block Z and start Part C again from C1"; };
cd /dev/shm/notesnap-ram || { stop "the RAM folder is gone (was the Codespace restarted?); run cleanup block Z and start Part C again from C1"; };
grep -q "^dir $(stat -c %d:%i:%W /dev/shm/notesnap-ram) /dev/shm/notesnap-ram\$" "$R/owned" || { stop "/dev/shm/notesnap-ram was not created by this run; tell Claude"; };
rm -rf .verify;
while read -r kind id path; do case "$kind $path" in "file $HOME"/notesnap-backup/notesnap-db-*.tar.age.partial|"output $HOME/notesnap-backup/SHA256SUMS") [ -f "$path" ] && [ "$(stat -c %d:%i:%W "$path")" = "$id" ] && rm -f -- "$path";; esac; done < "$R/owned";
for f in roles.sql schema.sql data.sql; do [ -s "$f" ] || { stop "$f is missing; run cleanup block Z and start Part C again from C1"; }; done;
for f in production-manifest-before.txt production-manifest-after.txt; do [ -s "$HOME/notesnap-backup/$f" ] || { stop "$f is missing; run cleanup block Z and start Part C again from C1"; }; done;
! ls "$HOME"/notesnap-backup/*.tar.age >/dev/null 2>&1 || { stop "a verified archive already exists; nothing to retry"; };
[ ! -e "$HOME/notesnap-backup/SHA256SUMS" ] || { stop "a SHA256SUMS that this run did not create is in ~/notesnap-backup; tell Claude"; };
! ls "$HOME"/notesnap-backup/*.partial >/dev/null 2>&1 || { stop "a .partial archive that this run did not create is in ~/notesnap-backup; tell Claude"; };
echo "ready to retry C8 and C9";
```

**C10.** Type `exit`.

## 5. Part D — unchanged

## 6. Part E — Terminal L (`bash --noprofile --norc`)

**E1.** Uses the run record that C2 created (or, if Z removed it after a failed Part E, creates a new one) and derives this run's restore project name.
<!-- run:L -->
```bash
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
```

**E1b. RAM safety checks** (the same block as C1b):
<!-- run:L -->
```bash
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
```

**E2. Decrypt into RAM.**
<!-- run:L -->
```bash
[ ! -e /dev/shm/notesnap-restore-files ] || { stop "/dev/shm/notesnap-restore-files already exists; run cleanup block Z first"; };
echo "intent - /dev/shm/notesnap-restore-files" >> "$R/owned" && mkdir -m 700 /dev/shm/notesnap-restore-files && i=$(ident /dev/shm/notesnap-restore-files) && echo "dir $i /dev/shm/notesnap-restore-files" >> "$R/owned" && cd /dev/shm/notesnap-restore-files || { stop "cannot create the RAM restore folder"; };
[ "$(stat -f -c %T "$PWD")" = tmpfs ] || { stop "the restore folder is not in RAM"; };
age -d "$HOME"/notesnap-backup/notesnap-db-*.tar.age | tar -xf - || { stop "decryption failed"; };
sha256sum -c SHA256SUMS || { stop "checksums do not match"; };
cmp -s SHA256SUMS "$HOME/notesnap-backup/SHA256SUMS" || { stop "the archive does not match the checksums recorded in C9"; };
echo "decrypted into RAM: $PWD";
```

**E3. This run's project folder, RAM volume, loopback-only network, and only Postgres + Auth + Storage.** `supabase start` prints "Starting database from backup..." because the volume was pre-created. That message is cosmetic. The CLI 3.6.0 source treats a pre-created volume with no `PG_VERSION` as fresh and runs the normal setup; the log shows "Initialising schema…".
<!-- run:L -->
```bash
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
```

**E4. Prove the database is this run's, reachable only on 127.0.0.1, disposable, in RAM and not logging; stop the helpers; set the per-run password; then mark it.**
<!-- run:L -->
```bash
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
```

**E5. Restore.**
<!-- run:L -->
```bash
is_restore_db || { stop "not the marked disposable database"; };
psql "$LOCAL" -X -q -v ON_ERROR_STOP=1 -c 'ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM anon, authenticated;' || { stop "default privileges step failed"; };
psql --single-transaction --variable ON_ERROR_STOP=1 --variable VERBOSITY=sqlstate --file /dev/shm/notesnap-restore-files/roles.sql --file /dev/shm/notesnap-restore-files/schema.sql --command 'SET session_replication_role = replica' --file /dev/shm/notesnap-restore-files/data.sql --dbname "$LOCAL" > /dev/shm/notesnap-restore-files/restore.log 2>&1 || { stop "restore failed (nothing was kept): $(grep -m1 'ERROR' /dev/shm/notesnap-restore-files/restore.log)"; };
! grep -q 'ERROR' /dev/shm/notesnap-restore-files/restore.log || { stop "restore.log contains errors: $(grep -m1 'ERROR' /dev/shm/notesnap-restore-files/restore.log)"; };
is_restore_db && echo "RESTORE COMPLETED into the marked disposable database";
```

**E6** (only if you closed Terminal L after E4). In a new protected shell, run E1, E1b, then this block. It sets a new per-run password, because the old one existed only in the closed window:
<!-- run:Lresume -->
```bash
[ "$(docker inspect -f '{{index .Config.Labels "com.supabase.cli.project"}} {{.HostConfig.NetworkMode}}' "$DBC" 2>/dev/null)" = "$P $NET" ] && [ "$(docker port "$DBC" 5432/tcp)" = 127.0.0.1:54322 ] || { stop "port 54322 is not this run's loopback-only restore database"; };
LPW=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n'); [[ "$LPW" =~ ^[0-9a-f]{32}$ ]] || { stop "could not make a random password"; };
printf "ALTER ROLE postgres PASSWORD '%s';\n" "$LPW" | docker exec -i "$DBC" psql -U supabase_admin -d postgres -X -q -v ON_ERROR_STOP=1 || { stop "could not set a new per-run database password"; };
LOCAL="postgresql://postgres:$LPW@127.0.0.1:54322/postgres";
is_restore_db() { [ "$(psql "$LOCAL" -X -A -t -c "select shobj_description(oid,'pg_database') from pg_database where datname = current_database()")" = notesnap-disposable-restore ] && [ "$(docker port "$DBC" 5432/tcp)" = 127.0.0.1:54322 ]; };
is_restore_db || { stop "port 54322 is not the marked disposable database"; };
[ -s /dev/shm/notesnap-restore-files/data.sql ] || { stop "the RAM restore files are gone (Codespace restarted?); run cleanup block Z and start Part E again"; };
dbn=0; for p in $(docker top "$DBC" -eo pid | awk 'NR > 1'); do l=$(awk '/^Max core file size/ {print $5, $6}' "/proc/$p/limits" 2>/dev/null) || { [ ! -d "/proc/$p" ] || { stop "could not read the crash-dump limit of database process $p"; }; continue; }; [ "$l" = "1 1" ] || { stop "database process $p can still write crash dumps (was E4 completed?)"; }; dbn=$((dbn+1)); done;
[ "$dbn" -gt 0 ] || { stop "no database processes found"; };
echo "LOCAL DISPOSABLE DATABASE CONFIRMED (crash dumps off for its $dbn processes)";
```


## 7. Part F (Rev 5 logic), Part G, Block Z

**F1.**
<!-- run:L -->
```bash
is_restore_db || { stop "not the marked disposable database"; };
"$HOME/notesnap-kit/check-restore.sh" /dev/shm/notesnap-restore-files/data.sql "$LOCAL" || { stop "row check failed"; };
```

**F2.**
<!-- run:L -->
```bash
is_restore_db || { stop "not the marked disposable database"; };
newfile output "$HOME/notesnap-backup/restored-manifest.txt" || { stop "restored-manifest.txt exists but was not made by this run"; };
psql "$LOCAL" -X -A -t -q -v ON_ERROR_STOP=1 -v expect_marker=notesnap-disposable-restore -f "$HOME/notesnap-kit/verify.sql" > "$HOME/notesnap-backup/restored-manifest.txt" || { stop "verify.sql failed or refused"; };
cd "$HOME/notesnap-backup" || { stop "cannot open ~/notesnap-backup"; };
structure() { grep -vE '^(rows|ids|sequence)\|' "$1"; };
cmp -s <(structure production-manifest-before.txt) <(structure production-manifest-after.txt) || { stop "production's structure changed during the backup (a deploy or migration ran?) - do not continue, tell Claude"; };
if ! cmp -s <(structure production-manifest-after.txt) <(structure restored-manifest.txt); then echo "Structure checks that differ (names only):"; diff <(structure production-manifest-after.txt) <(structure restored-manifest.txt) | grep -E '^[<>]' | cut -c3- | cut -d'|' -f1 | sort -u; stop "restored structure differs from production"; fi;
echo "STRUCTURE MATCHES PRODUCTION";
```

**F3.**
<!-- run:L -->
```bash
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
```

**F4: skip.**

**G. Cleanup.** In Terminal L, first run **block Z** (below), then this check:
<!-- run:L -->
```bash
[ ! -e "$HOME/.notesnap-run" ] || { stop "cleanup is incomplete (see the Z line above); run Z again, then tell Claude"; };
[ ! -e /dev/shm/notesnap-restore-files ] && [ ! -e /dev/shm/notesnap-ram ] && [ ! -e "$PDIR" ] || { stop "a restore folder still exists; tell Claude"; };
[ -z "$(docker ps -aq --filter "label=com.supabase.cli.project=$P"; docker volume ls -q --filter "label=notesnap.run=$RID"; docker network ls -q --filter "label=notesnap.run=$RID")" ] || { stop "a restore container, volume or network still exists; tell Claude"; };
! ls "$HOME"/notesnap-backup/*.sql >/dev/null 2>&1 || { stop "plaintext .sql files found in ~/notesnap-backup - tell Claude"; };
echo "CLEANUP COMPLETE"; ls -l "$HOME/notesnap-backup";
```

Download the `.age` archive from the Codespace Explorer (it is encrypted), then delete the Codespace.

**Z. Cleanup of this run.** Run it in any terminal, at any time. It never connects to production. It removes only what section 8 describes, and never the archive, `SHA256SUMS` or the manifests.
<!-- run:any -->
```bash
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
```


| If this fails… | Plaintext is in | Do this |
|---|---|---|
| C1b or E1b | nowhere | Tell me the STOP line. |
| C2 | nowhere | Follow the STOP line (run Z, or move old files). |
| Blocks 0–6 | RAM only | Run **Z**, move the manifests out of `~/notesnap-backup`, then start Part C again from C1. |
| C8 or C9 | RAM only | Use **C9-retry**, or run **Z** and start Part C again. |
| C9b | RAM only | Run **Z** (the archive is already verified). |
| E2–E5, F1–F3 | RAM only | Run **Z** (Part C's archive and manifests stay). Move `restored-manifest.txt` and `f3-result.txt` out of `~/notesnap-backup` if they exist, then start Part E again from E1 in a new window (E1 makes a new run record). |
| Codespace stops or restarts | nothing (RAM is wiped) | Run **Z** (the run record is on disk), then continue as above. |
| Z says INCOMPLETE | — | Run Z again; if it repeats, send me the Z lines. |
| Z prints `NOTE … was never recorded` | — | A step was interrupted right after creating that file or folder (it was still empty). Check it is empty, then delete it yourself. |
| E3 waits for port 54322 | — | Normal for up to 70 seconds after another local database used the port. If E3 then stops, stop the other program or Supabase project using the port. |

## 8. How cleanup decides what belongs to this run (point 3)

**Run record** `~/.notesnap-run/` (mode 700, on disk, no data and no secrets):
- `run-id`: 16 random hex characters.
- `owned`: one line per created item, as `<kind> <device:inode:birth-time> <path>`, preceded by an `intent - <path>` line written just before the item is created. The kinds are:
  - `dir`: the RAM folders and the restore project folder; Z removes these.
  - `file`: the `.partial` archive; Z removes it.
  - `output`: manifests, `SHA256SUMS`, archive, `restored-manifest.txt`, `f3-result.txt`; Z keeps these.

**How an entry becomes trustworthy:**
- `mkdir` fails if the folder exists, so a recorded folder was made by the run.
- Files are made with `( set -C; : > file )` (exclusive create) and recorded **before** data is written into them.
- An identity is accepted only with a non-zero birth time (`ident`). C2 and E1 check, before creating anything, that home and `/dev/shm` report birth times.
- Z deletes a recorded path only if its device, inode and birth time still match. A folder deleted and re-created by someone else has a different identity and is reported, not removed.
- Z also accepts only these path shapes:
  - `/dev/shm/notesnap-ram`
  - `/dev/shm/notesnap-restore-files`
  - `~/notesnap-restore-<this run's id>`
  - `~/notesnap-backup/notesnap-db-<8 digits>.tar.age.partial`

  A tampered or unexpected record line is ignored. This was tested with a line pointing at another folder, which was kept.

**Docker resources** are this run's only if they carry `com.supabase.cli.project=notesnap-restore-<8 hex>`, or (the RAM volume and the loopback-only network) `notesnap.run=<run id>`:
- E3 refuses if any already exist.
- The CLI 3.6.0 source sets the project label on every container, volume and network it creates (`docker-ids.ts`: "The Docker label every container/volume/network created by `supabase start` carries").
- Tests confirm it: after Z, the listing matched the baseline exactly, so nothing unlabelled was left.
- A resource someone else creates with a different name but these exact labels would be treated as this run's. Only a deliberate copy of this run's random ID could do that.

**The interruption window** (point 3). If the shell is killed after an item is created but before its identity line is written:
- the record holds only its `intent` line;
- the item is empty (data is written only afterwards);
- Z names it in a NOTE and leaves it, because it cannot prove it is this run's;
- G stops if it is one of the RAM folders, and the next C2 stops if it is in `~/notesnap-backup`.

If the kill comes before the item is created, the `intent` line points at nothing and Z ignores it.

**Not removed:** items outside the run's own folders that the CLI creates (section 12).

**Self-test cleanup** (on success, STOP, Ctrl-C or terminal close):
1. It removes the fake source by its labels.
2. It runs the verbatim block Z for the backup run.
3. It removes recorded outputs whose identity matches.
4. It removes its own folder, by identity.
5. It removes `~/notesnap-backup` only if it created it and the folder is empty.
6. It re-checks that every pre-existing container, volume and network ID is still present.

## 9. Why the data dump includes `auth` and `storage` (point 5)

Supabase's documentation says `db dump` excludes managed schemas. That is true for **schema** dumps. In the CLI 3.6.0 source (`apps/cli/src/command-internal/pg-dump.env.ts`):
- `buildSchemaDumpEnv` excludes `INTERNAL_SCHEMAS`, which includes `auth`, `storage`, `realtime`, `supabase_functions` and others.
- `buildDataDumpEnv` (used by `--data-only`) instead sets `INCLUDED_SCHEMAS="*"` and excludes `EXCLUDED_SCHEMAS`. That list contains:
  - `information_schema`, `pg_*`
  - `graphql`, `graphql_public`
  - `pgsodium`, `pgsodium_masks`, `pgtle`, `repack`
  - `tiger`, `tiger_data`, `timescaledb_*`, `_timescaledb_*`, `topology`
  - `vault`, `etl`, `extensions`, `pgbouncer`, `realtime`, `supabase_migrations`
  - `_analytics`, `_realtime`, `_supavisor`

  It does **not** contain `auth`, `storage` or `drizzle`.
- The data script also excludes three migration-history tables: `auth.schema_migrations`, `storage.migrations` and `supabase_functions.migrations`.

The experimental flag changes only **where** `pg_dump` runs. In `dump.handler.ts`, the mode script and environment are chosen without reference to the client ("The script + diagnostic verb are connection-independent").

Demonstrated: the counts in point 5, the non-zero-objects test, "auth/storage tables defined in schema.sql: 0", and the self-test's assertion that `vault`, `realtime`, `supabase_migrations` and the three migration tables are absent from `data.sql`. Revision 2 also showed that the Docker and native paths give identical dumps.

## 10. Disk search: exact coverage (points 2 and 4)

**What one search does:**
1. Lists every mount in the Codespace's mount namespace (`findmnt`).
2. Skips RAM and kernel pseudo-filesystems: `tmpfs`, `ramfs`, `devtmpfs`, `proc`, `sysfs`, `devpts`, `mqueue`, `cgroup`, `cgroup2`, `nsfs`, `securityfs`, `pstore`, `bpf`, `debugfs`, `tracefs`, `configfs`, `fusectl`, `hugetlbfs`, `autofs`, `binfmt_misc`, `efivarfs`, `selinuxfs`, `rpc_pipefs`. Their counts are printed.
3. Searches every other mount through its own mount point, without crossing into other mounts (`find -xdev`), as root via `sudo`. For overlays this is the merged view, which includes the writable layer.
4. Reads only regular files whose ctime is at or after the test's start, and searches them for the random canary.
5. Also searches files that are deleted but still held open by a process: links in `/proc/<pid>/fd` whose target ends in ` (deleted)`. Before anything else, step S0b checks that this finds a deleted canary file the test holds open, and finds nothing once it is closed; otherwise the self-test fails.
6. Prints each location and the number of files read.

**How failures are reported** (point 2):
- Every error line and exit status of `find` and `grep` is captured into a temporary folder in RAM.
- Paths that disappeared during the search are listed as "deleted while the search ran", under NOT covered.
- Kernel namespace handles (`nsfs` mount points such as `/run/docker/netns/*`) are excluded in advance, or listed if they appear during the search; they hold no file contents.
- Every other error is a PROBLEM. It is printed, the location is marked `NOT COMPLETE`, and the result line becomes `INCOMPLETE … this is NOT a clean result`. The self-test then fails.
- The self-test fails at once if the mount list can't be read, or if `/` is not in it.
- `docker logs` errors are PROBLEMs in the same way.

**In my clean environment** the list after Part C was:

```text
  searched: overlay at / (merged view, includes its writable layer) - 115 new or changed files
  searched: ext4 /dev/vda[/var/lib/docker/containers/<id>/hostname] at /etc/hostname - 1 new or changed files
  searched: ext4 /dev/vda[/var/lib/docker/containers/<id>/hosts] at /etc/hosts - 1 new or changed files
  searched: ext4 /dev/vda[/var/lib/docker/containers/<id>/resolv.conf] at /etc/resolv.conf - 1 new or changed files
  searched: ext4 /dev/vda[/var/lib/docker/volumes/cs-dind/_data] at /var/lib/docker - 180 new or changed files
  searched: overlay at /var/lib/docker/rootfs/overlayfs/<id> (merged view, includes its writable layer) - 5 to 20 new or changed files   [x 12, one per running container]
  searched: 0 deleted-but-still-open files of running processes
  not searched (RAM or kernel pseudo-filesystems, which never reach disk): 9 cgroup, 1 devpts, 1 mqueue, 12 nsfs, 1 proc, 1 sysfs, 4 tmpfs
disk search (after Part C): no fake data in the 389 new or changed files on 17 locations, nor in deleted-but-open files. NOT covered: 0 files deleted while the search ran (listed above if any), files written and deleted before it, and storage outside this environment
```

**What revision 3's silent errors had hidden.** In the first revision 4 run, before the namespace-handle and `/proc` fixes, each search reported 72–98 PROBLEMs and the run failed as INCOMPLETE:
- 12 namespace handles under `/run/docker/netns/` could not be read (`Invalid argument`);
- the deleted-file search had walked into `/proc/<pid>/net`.

Neither could hold data, but revision 3 had reported those searches as clean without saying so.

**In a GitHub Codespace** I expect the following, though I haven't verified it in a real Codespace; the self-test prints the real list:
- `/`, an overlay whose writable layer is on the host VM's disk; searched through its merged view.
- `/workspaces`, a bind mount of the host disk.
- `/var/lib/docker`, a separate disk volume when Docker runs inside the Codespace (Docker-in-Docker); the self-test says whether Docker's storage is visible.
- Small bind mounts such as `/etc/hosts`.
- `/tmp` and the home folder are part of `/`.

| Inspected | Not inspected |
|---|---|
| Every disk-backed mount listed above, its files written or changed during the test | **Files written and then deleted** before the search (a deleted file that is still open *is* checked) |
| The Codespace's `/` through its merged view, including its writable layer | **The host VM's own storage**: the host operating system, the host's Docker data for the Codespace container itself (including that container's own log), and the internals of the overlay's upper layer, such as deleted files |
| Docker's storage (`/var/lib/docker`: container logs, writable layers, volumes) when Docker runs inside the Codespace | **Docker storage outside the Codespace**, if Docker runs on the host instead; the self-test prints a NOTE in that case and checks container logs only via `docker logs` |
| Every running container's root filesystem (merged view) | **Files hidden under a mount point** (something mounted over a folder that contains files) |
| Deleted-but-open files of all processes | **Other mount namespaces** that aren't visible to `findmnt` here |
| Docker container logs (separately, via `docker logs`; an unreadable log makes the result INCOMPLETE) | **Azure storage below the VM** (disk snapshots, replicas, discarded blocks) and **the hypervisor** (VM memory paging or snapshots) |
| Every error during the search, printed (section above) | **Files deleted while the search runs** (listed by name) and kernel namespace handles (no contents) |
|  | RAM and pseudo filesystems (`/dev/shm`, `/proc`, …), by design |

**Evidence for the first gap (from my environment only; revision 3 blocks, which write the same files as revision 4 apart from the run record's `intent` lines).** I ran the complete self-test under `strace -f`, recording `open*`/`creat` with write flags, `rename*`, `link*`, `unlink*` and `mkdir*` for every process the self-test starts: the CLI, its built-in `pg_dump`, `psql`, `age`, `tar`, the Docker client and the shell. Every path written, created, renamed or deleted fell into one of these:
- `/dev/shm/notesnap-ram/…` and `/dev/shm/notesnap-restore-files/…` (RAM)
- `~/notesnap-backup/…`: the manifests, the encrypted archive and its `.partial`, `SHA256SUMS`, `restored-manifest.txt`, `f3-result.txt`
- `~/.notesnap-run/{run-id,owned}`
- the project folders' config files: `config.jsonc`, `README.md`, `.temp/cli-latest`, `.branches/_current_branch`, and the source stack's Edge Runtime `docker.env`
- the CLI's own state: `~/.supabase/cache/stack/slim-services/…` (the Postgres client download), `~/.supabase/locks/*.lock`, and `~/.supabase/telemetry.json` (no longer written now that telemetry is off; point 4)
- `/tmp/supabase-db-overlay-<random>`: an empty folder the CLI creates and removes during `supabase start`, before any data is loaded

Nothing else was written, and no temporary file holding dump data appeared and disappeared. This trace does **not** cover the Docker daemon and processes inside containers; those are covered by `docker logs`, the check that no container is created during the dumps, and the search of Docker's storage.

## 11. Tests run in the clean environment

**Environment:**
- fresh `ubuntu:24.04` (24.04.5 LTS), privileged, its own Docker 29.1.3 (Docker-in-Docker, storage on ext4)
- `/dev/shm` 64 MB (Docker's default)
- user `codespace` with passwordless sudo
- official Supabase CLI 3.6.0 (release checksum verified), psql 16.16, age 1.1.1
- `SUPABASE_TELEMETRY_DISABLED` **not** set in the environment, so only the blocks' own setting was in effect

**Pre-existing decoys**, present throughout:
- containers `decoy-ctr` and `supabase_kong_notesnap-selftest-src`
- volumes `supabase_db_other-project`, `my-notesnap-data`, `supabase_db_notesnap-restore-test`, `supabase_storage_notesnap-selftest-src`, and `pre-labelled-vol` (labelled `com.supabase.cli.project=notesnap-restore-test`)
- networks `decoy-net`, `supabase_network_notesnap-restore-test`, `notesnap-net-decoy` (loopback option, labelled `notesnap.selftest=0000…`) and `notesnap-net-11111111` (labelled `notesnap.run=1111…`)
- files `~/decoy.txt`, `~/projects/supabase/notes.txt`, `~/notesnap-restore-test/keep.txt` and `/dev/shm/other-user-file`

After every test, a full listing (container IDs, volumes, network IDs, SHA-256 of every file in the home folder and `/dev/shm`) was compared with the listing taken just before it.

**Revision 4.4 file** (`f19a3c163a2508c139bdb0075e174bbc8b3fcb952940186504cabb84ab0ffcec`). Only E4's loop that sets the database processes' crash-dump limit changed; every other block is byte-for-byte the same as revision 4.3.
- **The changed E4 lines alone**, against the same `supabase/postgres:17.12.0.006` container started three ways:
  1. Docker's default limit (soft 0, hard unlimited): passed, `dbn=9`, all 9 processes at `1 1` (root was refused in my sandbox, and the fallback as the process's own user worked);
  2. a container started with `--ulimit core=0:0` (hard limit 0), which recreates your failure: **STOP** `could not switch off crash dumps for database process 4035 (.postgres-wrapp, core limit soft/hard: 0 0); its hard limit is 0, and raising it to 1 needs the CAP_SYS_RESOURCE capability, which was refused here - as root: prlimit: failed to set the CORE resource limit: Operation not permitted; as its own user: prlimit: failed to set the CORE resource limit: Operation not permitted - do not continue, tell Claude`;
  3. `--ulimit core=0:4096`: passed, `dbn=9`, all 9 at `1 1`.
- **Complete self-test, normal Docker:** `SELF-TEST PASSED`, E4 printed `… CRASH DUMPS OFF FOR ITS 9 PROCESSES`, all searches clean, telemetry line accepted, listing **identical** to the baseline.
- **Complete self-test, Docker set to give every container a hard core limit of 0** (`dockerd --default-ulimit core=0:0`): S0, S0b, S1, the fake-data dump, encryption and `BACKUP ARCHIVE VERIFIED` passed, then E4 stopped with the message in case 2 (for process 25207). Cleanup then removed the run's resources (`pre-existing Docker resources untouched: 2 containers, 5 volumes, 7 networks`), the telemetry line was accepted, and the listing was **identical** to the baseline.
- **Not testable here:** root succeeding at raising the hard limit. My sandbox's root lacks `CAP_SYS_RESOURCE`, so the root attempt failed in every test above. In a Codespace, root normally has it; if it does not, E4 stops with the message above instead of continuing.

**Revision 4.3 file** (`6ac6bd204ffcc89851385cc038ab0a5fdc3af17dce94ef60b41519162544f3a9`). The test kernel (6.18) had a pipe crash handler set, like your apport setting, which logged the program behind every dump it received.
- **The RAM check alone, in 7 cases:**
  1. a handler that reads the dump: passed; the handler received exactly one dump, the `sleep` control (458,752 bytes);
  2. a handler that exits without reading: passed (one call, from the control);
  3. a plain file pattern (`core`): passed, with no test crash and no core file;
  4. C1b then E1b in the same shell: both passed (two control dumps);
  5. a simulated kernel that ignores the 1-byte limit: **STOP** `this system sends crash dumps to the crash handler even with a 1-byte limit (test crash gave: 11 1), so they cannot be prevented here`;
  6. a crash handler that cannot be started: **STOP** `could not confirm how this system handles crash dumps … (test crash with limit 0 gave: 11 0)`;
  7. a terminal whose hard core limit is already 0: **STOP** `could not run the test crash with a 1-byte limit`.
- The simulated kernel in case 5 was faked by running the limit-1 test crash at limit 0. It tests the stop path, not a real kernel.
- **Complete self-test**, with the pipe handler set and an old-format `telemetry.json`:
  - `SELF-TEST PASSED`, and the listing was **identical** to the baseline;
  - both RAM checks printed `crash dumps off: a test crash of 'sleep' reached the crash handler with limit 0 and was stopped by the kernel with limit 1`;
  - E4 printed `… CRASH DUMPS OFF FOR ITS 9 PROCESSES`, and a read-only probe found 9 of 9 database processes at `1 1` after E4 and again after `RESTORE COMPLETED`;
  - the handler received exactly 2 dumps during the whole run, both `program=sleep` (the two controls), and none from any process that held data;
  - all searches were clean, and the telemetry line was accepted.

**Revision 4.2 file** (`26e80813a0f8d4169f237fe4b123a5e07f77f4daa7e254c1fbb97246136e1477`). Tested with your Codespace's two conditions recreated: a pipe crash handler in `core_pattern` (like apport's), and an existing old-format `~/.supabase/telemetry.json` with `"consent": "granted"`:
- Complete run: `SELF-TEST PASSED`, and the listing was **identical** to the baseline.
  - Both RAM checks: `RAM SAFETY CHECKS PASSED: … crash dumps off (core size limit 1 byte …)`.
  - E4: `… PER-RUN PASSWORD SET, CRASH DUMPS OFF FOR ITS 9 PROCESSES`. A separate read-only probe found all 9 database processes at `1 1`, both right after E4 and after `RESTORE COMPLETED`.
  - The crash handler was called 0 times.
  - All disk and log searches were clean, with 0 problems. S0b passed, and all source-stack ports were on 127.0.0.1.
  - The telemetry file was rewritten by the CLI, from `{"consent":"granted",…}` to `{"enabled":true,…,"schema_version":1}`, with the same device ID. The test printed `Supabase CLI telemetry file: its setting and device ID are unchanged; … (telemetry was off)`.
- With the pipe handler set, the revision 4.1 RAM check reproduced your exact STOP. The new check passed.
- **Crash test on the Supabase Postgres image** (`supabase/postgres:17.12.0.006`), with the pipe handler set:
  - before the E4 lines, all 9 processes were at `0 unlimited`, and a backend killed with SIGSEGV sent **186,216,448 bytes** to the handler;
  - after the E4 lines (`dbn=9`), all 9 were at `1 1`;
  - a backend started afterwards was at `1 1`, and when killed with SIGSEGV the kernel logged `RLIMIT_CORE is set to 1, aborting core`; the handler received nothing, and the restarted processes were all `1 1`;
  - with `sudo` unavailable, and with `setpriv` missing, the E4 lines stopped with `setpriv or passwordless sudo is missing …`.
- My test container lacks the `CAP_SYS_RESOURCE` capability, so plain `sudo prlimit` on the database processes was refused there; the E4 lines stopped safely. The `setpriv` method needs no such capability, and that is the one in the blocks.
- Telemetry comparison: a format rewrite with the same setting and device ID is accepted. Each of the following makes the test fail: `granted` to `enabled:false`, a different device ID, an added `distinct_id`, or a newly created file.

**Revision 4.1 file** (`d1522e62214f7c846e6e5226c65c313e5580951c60399ece1a1f3a4e791770fa`; only the deleted-but-open search changed, see the end of section 0):
- S0b, the built-in check: `while open: searched 1 deleted-but-open files; the canary was found in 1 of them, including /proc/<pid>/fd/10`, then `after closing: no canary in the 0 deleted-but-open files searched, and no problems`.
- Complete run: `SELF-TEST PASSED`. All three disk searches completed with 0 problems and `searched: 0 deleted-but-still-open files of running processes`. The listing was **identical** to the baseline.
- A copy with the scan's pattern deliberately broken stopped at S0b: `SELF-TEST FAILED: the deleted-but-open search did NOT find the canary in a deleted file this test holds open (0 such files searched); its results cannot be trusted`. Its cleanup ran; identical.
- The scan alone, with: no deleted-but-open files on the system (0 scanned, 0 problems); the canary in a deleted file on disk (home) held open by the shell (detected); the same in `/dev/shm` (detected); a deleted-but-open file without the canary (scanned, no hit); the canary held open by another process, `sleep` (detected); everything closed again (0 scanned).

**Revision 4 file** (`a2a977335e54157b798ad778b7a2bee3173dfdb1ee8e156f1511b2ffe93ae7ce`):
1. Clean full run: `SELF-TEST PASSED`. All three disk searches and all log searches completed with 0 problems. The source stack's five published ports were all on `127.0.0.1`. After E4, the only running restore container was the database, listening on `127.0.0.1:54322` only. The telemetry file was unchanged. The listing was **identical** to the baseline.
2. Ctrl-C right after Block 3's `production-manifest-before.txt OK`: cleanup ran; identical.
3. Ctrl-C while the restore stack's `supabase start` was `Starting containers`: identical.
4. Ctrl-C right after `… LISTENING ON 127.0.0.1 ONLY, PER-RUN PASSWORD SET`: bash printed a parse error for its trap and ignored the Ctrl-C (section 12, item 10). The run continued, `SELF-TEST PASSED`; identical.
5. Ctrl-C right after `RESTORE COMPLETED`: identical.
6. A real STOP in Block 3 (`verify.sql` hidden in the test copy, then restored with its hash unchanged): `STOP: manifest (before) failed`, Z ran; identical.
7. E3's `waiting up to 70 seconds for port 54322 to be released` was seen in these runs, followed by a normal start.

**Preflight refusals** (final file). Each printed `SELF-TEST FAILED: …; nothing was changed`, and the listing was unchanged:

8. an existing `~/.notesnap-run`
9. a file in `~/notesnap-backup`
10. an existing `/dev/shm/notesnap-ram`
11. an existing `/dev/shm/notesnap-restore-files`
12. port 54322 in use by another container
13. port 54324 in use on `127.0.0.1`
14. `PGPASSWORD` set

**Previous build of the same file** (identical except the port-release wait added for item 7):

15. Full run: `SELF-TEST PASSED`, identical.
16. Full run with concurrent decoys created mid-run: `SELF-TEST PASSED`. All 10 decoys survived (a container, 2 networks, 3 volumes, 2 folders, 2 files), plus `~/notesnap-backup`, kept because it held one of them.

**Block-level battery** (final blocks, 39 cases). All behaved as expected, and the listing was identical to the baseline at the end. Revision 3 cases, all repeated:

17. C2 refuses: with an existing run record; with a non-empty `~/notesnap-backup` (no record made, the file kept); with a foreign `/dev/shm/notesnap-ram` (kept).
18. C2 then Z: the record and RAM folder are removed; the empty `~/notesnap-backup` is kept.
19. C8 refuses with a foreign `.partial` of today's name (Z keeps it), and with too little RAM.
20. C9-retry:
    - removes this run's `.partial` and `SHA256SUMS`, then `ready to retry`;
    - refuses on a foreign `.partial` and on a foreign `SHA256SUMS` (both kept);
    - refuses when an archive exists, when the RAM folder was replaced, and when it is gone.
21. Z with a recorded folder replaced by someone else's: `not created by this run; not removed`.
22. E1 refuses with no verified archive, and in a window with production variables. With an archive but no run record, it creates a new one.
23. Part E restart: E1 and E3 started a stack, Z removed it (network included), then E1 and E3 again with a new run ID, followed by Z and G: `CLEANUP COMPLETE`.
24. E3 refuses for each of these:
    - a foreign `~/notesnap-restore-<id>` (Z kept it);
    - an unlabelled volume with the database name (Z kept it);
    - a container labelled for this run's project (Z removed it);
    - a volume labelled with this run's ID (Z removed it);
    - port 54322 in use, after the 70-second wait (Z kept the other container).
25. E5 unmarked: stopped. E6 unmarked: stopped.
26. Z with Docker unreachable: removes nothing and says so. Z with a tampered record line: ignores it, and the targeted folder is kept. Z with no record: removes nothing.
27. G with the run record still present: stopped.

New in revision 4:

28. E4 against this run's stack started on the CLI's default network (`0.0.0.0:54322`): "is not this run's database on its loopback-only network".
29. E4 with an extra container of the project publishing `0.0.0.0:54399`: "publishes a port other than 127.0.0.1:54322"; Z removed that container.
30. E3 with an unlabelled network of this run's name: stopped; Z kept that network.
31. E6 after the database container was removed: stopped.
32. E4 with this run's stack on a disk volume (on the loopback network): "not this run's RAM volume". With that check fooled, it still stopped at "database files are not in RAM".
33. `newfile` killed (`kill -9`) between creating the file and recording it: a 0-byte file and an `intent` line; Z printed the NOTE and kept the file.
34. C2 and E1 with creation times reported as 0: STOP, nothing created.
35. A separate network probe after E3 and E4 (section 0, point 1): one running container, binding `127.0.0.1:54322` only; all 10 login roles refuse `postgres`; the per-run password works; all 7 non-loopback addresses and a container on the default bridge are refused. After E1 and E6 in a new window, a new password works and the old one doesn't.

**Disk-search failure tests** (section 0, point 2):

36. Positive control: the canary was found in 6 of 6 disk placements (home, `/tmp`, a file with a back-dated modification time, a Docker volume, a container's writable layer, a deleted-but-open file) and not in `/dev/shm`.
37. A root-only file searched without `sudo`: `INCOMPLETE … NOT a clean result`.
38. A container log that couldn't be read: `INCOMPLETE`.
39. `findmnt` failing, and `/` missing from the mount list: `SELF-TEST FAILED` before searching.

**Telemetry test** (section 0, point 4): with telemetry off, only `api.github.com` was contacted; by default, `eu.i.posthog.com` as well.

**Port-release cause** (section 0, item 6): reproduced with one closed client connection on local port 54324.

**Bugs found and fixed while testing revision 4:**
- The search errors hidden in revision 3 (section 0, point 2).
- The occasional start failure (section 0, item 6).
- My first full run failed its preflight because my own earlier experiment stack still held port 54322. The preflight was right; I removed the stack and took a new baseline.

**Earlier evidence still valid** (revision 3; the blocks concerned are unchanged):
- Full run under `strace` (section 10).
- RAM checks (the RAMCHECK block is unchanged since revision 2). Each one stopped:
    - `/dev/shm` remounted to 16 MB
    - `/dev/shm` with only 20 MB free
    - `/dev/shm` replaced by a disk folder
    - swap on (simulated with a bind-mounted `/proc/swaps`; the kernel refused real swap)
    - crash dumps piped to a handler (revision 4.2: now accepted, because the 1-byte limit stops the dump; tested)
    - crash dumps to an absolute folder (revision 4.2: likewise)
    - an older `supabase` first on PATH
    - `SUPABASE_WORKDIR` set
- The exact `init --workdir` demonstration, and the non-zero `storage.objects` export and restore.

**Other:** `bash -n` passes for every block, both as shown and flattened onto one line.

## 12. What remains unguaranteed or untested in a real GitHub Codespace

1. **Your actual Codespace.** I tested in a Codespace-*like* environment, not GitHub Codespaces itself:
   - host networking was used to reach my sandbox's HTTPS proxy;
   - that proxy re-signs certificates, so the CLI's first download source failed and it used its official fallback;
   - Supabase images were preloaded, not pulled;
   - swap was simulated;
   - the `@` crash-handler setting couldn't be set;
   - Docker was 29.1.3 (Docker-in-Docker).

   The self-test is meant to close this gap.
2. **Crash dumps in your Codespace (revisions 4.2 and 4.3).** Not yet run there:
   - the 1-byte limit with your apport handler. Revision 4.3's RAM check tests this in your Codespace and stops if it doesn't hold;
   - setting the database processes' limit in your Codespace (revision 4.4 tries root first; if it can't, E4 stops and names the reason);
   - whether the database container's processes are visible from the Codespace.

   E4 stops before any data is restored if any of these fails. The crash handler and its storage on the host VM are outside the Codespace; with these limits, nothing is sent to them.
3. **Codespaces port forwarding.** I couldn't test GitHub's forwarding. The editor may auto-forward port 54322 once it listens on `127.0.0.1`, because forwarding runs inside the Codespace. Such a port is Private unless you change it (GitHub's documented default; not tested by me). Even if it were public, the database accepts only the per-run password. While Part E runs, check the Ports panel and keep any forwarded port Private.
4. **The Codespace's Docker version and setup.** The loopback option was tested on Docker 29.1.3. E4 checks the actual binding and stops if it is wrong, so a Docker that ignored the option would stop safely rather than expose the database. Docker in a Codespace may run differently (for example, the daemon outside the container); E4's checks then apply to what is visible from inside.
5. **Creation times** are checked at run time (C2 and E1). If your Codespace doesn't report them, those blocks stop before creating anything; I would then need to change the identity method.
6. **The port-release wait** handles the cause I reproduced. A port held for longer, or by another program, makes E3 stop.
7. **The first production connection** (Session pooler, TLS) through the built-in client is untested; testing it would mean running the backup. A failure stops safely without writing data.
8. **Telemetry:** with it off, the CLI still contacts `api.github.com` to check for a newer version. This is a request for the latest release number, not telemetry.
9. **Disk-search limits** (section 10): files written and then deleted (covered only by my trace, not in your Codespace), the host VM's storage, Docker outside the Codespace, other mount namespaces, Azure storage and the hypervisor. A clean search is a cross-check, **not proof** that nothing reached disk.
10. **Self-test only:** bash 5.2 sometimes fails to run its Ctrl-C trap and ignores the Ctrl-C. In a loop test it happened in about 1 of 60 tries; in the self-test it happened every time the Ctrl-C landed right after `PER-RUN PASSWORD SET`. The test then simply continues, and its cleanup still runs at the end. Press Ctrl-C again if it doesn't stop. The production blocks have no trap.
11. **The interruption window:** after a kill inside it, Z leaves an empty file or folder that you must delete yourself (section 8).
12. **Other programs running as you** (for example VS Code extensions) could read the RAM files while they exist. They could also see the per-run password in the process list while `psql` runs in Part E.
13. **Settings changing mid-run** (swap enabled, crash-dump setting changed) after the checks have run.
14. **Kept on disk by design or not removed:**
    - the manifests: counts, md5 fingerprints, role names and migration hashes (no emails or password hashes);
    - `SHA256SUMS` and the encrypted archive;
    - `~/notesnap-backup` itself;
    - the run record until Z finishes (no data);
    - the CLI's cache and locks in `~/.supabase`, which may be shared with other projects;
    - the Docker images;
    - the schema text that Postgres logs during E3 setup, before logging is switched off (structure only, no rows).
15. **After a failure in Part E**, Z removes the restore resources but keeps Part C's outputs. Part E can be restarted, but `restored-manifest.txt` and `f3-result.txt` from the failed attempt must be moved aside first. Re-running Part C needs an empty `~/notesnap-backup`.
16. **The experimental flag** is labelled experimental by Supabase. Its output matched the standard path byte-for-byte in every comparison, and the Part C checks validate every file regardless.
