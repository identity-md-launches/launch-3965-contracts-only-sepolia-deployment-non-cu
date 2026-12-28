// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolTestBase} from "./PoolTestBase.sol";

/// @notice Zero admin privileges, asserted over everything the deployed bytecode exposes, not over chosen names.
/// Any added, renamed or removed external function fails the exact-surface tests.
contract DadPoolPrivilegesTest is PoolTestBase {
    bytes4[] private poolSurface;
    bytes4[] private factorySurface;

    function setUp() public override {
        super.setUp();
        // State-changing pool functions. Everything after them is view or constant.
        poolSurface = [
            pool.addLiquidity.selector,
            pool.removeLiquidity.selector,
            pool.swap.selector,
            pool.collectFees.selector,
            pool.skimSurplus.selector,
            pool.syncDeficit.selector,
            pool.approve.selector,
            pool.transfer.selector,
            pool.transferFrom.selector,
            pool.getReserves.selector,
            pool.pendingFees.selector,
            pool.previewAddLiquidity.selector,
            pool.quoteOut.selector,
            pool.BPS.selector,
            pool.MAX_SWAP_FEE_BPS.selector,
            pool.RECIPIENT_SHARE_BPS.selector,
            pool.MINIMUM_LIQUIDITY.selector,
            pool.DEAD.selector,
            pool.MAX_RESERVE.selector,
            pool.tokenA.selector,
            pool.tokenB.selector,
            pool.swapFeeBps.selector,
            pool.feeRecipient.selector,
            pool.dadDidHash.selector,
            pool.name.selector,
            pool.symbol.selector,
            pool.decimals.selector,
            pool.totalSupply.selector,
            pool.balanceOf.selector,
            pool.allowance.selector
        ];
        // createPool is the factory's only state-changing function.
        factorySurface = [
            factory.createPool.selector,
            factory.allPools.selector,
            factory.allPoolsLength.selector,
            factory.isPool.selector,
            factory.poolMetadata.selector,
            factory.poolsCreated.selector,
            factory.symbol.selector,
            factory.totalSupply.selector
        ];

        // Reserves, uncollected fees and a donated surplus: everything a privileged caller could want.
        _add(bob, 100 ether, 400 ether);
        _swap(bob, a, 10 ether);
        _swap(bob, b, 10 ether);
        a.mint(address(pool), 3 ether);
        b.mint(address(pool), 5 ether);
    }

    function test_poolExposesExactlyTheReviewedFunctions() public view {
        _assertSurface(address(pool), poolSurface);
    }

    function test_factoryExposesExactlyTheReviewedFunctions() public view {
        _assertSurface(address(factory), factorySurface);
    }

    /// @dev No fallback or receive answers anything outside the reviewed surface, whoever asks.
    /// forge-config: default.fuzz.runs = 256
    function testFuzz_unknownCallsRevertForPrivilegedCallers(bytes4 selector, bytes32 word, uint256 who)
        public
    {
        vm.assume(!_contains(poolSurface, selector) && !_contains(factorySurface, selector));
        address caller = _privileged(who);
        address[2] memory targets = [address(pool), address(factory)];
        bytes[3] memory payloads = [bytes(""), hex"00", abi.encodePacked(selector, word, word)];
        vm.deal(caller, 1);
        for (uint256 i; i < targets.length; ++i) {
            for (uint256 j; j < payloads.length; ++j) {
                for (uint256 value; value < 2; ++value) {
                    vm.prank(caller);
                    (bool ok, bytes memory reason) = targets[i].call{value: value}(payloads[j]);
                    assertFalse(ok, "unknown call accepted");
                    assertEq(reason.length, 0, "unknown call handled");
                }
            }
        }
    }

    /// @dev Calls every function found in the bytecode with the same arguments, once as an unrelated account
    /// and once as the deployer, creator, recipient or factory. None holds a receipt or an allowance, so a
    /// call that only the second one may make, or one that moves LP value or terms, is a privilege.
    /// forge-config: default.fuzz.runs = 512
    function testFuzz_everyFunctionTreatsPrivilegedCallersAsStrangers(
        uint256 who,
        uint256 amount,
        uint256 picks
    ) public {
        address caller = _privileged(who);
        amount = bound(amount, 0, 100 ether);
        bytes memory args;
        for (uint256 i; i < 5; ++i) {
            args = bytes.concat(args, _word((picks >> (i * 8)) % 8, amount));
        }
        bytes4[] memory selectors = _dispatched(address(pool));
        assertGe(selectors.length, poolSurface.length);
        bytes32 terms = _termsHash();

        for (uint256 i; i < selectors.length; ++i) {
            bytes memory data = bytes.concat(selectors[i], args);
            uint256 beforeCall = vm.snapshotState();
            vm.prank(carol);
            (bool strangerMay,) = address(pool).call(data);
            assertTrue(vm.revertToState(beforeCall));
            vm.prank(caller);
            (bool callerMay,) = address(pool).call(data);
            assertEq(callerMay, strangerMay, vm.toString(data));
            assertEq(_termsHash(), terms, vm.toString(data));
            _assertBacked();
            assertTrue(vm.revertToStateAndDelete(beforeCall));
        }
    }

    function _privileged(uint256 who) private view returns (address) {
        return [address(this), alice, community, address(factory)][who % 4];
    }

    function _word(uint256 pick, uint256 amount) private view returns (bytes32) {
        if (pick == 0) return bytes32(uint256(uint160(address(a))));
        if (pick == 1) return bytes32(uint256(uint160(address(b))));
        if (pick == 2) return bytes32(uint256(uint160(bob)));
        if (pick == 3) return bytes32(uint256(uint160(community)));
        if (pick == 4) return bytes32(0);
        if (pick == 5) return bytes32(type(uint256).max);
        return bytes32(amount);
    }

    /// @dev What only an LP's own action, or a trader's payment, may change.
    function _termsHash() private view returns (bytes32) {
        (uint256 x, uint256 y) = pool.getReserves();
        return keccak256(
            abi.encode(
                x,
                y,
                pool.totalSupply(),
                pool.balanceOf(bob),
                pool.balanceOf(pool.DEAD()),
                pool.swapFeeBps(),
                pool.feeRecipient(),
                pool.dadDidHash(),
                pool.tokenA(),
                pool.tokenB(),
                pool.quoteOut(address(a), 1 ether),
                pool.quoteOut(address(b), 1 ether)
            )
        );
    }

    function _assertBacked() private view {
        (uint256 x, uint256 y) = pool.getReserves();
        (uint256 owedA, uint256 owedB) = pool.pendingFees();
        assertGe(a.balanceOf(address(pool)), x + owedA, "reserve A taken");
        assertGe(b.balanceOf(address(pool)), y + owedB, "reserve B taken");
    }

    function _assertSurface(address target, bytes4[] storage expected) private view {
        bytes4[] memory found = _dispatched(target);
        for (uint256 i; i < found.length; ++i) {
            assertTrue(
                _contains(expected, found[i]),
                string.concat("unreviewed external function ", vm.toString(abi.encodePacked(found[i])))
            );
        }
        // Dispatched selectors are distinct, so with the check above equal lengths mean equal sets.
        assertEq(found.length, expected.length, "external function removed");
    }

    function _contains(bytes4[] storage set, bytes4 selector) private view returns (bool) {
        for (uint256 i; i < set.length; ++i) {
            if (set[i] == selector) return true;
        }
        return false;
    }

    /// @dev Selectors the runtime code dispatches on, read from solc's `PUSHn selector, EQ, PUSH2 tag, JUMPI`.
    /// PUSH2/PUSH3 cover selectors with leading zero bytes. INVALID ends the code: the factory carries the
    /// pool's creation code after it.
    function _dispatched(address target) private view returns (bytes4[] memory found) {
        bytes memory code = target.code;
        found = new bytes4[](256);
        uint256 count;
        for (uint256 i; i < code.length; ++i) {
            uint8 op = uint8(code[i]);
            if (op == 0xfe) break;
            if (op < 0x60 || op > 0x7f) continue;
            uint256 size = op - 0x5f;
            uint256 next = i + 1 + size;
            if (
                size >= 2 && size <= 4 && next + 4 < code.length && code[next] == 0x14
                    && code[next + 1] == 0x61 && code[next + 4] == 0x57
            ) {
                uint32 selector;
                for (uint256 j = i + 1; j < next; ++j) {
                    selector = (selector << 8) | uint8(code[j]);
                }
                found[count++] = bytes4(selector);
            }
            i = next - 1;
        }
        assembly ("memory-safe") {
            mstore(found, count)
        }
    }
}
