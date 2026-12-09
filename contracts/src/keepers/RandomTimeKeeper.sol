// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DCAC} from "../DCAC.sol";

/// @notice Lets a plan buy at a random time instead of the same minute every period. The keeper calls `run`
/// instead of DCAC's `executeDue`; this contract is itself one of DCAC's keepers and passes the plans it picks
/// to `executeMany`. No change to DCAC: it still checks that a plan is due, and its schedule stays anchored to
/// the original slot (next buy = this slot + interval), so a late buy never drifts the plan.
///
/// A plan with random time on, an interval of a day or more and no failed run pending is not run as soon as it
/// is due. Instead, at each keeper check during the first half of its interval, it runs with probability
/// 1 / (checks left in that half), so the run lands uniformly across the half; at the end it runs for sure.
/// The draw uses a block hash from the last 128 blocks (about 4 minutes on Base), so nobody can know the time
/// further ahead than that. Base's sequencer orders blocks and could see it sooner; the plan's owner can't pick
/// it either way. Every fill is still held to DCAC's slippage bound against the oracle price.
///
/// Only the plan's owner can turn random time on or off; only DCAC's keepers can call `run`.
contract RandomTimeKeeper {
    DCAC public immutable dcac;
    /// @notice How often the keeper checks, in seconds. The draw assumes one check per `tick`.
    uint64 public immutable tick;
    /// @notice Shorter plans always run as soon as they are due.
    uint64 public constant MIN_INTERVAL = 1 days;
    /// @dev The draw's block hash changes every this many blocks, so a read and a write a few blocks apart agree.
    uint256 internal constant SEED_BLOCKS = 128;

    mapping(uint256 id => bool) public randomTime;

    event RandomTimeSet(uint256 indexed id, address indexed owner, bool on);

    error NotPlanOwner();
    error NoPlan();
    error NotKeeper();
    error BadTick();

    constructor(DCAC dcac_, uint64 tick_) {
        if (tick_ < 1 minutes || tick_ > 1 hours) revert BadTick();
        dcac = dcac_;
        tick = tick_;
    }

    /// @notice Turn random time on or off for one of your plans.
    function setRandomTime(uint256 id, bool on) external {
        (DCAC.Plan memory p,) = dcac.getPlan(id);
        if (p.owner != msg.sender || p.owner == address(0)) revert NotPlanOwner();
        _set(id, on);
    }

    /// @notice Turn random time on or off for your newest plan. For a wallet batch that creates a plan and sets
    /// this in one go, before the new plan's id is known.
    function setRandomTimeLatest(bool on) external {
        uint256[] memory ids = dcac.plansOf(msg.sender);
        if (ids.length == 0) revert NoPlan();
        _set(ids[ids.length - 1], on);
    }

    /// @notice Run up to `maxRuns` plans that are due now, with random-time plans counted only once their draw
    /// comes up. Same gas rule as DCAC's `executeDue`: each plan needs its `gasFor(id)` left.
    function run(uint256 maxRuns) external returns (uint256) {
        if (!dcac.keepers(msg.sender)) revert NotKeeper();
        uint256[] memory ids = dueIds(maxRuns);
        if (ids.length == 0) return 0;
        return dcac.executeMany(ids);
    }

    /// @notice The plans `run(maxRuns)` would run in this block. Starts from DCAC's own list of due plans (cheap,
    /// in DCAC's fair rotating order); only random-time plans among them need a full read for their draw.
    function dueIds(uint256 maxRuns) public view returns (uint256[] memory ids) {
        uint256[] memory due = dcac.duePlans(type(uint256).max);
        uint256 cap = due.length < maxRuns ? due.length : maxRuns;
        ids = new uint256[](cap);
        uint256 n;
        for (uint256 i; i < due.length && n < cap; ++i) {
            if (!randomTime[due[i]] || isDue(due[i])) ids[n++] = due[i];
        }
        assembly {
            mstore(ids, n)
        }
    }

    /// @notice How many plans `run` would run now with no limit; the keeper's "anything to do?" check.
    function dueCount() external view returns (uint256) {
        return dueIds(type(uint256).max).length;
    }

    function isDue(uint256 id) public view returns (bool) {
        (DCAC.Plan memory p,) = dcac.getPlan(id);
        if (!p.active || block.timestamp < p.nextRun) return false;
        if (!randomTime[id] || p.interval < MIN_INTERVAL || p.skippedRuns > 0) return true;
        uint256 deadline = uint256(p.nextRun) + p.interval / 2;
        if (block.timestamp >= deadline) return true;
        uint256 checksLeft = (deadline - block.timestamp + tick - 1) / tick;
        return uint256(keccak256(abi.encode(_seed(), id, p.nextRun))) % checksLeft == 0;
    }

    /// @notice The latest a random-time plan's current buy can run: due time + half its interval.
    function latestRun(uint256 id) external view returns (uint256) {
        (DCAC.Plan memory p,) = dcac.getPlan(id);
        if (!randomTime[id] || p.interval < MIN_INTERVAL || p.skippedRuns > 0) return p.nextRun;
        return uint256(p.nextRun) + p.interval / 2;
    }

    function _seed() internal view returns (bytes32) {
        uint256 last = block.number - 1;
        return blockhash(last - (last % SEED_BLOCKS));
    }

    function _set(uint256 id, bool on) internal {
        randomTime[id] = on;
        emit RandomTimeSet(id, msg.sender, on);
    }
}
