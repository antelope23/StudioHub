#!/bin/bash
set -euo pipefail

script_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$script_dir/ssd_env.sh"

python_only=false
case "${1:-}" in
    '') ;;
    --python-only) python_only=true ;;
    *) ssd_error 'Usage: Scripts/setup_v3_deps.sh [--python-only]' ;;
esac
[[ $# -le 1 ]] || ssd_error 'Usage: Scripts/setup_v3_deps.sh [--python-only]'

ssd_prepare
"$script_dir/setup_ssd_env.sh" --v3
if [[ "$python_only" == true ]]; then
    exit 0
fi

ssd_lock_temp_workspace
ssd_dir bin
ssd_dir .cache/swiftpm
ssd_dir .cache/swiftpm-config
ssd_dir .cache/swiftpm-security
ssd_dir tmp/studio-v3-swift
ssd_export_dir CLANG_MODULE_CACHE_PATH .cache/clang-modules
export xcrun_nocache=1

build=(swift build --package-path "$script_dir/../Packages/StudioVocalDSP"
    --scratch-path "$STUDIOHUB_SSD_ROOT/tmp/studio-v3-swift"
    --cache-path "$STUDIOHUB_SSD_ROOT/.cache/swiftpm"
    --config-path "$STUDIOHUB_SSD_ROOT/.cache/swiftpm-config"
    --security-path "$STUDIOHUB_SSD_ROOT/.cache/swiftpm-security"
    --configuration release --jobs 2)
staging=$(mktemp -d "$STUDIOHUB_SSD_ROOT/bin/.studio-v3.XXXXXXXX")
trap 'rm -rf -- "$staging"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
products=(studio-stretch-cli studio-preset-render-cli)
for product in "${products[@]}"; do
    "${build[@]}" --product "$product"
    binaries=$("${build[@]}" --product "$product" --show-bin-path)
    install -m 755 "$binaries/$product" "$staging/$product"
    [[ $(lipo -archs "$staging/$product") == arm64 ]] || ssd_error "$product must be native arm64."
    destination="$STUDIOHUB_SSD_ROOT/bin/$product"
    [[ ! -L "$destination" && ! -d "$destination" ]] || ssd_error "Invalid installation path: $destination"
done
for product in "${products[@]}"; do
    mv -f -- "$staging/$product" "$STUDIOHUB_SSD_ROOT/bin/$product"
done
printf 'StudioHub Release 3 CLIs installed at %s\n' "$STUDIOHUB_SSD_ROOT/bin"
