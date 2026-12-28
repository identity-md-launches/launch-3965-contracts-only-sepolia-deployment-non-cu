// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolTestBase, TestAsset} from "./PoolTestBase.sol";
import {DadPool} from "../src/DadPool.sol";

/// @dev An otherwise honest token whose issuer can block a receiver or reduce a holder's balance.
contract IssuerControlledAsset is TestAsset {
    mapping(address account => bool) public blocked;

    constructor(string memory label) TestAsset(label) {}

    function setBlocked(address account, bool on) external {
        blocked[account] = on;
    }

    function slash(address account, uint256 amount) external {
        _burn(account, amount);
    }

    function _update(address from, address to, uint256 amount) internal override {
        require(!blocked[to], "blocked");
        super._update(from, to, amount);
    }
}

/// @dev Fee accrual and collection, the opening deposit, and recovery after a token misbehaves.
contract DadPoolResilienceTest is PoolTestBase {
    IssuerControlledAsset private ia;
    IssuerControlledAsset private ib;

    function setUp() public override {
        super.setUp();
        ia = new IssuerControlledAsset("IA");
        ib = new IssuerControlledAsset("IB");
        a = ia;
        b = ib;
        _fund(alice);
        _fund(bob);
        _fund(carol);
        pool = _create(30, community);
    }

    function _product() private view returns (uint256) {
        (uint256 x, uint256 y) = pool.getReserves();
        return x * y;
    }

    function _owed() private view returns (uint256 owedA, uint256 owedB) {
        return pool.pendingFees();
    }

    // ---------------------------------------------------------------- fee accrual

    function test_splitVolumePaysTheRecipientTheSameAsOneSwap() public {
        _add(alice, 1e12, 1e12);
        vm.startPrank(bob);
        a.approve(address(pool), 66_600);
        for (uint256 i; i < 100; ++i) {
            uint256 k = _product();
            pool.swap(address(a), 666, 1, block.timestamp);
            assertGe(_product(), k);
        }
        vm.stopPrank();
        (uint256 chunked,) = _owed();
        assertEq(chunked, 99);
        _assertBacking(1e12 + 66_600 - 99, b.balanceOf(address(pool)));

        pool = _create(30, community);
        _add(alice, 1e12, 1e12);
        _swap(bob, a, 66_600);
        (uint256 single,) = _owed();
        assertEq(single, chunked);
    }

    function test_subUnitSharesCarryForwardAndNeverExceedASwapsOwnFee() public {
        _add(alice, 1e12, 1e12);
        vm.startPrank(bob);
        a.approve(address(pool), type(uint256).max);
        // 300 units at 30 bps is a fee of 0.9: nothing whole to book, 0.45 carried each time.
        for (uint256 i; i < 5; ++i) {
            uint256 k = _product();
            pool.swap(address(a), 300, 1, block.timestamp);
            assertGe(_product(), k);
        }
        (uint256 owedA,) = _owed();
        assertEq(owedA, 0);
        _assertBacking(1e12 + 1500, b.balanceOf(address(pool)));

        // 2.25 carried plus 0.6, but this swap's whole fee is 1: book 1 and keep carrying the rest.
        uint256 quote = pool.quoteOut(address(a), 400);
        uint256 before = _product();
        vm.expectEmit(true, true, false, true, address(pool));
        emit DadPool.Swap(bob, address(a), 400, quote, 0, 1);
        pool.swap(address(a), 400, quote, block.timestamp);
        assertGe(_product(), before);
        (owedA,) = _owed();
        assertEq(owedA, 1);

        // 1.85 carried plus 15 from a 30-unit fee.
        before = _product();
        pool.swap(address(a), 10_000, 1, block.timestamp);
        assertGe(_product(), before);
        vm.stopPrank();
        (owedA,) = _owed();
        assertEq(owedA, 17);
        _assertBacking(1e12 + 1500 + 400 + 10_000 - 17, b.balanceOf(address(pool)));
    }

    function testFuzz_recipientShareIsExactOverAnySequence(uint64[8] memory amounts, uint16 bps, bool reverse)
        public
    {
        bps = uint16(bound(bps, 1, 100));
        pool = _create(bps, community);
        _add(alice, 100_000 ether, 100_000 ether);
        TestAsset input = reverse ? b : a;
        uint256 scaled;
        vm.startPrank(bob);
        input.approve(address(pool), type(uint256).max);
        for (uint256 i; i < amounts.length; ++i) {
            // Every swap carries at least one whole fee unit, so nothing but the sub-unit remainder waits.
            uint256 amount = bound(amounts[i], 10_000, 1000 ether);
            scaled += amount * bps * 5000;
            uint256 k = _product();
            pool.swap(address(input), amount, 1, block.timestamp);
            assertGe(_product(), k);
            (uint256 owedA, uint256 owedB) = _owed();
            assertEq(reverse ? owedB : owedA, scaled / 1e8);
            assertEq(reverse ? owedA : owedB, 0);
        }
        vm.stopPrank();
        (uint256 x, uint256 y) = pool.getReserves();
        _assertBacking(x, y);
        assertEq(input.balanceOf(address(pool)), (reverse ? y : x) + scaled / 1e8);
    }

    function test_anyoneCanCollectButOnlyTheRecipientIsPaid() public {
        _add(alice, 10 ether, 10 ether);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.collectFees(address(a));
        vm.expectRevert(DadPool.InvalidToken.selector);
        pool.collectFees(address(pool));

        _swap(bob, a, 1 ether);
        _swap(bob, b, 2 ether);
        (uint256 owedA, uint256 owedB) = _owed();
        assertEq(owedA, 0.0015 ether);
        assertEq(owedB, 0.003 ether);
        (uint256 x, uint256 y) = pool.getReserves();

        vm.expectEmit(true, true, false, true, address(pool));
        emit DadPool.FeesCollected(carol, address(a), owedA);
        vm.prank(carol);
        assertEq(pool.collectFees(address(a)), owedA);
        assertEq(a.balanceOf(community), owedA);
        assertEq(a.balanceOf(carol), FUNDS);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.collectFees(address(a));

        vm.prank(community);
        pool.collectFees(address(b));
        assertEq(b.balanceOf(community), owedB);
        (owedA, owedB) = _owed();
        assertEq(owedA + owedB, 0);
        _assertBacking(x, y);
        assertEq(a.balanceOf(address(pool)), x);
        assertEq(b.balanceOf(address(pool)), y);
    }

    function test_poolWithoutRecipientNeverAccrues() public {
        pool = _create(100, address(0));
        _add(alice, 10 ether, 10 ether);
        uint256 out = _swap(bob, a, 1 ether);
        (uint256 owedA, uint256 owedB) = _owed();
        assertEq(owedA + owedB, 0);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.collectFees(address(a));
        _assertBacking(11 ether, 10 ether - out);
        assertEq(a.balanceOf(address(pool)), 11 ether);
    }

    function test_recipientThatCannotBeCreditedBlocksOnlyItsOwnPayout() public {
        _add(alice, 1000 ether, 1000 ether);
        ia.setBlocked(community, true);

        uint256 outB = _swap(bob, a, 1 ether);
        uint256 outA = _swap(bob, b, 1 ether);
        assertGt(outA, 0);
        assertGt(outB, 0);
        (uint256 owedA, uint256 owedB) = _owed();
        assertEq(owedA, 0.0015 ether);
        assertEq(owedB, 0.0015 ether);

        vm.expectRevert("blocked");
        pool.collectFees(address(a));
        pool.collectFees(address(b));
        assertEq(b.balanceOf(community), owedB);

        // LPs are unaffected, and the withheld share waits for the recipient without being skimmable.
        vm.startPrank(alice);
        pool.removeLiquidity(pool.balanceOf(alice), 1, 1, block.timestamp);
        vm.stopPrank();
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.skimSurplus();
        (uint256 x,) = pool.getReserves();
        assertEq(a.balanceOf(address(pool)), x + owedA);

        ia.setBlocked(community, false);
        pool.collectFees(address(a));
        assertEq(a.balanceOf(community), owedA);
        assertEq(a.balanceOf(address(pool)), x);
    }

    function test_uncollectedFeesAreNeitherReservesNorSkimmableSurplus() public {
        _add(alice, 10 ether, 10 ether);
        _swap(bob, a, 1 ether);
        (uint256 owedA,) = _owed();
        (uint256 x, uint256 y) = pool.getReserves();
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.skimSurplus();

        vm.prank(bob);
        a.transfer(address(pool), 100);
        vm.prank(carol);
        pool.skimSurplus();
        assertEq(a.balanceOf(carol), FUNDS + 100);
        (uint256 stillOwed,) = _owed();
        assertEq(stillOwed, owedA);
        _assertBacking(x, y);
    }

    // ---------------------------------------------------------------- opening deposit

    function test_exactPreviewedMinSharesRejectsAStrangersOpeningPrice() public {
        (,, uint256 preview) = pool.previewAddLiquidity(10_000 ether, 10_000 ether);
        assertEq(preview, 10_000 ether - 1000);

        // A stranger takes the first-deposit branch with dust at a hostile ratio.
        vm.startPrank(bob);
        a.approve(address(pool), 1);
        b.approve(address(pool), 1_002_001);
        pool.addLiquidity(1, 1_002_001, 1, block.timestamp);
        vm.stopPrank();

        vm.startPrank(alice);
        a.approve(address(pool), 10_000 ether);
        b.approve(address(pool), 10_000 ether);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.addLiquidity(10_000 ether, 10_000 ether, preview, block.timestamp);
        vm.stopPrank();
        assertEq(a.balanceOf(alice), FUNDS);
        assertEq(b.balanceOf(alice), FUNDS);
        assertEq(pool.balanceOf(alice), 0);

        // Registering again is permissionless: the organization seeds a fresh pool at its own price.
        vm.startPrank(alice);
        pool = _create(30, community);
        a.approve(address(pool), 10_000 ether);
        b.approve(address(pool), 10_000 ether);
        (,, uint256 minted) = pool.addLiquidity(10_000 ether, 10_000 ether, preview, block.timestamp);
        vm.stopPrank();
        assertEq(minted, preview);
        _assertBacking(10_000 ether, 10_000 ether);
    }

    // ---------------------------------------------------------------- balance loss outside the pool

    function test_shortfallBlocksEverythingUntilAnyoneWritesTheBooksDown() public {
        uint256 shares = _add(alice, 1000 ether, 1000 ether);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.syncDeficit();

        ib.slash(address(pool), 1);
        vm.startPrank(alice);
        vm.expectRevert(DadPool.ReserveDeficit.selector);
        pool.removeLiquidity(shares, 0, 0, block.timestamp);
        vm.expectRevert(DadPool.ReserveDeficit.selector);
        pool.removeLiquidity(1e6, 0, 0, block.timestamp);
        vm.stopPrank();
        vm.startPrank(bob);
        a.approve(address(pool), 2 ether);
        b.approve(address(pool), 2 ether);
        vm.expectRevert(DadPool.ReserveDeficit.selector);
        pool.addLiquidity(1 ether, 1 ether, 1, block.timestamp);
        vm.expectRevert(DadPool.ReserveDeficit.selector);
        pool.swap(address(a), 1 ether, 1, block.timestamp);
        vm.expectRevert(DadPool.ReserveDeficit.selector);
        pool.swap(address(b), 1 ether, 1, block.timestamp);
        vm.expectRevert(DadPool.ReserveDeficit.selector);
        pool.skimSurplus();
        vm.stopPrank();

        vm.expectEmit(true, false, false, true, address(pool));
        emit DadPool.DeficitSynced(carol, 1000 ether, 1000 ether - 1, 0, 0);
        vm.prank(carol);
        pool.syncDeficit();
        _assertBacking(1000 ether, 1000 ether - 1);
        assertEq(a.balanceOf(carol), FUNDS);
        assertEq(b.balanceOf(carol), FUNDS);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.syncDeficit();

        // Trading and deposits work again at the written-down reserves, and the LP can leave.
        _swap(bob, a, 1 ether);
        _add(bob, 1 ether, 1 ether);
        vm.prank(alice);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(shares, 1, 1, block.timestamp);
        assertEq(a.balanceOf(alice), FUNDS - 1000 ether + outA);
        assertEq(b.balanceOf(alice), FUNDS - 1000 ether + outB);
        (uint256 x, uint256 y) = pool.getReserves();
        _assertBacking(x, y);
    }

    function test_writeDownIsSharedProRataWithUncollectedFees() public {
        pool = _create(100, community);
        uint256 shares = _add(alice, 1000 ether, 1000 ether);
        uint256 out = _swap(bob, a, 100 ether);
        _assertBacking(1099.5 ether, 1000 ether - out);
        (uint256 owedA,) = _owed();
        assertEq(owedA, 0.5 ether);

        // The pool holds 1100 A. A tenth of it disappears.
        ia.slash(address(pool), 110 ether);
        vm.expectRevert(DadPool.ReserveDeficit.selector);
        pool.collectFees(address(a));
        pool.syncDeficit();
        (owedA,) = _owed();
        assertEq(owedA, 0.45 ether);
        _assertBacking(989.55 ether, 1000 ether - out);

        pool.collectFees(address(a));
        assertEq(a.balanceOf(community), 0.45 ether);
        vm.prank(alice);
        pool.removeLiquidity(shares, 1, 1, block.timestamp);
        (uint256 x, uint256 y) = pool.getReserves();
        _assertBacking(x, y);
        assertEq(a.balanceOf(address(pool)), x);
    }

    function test_syncOnlyLowersTheShortSideAndADonationAlsoRepairs() public {
        _add(alice, 1000 ether, 1000 ether);
        vm.prank(bob);
        a.transfer(address(pool), 7);
        ib.slash(address(pool), 5);
        pool.syncDeficit();
        (uint256 x, uint256 y) = pool.getReserves();
        assertEq(x, 1000 ether);
        assertEq(y, 1000 ether - 5);
        // The surplus on the other side is untouched and still leaves through the skim.
        vm.prank(carol);
        pool.skimSurplus();
        assertEq(a.balanceOf(carol), FUNDS + 7);
        _assertBacking(1000 ether, 1000 ether - 5);

        ia.slash(address(pool), 3);
        vm.prank(bob);
        a.transfer(address(pool), 3);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.syncDeficit();
        _assertBacking(1000 ether, 1000 ether - 5);
        _swap(bob, b, 1 ether);
    }

    function test_totalLossOfOneAssetStillReleasesTheOther() public {
        uint256 shares = _add(alice, 1000 ether, 4000 ether);
        ib.slash(address(pool), 4000 ether);
        pool.syncDeficit();
        _assertBacking(1000 ether, 0);

        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.quoteOut(address(a), 1 ether);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.previewAddLiquidity(1 ether, 1 ether);

        vm.prank(alice);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(shares, 1, 0, block.timestamp);
        assertEq(outA, shares * 1000 ether / (shares + 1000));
        assertEq(outB, 0);
        assertEq(a.balanceOf(alice), FUNDS - 1000 ether + outA);
        _assertBacking(1000 ether - outA, 0);
    }
}
