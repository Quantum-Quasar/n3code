import { reviewTurnDiffText } from "@t3tools/client-runtime/state/thread-repositories";
import type { EnvironmentId, OrchestrationGetTurnDiffResult, ThreadId } from "@t3tools/contracts";
import * as Effect from "effect/Effect";
import { Atom, type AtomRegistry } from "effect/reactivity";

const EMPTY_TURN_DIFFS = Object.freeze<Readonly<Record<number, string>>>({});

// The last answered diff of each single turn, keyed by its turn count, so review keeps showing
// turns it already loaded while the environment is disconnected and no turn query is mounted.
const lastTurnDiffsFamily = Atom.family((key: string) =>
  Atom.make(EMPTY_TURN_DIFFS).pipe(
    Atom.keepAlive,
    Atom.withLabel(`mobile:review:turn-diffs:${key}`),
  ),
);

// Raw diffs are large; only the most recently answered threads keep theirs for offline review.
const MAX_RETAINED_THREADS = 8;
const retainedKeys = new Set<string>();

export function lastReviewTurnDiffsAtom(environmentId: EnvironmentId, threadId: ThreadId) {
  return lastTurnDiffsFamily(JSON.stringify([environmentId, threadId]));
}

function retainLatestThread(
  environmentId: EnvironmentId,
  threadId: ThreadId,
  registry: AtomRegistry.AtomRegistry,
) {
  const key = JSON.stringify([environmentId, threadId]);
  retainedKeys.delete(key);
  retainedKeys.add(key);
  if (retainedKeys.size > MAX_RETAINED_THREADS) {
    const oldest = retainedKeys.values().next().value!;
    retainedKeys.delete(oldest);
    registry.set(lastTurnDiffsFamily(oldest), EMPTY_TURN_DIFFS);
  }
  return lastTurnDiffsFamily(key);
}

export const recordReviewTurnDiffAnswer = (
  target: {
    readonly environmentId: EnvironmentId;
    readonly input: { readonly ignoreWhitespace?: boolean };
  },
  value: OrchestrationGetTurnDiffResult,
  registry: AtomRegistry.AtomRegistry,
) =>
  Effect.sync(() => {
    // Review shows one turn with whitespace changes; other ranges and whitespace-ignoring
    // reads are not what a review section displays.
    if (target.input.ignoreWhitespace === true || value.fromTurnCount !== value.toTurnCount - 1) {
      return;
    }
    const atom = retainLatestThread(target.environmentId, value.threadId, registry);
    const current = registry.get(atom);
    const diff = reviewTurnDiffText(value);
    if (current[value.toTurnCount] === diff) return;
    registry.set(atom, { ...current, [value.toTurnCount]: diff });
  });
