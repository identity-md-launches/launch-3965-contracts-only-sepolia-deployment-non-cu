// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {PoolTestBase, TestAsset} from "./PoolTestBase.sol";
import {DadPool} from "../src/DadPool.sol";

/// @dev Exercise either transfer direction, including callbacks before the token edits its own ledger.
contract TransferProbe is TestAsset {
    enum Mode {
        Normal,
        ShortCredit,
        ExtraDebit,
        NoMove,
        ReturnsFalse,
        NoReturn,
        Callback,
        ReduceOtherAsset
    }

    Mode private mode;
    address private triggerFrom;
    DadPool private target;
    uint256 public callbacks;
    uint256 public observedA;
    uint256 public observedB;
    uint256 public observedSupply;

    constructor() TestAsset("probe") {}

    function configure(DadPool pool, address from, Mode behavior) external {
        target = pool;
        triggerFrom = from;
        mode = behavior;
    }

    function reduceBalance(address user) external {
        _burn(user, 1);
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (from != triggerFrom || mode == Mode.Normal) {
            super._update(from, to, amount);
            return;
        }

        if (mode == Mode.ShortCredit) {
            super._update(from, address(0), 1);
            super._update(from, to, amount - 1);
            return;
        }
        if (mode == Mode.ExtraDebit) super._update(from, address(0), 1);
        if (mode == Mode.NoMove) return;
        if (mode == Mode.Callback) _probeGuard();
        if (mode == Mode.ReduceOtherAsset) TransferProbe(target.tokenB()).reduceBalance(address(target));
        super._update(from, to, amount);

        if (mode == Mode.ReturnsFalse) {
            assembly ("memory-safe") {
                mstore(0, 0)
                return(0, 32)
            }
        }
        if (mode == Mode.NoReturn) {
            assembly ("memory-safe") { return(0, 0) }
        }
    }

    function _probeGuard() private {
        _mustBeGuarded(abi.encodeCall(target.addLiquidity, (1, 1, 0, block.timestamp)));
        _mustBeGuarded(abi.encodeCall(target.removeLiquidity, (1, 0, 0, block.timestamp)));
        _mustBeGuarded(abi.encodeCall(target.swap, (address(this), 1, 0, block.timestamp)));
        _mustBeGuarded(abi.encodeCall(target.skimSurplus, ()));
        _mustBeGuarded(abi.encodeCall(target.collectFees, (address(this))));
        _mustBeGuarded(abi.encodeCall(target.syncDeficit, ()));
        (observedA, observedB) = target.getReserves();
        observedSupply = target.totalSupply();
        ++callbacks;
    }

    function _mustBeGuarded(bytes memory payload) private {
        (bool success, bytes memory reason) = address(target).call(payload);
        require(
            !success && bytes4(reason) == ReentrancyGuard.ReentrancyGuardReentrantCall.selector, "unguarded"
        );
    }
}

