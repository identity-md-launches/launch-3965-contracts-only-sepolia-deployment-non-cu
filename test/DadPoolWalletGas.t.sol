// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolTestBase} from "./PoolTestBase.sol";
import {TransferProbe} from "./DadPoolTransfers.t.sol";
import {WalletGas} from "./helpers/WalletGas.sol";

/// @dev The production paths bubble failed token calls instead of silently skipping settlement.
/// Exercise their observable behavior at the minimum successful gas limit with the supplied helper.
contract DadPoolWalletGasTest is PoolTestBase, WalletGas {
    function test_factoryRegistrationAtWalletGas() public {
        assertSameAtWalletGas(
            bob,
            address(factory),
            abi.encodeCall(factory.createPool, (address(a), address(b), 100, community, DID, "Other", "ORG"))
        );
        assertEq(factory.allPoolsLength(), 1);
        assertEq(factory.poolsCreated(bob), 0);
    }

    function test_firstAndSubsequentDepositsAtWalletGas() public {
        vm.startPrank(alice);
        a.approve(address(pool), 10_000);
        b.approve(address(pool), 30_000);
        vm.stopPrank();
        assertSameAtWalletGas(
            alice, address(pool), abi.encodeCall(pool.addLiquidity, (10_000, 30_000, 1, block.timestamp))
        );
        assertEq(pool.totalSupply(), 0);
        _assertBacking(0, 0);

        _add(alice, 10_000, 30_000);
        vm.startPrank(bob);
        a.approve(address(pool), 4_000);
        b.approve(address(pool), 5_000);
        vm.stopPrank();
        assertSameAtWalletGas(
            bob, address(pool), abi.encodeCall(pool.addLiquidity, (4_000, 5_000, 1, block.timestamp))
        );
        assertEq(pool.balanceOf(bob), 0);
        _assertBacking(10_000, 30_000);
    }

    function test_bothSwapDirectionsWithRecipientAtWalletGas() public {
        _add(alice, 10_000 ether, 40_000 ether);
        vm.startPrank(bob);
        a.approve(address(pool), 1 ether);
        b.approve(address(pool), 1 ether);
        vm.stopPrank();
        assertSameAtWalletGas(
            bob, address(pool), abi.encodeCall(pool.swap, (address(a), 1 ether, 1, block.timestamp))
        );
        assertSameAtWalletGas(
            bob, address(pool), abi.encodeCall(pool.swap, (address(b), 1 ether, 1, block.timestamp))
        );
        assertEq(a.balanceOf(community), 0);
        assertEq(b.balanceOf(community), 0);
        _assertBacking(10_000 ether, 40_000 ether);
    }

    function test_feeCollectionAtWalletGas() public {
        _add(alice, 10_000 ether, 40_000 ether);
        _swap(bob, a, 1 ether);
        _swap(bob, b, 1 ether);
        assertSameAtWalletGas(carol, address(pool), abi.encodeCall(pool.collectFees, (address(a))));
        assertSameAtWalletGas(carol, address(pool), abi.encodeCall(pool.collectFees, (address(b))));
        (uint256 owedA, uint256 owedB) = pool.pendingFees();
        assertEq(owedA, 0.0015 ether);
        assertEq(owedB, 0.0015 ether);
    }

    function test_swapWithoutPayoutAtWalletGas() public {
        pool = _create(100, address(0));
        _add(alice, 10_000, 40_000);
        vm.prank(bob);
        a.approve(address(pool), 300);
        assertSameAtWalletGas(
            bob, address(pool), abi.encodeCall(pool.swap, (address(a), 300, 1, block.timestamp))
        );
        _assertBacking(10_000, 40_000);
    }

    function test_partialAndFullWithdrawalAtWalletGas() public {
        uint256 shares = _add(alice, 10_000, 40_000);
        assertSameAtWalletGas(
            alice, address(pool), abi.encodeCall(pool.removeLiquidity, (1, 0, 0, block.timestamp))
        );
        assertSameAtWalletGas(
            alice, address(pool), abi.encodeCall(pool.removeLiquidity, (shares, 1, 1, block.timestamp))
        );
        assertEq(pool.balanceOf(alice), shares);
        _assertBacking(10_000, 40_000);
    }

    function test_twoAssetSurplusRecoveryAtWalletGas() public {
        _add(alice, 10_000, 10_000);
        vm.startPrank(bob);
        a.transfer(address(pool), 123);
        b.transfer(address(pool), 456);
        vm.stopPrank();
        assertSameAtWalletGas(carol, address(pool), abi.encodeCall(pool.skimSurplus, ()));
        assertEq(a.balanceOf(address(pool)), 10_123);
        assertEq(b.balanceOf(address(pool)), 10_456);
        assertEq(a.balanceOf(carol), FUNDS);
        assertEq(b.balanceOf(carol), FUNDS);
    }

    function test_noReturnTokenSettlementAtWalletGas() public {
        TransferProbe probe = new TransferProbe();
        a = probe;
        _fund(alice);
        pool = _create(100, community);
        probe.configure(pool, alice, TransferProbe.Mode.NoReturn);
        vm.startPrank(alice);
        a.approve(address(pool), 10_000);
        b.approve(address(pool), 10_000);
        vm.stopPrank();
        assertSameAtWalletGas(
            alice, address(pool), abi.encodeCall(pool.addLiquidity, (10_000, 10_000, 1, block.timestamp))
        );
        _add(alice, 10_000, 10_000);
        probe.configure(pool, address(pool), TransferProbe.Mode.NoReturn);
        assertSameAtWalletGas(
            alice, address(pool), abi.encodeCall(pool.removeLiquidity, (9_000, 9_000, 9_000, block.timestamp))
        );
        _assertBacking(10_000, 10_000);
    }
}
