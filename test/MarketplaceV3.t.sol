// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {PentagonMarketplaceV3} from "../src/MarketplaceV3.sol";
import {deployV3, deployV3Proxy} from "./utils/DeployV3.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

contract MockNFT is ERC721 {
    constructor(string memory n) ERC721(n, n) {}
    function mint(address to, uint256 id) external { _mint(to, id); }
}

contract OwnedNFT is ERC721 {
    address public owner;
    constructor(address o) ERC721("O", "O") { owner = o; }
    function mint(address to, uint256 id) external { _mint(to, id); }
    function setOwner(address o) external { owner = o; }
}

/// A collection whose transfer can be switched to a silent no-op (a hostile or broken upgradeable
/// contract): transferFrom returns without moving the token.
contract NoOpTransferNFT is MockNFT {
    bool public broken;
    constructor() MockNFT("X") {}
    function setBroken(bool v) external { broken = v; }
    function transferFrom(address from, address to, uint256 id) public override {
        if (broken) return;
        super.transferFrom(from, to, id);
    }
}

/// A seller wallet that rejects payments until told to accept them (e.g. a smart wallet with no receive()).
contract PickySeller {
    bool public accept;
    function setAccept(bool a) external { accept = a; }
    function approve(ERC721 nft, address op) external { nft.setApprovalForAll(op, true); }
    function list(PentagonMarketplaceV3 m, address c, uint256 id, uint256 price) external {
        uint256[] memory ids = new uint256[](1);
        uint256[] memory prices = new uint256[](1);
        ids[0] = id;
        prices[0] = price;
        m.list(c, ids, prices, block.timestamp + 1 days);
    }
    function withdraw(PentagonMarketplaceV3 m) external { m.withdraw(); }
    receive() external payable { require(accept, "no"); }
}

/// A later version for the upgrade test: same storage, one new function.
contract PentagonMarketplaceV3b is PentagonMarketplaceV3 {
    function version() external pure returns (uint256) { return 2; }
}

