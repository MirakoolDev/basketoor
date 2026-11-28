// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {DCAC} from "src/DCAC.sol";
import {ISwapAdapter} from "src/interfaces/ISwapAdapter.sol";
import {IAggregatorV3} from "src/interfaces/IAggregatorV3.sol";
import {AerodromeRoutedAdapter} from "src/adapters/AerodromeRoutedAdapter.sol";
import {ICLPool, ICLFactory} from "src/adapters/AerodromeCLAdapter.sol";

contract Tok is ERC20 {
    constructor(string memory s) ERC20(s, s) {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }
}

/// A pool at a fixed rate (token1 per token0, 1e18-scaled) that pays first and collects in the callback, like a
/// Slipstream pool. `fillBps` < 10_000 spends only part of the input.
contract FakePool {
    address public token0;
    address public token1;
    int24 public tickSpacing = 100;
    uint256 public rate;
    uint256 public fillBps = 10_000;

    constructor(address a, address b, uint256 rate_) {
        (token0, token1, rate) = (a, b, rate_);
    }

    function setFill(uint256 bps) external {
        fillBps = bps;
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 a0, int256 a1)
    {
        uint256 paid = uint256(amountSpecified) * fillBps / 10_000;
        uint256 out = zeroForOne ? paid * rate / 1e18 : paid * 1e18 / rate;
        Tok(zeroForOne ? token1 : token0).mint(recipient, out);
        (a0, a1) = zeroForOne ? (int256(paid), -int256(out)) : (-int256(out), int256(paid));
        address tin = zeroForOne ? token0 : token1;
        uint256 before = IERC20(tin).balanceOf(address(this));
        (bool ok,) = msg.sender.call(abi.encodeWithSignature("uniswapV3SwapCallback(int256,int256,bytes)", a0, a1, data));
        require(ok && IERC20(tin).balanceOf(address(this)) >= before + paid, "not paid");
    }
}

contract FakeFactory {
    mapping(bytes32 => address) pools;

    function add(FakePool p) external {
        pools[keccak256(abi.encode(p.token0(), p.token1(), p.tickSpacing()))] = address(p);
    }

    function getPool(address a, address b, int24 ts) external view returns (address) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        address p = pools[keccak256(abi.encode(t0, t1, ts))];
        return p != address(0) ? p : pools[keccak256(abi.encode(a, b, ts))];
    }
}

/// Stands in for the one-pool AerodromeCLAdapter: pays 2 tokenOut per tokenIn.
contract FakeDirect is ISwapAdapter {
    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address recipient)
        external
        returns (uint256 out)
    {
        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        out = amountIn * 2;
        require(out >= minOut, "slippage");
        Tok(tokenOut).mint(recipient, out);
    }
}

