// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolTestBase} from "./PoolTestBase.sol";
import {DadPoolFactory} from "../src/DadPoolFactory.sol";
import {DadPool} from "../src/DadPool.sol";

contract DadPoolFactoryTest is PoolTestBase {
    function test_factoryIsOnlyARegistryAndLPHasNoPremine() public {
        assertEq(factory.symbol(), "DPFL");
        assertEq(factory.totalSupply(), 0);
        assertTrue(factory.isPool(address(pool)));
        assertFalse(factory.isPool(address(a)));
        assertEq(factory.allPools(0), address(pool));
        assertEq(factory.allPoolsLength(), 1);
        (string memory name, string memory symbol) = factory.poolMetadata(address(pool));
        assertEq(name, "Garden");
        assertEq(symbol, "GRDN");
        assertEq(pool.name(), "D@D Liquidity Share");
        assertEq(pool.symbol(), "DLP");
        assertEq(pool.decimals(), 18);
        assertEq(pool.totalSupply(), 0);
        assertEq(pool.balanceOf(pool.DEAD()), 0);
        assertEq(pool.tokenA(), address(a));
        assertEq(pool.tokenB(), address(b));
        assertEq(pool.feeRecipient(), community);
        assertEq(pool.swapFeeBps(), 30);
        assertEq(pool.dadDidHash(), DID);
        _assertBacking(0, 0);

        _absent(address(factory), abi.encodeWithSignature("transfer(address,uint256)", alice, 0));
        _absent(address(factory), abi.encodeWithSignature("approve(address,uint256)", alice, 0));
        _absent(address(factory), abi.encodeWithSignature("balanceOf(address)", alice));
    }

    function test_permissionlessRepeatedPairsIndependentRegistryEntriesAndFees() public {
        _add(alice, 10 ether, 40 ether);
        vm.startPrank(bob);
        DadPool copy = _create(30, community);
        bytes32 secondDid = keccak256("second organization");
        bytes32 salt = keccak256(abi.encode(bob, uint256(1)));
        bytes32 initHash = keccak256(
            bytes.concat(
                type(DadPool).creationCode, abi.encode(address(b), address(a), uint16(100), carol, secondDid)
            )
        );
        address predicted = vm.computeCreate2Address(salt, initHash, address(factory));
        vm.expectEmit(true, true, true, true, address(factory));
        emit DadPoolFactory.PoolCreated(predicted, bob, secondDid, address(b), address(a), 100, carol);
        DadPool second =
            DadPool(factory.createPool(address(b), address(a), 100, carol, secondDid, "Second", "S"));
        assertEq(address(second), predicted);
        b.approve(address(second), 100 ether);
        a.approve(address(second), 100 ether);
        second.addLiquidity(90 ether, 90 ether, 1, block.timestamp);
        second.swap(address(b), 10 ether, 1, block.timestamp);
        vm.stopPrank();

        assertEq(factory.allPoolsLength(), 3);
        assertEq(factory.allPools(1), address(copy));
        assertEq(factory.allPools(2), address(second));
        assertTrue(factory.isPool(address(copy)));
        assertTrue(factory.isPool(address(second)));
        assertTrue(address(copy) != address(pool));
        assertEq(copy.totalSupply(), 0);
        assertEq(second.dadDidHash(), secondDid);
        assertEq(second.tokenA(), address(b));
        assertEq(second.tokenB(), address(a));
        assertEq(second.feeRecipient(), carol);
        (uint256 owedToCarol,) = second.pendingFees();
        assertEq(owedToCarol, 0.05 ether);
        assertEq(second.collectFees(address(b)), 0.05 ether);
        assertEq(b.balanceOf(carol), FUNDS + 0.05 ether);
        assertEq(b.balanceOf(community), 0);
        assertEq(b.balanceOf(address(factory)), 0);
        assertEq(pool.totalSupply(), 20 ether);
        _assertBacking(10 ether, 40 ether);
    }

    function test_interveningRegistrationCannotRedirectAnotherCreatorsApprovals() public {
        uint256 beforeRegistration = vm.snapshotState();
        vm.prank(bob);
        address expected = address(_create(30, community));
        assertTrue(vm.revertToState(beforeRegistration));
        vm.prank(carol);
        DadPool unrelated = _create(30, community);
        assertTrue(address(unrelated) != expected);
        vm.prank(bob);
        assertEq(address(_create(30, community)), expected);
        vm.prank(bob);
        assertTrue(address(_create(30, community)) != expected);
        assertEq(factory.poolsCreated(bob), 2);
        assertEq(factory.poolsCreated(carol), 1);
    }

    function test_invalidParametersLeaveRegistryUnchanged() public {
        vm.expectRevert(DadPool.InvalidPair.selector);
        factory.createPool(address(0), address(b), 0, community, DID, "x", "y");
        vm.expectRevert(DadPool.InvalidPair.selector);
        factory.createPool(address(a), bob, 0, community, DID, "x", "y");
        vm.expectRevert(DadPool.InvalidPair.selector);
        factory.createPool(address(a), address(a), 0, community, DID, "x", "y");
        vm.expectRevert(DadPool.FeeTooHigh.selector);
        _create(101, community);
        vm.expectRevert(DadPool.InvalidDid.selector);
        factory.createPool(address(a), address(b), 30, community, bytes32(0), "x", "y");
        vm.expectRevert(DadPool.InvalidRecipient.selector);
        _create(30, address(factory));
        vm.expectRevert(DadPool.InvalidRecipient.selector);
        _create(30, address(a));
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(DadPool.InvalidRecipient.selector);
        new DadPool(address(a), address(b), 30, predicted, DID);
        vm.expectRevert(DadPoolFactory.EmptyLabel.selector);
        factory.createPool(address(a), address(b), 0, community, DID, "", "y");
        vm.expectRevert(DadPoolFactory.EmptyLabel.selector);
        factory.createPool(address(a), address(b), 0, community, DID, "x", "");
        assertEq(factory.allPoolsLength(), 1);
    }

    function test_noPrivilegeForDeployerCreatorRecipientOrFactory() public {
        _add(bob, 100 ether, 100 ether);
        address[4] memory callers = [address(this), alice, community, address(factory)];
        for (uint256 i; i < callers.length; ++i) {
            vm.startPrank(callers[i]);
            _assertNoAdmin(address(factory));
            _assertNoAdmin(address(pool));
            vm.expectRevert(DadPool.InsufficientLiquidity.selector);
            pool.removeLiquidity(1, 0, 0, block.timestamp);
            vm.stopPrank();
        }
        assertEq(pool.totalSupply(), 100 ether);
        assertEq(pool.swapFeeBps(), 30);
        assertEq(pool.feeRecipient(), community);
        _assertBacking(100 ether, 100 ether);
    }

    function _assertNoAdmin(address target) private {
        _absent(target, abi.encodeWithSignature("owner()"));
        _absent(target, abi.encodeWithSignature("admin()"));
        _absent(target, abi.encodeWithSignature("pause()"));
        _absent(target, abi.encodeWithSignature("transferOwnership(address)", alice));
        _absent(target, abi.encodeWithSignature("setSwapFeeBps(uint16)", 100));
        _absent(target, abi.encodeWithSignature("setFeeRecipient(address)", alice));
        _absent(target, abi.encodeWithSignature("mint(address,uint256)", alice, 1));
        _absent(target, abi.encodeWithSignature("burn(uint256)", 1));
        _absent(target, abi.encodeWithSignature("upgradeToAndCall(address,bytes)", alice, bytes("")));
        _absent(target, abi.encodeWithSignature("sweep(address)", address(a)));
    }

    function _absent(address target, bytes memory data) private {
        (bool success, bytes memory reason) = target.call(data);
        assertFalse(success);
        assertEq(reason.length, 0);
    }
}
