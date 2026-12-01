#!/bin/bash
set -euo pipefail

script_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$script_dir/ssd_env.sh"
[[ $# -eq 0 ]] || ssd_error 'Usage: Scripts/setup_remake_deps.sh'
ssd_prepare
python="$STUDIOHUB_SSD_ROOT/.venv/bin/python"
[[ -x "$python" ]] || ssd_error 'Run Scripts/setup_ssd_env.sh --v3 first.'
command -v uv >/dev/null || ssd_error 'Install the native arm64 uv used by the StudioHub worker.'
ssd_lock_temp_workspace
ssd_dir models/daw_remake/basic_pitch
export PYTHONPATH="$script_dir/../Worker"

staging=$(mktemp -d "$STUDIOHUB_SSD_ROOT/tmp/remake-deps.XXXXXXXX")
trap 'rm -rf -- "$staging"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
"$python" -B -m studio_worker.daw_remake.bootstrap "$staging"
# Install only these three packages and leave dependency resolution disabled.
uv pip install --python "$python" --no-deps --only-binary :all: \
    'onnxruntime==1.27.0' 'mido>=1.3,<2' "$staging"/pretty_midi-*.whl
"$python" -B -c 'import mido, onnxruntime, pretty_midi'