contract AerodromeRoutedAdapterTest is Test {
    Tok usdc = new Tok("USDC");
    Tok weth = new Tok("WETH");
    Tok aero = new Tok("AERO");
    Tok stock = new Tok("STOCK");
    FakeFactory factory = new FakeFactory();
    FakeFactory legacy = new FakeFactory();
    FakeDirect direct = new FakeDirect();
    FakePool first;
    FakePool second;
    AerodromeRoutedAdapter adapter;
    address alice = makeAddr("alice");

    function setUp() public {
        first = new FakePool(address(usdc), address(weth), 0.5e18); // 0.5 WETH per USDC
        second = new FakePool(address(aero), address(weth), 0.25e18); // AERO is token0: 0.25 WETH per AERO
        factory.add(first);
        factory.add(second);
        adapter = new AerodromeRoutedAdapter(ICLFactory(address(factory)), ICLFactory(address(legacy)), direct, address(this));
        adapter.setRoute(address(usdc), address(weth), address(aero), ICLPool(address(first)), ICLPool(address(second)));
        usdc.mint(address(this), 1_000e18);
        usdc.approve(address(adapter), type(uint256).max);
    }

    function test_twoHopBuy() public {
        uint256 out = adapter.swap(address(usdc), address(aero), 100e18, 0, alice);
        assertEq(out, 200e18, "100 USDC -> 50 WETH -> 200 AERO");
        assertEq(aero.balanceOf(alice), 200e18);
        assertEq(weth.balanceOf(address(adapter)), 0, "no WETH left behind");
        assertEq(usdc.balanceOf(address(adapter)), 0, "no USDC left behind");
    }

    function test_unroutedPairGoesDirect() public {
        uint256 out = adapter.swap(address(usdc), address(stock), 10e18, 20e18, alice);
        assertEq(out, 20e18);
        assertEq(stock.balanceOf(alice), 20e18);
        assertEq(usdc.allowance(address(adapter), address(direct)), 0, "approval cleared");
        assertEq(usdc.balanceOf(address(adapter)), 0);
    }

    function test_reverseRouteIsSet() public view {
        (ICLPool f, address mid, ICLPool s) = adapter.routes(address(aero), address(usdc));
        assertEq(address(f), address(second));
        assertEq(mid, address(weth));
        assertEq(address(s), address(first));
    }

    function test_refusesBelowMinOut() public {
        vm.expectRevert(abi.encodeWithSelector(AerodromeRoutedAdapter.Slippage.selector, 200e18, 201e18));
        adapter.swap(address(usdc), address(aero), 100e18, 201e18, alice);
    }

    function test_refusesPartialFillOnEitherHop() public {
        first.setFill(9_000);
        vm.expectRevert(AerodromeRoutedAdapter.PartialFill.selector);
        adapter.swap(address(usdc), address(aero), 100e18, 0, alice);
        first.setFill(10_000);
        second.setFill(9_999);
        vm.expectRevert(AerodromeRoutedAdapter.PartialFill.selector);
        adapter.swap(address(usdc), address(aero), 100e18, 0, alice);
    }

    function test_setRouteChecksPools() public {
        FakePool stray = new FakePool(address(usdc), address(weth), 1e18); // from neither factory
        vm.expectRevert(AerodromeRoutedAdapter.WrongPool.selector);
        adapter.setRoute(address(usdc), address(weth), address(aero), ICLPool(address(stray)), ICLPool(address(second)));
        vm.expectRevert(AerodromeRoutedAdapter.WrongPool.selector); // second pool pairs WETH/AERO, not WETH/STOCK
        adapter.setRoute(address(usdc), address(weth), address(stock), ICLPool(address(first)), ICLPool(address(second)));
        vm.expectRevert(AerodromeRoutedAdapter.WrongPool.selector);
        adapter.setRoute(address(usdc), address(usdc), address(aero), ICLPool(address(first)), ICLPool(address(second)));
        vm.expectRevert(AerodromeRoutedAdapter.WrongPool.selector);
        adapter.setRoute(address(usdc), address(weth), address(aero), ICLPool(address(0)), ICLPool(address(second)));
    }

    function test_acceptsPoolFromLegacyFactory() public {
        FakePool old = new FakePool(address(stock), address(weth), 1e18);
        legacy.add(old);
        adapter.setRoute(address(usdc), address(weth), address(stock), ICLPool(address(first)), ICLPool(address(old)));
        assertEq(adapter.swap(address(usdc), address(stock), 10e18, 0, alice), 5e18, "10 USDC -> 5 WETH -> 5 STOCK");
    }

    function test_onlyOwnerSetsRoutes() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        adapter.setRoute(address(usdc), address(weth), address(aero), ICLPool(address(0)), ICLPool(address(0)));
    }

    function test_removingRouteFallsBackToDirect() public {
        adapter.setRoute(address(usdc), address(weth), address(aero), ICLPool(address(0)), ICLPool(address(0)));
        (ICLPool f,,) = adapter.routes(address(aero), address(usdc));
        assertEq(address(f), address(0), "both directions removed");
        uint256 out = adapter.swap(address(usdc), address(aero), 10e18, 0, alice);
        assertEq(out, 20e18, "direct venue's rate");
    }

    function test_callbackOnlyFromActivePool() public {
        vm.expectRevert(AerodromeRoutedAdapter.UnexpectedCallback.selector);
        adapter.uniswapV3SwapCallback(1, 0, abi.encode(address(usdc)));
        vm.prank(address(first));
        vm.expectRevert(AerodromeRoutedAdapter.UnexpectedCallback.selector);
        adapter.uniswapV3SwapCallback(1, 0, abi.encode(address(usdc)));
    }
}

