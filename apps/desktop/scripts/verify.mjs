import * as NodeAssert from "node:assert/strict";
import * as NodeChildProcess from "node:child_process";
import * as NodeCrypto from "node:crypto";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";
import * as NodeTest from "node:test";
import * as NodeURL from "node:url";

const desktopDir = NodePath.resolve(
  NodePath.dirname(NodeURL.fileURLToPath(new URL(import.meta.url))),
  "..",
);
const repoRoot = NodePath.resolve(desktopDir, "../..");
const desktopBin = NodePath.resolve(desktopDir, "dist/t3-desktop");
const appDir = NodePath.resolve(desktopDir, "dist/N3Code.app");
const serverEntry = NodePath.resolve(repoRoot, "apps/server/dist/bin.mjs");

NodeTest.test("desktop: zero Electron and zero node_modules dependencies in apps/desktop", () => {
  const pkg = JSON.parse(NodeFS.readFileSync(NodePath.resolve(desktopDir, "package.json"), "utf8"));
  NodeAssert.equal(pkg.dependencies, undefined);
  NodeAssert.equal(pkg.devDependencies, undefined);
  NodeAssert.equal(NodeFS.existsSync(NodePath.resolve(desktopDir, "node_modules")), false);
});

NodeTest.test("desktop: scriptc core compiles 100% statically (--node-islands=off)", () => {
  const out = NodeChildProcess.execFileSync(
    "scriptc",
    ["coverage", NodePath.resolve(desktopDir, "core/src/index.ts"), "--node-islands=off"],
    { encoding: "utf8" },
  );
  NodeAssert.match(out, /fully static/);
});

NodeTest.test(
  "desktop: compiled native macOS binary passes --self-test (core ABI + poison-proof + bootstrap)",
  { skip: !NodeFS.existsSync(desktopBin) },
  () => {
    const out = NodeChildProcess.execFileSync(desktopBin, ["--self-test"], {
      encoding: "utf8",
    }).trim();
    const report = JSON.parse(out);
    NodeAssert.equal(report.ok, true);
    NodeAssert.equal(report.dispatchOk, true);
    NodeAssert.equal(report.poisonSafe, true);
    NodeAssert.equal(report.bootstrapOk, true);
    NodeAssert.equal(report.urlNormOk, true);
  },
);

NodeTest.test(
  "desktop: signed N3Code.app passes strict codesign",
  { skip: !NodeFS.existsSync(appDir) },
  () => {
    NodeChildProcess.execFileSync("codesign", ["-v", "--deep", "--strict", appDir], {
      stdio: "pipe",
    });
  },
);

NodeTest.test(
  "desktop -> real apps/server: native bootstrap envelope authenticates against untouched apps/server",
  { skip: !NodeFS.existsSync(serverEntry) },
  async () => {
    const tempHome = NodeFS.mkdtempSync(
      NodePath.join(NodeOS.tmpdir(), "t3code-desktop-real-server-"),
    );
    const port = 4477;
    const token = NodeCrypto.randomBytes(32).toString("hex");
    const bootstrap = JSON.stringify({
      mode: "desktop",
      noBrowser: true,
      port,
      t3Home: tempHome,
      host: "127.0.0.1",
      desktopBootstrapToken: token,
      tailscaleServeEnabled: false,
      tailscaleServePort: 443,
    });

    const child = NodeChildProcess.spawn(process.execPath, [serverEntry, "--bootstrap-fd", "0"], {
      cwd: repoRoot,
      env: { ...process.env, T3CODE_HOME: tempHome },
      stdio: ["pipe", "pipe", "pipe"],
    });
    child.stdin.write(bootstrap + "\n");
    child.stdin.end();

    try {
      let envDesc = null;
      for (let i = 0; i < 80; i++) {
        try {
          const r = await fetch(`http://127.0.0.1:${port}/.well-known/t3/environment`);
          if (r.ok) {
            envDesc = await r.json();
            break;
          }
        } catch {}
        await new Promise((r) => setTimeout(r, 150));
      }
      NodeAssert.ok(envDesc, "real apps/server did not become ready via --bootstrap-fd 0");
      NodeAssert.equal(envDesc.orchestrationProtocolVersion, 2);

      // Verify real apps/server accepts our desktopBootstrapToken on /api/auth/browser-session
      const authRes = await fetch(`http://127.0.0.1:${port}/api/auth/browser-session`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ credential: token }),
      });
      NodeAssert.equal(authRes.status, 200);
      const authJson = await authRes.json();
      NodeAssert.equal(authJson.authenticated, true);
    } finally {
      child.kill("SIGTERM");
      await new Promise((r) => setTimeout(r, 300));
      NodeFS.rmSync(tempHome, { recursive: true, force: true });
    }
  },
);