contract MarketplaceV3Test is Test {
    PentagonMarketplaceV3 m;
    MockNFT a;
    MockNFT b;
    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address buyer = makeAddr("buyer");
    address creator = makeAddr("creator");

    function setUp() public {
        m = deployV3(owner, treasury, 250, 250);
        a = new MockNFT("A");
        b = new MockNFT("B");
        vm.startPrank(owner);
        m.setCollectionAllowed(address(a), true);
        m.setCollectionAllowed(address(b), true);
        vm.stopPrank();
        for (uint256 i = 1; i <= 5; ++i) a.mint(alice, i);
        b.mint(bob, 1);
        b.mint(bob, 2);
        vm.prank(alice);
        a.setApprovalForAll(address(m), true);
        vm.prank(bob);
        b.setApprovalForAll(address(m), true);
        vm.deal(buyer, 100 ether);
    }

    // ───────── helpers ─────────

    function _list(address seller, MockNFT nft, uint256 id, uint256 price) internal {
        uint256[] memory ids = new uint256[](1);
        uint256[] memory prices = new uint256[](1);
        ids[0] = id;
        prices[0] = price;
        vm.prank(seller);
        m.list(address(nft), ids, prices, block.timestamp + 30 days);
    }

    function _buy(address who, MockNFT nft, uint256 id, uint256 maxPrice, uint256 value) internal {
        PentagonMarketplaceV3.BuyItem[] memory items = new PentagonMarketplaceV3.BuyItem[](1);
        items[0] = PentagonMarketplaceV3.BuyItem(address(nft), id, maxPrice);
        vm.prank(who);
        m.buy{value: value}(items, 0);
    }

    function _ids(uint256 x) internal pure returns (uint256[] memory r) {
        r = new uint256[](1);
        r[0] = x;
    }

    function _leaf(uint256 id) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(id))));
    }

    function _hashPair(bytes32 x, bytes32 y) internal pure returns (bytes32) {
        return x < y ? keccak256(abi.encode(x, y)) : keccak256(abi.encode(y, x));
    }

    // ───────── listings ─────────

    function test_buy_paysSellerFeeAndDefaultRoyaltyToFloorFund() public {
        _list(alice, a, 1, 1 ether);
        _buy(buyer, a, 1, 1 ether, 1.2 ether); // overpay 0.175, refunded

        assertEq(a.ownerOf(1), buyer);
        assertEq(alice.balance, 0.975 ether); // price − 2.5% royalty; seller pays no fee
        assertEq(treasury.balance, 0); // nothing to us
        assertEq(m.floorFundOf(address(a)), 0.025 ether); // 2.5% fee → floor fund
        assertEq(m.royaltyFundOf(address(a)), 0.025 ether); // 2.5% unregistered royalty → royalty fund
        assertEq(buyer.balance, 100 ether - 1.025 ether);
        (address seller,,,,,) = m.listings(address(a), 1);
        assertEq(seller, address(0));
    }

    function test_buy_revertsWhenListingDearerThanBuyerSaw() public {
        _list(alice, a, 1, 1 ether);
        _list(alice, a, 1, 5 ether); // front-run re-price
        vm.expectRevert(PentagonMarketplaceV3.PriceAboveMax.selector);
        _buy(buyer, a, 1, 1 ether, 6 ether);
    }

    function test_buy_revertsWhenUnderpaid() public {
        _list(alice, a, 1, 1 ether);
        vm.expectRevert(PentagonMarketplaceV3.InsufficientPayment.selector);
        _buy(buyer, a, 1, 1 ether, 1 ether); // fee not included
    }

    function test_buyMany_oneTransaction() public {
        _list(alice, a, 1, 1 ether);
        _list(alice, a, 2, 2 ether);
        PentagonMarketplaceV3.BuyItem[] memory items = new PentagonMarketplaceV3.BuyItem[](2);
        items[0] = PentagonMarketplaceV3.BuyItem(address(a), 1, 1 ether);
        items[1] = PentagonMarketplaceV3.BuyItem(address(a), 2, 2 ether);
        vm.prank(buyer);
        m.buy{value: 3.075 ether}(items, 0);
        assertEq(a.ownerOf(1), buyer);
        assertEq(a.ownerOf(2), buyer);
        assertEq(m.floorFundOf(address(a)), 0.075 ether); // fees
        assertEq(m.royaltyFundOf(address(a)), 0.075 ether); // royalties
    }

    function test_zombieListing_isClearedAndCannotComeBack() public {
        _list(alice, a, 1, 1 ether);
        vm.prank(alice);
        a.transferFrom(alice, carol, 1); // sold / moved elsewhere
        assertFalse(m.isListingLive(address(a), 1));

        vm.prank(makeAddr("keeper"));
        m.clearStale(address(a), _ids(1));

        vm.prank(carol);
        a.transferFrom(carol, alice, 1); // comes back to alice
        vm.expectRevert(PentagonMarketplaceV3.NotListed.selector);
        _buy(buyer, a, 1, 1 ether, 2 ether);
    }

    function test_clearStale_skipsLiveListings() public {
        _list(alice, a, 1, 1 ether);
        m.clearStale(address(a), _ids(1));
        assertTrue(m.isListingLive(address(a), 1));
    }

    function test_clearStale_removesWhenApprovalRevoked() public {
        _list(alice, a, 1, 1 ether);
        vm.prank(alice);
        a.setApprovalForAll(address(m), false);
        m.clearStale(address(a), _ids(1));
        (address seller,,,,,) = m.listings(address(a), 1);
        assertEq(seller, address(0));
    }

    function test_incrementNonce_cancelsAllListings() public {
        _list(alice, a, 1, 1 ether);
        _list(alice, a, 2, 1 ether);
        vm.prank(alice);
        m.incrementNonce();
        assertFalse(m.isListingLive(address(a), 1));
        vm.expectRevert(PentagonMarketplaceV3.ListingNotLive.selector);
        _buy(buyer, a, 2, 1 ether, 2 ether);
        _list(alice, a, 2, 1 ether); // new listings work again
        _buy(buyer, a, 2, 1 ether, 2 ether);
        assertEq(a.ownerOf(2), buyer);
    }

    function test_listing_mustExpireWithin180Days() public {
        vm.prank(alice);
        vm.expectRevert(PentagonMarketplaceV3.BadExpiry.selector);
        m.list(address(a), _ids(1), _ids(1 ether), block.timestamp + 181 days);
        vm.prank(alice);
        vm.expectRevert(PentagonMarketplaceV3.BadExpiry.selector);
        m.list(address(a), _ids(1), _ids(1 ether), block.timestamp);
    }

    function test_expiredListing_cannotBeBought() public {
        _list(alice, a, 1, 1 ether);
        vm.warp(block.timestamp + 31 days);
        vm.expectRevert(PentagonMarketplaceV3.ListingNotLive.selector);
        _buy(buyer, a, 1, 1 ether, 2 ether);
    }

    function test_list_requiresOwnershipApprovalAndAllowedCollection() public {
        vm.prank(bob);
        vm.expectRevert(PentagonMarketplaceV3.NotTokenOwner.selector);
        m.list(address(a), _ids(1), _ids(1 ether), block.timestamp + 1 days);

        a.mint(carol, 9); // carol never approved the marketplace
        vm.prank(carol);
        vm.expectRevert(PentagonMarketplaceV3.NotApproved.selector);
        m.list(address(a), _ids(9), _ids(1 ether), block.timestamp + 1 days);

        MockNFT c = new MockNFT("C");
        c.mint(alice, 1);
        vm.prank(alice);
        vm.expectRevert(PentagonMarketplaceV3.CollectionNotAllowed.selector);
        m.list(address(c), _ids(1), _ids(1 ether), block.timestamp + 1 days);
    }

    function test_delist_onlySeller() public {
        _list(alice, a, 1, 1 ether);
        vm.prank(bob);
        vm.expectRevert(PentagonMarketplaceV3.NotSeller.selector);
        m.delist(address(a), _ids(1));
        vm.prank(alice);
        m.delist(address(a), _ids(1));
        assertFalse(m.isListingLive(address(a), 1));
    }

    // ───────── fees & royalties ─────────

    function test_feeAndRoyalty_frozenIntoListing() public {
        _list(alice, a, 1, 1 ether);
        vm.startPrank(owner);
        m.setFee(500);
        m.setDefaultRoyalty(1000);
        vm.stopPrank();
        _buy(buyer, a, 1, 1 ether, 1.025 ether); // still 2.5% fee
        assertEq(m.floorFundOf(address(a)), 0.025 ether); // still 2.5% fee
        assertEq(m.royaltyFundOf(address(a)), 0.025 ether); // and 2.5% royalty

        _list(alice, a, 2, 1 ether); // new listing takes the new rates
        _buy(buyer, a, 2, 1 ether, 1.05 ether);
        assertEq(m.floorFundOf(address(a)), 0.075 ether); // + 5% fee
        assertEq(m.royaltyFundOf(address(a)), 0.125 ether); // + 10% royalty
    }

    function test_caps() public {
        vm.startPrank(owner);
        vm.expectRevert(PentagonMarketplaceV3.BpsTooHigh.selector);
        m.setFee(501);
        vm.expectRevert(PentagonMarketplaceV3.BpsTooHigh.selector);
        m.setDefaultRoyalty(1001);
        vm.expectRevert(PentagonMarketplaceV3.BpsTooHigh.selector);
        m.registerRoyalty(address(a), creator, 1001);
        vm.stopPrank();
        address impl = address(new PentagonMarketplaceV3());
        vm.expectRevert(PentagonMarketplaceV3.BpsTooHigh.selector);
        deployV3Proxy(impl, owner, treasury, 501, 250, new address[](0), false);
    }

    function test_registeredCreator_getsRoyalty_andCollectionErc2981IsIgnored() public {
        vm.prank(owner);
        m.registerRoyalty(address(a), creator, 500);
        (address r, uint256 bps, bool registered) = m.royaltyFor(address(a));
        assertEq(r, creator);
        assertEq(bps, 500);
        assertTrue(registered);

        _list(alice, a, 1, 1 ether);
        _buy(buyer, a, 1, 1 ether, 1.025 ether);
        assertEq(creator.balance, 0.05 ether);
        assertEq(m.floorFundOf(address(a)), 0.025 ether); // the fee still goes to the collection
        assertEq(alice.balance, 0.95 ether);

        vm.prank(owner);
        m.registerRoyalty(address(a), address(0), 0); // unregister → back to floor fund at default
        (r, bps, registered) = m.royaltyFor(address(a));
        assertEq(r, address(m)); // held in the contract per collection
        assertEq(bps, 250);
        assertFalse(registered);
    }

    function test_creatorSelfServe_setsOwnRoyalty() public {
        OwnedNFT c = new OwnedNFT(creator);
        vm.prank(owner);
        m.setCollectionAllowed(address(c), true);
        assertEq(m.collectionOwner(address(c)), creator);

        vm.prank(alice); // not the collection's owner()
        vm.expectRevert(PentagonMarketplaceV3.NotCollectionOwner.selector);
        m.registerRoyaltyAsCreator(address(c), alice, 500);

        vm.prank(creator);
        vm.expectRevert(PentagonMarketplaceV3.BpsTooHigh.selector);
        m.registerRoyaltyAsCreator(address(c), creator, 1001);

        vm.prank(creator);
        m.registerRoyaltyAsCreator(address(c), creator, 500);
        (address r, uint256 bps, bool registered) = m.royaltyFor(address(c));
        assertEq(r, creator);
        assertEq(bps, 500);
        assertTrue(registered);

        c.mint(alice, 1);
        vm.prank(alice);
        c.setApprovalForAll(address(m), true);
        _list(alice, MockNFT(address(c)), 1, 1 ether);
        _buy(buyer, MockNFT(address(c)), 1, 1 ether, 1.025 ether);
        assertEq(creator.balance, 0.05 ether);
    }

    function test_creatorSelfServe_ownerCanOverrideAndBlock() public {
        OwnedNFT c = new OwnedNFT(creator);
        vm.prank(creator);
        m.registerRoyaltyAsCreator(address(c), creator, 1000);

        vm.startPrank(owner);
        m.registerRoyalty(address(c), carol, 300); // our override wins
        m.setSelfServeBlocked(address(c), true);
        vm.stopPrank();
        (address r, uint256 bps,) = m.royaltyFor(address(c));
        assertEq(r, carol);
        assertEq(bps, 300);

        vm.prank(creator);
        vm.expectRevert(PentagonMarketplaceV3.SelfServeIsBlocked.selector);
        m.registerRoyaltyAsCreator(address(c), creator, 1000);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        m.setSelfServeBlocked(address(c), false);
    }

    function test_creatorSelfServe_impossibleWithoutOwnerFunction() public {
        // MockNFT has no owner(): nobody can self-register; only our owner can.
        assertEq(m.collectionOwner(address(a)), address(0));
        vm.prank(alice);
        vm.expectRevert(PentagonMarketplaceV3.NotCollectionOwner.selector);
        m.registerRoyaltyAsCreator(address(a), alice, 500);
    }

    function test_adminFunctions_onlyOwner() public {
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        m.setFee(0);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        m.registerRoyalty(address(a), alice, 1000);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        m.setTipJar(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        m.setCollectionAllowed(address(a), false);
        vm.expectRevert(PentagonMarketplaceV3.NotGuardian.selector);
        m.pause();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        m.setGuardian(alice);
        vm.stopPrank();
    }

    function _soldOwnedCollection() internal returns (OwnedNFT c) {
        c = new OwnedNFT(creator);
        vm.prank(owner);
        m.setCollectionAllowed(address(c), true);
        c.mint(alice, 1);
        vm.prank(alice);
        c.setApprovalForAll(address(m), true);
        _list(alice, MockNFT(address(c)), 1, 1 ether);
        _buy(buyer, MockNFT(address(c)), 1, 1 ether, 1.025 ether);
    }

    function test_floorFund_feesHeldPerCollection_onlyOwnerWithdraws_anyWallet() public {
        OwnedNFT c = _soldOwnedCollection();
        assertEq(m.floorFundOf(address(c)), 0.025 ether);
        assertEq(m.royaltyFundOf(address(c)), 0.025 ether);
        assertEq(address(m).balance, 0.05 ether);

        vm.prank(creator); // never the creator, even registered and approved (audit F-14)
        m.registerRoyaltyAsCreator(address(c), creator, 500);
        vm.prank(owner);
        m.setCreatorAllowance(address(c), type(uint256).max);
        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, creator));
        m.withdrawFloorFund(address(c), creator, 0.01 ether);

        vm.startPrank(owner);
        vm.expectRevert(PentagonMarketplaceV3.BadRecipient.selector);
        m.withdrawFloorFund(address(c), address(0), 0.01 ether);
        vm.expectRevert(PentagonMarketplaceV3.AmountTooHigh.selector);
        m.withdrawFloorFund(address(c), owner, 1 ether);
        m.withdrawFloorFund(address(c), carol, 0.02 ether); // e.g. the wallet that buys floor elsewhere
        vm.stopPrank();
        assertEq(carol.balance, 0.02 ether);
        assertEq(m.floorFundOf(address(c)), 0.005 ether);
        assertEq(m.royaltyFundOf(address(c)), 0.025 ether); // untouched
    }

    function test_royaltyFund_ownerWithdraws_toUsOrCollectionOwnerOnly() public {
        OwnedNFT c = _soldOwnedCollection();
        vm.startPrank(owner);
        vm.expectRevert(PentagonMarketplaceV3.BadRecipient.selector);
        m.withdrawRoyaltyFund(address(c), carol, 0.01 ether);
        vm.expectRevert(PentagonMarketplaceV3.AmountTooHigh.selector);
        m.withdrawRoyaltyFund(address(c), owner, 1 ether);
        m.withdrawRoyaltyFund(address(c), owner, 0.01 ether);
        m.withdrawRoyaltyFund(address(c), creator, 0.005 ether); // on the creator's behalf
        vm.stopPrank();
        assertEq(owner.balance, 0.01 ether);
        assertEq(creator.balance, 0.005 ether);
        assertEq(m.royaltyFundOf(address(c)), 0.01 ether);
        assertEq(m.floorFundOf(address(c)), 0.025 ether); // untouched
    }

    function test_royaltyFund_creatorNeedsOurAllowance_evenWhenRegistered() public {
        OwnedNFT c = _soldOwnedCollection();
        vm.prank(creator);
        m.registerRoyaltyAsCreator(address(c), creator, 500);
        vm.prank(creator);
        vm.expectRevert(PentagonMarketplaceV3.NotAllowedToWithdraw.selector);
        m.withdrawRoyaltyFund(address(c), creator, 0.01 ether);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        m.setCreatorAllowance(address(c), 1 ether);

        vm.prank(owner); // agreed purpose: 0.015
        m.setCreatorAllowance(address(c), 0.015 ether);
        vm.startPrank(creator);
        vm.expectRevert(PentagonMarketplaceV3.BadRecipient.selector);
        m.withdrawRoyaltyFund(address(c), carol, 0.01 ether);
        vm.expectRevert(PentagonMarketplaceV3.NotAllowedToWithdraw.selector);
        m.withdrawRoyaltyFund(address(c), creator, 0.02 ether); // over the allowance
        m.withdrawRoyaltyFund(address(c), creator, 0.01 ether);
        m.withdrawRoyaltyFund(address(c), creator, 0.005 ether);
        vm.expectRevert(PentagonMarketplaceV3.NotAllowedToWithdraw.selector);
        m.withdrawRoyaltyFund(address(c), creator, 1); // allowance used up
        vm.stopPrank();
        assertEq(creator.balance, 0.015 ether);
        assertEq(m.creatorAllowance(address(c)), 0);
        assertEq(m.royaltyFundOf(address(c)), 0.01 ether);

        vm.prank(alice); // strangers never
        vm.expectRevert(PentagonMarketplaceV3.NotAllowedToWithdraw.selector);
        m.withdrawRoyaltyFund(address(c), owner, 0);
    }

    function test_royaltyFund_openAllowance_isNotUsedUp() public {
        OwnedNFT c = _soldOwnedCollection();
        vm.prank(owner); // an active creator
        m.setCreatorAllowance(address(c), type(uint256).max);
        vm.startPrank(creator);
        m.withdrawRoyaltyFund(address(c), creator, 0.01 ether);
        m.withdrawRoyaltyFund(address(c), creator, 0.015 ether);
        vm.stopPrank();
        assertEq(m.creatorAllowance(address(c)), type(uint256).max);
        assertEq(m.royaltyFundOf(address(c)), 0);

        vm.prank(owner); // revoked
        m.setCreatorAllowance(address(c), 0);
        assertEq(m.creatorAllowance(address(c)), 0);
    }

    function test_royaltyFund_blockedSelfServe_stopsCreatorWithdrawals() public {
        OwnedNFT c = _soldOwnedCollection();
        vm.startPrank(owner);
        m.setCreatorAllowance(address(c), type(uint256).max);
        m.setSelfServeBlocked(address(c), true);
        vm.stopPrank();
        vm.prank(creator);
        vm.expectRevert(PentagonMarketplaceV3.NotAllowedToWithdraw.selector);
        m.withdrawRoyaltyFund(address(c), creator, 1);
    }

    function test_F15_allowanceStaysWithTheWalletItWasGrantedTo() public {
        OwnedNFT c = _soldOwnedCollection();
        vm.prank(owner);
        m.setCreatorAllowance(address(c), type(uint256).max);
        assertEq(m.creatorAllowanceHolder(address(c)), creator);

        c.setOwner(carol); // the collection changes hands
        vm.prank(carol); // the new owner() inherits nothing
        vm.expectRevert(PentagonMarketplaceV3.NotAllowedToWithdraw.selector);
        m.withdrawRoyaltyFund(address(c), carol, 1);
        vm.prank(creator); // and the old one is no longer owner()
        vm.expectRevert(PentagonMarketplaceV3.NotAllowedToWithdraw.selector);
        m.withdrawRoyaltyFund(address(c), creator, 1);

        vm.prank(owner); // we grant the new owner explicitly
        m.setCreatorAllowance(address(c), 0.01 ether);
        vm.prank(carol);
        m.withdrawRoyaltyFund(address(c), carol, 0.01 ether);
        assertEq(carol.balance, 0.01 ether);

        vm.prank(owner); // no owner() wallet: nothing to grant to
        vm.expectRevert(PentagonMarketplaceV3.NotCollectionOwner.selector);
        m.setCreatorAllowance(address(a), 1 ether);
    }

    function test_F14_creatorWashTrade_stillPaysTheFee() public {
        OwnedNFT c = new OwnedNFT(creator);
        address w = makeAddr("creatorWalletB");
        vm.prank(owner);
        m.setCollectionAllowed(address(c), true);
        vm.prank(creator);
        m.registerRoyaltyAsCreator(address(c), creator, 1000); // royalty back to themselves
        c.mint(creator, 1);
        vm.prank(creator);
        c.setApprovalForAll(address(m), true);
        vm.deal(w, 2 ether);
        _list(creator, MockNFT(address(c)), 1, 1 ether);
        _buy(w, MockNFT(address(c)), 1, 1 ether, 1.025 ether);
        // the group (creator + w) lost exactly the fee; the creator cannot get it back
        assertEq(creator.balance + w.balance, 2 ether - 0.025 ether);
        assertEq(m.floorFundOf(address(c)), 0.025 ether);
        vm.prank(creator);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, creator));
        m.withdrawFloorFund(address(c), creator, 0.025 ether);
    }

    function test_privateSale_onlyNamedBuyer_noFeeNoRoyalty() public {
        vm.prank(alice);
        m.listPrivate(address(a), 1, 1 ether, buyer, block.timestamp + 1 days);
        assertEq(m.privateBuyer(address(a), 1), buyer);

        vm.deal(carol, 5 ether);
        vm.expectRevert(PentagonMarketplaceV3.NotPrivateBuyer.selector);
        _buy(carol, a, 1, 1 ether, 1 ether);

        _buy(buyer, a, 1, 1 ether, 1 ether); // exactly the price: no fee
        assertEq(a.ownerOf(1), buyer);
        assertEq(alice.balance, 1 ether); // no royalty either
        assertEq(m.floorFundOf(address(a)), 0);
        assertEq(m.privateBuyer(address(a), 1), address(0));
    }

    function test_privateSale_publicRelistClearsTheBuyer_andRules() public {
        vm.prank(alice);
        vm.expectRevert(PentagonMarketplaceV3.SelfTrade.selector);
        m.listPrivate(address(a), 1, 1 ether, alice, block.timestamp + 1 days);
        vm.prank(alice);
        vm.expectRevert(PentagonMarketplaceV3.ZeroAddress.selector);
        m.listPrivate(address(a), 1, 1 ether, address(0), block.timestamp + 1 days);
        vm.prank(bob); // not the owner
        vm.expectRevert(PentagonMarketplaceV3.NotTokenOwner.selector);
        m.listPrivate(address(a), 1, 1 ether, buyer, block.timestamp + 1 days);

        vm.prank(alice);
        m.listPrivate(address(a), 1, 1 ether, buyer, block.timestamp + 1 days);
        _list(alice, a, 1, 1 ether); // public relist: anyone may buy, normal fee
        assertEq(m.privateBuyer(address(a), 1), address(0));
        vm.deal(carol, 5 ether);
        _buy(carol, a, 1, 1 ether, 1.025 ether);
        assertEq(a.ownerOf(1), carol);
        assertEq(m.floorFundOf(address(a)), 0.025 ether);
        assertEq(m.royaltyFundOf(address(a)), 0.025 ether);
    }

    function test_tip_goesToTipJar_cappedAt5Percent() public {
        address jar = makeAddr("nftcLiquidity");
        vm.prank(owner);
        m.setTipJar(jar);
        vm.prank(alice);
        m.listPrivate(address(a), 1, 1 ether, buyer, block.timestamp + 1 days);

        PentagonMarketplaceV3.BuyItem[] memory items = new PentagonMarketplaceV3.BuyItem[](1);
        items[0] = PentagonMarketplaceV3.BuyItem(address(a), 1, 1 ether);
        vm.prank(buyer);
        vm.expectRevert(PentagonMarketplaceV3.TipTooHigh.selector);
        m.buy{value: 1.06 ether}(items, 0.06 ether); // over 5% of 1 ETH

        vm.prank(buyer);
        m.buy{value: 1.05 ether}(items, 0.05 ether);
        assertEq(jar.balance, 0.05 ether);
        assertEq(alice.balance, 1 ether); // the seller still gets the full price
        assertEq(m.floorFundOf(address(a)), 0); // a private sale pays no fee

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        m.setTipJar(alice);
    }

    function test_guardian_canPauseButNotUnpause() public {
        address g = makeAddr("guardian");
        vm.prank(owner);
        m.setGuardian(g);
        vm.prank(g);
        m.pause();
        assertTrue(m.paused());
        vm.prank(g);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, g));
        m.unpause();
        vm.prank(owner);
        m.unpause();
        assertFalse(m.paused());
    }

    function test_royalty_loweredAfterListing_sellerPaysTheLowerRate() public {
        OwnedNFT c = new OwnedNFT(creator);
        vm.prank(owner);
        m.setCollectionAllowed(address(c), true);
        vm.prank(creator);
        m.registerRoyaltyAsCreator(address(c), creator, 1000);
        c.mint(alice, 1);
        vm.prank(alice);
        c.setApprovalForAll(address(m), true);
        _list(alice, MockNFT(address(c)), 1, 1 ether); // frozen at 10%

        vm.prank(creator);
        m.registerRoyaltyAsCreator(address(c), address(0), 0); // removed: back to the 2.5% default
        _buy(buyer, MockNFT(address(c)), 1, 1 ether, 1.025 ether);
        assertEq(m.royaltyFundOf(address(c)), 0.025 ether); // not the frozen 10%
        assertEq(m.floorFundOf(address(c)), 0.025 ether);
        assertEq(alice.balance, 0.975 ether);
    }

    function test_disallowedCollection_listingsAreStaleAndClearable() public {
        _list(alice, a, 1, 1 ether);
        vm.prank(owner);
        m.setCollectionAllowed(address(a), false);
        assertFalse(m.isListingLive(address(a), 1));
        m.clearStale(address(a), _ids(1));
        vm.prank(owner);
        m.setCollectionAllowed(address(a), true);
        vm.expectRevert(PentagonMarketplaceV3.NotListed.selector); // old price did not come back
        _buy(buyer, a, 1, 1 ether, 2 ether);
    }

    function test_withdrawFor_paysOnlyThePayee() public {
        PickySeller s = new PickySeller();
        a.mint(address(s), 8);
        s.approve(a, address(m));
        s.list(m, address(a), 8, 1 ether);
        _buy(buyer, a, 8, 1 ether, 1.025 ether);
        assertEq(m.pendingPayouts(address(s)), 0.975 ether);

        s.setAccept(true);
        vm.prank(carol); // anyone can trigger it; the money still goes to the payee
        m.withdrawFor(address(s));
        assertEq(address(s).balance, 0.975 ether);
        assertEq(carol.balance, 0);
    }

    function test_ownership_isTwoStep() public {
        vm.prank(owner);
        m.transferOwnership(alice);
        assertEq(m.owner(), owner);
        vm.prank(alice);
        m.acceptOwnership();
        assertEq(m.owner(), alice);
    }

    // ───────── offers ─────────

    function _offer(uint256 price, uint256 qty, bytes32 root) internal returns (uint256 id) {
        uint256 fee = (price * 250) / 10_000;
        vm.prank(buyer);
        id = m.placeOffer{value: (price + fee) * qty}(address(a), price, qty, block.timestamp + 7 days, root);
    }

    function test_offer_onlyItsOwnCollectionCanFillIt() public {
        uint256 id = _offer(1 ether, 1, bytes32(0));
        // bob holds B #1 but no A tokens: the live V2 bug let him fill an A offer with B #1.
        vm.prank(bob);
        vm.expectRevert();
        m.acceptOffer(id, _ids(1), new bytes32[][](0));
        assertEq(b.ownerOf(1), bob);
        assertEq(a.ownerOf(1), alice);
    }

    function test_offer_fill_paysSellerAndEscrowsRest() public {
        uint256 id = _offer(1 ether, 2, bytes32(0));
        assertEq(address(m).balance, 2.05 ether);

        vm.prank(alice);
        m.acceptOffer(id, _ids(3), new bytes32[][](0));
        assertEq(a.ownerOf(3), buyer);
        assertEq(alice.balance, 0.975 ether);
        assertEq(m.floorFundOf(address(a)), 0.025 ether);
        assertEq(m.royaltyFundOf(address(a)), 0.025 ether);
        assertEq(address(m).balance, 1.025 ether + 0.05 ether); // one fill left + the two funds

        uint256 before = buyer.balance;
        vm.prank(buyer);
        m.cancelOffer(id);
        assertEq(buyer.balance, before + 1.025 ether);
        assertEq(address(m).balance, 0.05 ether); // only the two funds are left
    }

    function test_offer_cannotOverfill() public {
        uint256 id = _offer(1 ether, 1, bytes32(0));
        uint256[] memory ids = new uint256[](2);
        ids[0] = 1;
        ids[1] = 2;
        vm.prank(alice);
        vm.expectRevert(PentagonMarketplaceV3.BadQuantity.selector);
        m.acceptOffer(id, ids, new bytes32[][](0));

        vm.prank(alice);
        m.acceptOffer(id, _ids(1), new bytes32[][](0));
        vm.prank(alice);
        vm.expectRevert(PentagonMarketplaceV3.OfferNotLive.selector);
        m.acceptOffer(id, _ids(2), new bytes32[][](0));
    }

    function test_offer_wrongPaymentReverts() public {
        vm.prank(buyer);
        vm.expectRevert(PentagonMarketplaceV3.WrongPayment.selector);
        m.placeOffer{value: 1 ether}(address(a), 1 ether, 1, block.timestamp + 1 days, bytes32(0));
    }

    function test_traitOffer_onlyTokensInTheSet() public {
        bytes32 root = _hashPair(_leaf(2), _leaf(3)); // e.g. "gold background" = tokens 2 and 3
        uint256 id = _offer(1 ether, 2, root);

        bytes32[][] memory proofs = new bytes32[][](1);
        proofs[0] = new bytes32[](1);
        proofs[0][0] = _leaf(3);
        vm.prank(alice);
        m.acceptOffer(id, _ids(2), proofs);
        assertEq(a.ownerOf(2), buyer);

        proofs[0][0] = _leaf(2); // token 4 is not in the set, whatever proof is given
        vm.prank(alice);
        vm.expectRevert(PentagonMarketplaceV3.TokenNotInOffer.selector);
        m.acceptOffer(id, _ids(4), proofs);
    }

    function test_acceptOffer_removesTheTokensListing() public {
        _list(alice, a, 1, 5 ether);
        uint256 id = _offer(1 ether, 1, bytes32(0));
        vm.prank(alice);
        m.acceptOffer(id, _ids(1), new bytes32[][](0));
        (address seller,,,,,) = m.listings(address(a), 1);
        assertEq(seller, address(0));
    }

    function test_expiredOffer_cannotBeFilledButCanBeCancelled() public {
        uint256 id = _offer(1 ether, 1, bytes32(0));
        vm.warp(block.timestamp + 8 days);
        vm.prank(alice);
        vm.expectRevert(PentagonMarketplaceV3.OfferNotLive.selector);
        m.acceptOffer(id, _ids(1), new bytes32[][](0));
        vm.prank(buyer);
        m.cancelOffer(id);
        assertEq(buyer.balance, 100 ether);
    }

    function test_cancelOffer_onlyBidder() public {
        uint256 id = _offer(1 ether, 1, bytes32(0));
        vm.prank(alice);
        vm.expectRevert(PentagonMarketplaceV3.NotBidder.selector);
        m.cancelOffer(id);
    }

    function test_refundOffers_ownerCanOnlyRefundToBidder() public {
        uint256 id = _offer(1 ether, 3, bytes32(0));
        uint256[] memory ids = _ids(id);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        m.refundOffers(ids);
        vm.prank(owner);
        vm.expectRevert(Pausable.ExpectedPause.selector); // never on a live book
        m.refundOffers(ids);

        vm.startPrank(owner);
        m.pause();
        m.refundOffers(ids);
        vm.stopPrank();
        assertEq(buyer.balance, 100 ether);
        assertEq(owner.balance, 0);
    }

    function test_selfTrade_blocked() public {
        _list(alice, a, 1, 1 ether);
        vm.deal(alice, 2 ether);
        vm.expectRevert(PentagonMarketplaceV3.SelfTrade.selector);
        _buy(alice, a, 1, 1 ether, 1.025 ether);

        a.mint(buyer, 50);
        vm.prank(buyer);
        a.setApprovalForAll(address(m), true);
        uint256 id = _offer(1 ether, 1, bytes32(0));
        vm.prank(buyer);
        vm.expectRevert(PentagonMarketplaceV3.SelfTrade.selector);
        m.acceptOffer(id, _ids(50), new bytes32[][](0));
    }

    function test_offer_royaltyFrozenWhenPlaced() public {
        uint256 id = _offer(1 ether, 1, bytes32(0));
        vm.prank(owner);
        m.registerRoyalty(address(a), creator, 1000); // registered after the offer was made
        vm.prank(alice);
        m.acceptOffer(id, _ids(1), new bytes32[][](0));
        assertEq(alice.balance, 0.975 ether); // still the 2.5% from when the offer was placed
        assertEq(creator.balance, 0.025 ether); // paid to the current receiver
    }

    // Root and proof made by the OpenZeppelin merkle-tree JS library (npm, v1.0.8):
    // StandardMerkleTree.of([[2],[3],[5],[11],[4096]], ["uint256"]), proof for 5.
    function test_traitOffer_acceptsProofFromTheJsLibrary() public {
        bytes32 root = 0x48e727200e32f97cee765fffd123e26b7f91632b78e44a153e94a3a6acdad0d1;
        uint256 id = _offer(1 ether, 1, root);
        bytes32[][] memory proofs = new bytes32[][](1);
        proofs[0] = new bytes32[](3);
        proofs[0][0] = 0x1ab0c6948a275349ae45a06aad66a8bd65ac18074615d53676c09b67809099e0;
        proofs[0][1] = 0xb2ac7d4e10f072d9f46be3db644ef1be450423557f8fa8d52ccc7cf0d7e8c319;
        proofs[0][2] = 0x597237c1d6e24e6a10ee1ffad0cc6b409d893b4096f12a57709bba26074862d6;
        vm.prank(alice);
        m.acceptOffer(id, _ids(5), proofs);
        assertEq(a.ownerOf(5), buyer);
    }

    // ───────── payouts & pause ─────────

    function test_rejectingSeller_isPaidLaterViaWithdraw() public {
        PickySeller s = new PickySeller();
        a.mint(address(s), 7);
        s.approve(a, address(m));
        s.list(m, address(a), 7, 1 ether);

        _buy(buyer, a, 7, 1 ether, 1.025 ether); // sale still goes through
        assertEq(a.ownerOf(7), buyer);
        assertEq(m.pendingPayouts(address(s)), 0.975 ether);

        s.setAccept(true);
        s.withdraw(m);
        assertEq(address(s).balance, 0.975 ether);
        assertEq(m.pendingPayouts(address(s)), 0);
    }

    function test_pause_stopsTradingButNotExits() public {
        _list(alice, a, 1, 1 ether);
        uint256 id = _offer(1 ether, 1, bytes32(0));
        vm.prank(owner);
        m.pause();

        vm.expectRevert(Pausable.EnforcedPause.selector);
        _buy(buyer, a, 1, 1 ether, 2 ether);
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        m.acceptOffer(id, _ids(2), new bytes32[][](0));

        vm.prank(buyer);
        m.cancelOffer(id); // exits always work
        vm.prank(alice);
        m.delist(address(a), _ids(1));
        assertEq(buyer.balance, 100 ether);
    }

    function test_disallowedCollection_stopsSalesOfExistingListings() public {
        _list(alice, a, 1, 1 ether);
        vm.prank(owner);
        m.setCollectionAllowed(address(a), false);
        vm.expectRevert(PentagonMarketplaceV3.CollectionNotAllowed.selector);
        _buy(buyer, a, 1, 1 ether, 2 ether);
    }

    function test_plainTransfersRejected() public {
        vm.prank(buyer);
        (bool ok,) = address(m).call{value: 1 ether}("");
        assertFalse(ok);
    }

    // ───────── delivery check and batch admin ─────────

    function test_buy_revertsWhenCollectionTransferIsANoOp_noMoneyMoves() public {
        NoOpTransferNFT x = new NoOpTransferNFT();
        vm.prank(owner);
        m.setCollectionAllowed(address(x), true);
        x.mint(alice, 7);
        vm.prank(alice);
        x.setApprovalForAll(address(m), true);
        _list(alice, x, 7, 1 ether);
        x.setBroken(true);
        uint256 before = buyer.balance;
        vm.expectRevert(PentagonMarketplaceV3.TransferNotDelivered.selector);
        _buy(buyer, x, 7, 1 ether, 1.025 ether);
        assertEq(buyer.balance, before);
        assertEq(alice.balance, 0);
        assertEq(m.floorFundOf(address(x)), 0);
        assertEq(x.ownerOf(7), alice);
        (address seller,,,,,) = m.listings(address(x), 7);
        assertEq(seller, alice); // listing untouched: the whole buy reverted
    }

    function test_acceptOffer_revertsWhenCollectionTransferIsANoOp_escrowStays() public {
        NoOpTransferNFT x = new NoOpTransferNFT();
        vm.prank(owner);
        m.setCollectionAllowed(address(x), true);
        x.mint(alice, 8);
        vm.prank(alice);
        x.setApprovalForAll(address(m), true);
        vm.prank(buyer);
        uint256 id = m.placeOffer{value: 1.025 ether}(address(x), 1 ether, 1, block.timestamp + 7 days, bytes32(0));
        x.setBroken(true);
        vm.prank(alice);
        vm.expectRevert(PentagonMarketplaceV3.TransferNotDelivered.selector);
        m.acceptOffer(id, _ids(8), new bytes32[][](0));
        assertEq(alice.balance, 0);
        assertEq(address(m).balance, 1.025 ether); // still escrowed for the bidder
        (address bidder,,,,,,,) = m.offers(id);
        assertEq(bidder, buyer);
    }

    function test_batchAdmin_allowAndBlockMany_onlyOwner() public {
        address[] memory cs = new address[](2);
        cs[0] = makeAddr("c1");
        cs[1] = makeAddr("c2");
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        m.setCollectionsAllowed(cs, true);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        m.setSelfServeBlockedMany(cs, true);
        vm.startPrank(owner);
        m.setCollectionsAllowed(cs, true);
        m.setSelfServeBlockedMany(cs, true);
        vm.stopPrank();
        assertTrue(m.collectionAllowed(cs[0]) && m.collectionAllowed(cs[1]));
        assertTrue(m.selfServeBlocked(cs[0]) && m.selfServeBlocked(cs[1]));
        vm.prank(owner);
        m.setCollectionsAllowed(cs, false);
        assertFalse(m.collectionAllowed(cs[0]) || m.collectionAllowed(cs[1]));
    }

    // ───────── proxy ─────────

    function _admin() internal view returns (ProxyAdmin) {
        return ProxyAdmin(address(uint160(uint256(vm.load(address(m), ERC1967Utils.ADMIN_SLOT)))));
    }

    function test_proxy_ownerOwnsMarketAndUpgradeRights() public view {
        assertEq(m.owner(), owner);
        assertEq(_admin().owner(), owner);
    }

    function test_proxy_cannotInitializeTwice_norTheImplementation() public {
        address[] memory none = new address[](0);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        m.initialize(alice, alice, 0, 0, none, false);
        PentagonMarketplaceV3 impl = new PentagonMarketplaceV3();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize(alice, alice, 0, 0, none, false);
    }

    function test_proxy_initializeAllowsCollectionsAndBlocksSelfServe() public {
        address[] memory cs = new address[](2);
        cs[0] = address(a);
        cs[1] = address(b);
        PentagonMarketplaceV3 m2 = deployV3Proxy(address(new PentagonMarketplaceV3()), owner, treasury, 100, 50, cs, true);
        assertTrue(m2.collectionAllowed(address(a)) && m2.collectionAllowed(address(b)));
        assertTrue(m2.selfServeBlocked(address(a)) && m2.selfServeBlocked(address(b)));
        assertEq(m2.feeBps(), 100);
        assertEq(m2.defaultRoyaltyBps(), 50);
        assertEq(m2.tipJar(), treasury);
    }

    function test_proxy_onlyAdminOwnerUpgrades_andStateSurvives() public {
        _list(alice, a, 1, 1 ether);
        address v2 = address(new PentagonMarketplaceV3b());
        ProxyAdmin admin = _admin();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        admin.upgradeAndCall(ITransparentUpgradeableProxy(address(m)), v2, "");
        vm.prank(owner);
        admin.upgradeAndCall(ITransparentUpgradeableProxy(address(m)), v2, "");
        assertEq(PentagonMarketplaceV3b(payable(address(m))).version(), 2);
        assertEq(m.owner(), owner);
        assertEq(m.feeBps(), 250);
        assertTrue(m.isListingLive(address(a), 1));
        _buy(buyer, a, 1, 1 ether, 1.025 ether);
        assertEq(a.ownerOf(1), buyer);
    }
}
