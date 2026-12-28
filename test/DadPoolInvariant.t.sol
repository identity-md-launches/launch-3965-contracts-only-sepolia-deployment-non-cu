// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {PoolTestBase, TestAsset} from "./PoolTestBase.sol";
import {DadPool} from "../src/DadPool.sol";

/// @dev Three funded users and a separate recipient. No minting of assets or state editing during the run.
/// Expected balances are advanced using the model, never copied from pool events or operation results.
contract PoolHandler is Test {
    DadPool private immutable pool;
    TestAsset private immutable a;
    TestAsset private immutable b;
    address[3] private users;

    uint256 public x;
    uint256 public y;
    uint256 public supply;
    uint256 public feesA;
    uint256 public feesB;
    uint256 public paidA;
    uint256 public paidB;
    uint256 private carryA;
    uint256 private carryB;
    mapping(address user => uint256 balance) public shares;
    bool public productDecreased;

    constructor(DadPool pool_, address[3] memory users_, uint256 initialA, uint256 initialB) {
        pool = pool_;
        a = TestAsset(pool.tokenA());
        b = TestAsset(pool.tokenB());
        users = users_;
        x = initialA;
        y = initialB;
        supply = Math.sqrt(initialA * initialB);
        shares[users[0]] = supply - 1000;
    }

    function add(uint256 actor, uint256 capA, uint256 capB) external {
        address user = users[actor % 3];
        uint256 walletA = a.balanceOf(user);
        uint256 walletB = b.balanceOf(user);
        if (walletA == 0 || walletB == 0) return;
        capA = _bound(capA, 1, walletA);
        capB = _bound(capB, 1, walletB);
        uint256 mint = Math.min(capA * supply / x, capB * supply / y);
        if (mint == 0) return;
        uint256 needA = (mint * x + supply - 1) / supply;
        uint256 needB = (mint * y + supply - 1) / supply;

        vm.startPrank(user);
        a.approve(address(pool), needA);
        b.approve(address(pool), needB);
        (uint256 inA, uint256 inB, uint256 received) = pool.addLiquidity(capA, capB, mint, block.timestamp);
        vm.stopPrank();

        assertEq(inA, needA);
        assertEq(inB, needB);
        assertEq(received, mint);
        assertEq(a.balanceOf(user), walletA - needA);
        assertEq(b.balanceOf(user), walletB - needB);
        shares[user] += mint;
        supply += mint;
        x += needA;
        y += needB;
    }

    function remove(uint256 actor, uint256 amount, bool fullExit) external {
        address user = _holder(actor);
        if (shares[user] == 0) return;
        amount = fullExit ? shares[user] : _bound(amount, 1, shares[user]);
        uint256 dueA = x * amount / supply;
        uint256 dueB = y * amount / supply;
        uint256 walletA = a.balanceOf(user);
        uint256 walletB = b.balanceOf(user);
        vm.prank(user);
        (uint256 outA, uint256 outB) = pool.removeLiquidity(amount, dueA, dueB, block.timestamp);
        assertEq(outA, dueA);
        assertEq(outB, dueB);
        assertEq(a.balanceOf(user), walletA + dueA);
        assertEq(b.balanceOf(user), walletB + dueB);
        shares[user] -= amount;
        supply -= amount;
        x -= dueA;
        y -= dueB;
    }

    function transferShares(uint256 actor, uint256 amount, bool direction) external {
        address from = _holder(actor);
        if (shares[from] == 0) return;
        address to = users[(actor % 3 + (direction ? 1 : 2)) % 3];
        if (to == from) to = users[actor % 3];
        amount = _bound(amount, 1, shares[from]);
        vm.prank(from);
        assertTrue(pool.transfer(to, amount));
        shares[from] -= amount;
        shares[to] += amount;
    }

    function trade(uint256 actor, bool reverse, uint256 amount) external {
        address user = users[actor % 3];
        TestAsset input = reverse ? b : a;
        uint256 wallet = input.balanceOf(user);
        if (wallet == 0) return;
        amount = _bound(amount, 1, wallet);
        uint256 inputReserve = reverse ? y : x;
        uint256 outputReserve = reverse ? x : y;
        uint256 adjusted = amount * 997;
        uint256 out = outputReserve * adjusted / (inputReserve * 1000 + adjusted);
        assertEq(pool.quoteOut(address(input), amount), out);
        if (out == 0) return;

        uint256 kBefore = _product();
        vm.startPrank(user);
        input.approve(address(pool), amount);
        uint256 actual = pool.swap(address(input), amount, out, block.timestamp);
        vm.stopPrank();
        if (_product() < kBefore) productDecreased = true;
        assertEq(actual, out);
        assertEq(input.balanceOf(user), wallet - amount);
        // Half of the 30 bps fee at full precision, never more than this swap's whole fee.
        uint256 accrued = (reverse ? carryB : carryA) + amount * 30 * 5000;
        uint256 payout = Math.min(accrued / 1e8, amount * 30 / 10_000);
        accrued -= payout * 1e8;
        if (reverse) carryB = accrued;
        else carryA = accrued;
        if (reverse) {
            feesB += payout;
            y += amount - payout;
            x -= out;
        } else {
            feesA += payout;
            x += amount - payout;
            y -= out;
        }
    }

    /// @dev Anyone can trigger the payout. With honest tokens there is never a deficit to write down.
    function collect(uint256 actor, bool reverse) external {
        address token = address(reverse ? b : a);
        uint256 due = reverse ? feesB - paidB : feesA - paidA;
        (uint256 pendingA, uint256 pendingB) = pool.pendingFees();
        assertEq(reverse ? pendingB : pendingA, due);
        vm.startPrank(users[actor % 3]);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.syncDeficit();
        if (due == 0) {
            vm.expectRevert(DadPool.ZeroAmount.selector);
            pool.collectFees(token);
        } else {
            assertEq(pool.collectFees(token), due);
        }
        vm.stopPrank();
        if (reverse) paidB += due;
        else paidA += due;
    }

    function _product() private view returns (uint256) {
        (uint256 ra, uint256 rb) = pool.getReserves();
        return ra * rb;
    }

    function _holder(uint256 actor) private view returns (address user) {
        for (uint256 i; i < 3; ++i) {
            user = users[(actor % 3 + i) % 3];
            if (shares[user] > 0) break;
        }
    }
}

