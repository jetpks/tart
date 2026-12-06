# Vendored pi model catalogue

This directory carries the provider model-catalogue data vendored from the
[pi](https://github.com/earendil-works/pi) repository
(`packages/ai/src/providers/data/`), used by tart as a local, offline
metadata baseline: gap-fill facts for model entries the user references but
does not fully declare, and enrichment for live `/v1/models` listings.

- **Source:** pi — `packages/ai/src/providers/data/*.json`, generated in a pi
  checkout from the published typed catalogue
  (<https://pi.dev/api/models?types=chat,image,classifier>)
- **License:** MIT — `Copyright (c) 2025 Mario Zechner`
  (<https://github.com/earendil-works/pi/blob/main/LICENSE>). The data is
  published by the public pi repository (`packages/ai/src/providers/data`,
  hydrated from pi.dev at build time; the `.json` shards themselves have
  never been committed in-tree), so the verbatim vendoring is license-clean;
  the licence text is reproduced at the link above.
- **Provenance:** `.manifest.json` is tart's OWN manifest over exactly the
  vendored `*.json` files (per-file sha256, the source clone's HEAD sha as
  the `revision`, plus `catalogRevision` — the pi.dev catalogue revision
  whose bytes were hydrated — when the operator supplied it). pi's own
  `.manifest.json` is deliberately not copied. The data files themselves
  are byte-verbatim copies — never pruned or rewritten.

## Refresh

The `data/` shards are a BUILD ARTIFACT in pi: they are absent from a fresh
checkout and are hydrated from the published catalogue, so `PI_REPO` must
point at a checkout whose `packages/ai/src/providers/data/` has been
hydrated. The whole refresh is three steps (the pi checkout stays pinned and
untouched — use a git worktree):

```sh
# 1. a pi checkout at the tag you want, as a worktree under the space's build/
git -C repos/pi worktree add ../../build/pi-catalog-vX -b catalog-vX vX

# 2. hydrate its data dir from the published catalogue (this is pi's own
#    offline hydrator; it only reads the JSON you give it — the curl is the
#    one network step, and the operator's, never tart's)
curl -fsS "https://pi.dev/api/models?types=chat,image,classifier" -o tmp/models.all.json
node build/pi-catalog-vX/packages/ai/scripts/hydrate-model-catalog.ts tmp/models.all.json

# 3. vendor it into tart
PI_REPO=$PWD/build/pi-catalog-vX \
  PI_CATALOG_REVISION=<x-pi-model-catalog-revision response header> \
  bundle exec rake models:vendor:refresh
# default PI_REPO is `../pi` beside the tart root
```

Prefer the catalogue revision pinned by the tag you vendored
(`nix/model-catalog.json` in the pi checkout,
`https://pi.dev/api/models/revisions/<revision>?types=chat,image,classifier`)
when the pinned revision already carries the models you need; the LIVE
catalogue is generated from pi `main` and therefore runs ahead of every
released tag. `catalogRevision` in the manifest records which one was used.

## The local-clone-only law

The refresh task reads a LOCAL pi checkout only and never touches the
network — no fetching from pi.dev at boot, on demand, or during the refresh.
The catalogue updates only when an operator re-runs the rake task against a
hydrated checkout; the vendored tier itself reads these local files and
nothing else.

## Refresh log

- **2026-10-17** — pi v1.1.0 (`abe508e1b`), the baseline vendoring.
- **2026-12-06** — pi v1.8.0 checkout (`867444aa6`) hydrated from the live
  catalogue `sha256-0b9f0a938191b131a041eb98f9b1b03406c8d5de652239e63e51b0f3d6ebbccf`
  (last-modified 2026-12-04). Adds `qwen-token-plan-individual-cn`; +449 /
  −321 model entries across the 42 existing providers. Three of the four
  models this refresh was commissioned for (`deepseek-v4.1-flash-1017`,
  `glm-5.4`, `thinkingmachines/inkling-2-small`) were already in the
  v1.8.0-pinned revision; `alibaba/qwen4-35b-a3b` (vercel-ai-gateway) and
  nvidia's `thinkingmachines/inkling-2-small` exist only in the live
  catalogue — hence the live revision above.
  Note for users pinned to an older endpoint: provider `baseUrl`s moved for
  `opencode` / `opencode-go` (`opencode.ai/zen*` → `opencode.ai/inference*`),
  the `qwen-token-plan*` domains (`token-plan.*.maas.aliyuncs.com` →
  `token-plan.maas.*`), and `kimi-coding` (now `…/coding/v1`). The
  vendored fill matches on the block's `baseUrl`, so a models.json block
  still declaring the old endpoint matches nothing (unchanged pre-existing
  behavior: no bare-id fallback).
