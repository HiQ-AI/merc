#!/bin/sh
set -eu

main() {
    base=${MERC_RELEASE_BASE_URL:-https://download.hiq.earth/cli/merc/latest}
    bin=$HOME/.local/bin
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    curl -fsSL "$base/checksums.txt" -o "$tmp/checksums.txt"
    archive=$(awk '$2 ~ /^merc-v[0-9]+\.[0-9]+\.[0-9]+\.tar\.gz$/ {print $2; exit}' "$tmp/checksums.txt")
    [ -n "$archive" ] || { printf 'Missing Merc archive checksum\n' >&2; exit 1; }
    curl -fsSL "$base/$archive" -o "$tmp/$archive"
    (
        cd "$tmp"
        awk -v name="$archive" '$2 == name {print $1 "  " name}' checksums.txt > archive.sha256
        if command -v sha256sum >/dev/null; then
            sha256sum -c archive.sha256
        else
            shasum -a 256 -c archive.sha256
        fi
        tar -xzf "$archive" merc skills/merc
    )
    mkdir -p "$bin/skills/merc"
    install -m 0755 "$tmp/merc" "$bin/merc"
    install -m 0644 "$tmp/skills/merc/SKILL.md" "$bin/skills/merc/SKILL.md"
    if [ -d "$tmp/skills/merc/references" ]; then
        mkdir -p "$bin/skills/merc/references"
        for ref in "$tmp/skills/merc/references"/*.md; do
            [ -f "$ref" ] || continue
            install -m 0644 "$ref" "$bin/skills/merc/references/$(basename "$ref")"
        done
    fi
    "$bin/merc" skill install
    missing=''
    for dep in tmux jq uuidgen; do
        command -v "$dep" >/dev/null || missing="$missing $dep"
    done
    if [ -n "$missing" ]; then
        printf 'Missing:%s. macOS: brew install tmux jq (uuidgen is built in); Debian/Ubuntu: sudo apt install tmux jq uuid-runtime\n' "$missing" >&2
    fi
    printf 'Installed merc in %s. Add it to PATH and run merc help.\n' "$bin"
}
main
