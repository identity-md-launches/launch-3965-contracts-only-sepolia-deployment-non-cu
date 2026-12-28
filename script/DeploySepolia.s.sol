// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {DadPoolFactory} from "../src/DadPoolFactory.sol";
import {DadPool} from "../src/DadPool.sol";

/// @dev Testnet-only fixtures. The smoke operator receives the entire one-time supply.
contract MockReserveA is ERC20 {
    constructor(address operator) ERC20("MockReserveA", "MRA") {
        _mint(operator, 1_000_000 ether);
    }
}

contract MockReserveB is ERC20 {
    constructor(address operator) ERC20("MockReserveB", "MRB") {
        _mint(operator, 1_000_000 ether);
    }
}

/// @notice Rehearse a fresh deployment with run, or reuse the attested factory with smokeOn.
/// @dev Pass the operator's public address and the organization's published DID hash explicitly.
contract DeploySepolia is Script {
    uint256 public constant SEPOLIA = 11_155_111;
    uint256 public constant SEED_PER_TOKEN = 10_000 ether;
    uint256 public constant SWAP_IN = 100 ether;
    uint256 public constant VALID_FOR = 1 hours;

    struct Deployment {
        DadPoolFactory factory;
        MockReserveA a;
        MockReserveB b;
        DadPool pool;
    }

    error WrongChain();
    error InvalidParameters();
    error InvalidFactory();

    function run(address operator, bytes32 dadDidHash, uint16 swapFeeBps)
        external
        returns (Deployment memory d)
    {
        _validate(operator, dadDidHash, swapFeeBps);
        vm.startBroadcast(operator);
        d = _deploySmoke(new DadPoolFactory(), operator, dadDidHash, swapFeeBps);
        vm.stopBroadcast();
    }

    function smokeOn(DadPoolFactory factory, address operator, bytes32 dadDidHash, uint16 swapFeeBps)
        external
        returns (Deployment memory d)
    {
        _validate(operator, dadDidHash, swapFeeBps);
        if (address(factory).code.length == 0) revert InvalidFactory();
        vm.startBroadcast(operator);
        d = _deploySmoke(factory, operator, dadDidHash, swapFeeBps);
        vm.stopBroadcast();
    }

    function _validate(address operator, bytes32 dadDidHash, uint16 swapFeeBps) private view {
        if (block.chainid != SEPOLIA) revert WrongChain();
        if (operator == address(0) || dadDidHash == bytes32(0) || swapFeeBps > 100) {
            revert InvalidParameters();
        }
    }

    function _deploySmoke(DadPoolFactory factory, address operator, bytes32 didHash, uint16 feeBps)
        private
        returns (Deployment memory d)
    {
        d.factory = factory;
        d.a = new MockReserveA(operator);
        d.b = new MockReserveB(operator);
        d.pool = DadPool(
            factory.createPool(
                address(d.a), address(d.b), feeBps, address(0), didHash, "D@D Liquidity Share", "DLP"
            )
        );
        require(factory.isPool(address(d.pool)) && d.pool.totalSupply() == 0, "unexpected pool");
        require(d.pool.tokenA() == address(d.a) && d.pool.tokenB() == address(d.b), "wrong pair");
        require(d.pool.dadDidHash() == didHash && d.pool.swapFeeBps() == feeBps, "wrong binding");
        require(d.pool.feeRecipient() == address(0), "unexpected payout");

        uint256 deadline = block.timestamp + VALID_FOR;
        require(d.a.approve(address(d.pool), SEED_PER_TOKEN));
        require(d.b.approve(address(d.pool), SEED_PER_TOKEN));
        uint256 lock = d.pool.MINIMUM_LIQUIDITY();
        (,, uint256 minted) =
            d.pool.addLiquidity(SEED_PER_TOKEN, SEED_PER_TOKEN, SEED_PER_TOKEN - lock, deadline);
        require(d.pool.balanceOf(d.pool.DEAD()) == lock, "missing lock");

        require(d.a.approve(address(d.pool), SWAP_IN));
        uint256 quote = d.pool.quoteOut(address(d.a), SWAP_IN);
        require(d.pool.swap(address(d.a), SWAP_IN, quote, deadline) == quote, "swap mismatch");

        // Leave half the operator's shares in the live test pool for follow-up checks.
        uint256 burn = minted / 2;
        uint256 minA = burn * (SEED_PER_TOKEN + SWAP_IN) / SEED_PER_TOKEN;
        uint256 minB = burn * (SEED_PER_TOKEN - quote) / SEED_PER_TOKEN;
        d.pool.removeLiquidity(burn, minA, minB, deadline);
        (uint256 a, uint256 b) = d.pool.getReserves();
        require(
            d.a.balanceOf(address(d.pool)) == a && d.b.balanceOf(address(d.pool)) == b, "reserve mismatch"
        );
        require(d.pool.balanceOf(operator) == minted - burn, "share mismatch");
    }
}
