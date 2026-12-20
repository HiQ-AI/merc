#!/bin/bash
set -euo pipefail
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
export HOME="$root/home" MERC_RELEASE_BASE_URL="file://$root"
unset CLAUDE_CONFIG_DIR VERSION
[[ $(./merc version) == dev ]]
archive=merc-v1.2.3.tar.gz
tar -czf "$root/$archive" merc skills/merc/SKILL.md
(cd "$root" && shasum -a 256 "$archive" > checksums.txt)
sh install.sh
cli="$HOME/.local/bin/merc"
cmp skills/merc/SKILL.md "$HOME/.claude/skills/merc/SKILL.md"
"$cli" skill install "$root/custom skill"
printf 'custom' > "$root/custom skill/SKILL.md"
"$cli" skill install "$root/custom skill"
[[ $(<"$root/custom skill/SKILL.md") == custom ]]
printf 'tampered' >> "$root/$archive"
if sh install.sh; then
    printf 'Installer accepted a modified archive\n' >&2
    exit 1
fi
