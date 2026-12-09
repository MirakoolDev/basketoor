import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { useAccount, usePublicClient, useReadContract } from "wagmi";
import { encodeFunctionData, getAddress, parseAbi, type Address, type Hex, type PublicClient } from "viem";
import { dcacAbi } from "./abi";
import { dep, explorer } from "./config";
import { useSend, useSendTxs } from "./data";
import { money } from "./format";
import { Button, Card, Pill, Spinner, StockLogo } from "./ui";
import { SiteFooter, SiteNav } from "./Landing";
import bytecode from "./deploy/bytecode.json";
import { CREATE2_DEPLOYER, afterHoursFeeds, create2, twapFeedArgs } from "./deploy/plan";
import { ALL_MAINNET_ASSETS, MAINNET, MAINNET_ASSETS, ROUTED_ASSETS, type MainnetAsset, type RoutedAsset } from "./deploy/mainnet";
import { ROUTED, ROUTER } from "./Indexes";
import { RANDOM_KEEPER, useRandomTimeReady } from "./randomTime";

/// Coinbase stocks with no Chainlink feed, priced instead by PoolTwapFeed from their own Aerodrome pool. This page
/// runs the feed's checks against each pool live, and lets DCAC's owner list a stock that passes: grow the pool's
/// price history if needed, deploy its feed, route it through the pool, and enable it on DCAC.
export const CANDIDATES = ALL_MAINNET_ASSETS.filter((a) => !a.chainlink && a.kind === "stock");

const T = MAINNET.twap;
const poolAbi = parseAbi([
  "function slot0() view returns (uint160 sqrtPriceX96, int24 tick, uint16 observationIndex, uint16 observationCardinality, uint16 observationCardinalityNext, bool unlocked)",
  "function liquidity() view returns (uint128)",
  "function token0() view returns (address)",
  "function observe(uint32[] secondsAgos) view returns (int56[] tickCumulatives, uint160[] secondsPerLiquidityCumulativeX128s)",
  "function increaseObservationCardinalityNext(uint16 observationCardinalityNext)",
]);
/// Multicall3 (same address on every chain). Bundles calls anyone may make into one transaction, so they cost one
/// signature even in a wallet that can't batch. Owner-only calls can't go through it: the caller would be Multicall3.
const MULTICALL3 = "0xcA11bde05977b3631167028862bE2a173976CA11" as const;
const multicallAbi = parseAbi(["function aggregate3((address target, bool allowFailure, bytes callData)[] calls) payable returns ((bool success, bytes returnData)[])"]);
/// Split so each transaction stays well under Base's 16.7M per-transaction gas cap. A deploy costs roughly 250 gas
/// per byte of its init code (code storage plus calldata) and ~100k on top; a PoolTwapFeed is ~1.6M.
/// Growing a pool's history costs ~23k per new observation slot, so those calls pass their own `gas`.
function multicall(calls: { to: Address; data: Hex; gas?: number }[]): { to: Address; data: Hex }[] {
  const BUDGET = 10_000_000;
  const cost = (c: { data: Hex; gas?: number }) => c.gas ?? ((c.data.length - 2) / 2) * 250 + 100_000;
  const chunks: { to: Address; data: Hex }[][] = [];
  let used = Infinity;
  for (const c of calls) {
    if (used + cost(c) > BUDGET) {
      chunks.push([]);
      used = 0;
    }
    chunks[chunks.length - 1].push(c);
    used += cost(c);
  }
  return chunks.map((chunk) =>
    chunk.length === 1
      ? chunk[0]
      : { to: MULTICALL3, data: encodeFunctionData({ abi: multicallAbi, functionName: "aggregate3", args: [chunk.map((c) => ({ target: c.to, allowFailure: false, callData: c.data }))] }) },
  );
}

const adapterAbi = parseAbi(["function pools(address tokenIn, address tokenOut) view returns (address)", "function setPool(address tokenIn, address tokenOut, address pool)"]);

export const twapFeed = (a: MainnetAsset) => create2(`twap-feed:${a.token.toLowerCase()}`, bytecode.PoolTwapFeed, twapFeedArgs(a));

type Check = "ok" | "no-history" | "unsteady" | "spot-away" | "thin";
type Row = { a: MainnetAsset; listed: boolean; price: number; depth: number; check: Check; observations: number; routed: boolean };

