import { frameAt, frameOfPresentedTime, frameSeekTime, type FrameTiming } from './frames';
import { isProbing, SEEK_EVENT, seek, seekPending, setProbing, targetTime } from './seek';
import { clearPresentedTime, lastPresentedTime, setPresentedTime } from './presentationState';
import { mediaTime as canonicalTime, nativeTime, observeMediaTimeline } from './mediaTime';

/**
 * Which frame is actually on screen. `currentTime` only says where the playhead
 * is: after pausing it can sit anywhere in a frame, and Chromium may present one
 * more frame after it stops. `requestVideoFrameCallback` reports the media time
 * of each frame as it is presented, so where it's supported that is the truth.
 */

type FrameCallbackVideo = HTMLVideoElement & {
	requestVideoFrameCallback(
		callback: (now: DOMHighResTimeStamp, metadata: VideoFrameCallbackMetadata) => void
	): number;
	cancelVideoFrameCallback(handle: number): void;
};

/** `performance.now()` when the last frame was presented. */
const presentedAt = new WeakMap<HTMLVideoElement, number>();

/** How long without a new frame before the picture counts as settled. */
const QUIET_MS = 60;
const MAX_SETTLE_MS = 300;
/** How long a corrected frame has to replace a different one presented over it. */
const REPAINT_MS = 150;
/** Videos waiting to repaint, whose picture is about to change. */
const repainting = new WeakSet<HTMLVideoElement>();

function supportsFrameCallbacks(video: HTMLVideoElement): video is FrameCallbackVideo {
	return 'requestVideoFrameCallback' in video;
}

/**
 * The frame on screen, falling back to the playhead where the browser can't say.
 * While a seek is landing that's its target, which the scrub preview already shows.
 */
export function displayedFrame(video: HTMLVideoElement, timing: FrameTiming): number {
	const mediaTime = lastPresentedTime(video);
	if (video.paused && !video.seeking && !seekPending(video) && mediaTime != null) {
		return frameOfPresentedTime(mediaTime, timing);
	}
	return frameAt(targetTime(video), timing);
}

/**
 * The frame on screen once it has stopped changing. Chromium can present one more
 * frame after `pause()`, so while frames are still arriving this waits until none
 * has for a moment.
 */
export async function settledDisplayedFrame(
	video: HTMLVideoElement,
	timing: FrameTiming
): Promise<number> {
	const start = performance.now();
	// The cap never cuts a repaint short: until then the picture is known to be wrong.
	while (repainting.has(video) || performance.now() - start < MAX_SETTLE_MS) {
		const quietFor = performance.now() - (presentedAt.get(video) ?? -Infinity);
		if (quietFor >= QUIET_MS && !repainting.has(video)) break;
		await new Promise((resolve) =>
			setTimeout(resolve, Math.max(QUIET_MS - quietFor, QUIET_MS / 4))
		);
	}
	return displayedFrame(video, timing);
}

/**
 * Records each presented frame and, whenever the video is paused, moves the
 * playhead to the middle of the frame on screen if it points at another one
 * (after pausing playback, or a seek past the last real frame). Returns a cleanup.
 *
 * It corrects at most once per seek or pause of its own: if the browser won't
 * land on that frame either (say, a duration that cuts it off), it gives up
 * rather than seeking forever.
 */
