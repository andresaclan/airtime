/**
 * On-demand hardware frame decoder for instant scrubbing and frame stepping,
 * without a background scrub cache or re-encoding pass.
 *
 * Uses WebCodecs `VideoDecoder` directly on the file's compressed MP4/MOV samples:
 * - Zero pre-build, zero `VideoEncoder`, zero whole-video proxy memory, full native
 *   resolution from millisecond 0 on clips of any length.
 * - Forward stepping and forward scrubs stream sequentially through the open decoder
 *   without resetting or re-decoding from keyframes.
 * - Backward stepping and scrubs keep a tiny pixel-budgeted ring of recently decoded
 *   `VideoFrame`s around the playhead (evicted by distance and cleared on playback or
 *   backgrounding), skip strictly non-reference H.264/HEVC B-frames when chasing
 *   across a GOP, and look ahead one GOP when scrubbing backward.
 */
import { readVideoTrack, type VideoSample, type VideoTrack } from './demux';

const MB = 1024 * 1024;
/** Read window for compressed sample bytes from the file (not a frame cache). */
const READ_WINDOW_DESKTOP = 4 * MB;
const READ_WINDOW_MOBILE = 2 * MB;
/** Maximum samples in flight inside VideoDecoder before awaiting dequeue. */
const QUEUE_LIMIT_DESKTOP = 12;
const QUEUE_LIMIT_MOBILE = 4;
/** Watchdog timeout if a hardware decoder stops draining its output pool. */
const DEQUEUE_TIMEOUT_MS = 2000;
/** Maximum runtime decoder errors before falling back to native `<video>` seeking. */
const MAX_DECODER_FAILURES = 3;
/** Idle delay before refining a fast-scrub neighbor frame to the exact target frame. */
const REFINE_DELAY_MS = 35;

export type Rotation = 0 | 90 | 180 | 270;

export type Gop = {
	id: number;
	/** Decode-order index of the sync (keyframe) sample. */
	start: number;
	/** Exclusive decode-order end index. */
	end: number;
	/** Presented frame index of the sync sample (`start`), or -1 if pre-roll. */
	keyFrame: number;
	/** Lowest presented frame index in this GOP, or -1 if none. */
	minFrame: number;
	/** Highest presented frame index in this GOP, or -1 if none. */
	maxFrame: number;
};

export type GopIndex = {
	gops: Gop[];
	/** Presented frame index -> decode-order sample index (-1 if absent). */
	frameToSample: Int32Array;
	/** Presented frame index -> GOP id (-1 if absent). */
	frameToGop: Int32Array;
	/** Maximum B-frame reorder lag in decode-order samples. */
	maxReorder: number;
};

export function isLowMemoryDevice(device?: {
	coarsePointer: boolean;
	touchMac: boolean;
	deviceMemory?: number;
}): boolean {
	if (device) {
		return (
			device.coarsePointer ||
			device.touchMac ||
			(device.deviceMemory !== undefined && device.deviceMemory <= 4)
		);
	}
	const nav = navigator as Navigator & { deviceMemory?: number };
	return isLowMemoryDevice({
		coarsePointer: typeof matchMedia === 'function' && matchMedia('(pointer: coarse)').matches,
		touchMac: /Macintosh/.test(nav.userAgent) && nav.maxTouchPoints > 1,
		deviceMemory: nav.deviceMemory
	});
}

/**
 * Maximum simultaneously held `VideoFrame`s in the active playhead ring.
 * Bounded by both frame count and estimated NV12 GPU surface memory so desktop 4K
 * stays within ~192 MB and mobile/iOS stays within ~24 MB.
 */
export function ringCapacity(codedWidth: number, codedHeight: number, lowMemory: boolean): number {
	const frameBytes = Math.max(1, codedWidth * codedHeight * 1.5);
	const budgetBytes = (lowMemory ? 24 : 192) * MB;
	const maxFrames = lowMemory ? 8 : 24;
	const minFrames = lowMemory ? 4 : 12;
	return Math.max(minFrames, Math.min(maxFrames, Math.floor(budgetBytes / frameBytes)));
}

/** NALU length-prefix size in bytes from an `avcC` or `hvcC` configuration record. */
export function nalLengthSize(codec: string, description: Uint8Array): number {
	if (codec.startsWith('avc') && description.length >= 5) {
		return (description[4] & 0x03) + 1;
	}
	if ((codec.startsWith('hvc') || codec.startsWith('hev')) && description.length >= 22) {
		return (description[21] & 0x03) + 1;
	}
	return 4;
}

/**
 * Number of HEVC temporal layers from `hvcC` byte 21 (ISO/IEC 14496-15 §8.3.3.1.2).
 * Returns 0 if unspecified/unknown, or 1 for non-HEVC codecs.
 */
export function hevcTemporalLayers(codec: string, description: Uint8Array): number {
	if (!(codec.startsWith('hvc') || codec.startsWith('hev'))) return 1;
	if (description.length < 22) return 0;
	return (description[21] >> 3) & 0x07;
}

