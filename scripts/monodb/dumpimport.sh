#!/usr/bin/env bash
#
# dumpimport.sh — MySQL/MariaDB to MariaDB migration tool
#
# Supported versions:
#   Source DB:  MySQL/MariaDB 5.5 and later
#   Target DB:  MariaDB 11.8 and later
#   mydumper:   0.14.0 and later (recommended: 0.16.0+)
#
# Why mydumper >= 0.14.0:
#   - 0.12.x introduced a backwards-incompatible dump file format change vs 0.11.x;
#     dumps from one major version cannot be loaded with the other.
#   - 0.14.0 stabilized config file support, session variables, and the modern
#     lock-mode options (--sync-thread-lock-mode) used by this script.
#   - 0.14.0+ also brings reliable MariaDB compatibility for CHARSET handling.
#   - Older versions (<= 0.11.x) are missing several CLI flags this script relies on.
#   - 0.16.0+ is recommended for additional MariaDB fixes and performance work.
#
# Strategy:
#   - Nothing on the target is dropped. Tables that exist only on the target are
#     never touched; tables that come from the source are emptied (TRUNCATE) and
#     reloaded, and created from the source DDL only when missing on the target.
#     An existing target table keeps its own structure: it must contain every
#     source column (dumps use complete INSERTs), otherwise that table fails.
#   - Schema phase: mydumper for dump, mysql client for import using SOURCE charset.
#     This keeps DDL string literals (COMMENTs, defaults) parseable, which would
#     otherwise fail with "ERROR 1300: Invalid utf8mb3 character string" on MariaDB
#     11.x when COMMENTs contain non-UTF-8 bytes (e.g. latin5 in a MySQL 5.5 source).
#     Only missing tables are created; source views are (re)created.
#   - Data phase: mydumper/myloader with --set-names=binary for byte-perfect transfer.
#     Verified by row-level MD5 comparison: every byte of every row is preserved.
#     Tables are processed one at a time — dump -> TRUNCATE target -> load ->
#     exact row-count check (target vs rows recorded in mydumper metadata)
#     -> delete that table's dump. Peak disk usage is one table's dump, not the
#     whole database. A failed or unverified table keeps its dump and stops the DB;
#     --resume continues from the first table that is not marked done.
#     The target table's triggers are dropped during the load (they would fire for
#     migrated rows) and restored afterwards. Its AUTO_INCREMENT is kept at
#     max(target, source) across the TRUNCATE, so rows the application inserts
#     meanwhile never reuse ids of migrated rows.
#   - Objects phase: mydumper for triggers/routines/events. Objects present on the
#     source are replaced with the source version; target-only objects are kept.
#     We use mydumper here (not mysqldump) because the system-installed mysqldump
#     is mariadb-dump 11.x, which queries information_schema columns
#     (e.g. generation_expression) that don't exist on MySQL 5.5 sources, causing
#     silent empty dumps. mydumper is 5.5-compatible and shares the rest of the
#     pipeline's tooling.
#   - Pre-flight discovery: source/target version + flavor + charset detection.
#   - Phase 2 (--excluded-only): same per-table load for the tables excluded in
#     phase 1 (DATA_EXCLUDE_REGEX / DATA_EXCLUDE_TABLES) only, meant to run after
#     the cutover while the application already writes to the target: rows the
#     application wrote to those tables before the run are removed by the TRUNCATE.
#
# Usage:
#   ./dumpimport.sh                       # all databases
#   ./dumpimport.sh --only DB1            # single database
#   ./dumpimport.sh --only DB1,DB2        # multiple databases
#   ./dumpimport.sh --resume              # skip databases marked complete
#   ./dumpimport.sh --dry-run             # log commands without executing
#   ./dumpimport.sh --skip-version-check  # bypass minimum version checks (risky)
#   ./dumpimport.sh --only-objects        # skip schema and data phases; run objects only
#   ./dumpimport.sh --excluded-only       # phase 2: data of the excluded tables only
#   ./dumpimport.sh --help

set -o errexit
set -o nounset
set -o pipefail
shopt -s inherit_errexit 2>/dev/null || true

### ===========================================================================
### --- TUNING & CONFIGURATION (edit these at the top) ----------------------
### ===========================================================================

