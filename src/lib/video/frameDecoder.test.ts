import { afterEach, describe, expect, test, vi } from 'vitest';
import {
	ByteWindow,
	FrameDecoder,
	buildGopIndex,
	hevcTemporalLayers,
	isLowMemoryDevice,
	isNonReferenceSample,
	nalLengthSize,
	nearestRingFrame,
	pickEvictFrame,
	ringCapacity,
	shouldKeepDecoded
} from './frameDecoder';
import type { VideoSample, VideoTrack } from './demux';

let mockedTrack: VideoTrack | null = null;

vi.mock('./demux', async (importOriginal) => {
	const actual = await importOriginal<typeof import('./demux')>();
	return {
		...actual,
		readVideoTrack: vi.fn(async (file: Blob) => {
			if (mockedTrack) return mockedTrack;
			return actual.readVideoTrack(file);
		})
	};
});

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
		expect(isNonReferenceSample('avc1.64002a', 4, makeNalu([0x01, 0xaa, 0xbb]))).toBe(true);
		expect(isNonReferenceSample('avc1.64002a', 4, makeNalu([0x41, 0xaa, 0xbb]))).toBe(false);
		expect(isNonReferenceSample('avc1.64002a', 4, makeNalu([0x65, 0xaa, 0xbb]))).toBe(false);
		expect(isNonReferenceSample('avc1.64002a', 4, makeNalu([0x06, 0x01]))).toBe(false);
	});

	test('respects HEVC temporal layers when skipping non-reference pictures', () => {
		// Single temporal layer (numTemporalLayers = 1): TRAIL_N (tid=1) and RASL_N (tid=1) are skippable.
		expect(isNonReferenceSample('hvc1.1.6.L153.90', 4, makeNalu([0x00, 0x01, 0xff]), 1)).toBe(true);
		expect(isNonReferenceSample('hvc1.1.6.L153.90', 4, makeNalu([0x10, 0x01, 0xff]), 1)).toBe(true);
		// Multi-layer HEVC (numTemporalLayers = 3, e.g. iPhone 240 fps slow-mo):
		// tid=1 and tid=2 TRAIL_N may still be referenced by tid=3 -> MUST NOT skip!
		expect(isNonReferenceSample('hvc1.1.6.L153.90', 4, makeNalu([0x00, 0x01, 0xff]), 3)).toBe(
			false
		);
		expect(isNonReferenceSample('hvc1.1.6.L153.90', 4, makeNalu([0x00, 0x02, 0xff]), 3)).toBe(
			false
		);
		// Top temporal layer (tid=3 == numTemporalLayers) TRAIL_N -> safe to skip!
		expect(isNonReferenceSample('hvc1.1.6.L153.90', 4, makeNalu([0x00, 0x03, 0xff]), 3)).toBe(true);
		// Unknown temporal layer count (0) -> never skip HEVC.
		expect(isNonReferenceSample('hvc1.1.6.L153.90', 4, makeNalu([0x00, 0x01, 0xff]), 0)).toBe(
			false
		);
		// TRAIL_R (type 1) and CRA_NUT (type 21) -> never skip.
		expect(isNonReferenceSample('hvc1.1.6.L153.90', 4, makeNalu([0x02, 0x01, 0xff]), 1)).toBe(
			false
		);
		expect(isNonReferenceSample('hvc1.1.6.L153.90', 4, makeNalu([0x2a, 0x01, 0xff]), 1)).toBe(
			false
		);
	});

	test('returns false on malformed NALU length or unknown codec', () => {
		expect(isNonReferenceSample('avc1.64002a', 4, new Uint8Array([0, 0, 0, 99, 0x01]))).toBe(false);
		expect(isNonReferenceSample('vp09.00.10.08', 4, makeNalu([0x01, 0x00]))).toBe(false);
	});
});

describe('nalLengthSize and hevcTemporalLayers', () => {
	test('reads length-prefix size and temporal layer count from avcC and hvcC records', () => {
		const avcC = new Uint8Array([1, 0x64, 0, 0x2a, 0xff]);
		expect(nalLengthSize('avc1.64002a', avcC)).toBe(4);
		expect(hevcTemporalLayers('avc1.64002a', avcC)).toBe(1);

		const hvcC = new Uint8Array(23);
		// numTemporalLayers = 3 (0b011 << 3 = 0x18), lengthSizeMinusOne = 3 (0x03)
		hvcC[21] = 0x18 | 0x03;
		expect(nalLengthSize('hvc1.1.6.L153.90', hvcC)).toBe(4);
		expect(hevcTemporalLayers('hvc1.1.6.L153.90', hvcC)).toBe(3);
	});
});