/**
 * True when every VCL NALU in a compressed H.264/HEVC sample is strictly non-reference
 * across the entire bitstream (never referenced by any other frame in the GOP).
 *
 * For HEVC (ITU-T H.265 §7.4.2.2), a `_N` picture type only guarantees no same-layer
 * picture references it; higher temporal layers may still reference it. Therefore HEVC
 * samples are only skippable when `numTemporalLayers >= 1` and the NALU sits on the
 * highest temporal layer (`nuh_temporal_id_plus1 >= numTemporalLayers`).
 */
export function isNonReferenceSample(
	codec: string,
	lengthSize: number,
	bytes: Uint8Array,
	numTemporalLayers = 1
): boolean {
	const isAvc = codec.startsWith('avc');
	const isHevc = codec.startsWith('hvc') || codec.startsWith('hev');
	if (!isAvc && !isHevc) return false;
	if (lengthSize < 1 || lengthSize > 4) return false;
	if (isHevc && numTemporalLayers < 1) return false;

	let offset = 0;
	let sawVcl = false;
	while (offset + lengthSize < bytes.length) {
		let len = 0;
		for (let i = 0; i < lengthSize; i += 1) {
			len = len * 256 + bytes[offset + i];
		}
		offset += lengthSize;
		if (len <= 0 || offset + len > bytes.length) return false;
		const b0 = bytes[offset];
		if (isAvc) {
			const nalType = b0 & 0x1f;
			if (nalType >= 1 && nalType <= 5) {
				sawVcl = true;
				const nri = (b0 >> 5) & 0x03;
				if (nri !== 0) return false;
			}
		} else {
			if (len < 2) return false;
			const nalType = (b0 >> 1) & 0x3f;
			if (nalType <= 31) {
				sawVcl = true;
				// ITU-T H.265 Table 7-1 strictly non-reference VCL picture types:
				// 0=TRAIL_N, 2=TSA_N, 4=STSA_N, 6=RADL_N, 8=RASL_N.
				if (nalType > 8 || (nalType & 1) === 1) return false;
				// Must sit on the highest temporal layer so no higher layer can reference it.
				const temporalIdPlus1 = bytes[offset + 1] & 0x07;
				if (temporalIdPlus1 < numTemporalLayers) return false;
			}
		}
		offset += len;
	}
	return sawVcl;
}

/** Builds GOP boundaries, frame-to-sample lookup tables, and B-frame reorder depth. */
export function buildGopIndex(track: Pick<VideoTrack, 'samples' | 'frameCount'>): GopIndex {
	const gops: Gop[] = [];
	const frameToSample = new Int32Array(track.frameCount).fill(-1);
	const frameToGop = new Int32Array(track.frameCount).fill(-1);

	for (let i = 0; i < track.samples.length; i += 1) {
		const sample = track.samples[i];
		if (sample.key || gops.length === 0) {
			gops.push({
				id: gops.length,
				start: i,
				end: i + 1,
				keyFrame: sample.frame,
				minFrame: -1,
				maxFrame: -1
			});
		}
		const gop = gops[gops.length - 1];
		gop.end = i + 1;
		if (sample.frame >= 0 && sample.frame < track.frameCount) {
			frameToSample[sample.frame] = i;
			frameToGop[sample.frame] = gop.id;
			if (gop.minFrame === -1 || sample.frame < gop.minFrame) gop.minFrame = sample.frame;
			if (sample.frame > gop.maxFrame) gop.maxFrame = sample.frame;
		}
	}

	// Reorder lag: how many decode-order samples after sample `i` can carry a presentation
	// frame earlier than sample `i`'s. Feeding `maxReorder + 1` samples past `targetSample`
	// guarantees the decoder emits `target` without needing a pipeline-flushing `flush()`.
	let maxReorder = 0;
	for (const gop of gops) {
		let maxFrameSoFar = -1;
		let maxFrameSample = gop.start;
		for (let i = gop.start; i < gop.end; i += 1) {
			const f = track.samples[i].frame;
			if (f < 0) continue;
			if (f > maxFrameSoFar) {
				maxFrameSoFar = f;
				maxFrameSample = i;
			} else if (f < maxFrameSoFar) {
				const lag = i - maxFrameSample;
				if (lag > maxReorder) maxReorder = lag;
			}
		}
	}

	return {
		gops,
		frameToSample,
		frameToGop,
		maxReorder: Math.min(16, maxReorder)
	};
}

/**
 * Picks which cached frame to evict when the active ring exceeds capacity.
 * Evicts the frame farthest from `target`, biasing slightly against frames behind
 * the current direction of travel so frames ahead survive longer.
 */
export function pickEvictFrame(
	frames: Iterable<number>,
	target: number,
	direction: 1 | -1
): number | null {
	let worstFrame: number | null = null;
	let worstScore = -1;
	for (const frame of frames) {
		if (frame === target) continue;
		const delta = frame - target;
		const behind = delta * direction < 0;
		const score = Math.abs(delta) * (behind ? 1.25 : 1);
		if (score > worstScore) {
			worstScore = score;
			worstFrame = frame;
		}
	}
	return worstFrame;
}

