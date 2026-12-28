// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {PoolTestBase} from "./PoolTestBase.sol";
import {DadPool} from "../src/DadPool.sol";

contract DadPoolLiquidityTest is PoolTestBase {
    function test_firstDepositMinimumLockAndExactRedemption() public {
        vm.startPrank(alice);
        a.approve(address(pool), 1001);
        b.approve(address(pool), 1001);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.addLiquidity(1000, 1000, 0, block.timestamp);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.addLiquidity(1000, 1001, 0, block.timestamp);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.addLiquidity(1001, 1001, 2, block.timestamp);
        assertEq(pool.totalSupply(), 0);

        vm.expectEmit(true, false, false, true, address(pool));
        emit DadPool.LiquidityAdded(alice, 1001, 1001, 1);
        (,, uint256 received) = pool.addLiquidity(1001, 1001, 1, block.timestamp);
        assertEq(received, 1);
        assertEq(pool.balanceOf(alice), 1);
        assertEq(pool.balanceOf(address(0xdead)), 1000);
        assertEq(pool.totalSupply(), 1001);
        vm.expectRevert(DadPool.LockedShares.selector);
        pool.transfer(address(pool), 1);
        vm.expectEmit(true, false, false, true, address(pool));
        emit DadPool.LiquidityRemoved(alice, 1, 1, 1);
        pool.removeLiquidity(1, 1, 1, block.timestamp);
        vm.stopPrank();

        // Even impersonating the dead address cannot move or redeem the initial lock.
        vm.startPrank(address(0xdead));
        vm.expectRevert(DadPool.LockedShares.selector);
        pool.removeLiquidity(1000, 0, 0, block.timestamp);
        vm.expectRevert(DadPool.LockedShares.selector);
        pool.transfer(bob, 1000);
        vm.stopPrank();
        _assertBacking(1000, 1000);
        assertEq(_add(bob, 1000, 1000), 1000);
        assertEq(pool.balanceOf(address(0xdead)), 1000);
    }

    function test_excessMaximaRemainWithDepositorAndRoundingBacksShares() public {
        assertEq(_add(alice, 4000, 9000), 5000);
        (uint256 inA, uint256 inB, uint256 shares) = pool.previewAddLiquidity(1001, 3000);
        assertEq(inA, 1001);
        assertEq(inB, 2252);
        assertEq(shares, 1501);
        assertEq(_add(bob, 1001, 3000), shares);
        assertEq(a.balanceOf(bob), FUNDS - inA);
        assertEq(b.balanceOf(bob), FUNDS - inB);
        assertEq(b.allowance(bob, address(pool)), 3000 - inB);
        _assertBacking(5001, 11252);

        vm.prank(bob);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(shares, 1000, 2251, block.timestamp);
        assertEq(outA, 1000);
        assertEq(outB, 2251);
        _assertBacking(4001, 9001);
        assertEq(pool.balanceOf(bob), 0);
        assertEq(pool.totalSupply(), 6000);
    }

    function test_erc20TransferAndAllowanceConveyWithdrawalRights() public {
        _add(alice, 20 ether, 5 ether);
        vm.startPrank(alice);
        assertTrue(pool.approve(carol, 3 ether));
        assertTrue(pool.transfer(bob, 1 ether));
        vm.stopPrank();
        vm.prank(carol);
        assertTrue(pool.transferFrom(alice, bob, 3 ether));
        assertEq(pool.allowance(alice, carol), 0);
        assertEq(pool.totalSupply(), 10 ether);
        vm.prank(bob);
        pool.removeLiquidity(4 ether, 8 ether, 2 ether, block.timestamp);
        assertEq(a.balanceOf(bob), FUNDS + 8 ether);
        assertEq(b.balanceOf(bob), FUNDS + 2 ether);
        vm.prank(alice);
        pool.removeLiquidity(6 ether - 1000, 0, 0, block.timestamp);
        _assertBacking(2000, 500);
        assertEq(pool.totalSupply(), 1000);
    }

    function test_smallestShareCanExitAnAsymmetricPool() public {
        _add(alice, 1, 4_000_000);
        vm.startPrank(alice);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.addLiquidity(1, 1, 0, block.timestamp);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.removeLiquidity(1, 1, 0, block.timestamp);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(1, 0, 2000, block.timestamp);
        vm.stopPrank();
        assertEq(outA, 0);
        assertEq(outB, 2000);
        _assertBacking(1, 3_998_000);
    }

    function test_badAmountsExpiredCallsAndBothMinimaRevertAtomically() public {
        vm.warp(500);
        vm.startPrank(alice);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.addLiquidity(1000, 0, 0, 500);
        vm.expectRevert(DadPool.Expired.selector);
        pool.addLiquidity(5000, 5000, 1, 499);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.removeLiquidity(0, 0, 0, 500);
        vm.stopPrank();

        _add(alice, 5000, 5000);
        vm.startPrank(alice);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.addLiquidity(100, 100, 101, 500);
        vm.expectRevert(DadPool.Expired.selector);
        pool.removeLiquidity(100, 0, 0, 499);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.removeLiquidity(4001, 0, 0, 500);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.removeLiquidity(100, 101, 100, 500);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.removeLiquidity(100, 100, 101, 500);
        vm.stopPrank();
        _assertBacking(5000, 5000);
        assertEq(pool.balanceOf(alice), 4000);
    }

    function test_uncreditedTransfersDoNotMovePriceOrTrapReserveDust() public {
        vm.prank(alice);
        a.transfer(address(pool), 123);
        assertEq(_add(bob, 5000, 5000), 4000);
        uint256 quote = pool.quoteOut(address(a), 500);
        vm.prank(alice);
        b.transfer(address(pool), 456);
        assertEq(pool.quoteOut(address(a), 500), quote);
        vm.prank(carol);
        pool.skimSurplus();
        assertEq(a.balanceOf(carol), FUNDS + 123);
        assertEq(b.balanceOf(carol), FUNDS + 456);
        _assertBacking(5000, 5000);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.skimSurplus();
        vm.prank(bob);
        pool.removeLiquidity(4000, 4000, 4000, block.timestamp);
        _assertBacking(1000, 1000);
    }

    function test_maximumReservesAndOverflowGuards() public {
        uint256 limit = type(uint112).max;
        a.mint(alice, limit);
        b.mint(alice, limit);

        vm.expectRevert(DadPool.ReserveLimit.selector);
        pool.previewAddLiquidity(type(uint256).max, limit);
        assertEq(_add(alice, limit - 1, limit - 1), limit - 1001);
        vm.expectRevert(DadPool.ReserveLimit.selector);
        pool.previewAddLiquidity(2, 2);
        assertEq(_add(bob, 1, 1), 1);
        _assertBacking(limit, limit);
        vm.expectRevert(DadPool.ReserveLimit.selector);
        pool.quoteOut(address(a), 1);
        vm.prank(alice);
        pool.removeLiquidity(limit - 1001, 0, 0, block.timestamp);
        _assertBacking(1001, 1001);
    }

    function testFuzz_twoDepositsAndOrderIndependentSolvency(
        uint80 x,
        uint80 y,
        uint80 maxA,
        uint80 maxB,
        bool reverse
    ) public {
        uint256 rx = bound(x, 1000 ether, FUNDS);
        uint256 ry = bound(y, 1000 ether, FUNDS);
        uint256 initial = Math.sqrt(rx * ry);
        assertEq(_add(alice, rx, ry), initial - 1000);
        uint256 capA = bound(maxA, 1 ether, FUNDS);
        uint256 capB = bound(maxB, 1 ether, FUNDS);
        uint256 shares = _add(bob, capA, capB);
        assertEq(shares, Math.min(capA * initial / rx, capB * initial / ry));
        assertGe(a.balanceOf(bob), FUNDS - capA);
        assertGe(b.balanceOf(bob), FUNDS - capB);

        _exit(reverse ? bob : alice);
        _exit(reverse ? alice : bob);
        assertEq(pool.totalSupply(), 1000);
        _assertBacking(
            2 * FUNDS - a.balanceOf(alice) - a.balanceOf(bob),
            2 * FUNDS - b.balanceOf(alice) - b.balanceOf(bob)
        );
    }

    function _exit(address user) private {
        (uint256 x, uint256 y) = pool.getReserves();
        uint256 shares = pool.balanceOf(user);
        uint256 expectedA = x * shares / pool.totalSupply();
        uint256 expectedB = y * shares / pool.totalSupply();
        vm.prank(user);
        pool.removeLiquidity(shares, expectedA, expectedB, block.timestamp);
        _assertBacking(x - expectedA, y - expectedB);
        assertEq(pool.balanceOf(user), 0);
    }
}
