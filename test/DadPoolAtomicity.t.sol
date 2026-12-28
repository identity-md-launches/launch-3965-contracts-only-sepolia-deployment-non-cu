// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolTestBase, TestAsset} from "./PoolTestBase.sol";
import {HostileAsset} from "./helpers/HostileAsset.sol";
import {DadPool} from "src/DadPool.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

contract DadPoolAtomicityTest is PoolTestBase {
    function setUp() public override {
        super.setUp();
        a = new HostileAsset();
        b = new HostileAsset();
        _fund(alice);
        _fund(bob);
        pool = _create(100, community);
        vm.startPrank(alice);
        a.approve(address(pool), 1_000_000);
        b.approve(address(pool), 1_000_000);
        vm.stopPrank();
        vm.startPrank(bob);
        a.approve(address(pool), 1_000_000);
        b.approve(address(pool), 1_000_000);
        vm.stopPrank();
    }

    /// @dev The second pull happens after the first token transfer and both LP mints.
    function test_firstMintRollsBackOnEveryMalformedSecondLeg() public {
        for (uint256 i = 1; i <= 5; ++i) {
            HostileAsset.Mode mode = HostileAsset.Mode(i);
            HostileAsset(address(b)).configure(bob, mode);
            bytes32 beforeState = _stateHash();
            vm.prank(bob);
            vm.expectRevert(_error(mode, address(b), bob, address(pool), 30_000));
            pool.addLiquidity(10_000, 30_000, 1, block.timestamp);
            assertEq(_stateHash(), beforeState, "initial transfer, approval or mint survived revert");
            assertEq(pool.totalSupply(), 0);
            assertEq(pool.balanceOf(pool.DEAD()), 0);
        }

        HostileAsset(address(b)).configure(bob, HostileAsset.Mode.Normal);
        vm.prank(bob);
        pool.addLiquidity(10_000, 30_000, 1, block.timestamp);
        assertEq(pool.balanceOf(pool.DEAD()), 1000);
        _assertBacking(10_000, 30_000);
    }

    function test_subsequentDepositRollsBackOnMalformedSecondLeg() public {
        _add(alice, 10_000, 10_000);
        for (uint256 i = 1; i <= 5; ++i) {
            HostileAsset.Mode mode = HostileAsset.Mode(i);
            HostileAsset(address(b)).configure(bob, mode);
            bytes32 beforeState = _stateHash();
            vm.prank(bob);
            vm.expectRevert(_error(mode, address(b), bob, address(pool), 2_000));
            pool.addLiquidity(2_000, 2_000, 1, block.timestamp);
            assertEq(_stateHash(), beforeState);
        }
    }

    function test_swapOutputFailureRevertsInputAndAccruedLocalFee() public {
        _add(alice, 10_000, 30_000);
        uint256 out = pool.quoteOut(address(a), 1_000);
        for (uint256 i = 1; i <= 5; ++i) {
            HostileAsset.Mode mode = HostileAsset.Mode(i);
            HostileAsset(address(b)).configure(address(pool), mode);
            bytes32 beforeState = _stateHash();
            vm.prank(bob);
            vm.expectRevert(_error(mode, address(b), address(pool), bob, out));
            pool.swap(address(a), 1_000, out, block.timestamp);
            assertEq(_stateHash(), beforeState, "swap input or fee escaped rollback");
        }
        assertEq(a.balanceOf(community), 0);
        assertEq(a.allowance(bob, address(pool)), 1_000_000);
    }

    /// @dev Swaps only accrue the recipient's share, so a failing payout is confined to collectFees. The
    /// recipient alone gains from an excess credit: the pool's debit is still exact.
    function test_feePayoutFailureLeavesTheAccruedShareCollectable() public {
        _add(alice, 10_000, 10_000);
        HostileAsset(address(a)).configure(address(pool), HostileAsset.Mode.RevertTransfer);
        uint256 out = _swap(bob, a, 1_000);
        for (uint256 i = 1; i <= 5; ++i) {
            HostileAsset.Mode mode = HostileAsset.Mode(i);
            if (mode == HostileAsset.Mode.OverCredit) continue;
            HostileAsset(address(a)).configure(address(pool), mode);
            bytes32 beforeState = _stateHash();
            vm.prank(bob);
            vm.expectRevert(_error(mode, address(a), address(pool), community, 5));
            pool.collectFees(address(a));
            assertEq(_stateHash(), beforeState);
        }
        HostileAsset(address(a)).configure(address(pool), HostileAsset.Mode.OverCredit);
        assertEq(pool.collectFees(address(a)), 5);
        assertEq(a.balanceOf(community), 6);
        assertEq(a.balanceOf(address(pool)), 10_995);
        _assertBacking(10_995, 10_000 - out);
    }

    function test_lastWithdrawalRollsBackFirstPayoutAndBurnOnSecondLegFailure() public {
        uint256 shares = _add(alice, 10_000, 10_000);
        for (uint256 i = 1; i <= 5; ++i) {
            HostileAsset.Mode mode = HostileAsset.Mode(i);
            if (mode == HostileAsset.Mode.OverCredit) continue;
            HostileAsset(address(b)).configure(address(pool), mode);
            bytes32 beforeState = _stateHash();
            vm.prank(alice);
            vm.expectRevert(_error(mode, address(b), address(pool), alice, 9_000));
            pool.removeLiquidity(shares, 9_000, 9_000, block.timestamp);
            assertEq(_stateHash(), beforeState, "first payout or LP burn survived revert");
        }
        HostileAsset(address(b)).configure(address(pool), HostileAsset.Mode.Normal);
        vm.prank(alice);
        pool.removeLiquidity(shares / 2, 4_500, 4_500, block.timestamp);
        _assertBacking(5_500, 5_500);

        // An exit requires the pool's own debit to be exact. Extra units a token hands the LP cost it nothing.
        HostileAsset(address(b)).configure(address(pool), HostileAsset.Mode.OverCredit);
        vm.prank(alice);
        pool.removeLiquidity(shares / 2, 4_500, 4_500, block.timestamp);
        assertEq(b.balanceOf(alice), FUNDS - 10_000 + 9_001);
        assertEq(pool.totalSupply(), 1000);
        _assertBacking(1000, 1000);
    }

    function test_surplusSkimCannotPartiallySettle() public {
        _add(alice, 10_000, 10_000);
        vm.startPrank(bob);
        a.transfer(address(pool), 123);
        b.transfer(address(pool), 456);
        vm.stopPrank();
        for (uint256 i = 1; i <= 5; ++i) {
            HostileAsset.Mode mode = HostileAsset.Mode(i);
            HostileAsset(address(b)).configure(address(pool), mode);
            bytes32 beforeState = _stateHash();
            vm.prank(carol);
            vm.expectRevert(_error(mode, address(b), address(pool), carol, 456));
            pool.skimSurplus();
            assertEq(_stateHash(), beforeState);
        }
        HostileAsset(address(b)).configure(address(pool), HostileAsset.Mode.Normal);
        vm.prank(carol);
        pool.skimSurplus();
        assertEq(a.balanceOf(carol), 123);
        assertEq(b.balanceOf(carol), 456);
        _assertBacking(10_000, 10_000);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.skimSurplus();
    }

    function test_missingSecondAllowanceDoesNotConsumeFirstApprovalOrMint() public {
        vm.prank(bob);
        b.approve(address(pool), 9_999);
        bytes32 beforeState = _stateHash();
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientAllowance.selector, address(pool), 9_999, 10_000
            )
        );
        pool.addLiquidity(10_000, 10_000, 1, block.timestamp);
        assertEq(_stateHash(), beforeState);
    }

    function test_insufficientInputBalanceRestoresReservesFeesAndAllowance() public {
        _add(alice, 10_000, 10_000);
        HostileAsset(address(a)).burnForTest(bob, FUNDS - 999);
        bytes32 beforeState = _stateHash();
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, bob, 999, 1000)
        );
        pool.swap(address(a), 1000, 1, block.timestamp);
        assertEq(_stateHash(), beforeState);
    }

    function test_preexistingReserveDeficitCannotBeHiddenByDonationToOtherAsset() public {
        _add(alice, 10_000, 10_000);
        HostileAsset(address(a)).burnForTest(address(pool), 1);
        vm.prank(bob);
        b.transfer(address(pool), 500);
        bytes32 beforeState = _stateHash();
        vm.prank(carol);
        vm.expectRevert(DadPool.ReserveDeficit.selector);
        pool.skimSurplus();
        assertEq(_stateHash(), beforeState);

        vm.prank(bob);
        vm.expectRevert(DadPool.ReserveDeficit.selector);
        pool.swap(address(b), 1000, 1, block.timestamp);
        assertEq(_stateHash(), beforeState);
        vm.prank(bob);
        vm.expectRevert(DadPool.ReserveDeficit.selector);
        pool.addLiquidity(1000, 1000, 1, block.timestamp);
        assertEq(_stateHash(), beforeState);

        // Restoring the lost backing makes the unrelated surplus independently recoverable.
        vm.prank(bob);
        a.transfer(address(pool), 1);
        vm.prank(carol);
        pool.skimSurplus();
        assertEq(b.balanceOf(carol), 500);
        _assertBacking(10_000, 10_000);
    }

    function _error(HostileAsset.Mode mode, address asset, address from, address to, uint256 amount)
        private
        pure
        returns (bytes memory)
    {
        if (mode == HostileAsset.Mode.RevertTransfer) {
            return abi.encodeWithSelector(HostileAsset.TransferBlocked.selector, from, to, amount);
        }
        if (mode == HostileAsset.Mode.InvalidBoolean) {
            return abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, asset);
        }
        return abi.encodeWithSelector(DadPool.InexactTransfer.selector, asset);
    }

    function _stateHash() private view returns (bytes32) {
        (uint256 x, uint256 y) = pool.getReserves();
        (uint256 owedA, uint256 owedB) = pool.pendingFees();
        bytes32 state =
            keccak256(abi.encode(x, y, owedA, owedB, pool.totalSupply(), a.totalSupply(), b.totalSupply()));
        address[6] memory accounts = [address(pool), alice, bob, carol, community, pool.DEAD()];
        for (uint256 i; i < accounts.length; ++i) {
            address who = accounts[i];
            state = keccak256(
                abi.encode(
                    state,
                    a.balanceOf(who),
                    b.balanceOf(who),
                    pool.balanceOf(who),
                    a.allowance(who, address(pool)),
                    b.allowance(who, address(pool))
                )
            );
        }
        return state;
    }
}
