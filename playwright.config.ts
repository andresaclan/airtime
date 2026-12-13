import { defineConfig, devices } from '@playwright/test';

export default defineConfig({
	testDir: './tests/frame-stepping',
	testMatch: '**/*.spec.ts',
	// Every case launches its own browser, so cases are independent. CI's 3-core
	// macOS runners stay serial: under parallel load WebKit settled on the wrong
	// picture after a step (a real timing race, not a harness fault).
	fullyParallel: true,
	workers: Number(process.env.FRAME_WORKERS ?? (process.env.CI ? 1 : 4)),
	// A wedged browser must fail the run, not hold a runner until the job's limit.
	globalTimeout: 8 * 60_000,
	// A flaky result is a regression to investigate, not a green rerun.
	retries: 0,
	forbidOnly: !!process.env.CI,
	timeout: 120_000,
	reporter: [['list'], ['html', { open: 'never' }]],
	use: {
		actionTimeout: 15_000,
		baseURL: process.env.FRAME_TEST_URL ?? 'http://localhost:4173',
		trace: 'retain-on-failure',
		screenshot: 'only-on-failure',
		video: 'retain-on-failure'
	},
	projects: [
		{ name: 'chromium', use: { browserName: 'chromium' } },
		{ name: 'chrome', use: { browserName: 'chromium', channel: 'chrome' } },
		{ name: 'webkit', use: { browserName: 'webkit' } },
		{
			name: 'webkit-iphone',
			use: { ...devices['iPhone 13'], browserName: 'webkit' }
		}
	],
	// Use the production build. Fixtures and test helpers are never shipped in it.
	webServer: process.env.FRAME_TEST_URL
		? undefined
		: {
				command: 'bun run preview -- --port 4173 --strictPort',
				url: 'http://localhost:4173',
				reuseExistingServer: false
			}
});