const CHECK_TEXT: Record<Check, string> = {
  ok: "Passes",
  "no-history": "Pool can't report 30 minutes yet",
  unsteady: "Price moved too much in the last 30 min",
  "spot-away": "Pool price now is off its average",
  thin: `Under ${money(Number(T.minDepthUsdc) / 1e6, { digits: 0 })} to move 1%`,
};

const floorDiv = (a: bigint, b: bigint) => (a < 0n && a % b !== 0n ? a / b - 1n : a / b);

/// The same checks PoolTwapFeed makes, computed here so they can be shown before a feed exists.
async function checkPool(pc: PublicClient, a: MainnetAsset, minDepthUsdc: bigint = T.minDepthUsdc): Promise<Omit<Row, "a" | "listed" | "routed">> {
  const step = T.window / T.slices;
  const ago = Array.from({ length: T.slices + 1 }, (_, i) => T.window - i * step);
  const [slot0, L, token0, observed] = await Promise.all([
    pc.readContract({ address: a.pool, abi: poolAbi, functionName: "slot0" }),
    pc.readContract({ address: a.pool, abi: poolAbi, functionName: "liquidity" }),
    pc.readContract({ address: a.pool, abi: poolAbi, functionName: "token0" }),
    pc.readContract({ address: a.pool, abi: poolAbi, functionName: "observe", args: [ago] }).catch(() => undefined),
  ]);
  const [sqrtP, spot, , , cardNext] = slot0;
  const usdcIs0 = token0.toLowerCase() === MAINNET.usdc.toLowerCase();
  const sq = Number(sqrtP) / 2 ** 96;
  const depth = ((usdcIs0 ? Number(L) / sq : Number(L) * sq) * 0.004988) / 1e6;
  const priceAt = (tick: number) => {
    const raw = 1.0001 ** tick; // token1 per token0, raw units
    return usdcIs0 ? (1 / raw) * 10 ** (a.decimals - 6) : raw * 10 ** (a.decimals - 6);
  };
  if (!observed) return { price: priceAt(spot), depth, check: "no-history", observations: cardNext };
  const cum = observed[0];
  const means = Array.from({ length: T.slices }, (_, i) => Number(floorDiv(cum[i + 1] - cum[i], BigInt(step))));
  const median = [...means].sort((x, y) => x - y)[Math.floor((means.length - 1) / 2)];
  const far = (t: number) => Math.abs(t - median) > T.maxDeviationTicks;
  const check: Check = means.some(far) ? "unsteady" : far(spot) ? "spot-away" : depth * 1e6 < Number(minDepthUsdc) ? "thin" : "ok";
  return { price: priceAt(median), depth, check, observations: cardNext };
}

function useRows() {
  const pc = usePublicClient();
  return useQuery({
    queryKey: ["twap-candidates"],
    enabled: !!pc,
    refetchInterval: 60_000,
    queryFn: async (): Promise<Row[]> =>
      Promise.all(
        CANDIDATES.map(async (a) => {
          const [asset, route, c] = await Promise.all([
            pc!.readContract({ address: dep.dcac, abi: dcacAbi, functionName: "assets", args: [a.token] }),
            pc!.readContract({ address: dep.venue, abi: adapterAbi, functionName: "pools", args: [MAINNET.usdc, a.token] }),
            checkPool(pc as PublicClient, a),
          ]);
          return { a, listed: asset[3], routed: getAddress(route) === getAddress(a.pool), ...c };
        }),
      ),
  });
}

