const clears = new Set<() => void>();

/** Caches that can rebuild on demand register here so an OS memory warning can drop them. */
export function onMemoryWarningClear(clear: () => void): void {
  clears.add(clear);
}

export function clearCachesForMemoryWarning(): void {
  for (const clear of clears) clear();
}
