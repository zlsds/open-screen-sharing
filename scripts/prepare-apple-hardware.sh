#!/bin/bash
# Adapted from Orbit's Tools/prepare-icons.sh (MIT, see Resources/Orbit-LICENSE.txt).
# Render the build Mac's available artwork into the app bundle only.
set -euo pipefail
case "${PLATFORM_NAME:-iphoneos}" in
    iphoneos|iphonesimulator|macosx) ;;
    *) exit 0 ;;
esac

destination="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}/MacIcons"
types=/System/Library/CoreServices/CoreTypes.bundle/Contents
mkdir -p "$destination"
shopt -s nullglob

render() {
    local output="$destination/$1.png" model file
    shift
    for model in "$@"; do
        for file in "$types/Resources/com.apple.$model.icns" \
                    "$types"/Library/CoreTypes-*.bundle/Contents/Resources/"com.apple.$model.icns"; do
            [[ -r "$file" ]] || continue
            if [[ -s "$output" && "$output" -nt "$file" && "$output" -nt "$0" ]]; then
                return 0
            fi
            if /usr/bin/sips -s format png -Z 768 "$file" --out "$output" >/dev/null; then
                return 0
            fi
        done
    done
    # A missing model falls back to the SF Symbol, even in incremental builds.
    /bin/rm -f "$output"
}

render mini macmini-2024 macmini-2020
render studio macstudio
render book macbookpro-14-late-2023-2-space-black macbookpro-14-2021-space-gray
render imac imac-2024-blue imac-2021-blue
render tower macpro-2019
render cylinder macpro-cylinder
render classic macpro
