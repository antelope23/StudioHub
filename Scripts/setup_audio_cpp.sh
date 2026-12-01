#!/bin/bash
set -euo pipefail

script_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$script_dir/ssd_env.sh"

download=false
if [[ ${1:-} == --download-models ]]; then
    download=true
    shift
elif [[ $# -ne 0 ]]; then
    ssd_error 'Usage: Scripts/setup_audio_cpp.sh [--download-models [model-id ...]]'
fi

[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || ssd_error 'audio.cpp Metal requires native arm64 macOS.'
command -v cmake >/dev/null || ssd_error 'CMake is required on PATH.'
export xcrun_nocache=1
xcrun --sdk macosx --find metal >/dev/null || ssd_error 'Xcode Metal tools are required.'
ssd_prepare
ssd_dir bin
ssd_dir models/gguf
ssd_export_dir CCACHE_DIR .cache/ccache
ssd_export_dir CLANG_MODULE_CACHE_PATH .cache/clang-modules

python="$STUDIOHUB_SSD_ROOT/.venv/bin/python"
[[ -x "$python" ]] || ssd_error 'Run Scripts/setup_ssd_env.sh first.'
ssd_lock_temp_workspace
export PYTHONPATH="$script_dir/../Worker"

catalog="$script_dir/../Worker/presets/models_creative.json"
settings=$("$python" -B -c '
import json, sys
from pathlib import Path
root = Path(sys.argv[2])
if not Path(sys.executable).resolve().is_relative_to(root):
    sys.exit("Worker Python must be installed on the external SSD.")
with open(sys.argv[1], encoding="utf-8") as file:
    cli = json.load(file)["audio_cpp"]
print(cli["url"], cli["revision"], ",".join(cli["families"]))
' "$catalog" "$STUDIOHUB_SSD_ROOT")
read -r url revision families <<< "$settings"

scratch=$(mktemp -d "$STUDIOHUB_SSD_ROOT/tmp/audio.cpp.XXXXXXXX")
candidate=''
cleanup() {
    rm -rf -- "$scratch"
    if [[ -n "$candidate" ]]; then
        rm -f -- "$candidate"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

source_dir="$scratch/src"
build_dir="$scratch/build"
git init -q "$source_dir"
git -C "$source_dir" fetch --quiet --depth 1 "$url" "$revision"
git -C "$source_dir" -c advice.detachedHead=false checkout --quiet --detach FETCH_HEAD
[[ $(git -C "$source_dir" rev-parse HEAD) == "$revision" ]] || ssd_error 'Unexpected audio.cpp revision.'

/bin/bash "$source_dir/scripts/build_metal.sh" --deployment-build --build-type Release \
    --archs arm64 --deployment-target 15.0 --model-set custom --models "$families" \
    --build-dir "$build_dir" --target audiocpp_cli --jobs 2

candidate=$(mktemp "$STUDIOHUB_SSD_ROOT/bin/.audio-cli.XXXXXXXX")
install -m 755 "$build_dir/bin/audiocpp_cli" "$candidate"
[[ $(lipo -archs "$candidate") == arm64 ]] || ssd_error 'The built audio-cli is not arm64.'
"$candidate" --help > "$scratch/help.txt"
"$candidate" --list-loaders --json > "$scratch/loaders.json"
"$candidate" --list-devices --json > "$scratch/devices.json"
"$python" -B - "$scratch" "$catalog" <<'PY'
import json
import sys
from pathlib import Path

scratch = Path(sys.argv[1])
help_text = (scratch / "help.txt").read_text()
for flag in ("--task", "--family", "--model", "--backend", "--audio", "--out", "--out-format", "--load-progress"):
    if flag not in help_text:
        sys.exit(f"Pinned audio.cpp build is missing {flag}")
loaders = json.loads((scratch / "loaders.json").read_text())
devices = json.loads((scratch / "devices.json").read_text())
models = json.loads(Path(sys.argv[2]).read_text())["models"]
for model in models.values():
    if model["backend"] == "metal":
        tasks = loaders["loaders"].get(model["family"], {}).get("tasks", {})
        for task in {model["task"], *model.get("operation_tasks", {}).values()}:
            if "offline" not in tasks.get(task, []):
                sys.exit(f"Pinned audio.cpp build is missing {model['family']}/{task}")
if not any(device.get("backend") == "metal" for device in devices["devices"]):
    sys.exit("Pinned audio.cpp build did not find a Metal device")
PY

destination="$STUDIOHUB_SSD_ROOT/bin/audio-cli"
[[ ! -L "$destination" && ! -d "$destination" ]] || ssd_error "Invalid installation path: $destination"
mv -f -- "$candidate" "$destination"
candidate=''
if [[ "$download" == true ]]; then
    "$python" -B -m studio_worker.creative_ai.assets metal "$@"
fi
printf 'StudioHub audio.cpp %s installed at %s\n' "$revision" "$destination"
