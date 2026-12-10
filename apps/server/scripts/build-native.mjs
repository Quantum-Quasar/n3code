#!/usr/bin/env node
import * as NodeChildProcess from "node:child_process";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";
import * as NodeURL from "node:url";

const serverDir = NodePath.resolve(
  NodePath.dirname(NodeURL.fileURLToPath(new URL(import.meta.url))),
  "..",
);
const nativeDir = NodePath.resolve(serverDir, "native");
const coreDir = NodePath.resolve(nativeDir, "core");
const scriptcOutDir = NodePath.resolve(coreDir, ".scriptc");
const genDir = NodePath.resolve(nativeDir, "generated");
const distDir = NodePath.resolve(nativeDir, "dist");

NodeFS.mkdirSync(scriptcOutDir, { recursive: true });
NodeFS.mkdirSync(genDir, { recursive: true });
NodeFS.mkdirSync(distDir, { recursive: true });

const profile = NodePath.resolve(coreDir, "profile.json");
const libOut = NodePath.resolve(scriptcOutDir, "core.host.lib.a");

console.log(`[server:build-native] checking 100% static coverage for ${coreDir}/src/index.ts`);
NodeChildProcess.execFileSync(
  "scriptc",
  ["coverage", "src/index.ts", "--node-islands=off", "--fail-on=blockers"],
  { cwd: coreDir, stdio: "inherit" },
);

console.log(`[server:build-native] compiling ${profile} -> ${libOut}`);
NodeChildProcess.execFileSync("scriptc", ["build", "--lib", "--profile", profile, "-o", libOut], {
  cwd: coreDir,
  stdio: "inherit",
});

const contractPath = NodePath.resolve(scriptcOutDir, "server.contract.json");
const contract = JSON.parse(NodeFS.readFileSync(contractPath, "utf8"));
const buildIdHex = `0x${String(contract.build_id).replace(/^0x/, "")}ULL`;

const header = `/* Auto-generated from server.contract.json (build_id=${contract.build_id}) — do not edit by hand. */
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SRVCORE_EXPECTED_BUILD_ID ${buildIdHex}

typedef void (*srvcore_panic_sink_t)(void *ctx, const uint8_t *msg, size_t len, uint64_t addr);

extern uint32_t srvcore_abi_version(void);
extern uint64_t srvcore_build_id(void);
extern void srvcore_set_panic_sink(srvcore_panic_sink_t sink, void *ctx);
extern void srvcore_init(void);
extern void srvcore_collect(void);
extern void srvcore_reset_results(void);
extern void srvcore_get_version_json(const uint8_t **out_ptr, size_t *out_len);
extern void srvcore_prepare_launch_json(
    const uint8_t *raw_ptr, size_t raw_len,
    const uint8_t **out_ptr, size_t *out_len);
extern void srvcore_augment_path(
    const uint8_t *path_ptr, size_t path_len,
    const uint8_t *home_ptr, size_t home_len,
    const uint8_t **out_ptr, size_t *out_len);
extern void srvcore_run_self_test_json(const uint8_t **out_ptr, size_t *out_len);

#ifdef __cplusplus
}
#endif
`;

const headerPath = NodePath.resolve(genDir, "server_core_abi.h");
NodeFS.writeFileSync(headerPath, header, "utf8");

const mainM = NodePath.resolve(nativeDir, "main.m");
const outBin = NodePath.resolve(distDir, "n3-server");

console.log(`[server:build-native] linking ${mainM} + ${libOut} -> ${outBin}`);
NodeChildProcess.execFileSync(
  "clang",
  [
    "-fobjc-arc",
    "-O2",
    "-Wall",
    "-Wextra",
    `-I${genDir}`,
    mainM,
    libOut,
    "-framework",
    "Foundation",
    "-lc++",
    "-lm",
    "-o",
    outBin,
  ],
  { cwd: serverDir, stdio: "inherit" },
);

NodeChildProcess.execFileSync("strip", ["-x", outBin], { stdio: "inherit" });
const stat = NodeFS.statSync(outBin);
console.log(`[server:build-native] built ${outBin} (${(stat.size / (1024 * 1024)).toFixed(2)} MB)`);

// Cache @scriptc/libnode-darwin-arm64 dylib in ~/.cache/n3code/libnode-darwin-arm64 if present in env or scratch
const libnodeCacheDir = NodePath.join(NodeOS.homedir(), ".cache", "n3code", "libnode-darwin-arm64");
const cachedDylib = NodePath.join(libnodeCacheDir, "libnode.137.dylib");
if (!NodeFS.existsSync(cachedDylib)) {
  const envDir = process.env["SCRIPTC_LIBNODE"]?.trim();
  const candidates = [
    envDir ? NodePath.join(envDir, "libnode.137.dylib") : "",
    NodePath.resolve(
      serverDir,
      "../../node_modules/@scriptc/libnode-darwin-arm64/libnode.137.dylib",
    ),
  ].filter((c) => c.length > 0 && NodeFS.existsSync(c));
  if (candidates[0]) {
    NodeFS.mkdirSync(libnodeCacheDir, { recursive: true });
    NodeFS.copyFileSync(candidates[0], cachedDylib);
    console.log(`[server:build-native] cached libnode.137.dylib -> ${cachedDylib}`);
  }
}
