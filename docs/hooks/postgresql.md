# PostgreSQL

A recipe of [Snapshot hooks](../hooks.md).

> [!IMPORTANT]
> This recipe is only an example, provided without warranty. Adapt it to your environment, test it, and
> check that you can restore your snapshots before you rely on them.

PostgreSQL needs no lock during a snapshot. Its documentation accepts the snapshot of a frozen volume as a
backup, provided that the volume holds all of PostgreSQL's files: see
[File System Level Backup](https://www.postgresql.org/docs/current/backup-file.html). A server started from
the restored copy replays its write-ahead log (WAL), as after a crash. `50-fsfreeze` freezes the volume, so
enable it.

This recipe adds one hook to keep that replay short. In begin, before `50-fsfreeze`,
`45-postgresql-checkpoint` runs a `CHECKPOINT`: PostgreSQL writes the pages it changed in memory to its data
files. The hook leaves nothing to undo, so the recipe has no completed hook.

- [The hook](#the-hook)
- [Connecting to PostgreSQL](#connecting-to-postgresql)
- [Testing](#testing)
- [If something goes wrong](#if-something-goes-wrong)
- [Limits](#limits)

---

## The hook

`/etc/guest-agent/snapshot.d/45-postgresql-checkpoint`:

```bash
#!/usr/bin/env bash
# /etc/guest-agent/snapshot.d/45-postgresql-checkpoint
# Runs a PostgreSQL checkpoint before 50-fsfreeze, to shorten the recovery after a restore.
set -euo pipefail
source /etc/guest-agent/lib.sh

DATA_DIR=/var/lib/postgresql          # PostgreSQL's data directory: SHOW data_directory;
CHECKPOINT_WAIT=10                    # seconds the checkpoint may take
PSQL=(runuser -u postgres -- psql)    # the client: see "Connecting to PostgreSQL"

on_this_volume() {
  grep -Fxq -- "$(findmnt -rn -o TARGET --target "$1")" <<<"$(mount_targets_for_device)"
}

on_this_volume "$DATA_DIR" || exit 0

# The snapshot does not need the checkpoint: if it fails, go on.
if timeout "$CHECKPOINT_WAIT" "${PSQL[@]}" -c CHECKPOINT; then
  log "PostgreSQL checkpoint done"
else
  log "PostgreSQL checkpoint failed"
fi
```

To install it:

1. Set `DATA_DIR` to PostgreSQL's data directory. The hook runs only when the snapshot covers its volume.
2. Set `PSQL` if needed: see [Connecting to PostgreSQL](#connecting-to-postgresql).
3. Make it executable:
   ```bash
   sudo chmod 755 /etc/guest-agent/snapshot.d/45-postgresql-checkpoint
   ```
4. Enable `50-fsfreeze`, as in the [quick start](../hooks.md#quick-start-crash-consistent-snapshots).

If the checkpoint fails, or takes more than `CHECKPOINT_WAIT` seconds, the hook logs
`PostgreSQL checkpoint failed` but still succeeds: the restore only has more WAL to replay. Keep
`CHECKPOINT_WAIT` well under the begin deadline, so that `50-fsfreeze` still has time to run.

---

## Connecting to PostgreSQL

Hooks run as root, in the agent's sandbox.

- **By default**, `runuser -u postgres` runs `psql` as the `postgres` system user. The linux packages 
  let that user connect through PostgreSQL's socket without a password (`peer` authentication).
- **Otherwise**, give the hook its own role. It only needs `pg_checkpoint`, which PostgreSQL 15 introduced
  (before 15, `CHECKPOINT` needs a superuser):

  ```sql
  CREATE ROLE guest_agent LOGIN PASSWORD 'change-me';
  GRANT pg_checkpoint TO guest_agent;
  ```

  Write its password to `/etc/guest-agent/pgpass`, then make that file readable by root only
  (`sudo chmod 600 /etc/guest-agent/pgpass`):

  ```
  localhost:5432:*:guest_agent:change-me
  ```

  Then set `PSQL=(env PGPASSFILE=/etc/guest-agent/pgpass psql -h localhost -U guest_agent -d postgres)`.

The [dry run](#testing) shows whether the hook can connect.

---

## Testing

Run the [dry run](../hooks.md#dry-run). It prints `CHECKPOINT`, then
`snapshot-hook[begin]: PostgreSQL checkpoint done`. PostgreSQL's latest checkpoint then has the time of the
dry run:

```bash
sudo -u postgres psql -c "SELECT checkpoint_time FROM pg_control_checkpoint()"
```

During a real snapshot, the journal shows:

```
hook stderr phase=begin script=/etc/guest-agent/snapshot.d/45-postgresql-checkpoint: snapshot-hook[begin]: PostgreSQL checkpoint done
```

---

## If something goes wrong

When the journal shows `PostgreSQL checkpoint failed`, the lines just before it give the error:

| Error | Cause |
|---|---|
| `runuser: user postgres does not exist` | PostgreSQL runs as another user: set it in `PSQL`. |
| `connection to server on socket "…/.s.PGSQL.5432" failed: No such file or directory` | PostgreSQL is not running, or its socket is in another directory: add `-h <directory>` to `PSQL`. A socket under `/tmp` cannot be reached from the sandbox. |
| `Peer authentication failed` or `password authentication failed` | The hook cannot log in: see [Connecting to PostgreSQL](#connecting-to-postgresql). |
| `permission denied to execute CHECKPOINT command` | Grant `pg_checkpoint` to the hook's role. |
| `Session terminated, killing shell...`, or no error | The checkpoint took more than `CHECKPOINT_WAIT` seconds. Raise it if the begin deadline allows it. |

---

## Limits

- **Writes wait for the whole snapshot,** which can last minutes, as with `50-fsfreeze` alone. So do commits,
  which write to the WAL.
- **PostgreSQL's files must be on one filesystem of one volume:** the data directory, `pg_wal` and every
  tablespace. Otherwise, they are not frozen at the same time, and PostgreSQL's documentation does not
  accept the snapshot as a backup.
- **The checkpoint writes at full speed.** Unlike PostgreSQL's own checkpoints, `CHECKPOINT` does not spread
  its writes over time. On a busy server, queries can slow down while it runs.
