#!/bin/bash
set -euo pipefail

if (( $# > 1 )) || [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    printf 'Usage: %s [path/to/StudioHub.app]\n' "${0##*/}"
    if (( $# > 1 )); then exit 2; fi
    exit 0
fi

if [[ "$(uname -s)" != Darwin ]]; then
    printf 'Audio Unit validation requires macOS.\n' >&2
    exit 1
fi

if (( $# == 1 )); then
    app="$(cd -- "$1" && pwd -P)"
    extension="$app/Contents/PlugIns/StudioHubMeterAU.appex"
    /usr/bin/codesign --verify --strict "$extension"
fi

# These are the Audio Component Registrar's per-user cache files.
cache="$HOME/Library/Caches/AudioUnitCache"
rm -f -- "$cache/com.apple.audiounits.cache" "$cache/com.apple.audiounits.sandboxed.cache"

if (( $# == 1 )); then
    /usr/bin/pluginkit -a "$extension"
fi

# PlugInKit registration can take a moment after a new build.
for (( attempt = 0; attempt < 10; ++attempt )); do
    if /usr/bin/auval -l | awk '$1 == "aufx" && $2 == "STHM" && $3 == "STHB" { found = 1 }
                              END { exit !found }'; then
        break
    fi
    sleep 0.5
done

/usr/bin/auval -strict -v aufx STHM STHB

pluginval="${PLUGINVAL:-$(command -v pluginval || true)}"
if [[ -z "$pluginval" ]]; then
    for executable in /Applications/pluginval.app/Contents/MacOS/pluginval \
                      "$HOME/Applications/pluginval.app/Contents/MacOS/pluginval"; do
        if [[ -x "$executable" ]]; then
            pluginval="$executable"
            break
        fi
    done
fi

if [[ -n "$pluginval" ]]; then
    "$pluginval" --strictness-level 5 'AudioUnit:Effects/aufx,STHM,STHB'
else
    printf 'pluginval not found. Skipping the optional level-5 check.\n'
fi
