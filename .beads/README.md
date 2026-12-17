# Beads — issue tracking in this repo

Issue tracking uses [bd](https://github.com/steveyegge/beads), initialized under
`.beads/`. Workflow commands live in the root `AGENTS.md` ("Issue tracking");
this file explains the sync model, which differs from beads' default.

## Sync model: the GitHub Dolt remote is the backend

- The Dolt remote `origin` is this same GitHub repo
  (`git+https://github.com/esselius/nix-homelab-hosts`). `bd dolt
  push/pull` — or `bd sync`, which wraps pull + conflict check + push — moves
  issue history over the git transport. GitHub is both the issue backend and
  the backup; nothing issue-related needs to be tracked in git itself.
- `.beads/issues.jsonl` is **retired**: no longer auto-exported and no longer
  tracked. It is kept out of the tree by `.beads/.gitignore`.
- A fresh clone runs `bd bootstrap` to re-clone the database from the remote
  (not `bd init --from-jsonl` — there is no snapshot to import anymore).
- History divergence ("no common ancestor") only happens if a local database
  is ever rebuilt outside the remote lineage. If it does, the tracked git
  history has the last JSONL exports; resolve deliberately with
  `bd dolt push --force` only after comparing content.
- `bd` mutating commands may print a "repair" banner suggesting
  `bd dolt remote add origin … && bd dolt push`. Ignore it — the remote is
  already configured and the banner is the tool's default advice.

## Daily commands

```bash
bd ready            # issues ready to work (no open blockers)
bd create --title="…" --description="…"   # new issue
bd update <id> --claim                    # claim work
bd close <id> --reason="…"
bd prime            # full workflow + session context
bd lint / bd stale  # hygiene checks
```

## Git hooks

`.beads/hooks/` holds the versioned hook shims (pre-commit, post-merge,
post-checkout, pre-push, prepare-commit-msg). They are not installed by a
fresh clone — run `bd hooks install` once per machine so the snapshot stays
fresh automatically.
