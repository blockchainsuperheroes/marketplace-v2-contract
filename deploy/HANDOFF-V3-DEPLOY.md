# MarketplaceV3 (Ethereum): deploy handoff for the backend desktop session

Prepared by the cloud CI/CD session. **Nothing has been deployed to any live network.**
The deploy is signed by the admin hardware wallet, from this page, on the desktop.

## What is ready
- `src/MarketplaceV3.sol` sits behind a TransparentUpgradeableProxy (OZ v5).
  - The proxy creates a ProxyAdmin owned by the hardware wallet.
  - That same wallet is the market owner (Ownable2Step) and the only one who can upgrade.
  - Storage is append-only for future versions.
- `deploy/marketplace-v3.html` is a self-contained page (no external scripts).
  - Connect the hardware wallet, then:
    1. deploy the implementation;
    2. deploy the proxy, with initialize run in the same transaction;
    3. read the result back.
  - It prints the JSON for the frontend: marketplace, implementation, proxyAdmin, owner, deployBlock.
  - The bytecode comes from commit a528731. Rebuild with `FORGE_OUT=out python3 tools/build_deploy_page.py`.
- Defaults:
  - buyer fee 1% (100 bps), which goes to the per-collection floor fund; default royalty 0.5%;
  - tip jar 0xB2e3e82a95f5c4c47E30A5b420Ac4f99d32EF61f;
  - all collections in `docs/LAUNCH-COLLECTIONS-ETH.md` allowed;
  - creator self-serve royalty blocked (this closes F-6).
- Gas: about 3.6M (implementation) plus 2.1M (proxy and init), roughly 5.7M in total.

## Checks run (cloud)
- `forge test`: 83 pass (57 unit, 6 invariant, 20 fuzz).
  - This includes a no-op-transfer collection test: the buy reverts and no money moves.
  - It also includes proxy init-once, upgrade-only-by-admin and state-survives-upgrade tests.
- Browser rehearsal of this page against anvil: the read-back showed:
  - owner = signer; ProxyAdmin owner = signer;
  - 30/30 collections allowed and 30/30 blocked;
  - fee 100, royalty 50.
- Mainnet fork (block 26,658,124), real Killer GF #1 listed at 1 ETH:
  - A buy paying 1 ETH reverted (InsufficientPayment), and the NFT stayed with the seller.
  - A buy paying 1.01 ETH moved the NFT to the buyer and paid the seller 0.995 ETH.
  - The floor fund got 0.01 and the royalty fund got 0.005.

## Steps (desktop session, nftprof present)
1. Rehearse on Sepolia (the page's network switch), using the same wallet.
2. Run it on Ethereum mainnet. Keep the JSON the page prints.
3. Verify both contracts on Etherscan (the proxy shows as a proxy of the implementation).
4. Send the JSON to the frontend session. It goes in `lib/marketV3.ts` (V3_ADDRESS[1], V3_DEPLOY_BLOCK[1]) in PR #4.
5. Keeper: call `clearStale` periodically. See docs/DEPLOY-V3.md.
6. Before any public third-party launch, get an external audit (docs/DEPLOY-V3.md).
