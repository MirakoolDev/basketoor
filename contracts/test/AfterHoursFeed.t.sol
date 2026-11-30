// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";

import {DCAC} from "src/DCAC.sol";
import {IAggregatorV3} from "src/interfaces/IAggregatorV3.sol";
import {AfterHoursFeed} from "src/feeds/AfterHoursFeed.sol";
import {PoolTwapFeed, ICLPoolOracle} from "src/feeds/PoolTwapFeed.sol";
import {MockFeed} from "src/mocks/Mocks.sol";

contract AfterHoursFeedTest is Test {
    MockFeed cl;
    MockFeed pool;
    AfterHoursFeed feed;

    uint32 constant FRESH = 2 hours;
    uint32 constant CLOSED = 100 hours;
    uint16 constant GAP = 1_000; // 10%

    function setUp() public {
        vm.warp(1_800_000_000);
        cl = new MockFeed(8, 100e8, address(this));
        pool = new MockFeed(8, 101e8, address(this));
        feed = new AfterHoursFeed(cl, pool, FRESH, CLOSED, GAP);
    }

    function _answer() internal view returns (int256 a, uint256 at) {
        (, a,, at,) = feed.latestRoundData();
    }

    function test_marketHoursUseChainlink() public view {
        (int256 a, uint256 at) = _answer();
        assertEq(a, 100e8);
        assertEq(at, block.timestamp);
        (, AfterHoursFeed.Source s,) = feed.read();
        assertEq(uint8(s), uint8(AfterHoursFeed.Source.Chainlink));
    }

    function test_afterHoursUsePoolAsOfNow() public {
        vm.warp(block.timestamp + 3 hours); // Chainlink stops at the close
        (int256 a, uint256 at) = _answer();
        assertEq(a, 101e8, "the pool's checked average");
        assertEq(at, block.timestamp, "fresh, so DCAC's staleness check passes");
    }

    function test_weekendUsesPool() public {
        vm.warp(block.timestamp + 64 hours); // Friday close to Monday open
        (int256 a,) = _answer();
        assertEq(a, 101e8);
    }

    function test_tooLongClosedGivesNothing() public {
        vm.warp(block.timestamp + CLOSED + 1);
        (int256 a,) = _answer();
        assertEq(a, 0, "Chainlink gone for longer than a long weekend: no price");
    }

    function test_poolTooFarFromLastCloseGivesNothing() public {
        vm.warp(block.timestamp + 3 hours);
        pool.setPrice(111e8); // 11% above Friday's close
        (int256 a,) = _answer();
        assertEq(a, 0);
        pool.setPrice(89e8);
        (a,) = _answer();
        assertEq(a, 0);
        pool.setPrice(110e8); // exactly 10%: allowed
        (a,) = _answer();
        assertEq(a, 110e8);
    }

    function test_poolRefusingGivesNothing() public {
        vm.warp(block.timestamp + 3 hours);
        pool.setPrice(0); // PoolTwapFeed answers 0 on a spike, an off-average price or a thin pool
        (int256 a,) = _answer();
        assertEq(a, 0);
    }

    function test_brokenChainlinkGivesNothing() public {
        cl.setPrice(0);
        (int256 a,) = _answer();
        assertEq(a, 0, "no last close to check the pool against");
    }

    function test_freshChainlinkWinsOverPool() public {
        vm.warp(block.timestamp + 3 hours);
        cl.setPrice(105e8); // market reopens
        (int256 a,) = _answer();
        assertEq(a, 105e8);
    }

    function test_rejectsBadConfig() public {
        MockFeed six = new MockFeed(6, 1e6, address(this));
        vm.expectRevert(AfterHoursFeed.BadConfig.selector);
        new AfterHoursFeed(six, pool, FRESH, CLOSED, GAP);
        vm.expectRevert(AfterHoursFeed.BadConfig.selector);
        new AfterHoursFeed(cl, pool, 0, CLOSED, GAP);
        vm.expectRevert(AfterHoursFeed.BadConfig.selector);
        new AfterHoursFeed(cl, pool, FRESH, FRESH, GAP);
        vm.expectRevert(AfterHoursFeed.BadConfig.selector);
        new AfterHoursFeed(cl, pool, FRESH, 8 days, GAP);
        vm.expectRevert(AfterHoursFeed.BadConfig.selector);
        new AfterHoursFeed(cl, pool, FRESH, CLOSED, 2_001);
    }

    // ---------------------------------------------------------------- against live Base (set BASE_RPC_URL)

    DCAC constant DC = DCAC(0xC9A54a67cDC9f78B7D8207fAF46Ff92663a03313);
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

    /// Run on a weekend or at night: the stocks' Chainlink feeds are stale, so DCAC has no price for them today.
    /// With this feed listed instead, DCAC prices them from their pools, close to Friday's close.
    function test_fork_pricesClosedStocks() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        _check("SPCXc", 0xb2000000000000000000007b9fcbd005511aCBd5, 0x880dB7Dda4407D99508574E680d067D1164B3cFE, 0x6A634B235903C4ad6376892180d6fF8612e3Fa68);
        _check("ANTc", 0xb20000000000000000000016e38FD364d271Ba28, 0x599C4225FE90214795a0be228D20d7680f8CED15, 0xeEDc7412E991a3F2BD693eb2aC7fB0F27d4660dA);
        _check("CRCLc", 0xB20000000000000000000019f6E7C675b73C2e4D, 0x294666AD6a415E8C33Af801225c04079BB4f1133, 0x0231cF2635D1E17bB5c2462cc7504Ba1fBd61f33);
        _check("AAPLc", 0xb200000000000000000000C2e324d24d7eEcd1fb, 0xF5FCB9CDAFcE67d50AfEf298F88E709d2B946BA6, 0x787f13dEa48Db0897CbCDD985de77809D837F988);
    }

    function _check(string memory name, address token, address p, address chainlink) internal {
        PoolTwapFeed twap = new PoolTwapFeed(ICLPoolOracle(p), token, USDC, 8, 6, 1800, 6, 150, 5_000e6);
        AfterHoursFeed f = new AfterHoursFeed(IAggregatorV3(chainlink), twap, FRESH, CLOSED, GAP);
        (, int256 last,, uint256 lastAt,) = IAggregatorV3(chainlink).latestRoundData();
        (uint256 price, AfterHoursFeed.Source s, uint256 at) = f.read();
        console.log(name, "Chainlink age (h)", (block.timestamp - lastAt) / 1 hours);
        console.log("  Chainlink, feed, source", uint256(last), price, uint8(s));
        (, PoolTwapFeed.Status ts,, uint256 depth) = twap.read();
        console.log("  pool check, depth $", uint8(ts), depth / 1e6);
        if (ts != PoolTwapFeed.Status.Ok) return; // the pool refuses right now; DCAC skips the leg, as it should
        (,, bool usableBefore) = DC.priceOf(token);
        // Coinbase stock tokens are B20 precompiles a Foundry fork can't execute: answer setAsset's decimals() read.
        vm.mockCall(token, abi.encodeWithSignature("decimals()"), abi.encode(uint8(8)));
        vm.prank(DC.owner());
        DC.setAsset(token, f, true);
        (uint256 dcPrice,, bool usable) = DC.priceOf(token);
        if (block.timestamp - lastAt > FRESH) {
            assertEq(uint8(s), uint8(AfterHoursFeed.Source.Pool), name);
            assertEq(at, block.timestamp);
            assertTrue(usable, "DCAC has a price for it now");
            if (block.timestamp - lastAt > 26 hours) assertFalse(usableBefore, "it had none with Chainlink alone");
        } else {
            assertEq(uint8(s), uint8(AfterHoursFeed.Source.Chainlink), name);
        }
        assertEq(dcPrice, price);
    }
}
