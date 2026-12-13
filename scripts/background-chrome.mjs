// Headed Chrome for browser checks that never takes focus from the user.
//
// Chrome activates itself when its first window opens, even under `open -g`, so it
// starts with no window and each window is created over CDP with `background: true`.
// The throttling flags keep rAF and requestVideoFrameCallback at full rate while
// the window sits behind other apps.
//
// macOS only. Pass playwright-core's `chromium`:
//
//   const { chromium } = createRequire('/tmp/airtime-limits-pw/')('playwright-core');
//   const { page, close } = await launchBackground(chromium);
//
// Don't call page.bringToFront() or context.newPage(); both bring Chrome to the
// front. Use newBackgroundPage() for another window.
import { execFile } from 'node:child_process';
import { mkdtempSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

/** @param {number} ms */
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** @param {import('playwright-core').BrowserType} chromium */
export async function launchBackground(chromium, { width = 1400, height = 900 } = {}) {
	const profile = mkdtempSync(join(tmpdir(), 'airtime-chrome-'));
	// Async, with a limit: a blocked `open` must fail the caller, not freeze its
	// event loop (and with it every Playwright timeout in that worker).
	const opened = new Promise((resolve, reject) =>
		execFile(
			'open',
			[
				'-g',
				'-n',
				'-a',
				'Google Chrome',
				'--args',
				// Port 0 lets Chrome pick a free port and write it to DevToolsActivePort, so
				// parallel launches never collide.
				'--remote-debugging-port=0',
				`--user-data-dir=${profile}`,
				'--no-startup-window',
				'--no-first-run',
				'--no-default-browser-check',
				'--disable-background-timer-throttling',
				'--disable-renderer-backgrounding',
				'--disable-backgrounding-occluded-windows',
				'--autoplay-policy=no-user-gesture-required',
				// Never wait on a Keychain prompt for Chrome Safe Storage (as Playwright does).
				'--use-mock-keychain'
			],
			{ timeout: 15_000 },
			(error) => (error ? reject(error) : resolve(undefined))
		)
	);
	await opened;

	// Wait for the endpoint outside Playwright so startup probes do not create
	// partial browser connections in the test's tracing scope.
	let endpoint;
	const deadline = Date.now() + 15_000;
	while (!endpoint && Date.now() < deadline) {
		try {
			const port = readFileSync(join(profile, 'DevToolsActivePort'), 'utf8').split('\n')[0];
			const response = await fetch(`http://127.0.0.1:${port}/json/version`, {
				signal: AbortSignal.timeout(500)
			});
			endpoint = (await response.json()).webSocketDebuggerUrl;
		} catch {
			await sleep(100);
		}
	}
	if (!endpoint) throw new Error('Chrome did not start');
	const browser = await chromium.connectOverCDP(endpoint);
	const context = browser.contexts()[0];
	const cdp = await browser.newBrowserCDPSession();

	async function newBackgroundPage() {
		const known = new Set(context.pages());
		await cdp.send('Target.createTarget', {
			url: 'about:blank',
			newWindow: true,
			background: true,
			width,
			height
		});
		for (let i = 0; i < 100; i++) {
			const page = context.pages().find((p) => !known.has(p));
			if (page) {
				await page.setViewportSize({ width, height });
				return page;
			}
			await sleep(50);
		}
		throw new Error('Background window did not open');
	}

	const page = await newBackgroundPage();
	const close = async () => {
		if (!browser.isConnected()) return;
		const disconnected = new Promise((resolve) => browser.once('disconnected', resolve));
		await cdp.send('Browser.close').catch(() => {});
		await disconnected;
	};
	return { browser, context, page, newBackgroundPage, close };
}
