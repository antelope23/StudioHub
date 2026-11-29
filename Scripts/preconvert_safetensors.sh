#!/bin/bash
set -euo pipefail

script_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$script_dir/ssd_env.sh"
ssd_prepare
python="$STUDIOHUB_SSD_ROOT/.venv/bin/python"
[[ -x "$python" ]] || ssd_error 'Run Scripts/setup_ssd_env.sh first.'

cd "$script_dir/../Worker"
exec "$python" -B -m studio_worker.models "$@"
