# Upstream & Fork Provenance (`swift-ai-sdk`)

- **Repository:** `davidpovarsky/swift-ai-sdk` (Downstream Fork)
- **Upstream Parent:** [`teunlao/swift-ai-sdk`](https://github.com/teunlao/swift-ai-sdk) (default branch: `main`)
- **Fork Default Branch:** `main`
- **Upstream License File:** `LICENSE`
- **Last Provenance Check:** `2026-12-21` (default branch commits behind upstream: `229`)

## Upstream / Downstream Boundaries

1. **Preserve Upstream Code & License Integrity:** Keep original upstream files, copyright headers, and `LICENSE` intact. Avoid restructuring or splitting large upstream files unnecessarily so future upstream merges remain clean.
2. **Isolate iTorah Downstream Additions:** Place fork-specific features, Hebrew/RTL adaptations, shared SDK adapters, and tests in dedicated downstream modules/folders whenever possible.
3. **Catalog & Hygiene Compliance:** Consult [`CODE_ATLAS.md`](CODE_ATLAS.md) and `.github/code-atlas/current/` before structural edits, and never commit agent evidence or logs inside the repository (see [`EVIDENCE_ARCHIVE.md`](EVIDENCE_ARCHIVE.md)).

## Checking & Syncing Upstream Updates

```bash
git remote add upstream https://github.com/teunlao/swift-ai-sdk.git 2>/dev/null || true
git fetch upstream main
git log --oneline HEAD..upstream/main | head -n 30
```

- Automated read-only upstream tracking:
  - Public forks: `davidpovarsky/github-automation` (`.github/workflows/public-upstream-watch.yml` & Issue `#3`)
  - Full fleet (including private repos & security advisories): `davidpovarsky/dependency-watch`