export function ListStocks() {
  const rows = useRows();
  const { address } = useAccount();
  const owner = useReadContract({ address: dep.dcac, abi: dcacAbi, functionName: "owner" });
  const isOwner = !!address && !!owner.data && address.toLowerCase() === (owner.data as string).toLowerCase();
  const data = rows.data ?? [];
  const order: Record<Check, number> = { ok: 0, thin: 1, unsteady: 2, "spot-away": 3, "no-history": 4 };
  const sorted = [...data].sort((x, y) => Number(x.listed) - Number(y.listed) || order[x.check] - order[y.check] || y.depth - x.depth);
  const readyRows = data.filter((r) => !r.listed && r.check === "ok");
  const ready = readyRows.length;
  const sendTxs = useSendTxs();
  const pc = usePublicClient();
  const [busy, setBusy] = useState<string>();
  const [error, setError] = useState<string>();

  /// Owner only: list every ready stock at once, one step per batch (where the wallet can batch). Re-running skips
  /// what is already done.
  async function listAll() {
    setError(undefined);
    try {
      setBusy("Preparing…");
      const codes = await Promise.all(readyRows.map((r) => pc?.getCode({ address: twapFeed(r.a).address })));
      // Anyone may grow a pool's history or deploy a feed, so those go in one Multicall3 transaction.
      const open = [
        ...readyRows
          .filter((r) => r.observations < T.observations)
          .map((r) => ({
            to: r.a.pool,
            data: encodeFunctionData({ abi: poolAbi, functionName: "increaseObservationCardinalityNext", args: [T.observations] }),
            gas: (T.observations - r.observations) * 23_500 + 100_000, // 900 -> 1,200 measured at 6.97M
          })),
        ...readyRows.filter((_, i) => !codes[i] || codes[i] === "0x").map((r) => ({ to: CREATE2_DEPLOYER, data: twapFeed(r.a).data })),
      ];
      const owner = [
        ...readyRows
          .filter((r) => !r.routed)
          .map((r) => ({ to: dep.venue, data: encodeFunctionData({ abi: adapterAbi, functionName: "setPool", args: [MAINNET.usdc, r.a.token, r.a.pool] }) })),
        ...readyRows.map((r) => ({ to: dep.dcac, data: encodeFunctionData({ abi: dcacAbi, functionName: "setAsset", args: [r.a.token, twapFeed(r.a).address, true] }) })),
      ];
      // A wallet batch runs as one transaction, so each heavy chunk goes alone; the light owner calls go together.
      const heavy = multicall(open);
      for (const [i, tx] of heavy.entries()) {
        setBusy(`Preparing price feeds ${i + 1} of ${heavy.length}…`);
        await sendTxs([tx]);
      }
      setBusy(`Listing ${readyRows.length} stocks…`);
      await sendTxs(owner);
      await rows.refetch();
    } catch (e) {
      setError((e as { shortMessage?: string }).shortMessage ?? (e as Error).message.split("\n")[0]);
    } finally {
      setBusy(undefined);
    }
  }

  return (
    <div className="min-h-dvh">
      <SiteNav />
      <main className="mx-auto max-w-4xl px-4 py-10">
        {isOwner && <RandomTimes />}
        <AroundTheClock isOwner={isOwner} />

        <div className="mt-12 mb-1 font-mono text-xs tracking-widest text-faint uppercase">More stocks</div>
        <h1 className="headline text-[34px]">Stocks priced from their own market</h1>
        <p className="mt-2 max-w-2xl text-sm text-muted">
          These Coinbase stocks have no Chainlink feed. DCAC can price them from a 30-minute average of their Aerodrome pool, but only when that
          average can be trusted: every 5-minute slice and the price now within about 1.5% of the median, and at least{" "}
          {money(Number(T.minDepthUsdc) / 1e6, { digits: 0 })} needed to move the pool 1%. A stock that fails a check at buy time is skipped and
          retried; its USDC stays in the basket. The price is the token's onchain market price, which can drift from the exchange.
        </p>

        {rows.isLoading ? (
          <Spinner />
        ) : rows.error ? (
          <Card className="mt-6">Couldn't read the pools on Base. Try again in a moment.</Card>
        ) : (
          <>
            <div className="mt-6 flex flex-wrap items-center gap-3 text-sm text-muted">
              <span>
                {data.filter((r) => r.listed).length} listed · {ready} ready to list · {data.length} in all
              </span>
              {isOwner && ready > 0 && (
                <Button onClick={listAll} disabled={!!busy}>
                  {busy ?? `List all ${ready} ready`}
                </Button>
              )}
            </div>
            {error && <p className="mt-2 text-sm text-down">{error}</p>}
            <div className="mt-3 space-y-2">
              {sorted.map((r) => (
                <StockRow key={r.a.token} r={r} isOwner={isOwner} onDone={() => rows.refetch()} />
              ))}
            </div>
          </>
        )}
        <p className="mt-6 text-xs text-faint">
          Checks run live in your browser against Base, the same way the price contract runs them on every buy. Contract:{" "}
          <a className="underline underline-offset-2" href="https://github.com/MirakoolDev/basketoor/blob/main/contracts/src/feeds/PoolTwapFeed.sol" target="_blank" rel="noreferrer">
            PoolTwapFeed.sol
          </a>
          . Not audited since the fix for the re-audit's findings 1 and 6.
        </p>

        <MoreCrypto isOwner={isOwner} />
      </main>
      <SiteFooter />
    </div>
  );
}