describe('ByteWindow race safety', () => {
	test('discarding an in-flight read on clear() never leaves mismatched start/bytes', async () => {
		const data = new Uint8Array(32);
		for (let i = 0; i < data.length; i += 1) data[i] = i;
		const blob = new Blob([data]);
		const win = new ByteWindow(blob, 8);

		const pending = win.ensureRange(16, 24);
		// Clear while the async slice read is still in flight.
		win.clear();
		const committed = await pending;
		expect(committed).toBe(false);
		// Window must NOT claim to contain bytes 0..8 from the discarded read at offset 16.
		expect(win.peek(0, 4)).toBeNull();
		// A fresh read at offset 0 returns the real bytes 0..4.
		const fresh = await win.slice(0, 4);
		expect(Array.from(fresh ?? [])).toEqual([0, 1, 2, 3]);
	});

	test('caches multiple non-contiguous chunks in LRU order and handles cross-chunk slices', async () => {
		const data = new Uint8Array(64);
		for (let i = 0; i < data.length; i += 1) data[i] = i;
		let sliceCalls = 0;
		const blob = {
			size: data.length,
			slice(start = 0, end = data.length) {
				sliceCalls += 1;
				return new Blob([data.subarray(start, end)]);
			}
		} as unknown as Blob;
		const win = new ByteWindow(blob, 8, 4);

		// Alternate between chunks 0 and 4: without multi-chunk LRU this would re-read every time.
		for (let round = 0; round < 5; round += 1) {
			const a = await win.slice(0, 4);
			const b = await win.slice(32, 4);
			expect(Array.from(a ?? [])).toEqual([0, 1, 2, 3]);
			expect(Array.from(b ?? [])).toEqual([32, 33, 34, 35]);
		}
		expect(sliceCalls).toBe(2);

		// Sample straddling chunk 0 (0..8) and chunk 1 (8..16).
		const straddle = await win.slice(6, 4);
		expect(Array.from(straddle ?? [])).toEqual([6, 7, 8, 9]);
	});

	test('caps prefetch to cache budget, bounds chunk backing buffers, and reads oversized samples', async () => {
		const data = new Uint8Array(64);
		for (let i = 0; i < data.length; i += 1) data[i] = i;
		const blob = new Blob([data]);
		const win = new ByteWindow(blob, 8, 2);

		await win.ensureRange(0, 64);
		const first = win.peek(0, 4);
		expect(Array.from(first ?? [])).toEqual([0, 1, 2, 3]);
		// Chunk backing buffer must not pin the 64-byte prefetch allocation.
		expect(first!.buffer.byteLength).toBeLessThanOrEqual(8);
		expect(win.peek(16, 4)).toBeNull();

		// 10-byte sample at offset 7 spans 3 chunks (> 2 cache slots): still readable directly.
		const oversized = await win.slice(7, 10);
		expect(Array.from(oversized ?? [])).toEqual([7, 8, 9, 10, 11, 12, 13, 14, 15, 16]);
	});
});

