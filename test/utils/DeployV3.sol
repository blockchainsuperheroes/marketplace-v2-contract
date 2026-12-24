// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PentagonMarketplaceV3} from "../../src/MarketplaceV3.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

/// Deploys MarketplaceV3 the way production does: implementation + TransparentUpgradeableProxy,
/// initialized in the proxy's own deploy, with `owner_` owning both the marketplace and the ProxyAdmin.
function deployV3(address owner_, address tipJar_, uint16 feeBps_, uint16 royaltyBps_) returns (PentagonMarketplaceV3) {
    PentagonMarketplaceV3 impl = new PentagonMarketplaceV3();
    return deployV3Proxy(address(impl), owner_, tipJar_, feeBps_, royaltyBps_, new address[](0), false);
}

function deployV3Proxy(
    address impl,
    address owner_,
    address tipJar_,
    uint16 feeBps_,
    uint16 royaltyBps_,
    address[] memory collections,
    bool blockSelfServe
) returns (PentagonMarketplaceV3) {
    TransparentUpgradeableProxy p = new TransparentUpgradeableProxy(
        impl,
        owner_,
        abi.encodeCall(PentagonMarketplaceV3.initialize, (owner_, tipJar_, feeBps_, royaltyBps_, collections, blockSelfServe))
    );
    return PentagonMarketplaceV3(payable(address(p)));
}
