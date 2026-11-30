#!/bin/bash -e

# Pull Kanary probe tarballs from S3 and ingest load-test.json into PostgreSQL (KONFLUX-15648).
#
# Requires: AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_REGION, POSTGRESQL_PASS,
#           SCHEMA_FILE, jq, (WORKDIR_ROOT optional, defaults to /home/jenkins/workspace)
#
# Artifacts are extracted to ${WORKDIR_ROOT}/ARTIFACTS/StoneSoupLoadTestFromS3_probe_<cluster>_<type>/<rundir>/
# so workdir-exporter serves them for investigate.py (KONFLUX-16245). WORKDIR_ROOT must be
# the directory the exporter serves at /workspace — the probe Jenkins jobs hardcode
# /home/jenkins/workspace/ARTIFACTS/... and investigate.py builds URLs from the last path
# element of ARTIFACT_DIR, so the job's own ${WORKSPACE} (a per-job subdir) would 404.
# Missing JOB_NAME / ARTIFACT_DIR labels in load-test.json are filled in before label
# computation.
#
# Up to MAX_PARALLEL keys are ingested concurrently by background workers (newest-first
# dispatch order; workers may finish out of order). Each worker uses its own staging dir
# under the run tmpdir and tags its log lines with its own PID.
#
# KONFLUX-16773: successful ingests keep the S3 object (lifecycle expires ~30d) so canary
# artifacts remain for ≥7d triage. Progress is MAX(start) in Postgres minus
# WATERMARK_OVERLAP_HOURS; older keys are skipped. Permanent skips still delete.

# wait -n (worker throttling) needs bash >= 4.3
if (( BASH_VERSINFO[0] < 4 )) || { (( BASH_VERSINFO[0] == 4 )) && (( BASH_VERSINFO[1] < 3 )); }; then
    echo "ERROR: bash >= 4.3 required (wait -n), found ${BASH_VERSION}"
    exit 1
fi

# --- Constants: bucket/prefix to scan, Horreum test id, path to s3-artifacts.py ---
S3_BUCKET="konflux-perfscale-artifacts"
S3_PREFIX="run-probe/"
HORREUM_TEST_ID=372
MAX_PARALLEL=16
# Re-ingest window below MAX(start): catches late uploads / clock skew / partial
# prior runs. Override via env if needed. See watermark filter below.
WATERMARK_OVERLAP_HOURS="${WATERMARK_OVERLAP_HOURS:-6}"
# Resolve s3-artifacts.py relative to this script (ci-scripts/), not cwd.
S3_ARTIFACTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/s3-artifacts.py"

# Freebusy Postgres; only POSTGRESQL_PASS comes from Vault.
POSTGRESQL_HOST="10.1.93.176"
POSTGRESQL_PORT="5432"
POSTGRESQL_USER="freebusy"
POSTGRESQL_DB="freebusy"

# Required env vars (Vault/Jenkins) and paths must exist before any S3 work
: "${POSTGRESQL_PASS:?POSTGRESQL_PASS is required}"
: "${AWS_ACCESS_KEY_ID:?AWS_ACCESS_KEY_ID is required}"
: "${AWS_SECRET_ACCESS_KEY:?AWS_SECRET_ACCESS_KEY is required}"
: "${AWS_REGION:?AWS_REGION is required}"
: "${SCHEMA_FILE:?SCHEMA_FILE is required}"
# Dir served by workdir-exporter at /workspace (same root the probe Jenkins jobs write to).
WORKDIR_ROOT="${WORKDIR_ROOT:-/home/jenkins/workspace}"
[[ -d "${WORKDIR_ROOT}" ]] || { echo "ERROR: WORKDIR_ROOT does not exist (is this the workdir-exporter agent?): ${WORKDIR_ROOT}"; exit 1; }

[[ -f "${SCHEMA_FILE}" ]] || { echo "ERROR: SCHEMA_FILE not found: ${SCHEMA_FILE}"; exit 1; }
[[ -f "${S3_ARTIFACTS}" ]] || { echo "ERROR: s3-artifacts.py not found: ${S3_ARTIFACTS}"; exit 1; }

s3_tools() {
    "${S3_ARTIFACTS}" "$@"
}

# Log a line with the calling worker's PID. BASHPID, not $$ — $$ is always the
# top-level script PID, BASHPID is the background subshell's own PID.
plog() {
    echo "$( date --utc -Ins ) [pid ${BASHPID}] $*"
}

# Delete from S3. Call sites: permanent skips only (no load-test.json / bad .name).
# Successful ingests deliberately do NOT call this (KONFLUX-16773 retain).
s3_delete() {
    local key="$1"
    plog "Deleting s3://${S3_BUCKET}/${key}"
    s3_tools delete --bucket "${S3_BUCKET}" --remote "${key}"
}