function StockRow({ r, isOwner, onDone }: { r: Row; isOwner: boolean; onDone: () => void }) {
  const send = useSend();
  const sendTxs = useSendTxs();
  const pc = usePublicClient();
  const [busy, setBusy] = useState<string>();
  const [error, setError] = useState<string>();
  const feed = twapFeed(r.a);

  /// Owner only. Each step is skipped when it's already done, so a half-finished listing can be resumed.
  async function list() {
    setError(undefined);
    try {
      if (r.observations < T.observations) {
        setBusy("Growing price history…");
        await send([{ address: r.a.pool, abi: poolAbi, functionName: "increaseObservationCardinalityNext", args: [T.observations] }]);
      }
      const code = await pc?.getCode({ address: feed.address });
      if (!code || code === "0x") {
        setBusy("Deploying price feed…");
        await sendTxs([{ to: CREATE2_DEPLOYER, data: feed.data }]);
      }
      if (!r.routed) {
        setBusy("Routing through its pool…");
        await send([{ address: dep.venue, abi: adapterAbi, functionName: "setPool", args: [MAINNET.usdc, r.a.token, r.a.pool] }]);
      }
      setBusy("Listing…");
      await send([{ address: dep.dcac, abi: dcacAbi, functionName: "setAsset", args: [r.a.token, feed.address, true] }]);
      onDone();
    } catch (e) {
      setError((e as { shortMessage?: string }).shortMessage ?? (e as Error).message.split("\n")[0]);
    } finally {
      setBusy(undefined);
    }
  }

  return (
    <Card className="py-3">
      <div className="flex flex-wrap items-center gap-3">
        <StockLogo symbol={r.a.symbol} token={r.a.token} kind="stock" size={32} />
        <div className="min-w-0 flex-1">
          <div className="flex items-center gap-2 font-semibold">
            {r.a.symbol}c
            {r.listed ? <Pill tone="up">● listed</Pill> : r.check === "ok" ? <Pill tone="brand">ready</Pill> : <Pill>{CHECK_TEXT[r.check]}</Pill>}
          </div>
          <div className="truncate text-xs text-muted">{r.a.name}</div>
        </div>
        <div className="num w-24 text-right text-sm">
          <div className="font-semibold">{money(r.price)}</div>
          <div className="text-[11px] text-faint">pool price</div>
        </div>
        <div className="num w-28 text-right text-sm">
          <div className={r.depth * 1e6 >= Number(T.minDepthUsdc) ? "" : "text-muted"}>{money(r.depth, { digits: 0 })}</div>
          <div className="text-[11px] text-faint">to move it 1%</div>
        </div>
        {isOwner && !r.listed && (
          <Button className="w-full sm:w-auto" onClick={list} disabled={!!busy || r.check !== "ok"}>
            {busy ?? "List"}
          </Button>
        )}
      </div>
      {error && <p className="mt-2 text-sm text-down">{error}</p>}
      {isOwner && !r.listed && r.check === "ok" && (
        <p className="mt-2 text-[11px] text-faint">
          {[
            r.observations < T.observations && `grow the pool's history to ${T.observations} (one transaction, the pool's own function)`,
            "deploy its price feed",
            !r.routed && "route it through its pool",
            "enable it on DCAC",
          ]
            .filter(Boolean)
            .join(" → ")}
          {explorer && (
            <>
              {" · "}
              <a className="underline underline-offset-2" href={`${explorer}/address/${r.a.pool}`} target="_blank" rel="noreferrer">
                pool ↗
              </a>
            </>
          )}
        </p>
      )}
    </Card>
  );
}

// ---------------------------------------------------------------- crypto bought through WETH

const routedAbi = parseAbi([
  "function routes(address tokenIn, address tokenOut) view returns (address first, address mid, address second)",
  "function setRoute(address tokenIn, address mid, address tokenOut, address first, address second)",
]);
const feedAbi = parseAbi(["function latestRoundData() view returns (uint80, int256, uint256, uint256, uint80)", "function decimals() view returns (uint8)"]);
const ZERO = "0x0000000000000000000000000000000000000000";

