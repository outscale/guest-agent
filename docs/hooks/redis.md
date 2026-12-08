# Redis and Valkey

A recipe of [Snapshot hooks](../hooks.md).

> [!IMPORTANT]
> This recipe is only an example, provided without warranty. Adapt it to your environment, test it, and
> check that you can restore your snapshots before you rely on them.

Redis needs no hook: enable `50-fsfreeze`, as in the
[quick start](../hooks.md#quick-start-crash-consistent-snapshots). After a restore, Redis reloads its data
from the files it wrote to disk:

- **RDB only**, the default of the packages: from time to time, Redis saves all its data to a temporary file,
  then renames it `dump.rdb`. So `dump.rdb` always holds a complete save, and the snapshot holds the last
  one. With the default `save` settings, it can be an hour old: for fresher data, add the
  [optional hook](#fresher-data-an-optional-hook).
- **AOF** (`appendonly yes`): Redis appends every write to its AOF. The snapshot holds the AOF as
  `50-fsfreeze` froze it, and Redis loads it as after a crash.

> [!WARNING]
> With AOF, Redis stops answering during the whole snapshot, which can last minutes, reads included: it
> writes to its AOF from the thread that serves clients, and that write waits for the thaw.

For Valkey, everything applies as is, with `valkey-cli` and Valkey's directory.

- [Fresher data: an optional hook](#fresher-data-an-optional-hook)
- [Connecting to Redis](#connecting-to-redis)
- [If something goes wrong](#if-something-goes-wrong)

---

## Fresher data: an optional hook

In begin, before `50-fsfreeze`, `45-redis-save` runs `BGSAVE` and waits for it to end. The snapshot then
holds Redis's data as it was at that time; later writes are still not in it. With AOF, the hook does nothing.

The save has a cost. It forks Redis, which copies the pages that change during the save, as with Redis's own
saves. It also takes part of the begin deadline: about as long as Redis's last save, `rdb_last_bgsave_time_sec`
in `redis-cli INFO persistence`.

`/etc/guest-agent/snapshot.d/45-redis-save`:

```bash
#!/usr/bin/env bash
# /etc/guest-agent/snapshot.d/45-redis-save
# Saves Redis's dataset to its RDB file before 50-fsfreeze freezes the volume.
set -euo pipefail
source /etc/guest-agent/lib.sh

DATA_DIR=/var/lib/redis      # Redis's directory: CONFIG GET dir
SAVE_WAIT=20                 # seconds the save may take
REDIS=(redis-cli)            # the client: see "Connecting to Redis"

on_this_volume() {
  grep -Fxq -- "$(findmnt -rn -o TARGET --target "$1")" <<<"$(mount_targets_for_device)"
}
redis() { "${REDIS[@]}" "$@" </dev/null | tr -d '\r'; }
info() { redis INFO persistence | sed -n "s/^$1://p"; }
fail() { log "Redis not saved: $*"; exit 1; }

on_this_volume "$DATA_DIR" || exit 0
if [[ $(info aof_enabled) == 1 ]]; then
  log "Redis uses AOF: nothing to save"
  exit 0
fi

# Redis refuses to start a save while another one, or an AOF rewrite, runs: retry.
while reply=$(redis BGSAVE); [[ $reply != "Background saving started" ]]; do
  [[ $reply == *"in progress"* || $reply == *"child process is active"* ]] || fail "${reply:-no reply}"
  (( SECONDS < SAVE_WAIT )) || fail "$reply"
  sleep 0.5
done
while [[ $(info rdb_bgsave_in_progress) == 1 ]]; do
  (( SECONDS < SAVE_WAIT )) || fail "still saving after $SAVE_WAIT seconds"
  sleep 0.2
done
[[ $(info rdb_last_bgsave_status) == ok ]] || fail "the save failed, see Redis's log"
log "Redis saved"
```

To install it:

1. Set `DATA_DIR` to Redis's directory (`/var/lib/valkey` for Valkey). The hook runs only when the snapshot
   covers its volume.
2. Set `REDIS` if needed: see [Connecting to Redis](#connecting-to-redis).
3. Make it executable: `sudo chmod 755 /etc/guest-agent/snapshot.d/45-redis-save`.
4. Run the [dry run](../hooks.md#dry-run). It prints `snapshot-hook[begin]: Redis saved`, and
   `date -d @"$(redis-cli LASTSAVE)"` then shows the time of the dry run.

If Redis is stopped, or if the save fails or takes more than `SAVE_WAIT` seconds, the hook fails (see
[Exit codes](../hooks.md#exit-codes)), and `dump.rdb` keeps the previous save. Keep `SAVE_WAIT` well under
the begin deadline, so that `50-fsfreeze` still has time to run.

---

## Connecting to Redis

Hooks run as root, in the agent's sandbox.

- **By default**, `redis-cli` connects to `127.0.0.1:6379` without a password, as the packages configure
  Redis. For Valkey, set `REDIS=(valkey-cli)`.
- **For a Unix socket**, set `REDIS=(redis-cli -s /run/redis/redis-server.sock)`. A socket under `/tmp`
  cannot be reached from the sandbox.
- **With a password**, give the hook its own user. It only needs `BGSAVE` and `INFO`. In Redis's ACL file, or
  in `redis.conf`:

  ```
  user guest_agent on >change-me +bgsave +info
  ```

  Write its password to `/etc/guest-agent/redis-password`, then make that file readable by root only
  (`sudo chmod 600 /etc/guest-agent/redis-password`). In the hook, set `REDIS=(redis-cli --user guest_agent)`
  and add this line after it:

  ```bash
  export REDISCLI_AUTH=$(</etc/guest-agent/redis-password)
  ```

  With `requirepass` only, keep `REDIS=(redis-cli)` and put that password in the file.

---

## If something goes wrong

The hook's journal line gives the error:

| Error | Cause |
|---|---|
| `Could not connect to Redis at 127.0.0.1:6379: Connection refused` | Redis is not running, or listens elsewhere: add `-h`, `-p` or `-s` to `REDIS`. |
| `Redis not saved: NOAUTH Authentication required.`, or `WRONGPASS` | The hook cannot log in: see [Connecting to Redis](#connecting-to-redis). |
| `Redis not saved: NOPERM …` | Allow `+bgsave` and `+info` to the hook's user. |
| `still saving after … seconds`, or `Background save already in progress` | The save, or the one Redis was running, took more than `SAVE_WAIT` seconds. Raise it if the begin deadline allows it. |
| `the save failed, see Redis's log` | Redis could not write `dump.rdb`, for example because the disk is full. |
| `redis-cli: command not found` | Set `REDIS=(valkey-cli)`. |
