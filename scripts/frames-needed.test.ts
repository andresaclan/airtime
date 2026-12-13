import { describe, expect, it } from 'vitest';
import { needsFrames } from './frames-needed';

describe('needsFrames', () => {
	it('runs the matrix for playback, page, build and CI changes', () => {
		for (const file of [
			'src/lib/video/seek.ts',
			'src/routes/+page.svelte',
			'src/routes/+layout.svelte',
			'tests/frame-stepping/contract.ts',
			'bun.lock',
			'.github/workflows/ci.yml'
		])
			expect(needsFrames([file]), file).toBe(true);
	});

	it('skips it for docs, the Mac app, unit tests and other pages', () => {
		expect(
			needsFrames([
				'docs/frame-stepping.md',
				'macos/Sources/App.swift',
				'src/lib/video/seek.test.ts',
				'src/lib/components/ResultsPage.svelte',
				'README.md'
			])
		).toBe(false);
	});

	it('runs when a pathspec form is unknown', () => {
		expect(needsFrames(['README.md'], [':(glob)**/*.md'])).toBe(true);
	});
});
