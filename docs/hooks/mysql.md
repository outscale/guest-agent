# MySQL and MariaDB

A recipe of [Snapshot hooks](../hooks.md).

> [!IMPORTANT]
> This recipe is only an example, provided without warranty. Adapt it to your environment, test it, and
> check that you can restore your snapshots before you rely on them.

These two hooks make the snapshot of a MySQL or MariaDB server *application-consistent*:

- In begin, before `50-fsfreeze` freezes the volume, `45-mysql-lock` takes MySQL's global read lock
  (`FLUSH TABLES WITH READ LOCK`). MySQL waits for the writes in progress, closes its tables, and blocks
  every new write and commit. Reads keep working.
- In completed, after `50-fsfreeze` has thawed the volume, `55-mysql-unlock` releases the lock.

The snapshot then holds MySQL's files as they were while no statement was writing and no transaction was
committing. The lock does not stop InnoDB's background writes, though: `50-fsfreeze` does, so enable it too.
A server started from a restored copy still replays InnoDB's redo log, as after an unclean shutdown.

- [The hooks](#the-hooks)
- [Connecting to MySQL](#connecting-to-mysql)
- [Testing](#testing)
- [If something goes wrong](#if-something-goes-wrong)
- [Limits](#limits)

---

## The hooks

`/etc/guest-agent/snapshot.d/45-mysql-lock`:

```bash
#!/usr/bin/env bash
# /etc/guest-agent/snapshot.d/45-mysql-lock
# Takes MySQL's global read lock before 50-fsfreeze; 55-mysql-unlock releases it.
set -euo pipefail
source /etc/guest-agent/lib.sh

DATA_DIR=/var/lib/mysql          # MySQL's datadir: SELECT @@datadir;
LOCK_WAIT=10                     # seconds MySQL may wait for the lock
MYSQL=(mysql)                    # the client: see "Connecting to MySQL"
RUN=${STATE_DIRECTORY:-/var/lib/guest-agent}/mysql-lock

on_this_volume() {
  grep -Fxq -- "$(findmnt -rn -o TARGET --target "$1")" <<<"$(mount_targets_for_device)"
}

on_this_volume "$DATA_DIR" || exit 0

# The lock lasts as long as this session, which SLEEP keeps open until
# 55-mysql-unlock stops the client (24 hours at most).
"${MYSQL[@]}" --unbuffered --skip-column-names -e "
  SET SESSION lock_wait_timeout = $LOCK_WAIT;
  FLUSH TABLES WITH READ LOCK;
  SELECT 'locked';
  SELECT SLEEP(86400);" </dev/null >"$RUN.log" 2>&1 &
pid=$!
echo "$pid" >"$RUN.pid"

while (( SECONDS < LOCK_WAIT + 5 )); do
  if grep -qx locked "$RUN.log"; then
    log "MySQL locked"
    exit 0
  fi
  kill -0 "$pid" 2>/dev/null || break      # the client stopped: an error
  sleep 0.2
done
log "MySQL not locked: $(tr '\n' ' ' <"$RUN.log")"
exit 1                                     # 55-mysql-unlock stops the client
```

`/etc/guest-agent/snapshot-completed.d/55-mysql-unlock`:

```bash
#!/usr/bin/env bash
# /etc/guest-agent/snapshot-completed.d/55-mysql-unlock
# Releases the lock of 45-mysql-lock, after 50-fsfreeze has thawed the volume.
set -uo pipefail
source /etc/guest-agent/lib.sh

RUN=${STATE_DIRECTORY:-/var/lib/guest-agent}/mysql-lock

[[ -e $RUN.pid ]] || exit 0
# Stopping the client ends its session: MySQL releases the lock.
pkill -F "$RUN.pid" -x 'mysql|mariadb' && log "MySQL unlocked"
rm -f "$RUN.pid"
```

To install them:

1. Set `DATA_DIR` to MySQL's datadir. The hook takes the lock only when the snapshot covers its volume.
2. Set `MYSQL` if needed: see [Connecting to MySQL](#connecting-to-mysql).
3. Make both files executable:
   ```bash
   sudo chmod 755 /etc/guest-agent/snapshot.d/45-mysql-lock /etc/guest-agent/snapshot-completed.d/55-mysql-unlock
   ```
4. Enable `50-fsfreeze`, as in the [quick start](../hooks.md#quick-start-crash-consistent-snapshots).

How they work:

- **The lock outlives the hook.** MySQL keeps a lock only while the session that took it stays open, and
  each hook is a separate process. So `45-mysql-lock` leaves a `mysql` client running in the background,
  idle in `SELECT SLEEP(86400)`, and records its PID in `/var/lib/guest-agent/mysql-lock.pid`.
  `55-mysql-unlock` stops that client, and MySQL releases the lock within a few seconds. If the agent
  restarts, it stops the client too.
- **The lock waits at most `LOCK_WAIT` seconds.** `FLUSH TABLES WITH READ LOCK` waits for the statements in
  progress: writes, and with MySQL, long queries too. After `LOCK_WAIT` seconds, MySQL gives up and the hook
  fails. Keep `LOCK_WAIT` well under the begin deadline, so that `50-fsfreeze` still has time to run.

---

## Connecting to MySQL

Hooks run as root, in the agent's sandbox, which hides `/root/.my.cnf`.

- **If root connects without a password**, through MySQL's socket, keep `MYSQL=(mysql)`. This is the default
  of MariaDB 10.4 and later, and of MySQL on Ubuntu. With MariaDB, set `MYSQL=(mariadb)` if there is no
  `mysql` command.
- **Otherwise**, give the hook its own MySQL user. It only needs the `RELOAD` privilege:

  ```sql
  CREATE USER 'guest_agent'@'localhost' IDENTIFIED BY 'change-me';
  GRANT RELOAD ON *.* TO 'guest_agent'@'localhost';
  ```

  Write its credentials to `/etc/guest-agent/mysql.cnf`, then make that file readable by root only
  (`sudo chmod 600 /etc/guest-agent/mysql.cnf`):

  ```ini
  [client]
  user=guest_agent
  password=change-me
  ```

  Then set `MYSQL=(mysql --defaults-extra-file=/etc/guest-agent/mysql.cnf)` in `45-mysql-lock`.

The [dry run](#testing) shows whether the hook can connect.

---

## Testing

Run the [dry run](../hooks.md#dry-run). It prints `snapshot-hook[begin]: MySQL locked`, then pauses for
10 seconds. During the pause, check from another terminal:

```bash
sudo mysql -e "SHOW PROCESSLIST"
```

The hook's session runs `SELECT SLEEP(86400)`. Writes that MySQL received in the meantime wait, in state
`Waiting for global read lock` (MySQL) or `Waiting for backup lock` (MariaDB). When the dry run ends, they
go through.

During a real snapshot, the journal shows:

```
hook stderr phase=begin script=/etc/guest-agent/snapshot.d/45-mysql-lock: snapshot-hook[begin]: MySQL locked
…
hook stderr phase=completed script=/etc/guest-agent/snapshot-completed.d/55-mysql-unlock: snapshot-hook[completed]: MySQL unlocked
```

---

## If something goes wrong

**Writes hang after a snapshot.** If `SHOW PROCESSLIST` still shows the hook's `SELECT SLEEP(86400)`, the
lock was not released. Release it with one of these commands:

```bash
sudo pkill -F /var/lib/guest-agent/mysql-lock.pid -x 'mysql|mariadb'   # what 55-mysql-unlock does
sudo systemctl restart guest-agent     # stops what the hooks left running
sudo mysql -e "KILL 1234"              # 1234: the Id of the hook's session in SHOW PROCESSLIST
```

At worst, MySQL releases the lock after 24 hours, when the `SLEEP` ends. Also make sure that the volume is
not still frozen: see [Recovering from an interrupted snapshot](../hooks.md#recovering-from-an-interrupted-snapshot).

**The begin hook fails.** Its journal line `MySQL not locked: …` gives MySQL's error. The output of the last
attempt is also in `/var/lib/guest-agent/mysql-lock.log`.

| Error | Cause |
|---|---|
| `ERROR 1045 … Access denied for user` | The hook cannot log in: see [Connecting to MySQL](#connecting-to-mysql). |
| `ERROR 1227 … you need … the RELOAD … privilege` | Grant `RELOAD` to the hook's user. |
| `ERROR 2002 … Can't connect to local … server through socket` | MySQL is not running, or listens on another socket: add `socket=…` to the `[client]` section of `/etc/guest-agent/mysql.cnf`. |
| `ERROR 1205 … Lock wait timeout exceeded` | A statement ran for longer than `LOCK_WAIT` seconds. Raise `LOCK_WAIT` if the begin deadline allows it. |
| `mysql: command not found` | Set `MYSQL=(mariadb)`. |

---

## Limits

- **Writes wait for the whole snapshot,** which can last minutes, as with `50-fsfreeze` alone. Reads keep
  working.
- **Long statements delay the others.** While `FLUSH TABLES WITH READ LOCK` waits for a long statement,
  other statements can wait behind it, for up to `LOCK_WAIT` seconds.
- **MySQL's files must be on one volume.** The hook locks MySQL when the agent processes the volume of
  `DATA_DIR`. If MySQL also writes to another volume of the same snapshot (binary logs, InnoDB logs,
  `tmpdir`), the agent may freeze that volume first. MySQL's writes there then block, and the lock can time
  out.
- **A stopped MySQL makes the begin hook fail,** with `ERROR 2002`, although a stopped server needs no lock.
