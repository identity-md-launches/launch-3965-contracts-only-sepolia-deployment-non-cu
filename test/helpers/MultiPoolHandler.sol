// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TestAsset} from "../PoolTestBase.sol";
import {DadPool} from "src/DadPool.sol";
import {DadPoolFactory} from "src/DadPoolFactory.sol";

/// @dev All assets are minted once in setup. Every subsequent change must reconcile with this
/// ledger, including unsolicited transfers. Returned amounts are constrained by economic bounds
/// before being entered into the ledger; no reserve or balance is copied into an expected value.
contract MultiPoolHandler is Test {
    struct Ledger {
        uint256 x;
        uint256 y;
        uint256 supply;
        uint256 surplusA;
        uint256 surplusB;
        // Whole fee units ever booked for the local recipient, and how many of them it has been paid.
        uint256 feesA;
        uint256 feesB;
        uint256 paidA;
        uint256 paidB;
        // Cumulative input * fee rate, in units of 1/10_000.
        uint256 scaledA;
        uint256 scaledB;
    }

    DadPoolFactory private immutable factory;
    TestAsset private immutable a;
    TestAsset private immutable b;
    DadPool[3] private pools;
    address[4] private users;
    address[3] private recipients;
    bytes32[3] private dids;
    uint16[3] private feeRates;
    uint256 private immutable issued;

    Ledger[3] private ledgers;
    uint256[4] private walletsA;
    uint256[4] private walletsB;
    mapping(uint256 poolId => mapping(uint256 userId => uint256 amount)) private claims;

    uint256 public deposits;
    uint256 public withdrawals;
    uint256 public trades;
    uint256 public donations;
    uint256 public skims;
    uint256 public collections;
    uint256 public transfers;
    uint256 public roundTrips;
    uint256 public rejectedCalls;
    bool public productDecreased;

    constructor(DadPoolFactory factory_, DadPool[3] memory pools_, address[4] memory users_, uint256 funds) {
        factory = factory_;
        pools = pools_;
        users = users_;
        a = TestAsset(pools_[0].tokenA());
        b = TestAsset(pools_[0].tokenB());
        issued = funds * 4;
        for (uint256 i; i < 4; ++i) {
            walletsA[i] = funds;
            walletsB[i] = funds;
        }
        for (uint256 i; i < 3; ++i) {
            recipients[i] = pools[i].feeRecipient();
            dids[i] = pools[i].dadDidHash();
            feeRates[i] = pools[i].swapFeeBps();
        }
    }

    function add(uint256 poolSeed, uint256 actorSeed, uint256 rawA, uint256 rawB, bool tiny) external {
        _add(poolSeed % 3, actorSeed % 4, rawA, rawB, tiny);
    }

    function remove(uint256 poolSeed, uint256 actorSeed, uint256 rawShares, bool full) external {
        uint256 id = poolSeed % 3;
        uint256 actor = actorSeed % 4;
        uint256 owned = claims[id][actor];
        if (owned == 0) {
            vm.prank(users[actor]);
            vm.expectRevert(DadPool.InsufficientLiquidity.selector);
            pools[id].removeLiquidity(1, 0, 0, block.timestamp);
            ++rejectedCalls;
            return;
        }
        _remove(id, actor, full ? owned : _bound(rawShares, 1, owned));
    }

    function trade(uint256 poolSeed, uint256 actorSeed, uint256 rawAmount, bool reverse, bool tiny) external {
        uint256 id = poolSeed % 3;
        uint256 actor = actorSeed % 4;
        DadPool pair = pools[id];
        Ledger memory beforeState = ledgers[id];
        TestAsset input = reverse ? b : a;
        uint256 wallet = reverse ? walletsB[actor] : walletsA[actor];
        uint256 amount = _amount(rawAmount, wallet, tiny);
        if (amount == 0 || beforeState.supply == 0) {
            vm.prank(users[actor]);
            vm.expectRevert(
                amount == 0 ? DadPool.ZeroAmount.selector : DadPool.InsufficientLiquidity.selector
            );
            pair.swap(address(input), amount, 0, block.timestamp);
            ++rejectedCalls;
            return;
        }

        uint256 quote = pair.quoteOut(address(input), amount);
        if (quote == 0) {
            vm.prank(users[actor]);
            vm.expectRevert(DadPool.InsufficientLiquidity.selector);
            pair.swap(address(input), amount, 0, block.timestamp);
            ++rejectedCalls;
            return;
        }

        vm.prank(users[actor]);
        uint256 out = pair.swap(address(input), amount, quote, block.timestamp);
        assertEq(out, quote, "quote/execution mismatch");
        _checkTrade(id, actor, amount, out, reverse, beforeState);
        ++trades;
    }

    function donate(uint256 poolSeed, uint256 actorSeed, uint256 rawAmount, bool tokenB, bool tiny) external {
        uint256 id = poolSeed % 3;
        uint256 actor = actorSeed % 4;
        DadPool pair = pools[id];
        Ledger storage l = ledgers[id];
        TestAsset token = tokenB ? b : a;
        uint256 amount = _amount(rawAmount, tokenB ? walletsB[actor] : walletsA[actor], tiny);
        uint256 quote = l.supply == 0 ? 0 : pair.quoteOut(address(a), 1);
        vm.prank(users[actor]);
        assertTrue(token.transfer(address(pair), amount));
        if (tokenB) {
            walletsB[actor] -= amount;
            l.surplusB += amount;
        } else {
            walletsA[actor] -= amount;
            l.surplusA += amount;
        }
        if (l.supply != 0) assertEq(pair.quoteOut(address(a), 1), quote, "donation changed price");
        ++donations;
    }

    function skim(uint256 poolSeed, uint256 actorSeed) external {
        _skim(poolSeed % 3, actorSeed % 4);
    }

    function collect(uint256 poolSeed, uint256 actorSeed, bool tokenB) external {
        _collect(poolSeed % 3, actorSeed % 4, tokenB);
    }

    function transferShares(
        uint256 poolSeed,
        uint256 actorSeed,
        uint256 recipientSeed,
        uint256 rawAmount,
        bool delegated
    ) external {
        uint256 id = poolSeed % 3;
        uint256 from = actorSeed % 4;
        uint256 to = recipientSeed % 4;
        uint256 amount = _bound(rawAmount, 0, claims[id][from]);
        DadPool pair = pools[id];
        if (delegated) {
            address spender = users[(from + 1) % 4];
            vm.prank(users[from]);
            assertTrue(pair.approve(spender, amount));
            vm.prank(spender);
            assertTrue(pair.transferFrom(users[from], users[to], amount));
            assertEq(pair.allowance(users[from], spender), 0);
        } else {
            vm.prank(users[from]);
            assertTrue(pair.transfer(users[to], amount));
        }
        claims[id][from] -= amount;
        claims[id][to] += amount;
        ++transfers;
    }

    /// @dev This operation cannot claim an economic gain from an intervening market movement.
    function roundTrip(uint256 poolSeed, uint256 actorSeed, uint256 rawA, uint256 rawB, uint8 count)
        external
    {
        uint256 id = poolSeed % 3;
        uint256 actor = actorSeed % 4;
        uint256 cycles = _bound(count, 2, 5);
        for (uint256 i; i < cycles; ++i) {
            uint256 beforeA = walletsA[actor];
            uint256 beforeB = walletsB[actor];
            uint256 owned = claims[id][actor];
            uint256 minted = _add(id, actor, rawA, rawB, false);
            if (minted == 0) return; // _add asserted the precise rejection and retained the ledger.
            _remove(id, actor, minted);
            assertLe(a.balanceOf(users[actor]), beforeA, "A extracted by round trip");
            assertLe(b.balanceOf(users[actor]), beforeB, "B extracted by round trip");
            assertEq(claims[id][actor], owned);
            ++roundTrips;
        }
    }

    function rejectInvalid(uint256 poolSeed, uint256 actorSeed, uint8 variant) external {
        uint256 id = poolSeed % 3;
        uint256 actor = actorSeed % 4;
        DadPool pair = pools[id];
        vm.prank(users[actor]);
        uint256 choice = variant % 6;
        if (choice == 0) {
            vm.expectRevert(DadPool.Expired.selector);
            pair.addLiquidity(1001, 1001, 1, block.timestamp - 1);
        } else if (choice == 1) {
            vm.expectRevert(DadPool.Expired.selector);
            pair.removeLiquidity(1, 0, 0, block.timestamp - 1);
        } else if (choice == 2) {
            vm.expectRevert(DadPool.Expired.selector);
            pair.swap(address(a), 1, 0, block.timestamp - 1);
        } else if (choice == 3) {
            vm.expectRevert(DadPool.InsufficientLiquidity.selector);
            pair.removeLiquidity(claims[id][actor] + 1, 0, 0, block.timestamp);
        } else if (choice == 4) {
            vm.expectRevert(DadPool.ZeroAmount.selector);
            pair.addLiquidity(0, 1, 0, block.timestamp);
        } else {
            vm.expectRevert(DadPool.InvalidToken.selector);
            pair.swap(address(factory), 1, 0, block.timestamp);
        }
        ++rejectedCalls;
    }

    function _add(uint256 id, uint256 actor, uint256 rawA, uint256 rawB, bool tiny)
        private
        returns (uint256 minted)
    {
        uint256 capA = _amount(rawA, walletsA[actor], tiny);
        uint256 capB = _amount(rawB, walletsB[actor], tiny);
        return _deposit(id, actor, capA, capB);
    }

    function _deposit(uint256 id, uint256 actor, uint256 capA, uint256 capB) private returns (uint256) {
        Ledger memory old = ledgers[id];
        DadPool pair = pools[id];
        bytes4 failure;
        if (capA == 0 || capB == 0) {
            failure = DadPool.ZeroAmount.selector;
        } else if (old.supply == 0) {
            if (capA * capB < 1001 * 1001) failure = DadPool.InsufficientLiquidity.selector;
        } else if (capA * old.supply < old.x || capB * old.supply < old.y) {
            failure = DadPool.InsufficientLiquidity.selector;
        }
        if (failure != bytes4(0)) {
            vm.prank(users[actor]);
            vm.expectRevert(failure);
            pair.addLiquidity(capA, capB, 0, block.timestamp);
            ++rejectedCalls;
            return 0;
        }

        vm.prank(users[actor]);
        (uint256 inA, uint256 inB, uint256 shares) = pair.addLiquidity(capA, capB, 1, block.timestamp);
        assertGt(shares, 0);
        assertGt(inA, 0);
        assertGt(inB, 0);
        assertLe(inA, capA);
        assertLe(inB, capB);
        Ledger storage next = ledgers[id];
        if (old.supply == 0) {
            assertEq(inA, capA);
            assertEq(inB, capB);
            uint256 supply = shares + 1000;
            assertLe(supply * supply, inA * inB);
            assertGt((supply + 1) * (supply + 1), inA * inB);
            next.supply = 1000;
        } else {
            assertGe(inA * old.supply, shares * old.x, "deposit diluted A backing");
            assertGe(inB * old.supply, shares * old.y, "deposit diluted B backing");
            assertLt((inA - 1) * old.supply, shares * old.x, "overcharged A");
            assertLt((inB - 1) * old.supply, shares * old.y, "overcharged B");
            assertTrue(
                (shares + 1) * old.x > capA * old.supply || (shares + 1) * old.y > capB * old.supply,
                "deposit did not mint all affordable shares"
            );
        }
        next.x += inA;
        next.y += inB;
        next.supply += shares;
        claims[id][actor] += shares;
        walletsA[actor] -= inA;
        walletsB[actor] -= inB;
        ++deposits;
        return shares;
    }

    function _remove(uint256 id, uint256 actor, uint256 shares) private {
        Ledger memory old = ledgers[id];
        vm.prank(users[actor]);
        (uint256 outA, uint256 outB) = pools[id].removeLiquidity(shares, 0, 0, block.timestamp);
        assertLe(outA * old.supply, shares * old.x, "overpaid A redemption");
        assertLt(shares * old.x, (outA + 1) * old.supply, "underpaid A redemption");
        assertLe(outB * old.supply, shares * old.y, "overpaid B redemption");
        assertLt(shares * old.y, (outB + 1) * old.supply, "underpaid B redemption");
        Ledger storage next = ledgers[id];
        next.x -= outA;
        next.y -= outB;
        next.supply -= shares;
        claims[id][actor] -= shares;
        walletsA[actor] += outA;
        walletsB[actor] += outB;
        ++withdrawals;
    }

    function _checkTrade(
        uint256 id,
        uint256 actor,
        uint256 amount,
        uint256 out,
        bool reverse,
        Ledger memory old
    ) private {
        uint256 x = reverse ? old.y : old.x;
        uint256 y = reverse ? old.x : old.y;
        assertLt(out, y, "swap exhausted reserve");
        uint256 adjustedX = x * 10_000 + amount * (10_000 - feeRates[id]);
        assertGe(adjustedX * (y - out), x * y * 10_000, "swap overpaid");
        assertLt(adjustedX * (y - out - 1), x * y * 10_000, "swap underpaid");
        uint256 booked = _book(id, amount, reverse);
        Ledger storage next = ledgers[id];
        if (reverse) {
            next.y += amount - booked;
            next.x -= out;
            walletsB[actor] -= amount;
            walletsA[actor] += out;
        } else {
            next.x += amount - booked;
            next.y -= out;
            walletsA[actor] -= amount;
            walletsB[actor] += out;
        }
        (uint256 actualA, uint256 actualB) = pools[id].getReserves();
        if (actualA * actualB < old.x * old.y) productDecreased = true;
        assertGe(actualA * actualB, old.x * old.y, "k decreased across swap");
        assertEq(pools[id].totalSupply(), old.supply, "swap changed LP supply");
    }

    /// @dev The recipient is owed the largest whole amount that is at most half of all fees so far and at
    /// most this swap's own whole fee. Constrained by inequalities, without recomputing the pool's carry.
    function _book(uint256 id, uint256 amount, bool reverse) private returns (uint256 booked) {
        Ledger storage l = ledgers[id];
        (uint256 pendingA, uint256 pendingB) = pools[id].pendingFees();
        uint256 total = reverse ? pendingB + l.paidB : pendingA + l.paidA;
        booked = total - (reverse ? l.feesB : l.feesA);
        if (recipients[id] == address(0)) {
            assertEq(booked, 0, "fee booked without a recipient");
            return 0;
        }
        uint256 fee = amount * feeRates[id];
        uint256 scaled = fee + (reverse ? l.scaledB : l.scaledA);
        assertLe(booked, fee / 10_000, "booked more than the swap's fee");
        assertLe(total * 20_000, scaled, "recipient overpaid");
        assertTrue(booked == fee / 10_000 || (total + 1) * 20_000 > scaled, "recipient underpaid");
        if (reverse) (l.feesB, l.scaledB) = (total, scaled);
        else (l.feesA, l.scaledA) = (total, scaled);
    }

    /// @dev Any user may trigger the payment. assertState proves that only the recipient was credited.
    function _collect(uint256 id, uint256 actor, bool tokenB) private {
        Ledger storage l = ledgers[id];
        uint256 due = tokenB ? l.feesB - l.paidB : l.feesA - l.paidA;
        address token = address(tokenB ? b : a);
        vm.prank(users[actor]);
        if (due == 0) {
            vm.expectRevert(DadPool.ZeroAmount.selector);
            pools[id].collectFees(token);
            ++rejectedCalls;
            return;
        }
        assertEq(pools[id].collectFees(token), due, "collected amount");
        if (tokenB) l.paidB += due;
        else l.paidA += due;
        ++collections;
    }

    function _skim(uint256 id, uint256 actor) private {
        Ledger storage l = ledgers[id];
        vm.prank(users[actor]);
        if (l.surplusA == 0 && l.surplusB == 0) {
            vm.expectRevert(DadPool.ZeroAmount.selector);
            pools[id].skimSurplus();
            ++rejectedCalls;
            return;
        }
        pools[id].skimSurplus();
        walletsA[actor] += l.surplusA;
        walletsB[actor] += l.surplusB;
        l.surplusA = 0;
        l.surplusB = 0;
        ++skims;
    }

    function _amount(uint256 raw, uint256 available, bool tiny) private pure returns (uint256) {
        if (available == 0) return 0;
        uint256 maximum = tiny && available > 2001 ? 2001 : available;
        return _bound(raw, 1, maximum);
    }

    function collectedFees(uint256 id) external view returns (uint256 amountA, uint256 amountB) {
        return (ledgers[id].paidA, ledgers[id].paidB);
    }

    /// @notice All independent pools and wallets must reconcile after EVERY randomized action.
    function assertState() external view {
        uint256 accountedA;
        uint256 accountedB;
        for (uint256 actor; actor < 4; ++actor) {
            assertEq(a.balanceOf(users[actor]), walletsA[actor], "wallet A ledger mismatch");
            assertEq(b.balanceOf(users[actor]), walletsB[actor], "wallet B ledger mismatch");
            accountedA += walletsA[actor];
            accountedB += walletsB[actor];
        }
        for (uint256 id; id < 3; ++id) {
            DadPool pair = pools[id];
            Ledger memory l = ledgers[id];
            (uint256 x, uint256 y) = pair.getReserves();
            assertEq(x, l.x, "reserve A ledger mismatch");
            assertEq(y, l.y, "reserve B ledger mismatch");
            assertEq(a.balanceOf(address(pair)), l.x + l.surplusA + l.feesA - l.paidA, "unaccounted A dust");
            assertEq(b.balanceOf(address(pair)), l.y + l.surplusB + l.feesB - l.paidB, "unaccounted B dust");
            assertEq(pair.totalSupply(), l.supply, "LP supply ledger mismatch");
            uint256 lock = l.supply == 0 ? 0 : 1000;
            assertEq(pair.balanceOf(pair.DEAD()), lock, "lock changed");
            assertEq(pair.balanceOf(address(pair)), 0);
            assertEq(pair.balanceOf(address(factory)), 0);
            uint256 shares = lock;
            uint256 claimA = l.supply == 0 ? 0 : x * lock / l.supply;
            uint256 claimB = l.supply == 0 ? 0 : y * lock / l.supply;
            for (uint256 actor; actor < 4; ++actor) {
                uint256 owned = claims[id][actor];
                assertEq(pair.balanceOf(users[actor]), owned, "receipt ownership mismatch");
                shares += owned;
                if (l.supply != 0) {
                    claimA += owned * x / l.supply;
                    claimB += owned * y / l.supply;
                }
            }
            assertEq(shares, l.supply);
            if (l.supply == 0) {
                assertEq(x, 0);
                assertEq(y, 0);
            } else {
                assertGt(x, 0);
                assertGt(y, 0);
                assertGe(x * y, l.supply * l.supply, "unbacked LP supply");
                assertLe(claimA, x);
                assertLe(claimB, y);
                // Four actors plus the lock: each pro-rata floor loses less than one raw unit.
                assertLt(x - claimA, 5);
                assertLt(y - claimB, 5);
            }
            accountedA += l.x + l.surplusA + l.feesA;
            accountedB += l.y + l.surplusB + l.feesB;
            _assertFees(id, l);
            assertEq(pair.swapFeeBps(), feeRates[id]);
            assertEq(pair.feeRecipient(), recipients[id]);
            assertEq(pair.dadDidHash(), dids[id]);
            assertEq(pair.tokenA(), address(a));
            assertEq(pair.tokenB(), address(b));
            assertTrue(factory.isPool(address(pair)));
            assertEq(factory.allPools(id), address(pair));
        }
        assertFalse(productDecreased);
        assertEq(a.totalSupply(), issued);
        assertEq(b.totalSupply(), issued);
        assertEq(accountedA, issued, "A conservation");
        assertEq(accountedB, issued, "B conservation");
        assertEq(a.balanceOf(address(factory)), 0, "global fee in A");
        assertEq(b.balanceOf(address(factory)), 0, "global fee in B");
        assertEq(factory.totalSupply(), 0);
        assertEq(factory.allPoolsLength(), 3);
    }

    function _assertFees(uint256 id, Ledger memory l) private view {
        (uint256 pendingA, uint256 pendingB) = pools[id].pendingFees();
        assertEq(pendingA, l.feesA - l.paidA, "pending A fee mismatch");
        assertEq(pendingB, l.feesB - l.paidB, "pending B fee mismatch");
        if (recipients[id] != address(0)) {
            assertEq(a.balanceOf(recipients[id]), l.paidA, "local A fee leakage");
            assertEq(b.balanceOf(recipients[id]), l.paidB, "local B fee leakage");
            assertEq(pools[id].balanceOf(recipients[id]), 0, "recipient got unsolicited LP shares");
        } else {
            assertEq(l.feesA + l.feesB, 0);
        }
    }

    /// @dev Actually redeem every circulating claim, pay the recipient, then recover only donations. The reserve
    /// remainder backs exactly the permanent lock; it is not misclassified as recoverable dust.
    function closeAll() external {
        for (uint256 id; id < 3; ++id) {
            for (uint256 actor; actor < 4; ++actor) {
                uint256 shares = claims[id][actor];
                if (shares != 0) _remove(id, actor, shares);
            }
            _collect(id, 0, false);
            _collect(id, 1, true);
            _skim(id, 0);
            uint256 supply = pools[id].totalSupply();
            assertTrue(supply == 0 || supply == 1000);
            vm.expectRevert(DadPool.ZeroAmount.selector);
            pools[id].skimSurplus();
        }
    }
}
