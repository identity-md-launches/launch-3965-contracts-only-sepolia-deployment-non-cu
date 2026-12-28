// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TestAsset} from "./PoolTestBase.sol";
import {DadPool} from "src/DadPool.sol";
import {DadPoolFactory} from "src/DadPoolFactory.sol";
import {MultiPoolHandler} from "./helpers/MultiPoolHandler.sol";

/// @dev Complements the existing seeded, single-pool invariant with empty starts, raw units,
/// donations, delegated LP transfers, rejection paths, and distinct fee policies sharing assets.
/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 96
contract DadPoolSequenceInvariantTest is Test {
    MultiPoolHandler private handler;

    function setUp() public {
        vm.warp(1000);
        DadPoolFactory factory = new DadPoolFactory();
        TestAsset a = new TestAsset("sequence A");
        TestAsset b = new TestAsset("sequence B");
        address[4] memory users = [makeAddr("LP 0"), makeAddr("LP 1"), makeAddr("LP 2"), makeAddr("LP 3")];
        uint16[3] memory fees = [uint16(0), 1, 100];
        address[3] memory recipients = [address(0), makeAddr("DAD 1 fees"), makeAddr("DAD 2 fees")];
        DadPool[3] memory pools;
        for (uint256 i; i < 3; ++i) {
            vm.prank(users[i]);
            pools[i] = DadPool(
                factory.createPool(
                    address(a),
                    address(b),
                    fees[i],
                    recipients[i],
                    keccak256(abi.encode("sequence organization", i)),
                    "Organization",
                    "ORG"
                )
            );
            assertEq(pools[i].swapFeeBps(), fees[i]);
            assertEq(pools[i].feeRecipient(), recipients[i]);
            assertEq(pools[i].dadDidHash(), keccak256(abi.encode("sequence organization", i)));
            assertEq(pools[i].totalSupply(), 0);
        }
        for (uint256 i; i < 4; ++i) {
            a.mint(users[i], 1e12);
            b.mint(users[i], 1e12);
            vm.startPrank(users[i]);
            for (uint256 j; j < 3; ++j) {
                a.approve(address(pools[j]), type(uint256).max);
                b.approve(address(pools[j]), type(uint256).max);
            }
            vm.stopPrank();
        }
        handler = new MultiPoolHandler(factory, pools, users, 1e12);
        bytes4[] memory actions = new bytes4[](9);
        actions[0] = handler.add.selector;
        actions[1] = handler.remove.selector;
        actions[2] = handler.trade.selector;
        actions[3] = handler.donate.selector;
        actions[4] = handler.skim.selector;
        actions[5] = handler.transferShares.selector;
        actions[6] = handler.roundTrip.selector;
        actions[7] = handler.rejectInvalid.selector;
        actions[8] = handler.collect.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: actions}));
    }

    function invariant_isolationConservationSolvencyAndRecoverableSurplus() public view {
        handler.assertState();
    }

    function afterInvariant() public {
        handler.closeAll();
        handler.assertState();
    }

    /// @dev A deterministic reachability witness prevents an accidentally inert handler from
    /// passing solely because random sequences failed to leave an empty or dust state.
    function test_handlerExercisesEveryActionAndReentersAfterFullExit() public {
        handler.donate(0, 0, 123, false, false);
        handler.skim(0, 1);
        for (uint256 id; id < 3; ++id) {
            handler.add(id, 0, 100_000, 300_000, false);
            handler.add(id, 1, 20_000, 60_000, false);
            // 40,000 raw units also accrues a nonzero recipient fee in the 1-bps pool.
            handler.trade(id, 2, 40_000, false, false);
            handler.trade(id, 3, 40_000, true, false);
            handler.transferShares(id, 0, 1, 1000, true);
            handler.roundTrip(id, 2, 2000, 7000, 3);
            handler.donate(id, 3, 456, true, false);
            handler.skim(id, 2);
            handler.rejectInvalid(id, 0, 0);
            handler.remove(id, 0, 0, true);
            handler.assertState();
            handler.collect(id, 0, false);
            handler.collect(id, 1, true);
            handler.assertState();
            (uint256 feesA, uint256 feesB) = handler.collectedFees(id);
            if (id == 0) {
                assertEq(feesA + feesB, 0);
            } else {
                assertGt(feesA, 0);
                assertGt(feesB, 0);
            }
        }
        handler.closeAll();
        handler.assertState();
        for (uint256 id; id < 3; ++id) {
            handler.add(id, 3, 10_000, 40_000, false);
            handler.trade(id, 2, 300, true, true);
        }
        handler.assertState();
        assertGt(handler.deposits(), 0);
        assertGt(handler.withdrawals(), 0);
        assertGt(handler.trades(), 0);
        assertGt(handler.donations(), 0);
        assertGt(handler.skims(), 0);
        assertGt(handler.collections(), 0);
        assertGt(handler.transfers(), 0);
        assertGt(handler.roundTrips(), 0);
        assertGt(handler.rejectedCalls(), 0);
        handler.closeAll();
        handler.assertState();
    }
}
