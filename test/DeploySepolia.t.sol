// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {DeploySepolia} from "../script/DeploySepolia.s.sol";
import {DadPoolFactory} from "../src/DadPoolFactory.sol";

contract DeploySepoliaTest is Test {
    DeploySepolia private script;
    address private operator;
    bytes32 private constant DID = keccak256("test organization");

    function setUp() public {
        script = new DeploySepolia();
        operator = makeAddr("smoke operator");
        vm.chainId(11_155_111);
    }

    function test_freshDeploymentAndSmokeRoundTrip() public {
        DeploySepolia.Deployment memory d = script.run(operator, DID, 100);
        assertEq(d.factory.allPoolsLength(), 1);
        assertEq(d.factory.allPools(0), address(d.pool));
        assertEq(d.pool.dadDidHash(), DID);
        assertEq(d.pool.swapFeeBps(), 100);
        assertEq(d.pool.feeRecipient(), address(0));
        assertEq(d.a.name(), "MockReserveA");
        assertEq(d.a.symbol(), "MRA");
        assertEq(d.b.name(), "MockReserveB");
        assertEq(d.b.symbol(), "MRB");
        assertEq(d.a.decimals(), 18);
        assertEq(d.b.decimals(), 18);
        assertEq(d.a.totalSupply(), 1_000_000 ether);
        assertEq(d.b.totalSupply(), 1_000_000 ether);

        uint256 seed = 10_000 ether;
        uint256 burned = (seed - 1000) / 2;
        uint256 out = seed * 99 ether / (seed + 99 ether);
        (uint256 a, uint256 b) = d.pool.getReserves();
        assertEq(a, 10_100 ether - (burned * 10_100 ether / seed));
        assertEq(b, seed - out - (burned * (seed - out) / seed));
        assertEq(d.a.balanceOf(operator) + a, d.a.totalSupply());
        assertEq(d.b.balanceOf(operator) + b, d.b.totalSupply());
        assertEq(d.a.allowance(operator, address(d.pool)), 0);
        assertEq(d.b.allowance(operator, address(d.pool)), 0);
        assertEq(d.pool.balanceOf(operator), seed - 1000 - burned);
        assertEq(d.pool.totalSupply(), seed - burned);
        assertEq(d.pool.balanceOf(d.pool.DEAD()), 1000);
    }

    function test_reuseExistingFactoryWithoutAnyOperatorRole() public {
        DadPoolFactory factory = new DadPoolFactory();
        DeploySepolia.Deployment memory d = script.smokeOn(factory, operator, DID, 0);
        assertEq(address(d.factory), address(factory));
        assertTrue(factory.isPool(address(d.pool)));
        assertEq(d.pool.swapFeeBps(), 0);
        assertGt(d.pool.balanceOf(operator), 0);
        assertEq(d.pool.balanceOf(address(factory)), 0);
    }

    function test_rejectsWrongNetworkAndBadParameters() public {
        vm.chainId(1);
        vm.expectRevert(DeploySepolia.WrongChain.selector);
        script.run(operator, DID, 30);
        vm.chainId(11_155_111);
        vm.expectRevert(DeploySepolia.InvalidParameters.selector);
        script.run(address(0), DID, 30);
        vm.expectRevert(DeploySepolia.InvalidParameters.selector);
        script.run(operator, bytes32(0), 30);
        vm.expectRevert(DeploySepolia.InvalidParameters.selector);
        script.run(operator, DID, 101);
        vm.expectRevert(DeploySepolia.InvalidFactory.selector);
        script.smokeOn(DadPoolFactory(operator), operator, DID, 0);
    }
}