type CryptoRow = { a: RoutedAsset; listed: boolean; routed: boolean; price: number; depthUsd: number };

/// Chainlink's price, what it takes to move the token's WETH pool 1% (in dollars), and how far its listing got.
function useCryptoRows() {
  const pc = usePublicClient();
  return useQuery({
    queryKey: ["routed-candidates"],
    enabled: !!pc && !dep.mock,
    refetchInterval: 60_000,
    queryFn: async () => {
      const c = pc as PublicClient;
      const code = await c.getCode({ address: ROUTED.address });
      const hasAdapter = !!code && code !== "0x";
      const [ethPrice] = await c.readContract({ address: dep.dcac, abi: dcacAbi, functionName: "priceOf", args: [MAINNET.weth] });
      return Promise.all(
        ROUTED_ASSETS.map(async (a): Promise<CryptoRow> => {
          const [asset, round, dec, slot0, L, token0, route] = await Promise.all([
            c.readContract({ address: dep.dcac, abi: dcacAbi, functionName: "assets", args: [a.token] }),
            c.readContract({ address: a.chainlink, abi: feedAbi, functionName: "latestRoundData" }),
            c.readContract({ address: a.chainlink, abi: feedAbi, functionName: "decimals" }),
            c.readContract({ address: a.pool, abi: poolAbi, functionName: "slot0" }),
            c.readContract({ address: a.pool, abi: poolAbi, functionName: "liquidity" }),
            c.readContract({ address: a.pool, abi: poolAbi, functionName: "token0" }),
            hasAdapter ? c.readContract({ address: ROUTED.address, abi: routedAbi, functionName: "routes", args: [MAINNET.usdc, a.token] }) : undefined,
          ]);
          const sq = Number(slot0[0]) / 2 ** 96;
          const wethIs0 = token0.toLowerCase() === MAINNET.weth.toLowerCase();
          const wethDepth = ((wethIs0 ? Number(L) / sq : Number(L) * sq) * 0.004988) / 1e18;
          return {
            a,
            listed: asset[3],
            routed: !!route && route[0] !== ZERO,
            price: Number(round[1]) / 10 ** dec,
            depthUsd: wethDepth * (Number(ethPrice) / 1e8),
          };
        }),
      );
    },
  });
}

function MoreCrypto({ isOwner }: { isOwner: boolean }) {
  const rows = useCryptoRows();
  if (dep.mock) return null;
  return (
    <section className="mt-12">
      <div className="mb-1 font-mono text-xs tracking-widest text-faint uppercase">More crypto</div>
      <h2 className="headline text-[26px]">Bought through ETH</h2>
      <p className="mt-2 max-w-2xl text-sm text-muted">
        These trade against ETH on Aerodrome, not USDC, so DCAC buys them in two steps: USDC to ETH in ETH's own pool, then ETH to the token.
        Each is priced by Chainlink around the clock, and a fill more than 1.5% from that price is refused like any other buy.
      </p>
      {rows.isLoading ? (
        <Spinner />
      ) : rows.error ? (
        <Card className="mt-4">Couldn't read the pools on Base. Try again in a moment.</Card>
      ) : (
        <div className="mt-4 space-y-2">
          {(rows.data ?? []).map((r) => (
            <CryptoRowView key={r.a.token} r={r} isOwner={isOwner} onDone={() => rows.refetch()} />
          ))}
        </div>
      )}
      <p className="mt-4 text-xs text-faint">
        Contract:{" "}
        <a className="underline underline-offset-2" href="https://github.com/MirakoolDev/basketoor/blob/main/contracts/src/adapters/AerodromeRoutedAdapter.sol" target="_blank" rel="noreferrer">
          AerodromeRoutedAdapter.sol
        </a>
        , not audited. Every other asset keeps its one-pool route.
      </p>
    </section>
  );
}

