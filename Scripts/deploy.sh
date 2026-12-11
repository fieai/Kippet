#!/usr/bin/env bash
set -euo pipefail

project="$(cd "$(dirname "$0")/.." && pwd)"
website="${ZCTD_WEBSITE:-$project/../zctd}"
exec python3 "$website/scripts/site.py" deploy kippet "$@"
