# Snapshot hooks

When OUTSCALE snapshots a volume attached to a VM, the host asks the agent to run *hooks*: executables
that you place under `/etc/guest-agent/`. Hooks can pause writes, and your applications, so that the snapshot
captures a consistent volume.

The packages install every example hook disabled. Until you enable one, the agent changes nothing on your
volumes.

> [!IMPORTANT]
> The example hooks and the [recipes](#recipes) are only examples, provided without warranty. Adapt them to
> your environment, test them, and check that you can restore your snapshots before you rely on them.

- [Do I need hooks?](#do-i-need-hooks)
- [How a snapshot runs](#how-a-snapshot-runs)
- [Quick start: crash-consistent snapshots](#quick-start-crash-consistent-snapshots)
- [Recipes](#recipes)
- [Writing your own hook](#writing-your-own-hook)
- [Testing your hooks](#testing-your-hooks)
- [Reference](#reference)
- [Known limitations](#known-limitations)
- [Recovering from an interrupted snapshot](#recovering-from-an-interrupted-snapshot)

---

## Do I need hooks?

A snapshot only captures what is on the volume. At any time, an application or the filesystem can be
halfway through writing a change: part of it is on the volume, the rest is still in memory. A snapshot
taken then holds that half-written change.

You cannot pick a quiet time either: the host queues snapshot requests, so you don't know when a snapshot
starts or when it completes. And a snapshot is not taken in an instant: the host keeps reading the volume
until it completes, which can take minutes. If something writes to the volume during that time, the
snapshot can mix old and new data and be **inconsistent, not even crash-consistent**.

So the question is: does anything write to the volume while it is snapshotted?

| While the snapshot runs, the volume… | Enable | You get |
|---|---|---|
| receives no writes: it is unmounted, mounted read-only, or its application is stopped | nothing | a consistent snapshot |
| is written to by anything: a database, an application, **log files** | `50-fsfreeze`, see the [quick start](#quick-start-crash-consistent-snapshots) | a *crash-consistent* snapshot: the filesystem is consistent, but the applications' files are as after a power cut. Whether an application, a database included, recovers from them is not guaranteed. |
| holds data that an application must be able to use after a restore, such as a database | `50-fsfreeze` and the application's hook, see the [recipes](#recipes) | an *application-consistent* snapshot |

`50-fsfreeze` writes the filesystem's pending data to the volume, then freezes the filesystem until the
snapshot completes. Every process that writes to that filesystem waits until then, possibly for minutes;
reads keep working. Keep logs and other unrelated writers off the volumes that you snapshot this way.

> [!WARNING]
> Do not enable `50-fsfreeze` on a VM whose boot volume is snapshotted while it runs: see
> [Known limitations](#known-limitations).

---

## How a snapshot runs

The host calls the agent three times. At each call, the agent runs the hooks of one directory:

```
host calls:   begin ──────────────────── commit ──────────────────── completed
agent runs:   snapshot.d/*               snapshot-commit.d/*         snapshot-completed.d/*
              pause, then freeze                                     thaw, then resume
volume:                ├──────── no writes: this can last minutes ────────┤
```

| Phase | Directory | What hooks do there |
|---|---|---|
| begin | `snapshot.d` | Pause applications, then freeze the filesystem. The host sets a deadline. |
| commit | `snapshot-commit.d` | The snapshot has started. Writes must not resume yet. |
| completed | `snapshot-completed.d` | The snapshot is done. Thaw the filesystem, then resume applications. |

- The host always calls completed after begin, even when the snapshot or a hook failed. Completed hooks are
  where you undo what begin hooks did.
- A snapshot can cover several volumes. The agent then runs each hook once per volume, with that volume's
  [environment variables](#environment-variables).
- If a hook fails, the agent still runs the other hooks, for every volume, and reports the failure to the
  host. What then happens to the snapshot depends on the API call that requested it.

---

## Quick start: crash-consistent snapshots

Enable the freeze in begin and the thaw in completed:

```bash
sudo ln -s 50-fsfreeze.disable /etc/guest-agent/snapshot.d/50-fsfreeze
sudo ln -s 50-fsfreeze.disable /etc/guest-agent/snapshot-completed.d/50-fsfreeze
```

No restart is needed: the agent reads these directories at every snapshot. Enabling a hook through a
symbolic link keeps it up to date when you upgrade the package. Copy the file instead if you want to change
it.

At the next snapshot, `journalctl -u guest-agent` shows:

```
snapshot_begin volume_id=vol-12345678 snapshot_id=snap-12345678 deadline=… mount_point=/dev/xvdb request_id=…
running 1 hook(s) phase=begin dir=/etc/guest-agent/snapshot.d
hook start phase=begin script=/etc/guest-agent/snapshot.d/50-fsfreeze
hook stderr phase=begin script=/etc/guest-agent/snapshot.d/50-fsfreeze: snapshot-hook[begin]: fsfreeze --freeze /data
hook ok phase=begin script=/etc/guest-agent/snapshot.d/50-fsfreeze
snapshot_commit volume_id=vol-12345678 snapshot_id=snap-12345678 request_id=…
snapshot_completed volume_id=vol-12345678 snapshot_id=snap-12345678 success=true mode=… request_id=…
running 1 hook(s) phase=completed dir=/etc/guest-agent/snapshot-completed.d
…
```

To disable it, remove the two links. The `.disable` files stay in place.

---

## Recipes

On a VM, the recipes' hooks use the `log` and `mount_targets_for_device` [helpers](#helpers-in-libsh) from
`/etc/guest-agent/lib.sh`, which the packages install.

| Workload | Recipe |
|---|---|
| MySQL, MariaDB | [hooks/mysql.md](hooks/mysql.md) |
| PostgreSQL | [hooks/postgresql.md](hooks/postgresql.md) |
| Redis, Valkey | [hooks/redis.md](hooks/redis.md) |
| Pods on a Kubernetes node | [hooks/kubernetes.md](hooks/kubernetes.md) |
| Any other service | [Stop it during the snapshot](#any-service-stop-it-during-the-snapshot), below |

### Any service: stop it during the snapshot

Stopping a service leaves its files in the cleanest possible state, with nothing to recover after a restore.
The price: the service is down for the whole snapshot, which can last minutes.

`/etc/guest-agent/snapshot.d/45-stop-myapp`:

```bash
#!/usr/bin/env bash
# /etc/guest-agent/snapshot.d/45-stop-myapp
# Stops myapp for the whole snapshot; 55-start-myapp starts it again.
set -euo pipefail
source /etc/guest-agent/lib.sh

SERVICE=myapp.service
DATA_DIR=/srv/myapp
STOP_WAIT=20                     # seconds the stop may take
MARK=${STATE_DIRECTORY:-/var/lib/guest-agent}/stopped-$SERVICE

on_this_volume() {
  grep -Fxq -- "$(findmnt -rn -o TARGET --target "$1")" <<<"$(mount_targets_for_device)"
}

on_this_volume "$DATA_DIR" || exit 0
systemctl is-active --quiet "$SERVICE" || exit 0   # not running: leave it alone
touch "$MARK"
timeout "$STOP_WAIT" systemctl stop "$SERVICE"
log "$SERVICE stopped"
```

`/etc/guest-agent/snapshot-completed.d/55-start-myapp`:

```bash
#!/usr/bin/env bash
# /etc/guest-agent/snapshot-completed.d/55-start-myapp
# Starts myapp again if 45-stop-myapp stopped it.
set -euo pipefail
source /etc/guest-agent/lib.sh

SERVICE=myapp.service
MARK=${STATE_DIRECTORY:-/var/lib/guest-agent}/stopped-$SERVICE

[[ -e $MARK ]] || exit 0
rm -f "$MARK"
systemctl start --no-block "$SERVICE"   # if it fails, the hook fails: reported to the host
log "$SERVICE started"
```

Set `SERVICE` and `DATA_DIR`, make both files executable (`sudo chmod 755 …`) and enable
[`50-fsfreeze`](#quick-start-crash-consistent-snapshots), which stops the other writers. Keep `STOP_WAIT`
well under the begin deadline, so that `50-fsfreeze` still has time to run.

---

## Writing your own hook

A hook is any executable file. This one flushes an application before `50-fsfreeze` freezes its volume:

```bash
#!/usr/bin/env bash
# /etc/guest-agent/snapshot.d/45-myapp-flush
set -euo pipefail
source /etc/guest-agent/lib.sh          # log, mount_targets_for_device

DATA_DIR=/srv/myapp

# True when $1 is on a filesystem of the volume being snapshotted.
on_this_volume() {
  grep -Fxq -- "$(findmnt -rn -o TARGET --target "$1")" <<<"$(mount_targets_for_device)"
}

on_this_volume "$DATA_DIR" || exit 0    # another volume: nothing to do
timeout 10 myapp-ctl flush              # bounded: see the time limits
log "myapp flushed"                     # stderr: shows in the journal
```

The rules:

1. **Name.** Only letters, digits, `-` and `_`, such as `45-myapp-flush`. A file named `flush.sh` is
   ignored, silently. The file must be executable (`chmod 755`).
2. **Order.** Hooks run in the order of their names. In `snapshot.d`, pause the application before
   `50-fsfreeze` (`45-…`). In `snapshot-completed.d`, resume it after `50-fsfreeze` (`55-…`), so that it never
   resumes on a frozen filesystem.
3. **Volume.** The hook runs once per volume of the snapshot. Act only for the volume that holds your data
   (`on_this_volume` above), and make the hook harmless when it runs again for another volume.
4. **Time.** All begin hooks share one deadline. A hook still running at the deadline is killed, and so is
   every hook after it, `50-fsfreeze` included: the volume is then not frozen. Bound every wait well under
   the deadline. See [Time limits](#time-limits).
5. **Exit code.** 0 means success. Anything else is reported to the host as a failure; the other hooks
   still run, for every volume.
6. **Output.** Write messages to stderr: they appear in the journal. Standard output does not.
7. **Completed.** Undo what begin did, even if begin failed.
8. **Commit.** Never resume writes there.
9. **Background processes.** A hook can leave a process running, for example to hold a lock until
   completed. The agent does not stop it at the deadline, but stops it if the agent restarts. Start it with
   its input and output redirected (`</dev/null >/dev/null 2>&1`).
10. **Environment.** Hooks run as root, in the agent's sandbox: for example, they cannot read `/root` or the
    system's `/tmp`. See [Runtime environment](#runtime-environment).

---

## Testing your hooks

### Dry run

This command runs every enabled hook, phase by phase, for one volume, in the same sandbox as the agent.
Replace `/dev/xvdb` with the volume's disk, as `lsblk` lists it and as the agent's journal shows it
(`mount_point=`). It really freezes the volume and pauses your applications, for 10 seconds:

```bash
sudo systemd-run --pipe --wait --collect --expand-environment=no \
  -p ProtectSystem=strict -p ProtectHome=true -p PrivateTmp=true \
  -p NoNewPrivileges=true -p MemoryDenyWriteExecute=true -p StateDirectory=guest-agent \
  -E VOLUME_ID=vol-test -E SNAPSHOT_ID=snap-test -E MOUNT_POINT=/dev/xvdb \
  bash -c '
    export LC_ALL=C
    for phase in begin:snapshot.d commit:snapshot-commit.d completed:snapshot-completed.d; do
      export PHASE=${phase%%:*}
      for hook in /etc/guest-agent/"${phase#*:}"/*; do
        [[ -f $hook && -x $hook && ${hook##*/} =~ ^[A-Za-z0-9_-]+$ ]] || continue
        echo "== $PHASE ${hook##*/}"
        "$hook" || echo "!! $PHASE ${hook##*/} exited with $?"
      done
      if [[ $PHASE == begin ]]; then sleep 10; fi   # the snapshot window
    done'
```

During the pause, check from another terminal that writes to the volume wait. Unlike the agent, this
command also prints the hooks' standard output.

### During a real snapshot

Follow the journal with `sudo journalctl -u guest-agent -f`, then snapshot the volume:

| Journal line | Meaning |
|---|---|
| `snapshot_begin … deadline=… mount_point=/dev/xvdb` | A snapshot of this volume starts. The deadline applies to all begin hooks. |
| `running 2 hook(s) phase=begin dir=…` | The enabled hooks found. Without this line, no hook is enabled in that directory. |
| `hook start …` / `hook ok …` | A hook started / succeeded. |
| `hook stderr phase=… script=…: <line>` | A line that the hook wrote to stderr. |
| `snapshot_begin hooks failed: hook failed exit_code=1 phase=begin script=…` | A hook failed. The agent reports it to the host; what happens to the snapshot depends on the API call. |
| `hook timeout, killing …` | A hook reached the time limit and was killed. |
| `snapshot_completed … success=true mode=…` | The snapshot is done; the completed hooks follow. |

---

## Reference

### Where hooks live

With the packaged service, hooks live in `/etc/guest-agent/`, where the packages install:

```
/etc/guest-agent/
├── lib.sh                    helpers that the hooks source (not a hook)
├── snapshot.d/               begin hooks
│   ├── 40-pod-exec.disable
│   └── 50-fsfreeze.disable
├── snapshot-commit.d/        commit hooks
│   └── 90-pod-exec.disable
└── snapshot-completed.d/     completed hooks
    ├── 50-fsfreeze.disable
    └── 90-pod-exec.disable
```

The `.disable` files are the [example hooks](#example-hooks), installed disabled. `lib.sh` holds the
[helpers](#helpers-in-libsh) that they source; your hooks can source it too. In this repository, these files
are in [`contrib/snapshot-hooks/`](../contrib/snapshot-hooks/).

In detail, the agent looks for each phase's directory in these roots, in order, and uses the first root
that has it, ignoring the others for that phase: each entry of `CONFIGURATION_DIRECTORY` (colon-separated,
set by systemd's `ConfigurationDirectory=`), then `$XDG_CONFIG_HOME/guest-agent`. Only when neither variable
is set: `$HOME/.config/guest-agent`, then `/etc/guest-agent`.

In that directory, the agent runs each file whose name only has letters, digits, `-` and `_`, that is a
regular file (or a link to one) and that is executable. It runs them one at a time, in the byte order of
their names.

### Environment variables

| Variable | Value |
|---|---|
| `PHASE` | `begin`, `commit` or `completed` |
| `VOLUME_ID` | The volume's ID, such as `vol-12345678` |
| `SNAPSHOT_ID` | The snapshot's ID, such as `snap-12345678` |
| `MOUNT_POINT` | Despite its name, the volume's **block device** in the VM, such as `/dev/xvdb`. Its mount points: `mount_targets_for_device` (below) or `findmnt -S`. |

Hooks also get the agent's environment, such as `STATE_DIRECTORY=/var/lib/guest-agent`.

### Runtime environment

With the packaged systemd unit, hooks run inside the agent's sandbox:

| | |
|---|---|
| User | root |
| Working directory | `/` |
| Standard input | `/dev/null` |
| Writable | `/tmp` and `/var/tmp`, private to the agent: shared by all hooks, emptied when the agent restarts. `/var/lib/guest-agent` (`$STATE_DIRECTORY`). Everything else is read-only (`ProtectSystem=strict`). |
| Hidden | `/home`, `/root` and `/run/user` (`ProtectHome=true`): `/root/.my.cnf`, for example, cannot be read. The system's `/tmp` (`PrivateTmp=true`): a socket under `/tmp` cannot be reached. |
| Allowed | Connecting to sockets elsewhere, such as under `/run`: databases, `systemctl`, the container runtime. |
| Not allowed | Programs that generate code at run time, such as Node.js or Java (`MemoryDenyWriteExecute=true`). Gaining privileges through setuid programs (`NoNewPrivileges=true`). |

### Time limits

- **begin:** all hooks, for all volumes of the snapshot, share the deadline sent by the host (`deadline=` in
  the journal). If the agent cannot parse it, each volume gets 30 seconds.
- **commit and completed:** 30 seconds per volume and per phase.

At the limit, the running hook is killed with SIGKILL. Only the hook is killed, not the processes it
started. The hooks after it in that phase are killed as soon as they start, so they do not run: keep the
hooks that must always run, such as the thaw, first in their phase.

### Exit codes

0 means success. A non-zero exit code, a kill at the time limit or a hook that cannot start is logged and
reported to the host as a failure of the phase. What then happens to the snapshot depends on the API call
that requested it. The other hooks of the phase still run, for every volume, unless the time limit is
reached.

### Logging

Each line that a hook writes to stderr is logged as a warning: `hook stderr phase=… script=…: <line>`.
Standard output is logged at debug level, which the packaged service does not record. Neither does it record
which files were skipped because of their name or permissions.

### Helpers in `lib.sh`

The packages install `/etc/guest-agent/lib.sh`, which the example hooks use. Your hooks can source it too;
it requires `MOUNT_POINT`.

| Function | What it does |
|---|---|
| `log MESSAGE…` | Writes `snapshot-hook[PHASE]: MESSAGE` to stderr. |
| `mount_targets_for_device` | Prints the mount points of the volume's filesystems, including those on its partitions or LVM volumes. |
| `resolve_mount_and_pod` | Sets `FREEZE_TARGET`, the mount point that `50-fsfreeze` uses, and `POD_UID` on Kubernetes nodes. |

### Example hooks

The packages install these examples as `<name>.disable`, which the agent ignores. To enable one, link it
(or copy it) to `<name>`, as in the [quick start](#quick-start-crash-consistent-snapshots). They source
`/etc/guest-agent/lib.sh`, which must stay in place.

| Directory | Hooks, in run order |
|---|---|
| `snapshot.d` | `40-pod-exec`: runs the pod's begin command ([Kubernetes](hooks/kubernetes.md)). `50-fsfreeze`: freezes the filesystem. |
| `snapshot-commit.d` | `90-pod-exec`: runs the pod's commit command. |
| `snapshot-completed.d` | `50-fsfreeze`: thaws the filesystem. `90-pod-exec`: runs the pod's completed command. |

---

## Known limitations

- **A time limit stops the hooks after it.** A failed hook does not stop the others: every hook runs, for
  every volume. A [time limit](#time-limits) does: once it is reached, every later hook of the phase is
  killed as soon as it starts. In begin, whose deadline all volumes share, the next volumes are then not
  frozen. In completed, the limit is per volume, but a hook that times out before `50-fsfreeze` leaves
  that volume **frozen** until you [thaw it](#recovering-from-an-interrupted-snapshot). Keep the thaw
  first in completed.
- **The boot volume.** `50-fsfreeze` freezes whatever filesystem is mounted from the volume, `/` included.
  While `/` is frozen, the journal, most services and the agent itself can block on their next write, and
  the completed phase that would thaw it might never run. To snapshot a boot volume consistently, stop the
  VM.
- **What hooks don't know.** Hooks don't receive the begin deadline, and completed hooks don't know whether
  the snapshot succeeded. Both are in the journal.

---

## Recovering from an interrupted snapshot

If a snapshot was interrupted, for example by an agent restart between begin and completed, a filesystem
can stay frozen and an application paused. To recover:

```bash
lsblk -o NAME,MOUNTPOINT /dev/xvdb      # the volume's mount points
sudo fsfreeze --unfreeze /data          # for each of them; harmless if not frozen
sudo systemctl restart guest-agent      # also stops what hooks left running, such as a lock holder
```

The recipes describe how to check their application, such as a [MySQL lock](hooks/mysql.md#if-something-goes-wrong).
