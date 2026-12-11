import { createReviewEnvironmentAtoms } from "@t3tools/client-runtime/state/review";
import type { EnvironmentId, ReviewDiffPreviewSource } from "@t3tools/contracts";
import * as Effect from "effect/Effect";
import { Atom, type AtomRegistry } from "effect/reactivity";

import { connectionAtomRuntime } from "../connection/runtime";

const EMPTY_GIT_SECTIONS = Object.freeze<ReadonlyArray<ReviewDiffPreviewSource>>([]);

// The last answered preview per worktree, so review keeps showing git sections while the live
// query is not mounted. useReviewSections still hides them unless the session grants file reads.
const lastGitSectionsFamily = Atom.family((key: string) =>
  Atom.make(EMPTY_GIT_SECTIONS).pipe(
    Atom.keepAlive,
    Atom.withLabel(`mobile:review:git-sections:${key}`),
  ),
);

// Only the most recently answered worktrees keep their sections for offline review.
const MAX_RETAINED_WORKTREES = 8;
const retainedKeys = new Set<string>();

export function lastReviewGitSectionsAtom(environmentId: EnvironmentId, cwd: string) {
  return lastGitSectionsFamily(JSON.stringify([environmentId, cwd]));
}

function retainLatestWorktree(
  environmentId: EnvironmentId,
  cwd: string,
  registry: AtomRegistry.AtomRegistry,
) {
  const key = JSON.stringify([environmentId, cwd]);
  retainedKeys.delete(key);
  retainedKeys.add(key);
  if (retainedKeys.size > MAX_RETAINED_WORKTREES) {
    const oldest = retainedKeys.values().next().value!;
    retainedKeys.delete(oldest);
    registry.set(lastGitSectionsFamily(oldest), EMPTY_GIT_SECTIONS);
  }
  return lastGitSectionsFamily(key);
}

export const reviewEnvironment = createReviewEnvironmentAtoms(connectionAtomRuntime, {
  onDiffPreviewAnswer: (target, value, registry) =>
    Effect.sync(() => {
      const atom = retainLatestWorktree(target.environmentId, target.input.cwd, registry);
      const kind = target.input.sourceKind;
      registry.set(
        atom,
        kind === undefined
          ? value.sources
          : [
              ...registry.get(atom).filter((source) => source.kind !== kind),
              ...value.sources.filter((source) => source.kind === kind),
            ],
      );
    }),
});