/** Finds the frame in `frames` nearest `target` strictly closer than `within`. */
export function nearestRingFrame(
	frames: Iterable<number>,
	target: number,
	within = Infinity
): number | null {
	let best: number | null = null;
	let bestDistance = within;
	for (const frame of frames) {
		const distance = Math.abs(frame - target);
		if (distance < bestDistance || (distance === bestDistance && best !== null && frame < best)) {
			bestDistance = distance;
			best = frame;
		}
	}
	return best;
}

/**
 * Whether a newly decoded frame should be retained in the active playhead ring.
 * - Always keeps frames just ahead of `target` in the travel direction (e.g. reorder
 *   lookahead frames already decoded while streaming forward) so the next tick hits
 *   synchronously without restarting the GOP.
 * - Slow/step mode: keep a contiguous neighborhood around `target` for instant +/-1 steps.
 * - Fast scrub mode: keep strided frames across the GOP so backward flicks hit smoothly.
 */
export function shouldKeepDecoded(
	frame: number,
	target: number,
	gopMin: number,
	gopMax: number,
	fast: boolean,
	capacity: number,
	direction: 1 | -1 = 1
): boolean {
	if (frame === target) return true;
	const ahead = (frame - target) * direction;
	if (ahead > 0 && ahead <= Math.min(8, capacity)) return true;
	if (!fast) {
		return Math.abs(frame - target) < capacity;
	}
	if (frame === gopMin) return true;
	const gopSpan = Math.max(1, gopMax - gopMin + 1);
	const budget = Math.max(4, Math.floor(capacity * 0.85));
	const stride = Math.max(1, Math.ceil(gopSpan / budget));
	return (frame - gopMin) % stride === 0;
}

/**
 * Waits until `decoder.decodeQueueSize <= limit`, returning false on watchdog timeout
 * so a stalled hardware output pool cannot wedge the decoder permanently.
 */
function waitForQueue(decoder: VideoDecoder, limit: number): Promise<boolean> {
	if (decoder.state !== 'configured' || decoder.decodeQueueSize <= limit) {
		return Promise.resolve(true);
	}
	return new Promise((resolve) => {
		const finish = (ok: boolean) => {
			clearTimeout(timer);
			decoder.removeEventListener('dequeue', onDequeue);
			resolve(ok);
		};
		const onDequeue = () => {
			if (decoder.state !== 'configured' || decoder.decodeQueueSize <= limit) {
				finish(true);
			}
		};
		const timer = setTimeout(() => finish(false), DEQUEUE_TIMEOUT_MS);
		decoder.addEventListener('dequeue', onDequeue);
	});
}

function waitForIdle(decoder: VideoDecoder): Promise<boolean> {
	return waitForQueue(decoder, 0);
}

/**
 * Single-slot sliding byte reader over `Blob`. Reads a contiguous chunk around the
 * requested byte range so decoding a GOP makes at most one `Blob.slice()` I/O call,
 * and subsequent samples in the window are read synchronously with zero microtask overhead.
 *
 * Uses a monotonic version counter so a concurrent `clear()` or superseded async read
 * can never commit mismatched `(start, bytes)` state.
 */
export class ByteWindow {
	private start = 0;
	private bytes = new Uint8Array(0);
	private version = 0;

	constructor(
		private file: Blob,
		private windowBytes: number
	) {}

	/** Synchronous slice when already buffered; null on window miss. */
	peek(offset: number, size: number): Uint8Array | null {
		if (size <= 0 || offset < 0) return null;
		const end = offset + size;
		if (offset >= this.start && end <= this.start + this.bytes.length) {
			return this.bytes.subarray(offset - this.start, end - this.start);
		}
		return null;
	}

	async ensureRange(minOffset: number, maxEnd: number, biasBackward: boolean): Promise<boolean> {
		if (minOffset < 0 || maxEnd > this.file.size || maxEnd < minOffset) return false;
		if (minOffset >= this.start && maxEnd <= this.start + this.bytes.length) return true;
		const span = Math.max(maxEnd - minOffset, this.windowBytes);
		let winStart = biasBackward ? Math.max(0, maxEnd - span) : minOffset;
		const winEnd = Math.min(this.file.size, Math.max(maxEnd, winStart + span));
		winStart = Math.max(0, Math.min(minOffset, winEnd - span));
		const readVersion = ++this.version;
		const buf = new Uint8Array(await this.file.slice(winStart, winEnd).arrayBuffer());
		// Discard if `clear()` or a newer read superseded this one while awaiting I/O.
		if (this.version !== readVersion) return false;
		this.start = winStart;
		this.bytes = buf;
		return true;
	}

	async slice(offset: number, size: number, biasBackward: boolean): Promise<Uint8Array | null> {
		const cached = this.peek(offset, size);
		if (cached) return cached;
		const ok = await this.ensureRange(offset, offset + size, biasBackward);
		return ok ? this.peek(offset, size) : null;
	}

	clear() {
		this.version += 1;
		this.start = 0;
		this.bytes = new Uint8Array(0);
	}
}

export class FrameDecoder {
	frameCount = 0;
	rotation: Rotation = 0;
	ready = false;

	private track: VideoTrack | null = null;
	private index: GopIndex | null = null;
	private configs: VideoDecoderConfig[] = [];
	private configIndex = 0;
	private naluLenSize = 4;
	private temporalLayers = 1;
	private decoder: VideoDecoder | null = null;
	private reader: ByteWindow;
	private lowMemory: boolean;
	private queueLimit: number;
	private capacity = 16;