# --- Connection settings ----------------------------------------------------
# The script runs ON the target server. On the source, create the migration user
# for the target's IP (SELECT, SHOW VIEW, TRIGGER, EVENT, PROCESS,
# REPLICATION CLIENT, LOCK TABLES on *.*) and put its credentials below.
readonly SRC_HOST="src.x.x.x"
readonly SRC_USER="src_username"
readonly SRC_PASS="__DOLDUR__"
# Target: local MariaDB, root over the unix socket; password read from /root/.my.cnf.
# For a remote target set DST_HOST/DST_USER and replace DST_PASS with a literal.
readonly DST_HOST="localhost"
readonly DST_USER="root"
DST_PASS="$(awk '/^[[:space:]]*password[[:space:]]*=/ { sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); gsub(/^["\047]|["\047]$/, ""); print; exit }' /root/.my.cnf 2>/dev/null || true)"
readonly DST_PASS

# --- Paths ------------------------------------------------------------------
readonly LOCAL_DIR="/data/aktarim"
readonly STATE_DIR="${LOCAL_DIR}/.state"
readonly LOG_DIR="/var/log/dumpimport"
# mydumper reads /etc/mydumper.cnf by default. The packaged file has per-flavor
# sections ([mydumper_mariadb_11], [mydumper_mysql_8], ...) with
# set-names=utf8mb4,utf8mb4, which overrides --set-names=binary: data files get
# "SET NAMES utf8mb4" while their bytes are raw source charset (e.g. latin5), and
# myloader turns every non-ASCII character into '?'. Use an empty defaults file.
readonly MYDUMPER_DEFAULTS_FILE="${LOCAL_DIR}/.mydumper-empty.cnf"

# --- Database list ----------------------------------------------------------
# Smaller DB first.
readonly DB_LIST=(
    "db1"
    "db2"
    "db3"
)

# --- Performance tuning (mydumper / myloader) -------------------------------
# Schema dump threads (small, CPU-bound parsing work). Note: schema IMPORT
# is sequential via mysql client (charset-aware), not parallel via myloader.
readonly SCHEMA_THREADS=4

# Data dump/import threads (parallel I/O — main throughput knob)
# Rule of thumb: equal to or slightly less than the smaller of (source CPU, target CPU)
readonly DATA_THREADS=4

# Rows per dump file chunk. Larger = fewer files but bigger files; smaller =
# more parallelism but more overhead. 100k is a balanced default.
readonly DUMP_ROWS=100000

# myloader queue size (-q): batches of rows per single INSERT statement on import.
# Increasing helps throughput, but raises memory pressure and can hit max_allowed_packet.
readonly LOADER_QUEUE=1000

# Compress per-table data dumps: "" (off), "zstd" or "gzip". myloader decompresses
# with the same tool, which must be installed. Measured on ISLEM_LOG (zstd): dump
# ~1.2x data_length uncompressed, ~0.5x compressed.
readonly DUMP_COMPRESS="zstd"

# Lock mode used by mydumper for thread synchronization.
# Valid values: AUTO, SAFE_NO_LOCK, FTWRL, LOCK_ALL, GTID, NO_LOCK
#   AUTO         = mydumper picks based on server flavor (default)
#   FTWRL        = FLUSH TABLES WITH READ LOCK (fastest sync but blocks writes briefly)
#   LOCK_ALL     = LOCK TABLES on every table (use when FTWRL is denied, e.g. RDS)
#   SAFE_NO_LOCK = Percona/MariaDB GTID-based sync without FTWRL (best for HA setups)
#   GTID         = Strict GTID-based sync (requires GTID)
#   NO_LOCK      = no locking at all (use only when source has no concurrent writes)
readonly DUMP_LOCK_MODE="AUTO"

# If 1, forces --sync-thread-lock-mode=NO_LOCK (overriding DUMP_LOCK_MODE above).
# Use when source is read-only during migration OR you don't care about strict
# cross-thread consistency.
# WARNING: With concurrent writes this WILL produce an inconsistent backup.
readonly NO_LOCKS_FLAG=1

# DDL locks are separate from the thread-sync lock above: even with NO_LOCK,
# mydumper sends LOCK INSTANCE FOR BACKUP (MySQL 8) / BACKUP STAGE START (MariaDB)
# when the user has BACKUP_ADMIN. That blocks DDL, TRUNCATE, OPTIMIZE, REPAIR and
# account management on the SOURCE for the duration of each dump.
# 1 = pass --skip-ddl-locks (no locks on source at all). Trade-off: DDL on a table
# while it is being dumped can make that table's dump fail (per-table mode stops
# and keeps state; re-run with --resume).
readonly SKIP_DDL_LOCKS=1

# Long query guard (seconds): mydumper aborts if any query in PROCESSLIST has been
# running longer than this. Default mydumper value is 60s, too aggressive for
# production sources with reporting queries. With NO_LOCK we don't actually need
# this safeguard — set high (86400s = 1 day = effectively disabled).
readonly LONG_QUERY_GUARD=86400

# If 1, mydumper will KILL long-running queries on the source. Invasive — leave 0.
readonly KILL_LONG_QUERIES=0

# Verbosity for mydumper/myloader (-v): 0=silent, 1=err, 2=warn, 3=info, 4=debug
readonly MYDUMPER_VERBOSITY=3

# --- Schema import charset --------------------------------------------------
# When importing CREATE TABLE statements, MariaDB 11.x parses string literals in
# COMMENT clauses against the session character set (defaults to utf8mb3). If the
# source DB stored COMMENTs in a non-UTF-8 charset (e.g. latin5 in MySQL 5.5),
# importing with utf8mb3 fails: "ERROR 1300: Invalid utf8mb3 character string".
#
# This setting controls the --default-character-set passed to the mysql client
# during schema import. The schema's per-column CHARSET= clauses are independent
# of session charset, so each column still gets the charset declared in the DDL.
#
# Special value "auto" uses the source server's @@character_set_server detected
# during version discovery. Override with a literal value (e.g. "latin5", "utf8mb4")
# if discovery returns the wrong charset for your data.
readonly SCHEMA_IMPORT_CHARSET="auto"

# --- Per-table load ---------------------------------------------------------
# Delete a table's dump right after its rows are loaded and verified.
readonly DELETE_DUMP_AFTER_LOAD=1
# If mydumper metadata has no row count for a table, the load cannot be verified.
# 0 = keep the dump and stop the DB (safe default); 1 = delete it anyway.
readonly DELETE_UNVERIFIED_DUMPS=0
# Attempts per table when myloader dies from a signal (e.g. segfault). Each
# attempt TRUNCATEs the target table first. 1 = no retry.
readonly MYLOADER_CRASH_RETRIES=3
# Free space required before dumping a table: data_length * factor
# (indexes are not dumped; text encoding can exceed data_length).
readonly TABLE_DISK_SAFETY_FACTOR="1.5"
# Same, when DUMP_COMPRESS is set.
readonly TABLE_DISK_SAFETY_FACTOR_COMPRESSED="0.75"
# Free space required in the target datadir before loading a table:
# (data_length + index_length) * factor. Checked only when the target runs on
# this host (DST_HOST localhost/127.0.0.1); dump dir and datadir on one
# filesystem must fit both.
readonly DATADIR_SAFETY_FACTOR="1.2"

# --- Data exclusion ---------------------------------------------------------
# Tables whose DATA is not migrated in phase 1: missing ones are created empty,
# existing ones keep their target rows; triggers and FKs are migrated as usual.
# Their data is migrated later with --excluded-only (phase 2).
# Regex is matched against the UPPERCASED table name; empty string disables it.
# Example for log tables (ISLEM_LOG, RUCU_REQUEST_LOG, LOGIN_LOGS_USER, DI_LOGLAR, ...)
# without catching KATALOG*, LOGIN_*, *_LOGLA, LOGOSUZ_* etc.:
#   readonly DATA_EXCLUDE_REGEX='(^|_)LOG(S|LAR)?(_|[0-9]|$)'
readonly DATA_EXCLUDE_REGEX=''
# Extra tables to exclude, as "db.table".
readonly DATA_EXCLUDE_TABLES=(
    # "db1.big_track_table"
)

# --- Alarm integration ------------------------------------------------------
readonly MONOKIT_BIN="/usr/local/bin/monokit"
# Empty topic disables alarms. Fill both to enable.
readonly MONOKIT_STREAM=""
readonly MONOKIT_TOPIC=""

# --- Version requirements ---------------------------------------------------
# DB versions: encoded as major*100 + minor (5.5 -> 505, 11.8 -> 1108)
readonly MIN_SRC_VERSION_INT=505     # MySQL/MariaDB 5.5
readonly MIN_DST_VERSION_INT=1108    # MariaDB 11.8

# mydumper version: encoded as major*10000 + minor*100 + patch (0.14.0 -> 1400)
readonly MIN_MYDUMPER_VERSION_INT=1400   # 0.14.0 minimum
readonly REC_MYDUMPER_VERSION_INT=1600   # 0.16.0 recommended

### ===========================================================================
### --- INTERNALS (you should not need to edit below this line) -------------
### ===========================================================================

declare -A DURATION_SCHEMA DURATION_DATA DURATION_OBJECTS DURATION_TOTAL
declare -A DB_STATUS DB_FAIL_REASON
declare -a SELECTED_DBS

SRC_VERSION_RAW=""; SRC_FLAVOR=""; SRC_VERSION_INT=0
SRC_CHARSET=""; SRC_COLLATION=""; SRC_CLIENT_SSL_FLAG=""

DST_VERSION_RAW=""; DST_FLAVOR=""; DST_VERSION_INT=0
DST_CHARSET=""; DST_COLLATION=""; DST_CLIENT_SSL_FLAG=""

MYDUMPER_VERSION_RAW=""
MYDUMPER_VERSION_INT=0

DRY_RUN=0
RESUME=0
SKIP_VERSION_CHECK=0
ONLY_OBJECTS=0
EXCLUDED_ONLY=0
# Phase 2 keeps its own progress next to phase 1's: <db>.excluded/, <db>.excluded.done
STATE_SUFFIX=""
# Target datadir when the target runs on this host; empty disables its space check.
DST_DATADIR=""
SCRIPT_NAME="$(basename "$0")"
LOG_FILE=""
TEE_PID=""

### --- Helpers --------------------------------------------------------------

# Signal handling: Ctrl+C, SIGTERM cleanly abort.
# Without this, child processes (mydumper/myloader) may hang because tee subprocess
# in setup_logging keeps stdout open, and bash with `set -e` doesn't always
# propagate signals correctly to background pipes.
INTERRUPTED=0
CHILD_PIDS=()

cleanup_on_signal() {
    local sig="$1"
    INTERRUPTED=1
    log_err "Received SIG${sig}, cleaning up child processes and exiting..."

    # Kill any tracked child PIDs (mydumper/myloader started via run())
    local pid
    for pid in "${CHILD_PIDS[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then
            kill -TERM "$pid" 2>/dev/null || true
        fi
    done

    # Best-effort: kill any active mydumper/myloader spawned by us
    pkill -TERM -P $$ 2>/dev/null || true

    # Give them a moment to exit gracefully
    sleep 1

    # Force kill anything still running
    for pid in "${CHILD_PIDS[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
    done
    pkill -KILL -P $$ 2>/dev/null || true

    alarm "Migration ABORTED by SIG${sig}"
    log_err "Migration aborted."

    # Close tee subprocess so the shell prompt returns immediately
    if [[ -n "$TEE_PID" ]] && kill -0 "$TEE_PID" 2>/dev/null; then
        # Restore original stdout/stderr first so further writes don't block
        exec 1>&2 2>/dev/tty 2>/dev/null || true
        kill -TERM "$TEE_PID" 2>/dev/null || true
    fi

    exit 130   # 128 + SIGINT(2)
}

trap 'cleanup_on_signal INT'  INT
trap 'cleanup_on_signal TERM' TERM
trap 'cleanup_on_signal HUP'  HUP

timestamp() { date '+%Y-%m-%d %H:%M:%S'; }

log()      { printf '%s [INFO]  %s\n'  "$(timestamp)" "$*"; }
log_warn() { printf '%s [WARN]  %s\n'  "$(timestamp)" "$*" >&2; }
log_err()  { printf '%s [ERROR] %s\n'  "$(timestamp)" "$*" >&2; }
log_step() { printf '\n%s ===== %s =====\n' "$(timestamp)" "$*"; }

die() {
    log_err "$*"
    alarm "FATAL: $*"
    exit 1
}

alarm() {
    local message="$1"
    [[ -x "$MONOKIT_BIN" && -n "$MONOKIT_STREAM" && -n "$MONOKIT_TOPIC" ]] || return 0
    if (( DRY_RUN )); then
        log "[dry-run] alarm: $message"
        return 0
    fi
    "$MONOKIT_BIN" alarm send \
        --stream "$MONOKIT_STREAM" \
        --topic "$MONOKIT_TOPIC" \
        --message "$(timestamp) | $message" \
        >/dev/null 2>&1 || log_warn "Failed to send alarm: $message"
}

run() {
    if (( DRY_RUN )); then
        # Never write credentials to the log.
        local a shown=()
        for a in "$@"; do
            [[ "$a" == --password=* ]] && a="--password=****"
            shown+=("$a")
        done
        log "[dry-run] ${shown[*]}"
        return 0
    fi
    # Run command in foreground but track its PID so signal handler can kill it.
    # Using `&` + `wait` instead of direct exec, so that bash receives signals
    # while the child runs and the trap can fire mid-execution.
    "$@" &
    local child_pid=$!
    CHILD_PIDS+=("$child_pid")
    local rc=0
    wait "$child_pid" || rc=$?
    # Remove this PID from tracker (best-effort cleanup)
    local i
    for i in "${!CHILD_PIDS[@]}"; do
        [[ "${CHILD_PIDS[$i]}" == "$child_pid" ]] && unset 'CHILD_PIDS[i]'
    done
    return $rc
}

human_seconds() {
    local s="$1"
    printf '%dm %ds' $((s / 60)) $((s % 60))
}

# DB version: "5.5.58-log" -> 505, "11.8.2-MariaDB" -> 1108
db_version_to_int() {
    local raw="$1" major minor
    if [[ "$raw" =~ ^([0-9]+)\.([0-9]+) ]]; then
        major="${BASH_REMATCH[1]}"
        minor="${BASH_REMATCH[2]}"
        printf '%d' $((major * 100 + minor))
    else
        printf '0'
    fi
}

format_db_version_int() {
    local v="$1"
    printf '%d.%d' $((v / 100)) $((v % 100))
}

# mydumper version: "0.14.5" -> 1405, "0.16.0-1" -> 1600
mydumper_version_to_int() {
    local raw="$1" major minor patch
    if [[ "$raw" =~ ([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
        major="${BASH_REMATCH[1]}"
        minor="${BASH_REMATCH[2]}"
        patch="${BASH_REMATCH[3]}"
        printf '%d' $((major * 10000 + minor * 100 + patch))
    else
        printf '0'
    fi
}

format_mydumper_version_int() {
    local v="$1"
    printf '%d.%d.%d' $((v / 10000)) $(((v / 100) % 100)) $((v % 100))
}

### --- Client wrappers (version-aware) --------------------------------------

src_client() {
    local bin
    if command -v mysql >/dev/null 2>&1; then bin="mysql"; else bin="mariadb"; fi
    # shellcheck disable=SC2086
    "$bin" -h "$SRC_HOST" -u "$SRC_USER" -p"$SRC_PASS" \
        $SRC_CLIENT_SSL_FLAG \
        --default-character-set=binary "$@"
}

dst_client() {
    local bin
    if command -v mariadb >/dev/null 2>&1; then bin="mariadb"; else bin="mysql"; fi
    # shellcheck disable=SC2086
    "$bin" -h "$DST_HOST" -u "$DST_USER" -p"$DST_PASS" \
        $DST_CLIENT_SSL_FLAG \
        --default-character-set=binary "$@"
}

### --- CLI parsing ----------------------------------------------------------

usage() {
    cat <<EOF
Usage: $SCRIPT_NAME [OPTIONS]

MySQL/MariaDB to MariaDB migration tool.
  Supported source DB: MySQL/MariaDB 5.5+
  Target DB         : MariaDB 11.8+
  mydumper required : 0.14.0+ (0.16.0+ recommended)

OPTIONS:
  --only DB[,DB...]      Process only the specified databases
  --resume               Skip databases marked complete in state directory
  --dry-run              Log commands without executing
  --skip-version-check   Bypass minimum version requirements (risky)
  --only-objects         Skip schema and data phases; run only objects phase.
                         Useful when schema/data already migrated and only
                         triggers/routines/events need to be (re-)imported.
  --excluded-only        Phase 2: migrate only the data of the excluded tables
                         (DATA_EXCLUDE_REGEX / DATA_EXCLUDE_TABLES): TRUNCATE +
                         reload each of them (created when missing). Other tables
                         and the objects are not touched.
  --help, -h             Show this message

Configured databases:
EOF
    printf '  - %s\n' "${DB_LIST[@]}"
}

parse_args() {
    SELECTED_DBS=("${DB_LIST[@]}")
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --only)
                IFS=',' read -ra SELECTED_DBS <<< "$2"
                shift 2 ;;
            --resume)              RESUME=1;             shift ;;
            --dry-run)             DRY_RUN=1;            shift ;;
            --skip-version-check)  SKIP_VERSION_CHECK=1; shift ;;
            --only-objects)        ONLY_OBJECTS=1;       shift ;;
            --excluded-only)       EXCLUDED_ONLY=1; STATE_SUFFIX=".excluded"; shift ;;
            --help|-h)             usage; exit 0 ;;
            *)
                log_err "Unknown argument: $1"
                usage
                exit 2 ;;
        esac
    done

    if (( EXCLUDED_ONLY )); then
        (( ONLY_OBJECTS )) && die "--excluded-only and --only-objects cannot be combined"
        [[ -n "$DATA_EXCLUDE_REGEX" || ${#DATA_EXCLUDE_TABLES[@]} -gt 0 ]] || \
            die "--excluded-only: no exclusion configured (DATA_EXCLUDE_REGEX / DATA_EXCLUDE_TABLES)"
    fi

    local db
    for db in "${SELECTED_DBS[@]}"; do
        local found=0 cfg
        for cfg in "${DB_LIST[@]}"; do
            [[ "$db" == "$cfg" ]] && { found=1; break; }
        done
        (( found )) || die "Database '$db' is not in the configured list. See --help."
    done
}

### --- Pre-flight checks ----------------------------------------------------

check_dependencies() {
    local cmd missing=()
    # mysqldump no longer required: objects phase uses mydumper.
    for cmd in mydumper myloader awk numfmt df sed; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if ! command -v mysql >/dev/null 2>&1 && ! command -v mariadb >/dev/null 2>&1; then
        missing+=("mysql/mariadb client")
    fi
    if [[ -n "$DUMP_COMPRESS" ]]; then
        command -v "$DUMP_COMPRESS" >/dev/null 2>&1 || missing+=("$DUMP_COMPRESS (DUMP_COMPRESS)")
    fi
    (( ${#missing[@]} == 0 )) || die "Missing commands: ${missing[*]}"
}

check_credentials() {
    local v
    for v in SRC_PASS DST_USER DST_PASS; do
        [[ -n "${!v}" && "${!v}" != "__DOLDUR__" ]] || \
            die "$v is not set (edit the connection settings at the top of $SCRIPT_NAME)"
    done
}

discover_mydumper_version() {
    local raw_output
    raw_output="$(mydumper --version 2>/dev/null | head -n1)" || \
        die "Cannot run 'mydumper --version'"

    if [[ "$raw_output" =~ mydumper[[:space:]]+v?([0-9]+\.[0-9]+\.[0-9]+) ]]; then
        MYDUMPER_VERSION_RAW="${BASH_REMATCH[1]}"
    else
        MYDUMPER_VERSION_RAW="$raw_output"
    fi

    MYDUMPER_VERSION_INT="$(mydumper_version_to_int "$MYDUMPER_VERSION_RAW")"
}

validate_mydumper_version() {
    log "mydumper version: $MYDUMPER_VERSION_RAW"

    if (( SKIP_VERSION_CHECK )); then
        log_warn "--skip-version-check is set: bypassing mydumper version check"
        return 0
    fi

    if (( MYDUMPER_VERSION_INT == 0 )); then
        log_warn "Could not parse mydumper version; proceeding anyway"
        return 0
    fi

    if (( MYDUMPER_VERSION_INT < MIN_MYDUMPER_VERSION_INT )); then
        die "mydumper version too old: $MYDUMPER_VERSION_RAW (minimum: $(format_mydumper_version_int "$MIN_MYDUMPER_VERSION_INT"))"
    fi

    if (( MYDUMPER_VERSION_INT < REC_MYDUMPER_VERSION_INT )); then
        log_warn "mydumper $MYDUMPER_VERSION_RAW works but $(format_mydumper_version_int "$REC_MYDUMPER_VERSION_INT")+ is recommended"
    fi
}

# Detect version + flavor + charset for a DB endpoint.
# Also discovers the SSL flag: tries --skip-ssl first, falls back to no flag
# (MySQL 5.5/5.6 do not recognize --skip-ssl).
discover_endpoint() {
    local side="$1"
    local host user pass client_bin
    if [[ "$side" == "SRC" ]]; then
        host="$SRC_HOST"; user="$SRC_USER"; pass="$SRC_PASS"
        if command -v mysql >/dev/null 2>&1; then client_bin="mysql"; else client_bin="mariadb"; fi
    else
        host="$DST_HOST"; user="$DST_USER"; pass="$DST_PASS"
        if command -v mariadb >/dev/null 2>&1; then client_bin="mariadb"; else client_bin="mysql"; fi
    fi

    local raw_output ssl_flag=""

    if raw_output="$("$client_bin" -h "$host" -u "$user" -p"$pass" --skip-ssl -N -B \
        -e "SELECT VERSION(); SELECT @@character_set_server; SELECT @@collation_server;" 2>/dev/null)"; then
        ssl_flag="--skip-ssl"
    elif raw_output="$("$client_bin" -h "$host" -u "$user" -p"$pass" -N -B \
        -e "SELECT VERSION(); SELECT @@character_set_server; SELECT @@collation_server;" 2>/dev/null)"; then
        ssl_flag=""
    else
        die "$side ($host): cannot connect or VERSION() query failed"
    fi

    local version charset collation
    version="$(awk 'NR==1' <<< "$raw_output")"
    charset="$(awk 'NR==2' <<< "$raw_output")"
    collation="$(awk 'NR==3' <<< "$raw_output")"

    local flavor="MySQL"
    if [[ "$version" == *MariaDB* ]] || [[ "$version" == *mariadb* ]]; then
        flavor="MariaDB"
    elif [[ "$version" == *Percona* ]] || [[ "$version" == *percona* ]]; then
        flavor="Percona"
    fi

    local version_int
    version_int="$(db_version_to_int "$version")"

    if [[ "$side" == "SRC" ]]; then
        SRC_VERSION_RAW="$version"
        SRC_FLAVOR="$flavor"
        SRC_VERSION_INT="$version_int"
        SRC_CHARSET="$charset"
        SRC_COLLATION="$collation"
        SRC_CLIENT_SSL_FLAG="$ssl_flag"
    else
        DST_VERSION_RAW="$version"
        DST_FLAVOR="$flavor"
        DST_VERSION_INT="$version_int"
        DST_CHARSET="$charset"
        DST_COLLATION="$collation"
        DST_CLIENT_SSL_FLAG="$ssl_flag"
    fi
}

discover_and_validate() {
    log_step "Version discovery"

    discover_mydumper_version
    validate_mydumper_version

    discover_endpoint SRC
    log "Source DB: $SRC_HOST"
    log "  Version  : $SRC_VERSION_RAW"
    log "  Flavor   : $SRC_FLAVOR"
    log "  Charset  : $SRC_CHARSET / $SRC_COLLATION"
    log "  SSL flag : ${SRC_CLIENT_SSL_FLAG:-<none>}"

    discover_endpoint DST
    log "Target DB: $DST_HOST"
    log "  Version  : $DST_VERSION_RAW"
    log "  Flavor   : $DST_FLAVOR"
    log "  Charset  : $DST_CHARSET / $DST_COLLATION"
    log "  SSL flag : ${DST_CLIENT_SSL_FLAG:-<none>}"

    if (( SKIP_VERSION_CHECK )); then
        log_warn "--skip-version-check is set: bypassing minimum DB version checks"
        return 0
    fi

    if (( SRC_VERSION_INT < MIN_SRC_VERSION_INT )); then
        die "Source DB version not supported: $SRC_VERSION_RAW (minimum: $(format_db_version_int "$MIN_SRC_VERSION_INT"))"
    fi

    if [[ "$DST_FLAVOR" != "MariaDB" ]]; then
        die "Target must be MariaDB, found: $DST_FLAVOR ($DST_VERSION_RAW)"
    fi
    if (( DST_VERSION_INT < MIN_DST_VERSION_INT )); then
        die "Target MariaDB version not supported: $DST_VERSION_RAW (minimum: $(format_db_version_int "$MIN_DST_VERSION_INT"))"
    fi

    if [[ "$SRC_FLAVOR" == "MariaDB" ]] && (( SRC_VERSION_INT >= DST_VERSION_INT )); then
        log_warn "Source MariaDB version is equal to or greater than target — downgrade or same-version migration?"
    fi
    if [[ "$SRC_CHARSET" != "$DST_CHARSET" ]]; then
        log_warn "Source and target default charsets differ: $SRC_CHARSET vs $DST_CHARSET"
        log_warn "  Strategy: data uses --set-names=binary (byte-perfect); schema uses source charset for parsing."
    fi

    log "Version discovery: OK"
}

# Free space needed for one table: its dump in LOCAL_DIR and, when the target runs
# on this host, its rows + indexes in the target datadir. When both live on one
# filesystem the sum must fit. Returns 1 if it does not.
check_table_space() {
    local data_bytes="$1" total_bytes="$2" label="$3"
    local dump_factor="$TABLE_DISK_SAFETY_FACTOR" dump_need db_need=0 avail
    [[ -n "$DUMP_COMPRESS" ]] && dump_factor="$TABLE_DISK_SAFETY_FACTOR_COMPRESSED"
    dump_need="$(awk -v s="$data_bytes" -v f="$dump_factor" 'BEGIN{printf "%.0f", s*f}')"
    if [[ -n "$DST_DATADIR" ]]; then
        db_need="$(awk -v s="$total_bytes" -v f="$DATADIR_SAFETY_FACTOR" 'BEGIN{printf "%.0f", s*f}')"
    fi

    avail="$(df -B1 --output=avail "$LOCAL_DIR" | tail -n1 | tr -d ' ')"
    if [[ -n "$DST_DATADIR" && "$(stat -c %d "$LOCAL_DIR")" == "$(stat -c %d "$DST_DATADIR")" ]]; then
        log "$label: dump+table required=$(numfmt --to=iec --suffix=B $((dump_need + db_need))) (dump x$dump_factor, table x$DATADIR_SAFETY_FACTOR, one filesystem), available=$(numfmt --to=iec --suffix=B "$avail")"
        (( avail >= dump_need + db_need ))
        return
    fi

    log "$label: dump required=$(numfmt --to=iec --suffix=B "$dump_need") (x$dump_factor), available in $LOCAL_DIR=$(numfmt --to=iec --suffix=B "$avail")"
    (( avail >= dump_need )) || return 1
    [[ -n "$DST_DATADIR" ]] || return 0
    avail="$(df -B1 --output=avail "$DST_DATADIR" | tail -n1 | tr -d ' ')"
    log "$label: table required=$(numfmt --to=iec --suffix=B "$db_need") (x$DATADIR_SAFETY_FACTOR), available in $DST_DATADIR=$(numfmt --to=iec --suffix=B "$avail")"
    (( avail >= db_need ))
}

# mydumper --regex selecting exactly db.tbl. --tables-list must not be used for a
# single table: mydumper matches it with LIKE, so '_' is a wildcard and T_P also
# dumps TMP (myloader then dies with SIGTRAP on the mixed dump).
exact_table_regex() {
    local esc
    esc="$(printf '%s.%s' "$1" "$2" | sed -e 's/[][\.^$*+?(){}|/]/\\&/g')"
    printf '^%s$' "$esc"
}

### --- Data exclusion -------------------------------------------------------

# Returns 0 if the table's data must not be migrated (structure is still created).
is_data_excluded() {
    local db="$1" tbl="$2" entry
    if [[ -n "$DATA_EXCLUDE_REGEX" && "${tbl^^}" =~ $DATA_EXCLUDE_REGEX ]]; then
        return 0
    fi
    for entry in "${DATA_EXCLUDE_TABLES[@]}"; do
        [[ "$entry" == "$db.$tbl" ]] && return 0
    done
    return 1
}

### --- Per-table target helpers ---------------------------------------------

# Saves the target triggers defined ON db.tbl as replayable SQL (in action_order)
# to $file, then drops them, so the load does not fire them for migrated rows.
# An existing $file comes from an interrupted run whose triggers were never
# restored: it is reused as is.
save_and_drop_table_triggers() {
    local db="$1" tbl="$2" file="$3"
    if [[ -f "$file" ]]; then
        log_warn "$db.$tbl: reusing trigger backup of an interrupted run: $file"
        return 0
    fi

    local names name meta timing event cs coll mode body n=0
    names="$(dst_client -N -B -e "
        SELECT trigger_name FROM information_schema.triggers
        WHERE event_object_schema = '$db' AND event_object_table = '$tbl'
        ORDER BY action_timing, event_manipulation, action_order;
    " </dev/null)" || return 1
    [[ -n "$names" ]] || return 0

    : > "$file.tmp"
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        # '|' keeps empty fields (a tab IFS would collapse an empty sql_mode).
        meta="$(dst_client -N -B -e "
            SELECT CONCAT_WS('|', action_timing, event_manipulation, character_set_client,
                             collation_connection, sql_mode)
            FROM information_schema.triggers
            WHERE trigger_schema = '$db' AND trigger_name = '$name';
        " </dev/null)" || return 1
        IFS='|' read -r timing event cs coll mode <<< "$meta"
        # information_schema returns the body as UTF-8; convert it back to the
        # trigger's client charset so the replay under SET NAMES <cs> is byte-exact.
        body="$(dst_client -N -B --raw -e "
            SELECT CONVERT(action_statement USING $cs) FROM information_schema.triggers
            WHERE trigger_schema = '$db' AND trigger_name = '$name';
        " </dev/null)" || return 1
        {
            printf "SET NAMES %s COLLATE %s;\nSET SESSION sql_mode = '%s';\nDELIMITER ;;\n" "$cs" "$coll" "$mode"
            printf 'CREATE TRIGGER `%s` %s %s ON `%s` FOR EACH ROW\n%s;;\nDELIMITER ;\n' \
                "$name" "$timing" "$event" "$tbl" "$body"
        } >> "$file.tmp"
        ((n++)) || true
    done <<< "$names"
    mv "$file.tmp" "$file"

    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        dst_client -e "DROP TRIGGER IF EXISTS \`$db\`.\`$name\`;" </dev/null || return 1
    done <<< "$names"
    log "$db.$tbl: $n trigger(s) saved to $file and dropped for the load"
}

# Replays a trigger backup written by save_and_drop_table_triggers and removes it.
# No file (or empty path) = nothing to restore.
restore_saved_triggers() {
    local db="$1" file="$2" n
    [[ -n "$file" && -f "$file" ]] || return 0
    n="$(grep -c '^CREATE TRIGGER' "$file" || true)"
    if (( n > 0 )); then
        dst_client "$db" < "$file" || { log_err "$db: trigger restore failed, SQL kept: $file"; return 1; }
        log "$db: restored $n trigger(s) from $file"
    fi
    rm -f "$file"
}

# Creates db.tbl on the target from the current source DDL (empty table). Only
# called for tables missing on the target: nothing is dropped.
create_table_from_source() {
    local db="$1" tbl="$2" dir="$3"
    local lock_mode src_flags=()
    if (( NO_LOCKS_FLAG )); then lock_mode="NO_LOCK"; else lock_mode="$DUMP_LOCK_MODE"; fi
    (( KILL_LONG_QUERIES )) && src_flags+=(--kill-long-queries)
    (( SKIP_DDL_LOCKS )) && src_flags+=(--skip-ddl-locks)

    rm -rf "$dir"
    mkdir -p "$dir"
    run mydumper --defaults-file="$MYDUMPER_DEFAULTS_FILE" \
        --host="$SRC_HOST" --user="$SRC_USER" --password="$SRC_PASS" \
        --database="$db" --regex="$(exact_table_regex "$db" "$tbl")" --outputdir="$dir" \
        --clear --no-data \
        --threads=1 \
        --sync-thread-lock-mode="$lock_mode" \
        --long-query-guard="$LONG_QUERY_GUARD" \
        "${src_flags[@]}" \
        --trx-tables=0 \
        -v "$MYDUMPER_VERBOSITY" || return 1
    adjust_schema_files "$dir"
    import_schema_with_client "$db" "$dir" "$(resolve_schema_charset)" || return 1
    rm -rf "$dir"
}

# Target preparation for one table, after its dump succeeded: create it when it
# is missing; an existing table is kept as is but must hold every source column
# (dumps use complete INSERTs, extra target columns get their defaults). Then
# its triggers are saved and dropped for the load.
prepare_target_table() {
    local db="$1" tbl="$2" trig_file="$3" schema_dir="$4"
    local q src_cols dst_cols missing
    q="SELECT column_name FROM information_schema.columns
       WHERE table_schema = '$db' AND table_name = '$tbl' ORDER BY ordinal_position;"
    src_cols="$(src_client -N -B -e "$q" </dev/null)" || return 1
    dst_cols="$(dst_client -N -B -e "$q" </dev/null)" || return 1

    if [[ -z "$dst_cols" ]]; then
        log "$db.$tbl: missing on target — creating it from the source DDL"
        create_table_from_source "$db" "$tbl" "$schema_dir" || return 1
    else
        missing="$(comm -23 <(sort <<< "$src_cols") <(sort <<< "$dst_cols") | paste -sd, -)"
        if [[ -n "$missing" ]]; then
            log_err "$db.$tbl: target table lacks source column(s): $missing — table left as is"
            return 1
        fi
    fi

    save_and_drop_table_triggers "$db" "$tbl" "$trig_file"
}

# Empties db.tbl on the target. For tables with an AUTO_INCREMENT column the
# counter is set to max(target counter, $src_ai) in the same LOCK TABLES window,
# so rows the application inserts meanwhile never take ids of migrated rows.
# Prints that fence (every migrated id is below it); nothing for tables without
# an AUTO_INCREMENT column.
truncate_target_table() {
    local db="$1" tbl="$2" src_ai="$3" ai_col="$4"
    if [[ -z "$ai_col" ]]; then
        dst_client -e "SET FOREIGN_KEY_CHECKS=0; TRUNCATE TABLE \`$db\`.\`$tbl\`;" </dev/null
        return
    fi
    dst_client -N -B "$db" -e "
        LOCK TABLES \`$tbl\` WRITE;
        SELECT GREATEST(IFNULL(MAX(auto_increment), 1), ${src_ai:-1}) INTO @fence
          FROM information_schema.tables WHERE table_schema = '$db' AND table_name = '$tbl';
        SET FOREIGN_KEY_CHECKS = 0;
        TRUNCATE TABLE \`$tbl\`;
        SET @ddl = CONCAT('ALTER TABLE \`$tbl\` AUTO_INCREMENT = ', @fence);
        PREPARE s FROM @ddl; EXECUTE s; DEALLOCATE PREPARE s;
        UNLOCK TABLES;
        SELECT @fence;
    " </dev/null
}

### --- State management -----------------------------------------------------

state_file_for() { printf '%s/%s%s.done' "$STATE_DIR" "$1" "$STATE_SUFFIX"; }
mark_done() {
    local db="$1"
    (( DRY_RUN )) && return 0
    mkdir -p "$STATE_DIR"
    date '+%Y-%m-%d %H:%M:%S' > "$(state_file_for "$db")"
}
is_done() { [[ -f "$(state_file_for "$1")" ]]; }
table_state_file()  { printf '%s/%s%s/%s.done' "$STATE_DIR" "$1" "$STATE_SUFFIX" "$2"; }
schema_state_file() { printf '%s/%s/.schema.done' "$STATE_DIR" "$1"; }

### --- Logging --------------------------------------------------------------

setup_logging() {
    # Logs and dumps contain credentials/data: owner-only from here on.
    umask 077
    mkdir -p "$LOG_DIR"
    LOG_FILE="$LOG_DIR/dumpimport-$(date '+%Y%m%d-%H%M%S').log"

    # Use process substitution for tee, but capture its PID so we can clean up
    # on signal. Without this, Ctrl+C may leave tee blocking on stdout.
    exec > >(tee -a -i "$LOG_FILE")
    TEE_PID=$!
    exec 2>&1
    sleep 0.1
    log "Log file: $LOG_FILE"
}

### --- Schema phase ---------------------------------------------------------

# Resolve SCHEMA_IMPORT_CHARSET: "auto" -> source's @@character_set_server.
resolve_schema_charset() {
    if [[ "$SCHEMA_IMPORT_CHARSET" == "auto" ]]; then
        if [[ -n "$SRC_CHARSET" ]]; then
            printf '%s' "$SRC_CHARSET"
        else
            printf 'binary'
        fi
    else
        printf '%s' "$SCHEMA_IMPORT_CHARSET"
    fi
}

# Import schema files using the mysql/mariadb client with the source charset.
# We bypass myloader for schema import because myloader uses --set-names=binary,
# which makes MariaDB 11.x reject CREATE TABLE statements whose COMMENT clauses
# contain non-UTF-8 bytes (e.g. latin5).
# Per-column CHARSET= clauses in the DDL are honored regardless of session charset.
# Order: tables -> views -> post-files (FKs). Tables that already exist on the
# target are skipped (kept with their structure and rows).
import_schema_with_client() {
    local db="$1"
    local outdir="$2"
    local charset="$3"

    local client_bin
    if command -v mariadb >/dev/null 2>&1; then client_bin="mariadb"; else client_bin="mysql"; fi

    shopt -s nullglob

    local table_count=0 table_failed=0 table_kept=0 view_count=0 view_failed=0 post_count=0 post_failed=0
    local f rc name existing
    existing="$(dst_client -N -B -e "
        SELECT table_name FROM information_schema.tables WHERE table_schema = '$db';
    " </dev/null)" || { shopt -u nullglob; return 1; }

    # 1) Tables
    for f in "$outdir"/*-schema.sql; do
        case "$(basename "$f")" in
            *-schema-create.sql|*-schema-post.sql|*-schema-view.sql|*-schema-triggers.sql) continue ;;
        esac
        # The file name may be a placeholder (e.g. mydumper_0) for names with
        # special characters; the CREATE TABLE statement carries the real one.
        name="$(LC_ALL=C grep -m1 -aoP '^CREATE TABLE `\K[^`]+' "$f" || true)"
        if [[ -n "$name" ]] && grep -qxF -- "$name" <<< "$existing"; then
            ((table_kept++)) || true
            continue
        fi
        rc=0
        # shellcheck disable=SC2086
        "$client_bin" -h "$DST_HOST" -u "$DST_USER" -p"$DST_PASS" \
            $DST_CLIENT_SSL_FLAG \
            --default-character-set="$charset" "$db" < "$f" || rc=$?
        if (( rc != 0 )); then
            ((table_failed++)) || true
            log_err "$db: failed to import $(basename "$f") (exit=$rc)"
        else
            ((table_count++)) || true
        fi
    done
    log "$db: created $table_count missing tables, kept $table_kept existing (failed: $table_failed)"
    if (( table_failed > 0 )); then
        log_err "$db: $table_failed table schemas failed to import — aborting this DB"
        shopt -u nullglob
        return 1
    fi

    # 2) Views (after referenced tables)
    for f in "$outdir"/*-schema-view.sql; do
        [[ -f "$f" ]] || continue
        rc=0
        # shellcheck disable=SC2086
        "$client_bin" -h "$DST_HOST" -u "$DST_USER" -p"$DST_PASS" \
            $DST_CLIENT_SSL_FLAG \
            --default-character-set="$charset" "$db" < "$f" || rc=$?
        if (( rc != 0 )); then
            ((view_failed++)) || true
            log_warn "$db: failed to import view $(basename "$f") (exit=$rc) — continuing"
        else
            ((view_count++)) || true
        fi
    done
    if (( view_count > 0 || view_failed > 0 )); then
        log "$db: imported $view_count views (failed: $view_failed)"
    fi
    # Views often fail when underlying tables/columns differ; treat as warning, not fatal.

    # 3) Post-files (foreign keys, etc.)
    for f in "$outdir"/*-schema-post.sql; do
        [[ -f "$f" ]] || continue
        rc=0
        # shellcheck disable=SC2086
        "$client_bin" -h "$DST_HOST" -u "$DST_USER" -p"$DST_PASS" \
            $DST_CLIENT_SSL_FLAG \
            --default-character-set="$charset" "$db" < "$f" || rc=$?
        if (( rc != 0 )); then
            ((post_failed++)) || true
            log_err "$db: failed to import post-file $(basename "$f") (exit=$rc)"
        else
            ((post_count++)) || true
        fi
    done
    if (( post_count > 0 || post_failed > 0 )); then
        log "$db: imported $post_count post files (failed: $post_failed)"
    fi
    if (( post_failed > 0 )); then
        log_err "$db: $post_failed post files failed — aborting this DB"
        shopt -u nullglob
        return 1
    fi

    shopt -u nullglob
    return 0
}

# Rewrites mydumper schema files in $1 for the MariaDB target.
adjust_schema_files() {
    local dir="$1"
    sed -i \
        -e 's/ENGINE=MyISAM/ENGINE=InnoDB/g' \
        -e 's/ROW_FORMAT=FIXED/ROW_FORMAT=DYNAMIC/g' \
        -e 's/ROW_FORMAT=REDUNDANT/ROW_FORMAT=DYNAMIC/g' \
        -e 's/ROW_FORMAT=COMPACT/ROW_FORMAT=DYNAMIC/g' \
        -e 's/ENCRYPTION=[^ ]*//g' \
        -e 's/ TYPE=InnoDB/ ENGINE=InnoDB/g' \
        -e 's/ TYPE=MyISAM/ ENGINE=InnoDB/g' \
        -E -e 's/DEFINER=`[^`]+`@`[^`]+`//g' \
        "$dir"/*.sql 2>/dev/null || true
    sed -i -E "s/DEFINER='[^']+'@'[^']+'//g" "$dir"/*.sql 2>/dev/null || true

    # Strip mydumper's SET NAMES line so our --default-character-set takes effect.
    # mydumper writes "/*!40101 SET NAMES <charset>*/;" at the top of each schema
    # file based on its --set-names setting (or default). When this differs from
    # what the parser needs to interpret COMMENT bytes, MariaDB 11.x rejects the
    # CREATE TABLE with "ERROR 1300: Invalid utf8mb3 character string". Removing
    # this line lets the client's --default-character-set control the session.
    sed -i -E 's|/\*![0-9]+ +SET NAMES +[a-zA-Z0-9_]+ *\*/;||g' "$dir"/*.sql 2>/dev/null || true
    sed -i -E 's|^SET NAMES +[a-zA-Z0-9_]+; *$||g' "$dir"/*.sql 2>/dev/null || true

    # Some source tables carry DEFAULT '0000-00-00' columns created before the
    # source's sql_mode gained NO_ZERO_DATE. mydumper copies the source sql_mode
    # into each schema file, so MariaDB rejects that DDL (ERROR 1067 Invalid
    # default value). Drop zero-date/strict modes from that SET SQL_MODE line.
    sed -i -E "/SET SQL_MODE=/{s/(NO_ZERO_IN_DATE|NO_ZERO_DATE|STRICT_TRANS_TABLES|STRICT_ALL_TABLES|TRADITIONAL),?//g; s/,'/'/;}" "$dir"/*.sql 2>/dev/null || true

    # View files start with DROP TABLE IF EXISTS <view>: a target table of that
    # name must never be dropped. DROP VIEW IF EXISTS stays (views hold no rows).
    sed -i '/^DROP TABLE IF EXISTS /d' "$dir"/*-schema-view.sql 2>/dev/null || true
}

phase_schema() {
    local db="$1"
    local outdir="$LOCAL_DIR/backup/$db-schema"

    log_step "$db | Step 1/3: Schema"
    alarm "$db - Step 1/3: Schema started"

    mkdir -p "$outdir"

    log "$db: schema dump"
    local src_flags=()
    (( KILL_LONG_QUERIES )) && src_flags+=(--kill-long-queries)
    (( SKIP_DDL_LOCKS )) && src_flags+=(--skip-ddl-locks)
    local lock_mode
    if (( NO_LOCKS_FLAG )); then lock_mode="NO_LOCK"; else lock_mode="$DUMP_LOCK_MODE"; fi
    # NOTE: Schema dump deliberately omits --set-names so mydumper uses the source
    # server's default charset (e.g. latin5). This makes the SET NAMES line that
    # mydumper writes at the top of each schema file consistent with the actual
    # byte content of COMMENTs and other string literals in the DDL. The data
    # phase still uses --set-names=binary for byte-perfect transfer.
    run mydumper --defaults-file="$MYDUMPER_DEFAULTS_FILE" \
        --host="$SRC_HOST" --user="$SRC_USER" --password="$SRC_PASS" \
        --database="$db" --outputdir="$outdir" \
        --clear --no-data \
        --threads="$SCHEMA_THREADS" \
        --sync-thread-lock-mode="$lock_mode" \
        --long-query-guard="$LONG_QUERY_GUARD" \
        "${src_flags[@]}" \
        --trx-tables=0 \
        -v "$MYDUMPER_VERBOSITY"

    log "$db: schema sed adjustments"
    if ! (( DRY_RUN )); then
        adjust_schema_files "$outdir"
    fi

    local schema_charset
    schema_charset="$(resolve_schema_charset)"
    log "$db: schema import using --default-character-set=$schema_charset"

    if (( DRY_RUN )); then
        log "[dry-run] would create missing tables and (re)create views via $schema_charset"
        return 0
    fi

    dst_client -e "CREATE DATABASE IF NOT EXISTS \`$db\`;" </dev/null || return 1
    import_schema_with_client "$db" "$outdir" "$schema_charset"
}

# Rows mydumper wrote for a table, from the "rows = N" line under the table's
# section in the dump's metadata file. The header is compared with quotes
# stripped, so both [`db`.`table`] and [`db.table`] forms match. Table names that
# are not filesystem-safe (e.g. containing ':') get a placeholder section such as
# [`db`.`mydumper_0`] with "real_table_name=<name>"; that form matches too.
# Prints nothing if absent.
dumped_row_count() {
    local dir="$1" db="$2" tbl="$3"
    [[ -f "$dir/metadata" ]] || return 0
    awk -v hdr="[$db.$tbl]" -v dbhdr="[$db." -v tbl="$tbl" '
        /^\[/ {
            h = $0; gsub(/[`"]/, "", h)
            in_sec = (h == hdr); in_db = (index(h, dbhdr) == 1)
            next
        }
        in_db && /^real_table_name[[:space:]]*=/ {
            v = $0; sub(/^real_table_name[[:space:]]*=[[:space:]]*/, "", v)
            if (v == tbl) in_sec = 1
            next
        }
        in_sec && /^rows[[:space:]]*=/ { sub(/^rows[[:space:]]*=[[:space:]]*/, ""); print; exit }
    ' "$dir/metadata"
}

### --- Data phase -----------------------------------------------------------

# Per-table data phase: for each table, smallest first:
#   disk check -> dump -> prepare target table (create if missing, check columns,
#   save+drop its triggers) -> TRUNCATE (AUTO_INCREMENT fenced) -> load ->
#   row-count check -> restore triggers -> delete dump.
# Any failure keeps that table's dump on disk and stops this DB (later tables are
# not attempted); --resume skips tables already marked done.
# Row-count check: dump rows vs target rows below the AUTO_INCREMENT fence, so
# rows the application inserts during the load (phase 2 after cutover) don't
# count. Without an AUTO_INCREMENT column it is an exact COUNT(*); in phase 2
# more target rows than dumped are accepted with a warning for such tables.
# --excluded-only (phase 2) runs the same loop over the excluded tables only.
phase_data_per_table() {
    local db="$1"
    local base="$LOCAL_DIR/data/$db"
    local table_state_dir="$STATE_DIR/$db$STATE_SUFFIX"

    if (( EXCLUDED_ONLY )); then
        log_step "$db | Phase 2: excluded tables data (per table)"
        alarm "$db - Phase 2: excluded tables data started"
    else
        log_step "$db | Step 2/3: Data (per table)"
        alarm "$db - Step 2/3: Data (per table) started"
    fi

    local lock_mode
    if (( NO_LOCKS_FLAG )); then lock_mode="NO_LOCK"; else lock_mode="$DUMP_LOCK_MODE"; fi
    local src_flags=()
    (( KILL_LONG_QUERIES )) && src_flags+=(--kill-long-queries)
    (( SKIP_DDL_LOCKS )) && src_flags+=(--skip-ddl-locks)
    [[ -n "$DUMP_COMPRESS" ]] && src_flags+=(--compress="$DUMP_COMPRESS")
    # Column names in every INSERT: the target table keeps its own structure.
    src_flags+=(--complete-insert)

    local tables
    tables="$(src_client -N -B -e "
        SELECT table_name, data_length, data_length + index_length
        FROM information_schema.tables
        WHERE table_schema = '$db' AND table_type = 'BASE TABLE'
        ORDER BY data_length, table_name;
    " </dev/null)" || { log_err "$db: cannot list source tables"; return 1; }

    if (( EXCLUDED_ONLY )); then
        local line filtered=""
        while IFS= read -r line; do
            [[ -n "$line" ]] || continue
            if is_data_excluded "$db" "${line%%$'\t'*}"; then
                filtered+="$line"$'\n'
            fi
        done <<< "$tables"
        tables="$filtered"
    fi

    local total
    total="$(grep -c . <<< "$tables" || true)"
    mkdir -p "$base" "$table_state_dir"
    log "$db: $total tables (dump rows=$DUMP_ROWS, threads=$DATA_THREADS, lock_mode=$lock_mode, compress=${DUMP_COMPRESS:-none}, delete_after_load=$DELETE_DUMP_AFTER_LOAD)"

    local tbl size total_size outdir expected actual trig_file src_ai ai_col fence count_sql
    local idx=0 loaded=0 skipped=0 excluded=0
    while IFS=$'\t' read -r tbl size total_size; do
        [[ -z "$tbl" ]] && continue
        ((idx++)) || true
        outdir="$base/$tbl"
        trig_file=""

        if (( RESUME )) && [[ -f "$(table_state_file "$db" "$tbl")" ]]; then
            ((skipped++)) || true
            continue
        fi

        if ! (( EXCLUDED_ONLY )) && is_data_excluded "$db" "$tbl"; then
            log "$db.$tbl [$idx/$total]: data excluded, target table and rows kept"
            (( DRY_RUN )) || date '+%Y-%m-%d %H:%M:%S' > "$(table_state_file "$db" "$tbl")"
            ((excluded++)) || true
            continue
        fi

        log "$db.$tbl [$idx/$total]: data_length=$(numfmt --to=iec --suffix=B "$size"), data+index=$(numfmt --to=iec --suffix=B "$total_size")"
        if ! check_table_space "$size" "$total_size" "$db.$tbl"; then
            log_err "$db.$tbl: not enough free space for this table — stopping $db"
            return 1
        fi

        if (( DRY_RUN )); then
            log "[dry-run] $db.$tbl: dump -> prepare target -> TRUNCATE -> load -> verify -> delete $outdir"
            continue
        fi

        rm -rf "$outdir"
        mkdir -p "$outdir"

        run mydumper --defaults-file="$MYDUMPER_DEFAULTS_FILE" \
            --host="$SRC_HOST" --user="$SRC_USER" --password="$SRC_PASS" \
            --database="$db" --regex="$(exact_table_regex "$db" "$tbl")" --outputdir="$outdir" \
            --no-schemas \
            --rows="$DUMP_ROWS" \
            --threads="$DATA_THREADS" \
            --sync-thread-lock-mode="$lock_mode" \
            --long-query-guard="$LONG_QUERY_GUARD" \
            "${src_flags[@]}" \
            --clear \
            --set-names=binary \
            --trx-tables=0 \
            -v "$MYDUMPER_VERBOSITY" \
            || { log_err "$db.$tbl: dump failed (kept: $outdir)"; return 1; }

        expected="$(dumped_row_count "$outdir" "$db" "$tbl")"

        trig_file="$table_state_dir/$tbl.triggers.sql"
        if ! prepare_target_table "$db" "$tbl" "$trig_file" "$base/.schema-$tbl"; then
            log_err "$db.$tbl: preparing the target table failed (kept: $outdir)"
            restore_saved_triggers "$db" "$trig_file" || true
            return 1
        fi

        # Read after the dump finished: every dumped id is below the source counter.
        if ! src_ai="$(src_client -N -B -e "
                SELECT IFNULL(auto_increment, '') FROM information_schema.tables
                WHERE table_schema = '$db' AND table_name = '$tbl';" </dev/null)" \
           || ! ai_col="$(dst_client -N -B -e "
                SELECT column_name FROM information_schema.columns
                WHERE table_schema = '$db' AND table_name = '$tbl' AND extra LIKE '%auto_increment%';" </dev/null)"; then
            log_err "$db.$tbl: cannot read AUTO_INCREMENT info (kept: $outdir)"
            restore_saved_triggers "$db" "$trig_file" || true
            return 1
        fi

        # myloader 1.0.x occasionally segfaults right after start_worker_schema,
        # independent of the table (same dump loads fine on re-run). Retry only
        # signal deaths (exit >= 128); SQL errors fail immediately.
        local attempt=1 load_rc
        while :; do
            # A previous attempt may have died mid-load; never append to partial data.
            if ! fence="$(truncate_target_table "$db" "$tbl" "$src_ai" "$ai_col")"; then
                log_err "$db.$tbl: TRUNCATE on target failed (kept: $outdir)"
                restore_saved_triggers "$db" "$trig_file" || true
                return 1
            fi

            load_rc=0
            run myloader \
                --host="$DST_HOST" --user="$DST_USER" --password="$DST_PASS" \
                --database="$db" --directory="$outdir" \
                --threads="$DATA_THREADS" \
                -q "$LOADER_QUEUE" \
                --set-names=binary \
                -v "$MYDUMPER_VERBOSITY" \
                || load_rc=$?
            (( load_rc == 0 )) && break
            if (( load_rc >= 128 && attempt < MYLOADER_CRASH_RETRIES )); then
                log_warn "$db.$tbl: myloader died (exit=$load_rc), retry $((attempt + 1))/$MYLOADER_CRASH_RETRIES"
                ((attempt++)) || true
                continue
            fi
            log_err "$db.$tbl: load failed (exit=$load_rc, attempts=$attempt, kept: $outdir)"
            restore_saved_triggers "$db" "$trig_file" || true
            return 1
        done

        if [[ -n "$ai_col" ]]; then
            count_sql="SELECT COUNT(*) FROM \`$db\`.\`$tbl\` WHERE \`$ai_col\` < $fence;"
        else
            count_sql="SELECT COUNT(*) FROM \`$db\`.\`$tbl\`;"
        fi
        if ! actual="$(dst_client -N -B -e "$count_sql" </dev/null)"; then
            log_err "$db.$tbl: COUNT(*) on target failed (kept: $outdir)"
            restore_saved_triggers "$db" "$trig_file" || true
            return 1
        fi

        if [[ -z "$expected" ]]; then
            if (( DELETE_UNVERIFIED_DUMPS )); then
                log_warn "$db.$tbl: no row count in dump metadata; target has $actual rows — continuing (DELETE_UNVERIFIED_DUMPS=1)"
            else
                log_err "$db.$tbl: no row count in dump metadata; target has $actual rows — cannot verify, kept: $outdir"
                restore_saved_triggers "$db" "$trig_file" || true
                return 1
            fi
        elif [[ "$expected" == "$actual" ]]; then
            log "$db.$tbl: $actual rows loaded and verified"
        elif (( EXCLUDED_ONLY )) && [[ -z "$ai_col" ]] && (( actual > expected )); then
            log_warn "$db.$tbl: dump=$expected, target=$actual — extra rows written by the application during the load (no AUTO_INCREMENT column to tell them apart)"
        else
            log_err "$db.$tbl: row count mismatch (dump=$expected, target=$actual) — kept: $outdir"
            restore_saved_triggers "$db" "$trig_file" || true
            return 1
        fi

        # Not marked done when its triggers could not be put back: --resume then
        # reloads the table and retries the restore from the kept backup.
        restore_saved_triggers "$db" "$trig_file" || return 1

        date '+%Y-%m-%d %H:%M:%S' > "$(table_state_file "$db" "$tbl")"
        ((loaded++)) || true

        if (( DELETE_DUMP_AFTER_LOAD )); then
            rm -rf "$outdir"
            log "$db.$tbl: dump deleted, free in $LOCAL_DIR: $(df -h --output=avail "$LOCAL_DIR" | tail -n1 | tr -d ' ')"
        fi
    done <<< "$tables"

    log "$db: per-table data phase done — loaded=$loaded excluded=$excluded skipped(resume)=$skipped total=$total"
}

### --- Object counting (trigger/routine/event) -----------------------------

# Counts triggers/routines/events in a schema on a given side ("SRC" or "DST").
# Outputs three lines: triggers, routines, events.
count_db_objects() {
    local side="$1" db="$2"
    local sql="
        SELECT COUNT(*) FROM information_schema.triggers WHERE trigger_schema='$db';
        SELECT COUNT(*) FROM information_schema.routines WHERE routine_schema='$db';
        SELECT COUNT(*) FROM information_schema.events   WHERE event_schema='$db';
    "
    if [[ "$side" == "SRC" ]]; then
        src_client -N -B -e "$sql" 2>/dev/null
    else
        dst_client -N -B -e "$sql" 2>/dev/null
    fi
}

### --- Objects phase --------------------------------------------------------

# Object identities ("TRIGGER name", "PROCEDURE name", "FUNCTION name",
# "EVENT name") in a schema on one side ("SRC" or "DST"), one per line, sorted.
object_names() {
    local side="$1" db="$2" client=dst_client
    [[ "$side" == "SRC" ]] && client=src_client
    "$client" -N -B -e "
        SELECT CONCAT('TRIGGER ', trigger_name) FROM information_schema.triggers WHERE trigger_schema='$db';
        SELECT CONCAT(routine_type, ' ', routine_name) FROM information_schema.routines WHERE routine_schema='$db';
        SELECT CONCAT('EVENT ', event_name) FROM information_schema.events WHERE event_schema='$db';
    " </dev/null | LC_ALL=C sort
}

# Drops on the target the triggers/routines/events that exist on the source, so
# the import below replaces them with the source version. Target-only objects
# are kept.
drop_source_objects_on_target() {
    local db="$1"
    log "$db: dropping on target the triggers/routines/events present on source (target-only ones kept)"
    if (( DRY_RUN )); then
        log "[dry-run] would drop source-named triggers/routines/events in $db"
        return 0
    fi

    local drops
    drops="$(object_names SRC "$db" | awk -v db="$db" '{ printf "DROP %s IF EXISTS `%s`.`%s`;\n", $1, db, substr($0, length($1) + 2) }')"
    if [[ -n "$drops" ]]; then
        dst_client -e "$drops" </dev/null || log_warn "$db: some drops failed (may be harmless)"
    fi
}

# Returns 0 if the directory contains at least one .sql file with substantive
# content (DDL or non-trivial statements). 1 otherwise.
#
# We check for the presence of CREATE/DROP/DELIMITER statements specifically
# rather than trying to filter out every kind of comment, because mydumper
# files contain SET, /*! ... */ directives, and other boilerplate that aren't
# DDL but aren't pure comments either. If a file has at least one CREATE,
# DROP, or DELIMITER, it's considered to have real content.
objects_dir_has_content() {
    local outdir="$1"
    shopt -s nullglob
    local f
    local found=1
    for f in "$outdir"/*.sql; do
        [[ -f "$f" ]] || continue
        if grep -q -i -E '^[[:space:]]*(CREATE|DROP|DELIMITER)[[:space:]]' "$f" 2>/dev/null; then
            found=0
            break
        fi
    done
    shopt -u nullglob
    return $found
}

# Wrap each CREATE TRIGGER/FUNCTION/PROCEDURE/EVENT block in DELIMITER ;;
# directives, so the mariadb client can parse the BEGIN..END; bodies correctly.
#
# Why: mydumper emits these blocks WITHOUT DELIMITER directives. The default
# mariadb client treats the first `;` it sees as a statement terminator, which
# splits the block mid-body. Wrapping with DELIMITER ;; tells the client to
# only treat `;;` as a terminator. We rewrite the trailing `END;` (must be
# `END` followed by `;` on its own line — not `END IF;`, `END WHILE;`, etc.)
# as `END;;`. After the block we restore DELIMITER ; for any tail content.
#
# This is conservative: it only acts on lines that BEGIN with CREATE and
# the block-closing `END;` line — body content stays untouched.
add_delimiters_to_object_file() {
    local infile="$1"
    local outfile="$2"

    awk '
        BEGIN { in_block = 0 }

        # Detect start of a routine/trigger/event block.
        # mydumper writes these with leading whitespace stripped, but be lenient.
        /^[[:space:]]*CREATE[[:space:]]+([^(]*[[:space:]]+)?(TRIGGER|FUNCTION|PROCEDURE|EVENT)[^A-Z_]/ {
            if (!in_block) {
                print "DELIMITER ;;"
                in_block = 1
            }
            print
            next
        }

        # Closing END; on its own line (allowing optional whitespace).
        # NOT END IF;, END WHILE;, END LOOP; etc — those have a keyword between.
        in_block && /^END[[:space:]]*;[[:space:]]*$/ {
            sub(/;[[:space:]]*$/, ";;")
            print
            print "DELIMITER ;"
            in_block = 0
            next
        }

        { print }
    ' "$infile" > "$outfile"
}

# Import object files using the mariadb/mysql client with the source charset.
# Object files from mydumper:
#   *-schema-triggers.sql  -> triggers
#   *-schema-post.sql      -> routines + events (in mydumper 0.14+)
#
# Each file is first processed by add_delimiters_to_object_file to wrap
# CREATE blocks in DELIMITER ;; directives (mydumper does not emit these).
import_objects_with_client() {
    local db="$1"
    local outdir="$2"
    local charset="$3"

    local client_bin
    if command -v mariadb >/dev/null 2>&1; then client_bin="mariadb"; else client_bin="mysql"; fi

    shopt -s nullglob

    local f rc wrapped
    local trig_count=0 trig_failed=0
    local post_count=0 post_failed=0

    # 1) Triggers
    for f in "$outdir"/*-schema-triggers.sql; do
        [[ -f "$f" ]] || continue
        wrapped="${f}.delim"
        log "$db: wrapping DELIMITERs and importing $(basename "$f")"
        add_delimiters_to_object_file "$f" "$wrapped"
        rc=0
        # shellcheck disable=SC2086
        "$client_bin" -h "$DST_HOST" -u "$DST_USER" -p"$DST_PASS" \
            $DST_CLIENT_SSL_FLAG \
            --default-character-set="$charset" "$db" < "$wrapped" || rc=$?
        if (( rc != 0 )); then
            ((trig_failed++)) || true
            log_err "$db: failed to import trigger file $(basename "$f") (exit=$rc)"
        else
            ((trig_count++)) || true
        fi
    done

    # 2) Post (routines + events)
    for f in "$outdir"/*-schema-post.sql; do
        [[ -f "$f" ]] || continue
        wrapped="${f}.delim"
        log "$db: wrapping DELIMITERs and importing $(basename "$f")"
        add_delimiters_to_object_file "$f" "$wrapped"
        rc=0
        # shellcheck disable=SC2086
        "$client_bin" -h "$DST_HOST" -u "$DST_USER" -p"$DST_PASS" \
            $DST_CLIENT_SSL_FLAG \
            --default-character-set="$charset" "$db" < "$wrapped" || rc=$?
        if (( rc != 0 )); then
            ((post_failed++)) || true
            log_err "$db: failed to import post file $(basename "$f") (exit=$rc)"
        else
            ((post_count++)) || true
        fi
    done

    log "$db: imported $trig_count trigger files (failed: $trig_failed), $post_count post files (failed: $post_failed)"

    shopt -u nullglob

    if (( trig_failed > 0 || post_failed > 0 )); then
        return 1
    fi
    return 0
}

phase_objects() {
    local db="$1"
    local outdir="$LOCAL_DIR/backup/$db-objects"

    log_step "$db | Step 3/3: Objects (triggers + routines + events)"
    alarm "$db - Step 3/3: Objects started"

    # Get baseline counts from source for later verification
    local src_counts src_trig src_routines src_events
    if ! (( DRY_RUN )); then
        src_counts="$(count_db_objects SRC "$db")"
        src_trig="$(awk 'NR==1' <<< "$src_counts")"
        src_routines="$(awk 'NR==2' <<< "$src_counts")"
        src_events="$(awk 'NR==3' <<< "$src_counts")"
        log "$db: source has triggers=$src_trig routines=$src_routines events=$src_events"

        if (( src_trig == 0 && src_routines == 0 && src_events == 0 )); then
            log "$db: no triggers/routines/events in source — skipping objects phase"
            return 0
        fi
    fi

    mkdir -p "$outdir"
    # Wipe the output directory so old/partial dumps don't get re-imported
    if ! (( DRY_RUN )); then
        rm -f "$outdir"/*.sql 2>/dev/null || true
    fi

    log "$db: object dump (mydumper --triggers --routines --events)"
    local src_flags=()
    (( KILL_LONG_QUERIES )) && src_flags+=(--kill-long-queries)
    (( SKIP_DDL_LOCKS )) && src_flags+=(--skip-ddl-locks)
    local lock_mode
    if (( NO_LOCKS_FLAG )); then lock_mode="NO_LOCK"; else lock_mode="$DUMP_LOCK_MODE"; fi

    # mydumper deliberately omits --set-names so source charset is used.
    # --no-data: don't dump table rows
    # --no-schemas: don't dump CREATE TABLE statements (we already have them)
    # --triggers/--routines/--events: extract these object types
    run mydumper --defaults-file="$MYDUMPER_DEFAULTS_FILE" \
        --host="$SRC_HOST" --user="$SRC_USER" --password="$SRC_PASS" \
        --database="$db" --outputdir="$outdir" \
        --clear --no-data --no-schemas \
        --triggers --routines --events \
        --threads="$SCHEMA_THREADS" \
        --sync-thread-lock-mode="$lock_mode" \
        --long-query-guard="$LONG_QUERY_GUARD" \
        "${src_flags[@]}" \
        --trx-tables=0 \
        -v "$MYDUMPER_VERBOSITY"

    if (( DRY_RUN )); then
        log "[dry-run] would verify dump, drop existing objects, and import"
        return 0
    fi

    # Sanity check: did mydumper actually produce non-empty SQL files?
    if ! objects_dir_has_content "$outdir"; then
        log_err "$db: mydumper produced no usable object files in $outdir"
        log_err "$db: directory contents:"
        ls -la "$outdir" >&2 || true
        return 1
    fi

    # Strip mydumper's SET NAMES line (same reason as schema phase)
    sed -i -E 's|/\*![0-9]+ +SET NAMES +[a-zA-Z0-9_]+ *\*/;||g' "$outdir"/*.sql 2>/dev/null || true
    sed -i -E 's|^SET NAMES +[a-zA-Z0-9_]+; *$||g' "$outdir"/*.sql 2>/dev/null || true

    # Strip DEFINER clauses — target user may not exist on destination
    sed -i -E 's/DEFINER=`[^`]+`@`[^`]+`//g' "$outdir"/*.sql 2>/dev/null || true
    sed -i -E "s/DEFINER='[^']+'@'[^']+'//g" "$outdir"/*.sql 2>/dev/null || true

    drop_source_objects_on_target "$db"

    local schema_charset
    schema_charset="$(resolve_schema_charset)"
    log "$db: importing objects using --default-character-set=$schema_charset"

    if ! import_objects_with_client "$db" "$outdir" "$schema_charset"; then
        log_err "$db: object import failed"
        return 1
    fi

    # Post-import verification: every source object must exist on the target.
    local missing kept
    missing="$(LC_ALL=C comm -23 <(object_names SRC "$db") <(object_names DST "$db"))"
    kept="$(LC_ALL=C comm -13 <(object_names SRC "$db") <(object_names DST "$db") | grep -c . || true)"
    log "$db: source had triggers=$src_trig routines=$src_routines events=$src_events; target-only objects kept: $kept"

    if [[ -n "$missing" ]]; then
        log_warn "$db: source objects missing on target: $(paste -sd, - <<< "$missing")"
        return 2   # non-fatal warning, propagated to migrate_db
    fi

    log "$db: all source objects present on target — OK"
    return 0
}

### --- Per-DB orchestration -------------------------------------------------

migrate_db() {
    local db="$1"
    local db_start db_end

    if (( RESUME )) && is_done "$db"; then
        log "$db: already complete (--resume), skipping"
        DB_STATUS["$db"]="SKIPPED"
        return 0
    fi

    # A new (non --resume) run invalidates the completion marker of an earlier
    # run: if this run fails, --resume must not skip the DB as complete. Phase 2
    # per-table markers go too (phase 1 clears its own in the schema phase).
    if ! (( RESUME || DRY_RUN )); then
        rm -f "$(state_file_for "$db")"
        (( EXCLUDED_ONLY )) && rm -f "$STATE_DIR/$db$STATE_SUFFIX"/*.done
    fi

    log_step "$db | MIGRATION STARTING"
    alarm "$db - Migration started"

    db_start="$(date +%s)"
    local phase_start phase_end

    if (( EXCLUDED_ONLY )); then
        # Phase 2: only the excluded tables' data. Schema/objects of the DB stay as
        # phase 1 left them; mark_done writes <db>.excluded.done.
        DURATION_SCHEMA["$db"]=0
        DURATION_OBJECTS["$db"]=0
        phase_start="$(date +%s)"
        if ! phase_data_per_table "$db"; then
            DB_STATUS["$db"]="FAILED"
            DB_FAIL_REASON["$db"]="Phase 2 (excluded tables) failed"
            log_err "$db: phase 2 failed, moving to next database"
            alarm "$db - ERROR: Phase 2 (excluded tables) failed"
            return 1
        fi
        phase_end="$(date +%s)"
        DURATION_DATA["$db"]=$((phase_end - phase_start))
        DURATION_TOTAL["$db"]=$((phase_end - db_start))
        DB_STATUS["$db"]="OK"
        mark_done "$db"
        log "$db: phase 2 complete ($(human_seconds "${DURATION_TOTAL[$db]}"))"
        alarm "$db - Phase 2 complete, duration: $(human_seconds "${DURATION_TOTAL[$db]}")"
        return 0
    fi

    if (( ONLY_OBJECTS )); then
        log "$db: --only-objects mode — skipping schema and data phases"
        DURATION_SCHEMA["$db"]=0
        DURATION_DATA["$db"]=0
    else
        # --resume must not re-run the schema phase on top of loaded tables.
        if (( RESUME )) && [[ -f "$(schema_state_file "$db")" ]]; then
            log "$db: schema already imported (--resume), keeping loaded tables"
            DURATION_SCHEMA["$db"]=0
        else
            phase_start="$(date +%s)"
            if ! phase_schema "$db"; then
                DB_STATUS["$db"]="FAILED"
                DB_FAIL_REASON["$db"]="Schema phase failed"
                log_err "$db: schema phase failed, moving to next database"
                alarm "$db - ERROR: Schema phase failed"
                return 1
            fi
            phase_end="$(date +%s)"
            DURATION_SCHEMA["$db"]=$((phase_end - phase_start))
            if ! (( DRY_RUN )); then
                # New run: forget per-table progress of earlier phase 1 runs. Phase 2
                # state stays valid: excluded tables keep their target rows here.
                mkdir -p "$STATE_DIR/$db"
                rm -f "$STATE_DIR/$db"/*.done
                date '+%Y-%m-%d %H:%M:%S' > "$(schema_state_file "$db")"
            fi
        fi

        phase_start="$(date +%s)"
        if ! phase_data_per_table "$db"; then
            DB_STATUS["$db"]="FAILED"
            DB_FAIL_REASON["$db"]="Data phase failed"
            log_err "$db: data phase failed, moving to next database"
            alarm "$db - ERROR: Data phase failed"
            return 1
        fi
        phase_end="$(date +%s)"
        DURATION_DATA["$db"]=$((phase_end - phase_start))
    fi

    phase_start="$(date +%s)"
    local objects_rc=0
    phase_objects "$db" || objects_rc=$?
    phase_end="$(date +%s)"
    DURATION_OBJECTS["$db"]=$((phase_end - phase_start))

    if (( objects_rc == 1 )); then
        DB_STATUS["$db"]="FAILED"
        DB_FAIL_REASON["$db"]="Objects phase failed"
        log_err "$db: objects phase failed"
        alarm "$db - ERROR: Objects phase failed"
        return 1
    elif (( objects_rc == 2 )); then
        DB_STATUS["$db"]="WARNING"
        DB_FAIL_REASON["$db"]="Object count mismatch (manual review recommended)"
        alarm "$db - WARNING: Object count mismatch, manual review needed"
    fi

    db_end="$(date +%s)"
    DURATION_TOTAL["$db"]=$((db_end - db_start))

    if [[ "${DB_STATUS[$db]:-}" != "WARNING" ]]; then
        DB_STATUS["$db"]="OK"
        # --only-objects does not mark_done: schema/data still need a full run.
        # Every table was already checked against its dump row count.
        (( ONLY_OBJECTS )) || mark_done "$db"
    fi

    log "$db: migration complete ($(human_seconds "${DURATION_TOTAL[$db]}"))"
    alarm "$db - Migration complete, duration: $(human_seconds "${DURATION_TOTAL[$db]}")"

    return 0
}

### --- Reporting ------------------------------------------------------------

print_summary() {
    local total_time="$1"
    local ok=0 failed=0 warning=0 skipped=0
    local db status

    for db in "${SELECTED_DBS[@]}"; do
        status="${DB_STATUS[$db]:-NOT_RUN}"
        case "$status" in
            OK)       ((ok++))      || true ;;
            FAILED)   ((failed++))  || true ;;
            WARNING)  ((warning++)) || true ;;
            SKIPPED)  ((skipped++)) || true ;;
        esac
    done

    echo
    echo "==================== SUMMARY ===================="
    echo "Source DB : $SRC_VERSION_RAW ($SRC_FLAVOR)"
    echo "Target DB : $DST_VERSION_RAW ($DST_FLAVOR)"
    echo "mydumper  : $MYDUMPER_VERSION_RAW"
    echo "-------------------------------------------------"
    printf '%-20s %-10s %12s %12s %12s %12s\n' \
        "Database" "Status" "Schema" "Data" "Objects" "Total"
    printf '%-20s %-10s %12s %12s %12s %12s\n' \
        "--------------------" "----------" "------------" "------------" "------------" "------------"

    for db in "${SELECTED_DBS[@]}"; do
        printf '%-20s %-10s %12s %12s %12s %12s\n' \
            "$db" \
            "${DB_STATUS[$db]:-NOT_RUN}" \
            "$(human_seconds "${DURATION_SCHEMA[$db]:-0}")" \
            "$(human_seconds "${DURATION_DATA[$db]:-0}")" \
            "$(human_seconds "${DURATION_OBJECTS[$db]:-0}")" \
            "$(human_seconds "${DURATION_TOTAL[$db]:-0}")"

        if [[ -n "${DB_FAIL_REASON[$db]:-}" ]]; then
            printf '%22s└─ %s\n' "" "${DB_FAIL_REASON[$db]}"
        fi
    done

    echo "-------------------------------------------------"
    printf 'OK: %d | WARNING: %d | FAILED: %d | SKIPPED: %d\n' \
        "$ok" "$warning" "$failed" "$skipped"
    printf 'Total runtime: %s\n' "$(human_seconds "$total_time")"
    echo "================================================="
    echo

    if (( failed > 0 )); then
        return 1
    fi
    return 0
}

### --- Main -----------------------------------------------------------------

main() {
    parse_args "$@"
    setup_logging

    log "=============================================="
    log "MySQL/MariaDB to MariaDB migration tool"
    log "  Source host : $SRC_HOST"
    log "  Target host : $DST_HOST"
    log "  Directory   : $LOCAL_DIR"
    log "  Databases   : ${SELECTED_DBS[*]}"
    log "  Tuning      : schema_threads=$SCHEMA_THREADS data_threads=$DATA_THREADS rows=$DUMP_ROWS queue=$LOADER_QUEUE lock_mode=$DUMP_LOCK_MODE no_locks=$NO_LOCKS_FLAG long_query_guard=${LONG_QUERY_GUARD}s kill_long_queries=$KILL_LONG_QUERIES schema_charset=$SCHEMA_IMPORT_CHARSET"
    log "  Per-table   : delete_after_load=$DELETE_DUMP_AFTER_LOAD delete_unverified=$DELETE_UNVERIFIED_DUMPS table_disk_factor=$TABLE_DISK_SAFETY_FACTOR compress=${DUMP_COMPRESS:-none} datadir_factor=$DATADIR_SAFETY_FACTOR myloader_crash_retries=$MYLOADER_CRASH_RETRIES"
    log "  Exclude     : regex='$DATA_EXCLUDE_REGEX' tables=${#DATA_EXCLUDE_TABLES[@]} (phase 1 keeps their target rows; phase 2 = --excluded-only)"
    log "  Flags       : dry-run=$DRY_RUN | resume=$RESUME | skip-version-check=$SKIP_VERSION_CHECK | only-objects=$ONLY_OBJECTS | excluded-only=$EXCLUDED_ONLY"
    log "=============================================="

    check_dependencies
    check_credentials
    discover_and_validate

    mkdir -p "$LOCAL_DIR" "$STATE_DIR"
    : > "$MYDUMPER_DEFAULTS_FILE"
    cd "$LOCAL_DIR"
    log "Changed working directory to $LOCAL_DIR"

    case "$DST_HOST" in
        localhost|127.0.0.1|::1)
            DST_DATADIR="$(dst_client -N -B -e "SELECT @@datadir;" </dev/null)" || DST_DATADIR=""
            [[ -d "$DST_DATADIR" ]] || DST_DATADIR=""
            ;;
    esac
    log "Target datadir space check: ${DST_DATADIR:-disabled (target not on this host)}"

    alarm "Migration started: ${SELECTED_DBS[*]} | $SRC_VERSION_RAW -> $DST_VERSION_RAW"

    local total_start total_end total_dur
    total_start="$(date +%s)"

    local db
    for db in "${SELECTED_DBS[@]}"; do
        migrate_db "$db" || true
    done

    total_end="$(date +%s)"
    total_dur=$((total_end - total_start))

    if print_summary "$total_dur"; then
        alarm "Migration complete (SUCCESS), duration: $(human_seconds "$total_dur")"
        log "Migration complete: SUCCESS"
        exit 0
    else
        alarm "Migration complete (WITH ERRORS), duration: $(human_seconds "$total_dur")"
        log_err "Migration complete: SOME DATABASES FAILED"
        exit 1
    fi
}

main "$@"
