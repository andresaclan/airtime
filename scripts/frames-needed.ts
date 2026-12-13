// Decides whether CI runs the macOS decoded-frame matrix for this event.
//
// Pull requests that change no playback file (the native iOS receipt's
// PLAYBACK_PATHS), nothing the player page loads, and no build, dependency, test
// harness or CI file skip it. Everything else, and every push to main and merge
// queue run, runs it. When in doubt (an API error, an unknown pathspec), it runs.
//
// Env: PR_NUMBER (unset outside pull requests), GITHUB_REPOSITORY, GH_TOKEN,
// GITHUB_OUTPUT. Writes `frames=true|false`.
import { appendFileSync } from 'node:fs';
import { PLAYBACK_PATHS } from './check-ios-frames';

export const FRAME_PATHS = [
	...PLAYBACK_PATHS,
	// The rest of the page the suite opens at `/`, and the /alpha redirect it checks.
	'src/app.html',
	'src/routes/+layout.svelte',
	'src/routes/+layout.ts',
	'src/routes/layout.css',
	'src/routes/alpha/',
	// What builds and serves it, and what drives the browsers.
	'package.json',
	'bun.lock',
	'vite.config.ts',
	'svelte.config.js',
	'tsconfig.json',
	'playwright.config.ts',
	'scripts/background-chrome.mjs',
	'scripts/warm-safari.ts',
	'scripts/frames-needed.ts',
	'.github/workflows/'
];

/** Git-pathspec matching for the forms FRAME_PATHS uses: directories, files, excluded globs. */
export function needsFrames(files: string[], paths = FRAME_PATHS) {
	const include: string[] = [];
	const exclude: RegExp[] = [];
	for (const spec of paths) {
		if (spec === ':(exclude,glob)**/*.test.ts') exclude.push(/\.test\.ts$/);
		else if (spec.startsWith(':'))
			return true; // A form this matcher doesn't know: run.
		else include.push(spec);
	}
	return files.some(
		(file) =>
			!exclude.some((pattern) => pattern.test(file)) &&
			include.some((spec) => (spec.endsWith('/') ? file.startsWith(spec) : file === spec))
	);
}

async function decide() {
	const { PR_NUMBER: number, GITHUB_REPOSITORY: repository } = process.env;
	if (!number || !repository) {
		console.log('Not a pull request: run the frame matrix.');
		return true;
	}
	const response =
		await Bun.$`gh api repos/${repository}/pulls/${number}/files --paginate --jq ${'.[] | .filename, (.previous_filename // empty)'}`
			.nothrow()
			.quiet();
	if (response.exitCode !== 0) {
		console.log(
			`Could not list the pull request's files; run the frame matrix.\n${response.stderr}`
		);
		return true;
	}
	const files = response.text().split('\n').filter(Boolean);
	// The files API lists at most 3000 files.
	if (files.length >= 3000) return true;
	const relevant = files.filter((file) => needsFrames([file]));
	if (relevant.length) console.log(`Frame-relevant files changed:\n  ${relevant.join('\n  ')}`);
	else console.log('No playback, page, build or CI file changed: skip the frame matrix.');
	return relevant.length > 0;
}

if (import.meta.main) {
	const frames = await decide();
	if (process.env.GITHUB_OUTPUT) appendFileSync(process.env.GITHUB_OUTPUT, `frames=${frames}\n`);
}