export function trackPresentedFrames(
	video: HTMLVideoElement,
	getTiming: () => FrameTiming | null
): () => void {
	if (!supportsFrameCallbacks(video)) return () => {};

	// True from our own correcting seek until the next seek or play that isn't ours.
	let corrected = false;
	let correcting = false;
	// `seeked` can precede presentation. WebKit can then deliver a callback from
	// an older seek even after the newer picture appeared. While paused, only a
	// new request can change which frame the user asked to see.
	let requestedTime: number | null = null;
	const onRequest = () => {
		endCorrection();
		corrected = false;
		requestedTime = video.paused ? targetTime(video) : null;
		setPresentedTime(video, null);
	};
	// WebKit (iPhones especially) can present a paused seek's frame only once the next
	// seek has landed, as if it answered that one. Such a late frame isn't what's on
	// screen for this seek: trusting it pulled the playhead back on every step.
	let seekTime: number | null = null;
	let previousSeekTime: number | null = null;
	const isLate = (mediaTime: number) => {
		const timing = getTiming();
		if (!video.paused || seekTime === null || previousSeekTime === null) return false;
		if (!timing || !(timing.fps > 0)) return false;
		const frame = frameOfPresentedTime(mediaTime, timing);
		return frame === frameAt(previousSeekTime, timing) && frame !== frameAt(seekTime, timing);
	};
	// WebKit can also present the later frame after a pause over our correcting seek,
	// before or after it lands, and leave it there. When a different frame was the
	// last one presented, `seek` paints ours again.
	let correction: { time: number; timing: FrameTiming; picture: number | null } | null = null;
	let repaintTimer: ReturnType<typeof setTimeout> | undefined;
	const endCorrection = () => {
		correction = null;
		clearTimeout(repaintTimer);
		repainting.delete(video);
	};
	const repaintLater = () => {
		clearTimeout(repaintTimer);
		repainting.delete(video);
		if (correction?.picture == null) return;
		repainting.add(video);
		repaintTimer = setTimeout(repaint, REPAINT_MS);
	};
	const repaint = () => {
		repainting.delete(video);
		// Still landing: `seeked` starts the wait again.
		if (correction?.picture == null || !video.paused || video.seeking || seekPending(video)) return;
		const { time, timing, picture } = correction;
		endCorrection();
		setPresentedTime(video, picture);
		const probe = isProbing(video);
		seek(video, time, timing);
		if (probe) setProbing(video, true);
		corrected = true;
	};
	const reconcile = () => {
		const timing = getTiming();
		const mediaTime = lastPresentedTime(video);
		if (corrected || !video.paused || video.seeking || seekPending(video) || mediaTime == null)
			return;
		if (!timing || !(timing.fps > 0)) return;
		const frame = frameOfPresentedTime(mediaTime, timing);
		if (frameAt(canonicalTime(video), timing) !== frame) {
			correcting = true;
			const target = frameSeekTime(frame, timing, canonicalTime(video, video.duration));
			correction = { time: target, timing, picture: null };
			video.currentTime = nativeTime(video, target);
		}
	};
	const onSeeking = () => {
		previousSeekTime = seekTime;
		seekTime = canonicalTime(video);
		setPresentedTime(video, null);
		// Our own repainting seeks (pending until they land) don't earn another correction.
		if (!seekPending(video)) corrected = correcting;
		if (!correcting) endCorrection();
		correcting = false;
	};
	const onPlay = () => {
		// A throttled compositor may not report a new frame before pause. The
		// picture from before playback must never rewind that pause.
		setPresentedTime(video, null);
		presentedAt.delete(video);
		endCorrection();
		corrected = false;
		requestedTime = null;
		seekTime = previousSeekTime = null;
	};
	const onFrame = (_now: DOMHighResTimeStamp, metadata: VideoFrameCallbackMetadata) => {
		handle = video.requestVideoFrameCallback(onFrame);
		const timing = getTiming();
		if (timing) observeMediaTimeline(video, metadata.mediaTime, timing);
		const time = canonicalTime(video, metadata.mediaTime);
		if (isLate(time)) return;
		if (correction && timing) {
			const shown = frameOfPresentedTime(time, timing);
			correction.picture = shown === frameAt(correction.time, correction.timing) ? null : time;
			repaintLater();
		}
		presentedAt.set(video, performance.now());
		if (requestedTime !== null && timing) {
			if (time < (timing.frameTimes?.[0] ?? 0) - 1e-5) return;
			if (frameOfPresentedTime(time, timing) !== frameAt(requestedTime, timing)) return;
		}
		previousSeekTime = null;
		setPresentedTime(video, time);
		reconcile();
	};
	const forget = () => {
		endCorrection();
		seekTime = previousSeekTime = null;
		requestedTime = null;
		setPresentedTime(video, null);
	};

	let handle = video.requestVideoFrameCallback(onFrame);
	video.addEventListener('seeking', onSeeking);
	video.addEventListener(SEEK_EVENT, onRequest);
	video.addEventListener('emptied', forget);
	video.addEventListener('play', onPlay);
	video.addEventListener('pause', reconcile);
	video.addEventListener('seeked', repaintLater);
	return () => {
		video.cancelVideoFrameCallback(handle);
		video.removeEventListener('seeking', onSeeking);
		video.removeEventListener(SEEK_EVENT, onRequest);
		video.removeEventListener('emptied', forget);
		video.removeEventListener('play', onPlay);
		video.removeEventListener('pause', reconcile);
		video.removeEventListener('seeked', repaintLater);
		endCorrection();
		clearPresentedTime(video);
		presentedAt.delete(video);
	};
}