contract DadPoolTransfersTest is PoolTestBase {
    TransferProbe private probe;

    function setUp() public override {
        super.setUp();
        probe = new TransferProbe();
        a = probe;
        b = new TransferProbe();
        _fund(alice);
        _fund(bob);
        pool = _create(100, community);
    }

    function _expectInexact() private {
        vm.expectRevert(abi.encodeWithSelector(DadPool.InexactTransfer.selector, address(probe)));
    }

    function test_firstDepositRejectsTaxSurchargeAndMissingTransferWithoutPremine() public {
        for (uint256 i = 1; i <= 3; ++i) {
            probe.configure(pool, alice, TransferProbe.Mode(i));
            vm.startPrank(alice);
            a.approve(address(pool), 10 ether);
            b.approve(address(pool), 10 ether);
            _expectInexact();
            pool.addLiquidity(10 ether, 10 ether, 1, block.timestamp);
            vm.stopPrank();
            assertEq(pool.totalSupply(), 0);
            assertEq(pool.balanceOf(pool.DEAD()), 0);
            assertEq(a.balanceOf(alice), FUNDS);
            _assertBacking(0, 0);
        }
    }

    function test_taxOnSecondDepositLegRevertsFirstLegAndMint() public {
        _add(alice, 10 ether, 10 ether);
        TransferProbe(address(b)).configure(pool, bob, TransferProbe.Mode.ShortCredit);
        vm.startPrank(bob);
        a.approve(address(pool), 1 ether);
        b.approve(address(pool), 1 ether);
        vm.expectRevert(abi.encodeWithSelector(DadPool.InexactTransfer.selector, address(b)));
        pool.addLiquidity(1 ether, 1 ether, 1, block.timestamp);
        vm.stopPrank();
        _assertBacking(10 ether, 10 ether);
        assertEq(a.balanceOf(bob), FUNDS);
        assertEq(pool.totalSupply(), 10 ether);
        assertEq(pool.balanceOf(bob), 0);
    }

    function test_taxOnSwapInputOrOutputRevertsAllEffects() public {
        _add(alice, 10 ether, 10 ether);
        probe.configure(pool, bob, TransferProbe.Mode.ShortCredit);
        vm.startPrank(bob);
        a.approve(address(pool), 1 ether);
        b.approve(address(pool), 1 ether);
        _expectInexact();
        pool.swap(address(a), 1 ether, 1, block.timestamp);
        vm.stopPrank();

        // A trader's output must arrive in full: the quote and minOut are in units the pool sends.
        probe.configure(pool, address(pool), TransferProbe.Mode.ShortCredit);
        vm.startPrank(bob);
        _expectInexact();
        pool.swap(address(b), 1 ether, 1, block.timestamp);
        vm.stopPrank();
        _assertBacking(10 ether, 10 ether);
        assertEq(a.balanceOf(community), 0);
        assertEq(b.balanceOf(community), 0);
        assertEq(a.balanceOf(bob), FUNDS);
        assertEq(b.balanceOf(bob), FUNDS);
        (uint256 owedA, uint256 owedB) = pool.pendingFees();
        assertEq(owedA + owedB, 0);
    }

    /// @dev The exit freeze: a token that starts crediting receivers short must not lock either reserve.
    function test_lpCanExitWhenTokenStartsCreditingReceiversShort() public {
        uint256 shares = _add(alice, 10 ether, 10 ether);
        probe.configure(pool, address(pool), TransferProbe.Mode.ShortCredit);

        // The minima are measured against what actually arrived, so the LP is never surprised.
        vm.startPrank(alice);
        vm.expectRevert(DadPool.Slippage.selector);
        pool.removeLiquidity(1 ether, 1 ether, 1 ether, block.timestamp);
        assertEq(pool.balanceOf(alice), shares);

        (uint256 outA, uint256 outB) = pool.removeLiquidity(1 ether, 1 ether - 1, 1 ether, block.timestamp);
        assertEq(outA, 1 ether);
        assertEq(outB, 1 ether);
        assertEq(a.balanceOf(alice), FUNDS - 10 ether + 1 ether - 1);
        assertEq(b.balanceOf(alice), FUNDS - 10 ether + 1 ether);
        _assertBacking(9 ether, 9 ether);

        pool.removeLiquidity(shares - 1 ether, 0, 0, block.timestamp);
        vm.stopPrank();
        assertEq(pool.balanceOf(alice), 0);
        assertEq(pool.totalSupply(), 1000);
        _assertBacking(1000, 1000);
    }

    /// @dev Swaps no longer transfer to the recipient, so a taxed payout only reduces what it collects.
    function test_shortCreditedFeePayoutAffectsOnlyTheRecipient() public {
        _add(alice, 10 ether, 10 ether);
        probe.configure(pool, address(pool), TransferProbe.Mode.ShortCredit);
        uint256 out = _swap(bob, a, 1 ether);
        _assertBacking(11 ether - 0.005 ether, 10 ether - out);
        assertEq(pool.collectFees(address(a)), 0.005 ether);
        assertEq(a.balanceOf(community), 0.005 ether - 1);
        _assertBacking(11 ether - 0.005 ether, 10 ether - out);
        assertEq(a.balanceOf(address(pool)), 11 ether - 0.005 ether);
    }

    function test_surchargeOnFeePayoutRollsBackCollection() public {
        _add(alice, 10 ether, 10 ether);
        _swap(bob, a, 1 ether);
        probe.configure(pool, address(pool), TransferProbe.Mode.ExtraDebit);
        _expectInexact();
        pool.collectFees(address(a));
        (uint256 owedA,) = pool.pendingFees();
        assertEq(owedA, 0.005 ether);
        assertEq(a.balanceOf(community), 0);
    }

    function test_surchargeOnWithdrawalRollsBackBurn() public {
        uint256 shares = _add(alice, 10 ether, 10 ether);
        probe.configure(pool, address(pool), TransferProbe.Mode.ExtraDebit);
        vm.prank(alice);
        _expectInexact();
        pool.removeLiquidity(shares, 0, 0, block.timestamp);
        assertEq(pool.balanceOf(alice), shares);
        _assertBacking(10 ether, 10 ether);
    }

    function test_safeTransferAcceptsNoReturnOnlyWhenBalancesMatch() public {
        probe.configure(pool, alice, TransferProbe.Mode.NoReturn);
        _add(alice, 10 ether, 10 ether);
        probe.configure(pool, address(pool), TransferProbe.Mode.NoReturn);
        vm.prank(alice);
        pool.removeLiquidity(1 ether, 1 ether, 1 ether, block.timestamp);
        _assertBacking(9 ether, 9 ether);
    }

    function test_safeTransferRejectsFalseEvenIfTokenChangedBalances() public {
        bytes memory failure = abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(a));
        probe.configure(pool, alice, TransferProbe.Mode.ReturnsFalse);
        vm.startPrank(alice);
        a.approve(address(pool), 10 ether);
        vm.expectRevert(failure);
        pool.addLiquidity(10 ether, 10 ether, 1, block.timestamp);
        vm.stopPrank();
        _assertBacking(0, 0);

        probe.configure(pool, address(pool), TransferProbe.Mode.ReturnsFalse);
        _add(alice, 10 ether, 10 ether);
        vm.prank(alice);
        vm.expectRevert(failure);
        pool.removeLiquidity(1 ether, 1 ether, 1 ether, block.timestamp);
        _assertBacking(10 ether, 10 ether);
    }

    function test_crossTokenBalanceLossCannotSilentlyUndercollateralizePool() public {
        _add(alice, 10 ether, 10 ether);
        probe.configure(pool, bob, TransferProbe.Mode.ReduceOtherAsset);
        vm.startPrank(bob);
        a.approve(address(pool), 1 ether);
        vm.expectRevert(DadPool.ReserveDeficit.selector);
        pool.swap(address(a), 1 ether, 1, block.timestamp);
        vm.stopPrank();
        _assertBacking(10 ether, 10 ether);
    }

    function test_allCallbacksSeeCommittedEffectsAndCannotReenterAnyOperation() public {
        probe.configure(pool, alice, TransferProbe.Mode.Callback);
        _add(alice, 10 ether, 10 ether);
        _checkObservation(1);

        probe.configure(pool, bob, TransferProbe.Mode.Callback);
        _swap(bob, a, 1 ether);
        _checkObservation(2);

        probe.configure(pool, address(pool), TransferProbe.Mode.Callback);
        _swap(bob, b, 1 ether);
        _checkObservation(3);

        vm.prank(alice);
        pool.removeLiquidity(1 ether, 0, 0, block.timestamp);
        _checkObservation(4);

        vm.prank(bob);
        a.transfer(address(pool), 100);
        pool.skimSurplus();
        _checkObservation(5);

        pool.collectFees(address(a));
        _checkObservation(6);
    }

    function _checkObservation(uint256 expectedCount) private view {
        assertEq(probe.callbacks(), expectedCount);
        (uint256 x, uint256 y) = pool.getReserves();
        assertEq(probe.observedA(), x);
        assertEq(probe.observedB(), y);
        assertEq(probe.observedSupply(), pool.totalSupply());
    }
}
