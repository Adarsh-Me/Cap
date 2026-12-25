import { execFile, spawn } from "node:child_process";
import { mkdir, mkdtemp, readFile, writeFile } from "node:fs/promises";
import { resolve } from "node:path";
import { setTimeout as pause } from "node:timers/promises";
import { promisify } from "node:util";

const execute = promisify(execFile);
const [chromePath, probePath, displayLog, outputDirectory] = process.argv.slice(2);
const destination = resolve(outputDirectory);
await mkdir(destination, { recursive: true });
const fixture = new URL("./focus-crop.html", import.meta.url);

async function waitFor(what, callback, timeout = 15000) {
    const deadline = performance.now() + timeout;
    for (;;) {
        const result = await callback();
        if (result) return result;
        if (performance.now() >= deadline) throw new Error(`Timed out waiting for ${what}`);
        await pause(250);
    }
}

function devtools(process) {
    let sequence = 0;
    let pendingText = "";
    const calls = new Map();
    process.stdio[4].setEncoding("utf8").on("data", (chunk) => {
        pendingText += chunk;
        const messages = pendingText.split("\0");
        pendingText = messages.pop();
        for (const message of messages) {
            const { id, error, result } = JSON.parse(message);
            const call = calls.get(id);
            if (!call) continue;
            calls.delete(id);
            clearTimeout(call.timer);
            if (error) call.reject(new Error(`${call.method}: ${error.message}`));
            else call.resolve(result);
        }
    });
    return (method, params = {}, sessionId) => new Promise((resolve, reject) => {
        const id = ++sequence;
        const timer = setTimeout(() => {
            calls.delete(id);
            reject(new Error(`DevTools timed out for ${method}`));
        }, 10000);
        calls.set(id, { method, timer, resolve, reject });
        process.stdio[3].write(JSON.stringify({ id, method, params, sessionId }) + "\0");
    });
}

const display = await waitFor("two active displays", async () => {
    const text = await readFile(displayLog, "utf8");
    const match = text.match(/^READY (\d+) (-?\d+) (-?\d+) (\d+) (\d+)$/m);
    if (match) return match.slice(1).map(Number);
});
const [displayId, x, y, width, height] = display;
console.log("SECONDARY DISPLAY", display);

async function measureChrome(showToolbar, cases) {
    const profile = await mkdtemp(resolve(process.env.RUNNER_TEMP, "cap-chrome-"));
    await mkdir(resolve(profile, "Default"));
    await writeFile(resolve(profile, "Default/Preferences"), JSON.stringify({
        browser: { show_fullscreen_toolbar: showToolbar },
    }));
    const chrome = spawn(chromePath, [
        `--user-data-dir=${profile}`, "--no-first-run", "--no-default-browser-check",
        "--disable-default-apps", "--remote-debugging-pipe", "about:blank",
    ], { stdio: ["ignore", "ignore", "inherit", "pipe", "pipe"] });
    chrome.stdio[3].on("error", (error) => console.error(error.message));
    const send = devtools(chrome);
    try {
        const version = await send("Browser.getVersion");
        console.log("CHROME", JSON.stringify({ version: version.product, showToolbar }));
        const target = await waitFor("Chrome's first tab", async () => {
            const { targetInfos } = await send("Target.getTargets");
            return targetInfos.find((target) => target.type === "page");
        });
        const { sessionId } = await send("Target.attachToTarget", { targetId: target.targetId, flatten: true });
        await send("Page.navigate", { url: fixture.href }, sessionId);
        await waitFor("fixture to load", async () => (await send("Runtime.evaluate", {
            expression: 'document.readyState === "complete" && document.title.includes("Cap #4312")',
            returnByValue: true,
        }, sessionId)).result.value);
        const { windowId } = await send("Browser.getWindowForTarget", { targetId: target.targetId });
        for (const [label, windowState] of cases) {
            await send("Browser.setWindowBounds", { windowId, bounds: { windowState: "normal" } });
            await send("Browser.setWindowBounds", { windowId, bounds: {
                left: x + 160, top: y + 95, width: Math.min(1200, width - 320), height: Math.min(760, height - 190),
            } });
            if (windowState !== "normal") {
                await send("Browser.setWindowBounds", { windowId, bounds: { windowState } });
            }
            let last;
            let stable = 0;
            const state = await waitFor(label + " to settle on the secondary display", async () => {
                const { bounds } = await send("Browser.getWindowBounds", { windowId });
                const { result } = await send("Runtime.evaluate", { expression:
                    `({ viewport: [innerWidth, innerHeight], position: [screenX, screenY], pixelRatio: devicePixelRatio,
                        secondaryAvailableOrigin: [screen.availLeft, screen.availTop], pageFullscreen: !!document.fullscreenElement })`,
                    returnByValue: true,
                }, sessionId);
                const value = { bounds, ...result.value };
                if (bounds.windowState !== windowState) return null;
                const key = JSON.stringify(value);
                stable = key === last ? stable + 1 : 0;
                last = key;
                return stable >= 4 ? value : null;
            });
            console.log("BROWSER " + JSON.stringify({ case: label, ...state }));
            try {
                const { stdout } = await execute(probePath, [String(chrome.pid), String(displayId), label, destination], { timeout: 40000 });
                process.stdout.write(stdout);
                await writeFile(resolve(destination, `${label}.jsonl`), stdout);
            } catch (error) {
                console.error(error.stdout, error.stderr);
                throw error;
            }
        }
    } finally {
        chrome.kill();
    }
}

await measureChrome(true, [["normal", "normal"], ["maximized", "maximized"], ["fullscreen-toolbar", "fullscreen"]]);
await measureChrome(false, [["fullscreen-hidden-toolbar", "fullscreen"]]);