	/** Active playhead ring of recently decoded VideoFrames (owned and closed here). */
	private ring = new Map<number, VideoFrame>();

	/** Current stateful decode-stream position inside the open VideoDecoder. */
	private streamGop = -1;
	private streamNextSample = -1;
	/**
	 * GOP that was random-accessed without its preceding GOP in the DPB: any HEVC
	 * open-GOP RASL leading samples inside it (`frame < keyFrame`) must be skipped
	 * across preempted/continued jobs until the decoder moves past it or resets.
	 */
	private streamRandomAccessGop = -1;
	/** Presented frames fed into VideoDecoder that have not yet been emitted (B-frame reorder buffer). */
	private inDecoder = new Set<number>();

	/** Active target & motion state. */
	private target: number | null = null;
	private lastRequested = -1;
	private lastDrawn = -1;
	private direction: 1 | -1 = 1;
	private velocity = 1;
	private lastRequestAt = 0;

	/** Job orchestration. */
	private generation = 0;
	private activeJobGen = -1;
	private jobActive = false;
	private jobFrame = -1;
	private jobStartGop = -1;
	private jobGop = -1;
	private jobIsLookahead = false;
	private jobFast = false;
	private jobTargetSample = -1;
	private jobStopSample = -1;
	private jobEmittedTarget = false;
	private pendingDecode = false;
	private refineTimer: ReturnType<typeof setTimeout> | undefined;
	private failures = 0;
	private disposed = false;

	private onVisibilityChange: (() => void) | null = null;

	constructor(
		file: Blob,
		private onDraw: (frame: number, image: VideoFrame, rotation: Rotation) => void,
		private onUnsupported: () => void = () => {},
		private onReady: () => void = () => {}
	) {
		this.lowMemory = isLowMemoryDevice();
		this.queueLimit = this.lowMemory ? QUEUE_LIMIT_MOBILE : QUEUE_LIMIT_DESKTOP;
		this.reader = new ByteWindow(file, this.lowMemory ? READ_WINDOW_MOBILE : READ_WINDOW_DESKTOP);
		if (typeof document !== 'undefined') {
			this.onVisibilityChange = () => {
				if (document.hidden) this.releaseFrames();
			};
			document.addEventListener('visibilitychange', this.onVisibilityChange);
		}
		void this.init(file);
	}

	static supported(): boolean {
		return typeof VideoDecoder !== 'undefined' && typeof EncodedVideoChunk !== 'undefined';
	}

	private async init(file: Blob) {
		try {
			const track = await readVideoTrack(file);
			if (this.disposed) return;
			if (!track || track.frameCount === 0 || track.samples.length === 0) {
				this.fail();
				return;
			}
			const base: VideoDecoderConfig = {
				codec: track.codec,
				description: track.description,
				codedWidth: track.codedWidth,
				codedHeight: track.codedHeight
			};
			const candidates: VideoDecoderConfig[] = [
				{ ...base, hardwareAcceleration: 'prefer-hardware', optimizeForLatency: true },
				{ ...base, optimizeForLatency: true },
				base,
				{ ...base, hardwareAcceleration: 'prefer-software' }
			];
			const supported: VideoDecoderConfig[] = [];
			for (const candidate of candidates) {
				try {
					const result = await VideoDecoder.isConfigSupported(candidate);
					if (this.disposed) return;
					if (result.supported) supported.push(candidate);
				} catch {
					// Try next candidate.
				}
			}
			if (supported.length === 0) {
				this.fail();
				return;
			}

			this.track = track;
			this.index = buildGopIndex(track);
			this.configs = supported;
			this.configIndex = 0;
			this.naluLenSize = nalLengthSize(track.codec, track.description);
			this.temporalLayers = hevcTemporalLayers(track.codec, track.description);
			this.frameCount = track.frameCount;
			this.rotation = track.rotation;
			this.capacity = ringCapacity(track.codedWidth, track.codedHeight, this.lowMemory);
			this.ready = true;
			this.onReady();

			if (this.target !== null) {
				const pending = this.target;
				this.target = null;
				this.request(pending);
			}
		} catch {
			this.fail();
		}
	}

	private ensureDecoder(): VideoDecoder {
		if (this.decoder && this.decoder.state !== 'closed') {
			if (this.decoder.state === 'unconfigured') {
				this.decoder.configure(this.configs[this.configIndex]);
			}
			return this.decoder;
		}
		this.streamGop = -1;
		this.streamNextSample = -1;
		this.streamRandomAccessGop = -1;
		this.inDecoder.clear();
		const decoder = new VideoDecoder({
			output: (image) => this.handleOutput(image),
			error: () => this.handleDecoderError()
		});
		decoder.configure(this.configs[this.configIndex]);
		this.decoder = decoder;
		return decoder;
	}

