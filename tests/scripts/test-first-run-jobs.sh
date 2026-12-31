#!/usr/bin/env bash
# The setup jobs that connect Home Assistant and give the AI assistant its sign-in secrets.
set -euo pipefail
exec python3 "$(dirname "${BASH_SOURCE[0]}")/first_run_jobs.py"
