// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {ISwapAdapter} from "../interfaces/ISwapAdapter.sol";
import {ICLPool, ICLFactory} from "./AerodromeCLAdapter.sol";

/// @notice Adds two-pool routes (USDC -> WETH -> token) for tokens whose Aerodrome liquidity is against WETH rather
/// than USDC, such as cbETH, AERO and LINK. Any pair without a route goes to `direct`, the existing one-pool
/// AerodromeCLAdapter, unchanged, so the stocks, ETH and cbBTC keep their pools and their owner-set routing.
/// Like the one-pool adapter it checks `minOut` itself and refuses partial fills, so a thin pool makes the leg's
/// swap revert (DCAC skips the leg and keeps its USDC). DCAC still checks what reaches the recipient against
/// its oracle price, so a route can't fill below DCAC's bound however it's set.
/// Trust: the owner picks the pools, only among pools one of Aerodrome's two Slipstream factories created (AERO's
/// WETH pool is only on the older one); same key as DCAC's owner.
contract AerodromeRoutedAdapter is ISwapAdapter, Ownable2Step {
    using SafeERC20 for IERC20;

    uint160 internal constant MIN_SQRT_RATIO = 4295128739;
    uint160 internal constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;

    struct Route {
        ICLPool first; // tokenIn <-> mid
        address mid;
        ICLPool second; // mid <-> tokenOut
    }

    ICLFactory public immutable factory;
    ICLFactory public immutable legacyFactory;
    ISwapAdapter public immutable direct;
    mapping(address tokenIn => mapping(address tokenOut => Route)) public routes;

    /// @dev The pool we're mid-swap with; only it may call the callback.
    address transient activePool;

    event RouteSet(address indexed tokenIn, address indexed tokenOut, address mid, address first, address second);

    error WrongPool();
    error PartialFill();
    error Slippage(uint256 out, uint256 minOut);
    error UnexpectedCallback();

    constructor(ICLFactory factory_, ICLFactory legacyFactory_, ISwapAdapter direct_, address owner_) Ownable(owner_) {
        factory = factory_;
        legacyFactory = legacyFactory_;
        direct = direct_;
    }

    /// @notice Routes tokenIn -> mid -> tokenOut through `first` then `second` (the reverse is set too). Pass
    /// address(0) for both pools to remove the route; the pair then goes to `direct` again.
    function setRoute(address tokenIn, address mid, address tokenOut, ICLPool first, ICLPool second) external onlyOwner {
        if (address(first) == address(0) && address(second) == address(0)) {
            delete routes[tokenIn][tokenOut];
            delete routes[tokenOut][tokenIn];
            emit RouteSet(tokenIn, tokenOut, address(0), address(0), address(0));
            return;
        }
        if (tokenIn == tokenOut || mid == tokenIn || mid == tokenOut) revert WrongPool();
        _check(first, tokenIn, mid);
        _check(second, mid, tokenOut);
        routes[tokenIn][tokenOut] = Route(first, mid, second);
        routes[tokenOut][tokenIn] = Route(second, mid, first);
        emit RouteSet(tokenIn, tokenOut, mid, address(first), address(second));
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address recipient)
        external
        returns (uint256 amountOut)
    {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        Route memory r = routes[tokenIn][tokenOut];
        if (address(r.first) == address(0)) {
            IERC20(tokenIn).forceApprove(address(direct), amountIn);
            amountOut = direct.swap(tokenIn, tokenOut, amountIn, minOut, recipient);
            IERC20(tokenIn).forceApprove(address(direct), 0);
            return amountOut;
        }
        uint256 midOut = _swap(r.first, tokenIn, amountIn, address(this));
        amountOut = _swap(r.second, r.mid, midOut, recipient);
        if (amountOut < minOut) revert Slippage(amountOut, minOut);
    }

    /// @dev Aerodrome Slipstream pools call the Uniswap v3 callback name.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external {
        if (msg.sender != activePool || activePool == address(0)) revert UnexpectedCallback();
        address tokenIn = abi.decode(data, (address));
        uint256 owed = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta);
        IERC20(tokenIn).safeTransfer(msg.sender, owed);
    }

    /// @dev Exact-input swap of all of `amountIn`; refuses to leave any of it behind.
    function _swap(ICLPool pool, address tokenIn, uint256 amountIn, address to) internal returns (uint256 out) {
        bool zeroForOne = tokenIn == pool.token0();
        activePool = address(pool);
        (int256 a0, int256 a1) = pool.swap(
            to, zeroForOne, int256(amountIn), zeroForOne ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1, abi.encode(tokenIn)
        );
        activePool = address(0);
        (int256 paid, int256 got) = zeroForOne ? (a0, a1) : (a1, a0);
        if (uint256(paid) != amountIn) revert PartialFill();
        out = uint256(-got);
    }

    function _check(ICLPool pool, address a, address b) internal view {
        if (address(pool) == address(0)) revert WrongPool();
        (address t0, address t1) = (pool.token0(), pool.token1());
        if (!((t0 == a && t1 == b) || (t0 == b && t1 == a))) revert WrongPool();
        int24 ts = pool.tickSpacing();
        if (factory.getPool(t0, t1, ts) != address(pool) && legacyFactory.getPool(t0, t1, ts) != address(pool)) {
            revert WrongPool();
        }
    }
}