	private handleDecoderError() {
		if (this.disposed) return;
		this.closeDecoder();
		this.failures += 1;
		if (this.failures > MAX_DECODER_FAILURES) {
			this.fail();
			return;
		}
		if (this.configIndex + 1 < this.configs.length) {
			this.configIndex += 1;
		}
		if (this.target !== null && !this.ring.has(this.target)) {
			this.generation += 1;
			this.activeJobGen = -1;
			this.jobActive = false;
			this.scheduleDecode(this.target, false);
		}
	}

	private closeDecoder() {
		if (this.decoder) {
			if (this.decoder.state !== 'closed') {
				try {
					this.decoder.close();
				} catch {
					/* already closed */
				}
			}
			this.decoder = null;
		}
		this.streamGop = -1;
		this.streamNextSample = -1;
		this.streamRandomAccessGop = -1;
		this.inDecoder.clear();
	}

	private fail() {
		if (this.disposed) return;
		this.dispose();
		this.onUnsupported();
	}

	private emitDraw(frame: number, image: VideoFrame) {
		this.lastDrawn = frame;
		this.onDraw(frame, image, this.rotation);
	}

	private storeFrame(frame: number, image: VideoFrame): boolean {
		const existing = this.ring.get(frame);
		if (existing) {
			if (existing !== image) existing.close();
			this.ring.set(frame, image);
			return true;
		}
		const anchor = this.target ?? frame;
		while (this.ring.size >= this.capacity) {
			const victim = pickEvictFrame(this.ring.keys(), anchor, this.direction);
			if (victim === null) break;
			this.ring.get(victim)?.close();
			this.ring.delete(victim);
		}
		this.ring.set(frame, image);
		return true;
	}

	private handleOutput(image: VideoFrame) {
		if (this.disposed || !this.track || !this.index) {
			image.close();
			return;
		}
		const frame = image.timestamp;
		if (frame < 0 || frame >= this.track.frameCount) {
			image.close();
			return;
		}
		this.inDecoder.delete(frame);

		// Never refill the ring with late decoder outputs after cancel() / releaseFrames()
		// (e.g. once playback starts or the tab is backgrounded), while still keeping
		// in-flight lookahead frames if a user step just requested them.
		if (
			this.target === null &&
			(!this.jobActive || !this.jobIsLookahead || this.activeJobGen !== this.generation)
		) {
			image.close();
			return;
		}

		const frameGop = this.index.frameToGop[frame];
		if (
			this.jobActive &&
			this.jobGop >= 0 &&
			frameGop !== this.jobGop &&
			frameGop !== this.jobStartGop &&
			frameGop !== this.streamGop
		) {
			image.close();
			return;
		}

		const target = this.target;
		if (target !== null && frame === target) {
			this.jobEmittedTarget = true;
			this.storeFrame(frame, image);
			this.emitDraw(frame, image);
			return;
		}

		const currentLookahead =
			this.jobActive && this.jobIsLookahead && this.activeJobGen === this.generation;
		if (currentLookahead && frame === this.jobFrame) {
			this.jobEmittedTarget = true;
			this.storeFrame(frame, image);
			return;
		}

		const gop = this.index.gops[frameGop];
		const anchor = currentLookahead
			? this.jobFast
				? this.direction < 0
					? gop.maxFrame
					: gop.minFrame
				: this.jobFrame
			: (target ?? frame);
		const keep = shouldKeepDecoded(
			frame,
			anchor,
			gop.minFrame,
			gop.maxFrame,
			this.jobFast,
			this.capacity,
			this.direction
		);
		if (keep) {
			this.storeFrame(frame, image);
			if (
				!this.jobIsLookahead &&
				target !== null &&
				!this.ring.has(target) &&
				(this.jobFast || Math.abs(frame - target) > 2)
			) {
				this.emitDraw(frame, image);
			}
			return;
		}

		image.close();
	}

