#!/usr/bin/env node
import * as NodeChildProcess from "node:child_process";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";
import * as NodeURL from "node:url";

const desktopDir = NodePath.resolve(
  NodePath.dirname(NodeURL.fileURLToPath(new URL(import.meta.url))),
  "..",
);
const repoRoot = NodePath.resolve(desktopDir, "../..");
const distDir = NodePath.resolve(desktopDir, "dist");
const binPath = NodePath.resolve(distDir, "t3-desktop");
const appDir = NodePath.resolve(distDir, "N3Code.app");
const macosDir = NodePath.resolve(appDir, "Contents/MacOS");
const resDir = NodePath.resolve(appDir, "Contents/Resources");

if (!NodeFS.existsSync(binPath)) {
  throw new Error(`Missing ${binPath} — run build-macos.mjs first`);
}

NodeFS.rmSync(appDir, { recursive: true, force: true });
NodeFS.mkdirSync(macosDir, { recursive: true });
NodeFS.mkdirSync(resDir, { recursive: true });

NodeFS.copyFileSync(binPath, NodePath.resolve(macosDir, "N3Code"));

const previewGuestJs = NodePath.resolve(distDir, "preview-guest.js");
if (NodeFS.existsSync(previewGuestJs)) {
  NodeFS.copyFileSync(previewGuestJs, NodePath.resolve(resDir, "preview-guest.js"));
}

// Record repo root + node path hints so Finder launch always finds the real apps/server
NodeFS.writeFileSync(
  NodePath.resolve(resDir, "runtime-paths.json"),
  JSON.stringify(
    {
      repoRoot,
      nodePath: process.execPath,
      serverEntry: NodePath.resolve(repoRoot, "apps/server/dist/bin.mjs"),
    },
    null,
    2,
  ),
  "utf8",
);

// Build real T3 Code .icns from assets/prod/t3-black-web-icon-512x512.png
const srcIcon = NodePath.resolve(repoRoot, "assets/prod/t3-black-web-icon-512x512.png");
let hasIcon = false;
if (NodeFS.existsSync(srcIcon)) {
  const iconset = NodePath.join(NodeOS.tmpdir(), `t3code-icon-${process.pid}.iconset`);
  NodeFS.rmSync(iconset, { recursive: true, force: true });
  NodeFS.mkdirSync(iconset, { recursive: true });
  const sizes = [
    [16, "icon_16x16.png"],
    [32, "icon_16x16@2x.png"],
    [32, "icon_32x32.png"],
    [64, "icon_32x32@2x.png"],
    [128, "icon_128x128.png"],
    [256, "icon_128x128@2x.png"],
    [256, "icon_256x256.png"],
    [512, "icon_256x256@2x.png"],
    [512, "icon_512x512.png"],
  ];
  try {
    for (const [px, name] of sizes) {
      NodeChildProcess.execFileSync(
        "sips",
        ["-z", String(px), String(px), srcIcon, "--out", NodePath.join(iconset, name)],
        { stdio: "ignore" },
      );
    }
    NodeChildProcess.execFileSync(
      "iconutil",
      ["-c", "icns", iconset, "-o", NodePath.resolve(resDir, "AppIcon.icns")],
      { stdio: "ignore" },
    );
    hasIcon = true;
  } catch {
    // non-fatal if iconutil unavailable
  } finally {
    NodeFS.rmSync(iconset, { recursive: true, force: true });
  }
}

const plist = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>N3 Code</string>
  <key>CFBundleExecutable</key><string>N3Code</string>
  <key>CFBundleIdentifier</key><string>com.t3tools.t3code.native</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>N3 Code</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.15</string>
  <key>CFBundleVersion</key><string>0.1.15</string>
  ${hasIcon ? "<key>CFBundleIconFile</key><string>AppIcon</string>" : ""}
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key><true/>
  </dict>
</dict>
</plist>
`;

NodeFS.writeFileSync(NodePath.resolve(appDir, "Contents/Info.plist"), plist, "utf8");
NodeChildProcess.execFileSync("codesign", ["--force", "--deep", "--sign", "-", appDir], {
  stdio: "inherit",
});
console.log(`[desktop:bundle-macos] created and signed ${appDir}`);
