#!/bin/bash
# Shared by setup and the worker. Resolve storage before creating any directories.

ssd_error() {
    printf 'StudioHub: %s\n' "$*" >&2
    return 1
}

ssd_dir() {
    local part path=$STUDIOHUB_SSD_ROOT
    local -a parts
    IFS=/ read -r -a parts <<< "$1"
    for part in "${parts[@]}"; do
        path="$path/$part"
        if [[ -L "$path" ]]; then
            ssd_error "SSD directory cannot be a symlink: $path"
            return 1
        fi
        [[ -d "$path" ]] || mkdir "$path" || return 1
        if [[ $(stat -f %d "$path") != "$ssd_device" ]]; then
            ssd_error "Directory is on a different volume: $path"
            return 1
        fi
    done
}

ssd_export_dir() {
    ssd_dir "$2" || return 1
    export "$1=$STUDIOHUB_SSD_ROOT/$2"
    ssd_env_names+=("$1")
}

ssd_lock_temp_workspace() {
    local lock="$STUDIOHUB_SSD_ROOT/.studiohub-temp.lock"
    if [[ -L "$lock" || ( -e "$lock" && ! -f "$lock" ) ]]; then
        ssd_error "Invalid SSD workspace lock: $lock"
        return 1
    fi
    exec 9>>"$lock" || return 1
    # The lock stays with the open descriptor in this shell after Python exits.
    "$STUDIOHUB_SSD_ROOT/.venv/bin/python" -B -c '
import fcntl, sys
try:
    fcntl.flock(9, fcntl.LOCK_SH | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit("Wait for StudioHub SSD cache cleanup to finish.")
'
}

ssd_prepare() {
    if [[ ${STUDIOHUB_SSD_ROOT:-} != /* ]]; then
        ssd_error 'Set STUDIOHUB_SSD_ROOT to an absolute path on the mounted external SSD.'
        return 1
    fi
    local root disk info mount variable relative
    root=$(cd -P -- "$STUDIOHUB_SSD_ROOT" 2>/dev/null && pwd -P) || {
        ssd_error 'STUDIOHUB_SSD_ROOT does not exist on a mounted volume.'
        return 1
    }
    disk=$(df -P "$root" | awk 'NR == 2 { print $1 }')
    if ! info=$(diskutil info -plist "$disk") ||
        [[ $(plutil -extract Internal raw -o - -- - <<< "$info") != false ]]; then
        ssd_error 'STUDIOHUB_SSD_ROOT must be on a mounted external volume.'
        return 1
    fi
    mount=$(plutil -extract MountPoint raw -o - -- - <<< "$info") || return 1
    if [[ "$root" != "$mount" && "$root" != "$mount"/* ]]; then
        ssd_error 'STUDIOHUB_SSD_ROOT must be inside the reported external mount point.'
        return 1
    fi

    export STUDIOHUB_SSD_ROOT="$root"
    ssd_device=$(stat -f %d "$root") || return 1
    ssd_env_names=(STUDIOHUB_SSD_ROOT)
    while read -r variable relative; do
        ssd_export_dir "$variable" "$relative" || return 1
    done <<'PATHS'
UV_PYTHON_INSTALL_DIR python
UV_PYTHON_BIN_DIR python-bin
UV_CACHE_DIR .cache/uv
UV_TOOL_DIR .local/share/uv/tools
UV_TOOL_BIN_DIR .local/bin
XDG_CACHE_HOME .cache
XDG_CONFIG_HOME .config
XDG_DATA_HOME .local/share
XDG_STATE_HOME .local/state
PIP_CACHE_DIR .cache/pip
PYTHONUSERBASE .local/python
HF_HOME .cache/huggingface
HF_HUB_CACHE .cache/huggingface/hub
HUGGINGFACE_HUB_CACHE .cache/huggingface/hub
HF_XET_CACHE .cache/huggingface/xet
HF_ASSETS_CACHE .cache/huggingface/assets
TORCH_HOME .cache/torch
MPLCONFIGDIR .cache/matplotlib
NUMBA_CACHE_DIR .cache/numba
PYMSS_PLUGINS_DIR .local/share/pymss/plugins
PYMSS_PLUGIN_ENVIRONMENTS_DIR .local/share/pymss/environments
PYMSS_MODEL_DIR models/pymss
AUDIO_SEPARATOR_MODEL_DIR models/mlx-audio-separator
MLX_AUDIO_SEPARATOR_DEMUCS_CACHE_DIR models/mlx-demucs
DEMUCS_MLX_CACHE_DIR models/demucs-mlx
STUDIOHUB_ALLIN1_WEIGHTS_DIR models/all-in-one-mlx
PYMSS_SCRATCH_DIR tmp
TMPDIR tmp
TMP tmp
TEMP tmp
PATHS
    ssd_dir models/custom && ssd_dir .venv || return 1
    export PYMSS_USER_MODELS="$root/.local/share/pymss/user_models.json"
    export PYTHONNOUSERSITE=1 PYTHONDONTWRITEBYTECODE=1 PYMSS_MLX_CACHE_LIMIT_MB=0
    export MLX_AUDIO_SEPARATOR_NO_LEGACY_CACHE=1
    ssd_env_names+=(PYMSS_USER_MODELS PYTHONNOUSERSITE PYTHONDONTWRITEBYTECODE
        PYMSS_MLX_CACHE_LIMIT_MB MLX_AUDIO_SEPARATOR_NO_LEGACY_CACHE)
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    set -euo pipefail
    ssd_prepare
    for variable in "${ssd_env_names[@]}"; do
        printf '%s=%s\0' "$variable" "${!variable}"
    done
fi