	/**
	 * Requests `frame` to be drawn via `onDraw`.
	 * Hits synchronously in <0.1 ms when already in the active ring; otherwise decodes
	 * on demand directly from the file.
	 */
	request(frame: number, within = Infinity) {
		if (this.disposed) return;
		if (!this.ready || !this.track || !this.index) {
			this.target = frame;
			return;
		}
		const clamped = Math.max(0, Math.min(this.track.frameCount - 1, frame));
		const now = performance.now();
		if (this.lastRequested >= 0 && clamped !== this.lastRequested) {
			this.direction = clamped > this.lastRequested ? 1 : -1;
			const dt = now - this.lastRequestAt;
			const delta = Math.abs(clamped - this.lastRequested);
			this.velocity = dt < 120 ? delta : 1;
		} else if (now - this.lastRequestAt >= 120) {
			this.velocity = 1;
		}
		this.lastRequested = clamped;
		this.lastRequestAt = now;
		this.target = clamped;
		clearTimeout(this.refineTimer);

		// 1. Instant synchronous hit in active playhead ring.
		const hit = this.ring.get(clamped);
		if (hit) {
			this.emitDraw(clamped, hit);
			this.maybeLookahead(clamped);
			return;
		}

		const fast = this.velocity > 2;
		const targetGopId = this.index.frameToGop[clamped];

		// 2. During fast scrubs, show a close neighbor immediately if available so the
		//    picture moves on this display refresh, then refine to exact once still.
		if (fast) {
			const nearest = nearestRingFrame(this.ring.keys(), clamped, within);
			if (nearest !== null) {
				const nearestFrame = this.ring.get(nearest)!;
				const advancesPicture = nearest !== this.lastDrawn;
				if (advancesPicture) this.emitDraw(nearest, nearestFrame);
				const closeEnough =
					Math.abs(nearest - clamped) <=
					(advancesPicture ? Math.max(2, Math.floor(this.velocity * 0.6)) : 1);
				if (closeEnough && this.index.frameToGop[nearest] === targetGopId) {
					this.refineTimer = setTimeout(() => {
						if (!this.disposed && this.target === clamped && !this.ring.has(clamped)) {
							this.velocity = 1;
							this.scheduleDecode(clamped, false);
						}
					}, REFINE_DELAY_MS);
					this.maybeLookahead(clamped);
					return;
				}
			}
		}

		// 3. Coalesce with an in-flight decode of the same GOP when the new target is
		//    still ahead of the sample cursor OR already sitting in the reorder buffer.
		const targetSample = this.index.frameToSample[clamped];
		const bufferedInOrder = this.inDecoder.has(clamped);
		if (
			this.jobActive &&
			!this.jobIsLookahead &&
			this.jobGop === targetGopId &&
			targetSample >= 0 &&
			(targetSample >= this.streamNextSample || bufferedInOrder)
		) {
			const gop = this.index.gops[targetGopId];
			this.jobTargetSample = Math.max(this.jobTargetSample, targetSample);
			const neededStop = Math.min(
				gop.end - 1,
				Math.max(targetSample, this.streamNextSample) + this.index.maxReorder + 1
			);
			if (neededStop > this.jobStopSample) this.jobStopSample = neededStop;
			this.jobFast = fast;
			this.jobEmittedTarget = false;
			return;
		}

		// 4. Start (or preempt into) decoding `clamped`.
		this.scheduleDecode(clamped, fast);
	}

	private scheduleDecode(frame: number, fast: boolean) {
		this.generation += 1;
		const gen = this.generation;
		if (this.jobActive) {
			this.pendingDecode = true;
			return;
		}
		void this.runJob(frame, fast, false, gen);
	}

	private maybeLookahead(anchorFrame: number) {
		if (this.disposed || this.jobActive || !this.track || !this.index) return;
		const gopId = this.index.frameToGop[anchorFrame];
		if (gopId < 0) return;

		if (this.direction > 0) {
			const nextFrame = anchorFrame + 1;
			if (
				nextFrame < this.track.frameCount &&
				!this.ring.has(nextFrame) &&
				this.index.frameToGop[nextFrame] === gopId &&
				this.streamGop === gopId &&
				this.streamNextSample <= this.index.frameToSample[nextFrame]
			) {
				const gen = ++this.generation;
				void this.runJob(nextFrame, false, true, gen);
			}
			return;
		}

		if (this.velocity > 2 && gopId > 0) {
			const prevGop = this.index.gops[gopId - 1];
			if (!this.gopHasRingFrame(prevGop)) {
				const gen = ++this.generation;
				void this.runJob(prevGop.maxFrame, true, true, gen);
				return;
			}
		}
		const lookFrame = anchorFrame - Math.min(4, Math.floor(this.capacity / 2));
		if (lookFrame >= 0 && !this.ring.has(lookFrame)) {
			const lookGopId = this.index.frameToGop[lookFrame];
			if (lookGopId >= 0 && this.velocity <= 2) {
				const gen = ++this.generation;
				void this.runJob(lookFrame, false, true, gen);
			}
		}
	}

	private gopHasRingFrame(gop: Gop): boolean {
		for (const frame of this.ring.keys()) {
			if (frame >= gop.minFrame && frame <= gop.maxFrame) return true;
		}
		return false;
	}

	private chunkTimestamp(sample: VideoSample, sampleIndex: number): number {
		return sample.frame >= 0 ? sample.frame : this.track!.frameCount + sampleIndex;
	}

	private isSkippedLeadingSample(sampleIndex: number, sample: VideoSample): boolean {
		if (this.streamRandomAccessGop < 0 || sample.key || sample.frame < 0 || !this.index) {
			return false;
		}
		const raGop = this.index.gops[this.streamRandomAccessGop];
		return (
			sampleIndex >= raGop.start &&
			sampleIndex < raGop.end &&
			raGop.keyFrame >= 0 &&
			sample.frame < raGop.keyFrame
		);
	}

