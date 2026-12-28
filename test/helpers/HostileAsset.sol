// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TestAsset} from "../PoolTestBase.sol";

/// @dev Deliberately dishonest settlement fixtures, enabled only for one sender.
contract HostileAsset is TestAsset {
    enum Mode {
        Normal,
        RevertTransfer,
        InvalidBoolean,
        EmptyReturnWithoutTransfer,
        OverCredit,
        RefundSender
    }

    error TransferBlocked(address from, address to, uint256 amount);

    Mode public mode;
    address public trigger;

    constructor() TestAsset("hostile reserve") {}

    function configure(address from, Mode mode_) external {
        trigger = from;
        mode = mode_;
    }

    function burnForTest(address from, uint256 amount) external {
        _burn(from, amount);
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (from != trigger || mode == Mode.Normal) {
            super._update(from, to, amount);
            return;
        }
        if (mode == Mode.RevertTransfer) revert TransferBlocked(from, to, amount);
        if (mode == Mode.EmptyReturnWithoutTransfer) {
            assembly ("memory-safe") { return(0, 0) }
        }

        super._update(from, to, amount);
        if (mode == Mode.OverCredit) super._update(address(0), to, 1);
        if (mode == Mode.RefundSender) super._update(address(0), from, amount + 1);
        if (mode == Mode.InvalidBoolean) {
            assembly ("memory-safe") {
                mstore(0, 2)
                return(0, 32)
            }
        }
    }
}
