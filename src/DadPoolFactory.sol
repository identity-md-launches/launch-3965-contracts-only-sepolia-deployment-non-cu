// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DadPool} from "./DadPool.sol";

/// @notice Permissionless directory. Repeated pairs and DID hashes are intentional.
/// @dev DPFL identifies the registry. There is no transferable factory asset or administrative role.
contract DadPoolFactory {
    string public constant symbol = "DPFL";
    uint256 public constant totalSupply = 0;

    struct Labels {
        string name;
        string symbol;
    }

    address[] public allPools;
    mapping(address creator => uint256 count) public poolsCreated;
    mapping(address pool => bool registered) public isPool;
    mapping(address pool => Labels) public poolMetadata;

    error EmptyLabel();

    event PoolCreated(
        address indexed pool,
        address indexed creator,
        bytes32 indexed dadDidHash,
        address tokenA,
        address tokenB,
        uint16 swapFeeBps,
        address feeRecipient
    );

    function allPoolsLength() external view returns (uint256) {
        return allPools.length;
    }

    /// @notice The supplied labels identify the registry entry. All LP receipts use D@D Liquidity Share / DLP.
    /// @dev Deploys a fresh pool even when another caller has registered the very same configuration.
    function createPool(
        address tokenA,
        address tokenB,
        uint16 swapFeeBps,
        address feeRecipient,
        bytes32 dadDidHash,
        string calldata name,
        string calldata symbol_
    ) external returns (address pool) {
        if (tokenA.code.length == 0 || tokenB.code.length == 0) {
            revert DadPool.InvalidPair();
        }
        if (feeRecipient == address(this)) revert DadPool.InvalidRecipient();
        if (bytes(name).length == 0 || bytes(symbol_).length == 0) revert EmptyLabel();

        // Other creators cannot shift the address between a simulated registration and its inclusion.
        bytes32 salt = keccak256(abi.encode(msg.sender, poolsCreated[msg.sender]++));
        pool = address(new DadPool{salt: salt}(tokenA, tokenB, swapFeeBps, feeRecipient, dadDidHash));
        isPool[pool] = true;
        allPools.push(pool);
        poolMetadata[pool] = Labels(name, symbol_);
        emit PoolCreated(pool, msg.sender, dadDidHash, tokenA, tokenB, swapFeeBps, feeRecipient);
    }
}