# Progress cursor for retain mode: newest data.start already in Postgres for this
# Horreum test. Prints UTC ISO (...Z) or exits 0 with no output when the table is
# missing / empty so the caller can fall back to "ingest everything listed".
postgres_watermark() {
    POSTGRESQL_HOST="${POSTGRESQL_HOST}" POSTGRESQL_PORT="${POSTGRESQL_PORT}" \
    POSTGRESQL_USER="${POSTGRESQL_USER}" POSTGRESQL_PASS="${POSTGRESQL_PASS}" \
    POSTGRESQL_DB="${POSTGRESQL_DB}" HORREUM_TEST_ID="${HORREUM_TEST_ID}" \
    python3 - <<'PY'
import os, sys
import psycopg2
conn = psycopg2.connect(
    dbname=os.environ["POSTGRESQL_DB"], user=os.environ["POSTGRESQL_USER"],
    password=os.environ["POSTGRESQL_PASS"], host=os.environ["POSTGRESQL_HOST"],
    port=int(os.environ["POSTGRESQL_PORT"]),
)
try:
    with conn.cursor() as cur:
        # Fresh DB / first run: no data table yet → empty watermark.
        cur.execute(
            "SELECT EXISTS (SELECT FROM pg_tables WHERE schemaname='public' AND tablename='data')"
        )
        if not cur.fetchone()[0]:
            sys.exit(0)
        cur.execute(
            "SELECT MAX(start) FROM data WHERE horreum_testid = %s",
            (int(os.environ["HORREUM_TEST_ID"]),),
        )
        row = cur.fetchone()
finally:
    conn.close()
if not row or row[0] is None:
    sys.exit(0)
print(row[0].strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
}

# Filename timestamp → unix epoch for watermark compare. Uses the key basename,
# not S3 LastModified (upload time can lag the probe start encoded in the name).
# Forms:
#   ...-YYYYMMDDTHHMMSSZ.tar.gz          (current Kanary)
#   ...-YYYY_MM_DDTHH_MM_SS_....tar.gz   (older underscore layout)
# Returns 1 if neither matches → caller treats as "process with WARNING".
key_epoch() {
    local key="$1" base ts
    base="${key##*/}"
    base="${base%.tar.gz}"
    if [[ "${base}" =~ ([0-9]{8}T[0-9]{6}Z)$ ]]; then
        ts="${BASH_REMATCH[1]}"
        date -u -d "${ts:0:4}-${ts:4:2}-${ts:6:2} ${ts:9:2}:${ts:11:2}:${ts:13:2}" +%s
        return 0
    fi
    if [[ "${base}" =~ ([0-9]{4}_[0-9]{2}_[0-9]{2}T[0-9]{2}_[0-9]{2}_[0-9]{2}) ]]; then
        ts="${BASH_REMATCH[1]}"
        # shellcheck disable=SC2001
        ts=$(echo "${ts}" | sed 's/\([0-9]\{4\}\)_\([0-9]\{2\}\)_\([0-9]\{2\}\)T\([0-9]\{2\}\)_\([0-9]\{2\}\)_\([0-9]\{2\}\)/\1-\2-\3 \4:\5:\6/')
        date -u -d "${ts}" +%s
        return 0
    fi
    return 1
}

# Temp folder for this run; delete it when the script exits
# (workspace ARTIFACTS dirs are intentionally NOT cleaned up — they are the
# persistent copy of the artifacts, see KONFLUX-16245)
tmpdir=$(mktemp -d)
trap 'rm -rf "${tmpdir}"' EXIT

# Ingest one S3 tarball: download -> extract -> enrich -> labels -> PostgreSQL (retain in S3).
# Runs as a background worker; per-job state lives in its own mktemp dir under
# ${tmpdir} (reaped by the EXIT trap). Returns non-zero on failure — the failed S3
# object is deliberately left in place for the next run.
process_key() {
    local key="$1"
    local work
    work=$(mktemp -d "${tmpdir}/job.XXXXXX")

    plog "Working on ${key}"

    # Derive job name and run dir from the S3 key: run-probe/<cluster>/<type>/<file>.tar.gz
    # Components become directory names that get rm -rf'ed, so each must be a plain name —
    # this rejects empty, ".", ".." and any other path tricks (KONFLUX-16245 review).
    local name_re='^[A-Za-z0-9][A-Za-z0-9._-]*$'
    local rel cluster rtype rest
    rel="${key#"${S3_PREFIX}"}"
    IFS='/' read -r cluster rtype rest <<<"${rel}"
    if [[ -z "${rest}" || "${rest}" == */* || "${rest}" != *.tar.gz ||
          ! "${cluster}" =~ ${name_re} || ! "${rtype}" =~ ${name_re} || ! "${rest}" =~ ${name_re} ]]; then
        plog "ERROR: unexpected S3 key layout: ${key}"
        return 1
    fi
    local job_name rundir dest_dir
    job_name="StoneSoupLoadTestFromS3_probe_${cluster}_${rtype}"
    rundir="${rest%.tar.gz}"
    dest_dir="${WORKDIR_ROOT}/ARTIFACTS/${job_name}/${rundir}"

    # Download tarball and extract it into a staging dir first; the published dir is
    # replaced only after extraction succeeds, so a failed retry cannot destroy an
    # already-published copy (KONFLUX-16245 review).
    local stage_dir
    stage_dir="${work}/stage"
    mkdir -p "${stage_dir}"

    plog "Downloading ${rest}"
    s3_tools download --bucket "${S3_BUCKET}" --remote "${key}" --local "${work}/run.tar.gz"
    plog "Extracting ${rest}"
    tar -xzf "${work}/run.tar.gz" -C "${stage_dir}"

    # Find load-test.json; if missing, delete the object (timestamped keys are not re-uploaded).
    local local_file
    local_file=$(find "${stage_dir}" -name 'load-test.json' -type f | head -1)
    if [[ -z "${local_file}" ]]; then
        plog "SKIP (no load-test.json)"
        s3_delete "${key}"
        return 0
    fi

    # Check that this is a Konflux cluster probe result (matches Horreum test 372).
    # If the name is something else, skip and delete — that object will not change.
    if ! jq -r '.name' "${local_file}" | grep -q 'Konflux cluster probe'; then
        plog "SKIP (unexpected .name)"
        s3_delete "${key}"
        return 0
    fi

    # Read .started from the JSON and turn it into IDs we need for PostgreSQL.
    # Probe timestamps look like 2026-09-16T14:45:14,338345249+00:00 — we drop the
    # nanoseconds (after the comma) so `date` can parse it, then build:
    #   start_ts          = start time (ISO-ish)
    #   horreum_run_id    = YYYYMMDD (day of the run)
    #   horreum_dataset_id = HHMMSS (time of day, so multiple runs per day don't collide)
    local start_ts horreum_run_id horreum_dataset_id labels_file
    start_ts=$(jq -r '.started | split(",")[0] + "Z"' "${local_file}")
    horreum_run_id=$(date -u -d "${start_ts}" +%Y%m%d)
    horreum_dataset_id=$(date -u -d "${start_ts}" +%H%M%S)
    labels_file="${work}/load-test-labels.json"

    # Overwrite JOB_NAME / ARTIFACT_DIR with where this script publishes the artifacts:
    # any values from the source run refer to the in-cluster pod, not the served files,
    # and investigate.py must build its URL from the published location (KONFLUX-16245 review).
    plog "Enritching ${rest}"
    jq --arg job_name "${job_name}" --arg artifact_dir "${dest_dir}" '
        .metadata.env = (.metadata.env // {})
        | .metadata.env.JOB_NAME = $job_name
        | .metadata.env.ARTIFACT_DIR = $artifact_dir
    ' "${local_file}" >"${work}/load-test-enriched.json"
    mv "${work}/load-test-enriched.json" "${local_file}"

    # Publish: replace the served run dir only now that the replacement is complete
    # (KONFLUX-16245 review). mv requires the destination's parent dir to exist —
    # Jenkins workspaces ship without ARTIFACTS/ — so create it first.
    mkdir -p "$(dirname "${dest_dir}")"
    rm -rf "${dest_dir}"
    mv "${stage_dir}" "${dest_dir}"
    local_file=$(find "${dest_dir}" -name 'load-test.json' -type f | head -1)
    # Fail fast if the publish step failed instead of feeding an empty path into
    # compute-labels.py (KONFLUX-16245: cascaded into confusing downstream errors).
    if [[ -z "${local_file}" ]]; then
        plog "ERROR: artifact publish failed for ${key}"
        return 1
    fi

    # Turn load-test.json into a labels JSON file using horreum-data-mirror's
    # compute-labels.py and our Horreum schema (SCHEMA_FILE).
    plog "Computing labels ${rest} start=${start_ts}"
    (compute-labels.py \
        --source "${local_file}" \
        --schema "${SCHEMA_FILE}") >"${labels_file}"

    # Insert those labels into PostgreSQL. If the row is already there ("already exists"),
    # treat that as OK; retain the S3 object either way (KONFLUX-16773).
    plog "Inserting labels ${rest} start=${start_ts}"
    local out
    if ! out=$(labels-to-postgresql.py \
        --label-values "${labels_file}" \
        --horreum-test-id "${HORREUM_TEST_ID}" \
        --horreum-run-id "${horreum_run_id}" \
        --horreum-dataset-id "${horreum_dataset_id}" \
        --start "${start_ts}" \
        --postgresql-host "${POSTGRESQL_HOST}" \
        --postgresql-port "${POSTGRESQL_PORT}" \
        --postgresql-user "${POSTGRESQL_USER}" \
        --postgresql-pass "${POSTGRESQL_PASS}" \
        --postgresql-db "${POSTGRESQL_DB}" \
        --debug 2>&1); then
        if echo "${out}" | grep -qi 'already exists'; then
            plog "WARNING: already in PostgreSQL, retaining S3 object"
        else
            plog "ERROR: labels-to-postgresql.py failed:"
            echo "${out}"
            return 1
        fi
    fi

    plog "Done with ${rest} (S3 object retained)"
}

# Prioritize newest uploads across all clusters/scenarios; preserve S3 helper order.
# Older objects not reached before bucket lifecycle expiry may remain un-ingested.
# List failure (auth/network) must abort — an empty result only means "nothing to do".
echo "$( date --utc -Ins ) Listing tarball(s)"
list_out=$(s3_tools list --bucket "${S3_BUCKET}" --prefix "${S3_PREFIX}" --newest-first) \
    || { echo "$( date --utc -Ins ) ERROR: failed to list s3://${S3_BUCKET}/${S3_PREFIX}"; exit 1; }
mapfile -t KEYS < <(printf '%s\n' "${list_out}" | grep '\.tar\.gz$' || true)

# Empty bucket / no tarballs → success (nothing to do this hour).
if [[ ${#KEYS[@]} -eq 0 || -z "${KEYS[0]:-}" ]]; then
    echo "$( date --utc -Ins ) No .tar.gz objects under s3://${S3_BUCKET}/${S3_PREFIX}"
    exit 0
fi

echo "$( date --utc -Ins ) Found ${#KEYS[@]} tarball(s)"

# KONFLUX-16773 watermark filter (retain mode):
#   cutoff = MAX(start) - WATERMARK_OVERLAP_HOURS
#   key filename epoch <= cutoff → SKIP (already in Postgres; leave object in S3)
#   key filename epoch >  cutoff → INGEST (new or inside overlap re-check window)
#   unparseable filename         → INGEST with WARNING (don't silently drop)
# Without this filter, retained objects would be re-downloaded every hour.
echo "$( date --utc -Ins ) Querying Postgres watermark for horreum_testid=${HORREUM_TEST_ID}"
watermark="$(postgres_watermark || true)"
cutoff_epoch=0
if [[ -n "${watermark}" ]]; then
    cutoff_epoch=$(date -u -d "${watermark} - ${WATERMARK_OVERLAP_HOURS} hours" +%s)
    echo "$( date --utc -Ins ) Watermark MAX(start)=${watermark}; cutoff=${WATERMARK_OVERLAP_HOURS}h earlier"
else
    echo "$( date --utc -Ins ) No rows for test ${HORREUM_TEST_ID} yet; ingesting all listed keys"
fi

KEYS_TO_PROCESS=()
skipped=0
for key in "${KEYS[@]}"; do
    if epoch=$(key_epoch "${key}"); then
        if (( epoch <= cutoff_epoch )); then
            echo "$( date --utc -Ins ) SKIP (at/before watermark): ${key}"
            skipped=$((skipped + 1))
            continue
        fi
    else
        echo "$( date --utc -Ins ) WARNING: no timestamp in key, will process: ${key}"
    fi
    KEYS_TO_PROCESS+=("${key}")
done
echo "$( date --utc -Ins ) ${#KEYS_TO_PROCESS[@]} to ingest, ${skipped} skipped by watermark"
if [[ ${#KEYS_TO_PROCESS[@]} -eq 0 ]]; then
    echo "$( date --utc -Ins ) Nothing newer than watermark"
    exit 0
fi

# Dispatch workers, at most MAX_PARALLEL running at once. A failing worker returns
# non-zero and leaves its S3 object in place for the next run; the rest still process.
fail=0
for key in "${KEYS_TO_PROCESS[@]}"; do
    process_key "${key}" &
    # Throttle: when MAX_PARALLEL workers are running, wait for any one to finish.
    while [[ $(jobs -rp | wc -l) -ge ${MAX_PARALLEL} ]]; do
        wait -n || fail=1
    done
done
wait || fail=1
if (( fail )); then
    echo "$( date --utc -Ins ) ERROR: one or more ingests failed; their S3 objects remain for the next run"
    exit 1
fi

echo "Finished"
