#!/usr/bin/env bash
# Docs-path lint: every repo-local path referenced in README.md, AGENTS.md or
# docs/*.md must exist, so a renamed or moved file fails the `docs-paths` flake
# check instead of leaving a stale pointer in the docs.
#
# Only paths rooted at this repo's top-level directories (or the tracked root
# files) are checked; the exempt list holds the known exceptions (paths that
# live in another repo's flake input or are planned but do not exist yet).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

# token                reason it is not a repo-local path
# modules/installer.nix the pi5 flake input's installer module, not this repo
# certs/dev             planned dev trust (docs/access-plane.md target shape)
exempt='modules/installer.nix certs/dev'

# Repo-root directories/files the docs may reference as local paths.
pattern='(^|[^A-Za-z0-9_./])((modules|scripts|hosts|tests|docs|secrets|certs|images|checks|\.beads)/[A-Za-z0-9_./-]+|inventory\.nix|flake\.nix|Taskfile\.yml|\.sops\.yaml)'

fail=0
for doc in README.md AGENTS.md docs/*.md; do
  # Normalize each match: drop the one-character boundary before the path and
  # the trailing sentence punctuation the greedy character class picks up.
  while IFS= read -r path; do
    path="$(sed -E 's/^[^A-Za-z0-9_.]//; s/[\/.]+$//' <<<"$path")"
    case " $exempt " in
      *" $path "*) continue ;;
    esac
    if [ ! -e "$path" ]; then
      echo "FAIL: $doc references a missing repo path: $path" >&2
      fail=1
    fi
  done < <(grep -oE "$pattern" "$doc" | sed -E 's/^[^A-Za-z0-9_.]//; s/[\/.]+$//')
done

if [ "$fail" -ne 0 ]; then
  echo "docs paths: FAILED" >&2
  exit 1
fi
echo "docs paths: OK"