/// Against live Base mainnet: the deployed DCAC, its one-pool venue, and Chainlink. Set BASE_RPC_URL.
contract AerodromeRoutedAdapterForkTest is Test {
    DCAC constant DC = DCAC(0xC9A54a67cDC9f78B7D8207fAF46Ff92663a03313);
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant VENUE = 0x27826d88468904cF97C2DcE28E344A16E3693645;
    address constant KEEPER = 0x3DAb104D8A1338Bb728310453DeBb6f2dc9D2Ef9;
    ICLFactory constant FACTORY = ICLFactory(0x9CB220581b91b0C83223012FE69688b92aD07a76);
    ICLFactory constant LEGACY = ICLFactory(0x5e7BB104d84c7CB9B682AaC2F3d509f5F406809A);
    address constant USDC_WETH = 0x4A7af46bC8aBc00048c6c7920a1488DAF568366c; // ETH's listed pool

    address constant CBETH = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;
    address constant AERO = 0x940181a94A35A4569E4529A3CDfB74e38FD98631;
    address constant LINK = 0x88Fb150BDc53A65fe94Dea0c9BA0a6dAf8C6e196;

    AerodromeRoutedAdapter adapter;
    address alice = makeAddr("alice");

    struct Asset {
        address token;
        address pool; // deepest WETH pool (AERO's is on the legacy factory)
        address feed; // Chainlink USD
        string name;
    }

    function _assets() internal pure returns (Asset[3] memory) {
        return [
            Asset(CBETH, 0x03bf20662F76312aEc31EF28d4a024E1ECa108Af, 0xd7818272B9e248357d13057AAb0B417aF31E817d, "cbETH"),
            Asset(AERO, 0x82321f3BEB69f503380D6B233857d5C43562e2D0, 0x4EC5970fC728C5f65ba413992CD5fF6FD70fcfF0, "AERO"),
            Asset(LINK, 0x0Ae5f0a9D1B7824d340c56070Dc3a329E4A75a75, 0x17CAb8FE31E32f08326e5E27412894e49B0f9D65, "LINK")
        ];
    }

    function _fork() internal returns (bool) {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return false;
        vm.createSelectFork(rpc);
        adapter = new AerodromeRoutedAdapter(FACTORY, LEGACY, ISwapAdapter(VENUE), address(this));
        Asset[3] memory a = _assets();
        for (uint256 i; i < 3; i++) {
            adapter.setRoute(USDC, WETH, a[i].token, ICLPool(USDC_WETH), ICLPool(a[i].pool));
        }
        return true;
    }

    /// $100 into each token, compared with Chainlink: inside DCAC's 1.5% bound.
    function test_fork_routesFillNearChainlink() public {
        if (!_fork()) return;
        Asset[3] memory a = _assets();
        for (uint256 i; i < 3; i++) {
            deal(USDC, address(this), 100e6);
            IERC20(USDC).approve(address(adapter), 100e6);
            uint256 out = adapter.swap(USDC, a[i].token, 100e6, 0, alice);
            (, int256 price,,,) = IAggregatorV3(a[i].feed).latestRoundData();
            uint256 atOracle = 100e6 * 1e18 * 10 ** IAggregatorV3(a[i].feed).decimals() / (uint256(price) * 1e6);
            uint256 bps = out * 10_000 / atOracle;
            console.log(a[i].name, "fill vs Chainlink (bps)", bps);
            assertGt(bps, 9_850, "inside DCAC's 1.5% bound");
            assertEq(IERC20(WETH).balanceOf(address(adapter)), 0, "no WETH left behind");
        }
        assertEq(IERC20(USDC).balanceOf(address(adapter)), 0);
    }

    /// The live DCAC switched to the routed adapter: a plan with ETH (direct pool), cbETH and AERO (two hops)
    /// buys all three, and an existing direct route (cbBTC) still works.
    function test_fork_dcacBuysRoutedAndDirect() public {
        if (!_fork()) return;
        Asset[3] memory a = _assets();
        vm.startPrank(DC.owner());
        DC.setSwapAdapter(adapter);
        DC.setAsset(a[0].token, IAggregatorV3(a[0].feed), true);
        DC.setAsset(a[1].token, IAggregatorV3(a[1].feed), true);
        vm.stopPrank();

        address[] memory tokens = new address[](4);
        (tokens[0], tokens[1], tokens[2], tokens[3]) = (WETH, CBETH, AERO, 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf);
        uint256[] memory amounts = new uint256[](4);
        (amounts[0], amounts[1], amounts[2], amounts[3]) = (10e6, 10e6, 10e6, 10e6);
        deal(USDC, alice, 1_000e6);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(DC), type(uint256).max);
        uint256 id = DC.createPlan("routed", tokens, amounts, 1 days, 3, false, false, type(uint256).max);
        vm.stopPrank();

        vm.prank(KEEPER);
        DC.executeDue(10);
        (, DCAC.Leg[] memory legs) = DC.getPlan(id);
        for (uint256 i; i < 4; i++) {
            console.log("leg", i, legs[i].received);
            assertEq(legs[i].spent, 10e6, "leg filled");
        }
        assertEq(IERC20(AERO).balanceOf(alice), legs[2].received);
    }
}
