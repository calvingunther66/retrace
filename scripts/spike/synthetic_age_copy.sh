#!/bin/bash
# Spike-only tool: rewrite timestamps in a *copy* of retrace.db so some rows
# fall outside the archive tier's 1-year cutoff, for testing ArchiveManager
# against realistic data. The real database has no data old enough for this
# on its own (retention defaults to 90 days).
#
# Refuses to run against the real app data location as a safety net -- this
# must only ever be pointed at a scratch copy made with `sqlite3 .backup`.
#
# Usage: synthetic_age_copy.sh <path-to-copy.db> [days-to-subtract]

set -euo pipefail

DB_PATH="${1:?Usage: synthetic_age_copy.sh <path-to-copy.db> [days-to-subtract]}"
DAYS_BACK="${2:-400}"

REAL_DATA_ROOT="$HOME/Library/Application Support/Retrace"
ABS_DB_PATH="$(cd "$(dirname "$DB_PATH")" && pwd)/$(basename "$DB_PATH")"
ABS_REAL_ROOT="$(cd "$REAL_DATA_ROOT" 2>/dev/null && pwd || echo "")"

if [ -n "$ABS_REAL_ROOT" ] && [[ "$ABS_DB_PATH" == "$ABS_REAL_ROOT"* ]]; then
  echo "REFUSING: $ABS_DB_PATH is inside the real Retrace data directory ($ABS_REAL_ROOT)." >&2
  echo "This script must only run against a scratch copy made with 'sqlite3 .backup'." >&2
  exit 1
fi

OFFSET_MS=$((DAYS_BACK * 86400 * 1000))

echo "Aging $ABS_DB_PATH back by $DAYS_BACK days ($OFFSET_MS ms)..."

sqlite3 "$ABS_DB_PATH" <<SQL
BEGIN;

-- Push frames belonging to the sample video chunks back past the 1-year mark.
UPDATE frame
SET createdAt = createdAt - $OFFSET_MS
WHERE videoId IN (1000001,1000002,1000003,1000004,1000005,1000006,1000007,1000008);

-- Keep segments consistent with their (now aged) frames so segment-based
-- queries (RetentionManager-style, ArchiveCandidateSelector) see a coherent
-- picture rather than a segment dated "now" containing year-old frames.
UPDATE segment
SET startDate = startDate - $OFFSET_MS,
    endDate = endDate - $OFFSET_MS
WHERE id IN (
    SELECT DISTINCT segmentId FROM frame
    WHERE videoId IN (1000001,1000002,1000003,1000004,1000005,1000006,1000007,1000008)
);

COMMIT;
SQL

echo "Done. Aged frame/segment rows:"
sqlite3 "$ABS_DB_PATH" "SELECT COUNT(*) || ' frames older than 1 year' FROM frame WHERE createdAt < (strftime('%s','now')*1000 - 365*86400*1000);"
