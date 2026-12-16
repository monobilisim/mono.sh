| Script | Description |
|--|--|
| [mysql-health.sh](https://github.com/monobilisim/mono.sh/blob/main/database/mysql-health.sh) | Checks the status of MySQL and MySQL cluster |
| [pgsql-health.sh](https://github.com/monobilisim/mono.sh/blob/main/database/pgsql-health.sh) | Checks the status of PostgreSQL and Patroni cluster |
| [dumpimport.sh](https://github.com/monobilisim/mono.sh/blob/main/scripts/monodb/dumpimport.sh) | MySQL/MariaDB --> MariaDB migration with mydumper/myloader, table by table (dump --> load --> row-count check --> delete dump), so only one table's dump is kept on disk; nothing on the target is dropped |

## dumpimport.sh

Migrates MySQL/MariaDB 5.5+ databases to MariaDB 11.8+ with mydumper/myloader.
Runs **on the target server**. Tables are processed one at a time
(dump --> TRUNCATE --> load --> row-count check --> delete dump), so the disk only
needs room for the largest single table's dump. Nothing on the target is dropped:
missing tables are created, existing ones keep their structure and are reloaded.

### 1. Source: migration user

Create a read-only user for the target server's IP (replace `TARGET_IP` and the password):

```sql
CREATE USER 'aktarim'@'TARGET_IP' IDENTIFIED BY 'STRONG_PASSWORD';
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, PROCESS, REPLICATION CLIENT, LOCK TABLES
    ON *.* TO 'aktarim'@'TARGET_IP';
```

- Do not grant `BACKUP_ADMIN`/`RELOAD`/`SUPER`: the script runs without locks
  (`NO_LOCKS_FLAG=1`, `SKIP_DDL_LOCKS=1`) and never blocks writes or DDL on the source.
- The source port (3306) must be reachable from the target.

### 2. Target: prerequisites

- MariaDB 11.8+ running locally, root password in `/root/.my.cnf`
  (`[client]` / `password = ...`). For a remote target, edit `DST_HOST`, `DST_USER`, `DST_PASS`.
- mydumper 0.14+ (0.16+ recommended; packages: https://github.com/mydumper/mydumper/releases),
  `mysql`/`mariadb` client, `zstd` (or set `DUMP_COMPRESS=""`), `numfmt`.
- `screen`/`tmux` for long runs.

```bash
apt install ./mydumper_*.deb zstd screen
mkdir -p /data/aktarim && cp dumpimport.sh /data/aktarim/ && chmod 700 /data/aktarim/dumpimport.sh
```

### 3. Configure

Edit the top of `dumpimport.sh`:

| Setting | Description |
|--|--|
| `SRC_HOST`, `SRC_USER`, `SRC_PASS` | Source connection (user from step 1) |
| `DB_LIST` | Databases to migrate, smallest first |
| `LOCAL_DIR` | Dump/state directory (default `/data/aktarim`) |
| `DATA_THREADS` | Parallel threads; <= min(source CPU, target CPU) |
| `DATA_EXCLUDE_REGEX`, `DATA_EXCLUDE_TABLES` | Tables whose data is skipped in phase 1 (e.g. large log tables); created empty, migrated later with `--excluded-only` |
| `MONOKIT_STREAM`, `MONOKIT_TOPIC` | Optional alarm on failure |

### 4. Run

```bash
cd /data/aktarim
./dumpimport.sh --dry-run          # connects, checks versions and per-table disk space; changes nothing
screen -S dumpimport ./dumpimport.sh
tail -f /var/log/dumpimport/dumpimport-*.log
```

- Stopped or failed? Fix the cause and run `./dumpimport.sh --resume`; it continues from
  the first table not marked done (`LOCAL_DIR/.state`). A run without `--resume` starts over.
- Single databases: `--only DB1,DB2`. Objects only (triggers/routines/events): `--only-objects`.
- Phase 2, after the cutover: `./dumpimport.sh --excluded-only` loads the excluded tables
  (TRUNCATE + reload; rows the application wrote to them on the target are removed).
- The run ends with a summary per database (`OK` / `WARNING` / `FAILED`) and
  `Migration complete: SUCCESS`.

### 5. Cleanup

- Source: `DROP USER 'aktarim'@'TARGET_IP';`
- Target: remove `SRC_PASS` from the script, delete `LOCAL_DIR` when no longer needed.
