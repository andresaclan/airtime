import { describe, expect, test } from 'vitest';
import {
	buildGopIndex,
	isLowMemoryDevice,
	isNonReferenceSample,
	nalLengthSize,
	nearestRingFrame,
	pickEvictFrame,
	ringCapacity,
	shouldKeepDecoded
} from './frameDecoder';
import type { VideoSample } from './demux';

function makeNalu(payload: number[]): Uint8Array {
	const out = new Uint8Array(4 + payload.length);
	const len = payload.length;
	out[0] = (len >>> 24) & 0xff;
	out[1] = (len >>> 16) & 0xff;
	out[2] = (len >>> 8) & 0xff;
	out[3] = len & 0xff;
	out.set(payload, 4);
	return out;
}

describe('isNonReferenceSample', () => {
	test('identifies H.264 non-reference slices (nal_ref_idc = 0)', () => {
		// nal_ref_idc = 0, nal_unit_type = 1 (non-IDR slice) -> 0x01
		expect(isNonReferenceSample('avc1.64002a', 4, makeNalu([0x01, 0xaa, 0xbb]))).toBe(true);
		// nal_ref_idc = 2, nal_unit_type = 1 -> 0x41 (reference slice)
		expect(isNonReferenceSample('avc1.64002a', 4, makeNalu([0x41, 0xaa, 0xbb]))).toBe(false);
		// nal_ref_idc = 3, nal_unit_type = 5 -> 0x65 (IDR keyframe)
		expect(isNonReferenceSample('avc1.64002a', 4, makeNalu([0x65, 0xaa, 0xbb]))).toBe(false);
		// SEI (nalType 6) only, no VCL -> false (never falsely skip)
		expect(isNonReferenceSample('avc1.64002a', 4, makeNalu([0x06, 0x01]))).toBe(false);
	});

	test('identifies HEVC non-reference VCL picture types', () => {
		// TRAIL_N (type 0) -> (0 << 1) = 0x00
		expect(isNonReferenceSample('hvc1.1.6.L153.90', 4, makeNalu([0x00, 0x01, 0xff]))).toBe(true);
		// RASL_N (type 8) -> (8 << 1) = 0x10
		expect(isNonReferenceSample('hvc1.1.6.L153.90', 4, makeNalu([0x10, 0x01, 0xff]))).toBe(true);
		// TRAIL_R (type 1) -> (1 << 1) = 0x02 (reference)
		expect(isNonReferenceSample('hvc1.1.6.L153.90', 4, makeNalu([0x02, 0x01, 0xff]))).toBe(false);
		// CRA_NUT (type 21) -> (21 << 1) = 0x2a (keyframe)
		expect(isNonReferenceSample('hvc1.1.6.L153.90', 4, makeNalu([0x2a, 0x01, 0xff]))).toBe(false);
	});

	test('returns false on malformed NALU length or unknown codec', () => {
		expect(isNonReferenceSample('avc1.64002a', 4, new Uint8Array([0, 0, 0, 99, 0x01]))).toBe(false);
		expect(isNonReferenceSample('vp09.00.10.08', 4, makeNalu([0x01, 0x00]))).toBe(false);
	});
});

describe('nalLengthSize', () => {
	test('reads length-prefix size from avcC and hvcC records', () => {
		const avcC = new Uint8Array([1, 0x64, 0, 0x2a, 0xff]);
		expect(nalLengthSize('avc1.64002a', avcC)).toBe(4);
		const avcC2 = new Uint8Array([1, 0x64, 0, 0x2a, 0xfd]);
		expect(nalLengthSize('avc1.64002a', avcC2)).toBe(2);

		const hvcC = new Uint8Array(23);
		hvcC[21] = 0xff;
		expect(nalLengthSize('hvc1.1.6.L153.90', hvcC)).toBe(4);
	});
});

