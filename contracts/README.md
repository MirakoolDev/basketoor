# DCAC contracts

Foundry project for DCAC. Solidity 0.8.28, via-IR, OpenZeppelin 5.4.

Live on Base at [`0xC9A54a67cDC9f78B7D8207fAF46Ff92663a03313`](https://basescan.org/address/0xC9A54a67cDC9f78B7D8207fAF46Ff92663a03313#code), with the Aerodrome adapter at [`0x27826d88468904cF97C2DcE28E344A16E3693645`](https://basescan.org/address/0x27826d88468904cF97C2DcE28E344A16E3693645#code). Both are verified on Basescan and Sourcify. Every address is in [`deployments/8453.json`](deployments/8453.json).

| | |
|---|---|
| `src/DCAC.sol` | Plans, escrow, savings vault accounting, execution, auto-rebalance, shared baskets, fees, admin |
| `src/adapters/AerodromeCLAdapter.sol` | Mainnet swap venue: owner-set Aerodrome Slipstream pools |
| `src/adapters/AerodromeRoutedAdapter.sol` | Two-pool routes (USDC → WETH → token) for crypto whose Aerodrome liquidity is against WETH: cbETH, AERO, LINK. Every other pair goes to the one-pool adapter unchanged. Pools from either Slipstream factory. Not deployed yet, not audited; the owner turns it on from `#/stocks` |
| `src/adapters/UniswapV3Adapter.sol` | Alternative venue, unused |
| `src/feeds/PoolTwapFeed.sol` | Price from a stock's own Aerodrome pool for stocks with no Chainlink feed: median of six 5-minute slices, refuses on spikes, an off-average pool price or thin liquidity. Fixed after the re-audit, not re-reviewed; listed per stock by the owner from `#/stocks` |
| `src/feeds/AfterHoursFeed.sol` | A market-hours stock's price around the clock: Chainlink while it updated in the last 2 hours, else the stock's own `PoolTwapFeed` within 10% of Chainlink's last price, for up to 100 hours. Not deployed yet, not audited; the owner switches stocks to it from `#/stocks` |
| `src/adapters/BankrIndexRouter.sol` | Venue that buys Bankr index tokens through their Uniswap v4 pool and passes every other swap to the routed adapter (which passes anything without a route to the Aerodrome adapter). Not deployed yet, not audited |
| `src/feeds/BankrIndexNavFeed.sol` | A Bankr index's buy price: basket value per token from Bankr's IndexLens plus the index fee. Not deployed yet, not audited |
| `src/mocks/` | Testnet stand-ins |
| `test/` | `forge test` (105 tests; fork tests run with `BASE_RPC_URL` set) |
| `script/DeployTestnet.s.sol` | Local / Base Sepolia deploy with mocks |

Audits and how each finding was resolved: [`AUDIT.md`](AUDIT.md).

```shell
forge build
forge test
```

Bankr index buys against live Base: `BASE_RPC_URL=https://base-rpc.publicnode.com forge test --match-path test/BankrIndex.t.sol` and `bash script/simulate-bankr-index.sh`.

To verify a new deployment, pass the constructor arguments: DCAC takes `(usdc, adapter, treasury, owner)`, the adapter `(aerodromeClFactory, owner)`.

```shell
forge verify-contract <address> src/DCAC.sol:DCAC --chain 8453 --verifier sourcify --constructor-args <abi-encoded args>
```
