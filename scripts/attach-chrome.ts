#!/usr/bin/env npx tsx
/**
 * Attach a host Chromium/Chrome instance to the Lima "bridge" VM.
 *
 * Launches Chrome on the host with the dedicated `~/.chrome-bridged` profile,
 * routing all traffic through the SOCKS5 proxy that `scripts/start-vm.sh`
 * exposes (SSH dynamic forward into the VM). Hostname lookups are sent through
 * the proxy too, so neither traffic nor DNS leaks from the host identity.
 *
 * Any extra CLI args are passed to Chrome, e.g.:
 *   npx tsx scripts/attach-chrome.ts https://ifconfig.me
 *
 * Environment overrides:
 *   CHROME_BIN         chrome binary path
 *   SOCKS_HOST / SOCKS_PORT    proxy endpoint (default 127.0.0.1:1080)
 *   CHROME_DEBUG_PORT  DevTools port (default 9222)
 *   CHROME_PROFILE     user-data-dir (default ~/.chrome-bridged)
 */
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { connect as netConnect } from "node:net";
import { homedir } from "node:os";
import path from "node:path";

const SOCKS_HOST = process.env.SOCKS_HOST ?? "127.0.0.1";
const SOCKS_PORT = Number(process.env.SOCKS_PORT ?? 1080);
const DEBUG_PORT = Number(process.env.CHROME_DEBUG_PORT ?? 9222);
const USER_DATA_DIR =
  process.env.CHROME_PROFILE ?? path.join(homedir(), ".chrome-bridged");

const CHROME_CANDIDATES = [
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  "/Applications/Chromium.app/Contents/MacOS/Chromium",
  "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
  "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
  "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
];

interface DevToolsVersion {
  Browser: string;
  webSocketDebuggerUrl: string;
}

function findChromeBinary(): string {
  const fromEnv = process.env.CHROME_BIN;
  if (fromEnv) {
    if (existsSync(fromEnv)) return fromEnv;
    throw new Error(`CHROME_BIN=${fromEnv} does not exist`);
  }
  const found = CHROME_CANDIDATES.find((p) => existsSync(p));
  if (!found) {
    throw new Error(
      `no Chrome/Chromium found, set CHROME_BIN (tried: ${CHROME_CANDIDATES.join(", ")})`,
    );
  }
  return found;
}

function isPortOpen(host: string, port: number, timeoutMs = 1000): Promise<boolean> {
  return new Promise((resolve) => {
    const socket = netConnect({ host, port });
    const done = (ok: boolean) => {
      socket.destroy();
      resolve(ok);
    };
    socket.setTimeout(timeoutMs);
    socket.once("connect", () => done(true));
    socket.once("timeout", () => done(false));
    socket.once("error", () => done(false));
  });
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

async function waitForDevtools(timeoutMs = 15_000): Promise<DevToolsVersion> {
  const url = `http://${SOCKS_HOST}:${DEBUG_PORT}/json/version`;
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const res = await fetch(url);
      if (res.ok) return (await res.json()) as DevToolsVersion;
    } catch {
      // browser not up yet
    }
    await sleep(300);
  }
  throw new Error(`timed out waiting for DevTools endpoint at ${url}`);
}

async function main(): Promise<void> {
  if (!(await isPortOpen(SOCKS_HOST, SOCKS_PORT))) {
    throw new Error(
      `no SOCKS proxy on ${SOCKS_HOST}:${SOCKS_PORT} — run: proxy up`,
    );
  }

  // If a browser is already attached (devtools port live), just report it.
  if (await isPortOpen(SOCKS_HOST, DEBUG_PORT)) {
    const info = await waitForDevtools(3_000);
    console.log(`already attached: ${info.Browser}`);
    console.log(`devtools: http://${SOCKS_HOST}:${DEBUG_PORT}`);
    console.log(`ws:       ${info.webSocketDebuggerUrl}`);
    return;
  }

  const binary = findChromeBinary();
  const chromeArgs = [
    `--user-data-dir=${USER_DATA_DIR}`,
    `--proxy-server=socks5://${SOCKS_HOST}:${SOCKS_PORT}`,
    // Force hostname resolution through the proxy (no host DNS leak), while
    // keeping the local DevTools endpoint reachable.
    "--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1,localhost",
    `--remote-debugging-port=${DEBUG_PORT}`,
    "--no-first-run",
    "--no-default-browser-check",
    // URLs and any extra flags
    ...process.argv.slice(2),
  ];

  const child = spawn(binary, chromeArgs, {
    stdio: ["ignore", "ignore", "inherit"],
    detached: true,
  });
  child.unref();

  const info = await waitForDevtools();
  console.log(`attached:  ${info.Browser}`);
  console.log(`binary:    ${binary}`);
  console.log(`profile:   ${USER_DATA_DIR}`);
  console.log(`proxy:     socks5://${SOCKS_HOST}:${SOCKS_PORT} (via lima vm)`);
  console.log(`devtools:  http://${SOCKS_HOST}:${DEBUG_PORT}`);
  console.log(`ws:        ${info.webSocketDebuggerUrl}`);
}

main().catch((err: unknown) => {
  console.error(`error: ${err instanceof Error ? err.message : err}`);
  process.exit(1);
});
