#!/bin/bash
set -euo pipefail
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
export HOME="$root/home" MERC_RELEASE_BASE_URL="file://$root"
unset CLAUDE_CONFIG_DIR VERSION
[[ $(./merc version) == dev ]]
archive=merc-v1.2.3.tar.gz
tar -czf "$root/$archive" merc skills/merc
(cd "$root" && shasum -a 256 "$archive" > checksums.txt)
sh install.sh
cli="$HOME/.local/bin/merc"
cmp skills/merc/SKILL.md "$HOME/.claude/skills/merc/SKILL.md"
for ref in claude-native.md detached-engines.md controller-bus.md; do
    cmp "skills/merc/references/$ref" "$HOME/.claude/skills/merc/references/$ref"
done
"$cli" skill install "$root/custom skill"
printf 'custom' > "$root/custom skill/SKILL.md"
"$cli" skill install "$root/custom skill"
[[ $(<"$root/custom skill/SKILL.md") == custom ]]
"$cli" skill install --force "$root/custom skill"
cmp skills/merc/SKILL.md "$root/custom skill/SKILL.md"
cmp skills/merc/references/controller-bus.md "$root/custom skill/references/controller-bus.md"
printf 'tampered' >> "$root/$archive"
if sh install.sh; then
    printf 'Installer accepted a modified archive\n' >&2
    exit 1
fi
