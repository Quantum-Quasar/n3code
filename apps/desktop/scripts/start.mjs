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
const appBin = NodePath.resolve(desktopDir, "dist/T3Code.app/Contents/MacOS/T3Code");

if (!NodeFS.existsSync(serverEntry)) {
  console.log("[desktop:start] building apps/server first...");
  NodeChildProcess.execFileSync("vp", ["run", "--filter", "t3", "build"], {
    cwd: repoRoot,
    stdio: "inherit",
  });
}
if (!NodeFS.existsSync(appBin)) {
  console.log("[desktop:start] building native desktop shell...");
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

const child = NodeChildProcess.spawn(appBin, process.argv.slice(2), {
  cwd: repoRoot,
  env: {
    ...process.env,
    T3CODE_NODE_BIN: process.execPath,
    T3CODE_SERVER_ENTRY: serverEntry,
    T3CODE_REPO_ROOT: repoRoot,
  },
  stdio: "inherit",
});
child.on("exit", (code, signal) => {
  if (signal) process.kill(process.pid, signal);
  process.exit(code ?? 0);
});