function CryptoRowView({ r, isOwner, onDone }: { r: CryptoRow; isOwner: boolean; onDone: () => void }) {
  const send = useSend();
  const sendTxs = useSendTxs();
  const pc = usePublicClient();
  const [busy, setBusy] = useState<string>();
  const [error, setError] = useState<string>();

  /// Owner only, each step skipped when done: deploy the routed adapter, add this token's route, make the routed
  /// adapter DCAC's venue (unless the index router, which sends to it, already is), then enable the token.
  async function list() {
    setError(undefined);
    try {
      const code = await pc?.getCode({ address: ROUTED.address });
      if (!code || code === "0x") {
        setBusy("Deploying the two-step adapter…");
        await sendTxs([{ to: CREATE2_DEPLOYER, data: ROUTED.data }]);
      }
      if (!r.routed) {
        setBusy("Adding its route…");
        await send([{ address: ROUTED.address, abi: routedAbi, functionName: "setRoute", args: [MAINNET.usdc, MAINNET.weth, r.a.token, MAINNET.usdcWethPool, r.a.pool] }]);
      }
      const venue = String(await pc?.readContract({ address: dep.dcac, abi: dcacAbi, functionName: "swapAdapter" })).toLowerCase();
      if (venue === dep.venue.toLowerCase()) {
        setBusy("Switching DCAC to the two-step adapter…");
        await send([{ address: dep.dcac, abi: dcacAbi, functionName: "setSwapAdapter", args: [ROUTED.address] }]);
      } else if (venue !== ROUTED.address.toLowerCase() && venue !== ROUTER.address.toLowerCase()) {
        throw new Error("DCAC's venue is a contract this page doesn't know, so it won't switch it.");
      }
      setBusy("Listing…");
      await send([{ address: dep.dcac, abi: dcacAbi, functionName: "setAsset", args: [r.a.token, r.a.chainlink, true] }]);
      onDone();
    } catch (e) {
      setError((e as { shortMessage?: string }).shortMessage ?? (e as Error).message.split("\n")[0]);
    } finally {
      setBusy(undefined);
    }
  }

  return (
    <Card className="py-3">
      <div className="flex flex-wrap items-center gap-3">
        <StockLogo symbol={r.a.symbol} token={r.a.token} kind="crypto" size={32} />
        <div className="min-w-0 flex-1">
          <div className="flex items-center gap-2 font-semibold">
            {r.a.symbol}
            {r.listed ? <Pill tone="up">● listed</Pill> : <Pill tone="brand">ready</Pill>}
          </div>
          <div className="truncate text-xs text-muted">{r.a.name}</div>
        </div>
        <div className="num w-24 text-right text-sm">
          <div className="font-semibold">{money(r.price)}</div>
          <div className="text-[11px] text-faint">Chainlink</div>
        </div>
        <div className="num w-28 text-right text-sm">
          {/* Counts only the liquidity at today's price, so a tightly packed pool (cbETH/WETH) reads huge: cap it. */}
          <div>{r.depthUsd > 1e6 ? "$1M+" : money(r.depthUsd, { digits: 0 })}</div>
          <div className="text-[11px] text-faint">to move it 1%</div>
        </div>
        {isOwner && !r.listed && (
          <Button className="w-full sm:w-auto" onClick={list} disabled={!!busy}>
            {busy ?? "List"}
          </Button>
        )}
      </div>
      {error && <p className="mt-2 text-sm text-down">{error}</p>}
      {isOwner && !r.listed && (
        <p className="mt-2 text-[11px] text-faint">
          {[
            "deploy the two-step adapter (once)",
            !r.routed && "add its route",
            "point DCAC at the adapter (once)",
            "enable it on DCAC",
          ]
            .filter(Boolean)
            .join(" → ")}
          {explorer && (
            <>
              {" · "}
              <a className="underline underline-offset-2" href={`${explorer}/address/${r.a.pool}`} target="_blank" rel="noreferrer">
                ETH pool ↗
              </a>
            </>
          )}
        </p>
      )}
    </Card>
  );
}

// ---------------------------------------------------------------- listed stocks, bought around the clock

/// Listed stocks whose Chainlink feed only updates while the exchange is open (NVDA, GOOGL and TSLA have 24/7 feeds).
const MARKET_HOURS = MAINNET_ASSETS.filter((a) => a.kind === "stock" && !a.allHours);
const H = MAINNET.afterHours;
const clAbi = parseAbi(["function latestRoundData() view returns (uint80, int256, uint256, uint256, uint80)"]);

type ClockRow = { a: MainnetAsset; on: boolean; open: boolean; check: Check; price: number; depth: number; deployed: number };

