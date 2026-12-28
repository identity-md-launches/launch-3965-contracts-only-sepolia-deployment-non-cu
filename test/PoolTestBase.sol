// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {DadPoolFactory} from "../src/DadPoolFactory.sol";
import {DadPool} from "../src/DadPool.sol";

contract TestAsset is ERC20 {
    constructor(string memory label) ERC20(label, label) {}

    function mint(address account, uint256 amount) external {
        _mint(account, amount);
    }
}

abstract contract PoolTestBase is Test {
    TestAsset internal a;
    TestAsset internal b;
    DadPoolFactory internal factory;
    DadPool internal pool;
    address internal alice = makeAddr("Alice");
    address internal bob = makeAddr("Bob");
    address internal carol = makeAddr("Carol");
    address internal community = makeAddr("D@D treasury");
    bytes32 internal constant DID = keccak256("test organization");
    uint256 internal constant FUNDS = 1_000_000 ether;

    function setUp() public virtual {
        factory = new DadPoolFactory();
        a = new TestAsset("A");
        b = new TestAsset("B");

        vm.prank(alice);
        pool = _create(30, community);
        _fund(alice);
        _fund(bob);
        _fund(carol);
    }

    function _fund(address user) internal {
        a.mint(user, FUNDS);
        b.mint(user, FUNDS);
    }

    function _create(uint16 feeBps, address recipient) internal returns (DadPool) {
        return DadPool(factory.createPool(address(a), address(b), feeBps, recipient, DID, "Garden", "GRDN"));
    }

    function _add(address user, uint256 maxA, uint256 maxB) internal returns (uint256 minted) {
        vm.startPrank(user);
        a.approve(address(pool), maxA);
        b.approve(address(pool), maxB);
        (,, minted) = pool.addLiquidity(maxA, maxB, 1, block.timestamp);
        vm.stopPrank();
    }

    function _swap(address trader, TestAsset input, uint256 amountIn) internal returns (uint256 out) {
        uint256 quote = pool.quoteOut(address(input), amountIn);
        vm.startPrank(trader);
        input.approve(address(pool), amountIn);
        out = pool.swap(address(input), amountIn, quote, block.timestamp);
        vm.stopPrank();
        assertEq(out, quote);
    }

    function _assertBacking(uint256 expectedA, uint256 expectedB) internal view {
        (uint256 x, uint256 y) = pool.getReserves();
        (uint256 owedA, uint256 owedB) = pool.pendingFees();
        assertEq(x, expectedA);
        assertEq(y, expectedB);
        // The pool holds exactly its reserves plus the recipient's uncollected fees.
        assertEq(a.balanceOf(address(pool)), expectedA + owedA);
        assertEq(b.balanceOf(address(pool)), expectedB + owedB);
    }
}
