#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MAGPIE_SKILLS_DIR="${MAGPIE_SKILLS_DIR:-$HOME/.config/magpie/library/skills}"
DEFAULT_AGENTS="${MAGPIE_SKILL_AGENTS:-agy,antigravity,claude,codex}"

if [[ ! -d "$MAGPIE_SKILLS_DIR" ]]; then
  echo "Magpie skills library not found: $MAGPIE_SKILLS_DIR" >&2
  exit 1
fi

for skill_dir in "$REPO_ROOT"/skills/*; do
  [[ -d "$skill_dir" ]] || continue
  skill_name="$(basename "$skill_dir")"
  target="$MAGPIE_SKILLS_DIR/$skill_name"
  rm -rf "$target"
  cp -R "$skill_dir" "$target"
  magpie library skill agents "$skill_name" "$DEFAULT_AGENTS" >/dev/null
  echo "staged: $skill_name -> $DEFAULT_AGENTS"
done

magpie library sync
