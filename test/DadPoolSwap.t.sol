// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolTestBase, TestAsset} from "./PoolTestBase.sol";
import {DadPool} from "../src/DadPool.sol";

contract DadPoolSwapTest is PoolTestBase {
    function test_knownQuoteFeeRoundingAndLocalPayout() public {
        pool = _create(100, community);
        _add(alice, 10_000, 30_000);
        // 300 in, 3 fee units. One whole unit to the recipient and two stay with LPs.
        assertEq(pool.quoteOut(address(a), 300), 865);
        vm.startPrank(bob);
        a.approve(address(pool), 300);
        vm.expectEmit(true, true, false, true, address(pool));
        emit DadPool.Swap(bob, address(a), 300, 865, 2, 1);
        pool.swap(address(a), 300, 865, block.timestamp);
        vm.stopPrank();
        _assertBacking(10_299, 29_135);
        (uint256 owedA, uint256 owedB) = pool.pendingFees();
        assertEq(owedA, 1);
        assertEq(owedB, 0);
        assertEq(a.balanceOf(community), 0);
        assertEq(a.balanceOf(address(pool)), 10_300);
        pool.collectFees(address(a));
        assertEq(a.balanceOf(community), 1);
        assertEq(a.balanceOf(address(pool)), 10_299);
        _assertBacking(10_299, 29_135);
        assertEq(a.balanceOf(bob), FUNDS - 300);
        assertEq(b.balanceOf(bob), FUNDS + 865);
        assertEq(a.balanceOf(address(factory)), 0);
        assertEq(b.balanceOf(address(factory)), 0);
    }

    function test_noRecipientCompoundsEntireFee() public {
        pool = _create(100, address(0));
        _add(alice, 10_000, 30_000);
        assertEq(_swap(bob, a, 300), 865);
        _assertBacking(10_300, 29_135);
        assertEq(a.balanceOf(community), 0);
        assertEq(a.balanceOf(address(factory)), 0);
        (uint256 x, uint256 y) = pool.getReserves();
        assertGt(x * y, 10_000 * 30_000);
    }

    function test_noFeeExactDivisionPreservesProduct() public {
        pool = _create(0, community);
        _add(alice, 5 ether, 10 ether);
        assertEq(_swap(bob, b, 10 ether), 2.5 ether);
        _assertBacking(2.5 ether, 20 ether);
        assertEq(_swap(bob, a, 2.5 ether), 10 ether);
        _assertBacking(5 ether, 10 ether);
        assertEq(b.balanceOf(community), 0);
        assertEq(a.balanceOf(community), 0);
    }

    function test_traderCanAlsoBeTheFeeRecipient() public {
        pool = _create(30, bob);
        _add(alice, 10 ether, 10 ether);
        uint256 out = _swap(bob, b, 1 ether);
        _assertBacking(10 ether - out, 11 ether - 0.0015 ether);
        assertEq(b.balanceOf(bob), FUNDS - 1 ether);
        vm.prank(carol);
        assertEq(pool.collectFees(address(b)), 0.0015 ether);
        assertEq(b.balanceOf(bob), FUNDS - 1 ether + 0.0015 ether);
        assertEq(b.balanceOf(carol), FUNDS);
        assertEq(a.balanceOf(bob), FUNDS + out);
    }

    function test_swapInputBoundsAndPriceProtection() public {
        vm.warp(1000);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.quoteOut(address(b), 1 ether);
        _add(alice, 10 ether, 10 ether);
        vm.expectRevert(DadPool.ReserveLimit.selector);
        pool.quoteOut(address(b), type(uint256).max);
        vm.expectRevert(DadPool.InvalidToken.selector);
        pool.quoteOut(address(factory), 42);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.quoteOut(address(a), 0);
        assertEq(pool.quoteOut(address(b), 1), 0);
        uint256 quote = pool.quoteOut(address(a), 1 ether);

        vm.startPrank(bob);
        a.approve(address(pool), 1 ether);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.swap(address(b), 1, 0, 1000);
        vm.expectRevert(DadPool.InvalidToken.selector);
        pool.swap(address(0), 1 ether, 0, 1000);
        vm.expectRevert(DadPool.Expired.selector);
        pool.swap(address(a), 1 ether, quote, 999);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.swap(address(a), 1 ether, quote + 1, 1000);
        vm.stopPrank();
        _assertBacking(10 ether, 10 ether);
        assertEq(a.allowance(bob, address(pool)), 1 ether);

        _swap(carol, a, 1 ether);
        vm.prank(bob);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.swap(address(a), 1 ether, quote, 1000);
        assertEq(a.balanceOf(bob), FUNDS);
    }

    function test_largeTradeAtArithmeticBoundary() public {
        uint256 half = uint256(type(uint112).max) / 2;
        a.mint(alice, half);
        b.mint(alice, half);
        a.mint(bob, half);
        _add(alice, half, half);
        uint256 out = _swap(bob, a, half);
        assertEq(out, half * 997 / 1997);
        uint256 payout = half * 15 / 10_000;
        _assertBacking(2 * half - payout, half - out);
        assertGe((2 * half - payout) * (half - out), half * half);
    }

    function testFuzz_priceProductAndSplit(
        uint80 x,
        uint80 y,
        uint80 trade,
        uint16 bps,
        bool reverse,
        bool local
    ) public {
        bps = uint16(bound(bps, 0, 100));
        pool = _create(bps, local ? community : address(0));
        uint256 input = bound(trade, 1e9, FUNDS);
        uint256 rx = bound(x, 1 ether, FUNDS);
        uint256 ry = bound(y, 1 ether, FUNDS);
        _add(alice, reverse ? ry : rx, reverse ? rx : ry);
        uint256 supply = pool.totalSupply();
        TestAsset inToken = reverse ? b : a;
        uint256 output = _swap(bob, inToken, input);

        // Independent rounding check: the output is maximal subject to the fee-adjusted product.
        uint256 scaledX = rx * 10_000 + input * (10_000 - bps);
        assertGe(scaledX * (ry - output), rx * ry * 10_000);
        assertLt(scaledX * (ry - output - 1), rx * ry * 10_000);
        uint256 paid = local ? input * bps / 20_000 : 0;
        (uint256 owedA, uint256 owedB) = pool.pendingFees();
        assertEq(reverse ? owedB : owedA, paid);
        assertEq(reverse ? owedA : owedB, 0);
        assertEq(inToken.balanceOf(community), 0);
        if (paid > 0) {
            pool.collectFees(address(inToken));
            assertEq(inToken.balanceOf(community), paid);
        }
        assertEq(pool.totalSupply(), supply);
        assertGe((rx + input - paid) * (ry - output), rx * ry);
        if (reverse) _assertBacking(ry - output, rx + input - paid);
        else _assertBacking(rx + input - paid, ry - output);
    }
}