describe('buildGopIndex', () => {
	test('maps frames to GOPs and computes B-frame reorder depth', () => {
		// Standard bf=2 decode order: I(0), P(3), B(1), B(2), I(4), P(6), B(5)
		const frames = [0, 3, 1, 2, 4, 6, 5];
		const keys = [true, false, false, false, true, false, false];
		const samples: VideoSample[] = frames.map((frame, i) => ({
			offset: i * 100,
			size: 100,
			key: keys[i],
			cts: frame * 10,
			frame
		}));

		const index = buildGopIndex({ samples, frameCount: 7 });
		expect(index.gops).toEqual([
			{ id: 0, start: 0, end: 4, keyFrame: 0, minFrame: 0, maxFrame: 3 },
			{ id: 1, start: 4, end: 7, keyFrame: 4, minFrame: 4, maxFrame: 6 }
		]);
		expect(Array.from(index.frameToSample)).toEqual([0, 2, 3, 1, 4, 6, 5]);
		expect(Array.from(index.frameToGop)).toEqual([0, 0, 0, 0, 1, 1, 1]);
		expect(index.maxReorder).toBe(2);
	});

	test('ignores pre-roll samples (frame = -1) in frame lookup tables', () => {
		const samples: VideoSample[] = [
			{ offset: 0, size: 10, key: true, cts: 0, frame: -1 },
			{ offset: 10, size: 10, key: false, cts: 10, frame: 0 },
			{ offset: 20, size: 10, key: false, cts: 20, frame: 1 }
		];
		const index = buildGopIndex({ samples, frameCount: 2 });
		expect(Array.from(index.frameToSample)).toEqual([1, 2]);
		expect(index.gops[0]).toMatchObject({
			start: 0,
			end: 3,
			keyFrame: -1,
			minFrame: 0,
			maxFrame: 1
		});
	});
});

describe('ring budget and eviction', () => {
	test('scales ring capacity down for 4K and low-memory devices', () => {
		expect(ringCapacity(1920, 1080, false)).toBe(24);
		expect(ringCapacity(3840, 2160, false)).toBe(24);
		expect(ringCapacity(1920, 1080, true)).toBe(8);
		expect(ringCapacity(3840, 2160, true)).toBe(4);
	});

	test('detects mobile and low-memory devices', () => {
		expect(isLowMemoryDevice({ coarsePointer: false, touchMac: false, deviceMemory: 8 })).toBe(
			false
		);
		expect(isLowMemoryDevice({ coarsePointer: true, touchMac: false })).toBe(true);
		expect(isLowMemoryDevice({ coarsePointer: false, touchMac: true })).toBe(true);
		expect(isLowMemoryDevice({ coarsePointer: false, touchMac: false, deviceMemory: 4 })).toBe(
			true
		);
	});

	test('evicts farthest frame with slight preference for frames ahead of travel', () => {
		// Moving forward (+1) from 10: frame 5 is behind (-5 * 1.25 = 6.25), frame 15 is ahead (5 * 1 = 5).
		expect(pickEvictFrame([5, 10, 15], 10, 1)).toBe(5);
		// Moving backward (-1) from 10: frame 15 is behind.
		expect(pickEvictFrame([5, 10, 15], 10, -1)).toBe(15);
		// Never evicts the target itself.
		expect(pickEvictFrame([10], 10, 1)).toBeNull();
	});

	test('finds nearest ring frame within distance bound', () => {
		expect(nearestRingFrame([10, 20, 30], 22, 10)).toBe(20);
		expect(nearestRingFrame([10, 20, 30], 25, 10)).toBe(20); // tie goes to earlier
		expect(nearestRingFrame([10, 20, 30], 25, 5)).toBeNull(); // strictly closer than within
	});

	test('retains contiguous frames while stepping and strided frames while fast-scrubbing', () => {
		expect(shouldKeepDecoded(48, 50, 0, 59, false, 16)).toBe(true);
		expect(shouldKeepDecoded(10, 50, 0, 59, false, 16)).toBe(false);
		expect(shouldKeepDecoded(0, 50, 0, 59, true, 16)).toBe(true); // keyframe always kept
		expect(shouldKeepDecoded(50, 50, 0, 59, true, 16)).toBe(true); // target always kept
		// With capacity 16, budget = 12, gopSpan = 60 -> stride = 5.
		expect(shouldKeepDecoded(25, 50, 0, 59, true, 16)).toBe(true);
		expect(shouldKeepDecoded(26, 50, 0, 59, true, 16)).toBe(false);
	});
});
