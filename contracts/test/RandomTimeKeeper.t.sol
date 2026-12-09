// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";

import {DCAC} from "../src/DCAC.sol";
import {RandomTimeKeeper} from "../src/keepers/RandomTimeKeeper.sol";
import {ISwapAdapter} from "../src/interfaces/ISwapAdapter.sol";
import {MockUSDC, MockStock, MockFeed, MockSwapAdapter} from "../src/mocks/Mocks.sol";

contract RandomTimeKeeperTest is Test {
    DCAC b;
    RandomTimeKeeper rk;
    MockUSDC usdc;
    MockSwapAdapter venue;
    MockStock nvda;
    MockFeed nvdaFeed;

    address admin = makeAddr("admin");
    address treasury = makeAddr("treasury");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    uint64 constant TICK = 10 minutes;

    function setUp() public {
        vm.warp(1_760_000_000);
        vm.roll(1_000_000);
        vm.startPrank(admin);
        usdc = new MockUSDC();
        venue = new MockSwapAdapter(admin);
        b = new DCAC(usdc, ISwapAdapter(address(venue)), treasury, admin);
        nvda = new MockStock("NVIDIA", "NVDA", 18, admin);
        nvdaFeed = new MockFeed(8, 180e8, admin);
        nvda.setMinter(address(venue));
        venue.setFeed(address(nvda), nvdaFeed);
        b.setAsset(address(nvda), nvdaFeed, true);
        rk = new RandomTimeKeeper(b, TICK);
        b.setKeeper(keeper, true);
        b.setKeeper(address(rk), true);
        vm.stopPrank();

        for (uint256 i; i < 2; ++i) {
            address u = i == 0 ? alice : bob;
            usdc.mint(u, 10_000e6);
            vm.prank(u);
            usdc.approve(address(b), type(uint256).max);
        }
    }

    function _create(address who, uint64 interval) internal returns (uint256) {
        address[] memory tokens = new address[](1);
        tokens[0] = address(nvda);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 2e6;
        vm.prank(who);
        return b.createPlan("p", tokens, amounts, interval, 3, false, false, type(uint256).max);
    }

    /// One keeper check: move time and blocks on by a tick, give the seed block a fresh hash, refresh the price.
    function _tick() internal {
        vm.warp(block.timestamp + TICK);
        vm.roll(block.number + 300);
        uint256 last = block.number - 1;
        uint256 seedBlock = last - (last % 128);
        vm.setBlockhash(seedBlock, keccak256(abi.encode("seed", seedBlock)));
        _refresh();
    }

    function _refresh() internal {
        int256 a = nvdaFeed.answer();
        vm.prank(admin);
        nvdaFeed.setPrice(a);
    }

    function _run() internal returns (uint256) {
        vm.prank(keeper);
        return rk.run(10);
    }

    function _plan(uint256 id) internal view returns (DCAC.Plan memory p) {
        (p,) = b.getPlan(id);
    }

    // ---------------------------------------------------------------- toggle

    function test_onlyOwnerSets() public {
        uint256 id = _create(alice, 1 days);
        vm.prank(bob);
        vm.expectRevert(RandomTimeKeeper.NotPlanOwner.selector);
        rk.setRandomTime(id, true);
        vm.prank(alice);
        rk.setRandomTime(id, true);
        assertTrue(rk.randomTime(id));
        vm.prank(alice);
        rk.setRandomTime(id, false);
        assertFalse(rk.randomTime(id));
    }

    function test_latestSetsNewestPlan() public {
        _create(alice, 1 days);
        uint256 id2 = _create(alice, 1 days);
        vm.prank(alice);
        rk.setRandomTimeLatest(true);
        assertTrue(rk.randomTime(id2));
        assertFalse(rk.randomTime(id2 - 1));
        vm.prank(bob);
        vm.expectRevert(RandomTimeKeeper.NoPlan.selector);
        rk.setRandomTimeLatest(true);
    }

    function test_onlyKeepersRun() public {
        vm.prank(bob);
        vm.expectRevert(RandomTimeKeeper.NotKeeper.selector);
        rk.run(3);
    }

    // ---------------------------------------------------------------- timing

    function test_plainPlanRunsWhenDue() public {
        uint256 id = _create(alice, 1 days);
        assertEq(_run(), 1, "first buy at creation");
        assertEq(_plan(id).buysDone, 1);
        vm.warp(block.timestamp + 1 days);
        _refresh();
        assertEq(rk.dueCount(), 1);
        assertEq(_run(), 1);
        assertEq(_plan(id).buysDone, 2);
    }

    function test_shortPlansIgnoreRandom() public {
        uint256 id = _create(alice, 1 hours);
        vm.prank(alice);
        rk.setRandomTime(id, true);
        assertTrue(rk.isDue(id), "hourly plans always run when due");
        assertEq(rk.latestRun(id), _plan(id).nextRun);
    }

    /// 40 daily plans with random time on, all due at the same moment: each runs exactly once, somewhere in the
    /// first 12 hours, spread out rather than at the due time; the next buy stays anchored to the original slot.
    function test_randomPlansSpreadAcrossHalfTheInterval() public {
        uint256 n = 40;
        uint256[] memory ids = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            ids[i] = _create(i % 2 == 0 ? alice : bob, 1 days);
            vm.prank(i % 2 == 0 ? alice : bob);
            rk.setRandomTime(ids[i], true);
        }
        // Creation makes the first buy due now; random time applies to that one too.
        uint64 due = _plan(ids[0]).nextRun;
        uint256[] memory ranAt = new uint256[](n);
        uint256 done;
        for (uint256 t; t <= 12 hours / TICK + 1 && done < n; ++t) {
            if (t > 0) _tick();
            vm.prank(keeper);
            rk.run(n);
            for (uint256 i; i < n; ++i) {
                if (ranAt[i] == 0 && _plan(ids[i]).buysDone == 1) {
                    ranAt[i] = block.timestamp;
                    ++done;
                }
            }
        }
        assertEq(done, n, "every plan ran within half its interval");
        uint256 sum;
        uint256 atDue;
        uint256 lastHalf;
        for (uint256 i; i < n; ++i) {
            uint256 off = ranAt[i] - due;
            assertLe(off, 12 hours);
            if (off == 0) ++atDue;
            if (off > 6 hours) ++lastHalf;
            sum += off;
            assertEq(_plan(ids[i]).nextRun, due + 1 days, "next buy keeps the original slot");
        }
        console.log("mean delay (min)", sum / n / 60, "ran at due time", atDue);
        console.log("ran in hours 6-12", lastHalf);
        assertLt(atDue, 6, "most don't run the moment they are due");
        assertGt(sum / n, 3 hours, "spread out, not bunched at the start");
        assertLt(sum / n, 9 hours, "and not bunched at the deadline");
        assertGt(lastHalf, 8);
        assertLt(lastHalf, 32);
    }

    function test_deadlineForcesRun() public {
        uint256 id = _create(alice, 1 days);
        vm.prank(alice);
        rk.setRandomTime(id, true);
        uint64 due = _plan(id).nextRun;
        vm.warp(due + 12 hours);
        _refresh();
        assertTrue(rk.isDue(id));
        assertEq(rk.latestRun(id), due + 12 hours);
        assertEq(_run(), 1);
    }

    function test_turningOffRunsNow() public {
        uint256 id = _create(alice, 1 days);
        vm.prank(alice);
        rk.setRandomTime(id, true);
        vm.prank(alice);
        rk.setRandomTime(id, false);
        assertTrue(rk.isDue(id));
        assertEq(_run(), 1);
    }

    /// A run that bought nothing (stale price) is retried an hour later at once, not after a fresh random wait.
    function test_retryIsNotDelayed() public {
        uint256 id = _create(alice, 1 days);
        vm.prank(alice);
        rk.setRandomTime(id, true);
        vm.warp(block.timestamp + 27 hours); // past the deadline: runs for sure, but the price is stale (limit 26h)
        vm.prank(keeper);
        rk.run(1);
        DCAC.Plan memory p = _plan(id);
        assertEq(p.buysDone, 0);
        assertEq(p.skippedRuns, 1, "skipped for a stale price");
        vm.warp(p.nextRun);
        _refresh();
        assertTrue(rk.isDue(id), "retry runs as soon as it is due");
        assertEq(_run(), 1);
        assertEq(_plan(id).buysDone, 1);
    }

    function test_scanGasPerPlan() public {
        for (uint256 i; i < 40; ++i) _create(alice, 1 days);
        _run();
        uint256 g = gasleft();
        rk.dueCount();
        console.log("scan gas per plan", (g - gasleft()) / 40);
    }

    function test_rejectsBadTick() public {
        vm.expectRevert(RandomTimeKeeper.BadTick.selector);
        new RandomTimeKeeper(b, 30);
        vm.expectRevert(RandomTimeKeeper.BadTick.selector);
        new RandomTimeKeeper(b, 2 hours);
    }
}