function useClockRows() {
  const pc = usePublicClient();
  return useQuery({
    queryKey: ["after-hours"],
    enabled: !!pc && !dep.mock,
    refetchInterval: 60_000,
    queryFn: async () =>
      Promise.all(
        MARKET_HOURS.map(async (a): Promise<ClockRow> => {
          const c = pc as PublicClient;
          const f = afterHoursFeeds(a);
          const [asset, round, pool, twapCode, feedCode] = await Promise.all([
            c.readContract({ address: dep.dcac, abi: dcacAbi, functionName: "assets", args: [a.token] }),
            c.readContract({ address: a.chainlink!, abi: clAbi, functionName: "latestRoundData" }),
            checkPool(c, a, H.minDepthUsdc),
            c.getCode({ address: f.twap.address }),
            c.getCode({ address: f.feed.address }),
          ]);
          return {
            a,
            on: asset[0].toLowerCase() === f.feed.address.toLowerCase(),
            open: Number(round[3]) + H.freshFor >= Date.now() / 1000,
            check: pool.check,
            price: pool.price,
            depth: pool.depth,
            deployed: [twapCode, feedCode].filter((x) => !!x && x !== "0x").length,
          };
        }),
      ),
  });
}

function AroundTheClock({ isOwner }: { isOwner: boolean }) {
  const rows = useClockRows();
  const sendTxs = useSendTxs();
  const [busy, setBusy] = useState<string>();
  const [error, setError] = useState<string>();
  if (dep.mock) return null;
  const data = rows.data ?? [];
  const off = data.filter((r) => !r.on);

  /// Owner only: deploy each stock's TWAP and after-hours feed (one batch where the wallet can), then point DCAC
  /// at the after-hours feeds (one batch). Re-running skips what is done.
  async function turnOn() {
    setError(undefined);
    try {
      const deploys = off.flatMap((r) => {
        const f = afterHoursFeeds(r.a);
        return r.deployed === 2 ? [] : r.deployed === 1 ? [f.feed] : [f.twap, f.feed];
      });
      const heavy = multicall(deploys.map((d) => ({ to: CREATE2_DEPLOYER, data: d.data })));
      for (const [i, tx] of heavy.entries()) {
        setBusy(`Deploying price contracts ${i + 1} of ${heavy.length}…`);
        await sendTxs([tx]);
      }
      setBusy(`Turning on ${off.length} stocks…`);
      await sendTxs([
        ...off.map((r) => ({
          to: dep.dcac,
          data: encodeFunctionData({ abi: dcacAbi, functionName: "setAsset", args: [r.a.token, afterHoursFeeds(r.a).feed.address, true] }),
        })),
      ]);
      await rows.refetch();
    } catch (e) {
      setError((e as { shortMessage?: string }).shortMessage ?? (e as Error).message.split("\n")[0]);
    } finally {
      setBusy(undefined);
    }
  }

  return (
    <section>
      <div className="mb-1 font-mono text-xs tracking-widest text-faint uppercase">Around the clock</div>
      <h1 className="headline text-[34px]">Stocks that buy on weekends</h1>
      <p className="mt-2 max-w-2xl text-sm text-muted">
        Chainlink stops pricing these stocks when the exchange closes, but their Aerodrome markets trade all the time. With around-the-clock pricing on,
        DCAC uses Chainlink while the market is open, and the pool's checked 30-minute average the rest of the time, as long as it stays within{" "}
        {H.maxGapBps / 100}% of Chainlink's last price. Baskets then buy every asset on every run, so they stay on target.
      </p>
      {rows.isLoading ? (
        <Spinner />
      ) : rows.error ? (
        <Card className="mt-4">Couldn't read the pools on Base. Try again in a moment.</Card>
      ) : (
        <>
          <div className="mt-4 flex flex-wrap items-center gap-3 text-sm text-muted">
            <span>
              {data.length - off.length} of {data.length} on
            </span>
            {isOwner && off.length > 0 && (
              <Button onClick={turnOn} disabled={!!busy}>
                {busy ?? `Turn on for ${off.length} stocks`}
              </Button>
            )}
          </div>
          {error && <p className="mt-2 text-sm text-down">{error}</p>}
          <div className="mt-3 space-y-2">
            {data.map((r) => (
              <Card key={r.a.token} className="py-3">
                <div className="flex flex-wrap items-center gap-3">
                  <StockLogo symbol={r.a.symbol} token={r.a.token} kind="stock" size={32} />
                  <div className="min-w-0 flex-1">
                    <div className="flex items-center gap-2 font-semibold">
                      {r.a.symbol}c{r.on ? <Pill tone="up">● 24/7</Pill> : <Pill>market hours only</Pill>}
                    </div>
                    <div className="truncate text-xs text-muted">
                      {r.a.name} · market {r.open ? "open: Chainlink" : r.check === "ok" ? "closed: pool price" : `closed: ${CLOCK_TEXT[r.check]}`}
                    </div>
                  </div>
                  <div className="num w-24 text-right text-sm">
                    <div className="font-semibold">{money(r.price)}</div>
                    <div className="text-[11px] text-faint">pool price</div>
                  </div>
                  <div className="num w-28 text-right text-sm">
                    <div>{money(r.depth, { digits: 0 })}</div>
                    <div className="text-[11px] text-faint">to move it 1%</div>
                  </div>
                </div>
              </Card>
            ))}
          </div>
          <p className="mt-3 text-xs text-faint">
            Contract:{" "}
            <a className="underline underline-offset-2" href="https://github.com/MirakoolDev/basketoor/blob/main/contracts/src/feeds/AfterHoursFeed.sol" target="_blank" rel="noreferrer">
              AfterHoursFeed.sol
            </a>
            , not audited. If the pool fails a check while the market is closed, that stock waits for it and the rest of the basket still buys.
          </p>
        </>
      )}
    </section>
  );
}

