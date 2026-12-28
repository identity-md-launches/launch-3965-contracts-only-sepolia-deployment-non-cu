// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolTestBase} from "./PoolTestBase.sol";
import {DadPool} from "src/DadPool.sol";
import {DadPoolFactory} from "src/DadPoolFactory.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

contract DadPoolAuthorizationTest is PoolTestBase {
    function test_unapprovedAndRevokedLPTransfersCannotMoveWithdrawalRights() public {
        _add(alice, 10_000, 10_000);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, bob, 0, 1));
        pool.transferFrom(alice, bob, 1);

        vm.prank(alice);
        pool.approve(bob, 1000);
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, bob, 1000, 1001)
        );
        pool.transferFrom(alice, bob, 1001);
        assertEq(pool.allowance(alice, bob), 1000);

        vm.prank(alice);
        pool.approve(bob, 0);
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, bob, 0, 1000)
        );
        pool.transferFrom(alice, bob, 1000);
        assertEq(pool.balanceOf(alice), 9000);
        assertEq(pool.balanceOf(bob), 0);
        _assertBacking(10_000, 10_000);
    }

    function test_allowanceDoesNotAuthorizeBurningAnotherHoldersShares() public {
        _add(alice, 10_000, 10_000);
        vm.prank(alice);
        pool.approve(bob, type(uint256).max);
        vm.startPrank(bob);
        vm.expectRevert(DadPool.InsufficientLiquidity.selector);
        pool.removeLiquidity(9000, 0, 0, block.timestamp);
        assertTrue(pool.transferFrom(alice, bob, 1000));
        pool.removeLiquidity(1000, 1000, 1000, block.timestamp);
        vm.stopPrank();
        assertEq(pool.allowance(alice, bob), type(uint256).max);
        assertEq(pool.balanceOf(alice), 8000);
        assertEq(pool.balanceOf(bob), 0);
        assertEq(a.balanceOf(bob), FUNDS + 1000);
        assertEq(b.balanceOf(bob), FUNDS + 1000);
        _assertBacking(9000, 9000);
    }

    function test_deadLockCannotBeDelegatedAndIssuingPoolCannotReceiveApprovedShares() public {
        _add(alice, 10_000, 10_000);
        address dead = pool.DEAD();
        vm.prank(dead);
        pool.approve(bob, 1000);
        vm.prank(bob);
        vm.expectRevert(DadPool.LockedShares.selector);
        pool.transferFrom(dead, bob, 1000);
        assertEq(pool.allowance(dead, bob), 1000);

        vm.prank(alice);
        pool.approve(bob, 500);
        vm.prank(bob);
        vm.expectRevert(DadPool.LockedShares.selector);
        pool.transferFrom(alice, address(pool), 500);
        assertEq(pool.allowance(alice, bob), 500);
        assertEq(pool.balanceOf(dead), 1000);
        assertEq(pool.balanceOf(address(pool)), 0);
        assertEq(pool.totalSupply(), 10_000);
    }

    function test_receiptSelfTransfersAndZeroTransfersCannotMintOrBurnClaims() public {
        _add(alice, 10_000, 10_000);
        vm.startPrank(alice);
        assertTrue(pool.transfer(alice, 9000));
        assertTrue(pool.transfer(bob, 0));
        pool.approve(bob, 500);
        vm.stopPrank();
        vm.prank(bob);
        assertTrue(pool.transferFrom(alice, alice, 500));
        assertEq(pool.allowance(alice, bob), 0);
        assertEq(pool.balanceOf(alice), 9000);
        assertEq(pool.balanceOf(bob), 0);
        assertEq(pool.totalSupply(), 10_000);
        _assertBacking(10_000, 10_000);
    }

    function test_invalidLPDestinationsAndOverspendLeaveSupplyIntact() public {
        _add(alice, 10_000, 10_000);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InvalidReceiver.selector, address(0)));
        pool.transfer(address(0), 1);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InvalidSpender.selector, address(0)));
        pool.approve(address(0), 1);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, alice, 9000, 9001)
        );
        pool.transfer(bob, 9001);
        vm.stopPrank();
        assertEq(pool.balanceOf(alice), 9000);
        assertEq(pool.totalSupply(), 10_000);
        _assertBacking(10_000, 10_000);
    }

    function test_failedCreationDoesNotConsumeCreatorNonceOrAlterOtherEntries() public {
        bytes32 salt = keccak256(abi.encode(bob, uint256(0)));
        bytes32 initHash = keccak256(
            bytes.concat(
                type(DadPool).creationCode, abi.encode(address(a), address(b), uint16(100), carol, DID)
            )
        );
        address predicted = vm.computeCreate2Address(salt, initHash, address(factory));
        vm.startPrank(bob);
        vm.expectRevert(DadPool.InvalidDid.selector);
        factory.createPool(address(a), address(b), 100, carol, bytes32(0), "B", "B");
        vm.expectRevert(DadPool.FeeTooHigh.selector);
        factory.createPool(address(a), address(b), 101, carol, DID, "B", "B");
        vm.expectRevert(DadPoolFactory.EmptyLabel.selector);
        factory.createPool(address(a), address(b), 100, carol, DID, "B", "");
        vm.stopPrank();
        assertEq(factory.poolsCreated(bob), 0);
        assertEq(factory.poolsCreated(alice), 1);
        assertEq(factory.allPoolsLength(), 1);
        assertFalse(factory.isPool(predicted));
        assertEq(predicted.code.length, 0);
        (string memory name, string memory symbol) = factory.poolMetadata(address(pool));
        assertEq(name, "Garden");
        assertEq(symbol, "GRDN");

        vm.prank(bob);
        address created = factory.createPool(address(a), address(b), 100, carol, DID, "B", "B");
        assertEq(created, predicted);
        assertEq(factory.poolsCreated(bob), 1);
        assertTrue(factory.isPool(created));
        assertEq(factory.allPools(1), created);
    }

    function testFuzz_everyFeeAboveCapIsRejectedWithoutRegistryMutation(uint16 rawFee) public {
        uint16 fee = uint16(bound(rawFee, 101, type(uint16).max));
        vm.prank(bob);
        vm.expectRevert(DadPool.FeeTooHigh.selector);
        _create(fee, community);
        assertEq(factory.poolsCreated(bob), 0);
        assertEq(factory.allPoolsLength(), 1);
        assertEq(factory.totalSupply(), 0);
    }

    function testFuzz_registryLabelsDoNotReplaceReceiptIdentity(bytes32 rawName, bytes32 rawSymbol) public {
        string memory name = string(abi.encodePacked(rawName, rawName, rawName));
        string memory symbol = string(abi.encodePacked(rawSymbol));
        vm.prank(bob);
        DadPool second = DadPool(factory.createPool(address(b), address(a), 0, address(0), DID, name, symbol));
        (string memory storedName, string memory storedSymbol) = factory.poolMetadata(address(second));
        assertEq(bytes(storedName), bytes(name));
        assertEq(bytes(storedSymbol), bytes(symbol));
        assertEq(second.name(), "D@D Liquidity Share");
        assertEq(second.symbol(), "DLP");
        assertEq(second.tokenA(), address(b));
        assertEq(second.tokenB(), address(a));
        assertEq(second.totalSupply(), 0);
        assertEq(factory.poolsCreated(bob), 1);
    }

    function test_registryAndPoolRejectNativePayments() public {
        vm.deal(bob, 2);
        vm.startPrank(bob);
        (bool paidFactory,) = address(factory).call{value: 1}("");
        (bool paidPool,) = address(pool).call{value: 1}("");
        vm.stopPrank();
        assertFalse(paidFactory);
        assertFalse(paidPool);
        assertEq(bob.balance, 2);
        assertEq(address(factory).balance, 0);
        assertEq(address(pool).balance, 0);
    }
}
