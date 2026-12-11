#!/usr/bin/env node
import * as NodeChildProcess from "node:child_process";
import * as NodeCrypto from "node:crypto";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";
import * as NodeURL from "node:url";

const desktopDir = NodePath.resolve(
  NodePath.dirname(NodeURL.fileURLToPath(new URL(import.meta.url))),
  "..",
);
const desktopPkg = JSON.parse(
  NodeFS.readFileSync(NodePath.resolve(desktopDir, "package.json"), "utf8"),
);
const appVersion =
  typeof desktopPkg.version === "string" && desktopPkg.version.trim().length > 0
    ? desktopPkg.version.trim()
    : "0.0.0";
// oxlint-disable-next-line t3code/no-global-process-runtime -- standalone macOS packaging script with zero dependencies
const arch = NodeOS.arch();
const distDir = NodePath.resolve(desktopDir, "dist");
const appDir = NodePath.resolve(distDir, "N3Code.app");

if (!NodeFS.existsSync(appDir)) {
  throw new Error(`Missing ${appDir} — run build / bundle-macos.mjs first`);
}

const baseName = `N3Code-${appVersion}-darwin-${arch}`;
const zipPath = NodePath.resolve(distDir, `${baseName}.zip`);
const dmgPath = NodePath.resolve(distDir, `${baseName}.dmg`);
const shaPath = NodePath.resolve(distDir, `${baseName}.sha256`);

NodeFS.rmSync(zipPath, { force: true });
NodeFS.rmSync(dmgPath, { force: true });
NodeFS.rmSync(shaPath, { force: true });

console.log(`[desktop:package-release] creating ${zipPath}`);
NodeChildProcess.execFileSync(
  "ditto",
  ["-c", "-k", "--sequesterRsrc", "--keepParent", appDir, zipPath],
  { stdio: "inherit" },
);

const stagingDir = NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "n3code-dmg-"));
try {
  NodeChildProcess.execFileSync("ditto", [appDir, NodePath.join(stagingDir, "N3Code.app")], {
    stdio: "inherit",
  });
  NodeFS.symlinkSync("/Applications", NodePath.join(stagingDir, "Applications"));

  console.log(`[desktop:package-release] creating ${dmgPath}`);
  NodeChildProcess.execFileSync(
    "hdiutil",
    ["create", "-volname", "N3 Code", "-srcfolder", stagingDir, "-ov", "-format", "UDZO", dmgPath],
    { stdio: "inherit" },
  );
} finally {
  NodeFS.rmSync(stagingDir, { recursive: true, force: true });
}

const sha256 = (filePath) => {
  const hash = NodeCrypto.createHash("sha256");
  hash.update(NodeFS.readFileSync(filePath));
  return hash.digest("hex");
};

const checksumLines = [
  `${sha256(dmgPath)}  ${NodePath.basename(dmgPath)}`,
  `${sha256(zipPath)}  ${NodePath.basename(zipPath)}`,
];
NodeFS.writeFileSync(shaPath, `${checksumLines.join("\n")}\n`, "utf8");

const fmtMb = (p) => `${(NodeFS.statSync(p).size / (1024 * 1024)).toFixed(1)} MB`;
console.log(`[desktop:package-release] ready:`);
console.log(`  DMG: ${dmgPath} (${fmtMb(dmgPath)})`);
console.log(`  ZIP: ${zipPath} (${fmtMb(zipPath)})`);
console.log(`  SHA: ${shaPath}`);
