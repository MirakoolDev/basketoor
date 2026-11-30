// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";

/// @notice A stock's price around the clock. Its Chainlink feed only updates while the exchange is open, but its
/// Aerodrome pool trades all the time. This feed answers:
/// - Chainlink's price while Chainlink is fresh (updated within `freshFor`): market hours.
/// - Otherwise the pool's checked 30-minute average (`PoolTwapFeed`: median of slices, refuses spikes, an
///   off-average price now, or thin liquidity), as long as it is within `maxGapBps` of Chainlink's last price and
///   Chainlink last updated within `maxClosedFor` (a long weekend). Nights, weekends and holidays.
/// - Otherwise 0, which DCAC reads as "no usable price": the leg is skipped and its USDC stays in the plan.
/// DCAC then holds every fill to within its slippage bound of whichever price this answers.
contract AfterHoursFeed is IAggregatorV3 {
    uint8 public constant override decimals = 8;

    IAggregatorV3 public immutable chainlink;
    IAggregatorV3 public immutable pool;
    uint32 public immutable freshFor;
    uint32 public immutable maxClosedFor;
    uint16 public immutable maxGapBps;

    enum Source {
        Chainlink,
        Pool,
        None
    }

    error BadConfig();

    constructor(IAggregatorV3 chainlink_, IAggregatorV3 pool_, uint32 freshFor_, uint32 maxClosedFor_, uint16 maxGapBps_) {
        if (chainlink_.decimals() != decimals || pool_.decimals() != decimals) revert BadConfig();
        if (freshFor_ == 0 || maxClosedFor_ <= freshFor_ || maxClosedFor_ > 7 days || maxGapBps_ == 0 || maxGapBps_ > 2_000) {
            revert BadConfig();
        }
        chainlink = chainlink_;
        pool = pool_;
        freshFor = freshFor_;
        maxClosedFor = maxClosedFor_;
        maxGapBps = maxGapBps_;
    }

    function description() external pure returns (string memory) {
        return "Chainlink, else checked Aerodrome TWAP / USD";
    }

    function latestRoundData() external view override returns (uint80, int256 answer, uint256, uint256 updatedAt, uint80) {
        uint256 price;
        Source s;
        (price, s, updatedAt) = read();
        answer = int256(price);
        return (1, answer, updatedAt, updatedAt, 1);
    }

    /// @notice The price (8 decimals, 0 when none), where it came from, and when it is from. A Chainlink answer keeps
    /// Chainlink's own time; a pool answer is computed on read, so it is now.
    function read() public view returns (uint256 price, Source source, uint256 updatedAt) {
        (uint256 cl, uint256 clAt) = _get(chainlink);
        if (cl != 0 && clAt + freshFor >= block.timestamp) return (cl, Source.Chainlink, clAt);
        if (cl == 0 || clAt + maxClosedFor < block.timestamp) return (0, Source.None, clAt);
        (uint256 p,) = _get(pool);
        if (p == 0) return (0, Source.None, clAt);
        uint256 gap = p > cl ? p - cl : cl - p;
        if (gap * 10_000 > cl * maxGapBps) return (0, Source.None, clAt);
        return (p, Source.Pool, block.timestamp);
    }

    function _get(IAggregatorV3 feed) internal view returns (uint256 price, uint256 at) {
        try feed.latestRoundData() returns (uint80, int256 answer, uint256, uint256 updated, uint80) {
            if (answer > 0) return (uint256(answer), updated);
        } catch {}
        return (0, 0);
    }
}