	private async runJob(frame: number, fast: boolean, isLookahead: boolean, gen: number) {
		if (this.disposed || !this.track || !this.index) return;
		const targetSample = this.index.frameToSample[frame];
		const targetGopId = this.index.frameToGop[frame];
		if (targetSample < 0 || targetGopId < 0) return;

		const track = this.track;
		const index = this.index;
		const gop = index.gops[targetGopId];
		// Open-GOP leading pictures (e.g. HEVC RASL after a CRA keyframe) have presentation
		// time before the sync sample and depend on the preceding GOP's reference pictures.
		const isLeading = targetGopId > 0 && gop.keyFrame >= 0 && frame < gop.keyFrame;
		const startGopId = isLeading ? targetGopId - 1 : targetGopId;
		const startGop = index.gops[startGopId];

		this.activeJobGen = gen;
		this.jobActive = true;
		this.jobFrame = frame;
		this.jobStartGop = startGopId;
		this.jobGop = targetGopId;
		this.jobIsLookahead = isLookahead;
		this.jobFast = fast;
		const inReorderBuffer =
			this.inDecoder.has(frame) &&
			(this.streamGop === targetGopId || this.streamGop === startGopId) &&
			this.streamNextSample >= startGop.start;
		this.jobTargetSample = inReorderBuffer ? this.streamNextSample : targetSample;
		this.jobStopSample = Math.min(
			gop.end - 1,
			(inReorderBuffer ? this.streamNextSample : targetSample) + index.maxReorder + 1
		);
		this.jobEmittedTarget = false;
		this.pendingDecode = false;

		try {
			const decoder = this.ensureDecoder();
			const canContinue =
				!(isLeading && this.streamRandomAccessGop === targetGopId) &&
				(inReorderBuffer ||
					((this.streamGop === targetGopId || this.streamGop === startGopId) &&
						this.streamNextSample >= startGop.start &&
						this.streamNextSample <= targetSample));

			let startSample: number;
			if (canContinue) {
				startSample = this.streamNextSample;
			} else {
				const consecutiveForward =
					!isLeading &&
					this.streamGop === targetGopId - 1 &&
					this.streamNextSample === gop.start &&
					decoder.decodeQueueSize === 0;
				if (!consecutiveForward && this.streamGop !== -1) {
					decoder.reset();
					decoder.configure(this.configs[this.configIndex]);
					this.inDecoder.clear();
				}
				startSample = startGop.start;
				this.streamGop = startGopId;
				this.streamNextSample = startSample;
				this.streamRandomAccessGop = consecutiveForward ? -1 : startGopId;
			}

			const biasBackward = this.direction < 0;
			// Pre-buffer the GOP's byte span in a single async read so the sample loop runs
			// synchronously without yielding a microtask on every frame.
			const firstSample = track.samples[Math.min(startSample, gop.end - 1)];
			const lastSample = track.samples[Math.min(this.jobStopSample, gop.end - 1)];
			const minOff = Math.min(firstSample.offset, lastSample.offset);
			const maxEnd = Math.max(
				firstSample.offset + firstSample.size,
				lastSample.offset + lastSample.size
			);
			const buffered = await this.reader.ensureRange(minOff, maxEnd, biasBackward);
			if (!buffered || this.disposed || this.generation !== gen || decoder.state !== 'configured') {
				return;
			}

			let i = startSample;
			while (i <= this.jobStopSample) {
				if (this.disposed || this.generation !== gen) break;
				if (decoder.state !== 'configured') break;

				if (decoder.decodeQueueSize > this.queueLimit) {
					const drained = await waitForQueue(decoder, this.queueLimit);
					if (this.disposed || this.generation !== gen || decoder.state !== 'configured') {
						break;
					}
					if (!drained) {
						this.handleDecoderError();
						return;
					}
				}

				const sample = track.samples[i];
				// Skip undecodable open-GOP leading (RASL) frames in the GOP we random-accessed,
				// and ignore empty zero-size samples.
				if (sample.size <= 0 || this.isSkippedLeadingSample(i, sample)) {
					i += 1;
					this.streamNextSample = i;
					continue;
				}

				let data = this.reader.peek(sample.offset, sample.size);
				if (!data) {
					data = await this.reader.slice(sample.offset, sample.size, false);
					if (!data || this.disposed || this.generation !== gen || decoder.state !== 'configured') {
						break;
					}
				}

				const currentTarget = isLookahead ? frame : (this.target ?? frame);
				const isTargetSample = sample.frame === currentTarget;
				const beforeContiguousWindow =
					!this.jobFast && sample.frame >= 0 && sample.frame < currentTarget - this.capacity;
				const skipCandidate =
					!sample.key &&
					!isTargetSample &&
					i < this.jobTargetSample &&
					(this.jobFast || beforeContiguousWindow);

				if (
					skipCandidate &&
					isNonReferenceSample(track.codec, this.naluLenSize, data, this.temporalLayers)
				) {
					i += 1;
					this.streamNextSample = i;
					continue;
				}

				if (sample.frame >= 0) this.inDecoder.add(sample.frame);
				decoder.decode(
					new EncodedVideoChunk({
						type: sample.key ? 'key' : 'delta',
						timestamp: this.chunkTimestamp(sample, i),
						data
					})
				);
				if (i === gop.start) {
					this.streamGop = targetGopId;
					if (this.streamRandomAccessGop !== targetGopId) {
						this.streamRandomAccessGop = -1;
					}
				}
				i += 1;
				this.streamNextSample = i;
			}

			// If we finished feeding up to stopSample and still haven't seen the target frame
			// (e.g. near the end of a GOP with B-frame reordering), feed trailing samples or
			// next GOP keyframe / flush so the decoder emits it immediately.
			if (
				!this.disposed &&
				this.generation === gen &&
				decoder.state === 'configured' &&
				!this.jobEmittedTarget
			) {
				const wanted = isLookahead ? frame : this.target;
				if (wanted !== null && !this.ring.has(wanted)) {
					const drained = await waitForIdle(decoder);
					if (!drained && this.generation === gen) {
						this.handleDecoderError();
						return;
					}
				}
				if (
					!this.disposed &&
					this.generation === gen &&
					decoder.state === 'configured' &&
					wanted !== null &&
					!this.ring.has(wanted)
				) {
					while (
						i < gop.end &&
						!this.disposed &&
						this.generation === gen &&
						decoder.state === 'configured' &&
						!this.ring.has(wanted)
					) {
						if (decoder.decodeQueueSize > this.queueLimit) {
							const drained = await waitForQueue(decoder, this.queueLimit);
							if (this.disposed || this.generation !== gen || decoder.state !== 'configured') break;
							if (!drained) {
								this.handleDecoderError();
								return;
							}
						}
						const sample = track.samples[i];
						if (sample.size <= 0 || this.isSkippedLeadingSample(i, sample)) {
							i += 1;
							this.streamNextSample = i;
							continue;
						}
						const data =
							this.reader.peek(sample.offset, sample.size) ??
							(await this.reader.slice(sample.offset, sample.size, false));
						if (!data || this.disposed || this.generation !== gen || decoder.state !== 'configured')
							break;
						if (sample.frame >= 0) this.inDecoder.add(sample.frame);
						decoder.decode(
							new EncodedVideoChunk({
								type: sample.key ? 'key' : 'delta',
								timestamp: this.chunkTimestamp(sample, i),
								data
							})
						);
						i += 1;
						this.streamNextSample = i;
					}

					if (
						!this.disposed &&
						this.generation === gen &&
						decoder.state === 'configured' &&
						!this.ring.has(wanted)
					) {
						await waitForIdle(decoder);
					}
					if (
						!this.disposed &&
						this.generation === gen &&
						decoder.state === 'configured' &&
						!this.ring.has(wanted)
					) {
						if (targetGopId + 1 < index.gops.length) {
							const nextGop = index.gops[targetGopId + 1];
							const keySample = track.samples[nextGop.start];
							const keyData =
								keySample.size > 0
									? (this.reader.peek(keySample.offset, keySample.size) ??
										(await this.reader.slice(keySample.offset, keySample.size, false)))
									: null;
							if (
								keyData &&
								!this.disposed &&
								this.generation === gen &&
								decoder.state === 'configured'
							) {
								if (keySample.frame >= 0) this.inDecoder.add(keySample.frame);
								decoder.decode(
									new EncodedVideoChunk({
										type: 'key',
										timestamp: this.chunkTimestamp(keySample, nextGop.start),
										data: keyData
									})
								);
								this.streamGop = nextGop.id;
								this.streamNextSample = nextGop.start + 1;
								this.streamRandomAccessGop = -1;
								await waitForIdle(decoder);
							}
						}
						if (
							!this.disposed &&
							this.generation === gen &&
							decoder.state === 'configured' &&
							!this.ring.has(wanted)
						) {
							this.streamGop = -1;
							this.streamNextSample = -1;
							this.streamRandomAccessGop = -1;
							this.inDecoder.clear();
							await decoder.flush();
						}
					}
				}
			}
		} catch {
			if (!this.disposed && this.generation === gen) {
				this.handleDecoderError();
			}
		} finally {
			// Only the currently active job may clear `jobActive` (an older job interrupted
			// by error recovery must not clobber the replacement job's state).
			if (this.activeJobGen === gen) {
				this.jobActive = false;
				this.activeJobGen = -1;
				if (!this.disposed) {
					if (this.pendingDecode) {
						this.pendingDecode = false;
						if (this.target !== null && !this.ring.has(this.target)) {
							const nextFrame = this.target;
							const nextFast = this.velocity > 2;
							const nextGen = this.generation;
							void this.runJob(nextFrame, nextFast, false, nextGen);
						} else if (this.target !== null && this.ring.has(this.target)) {
							this.maybeLookahead(this.target);
						}
					} else if (!isLookahead && this.target !== null && this.ring.has(this.target)) {
						this.maybeLookahead(this.target);
					}
				}
			}
		}
	}

	/** Stops any pending draw once the native `<video>` has landed on the target frame. */
	cancel() {
		clearTimeout(this.refineTimer);
		this.target = null;
		this.pendingDecode = false;
		if (this.jobActive) {
			this.generation += 1;
		}
	}

	/**
	 * Immediately closes all held `VideoFrame`s (for playback or when the tab is hidden),
	 * dropping GPU memory to zero while keeping the parsed track ready for the next scrub.
	 */
	releaseFrames() {
		this.cancel();
		for (const frame of this.ring.values()) {
			frame.close();
		}
		this.ring.clear();
		this.reader.clear();
		this.lastDrawn = -1;
	}

	dispose() {
		if (this.disposed) return;
		this.disposed = true;
		this.releaseFrames();
		this.closeDecoder();
		if (this.onVisibilityChange && typeof document !== 'undefined') {
			document.removeEventListener('visibilitychange', this.onVisibilityChange);
			this.onVisibilityChange = null;
		}
	}
}
