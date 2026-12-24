"""Builds deploy/marketplace-v3.html from the forge build in out/ (run `forge build` first).

The page deploys MarketplaceV3 behind a TransparentUpgradeableProxy from a browser wallet (a hardware
wallet through MetaMask / Rabby / Frame): 1) the implementation, 2) the proxy, whose deploy runs
initialize(). Nothing here holds a key; the page only asks the connected wallet to sign.
Usage: forge build --out /tmp/out-v3 && FORGE_OUT=/tmp/out-v3 python3 -I tools/build_deploy_page.py
"""
import hashlib, json, os, pathlib, re, subprocess, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT = pathlib.Path(os.environ.get("FORGE_OUT", ROOT / "out"))
impl = json.loads((OUT / "MarketplaceV3.sol/PentagonMarketplaceV3.json").read_text())
proxy = json.loads((OUT / "TransparentUpgradeableProxy.sol/TransparentUpgradeableProxy.json").read_text())
IMPL = impl["bytecode"]["object"]
PROXY = proxy["bytecode"]["object"]
assert IMPL.startswith("0x") and PROXY.startswith("0x")

doc = (ROOT / "docs/LAUNCH-COLLECTIONS-ETH.md").read_text()
block = re.search(r"## COLLECTIONS for the deploy script\s*```\s*([^`]+)```", doc).group(1)
cols = [c.strip() for c in block.replace("\n", "").split(",") if c.strip()]
assert all(re.fullmatch(r"0x[0-9a-fA-F]{40}", c) for c in cols), cols

try:
    commit = subprocess.check_output(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"], text=True).strip()
except Exception:
    commit = "unknown"
sha = lambda h: hashlib.sha256(bytes.fromhex(h[2:])).hexdigest()[:16]

tpl = (ROOT / "tools/deploy_page_template.html").read_text()
out = (tpl.replace("__IMPL_BYTECODE__", IMPL)
          .replace("__PROXY_BYTECODE__", PROXY)
          .replace("__COLLECTIONS__", "\n".join(cols))
          .replace("__COMMIT__", commit)
          .replace("__IMPL_SHA__", sha(IMPL))
          .replace("__PROXY_SHA__", sha(PROXY))
          .replace("__N_COLLECTIONS__", str(len(cols))))
dest = ROOT / "deploy/marketplace-v3.html"
dest.parent.mkdir(exist_ok=True)
dest.write_text(out)
print(dest, len(out), "bytes;", len(cols), "collections; impl sha256", sha(IMPL), "proxy sha256", sha(PROXY), "commit", commit)
