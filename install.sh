#!/bin/zsh
set -eu

if [[ $# -gt 1 ]]; then
    printf 'Usage: %s [installation-directory]\n' "$0" >&2
    exit 2
fi

project_dir="$(cd "$(dirname "$0")" && pwd)"
source_app="$project_dir/build/MacAssistant.app"
if [[ ! -d "$source_app" ]]; then
    printf '%s\n' 'Run ./build.sh to build Mac Assistant first.' >&2
    exit 1
fi
/usr/bin/codesign --verify --strict "$source_app"

applications_dir="$(cd -- "${1:-/Applications}" && pwd -P)"
destination="$applications_dir/MacAssistant.app"
staging="$applications_dir/.MacAssistant-install"
previous="$staging/Previous.app"
installed=false

if ! /bin/mkdir "$staging"; then
    printf '%s\n' "Couldn't prepare installation in $applications_dir." >&2
    exit 1
fi

cleanup() {
    if [[ -d "$previous" && "$installed" == false ]]; then
        if [[ -e "$destination" || -L "$destination" ]] || ! /bin/mv "$previous" "$destination"; then
            printf '%s\n' "The previous app is at $previous." >&2
            return
        fi
    fi
    /bin/rm -rf "$staging"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ -L "$destination" ]]; then
    printf '%s\n' "An unrelated item already exists at $destination." >&2
    exit 1
fi
if [[ -e "$destination" ]]; then
    existing_id="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$destination/Contents/Info.plist" 2>/dev/null || true)"
    if [[ "$existing_id" != "local.macassistant.app" ]]; then
        printf '%s\n' "An unrelated item already exists at $destination." >&2
        exit 1
    fi
fi

incoming="$staging/MacAssistant.app"
/usr/bin/ditto "$source_app" "$incoming"
requirement="$(/usr/bin/codesign --display -r- "$incoming" 2>&1)"
if [[ "$requirement" == *'designated => cdhash '* ]]; then
    /bin/zsh "$project_dir/Support/sign-for-install.sh" "$incoming"
fi
/usr/bin/codesign --verify --strict "$incoming"
if [[ -d "$destination" ]]; then
    /bin/mv "$destination" "$previous"
fi
/bin/mv "$incoming" "$destination"
installed=true
printf 'Installed %s\n' "$destination"
