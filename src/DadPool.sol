// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

/// @notice An isolated constant-product pair. Its only token is a pro-rata claim on its own reserves.
/// @dev All quantities use the respective token's raw units. No external price or decimals are consulted.
contract DadPool is ERC20, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    uint256 public constant BPS = 10_000;
    uint16 public constant MAX_SWAP_FEE_BPS = 100;
    uint256 public constant RECIPIENT_SHARE_BPS = 5_000;
    uint256 public constant MINIMUM_LIQUIDITY = 1_000;
    address public constant DEAD = address(0xdead);

    // Products of two reserves, even scaled by BPS, fit in uint256.
    uint256 public constant MAX_RESERVE = type(uint112).max;

    address public immutable tokenA;
    address public immutable tokenB;
    uint16 public immutable swapFeeBps;
    address public immutable feeRecipient;
    bytes32 public immutable dadDidHash;

    uint112 private _reserveA;
    uint112 private _reserveB;

    error InvalidPair();
    error InvalidRecipient();
    error InvalidDid();
    error FeeTooHigh();
    error InvalidToken();
    error Expired();
    error ZeroAmount();
    error ReserveLimit();
    error InsufficientLiquidity();
    error Slippage();
    error LockedShares();
    error InexactTransfer(address token);
    error ReserveDeficit();
    error DecreasedProduct();

    event LiquidityAdded(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares);
    event LiquidityRemoved(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares);
    event Swap(
        address indexed trader,
        address indexed tokenIn,
        uint256 amountIn,
        uint256 amountOut,
        uint256 lpFee,
        uint256 recipientFee
    );
    event SurplusSkimmed(address indexed caller, uint256 amountA, uint256 amountB);

    constructor(
        address tokenA_,
        address tokenB_,
        uint16 swapFeeBps_,
        address feeRecipient_,
        bytes32 dadDidHash_
    ) ERC20("D@D Liquidity Share", "DLP") {
        if (
            tokenA_ == address(0) || tokenB_ == address(0) || tokenA_ == tokenB_ || tokenA_ == address(this)
                || tokenB_ == address(this)
        ) revert InvalidPair();
        if (swapFeeBps_ > MAX_SWAP_FEE_BPS) revert FeeTooHigh();
        if (
            feeRecipient_ != address(0)
                && (feeRecipient_ == address(this) || feeRecipient_ == tokenA_ || feeRecipient_ == tokenB_)
        ) {
            revert InvalidRecipient();
        }
        if (dadDidHash_ == bytes32(0)) revert InvalidDid();

        tokenA = tokenA_;
        tokenB = tokenB_;
        swapFeeBps = swapFeeBps_;
        feeRecipient = feeRecipient_;
        dadDidHash = dadDidHash_;
    }

    /// @notice Recorded reserves in creation order. Direct transfers do not change the price.
    function getReserves() external view returns (uint256 reserveA, uint256 reserveB) {
        return (_reserveA, _reserveB);
    }

    /// @notice Return the amounts actually needed and the shares delivered to the caller, excluding the lock.
    function previewAddLiquidity(uint256 maxA, uint256 maxB)
        public
        view
        returns (uint256 amountA, uint256 amountB, uint256 shares)
    {
        if (maxA == 0 || maxB == 0) revert ZeroAmount();
        if (maxA > MAX_RESERVE || maxB > MAX_RESERVE) revert ReserveLimit();
        uint256 supply = totalSupply();
        if (supply == 0) {
            uint256 initial = Math.sqrt(maxA * maxB);
            if (initial <= MINIMUM_LIQUIDITY) revert InsufficientLiquidity();
            return (maxA, maxB, initial - MINIMUM_LIQUIDITY);
        }

        // Floor shares and round both required inputs up. Unused maxima stay in the user's wallet.
        // supply^2 <= reserveA * reserveB, so supply is also bounded by MAX_RESERVE.
        shares = Math.min(maxA * supply / _reserveA, maxB * supply / _reserveB);
        if (shares == 0) revert InsufficientLiquidity();
        amountA = Math.ceilDiv(shares * _reserveA, supply);
        amountB = Math.ceilDiv(shares * _reserveB, supply);
        if (amountA + _reserveA > MAX_RESERVE || amountB + _reserveB > MAX_RESERVE) revert ReserveLimit();
    }

    /// @notice The first LP chooses the initial price. All later deposits buy shares at the existing ratio.
    function addLiquidity(uint256 maxA, uint256 maxB, uint256 minShares, uint256 deadline)
        external
        nonReentrant
        returns (uint256 amountA, uint256 amountB, uint256 shares)
    {
        if (block.timestamp > deadline) revert Expired();
        (amountA, amountB, shares) = previewAddLiquidity(maxA, maxB);
        if (shares < minShares) revert Slippage();

        _setReserves(_reserveA + amountA, _reserveB + amountB);
        if (totalSupply() == 0) _mint(DEAD, MINIMUM_LIQUIDITY);
        _mint(msg.sender, shares);
        emit LiquidityAdded(msg.sender, amountA, amountB, shares);

        _pull(tokenA, amountA);
        _pull(tokenB, amountB);
        _checkBacking();
    }

    /// @notice Redeem only the caller's own shares. Rounding stays in reserves for the remaining shares.
    function removeLiquidity(uint256 shares, uint256 minA, uint256 minB, uint256 deadline)
        external
        nonReentrant
        returns (uint256 amountA, uint256 amountB)
    {
        if (block.timestamp > deadline) revert Expired();
        if (shares == 0) revert ZeroAmount();
        if (shares > balanceOf(msg.sender)) revert InsufficientLiquidity();

        uint256 supply = totalSupply();
        amountA = shares * _reserveA / supply;
        amountB = shares * _reserveB / supply;
        if (amountA < minA || amountB < minB) revert Slippage();

        _burn(msg.sender, shares);
        _setReserves(_reserveA - amountA, _reserveB - amountB);
        emit LiquidityRemoved(msg.sender, amountA, amountB, shares);

        // A very small LP balance may only be worth a whole base unit on one side.
        _push(tokenA, msg.sender, amountA);
        _push(tokenB, msg.sender, amountB);
        _checkBacking();
    }

    /// @notice Exact-input quote inclusive of the fee. Small trades may quote zero and cannot execute.
    function quoteOut(address tokenIn, uint256 amountIn) public view returns (uint256) {
        if (tokenIn != tokenA && tokenIn != tokenB) revert InvalidToken();
        if (amountIn == 0) revert ZeroAmount();
        (uint256 x, uint256 y) = tokenIn == tokenA ? (_reserveA, _reserveB) : (_reserveB, _reserveA);
        if (x == 0 || y == 0) revert InsufficientLiquidity();
        if (amountIn > MAX_RESERVE - x) revert ReserveLimit();

        // Keep the fee fractional until the final division, including for low-decimal tokens.
        uint256 adjusted = amountIn * (BPS - swapFeeBps);
        return adjusted * y / (x * BPS + adjusted);
    }

    /// @notice Swap the caller's exact input. Only the local recipient's share leaves the input reserve.
    function swap(address tokenIn, uint256 amountIn, uint256 minOut, uint256 deadline)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        if (block.timestamp > deadline) revert Expired();
        amountOut = quoteOut(tokenIn, amountIn);
        if (amountOut == 0) revert InsufficientLiquidity();
        if (amountOut < minOut) revert Slippage();

        uint256 scaledFee = amountIn * swapFeeBps;
        uint256 payout = feeRecipient == address(0) ? 0 : scaledFee * RECIPIENT_SHARE_BPS / (BPS * BPS);
        bool aIn = tokenIn == tokenA;
        uint256 nextA = aIn ? _reserveA + amountIn - payout : _reserveA - amountOut;
        uint256 nextB = aIn ? _reserveB - amountOut : _reserveB + amountIn - payout;
        if (nextA * nextB < uint256(_reserveA) * _reserveB) revert DecreasedProduct();

        _setReserves(nextA, nextB);
        emit Swap(msg.sender, tokenIn, amountIn, amountOut, scaledFee / BPS - payout, payout);

        _pull(tokenIn, amountIn);
        _push(tokenIn, feeRecipient, payout);
        _push(aIn ? tokenB : tokenA, msg.sender, amountOut);
        _checkBacking();
    }

    /// @notice Anyone can return unaccounted direct transfers to circulation. Never touches LP reserves.
    /// @dev Use an allowance and addLiquidity/swap. Never pre-send tokens.
    function skimSurplus() external nonReentrant {
        (uint256 excessA, uint256 excessB) = _checkBacking();
        if (excessA == 0 && excessB == 0) revert ZeroAmount();
        emit SurplusSkimmed(msg.sender, excessA, excessB);
        _push(tokenA, msg.sender, excessA);
        _push(tokenB, msg.sender, excessB);
        _checkBacking();
    }

    function _setReserves(uint256 a, uint256 b) private {
        _reserveA = a.toUint112();
        _reserveB = b.toUint112();
    }

    // Check both sides. A token may charge the sender extra even if the receiver got the full amount.
    function _pull(address asset, uint256 amount) private {
        IERC20 token = IERC20(asset);
        uint256 payer = token.balanceOf(msg.sender);
        uint256 pool = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        _checkDelta(token, msg.sender, address(this), payer, pool, amount);
    }

    function _push(address asset, address to, uint256 amount) private {
        if (amount == 0) return;
        IERC20 token = IERC20(asset);
        uint256 pool = token.balanceOf(address(this));
        uint256 receiver = token.balanceOf(to);
        token.safeTransfer(to, amount);
        _checkDelta(token, address(this), to, pool, receiver, amount);
    }

    function _checkDelta(
        IERC20 token,
        address from,
        address to,
        uint256 beforeFrom,
        uint256 beforeTo,
        uint256 amount
    ) private view {
        uint256 afterFrom = token.balanceOf(from);
        uint256 afterTo = token.balanceOf(to);
        if (
            afterFrom > beforeFrom || beforeFrom - afterFrom != amount || afterTo < beforeTo
                || afterTo - beforeTo != amount
        ) revert InexactTransfer(address(token));
    }

    // A transfer in the other asset must not have reduced backing via a callback.
    function _checkBacking() private view returns (uint256 excessA, uint256 excessB) {
        uint256 balanceA = IERC20(tokenA).balanceOf(address(this));
        uint256 balanceB = IERC20(tokenB).balanceOf(address(this));
        if (balanceA < _reserveA || balanceB < _reserveB) revert ReserveDeficit();
        return (balanceA - _reserveA, balanceB - _reserveB);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == DEAD || to == address(this)) revert LockedShares();
        super._update(from, to, value);
    }
}
