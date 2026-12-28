// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolTestBase, TestAsset} from "./PoolTestBase.sol";
import {DadPool} from "src/DadPool.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @dev Raw units deliberately exercise rounding that ether-sized inputs tend to hide.
/// forge-config: default.fuzz.runs = 1000
contract DadPoolRoundingTest is PoolTestBase {
    function testFuzz_firstMintIsMaximalSquareRootAcrossUint112(uint112 rawA, uint112 rawB) public {
        uint256 x = bound(rawA, 1, type(uint112).max);
        uint256 y = bound(rawB, Math.ceilDiv(1001 * 1001, x), type(uint112).max);
        a.mint(alice, x);
        b.mint(alice, y);
        uint256 minted = _add(alice, x, y);
        uint256 supply = pool.totalSupply();

        // Characterize sqrt by inequalities, without using the implementation's sqrt oracle.
        assertLe(supply * supply, x * y);
        assertGt((supply + 1) * (supply + 1), x * y);
        assertEq(minted + 1000, supply);
        assertEq(pool.balanceOf(alice), minted);
        assertEq(pool.balanceOf(pool.DEAD()), 1000);
        _assertBacking(x, y);
    }

    function testFuzz_depositRoundingNeverDilutesExistingShares(
        uint64 rawA,
        uint64 rawB,
        uint64 rawCapA,
        uint64 rawCapB
    ) public {
        uint256 x = bound(rawA, 1, 1e18);
        uint256 y = bound(rawB, Math.ceilDiv(1001 * 1001, x), 1e18);
        _add(alice, x, y);
        uint256 supply = pool.totalSupply();
        uint256 capA = bound(rawCapA, 1, 1e18);
        uint256 capB = bound(rawCapB, 1, 1e18);

        if (capA * supply < x || capB * supply < y) {
            vm.expectRevert(DadPool.InsufficientLiquidity.selector);
            pool.previewAddLiquidity(capA, capB);
            vm.prank(bob);
            vm.expectRevert(DadPool.InsufficientLiquidity.selector);
            pool.addLiquidity(capA, capB, 0, block.timestamp);
            assertEq(pool.balanceOf(bob), 0);
            _assertBacking(x, y);
            return;
        }

        (uint256 inA, uint256 inB, uint256 predicted) = pool.previewAddLiquidity(capA, capB);
        uint256 minted = _add(bob, capA, capB);
        assertEq(minted, predicted);
        assertGt(minted, 0);
        assertLe(inA, capA);
        assertLe(inB, capB);
        // Each payment is the smallest integer that backs its newly issued shares.
        assertGe(inA * supply, minted * x);
        assertLt((inA - 1) * supply, minted * x);
        assertGe(inB * supply, minted * y);
        assertLt((inB - 1) * supply, minted * y);
        // At least one maximum cannot purchase even one more share.
        assertTrue((minted + 1) * x > capA * supply || (minted + 1) * y > capB * supply);
        assertEq(a.balanceOf(bob), FUNDS - inA);
        assertEq(b.balanceOf(bob), FUNDS - inB);
        assertGe((x + inA) * supply, x * pool.totalSupply());
        assertGe((y + inB) * supply, y * pool.totalSupply());
        _assertBacking(x + inA, y + inB);
    }

    function testFuzz_repeatedDepositRedeemCannotFarmRounding(
        uint32 rawA,
        uint32 rawB,
        uint32 rawShares,
        uint8 rawCycles
    ) public {
        _add(alice, bound(rawA, 1001, 1e9), bound(rawB, 1001, 1e9));
        uint256 cycles = bound(rawCycles, 2, 32);
        uint256 targetShares = bound(rawShares, 1, 1e6);
        uint256 originalSupply = pool.totalSupply();
        uint256 originalAliceShares = pool.balanceOf(alice);

        for (uint256 i; i < cycles; ++i) {
            (uint256 x, uint256 y) = pool.getReserves();
            uint256 capA = Math.ceilDiv(targetShares * x, originalSupply);
            uint256 capB = Math.ceilDiv(targetShares * y, originalSupply);
            uint256 beforeA = a.balanceOf(bob);
            uint256 beforeB = b.balanceOf(bob);
            uint256 minted = _add(bob, capA, capB);
            vm.prank(bob);
            pool.removeLiquidity(minted, 0, 0, block.timestamp);

            assertLe(a.balanceOf(bob), beforeA, "A profit from deposit/redeem");
            assertLe(b.balanceOf(bob), beforeB, "B profit from deposit/redeem");
            assertLe(beforeA - a.balanceOf(bob), 1, "A rounding loss exceeds a base unit");
            assertLe(beforeB - b.balanceOf(bob), 1, "B rounding loss exceeds a base unit");
            assertEq(pool.balanceOf(bob), 0);
            assertEq(pool.balanceOf(alice), originalAliceShares);
            assertEq(pool.totalSupply(), originalSupply);
            (uint256 afterA, uint256 afterB) = pool.getReserves();
            assertGe(afterA, x);
            assertGe(afterB, y);
            _assertBacking(afterA, afterB);
        }
        assertLe(FUNDS - a.balanceOf(bob), cycles);
        assertLe(FUNDS - b.balanceOf(bob), cycles);
    }

    function testFuzz_swapRoundTripCannotCreateInputTokens(
        uint32 rawA,
        uint32 rawB,
        uint32 rawTrade,
        uint16 rawFee,
        bool reverse,
        bool selfRecipient
    ) public {
        uint16 fee = uint16(bound(rawFee, 0, 100));
        pool = _create(fee, selfRecipient ? bob : community);
        _add(alice, bound(rawA, 10_000, 1e9), bound(rawB, 10_000, 1e9));
        TestAsset input = reverse ? b : a;
        TestAsset output = reverse ? a : b;
        uint256 amount = bound(rawTrade, 1, 1e9);
        uint256 quote = pool.quoteOut(address(input), amount);
        if (quote == 0) {
            vm.prank(bob);
            vm.expectRevert(DadPool.InsufficientLiquidity.selector);
            pool.swap(address(input), amount, 0, block.timestamp);
            assertEq(input.balanceOf(bob), FUNDS);
            return;
        }
        (uint256 x, uint256 y) = pool.getReserves();
        uint256 supply = pool.totalSupply();
        _swap(bob, input, amount);
        uint256 reverseQuote = pool.quoteOut(address(output), quote);
        if (reverseQuote == 0) {
            vm.prank(bob);
            vm.expectRevert(DadPool.InsufficientLiquidity.selector);
            pool.swap(address(output), quote, 0, block.timestamp);
        } else {
            _swap(bob, output, quote);
        }
        // A trader who is also the recipient still cannot come out ahead after collecting.
        (uint256 owedA, uint256 owedB) = pool.pendingFees();
        if (owedA != 0) pool.collectFees(address(a));
        if (owedB != 0) pool.collectFees(address(b));
        assertLe(input.balanceOf(bob), FUNDS, "profitable swap reversal");
        assertEq(pool.totalSupply(), supply);
        (uint256 afterA, uint256 afterB) = pool.getReserves();
        assertGe(afterA * afterB, x * y);
        _assertBacking(afterA, afterB);
    }

    function testFuzz_quotesAreMonotoneAndCannotEmptyEitherReserve(
        uint112 rawA,
        uint112 rawB,
        uint112 rawIn,
        uint16 rawFee,
        bool reverse
    ) public {
        uint256 limit = type(uint112).max;
        uint256 x = bound(rawA, 1001, limit - 2);
        uint256 y = bound(rawB, 1001, limit - 2);
        pool = _create(uint16(bound(rawFee, 0, 100)), address(0));
        a.mint(alice, x);
        b.mint(alice, y);
        _add(alice, x, y);
        uint256 inputReserve = reverse ? y : x;
        uint256 outputReserve = reverse ? x : y;
        address input = reverse ? address(b) : address(a);
        uint256 amount = bound(rawIn, 1, limit - inputReserve - 1);
        uint256 smaller = pool.quoteOut(input, amount);
        uint256 larger = pool.quoteOut(input, amount + 1);
        assertGe(larger, smaller);
        assertLt(larger, outputReserve);

        // The quote is the greatest integer output that respects the fee-adjusted product.
        uint256 adjustedX = inputReserve * 10_000 + amount * (10_000 - pool.swapFeeBps());
        uint256 scaledK = inputReserve * outputReserve * 10_000;
        assertGe(adjustedX * (outputReserve - smaller), scaledK);
        assertLt(adjustedX * (outputReserve - smaller - 1), scaledK);
    }

    function test_feeRoundingImmediatelyBelowAtAndAbovePayoutThreshold() public {
        pool = _create(100, community);
        _add(alice, 1_000_000, 1_000_000);
        uint256[6] memory amounts = [uint256(99), 100, 199, 200, 201, 399];
        uint256[6] memory wholeFees = [uint256(0), 1, 1, 2, 2, 3];
        // Half of each fee, with the sub-unit remainder carried: 0.495, 0.995, 1.99, 1.99, 1.995, 2.99.
        uint256[6] memory payouts = [uint256(0), 0, 1, 1, 1, 2];
        for (uint256 i; i < amounts.length; ++i) {
            (uint256 beforeFee,) = pool.pendingFees();
            uint256 out = pool.quoteOut(address(a), amounts[i]);
            vm.startPrank(bob);
            a.approve(address(pool), amounts[i]);
            vm.expectEmit(true, true, false, true, address(pool));
            emit DadPool.Swap(bob, address(a), amounts[i], out, wholeFees[i] - payouts[i], payouts[i]);
            pool.swap(address(a), amounts[i], out, block.timestamp);
            vm.stopPrank();
            (uint256 afterFee,) = pool.pendingFees();
            assertEq(afterFee - beforeFee, payouts[i]);
        }
        assertEq(a.balanceOf(community), 0);
        // 1,198 units at 1% is 11.98, and half of that is 5.99.
        assertEq(pool.collectFees(address(a)), 5);
        assertEq(a.balanceOf(community), 5);
    }

    function test_zeroAndUint256MaxInputsFailBeforeMovingFunds() public {
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.previewAddLiquidity(0, 1);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.previewAddLiquidity(1, 0);
        vm.expectRevert(DadPool.ReserveLimit.selector);
        pool.previewAddLiquidity(1, type(uint256).max);
        _add(alice, 10_000, 10_000);
        vm.startPrank(alice);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.swap(address(a), 0, 0, block.timestamp);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.removeLiquidity(type(uint256).max, 0, 0, block.timestamp);
        vm.expectRevert(DadPool.ReserveLimit.selector);
        pool.swap(address(b), type(uint256).max, 0, block.timestamp);
        vm.stopPrank();
        _assertBacking(10_000, 10_000);
        assertEq(pool.totalSupply(), 10_000);
    }
}
