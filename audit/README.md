# Audit tool configs and planted bugs

What `docs/AUDIT-SELF-REVIEW.md` needs to be re-run, kept in the repo so it no longer depends on one laptop's WSL workspace.

- `configs/`: `medusa.json`, `echidna.yaml`, `wake.toml` and `myth-solc.json`, as used for the review of `66ef13d` (2026-11-02).
- `mutants-66ef13d/`: the 45 planted bugs of that review, one patch each against `src/MarketplaceV3.sol` at `66ef13d`. The 28 planted bugs for signed listings (2026-11-14) are described in `docs/SIGNED-LISTINGS.md`.
- `TOOL-VERSIONS.txt`: the tool versions that were installed.

The raw tool outputs (about 2 MB) are not in the repo. They are kept at `D:\PFPVault\audit-archive\2026-11-02-marketplace-v3-66ef13d\results\`.

**Not redone on the signed-listing version (`c491f88`):** Medusa, Echidna, Halmos, Mythril and the static tools. Foundry (invariants, fuzz, planted bugs) runs on Windows and is up to date.
