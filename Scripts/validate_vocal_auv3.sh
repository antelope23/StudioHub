#!/bin/bash
set -euo pipefail

if (( $# > 1 )); then
    printf 'Usage: %s [path/to/StudioHub.app]\n' "${0##*/}" >&2
    exit 2
fi
if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    printf 'Usage: %s [path/to/StudioHub.app]\n' "${0##*/}"
    exit 0
fi
if [[ "$(uname -s)" != Darwin ]]; then
    printf 'Audio Unit validation requires macOS.\n' >&2
    exit 1
fi

if (( $# == 1 )); then
    app="$(cd -- "$1" && pwd -P)"
    extension="$app/Contents/PlugIns/StudioHubVocalStripAU.appex"
    /usr/bin/codesign --verify --strict -R='anchor apple generic' "$extension"
    /usr/bin/pluginkit -a "$extension"

    # Wait for this bundle to become active before validating the component ID.
    registered=0
    for (( attempt = 0; attempt < 20; ++attempt )); do
        if /usr/bin/pluginkit -m -vv -i com.studiohub.app.vocalstripau |
            /usr/bin/awk -v bundle="$extension" '
                /^[[:space:]]*Path = / {
                    sub(/^[[:space:]]*Path = /, "")
                    if ($0 == bundle) found = 1
                }
                END { exit !found }' &&
            /usr/bin/auval -l | /usr/bin/awk '
                $1 == "aufx" && $2 == "STVS" && $3 == "STHB" { found = 1 }
                END { exit !found }'; then
            registered=1
            break
        fi
        sleep 0.5
    done
    if (( !registered )); then
        printf 'Could not locate the supplied Vocal Strip AUv3 in the component registry.\n' >&2
        exit 1
    fi
fi

/usr/bin/auval -strict -v aufx STVS STHB

pluginval="${PLUGINVAL:-$(command -v pluginval || true)}"
if [[ -n "$pluginval" ]]; then
    "$pluginval" --strictness-level 5 'AudioUnit:Effects/aufx,STVS,STHB'
fi