describe('buildGopIndex', () => {
	test('maps frames to GOPs and computes B-frame reorder depth', () => {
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
	test('scales ring capacity by pixels for 4K and low-memory devices', () => {
		expect(ringCapacity(1920, 1080, false)).toBe(24);
		expect(ringCapacity(3840, 2160, false)).toBe(16);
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

	test('evicts frames behind travel direction before frames ahead of it', () => {
		expect(pickEvictFrame([5, 10, 15], 10, 1)).toBe(5);
		expect(pickEvictFrame([5, 10, 15], 10, -1)).toBe(15);
		// Backward lookahead: stale frame 239 (behind target 219) must evict before ahead frame 192.
		expect(pickEvictFrame([192, 219, 239], 219, -1)).toBe(239);
		expect(pickEvictFrame([10], 10, 1)).toBeNull();
	});

	test('finds nearest ring frame within distance bound', () => {
		expect(nearestRingFrame([10, 20, 30], 22, 10)).toBe(20);
		expect(nearestRingFrame([10, 20, 30], 25, 10)).toBe(20);
		expect(nearestRingFrame([10, 20, 30], 25, 5)).toBeNull();
	});

	test('retains contiguous frames while stepping and strided frames while fast-scrubbing', () => {
		expect(shouldKeepDecoded(48, 50, 0, 59, false, 16)).toBe(true);
		expect(shouldKeepDecoded(10, 50, 0, 59, false, 16)).toBe(false);
		expect(shouldKeepDecoded(0, 50, 0, 59, true, 16)).toBe(true);
		expect(shouldKeepDecoded(50, 50, 0, 59, true, 16)).toBe(true);
		// Forward reorder-ahead frames are kept even in fast mode.
		expect(shouldKeepDecoded(53, 50, 0, 59, true, 16, 1)).toBe(true);
	});
});

describe('FrameDecoder stepping and lookahead', () => {
	const origVideoDecoder = globalThis.VideoDecoder;
	const origEncodedVideoChunk = globalThis.EncodedVideoChunk;

	afterEach(() => {
		mockedTrack = null;
		globalThis.VideoDecoder = origVideoDecoder;
		globalThis.EncodedVideoChunk = origEncodedVideoChunk;
	});

	function makeSyntheticGop(frameCount: number): { blob: Blob; track: VideoTrack } {
		const sampleSize = 16;
		const bytes = new Uint8Array(frameCount * sampleSize);
		const samples: VideoSample[] = [];
		for (let i = 0; i < frameCount; i += 1) {
			const offset = i * sampleSize;
			// Length-prefixed H.264 IDR (0x65) for frame 0, reference P-slice (0x41) otherwise.
			bytes[offset + 3] = sampleSize - 4;
			bytes[offset + 4] = i === 0 ? 0x65 : 0x41;
			samples.push({
				offset,
				size: sampleSize,
				key: i === 0,
				cts: i * 1000,
				frame: i
			});
		}
		const avcC = new Uint8Array([1, 0x64, 0, 0x2a, 0xff]);
		return {
			blob: new Blob([bytes]),
			track: {
				codec: 'avc1.64002a',
				description: avcC,
				codedWidth: 1920,
				codedHeight: 1080,
				rotation: 0,
				timescale: 60000,
				samples,
				frameCount
			}
		};
	}

	function installMockWebCodecs(manualGate = false, asyncOutputDelayMs = 0) {
		const stats = {
			decodeCalls: 0,
			flushCalls: 0,
			resetCalls: 0,
			isConfigSupportedCalls: 0,
			closedFrames: [] as number[],
			pendingOutputs: [] as Array<{ timestamp: number; emit: () => void }>
		};

		class MockChunk {
			type: 'key' | 'delta';
			timestamp: number;
			data: Uint8Array;
			constructor(init: { type: 'key' | 'delta'; timestamp: number; data: Uint8Array }) {
				this.type = init.type;
				this.timestamp = init.timestamp;
				this.data = init.data;
			}
		}

		class MockVideoDecoder {
			state: 'unconfigured' | 'configured' | 'closed' = 'unconfigured';
			decodeQueueSize = 0;
			private output: (frame: VideoFrame) => void;
			private listeners = new Map<string, Set<() => void>>();

			static async isConfigSupported() {
				stats.isConfigSupportedCalls += 1;
				return { supported: true };
			}

			constructor(init: { output: (frame: VideoFrame) => void; error: (err: unknown) => void }) {
				this.output = init.output;
			}

			addEventListener(type: string, fn: () => void) {
				let set = this.listeners.get(type);
				if (!set) {
					set = new Set();
					this.listeners.set(type, set);
				}
				set.add(fn);
			}

			removeEventListener(type: string, fn: () => void) {
				this.listeners.get(type)?.delete(fn);
			}

			private notifyDequeue() {
				for (const fn of this.listeners.get('dequeue') ?? []) fn();
			}

			configure() {
				this.state = 'configured';
			}

			decode(chunk: MockChunk) {
				stats.decodeCalls += 1;
				this.decodeQueueSize += 1;
				const ts = chunk.timestamp;
				const emitFrame = () => {
					if (this.state !== 'configured') return;
					const frame = {
						timestamp: ts,
						close: () => {
							stats.closedFrames.push(ts);
						}
					} as unknown as VideoFrame;
					this.output(frame);
				};
				const emit = () => {
					this.decodeQueueSize = Math.max(0, this.decodeQueueSize - 1);
					this.notifyDequeue();
					if (asyncOutputDelayMs > 0) {
						setTimeout(emitFrame, asyncOutputDelayMs);
					} else {
						emitFrame();
					}
				};
				if (manualGate) {
					stats.pendingOutputs.push({ timestamp: ts, emit });
				} else {
					queueMicrotask(emit);
				}
			}

			async flush() {
				stats.flushCalls += 1;
				await new Promise((r) => setTimeout(r, 0));
			}

			reset() {
				stats.resetCalls += 1;
				this.decodeQueueSize = 0;
				this.state = 'unconfigured';
			}

			close() {
				this.state = 'closed';
				this.decodeQueueSize = 0;
			}
		}

		globalThis.EncodedVideoChunk = MockChunk as unknown as typeof EncodedVideoChunk;
		globalThis.VideoDecoder = MockVideoDecoder as unknown as typeof VideoDecoder;
		return stats;
	}

	async function settle(ticks = 6) {
		for (let i = 0; i < ticks; i += 1) {
			await new Promise((r) => setTimeout(r, 0));
		}
	}

	test('forward stepping past ring capacity stays sequential without flushing, and backward stepping stays bounded', async () => {
		const { blob, track } = makeSyntheticGop(60);
		mockedTrack = track;
		const stats = installMockWebCodecs(false);

		const drawn: number[] = [];
		let readyResolve!: () => void;
		const ready = new Promise<void>((r) => (readyResolve = r));
		const decoder = new FrameDecoder(
			blob,
			(frame) => drawn.push(frame),
			() => {},
			readyResolve
		);
		await ready;

		// Forward step through frames 0..58 (past desktop ringCapacity of 24).
		for (let f = 0; f <= 58; f += 1) {
			decoder.request(f);
			await settle(4);
			expect(drawn[drawn.length - 1]).toBe(f);
		}
		expect(stats.flushCalls).toBe(0);
		expect(stats.resetCalls).toBe(0);
		// Every frame 0..58 plus 1 forward lookahead (frame 59) = 60 decodes, zero re-decodes.
		expect(stats.decodeCalls).toBe(60);

		// Backward step from 58 down to 0.
		const backStartDecodes = stats.decodeCalls;
		for (let f = 57; f >= 0; f -= 1) {
			decoder.request(f);
			await settle(4);
			expect(drawn[drawn.length - 1]).toBe(f);
		}
		expect(stats.flushCalls).toBe(0);
		expect(stats.decodeCalls - backStartDecodes).toBeLessThanOrEqual(200);

		decoder.dispose();
	});

	test('user step arriving mid-lookahead uses the in-flight frame without resetting', async () => {
		const { blob, track } = makeSyntheticGop(60);
		mockedTrack = track;
		const stats = installMockWebCodecs(true);

		const drawn: number[] = [];
		let readyResolve!: () => void;
		const ready = new Promise<void>((r) => (readyResolve = r));
		const decoder = new FrameDecoder(
			blob,
			(frame) => drawn.push(frame),
			() => {},
			readyResolve
		);
		await ready;

		// Request frame 0 and drain its outputs (frames 0 and 1, since stopSample = target + maxReorder + 1).
		decoder.request(0);
		await settle(4);
		expect(stats.pendingOutputs.map((o) => o.timestamp)).toEqual([0, 1]);
		stats.pendingOutputs.shift()!.emit();
		stats.pendingOutputs.shift()!.emit();
		await settle(4);

		// Frame 1 is already in the ring; requesting it hits synchronously and kicks off lookahead for frame 2.
		decoder.request(1);
		await settle(4);
		expect(drawn).toEqual([0, 1]);
		expect(stats.pendingOutputs.map((o) => o.timestamp)).toEqual([2, 3]);

		// User steps to frame 2 while lookahead for frame 2 is still in flight.
		decoder.request(2);
		// Release the in-flight lookahead output for frame 2 (and 3).
		stats.pendingOutputs.shift()!.emit();
		stats.pendingOutputs.shift()!.emit();
		await settle(4);

		expect(drawn).toEqual([0, 1, 2]);
		expect(stats.resetCalls).toBe(0);
		// Never re-decoded from keyframe: decoded only 0, 1, 2, 3.
		expect(stats.decodeCalls).toBe(4);

		decoder.dispose();
	});

	test('releaseFrames() during an in-flight lookahead closes late outputs instead of refilling ring', async () => {
		const { blob, track } = makeSyntheticGop(60);
		mockedTrack = track;
		const stats = installMockWebCodecs(true);

		const drawn: number[] = [];
		let readyResolve!: () => void;
		const ready = new Promise<void>((r) => (readyResolve = r));
		const decoder = new FrameDecoder(
			blob,
			(frame) => drawn.push(frame),
			() => {},
			readyResolve
		);
		await ready;

		// Decode frame 0 (+1), then hit ring on frame 1 to start lookahead for frame 2.
		decoder.request(0);
		await settle(4);
		stats.pendingOutputs.shift()!.emit();
		stats.pendingOutputs.shift()!.emit();
		await settle(4);
		decoder.request(1);
		await settle(4);
		expect(stats.pendingOutputs.map((o) => o.timestamp)).toEqual([2, 3]);

		// Playback starts -> releaseFrames() clears ring and invalidates active lookahead.
		decoder.releaseFrames();
		stats.closedFrames.length = 0;

		// Late outputs from the invalidated lookahead arrive: must be closed, not kept.
		stats.pendingOutputs.shift()!.emit();
		stats.pendingOutputs.shift()!.emit();
		await settle(4);
		expect(stats.closedFrames).toEqual([2, 3]);
		expect(drawn).toEqual([0, 1]);

		decoder.dispose();
	});

	test('waits for async hardware output after dequeue instead of dumping trailing GOP frames', async () => {
		const { blob, track } = makeSyntheticGop(120);
		mockedTrack = track;
		// Simulate real hardware decoders where dequeue fires before output arrives 5 ms later.
		const stats = installMockWebCodecs(false, 5);

		const drawn: number[] = [];
		let readyResolve!: () => void;
		const ready = new Promise<void>((r) => (readyResolve = r));
		const decoder = new FrameDecoder(
			blob,
			(frame) => drawn.push(frame),
			() => {},
			readyResolve
		);
		await ready;
		// Lazy config probing stops on the first supported config instead of probing all 4.
		expect(stats.isConfigSupportedCalls).toBe(1);

		for (let f = 0; f <= 20; f += 1) {
			decoder.request(f);
			const deadline = Date.now() + 500;
			while (drawn[drawn.length - 1] !== f && Date.now() < deadline) {
				await new Promise((r) => setTimeout(r, 4));
			}
			expect(drawn[drawn.length - 1]).toBe(f);
		}
		expect(stats.resetCalls).toBe(0);
		expect(stats.flushCalls).toBe(0);
		// Should decode sequentially (~22 frames) rather than dumping the 120-frame GOP.
		expect(stats.decodeCalls).toBeLessThanOrEqual(25);

		decoder.dispose();
	});

	test('retargets output wait when a coalesced request arrives during settling', async () => {
		const { blob, track } = makeSyntheticGop(30);
		mockedTrack = track;
		const stats = installMockWebCodecs(true);

		const drawn: number[] = [];
		let readyResolve!: () => void;
		const ready = new Promise<void>((r) => (readyResolve = r));
		const decoder = new FrameDecoder(
			blob,
			(frame) => drawn.push(frame),
			() => {},
			readyResolve
		);
		await ready;

		// Feed frames 0..6 (stopSample = 5 + 0 + 1 = 6); job pauses waiting for frame 5.
		decoder.request(5);
		await settle(4);
		expect(stats.pendingOutputs.map((o) => o.timestamp)).toEqual([0, 1, 2, 3, 4, 5, 6]);

		// Drain 0..4 while 5 and 6 remain in-decoder; then request 6 while settling on 5.
		for (let i = 0; i < 5; i += 1) stats.pendingOutputs.shift()!.emit();
		decoder.request(6);
		// Emit 5 first; the job must retarget to 6 and still emit/draw 6 (even if it trickles 7).
		stats.pendingOutputs.shift()!.emit();
		await settle(2);
		stats.pendingOutputs.shift()!.emit();
		await settle(4);

		expect(drawn[drawn.length - 1]).toBe(6);
		decoder.dispose();
	});

	test('queues requests while fallback config probe is pending instead of reopening failed config', async () => {
		const { blob, track } = makeSyntheticGop(30);
		mockedTrack = track;
		const configuredHw: Array<string | undefined> = [];
		let resolveFallback!: (v: { supported: boolean }) => void;
		let probeCount = 0;
		let errorCb: ((err: unknown) => void) | null = null;
		const drawn: number[] = [];

		class MockChunk {
			type: 'key' | 'delta';
			timestamp: number;
			constructor(init: { type: 'key' | 'delta'; timestamp: number }) {
				this.type = init.type;
				this.timestamp = init.timestamp;
			}
		}
		class MockDecoder {
			state: 'unconfigured' | 'configured' | 'closed' = 'unconfigured';
			decodeQueueSize = 0;
			private output: (frame: VideoFrame) => void;
			static isConfigSupported() {
				probeCount += 1;
				if (probeCount === 1) return Promise.resolve({ supported: true });
				return new Promise<{ supported: boolean }>((r) => (resolveFallback = r));
			}
			constructor(init: { output: (frame: VideoFrame) => void; error: (err: unknown) => void }) {
				this.output = init.output;
				errorCb = init.error;
			}
			addEventListener() {}
			removeEventListener() {}
			configure(cfg: VideoDecoderConfig) {
				this.state = 'configured';
				configuredHw.push(cfg.hardwareAcceleration);
			}
			decode(chunk: MockChunk) {
				const ts = chunk.timestamp;
				queueMicrotask(() => {
					if (this.state !== 'configured') return;
					this.output({ timestamp: ts, close: () => {} } as unknown as VideoFrame);
				});
			}
			async flush() {}
			reset() {
				this.state = 'unconfigured';
			}
			close() {
				this.state = 'closed';
			}
		}
		globalThis.EncodedVideoChunk = MockChunk as unknown as typeof EncodedVideoChunk;
		globalThis.VideoDecoder = MockDecoder as unknown as typeof VideoDecoder;

		let readyResolve!: () => void;
		const ready = new Promise<void>((r) => (readyResolve = r));
		const decoder = new FrameDecoder(
			blob,
			(frame) => drawn.push(frame),
			() => {},
			readyResolve
		);
		await ready;

		decoder.request(0);
		await settle(2);
		expect(configuredHw).toEqual(['prefer-hardware']);

		// Trigger decode error while a job is active and another request preempts it;
		// neither the request nor the preempted job's finally may reopen prefer-hardware.
		decoder.request(10);
		errorCb!(new Error('hw failure'));
		decoder.request(5);
		await settle(2);
		expect(configuredHw).toEqual(['prefer-hardware']);

		resolveFallback({ supported: true });
		await settle(6);
		expect(configuredHw).toEqual(['prefer-hardware', undefined]);
		expect(drawn[drawn.length - 1]).toBe(5);
		decoder.dispose();
	});

	test('treats a shared null trackPromise as unsupported without re-reading the file', async () => {
		const { blob, track } = makeSyntheticGop(10);
		mockedTrack = track;
		installMockWebCodecs(false);
		let unsupported = false;
		const decoder = new FrameDecoder(
			blob,
			() => {},
			() => {
				unsupported = true;
			},
			() => {},
			Promise.resolve(null)
		);
		await settle(4);
		expect(unsupported).toBe(true);
		decoder.dispose();
	});

	test('does not coalesce onto a canceled lookahead job', async () => {
		const { blob, track } = makeSyntheticGop(30);
		mockedTrack = track;
		const stats = installMockWebCodecs(true);
		const drawn: number[] = [];
		let readyResolve!: () => void;
		const ready = new Promise<void>((r) => (readyResolve = r));
		const decoder = new FrameDecoder(
			blob,
			(frame) => drawn.push(frame),
			() => {},
			readyResolve
		);
		await ready;

		decoder.request(0);
		await settle(4);
		stats.pendingOutputs.shift()!.emit();
		stats.pendingOutputs.shift()!.emit();
		await settle(4);

		// Ring hit on frame 1 starts lookahead for frame 2; cancel before requesting frame 4.
		decoder.request(1);
		await settle(4);
		decoder.cancel();
		decoder.request(4);
		while (stats.pendingOutputs.length > 0) {
			stats.pendingOutputs.shift()!.emit();
			await settle(2);
		}
		await settle(4);
		expect(drawn[drawn.length - 1]).toBe(4);
		decoder.dispose();
	});
});
