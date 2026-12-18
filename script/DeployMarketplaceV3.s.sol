// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {PentagonMarketplaceV3} from "../src/MarketplaceV3.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/// Deploys MarketplaceV3 behind a TransparentUpgradeableProxy (two transactions: implementation, then
/// proxy). The proxy's deploy runs initialize(): OWNER becomes the marketplace owner AND the ProxyAdmin
/// owner (the only key that can upgrade), the launch collections are allowed and, unless
/// BLOCK_SELF_SERVE=false, creator self-serve is blocked for them. Production deploys use the hardware
/// wallet through deploy/marketplace-v3.html; this script is for forks and testnets.
///   OWNER=0x… TIP_JAR=0x… COLLECTIONS=0xA,0xB forge script script/DeployMarketplaceV3.s.sol --rpc-url <rpc> --broadcast
contract DeployMarketplaceV3 is Script {
    function run() external {
        address owner = vm.envOr("OWNER", address(0xB2e3e82a95f5c4c47E30A5b420Ac4f99d32EF61f));
        address tipJar = vm.envOr("TIP_JAR", address(0xB2e3e82a95f5c4c47E30A5b420Ac4f99d32EF61f));
        uint16 feeBps = uint16(vm.envOr("FEE_BPS", uint256(100)));
        uint16 royaltyBps = uint16(vm.envOr("DEFAULT_ROYALTY_BPS", uint256(50)));
        bool blockSelfServe = vm.envOr("BLOCK_SELF_SERVE", true);
        address[] memory collections = vm.envOr("COLLECTIONS", ",", new address[](0));

        vm.startBroadcast();
        PentagonMarketplaceV3 impl = new PentagonMarketplaceV3();
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(
            address(impl),
            owner,
            abi.encodeCall(PentagonMarketplaceV3.initialize, (owner, tipJar, feeBps, royaltyBps, collections, blockSelfServe))
        );
        vm.stopBroadcast();

        PentagonMarketplaceV3 m = PentagonMarketplaceV3(address(proxy));
        address admin = address(uint160(uint256(vm.load(address(proxy), ERC1967Utils.ADMIN_SLOT))));
        require(m.owner() == owner, "owner not set");
        console2.log("MARKETPLACE (proxy, use this address)", address(m));
        console2.log("implementation", address(impl));
        console2.log("ProxyAdmin (owner = upgrade authority)", admin);
        console2.log("owner", m.owner());
        console2.log("feeBps", m.feeBps());
        console2.log("defaultRoyaltyBps", m.defaultRoyaltyBps());
        console2.log("collections allowed", collections.length);
    }
}