const CLOCK_TEXT: Record<Check, string> = {
  ok: "pool price",
  "no-history": "pool history too short",
  unsteady: "pool moved too much, waiting",
  "spot-away": "pool off its average, waiting",
  thin: `pool under ${money(Number(H.minDepthUsdc) / 1e6, { digits: 0 })} deep, waiting`,
};

// ---------------------------------------------------------------- random buy times (owner only)

const keeperAdminAbi = parseAbi(["function setKeeper(address keeper, bool allowed)"]);

/// Owner only: deploy RandomTimeKeeper and make it one of DCAC's keepers, then point KeeperHub at it.
function RandomTimes() {
  const ready = useRandomTimeReady();
  const pc = usePublicClient();
  const sendTxs = useSendTxs();
  const [busy, setBusy] = useState<string>();
  const [error, setError] = useState<string>();
  if (dep.mock) return null;

  async function turnOn() {
    setError(undefined);
    try {
      setBusy("Turning on…");
      const code = await pc?.getCode({ address: RANDOM_KEEPER.address });
      await sendTxs([
        ...(!code || code === "0x" ? [{ to: CREATE2_DEPLOYER, data: RANDOM_KEEPER.data }] : []),
        { to: dep.dcac, data: encodeFunctionData({ abi: keeperAdminAbi, functionName: "setKeeper", args: [RANDOM_KEEPER.address, true] }) },
      ]);
    } catch (e) {
      setError((e as { shortMessage?: string }).shortMessage ?? (e as Error).message.split("\n")[0]);
    } finally {
      setBusy(undefined);
    }
  }

  return (
    <Card className="mb-10">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div>
          <div className="font-semibold">
            Random buy times {ready ? <Pill tone="up">● on</Pill> : <Pill>off</Pill>}
          </div>
          <div className="mt-0.5 text-sm text-muted">
            Lets daily and longer plans buy at a random moment in the first half of their interval. Contract:{" "}
            <span className="font-mono text-xs">{RANDOM_KEEPER.address}</span>
          </div>
        </div>
        {!ready && (
          <Button onClick={turnOn} disabled={!!busy}>
            {busy ?? "Turn on"}
          </Button>
        )}
      </div>
      {error && <p className="mt-2 text-sm text-down">{error}</p>}
      <p className="mt-3 text-xs text-muted">
        Then in KeeperHub, change the "DCAC Keeper (Base)" workflow: Read Contract <span className="font-mono">dueCount()</span> and Write
        Contract <span className="font-mono">run(3)</span> on the address above, instead of DCAC's <span className="font-mono">dueCount()</span> and{" "}
        <span className="font-mono">executeDue(3)</span>. Until then, every plan buys right when it's due.
      </p>
    </Card>
  );
}