contract DadPoolInvariantTest is PoolTestBase {
    PoolHandler private handler;
    address[3] private users;

    function setUp() public override {
        super.setUp();
        users = [alice, bob, carol];
        _add(alice, 10_000 ether, 40_000 ether);
        handler = new PoolHandler(pool, users, 10_000 ether, 40_000 ether);
        bytes4[] memory actions = new bytes4[](5);
        actions[0] = handler.add.selector;
        actions[1] = handler.remove.selector;
        actions[2] = handler.transferShares.selector;
        actions[3] = handler.trade.selector;
        actions[4] = handler.collect.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: actions}));
    }

    /// @dev Group checks so all properties hold on the same sequences, including after each intermediate call.
    function invariant_productSolvencyAndConservation() public view {
        assertFalse(handler.productDecreased());
        (uint256 x, uint256 y) = pool.getReserves();
        _assertBacking(handler.x(), handler.y());
        uint256 supply = pool.totalSupply();
        assertEq(supply, handler.supply());
        assertGe(x * y, supply * supply);
        assertEq(pool.balanceOf(address(0xdead)), 1000);
        uint256 knownShares = 1000;
        uint256 claimsA = x * 1000 / supply;
        uint256 claimsB = y * 1000 / supply;
        (uint256 owedA, uint256 owedB) = pool.pendingFees();
        uint256 knownA = x + owedA + a.balanceOf(community);
        uint256 knownB = y + owedB + b.balanceOf(community);

        for (uint256 i; i < users.length; ++i) {
            address user = users[i];
            uint256 balance = pool.balanceOf(user);
            assertEq(balance, handler.shares(user));
            knownShares += balance;
            claimsA += x * balance / supply;
            claimsB += y * balance / supply;
            knownA += a.balanceOf(user);
            knownB += b.balanceOf(user);
        }
        assertEq(knownShares, supply);
        // Four claimants including the permanent lock. Each division loses strictly less than one unit.
        assertLe(claimsA, x);
        assertLe(claimsB, y);
        assertLt(x - claimsA, 4);
        assertLt(y - claimsB, 4);
        assertEq(knownA, a.totalSupply());
        assertEq(knownB, b.totalSupply());
        assertEq(a.balanceOf(community), handler.paidA());
        assertEq(b.balanceOf(community), handler.paidB());
        assertEq(owedA, handler.feesA() - handler.paidA());
        assertEq(owedB, handler.feesB() - handler.paidB());
        assertEq(a.balanceOf(address(factory)), 0);
        assertEq(b.balanceOf(address(factory)), 0);
        assertEq(factory.totalSupply(), 0);
        assertEq(pool.feeRecipient(), community);
        assertEq(pool.swapFeeBps(), 30);
        assertEq(pool.dadDidHash(), DID);
    }

    /// @notice Actually exercise all remaining claims after each random sequence.
    function afterInvariant() public {
        for (uint256 i; i < users.length; ++i) {
            address user = users[i];
            uint256 balance = pool.balanceOf(user);
            if (balance == 0) continue;
            uint256 supply = pool.totalSupply();
            (uint256 x, uint256 y) = pool.getReserves();
            uint256 leftA = Math.ceilDiv(x * (supply - balance), supply);
            uint256 leftB = Math.ceilDiv(y * (supply - balance), supply);
            vm.prank(user);
            pool.removeLiquidity(balance, x - leftA, y - leftB, block.timestamp);
            assertEq(pool.balanceOf(user), 0);
            _assertBacking(leftA, leftB);
        }
        assertEq(pool.totalSupply(), 1000);
        assertEq(pool.balanceOf(pool.DEAD()), 1000);
        vm.expectRevert(DadPool.ZeroAmount.selector);
        pool.skimSurplus();

        // Once the recipient is paid, the pool holds its reserves and not one unit more.
        (uint256 owedA, uint256 owedB) = pool.pendingFees();
        if (owedA > 0) pool.collectFees(address(a));
        if (owedB > 0) pool.collectFees(address(b));
        assertEq(a.balanceOf(community), handler.feesA());
        assertEq(b.balanceOf(community), handler.feesB());
        (uint256 lockedA, uint256 lockedB) = pool.getReserves();
        assertEq(a.balanceOf(address(pool)), lockedA);
        assertEq(b.balanceOf(address(pool)), lockedB);
    }
}
