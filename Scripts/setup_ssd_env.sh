#!/bin/bash
set -euo pipefail

script_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$script_dir/ssd_env.sh"

requirements="$script_dir/../Worker/requirements.txt"
install=(uv --no-config pip install --link-mode copy)
case "${1:-}" in
    '') ;;
    --v3)
        requirements="$script_dir/../Worker/requirements-v3.txt"
        install+=(--refresh --default-index https://pypi.org/simple/)
        ;;
    *) ssd_error 'Usage: Scripts/setup_ssd_env.sh [--v3]' ;;
esac

if [[ $(uname -m) != arm64 ]]; then
    ssd_error 'Run setup from a native Apple Silicon shell.'
fi
command -v uv >/dev/null || ssd_error 'Install uv and put it on PATH before running setup.'
ssd_prepare

venv="$STUDIOHUB_SSD_ROOT/.venv"
uv --no-config python install 3.12 --no-bin
uv --no-config venv --relocatable --allow-existing --managed-python --python 3.12 "$venv"

# uv relocates console scripts, but its Unix interpreter and pyvenv.cfg still
# refer to the original mount. CPython 3.12 can discover its base via the link.
target=$(readlink "$venv/bin/python")
case "$target" in
    "$UV_PYTHON_INSTALL_DIR"/*)
        relative_target=${target#"$UV_PYTHON_INSTALL_DIR/"}
        ln -sfn "../../python/$relative_target" "$venv/bin/python"
        ;;
    *) ssd_error 'uv did not link the venv to the SSD-managed Python.' ;;
esac
config_tmp=$(mktemp "$venv/.pyvenv.cfg.XXXXXX")
trap 'rm -f -- "$config_tmp"' EXIT
awk '!/^home[[:space:]]*=/' "$venv/pyvenv.cfg" > "$config_tmp"
mv -f -- "$config_tmp" "$venv/pyvenv.cfg"
"$venv/bin/python" -I -B -c '
import sys
from pathlib import Path
venv = Path(sys.argv[1])
assert sys.version_info[:2] == (3, 12)
assert Path(sys.prefix) == venv
assert Path(sys.base_prefix).resolve().is_relative_to(venv.parent / "python")
' "$venv"
"${install[@]}" --python "$venv/bin/python" \
    --requirement "$requirements"
printf 'StudioHub Python 3.12 environment ready at %s\n' "$venv"
