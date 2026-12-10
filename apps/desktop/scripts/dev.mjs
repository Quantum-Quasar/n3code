#!/usr/bin/env node
import * as NodeChildProcess from "node:child_process";
import * as NodeFS from "node:fs";
import * as NodePath from "node:path";
import * as NodeURL from "node:url";

const desktopDir = NodePath.resolve(
  NodePath.dirname(NodeURL.fileURLToPath(new URL(import.meta.url))),
  "..",
);
const repoRoot = NodePath.resolve(desktopDir, "../..");
const serverEntry = NodePath.resolve(repoRoot, "apps/server/dist/bin.mjs");
const appBin = NodePath.resolve(desktopDir, "dist/N3Code.app/Contents/MacOS/N3Code");
const devUrl = process.env.VITE_DEV_SERVER_URL?.trim() || process.env.T3CODE_DEV_URL?.trim() || "";

if (!NodeFS.existsSync(serverEntry)) {
  NodeChildProcess.execFileSync("vp", ["run", "--filter", "t3", "build"], {
    cwd: repoRoot,
    stdio: "inherit",
  });
}
if (!NodeFS.existsSync(appBin)) {
  NodeChildProcess.execFileSync(
    process.execPath,
    [NodePath.resolve(desktopDir, "scripts/build-core.mjs")],
    { stdio: "inherit" },
  );
  NodeChildProcess.execFileSync(
    process.execPath,
    [NodePath.resolve(desktopDir, "scripts/build-preview-guest.mjs")],
    { stdio: "inherit" },
  );
  NodeChildProcess.execFileSync(
    process.execPath,
    [NodePath.resolve(desktopDir, "scripts/build-macos.mjs")],
    { stdio: "inherit" },
  );
  NodeChildProcess.execFileSync(
    process.execPath,
    [NodePath.resolve(desktopDir, "scripts/bundle-macos.mjs")],
    { stdio: "inherit" },
  );
}

if (devUrl) {
  const target = new URL(devUrl);
  for (let i = 0; i < 120; i++) {
    try {
      const r = await fetch(target.origin);
      if (r.ok || r.status < 500) break;
    } catch {}
    await new Promise((r) => setTimeout(r, 250));
  }
}

const child = NodeChildProcess.spawn(appBin, [], {
  cwd: repoRoot,
  env: {
    ...process.env,
    T3CODE_NODE_BIN: process.execPath,
    T3CODE_SERVER_ENTRY: serverEntry,
    T3CODE_REPO_ROOT: repoRoot,
    ...(devUrl ? { T3CODE_DEV_URL: devUrl } : {}),
  },
  stdio: "inherit",
});
child.on("exit", (code, signal) => {
  if (signal) process.kill(process.pid, signal);
  process.exit(code ?? 0);
});
