import { encodeAbiParameters, parseAbi, parseAbiParameters } from "viem";
import { useReadContract } from "wagmi";
import { dcacAbi } from "./abi";
import { dep } from "./config";
import bytecode from "./deploy/bytecode.json";
import { create2 } from "./deploy/plan";

/// Random buy times (contracts/src/keepers/RandomTimeKeeper.sol). A plan of a day or longer with it on buys at a
/// random moment in the first half of its interval instead of right when it's due. The keeper calls this
/// contract's `run` instead of DCAC's `executeDue`; DCAC itself is unchanged.

/// How often the keeper checks, in seconds (the KeeperHub schedule, every 10 minutes).
export const RANDOM_TICK = 600;
/// Shorter plans always buy as soon as they're due.
export const RANDOM_MIN_INTERVAL = 86_400;

export const randomTimeAbi = parseAbi([
  "function randomTime(uint256 id) view returns (bool)",
  "function latestRun(uint256 id) view returns (uint256)",
  "function setRandomTime(uint256 id, bool on)",
  "function setRandomTimeLatest(bool on)",
  "function dueCount() view returns (uint256)",
  "function run(uint256 maxRuns) returns (uint256)",
]);

export const RANDOM_KEEPER = create2(
  "random-time-keeper",
  bytecode.RandomTimeKeeper,
  encodeAbiParameters(parseAbiParameters("address, uint64"), [dep.dcac, BigInt(RANDOM_TICK)]),
);

/// The window a random buy lands in: the first half of the interval, e.g. "12 hours" or "3.5 days".
export function halfWindow(interval: number) {
  const half = interval / 2;
  if (half < 86_400) return `${+(half / 3600).toFixed(1)} hours`;
  const d = +(half / 86_400).toFixed(1);
  return d === 1 ? "day" : `${d} days`;
}

/// Whether DCAC's owner has turned random times on (the contract is one of DCAC's keepers).
export function useRandomTimeReady() {
  const r = useReadContract({ address: dep.dcac, abi: dcacAbi, functionName: "keepers", args: [RANDOM_KEEPER.address], query: { enabled: !dep.mock } });
  return r.data === true;
}

/// A plan's random-time setting and the latest its current buy can happen (= nextRun when off).
export function usePlanRandomTime(id: bigint | undefined, ready: boolean) {
  const on = useReadContract({
    address: RANDOM_KEEPER.address,
    abi: randomTimeAbi,
    functionName: "randomTime",
    args: [id ?? 0n],
    query: { enabled: ready && id !== undefined },
  });
  const latest = useReadContract({
    address: RANDOM_KEEPER.address,
    abi: randomTimeAbi,
    functionName: "latestRun",
    args: [id ?? 0n],
    query: { enabled: ready && id !== undefined && on.data === true },
  });
  return { on: on.data === true, latest: latest.data !== undefined ? Number(latest.data) : undefined, refetch: () => (on.refetch(), latest.refetch()) };
}
