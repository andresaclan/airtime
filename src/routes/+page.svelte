<script lang="ts">
	import VideoViewer from '$lib/components/VideoViewer.svelte';
	import VideoScrubber from '$lib/components/VideoScrubber.svelte';
	import VideoControls from '$lib/components/VideoControls.svelte';
	import JumpResults from '$lib/components/JumpResults.svelte';
	import JumpWorkspace from '$lib/components/JumpWorkspace.svelte';
	import { bestUnit, unpairedMarks, jumpUnits, unitAt, type JumpUnit } from '$lib/video/jumpUnits';
	import KeybindsDialog from '$lib/components/KeybindsDialog.svelte';
	import SessionsDialog from '$lib/components/SessionsDialog.svelte';
	import MarkingHint from '$lib/components/MarkingHint.svelte';
	import MarkButtons from '$lib/components/MarkButtons.svelte';
	import MarkGlyph from '$lib/components/MarkGlyph.svelte';
	import HomeHistory from '$lib/components/HomeHistory.svelte';
	import HoldCue, { type ScrubCue } from '$lib/components/HoldCue.svelte';
	import { onMount, tick } from 'svelte';
	import { MediaQuery } from 'svelte/reactivity';
	import { resolve } from '$app/paths';
	import { isApplePlatform } from '$lib/keybinds';
	import { parseVideoTiming, readMoov } from '$lib/video/frameRate';
	import { parseVideoTimingAndTrack, type VideoTrack } from '$lib/video/demux';
	import { FrameDecoder } from '$lib/video/frameDecoder';
	import { HOLD_MS, HOLD_SHOW_MS } from '$lib/video/fineScrub';
	import { formatFrameClock } from '$lib/video/timecode';
	import {
		clampFrame,
		frameAt,
		frameLabel,
		frameSeekTime,
		frameStartTime,
		type FrameTiming
	} from '$lib/video/frames';
	import { displayedFrame, settledDisplayedFrame } from '$lib/video/presentedFrame';
	import { seek } from '$lib/video/seek';
	import {
		isHintHidden,
		markAction,
		markStep,
		noteMeasuredJump,
		setHintHidden,
		stepLabel
	} from '$lib/video/guide';
	import {
		analyzeMarks,
		frameOf,
		moveMark,
		newId,
		placeMark,
		removeMark,
		sortMarks,
		type Mark,
		type MarkType
	} from '$lib/video/marks';
	import {
		DEFAULT_JUMP_TYPE,
		SCHEMA_VERSION,
		type FrameRateSource,
		type JumpType,
		type Session
	} from '$lib/session/schema';
	import { fingerprintFile } from '$lib/session/fingerprint';
	import {
		DraftWriter,
		makeDraft,
		pickRestore,
		readDraft,
		sessionSignature,
		waitingDrafts,
		type Draft
	} from '$lib/session/draft';
	import {
		deleteDraft,
		findSessionByFingerprint,
		getDraft,
		putDraft,
		readDraftRecords,
		readSessions,
		requestPersistentStorage,
		saveSession
	} from '$lib/session/store';
	import {
		backUp,
		backupStatus,
		importBackup,
		importFailure,
		importSummary,
		lastBackupAt,
		needsBackup,
		type BackupStatus
	} from '$lib/session/backup';

	let videoElement: HTMLVideoElement | null = $state(null);
	let videoSrc: string | null = $state(null);
	let videoFileName: string = $state('');
	let isPlaying = $state(false);
	let currentTime = $state(0);
	let duration = $state(0);
	let frameRate = $state(30);
	let sourceFrameRate: number | null = $state(null);
	// The time of every frame, read from the file. Frame math uses it whenever it's there,
	// so frames that aren't evenly spaced (variable frame rate) are still stepped one by one.
	let frameTimes: number[] | null = $state.raw(null);
	let editGap = $state(0);
	// The file's frame durations vary, so one fps value doesn't describe its frame times.
	let variableFrameRate = $state(false);
	let playbackFrameRate: number | null = $state(null);
	// False until the file has been checked for a frame rate.
	let sourceFrameRateChecked = $state(false);
	// False until the viewer has either measured a rate or given up.
	let frameRateSettled = $state(false);
	// Marks snap to frames, so a video can only be marked once its frame rate is read or
	// measured. `frameRate` keeps 30 until then purely so frame stepping still works.
	let frameRateKnown = $derived(Boolean(sourceFrameRate || playbackFrameRate));
	let frameRateFailed = $derived(frameRateSettled && sourceFrameRateChecked && !frameRateKnown);
	let playbackRate = $state(1);
	let volume = $state(1);
	let isMuted = $state(false);
	let fileInputRef: HTMLInputElement | null = $state(null);
	let isDragging = $state(false);
	let mediaError = $state(false);

	// Marks are kept in media-time order; each snapshot pushed to history makes
	// every edit (including Clear all) undoable.
	let marks: Mark[] = $state([]);
	let markHistory: Mark[][] = $state([]);
	let markFuture: Mark[][] = $state([]);
	// The session's results take the whole page; the video is hidden behind them.
	let resultsOpen = $state(false);
	let keybindsOpen = $state(false);
	let sessionsOpen = $state(false);
	let sessionsView: 'list' | 'trends' = $state('list');
	// The marking guide, folded away once the athlete has saved sessions.
	let guideOpen = $state(false);
	let backup: BackupStatus | null = $state(null);
	// Kept loaded so Back up now can open the share sheet without awaiting storage first.
	let savedSessions: Session[] | null = $state(null);
	let savedSessionsReadAt = '';
	// Whether storage has answered once, with sessions or without.
	let sessionsRead = $state(false);
	let reminderDismissed = $state(false);
	let showBackupReminder = $derived(needsBackup(backup) && !reminderDismissed);
	let isAppEmpty = $derived.by(() => savedSessions?.length === 0 && backup?.unreadable === 0);
	let importInput: HTMLInputElement | null = $state(null);
	let importMessage: { text: string; error?: boolean } | null = $state(null);

	// Saving is explicit (⌘S). The session is "dirty" whenever the marks or details
	// differ from what was last saved or restored for this video.
	let videoFile: File | null = $state.raw(null);
	let trackPromise: Promise<VideoTrack | null> | null = $state.raw(null);
	let fingerprintPromise: Promise<string> | null = null;
	let sessionId: string | null = $state(null);
	let sessionCreatedAt: string | null = null;
	let sessionTitle = $state('');
	let sessionNotes = $state('');
	let jumpType: JumpType | null = $state(DEFAULT_JUMP_TYPE);
	let sessionRecordedAt = $state('');
	let timeScale = $state(1);
	let savedSignature: string | null = $state(null);
	let isSaving = $state(false);
	let notice: string | null = $state(null);
	let noticeTimer: ReturnType<typeof setTimeout> | undefined;
	let defaultTitle = $derived(videoFileName.replace(/\.[^.]+$/, '') || 'Untitled');
	let signature = $derived(
		sessionSignature({
			marks,
			title: sessionTitle,
			notes: sessionNotes,
			jumpType,
			recordedAt: sessionRecordedAt,
			timeScale
		})
	);
	let isDirty = $derived(videoSrc !== null && signature !== savedSignature);

	// Unsaved work is kept as a draft (draft.ts) while it's dirty, so a reload doesn't lose
	// it: iOS Safari reloads a tab it killed for memory without the beforeunload prompt.
	// Set once this video's saved session and draft have been looked up, so the draft
	// isn't overwritten before it's read.
	let videoFingerprint: string | null = $state(null);
	// Whether this video has a draft in storage, so a clean video doesn't delete a draft
	// it never wrote (one from a newer version of Airtime, say).
	let draftStored = false;
	const drafts = new DraftWriter({ put: putDraft, delete: deleteDraft });
	// Unsaved work on other videos, offered back on the start screen.
	let pendingDrafts: Draft[] = $state([]);
	let frameRateSource: FrameRateSource = $derived(
		sourceFrameRate ? 'container' : 'playback-estimate'
	);

	let timing: FrameTiming = $derived({
		fps: frameRate,
		frameTimes: sourceFrameRate ? frameTimes : null,
		editGap
	});
	let playheadFrame = $derived(frameAt(currentTime, timing));
	let markFrames = $derived(marks.map((mark) => frameOf(mark.time, timing)));
	let analysis = $derived(analyzeMarks(marks, timing, timeScale, jumpType));
	let activeMark = $derived.by(() => {
		const idx = markFrames.indexOf(playheadFrame);
		return idx >= 0 ? marks[idx] : undefined;
	});
	let units = $derived(jumpUnits(marks, analysis));
	// The side panel shows the jump at the playhead, or the last one it passed.
	let activeJump = $derived(unitAt(units, playheadFrame, timing));

	$effect(() => {
		if ((resultsOpen || sessionsOpen || keybindsOpen) && isPlaying) videoElement?.pause();
	});

	// The Mark button names the step that belongs at the frame on screen (guide.ts), and
	// a one-line hint under the picture says which frame that is, until it retires.
	let hintHidden = $state(false);
	let markingStatus: 'detecting' | 'known' | 'failed' = $derived(
		frameRateKnown && !mediaError ? 'known' : frameRateFailed || mediaError ? 'failed' : 'detecting'
	);
	let nextAction = $derived(
		markingStatus === 'known' ? markAction(marks, playheadFrame, timing, jumpType) : null
	);
	let landingStep: 'landing' | 'plant' = $derived.by(() => {
		for (let i = markFrames.length - 1; i >= 0; i -= 1) {
			if (markFrames[i] < playheadFrame) {
				return marks[i].type === 'takeoff' ? 'landing' : 'plant';
			}
		}
		return 'plant';
	});
	let markButtons: ReturnType<typeof MarkButtons> | undefined = $state();

	// On a touchscreen the bar also marks: scrub to a frame, slide up above the bar to
	// fine-tune, and pause there. The pause sets what the Mark button names for that
	// frame. Pins drag and drop. The Mark buttons and the frame steppers stay for
	// marking frame by frame.
	const touchScreen = new MediaQuery('(pointer: coarse)');
	let scrubCue: ScrubCue | null = $state(null);
	let holdMark: MarkType | null = $derived(nextAction?.kind === 'add' ? nextAction.type : null);
	let holdLabel = $derived(
		nextAction?.kind === 'add' ? stepLabel(nextAction.step, jumpType).toLowerCase() : ''
	);

	/** What a mark is called on the timeline: its step, so a plant step isn't a "landing". */
	function markName(mark: Mark): string {
		return stepLabel(markStep(marks, mark), jumpType).toLowerCase();
	}

	function frameTaken(frame: number, except?: string): boolean {
		return marks.some((mark) => mark.id !== except && frameOf(mark.time, timing) === frame);
	}

	/** A pause on the bar sets what belongs there, and says what it set (a plant step, say). */
	function handleHold(frame: number): string | false {
		if (!frameRateKnown || mediaError || frameTaken(frame)) return false;
		const action = markAction(marks, frame, timing, jumpType);
		if (action.kind !== 'add') return false;
		commitMarks(placeMark(marks, action.type, frameStartTime(frame, timing), timing));
		return stepLabel(action.step, jumpType).toLowerCase();
	}

	function handleMoveMark(mark: Mark, frame: number): boolean {
		if (!frameRateKnown || frameTaken(frame, mark.id)) return false;
		commitMarks(moveMark(marks, mark.id, frameStartTime(frame, timing)));
		return true;
	}

	function setHint(hidden: boolean) {
		hintHidden = hidden;
		setHintHidden(hidden);
	}

	let saveShortcut = $state('⌘S');
	// Phones fold Open video, Sessions and Shortcuts into one menu.
	let menuOpen = $state(false);

	function menuAction(action: () => void) {
		menuOpen = false;
		action();
	}

	function handleWindowPointerDown(event: PointerEvent) {
		if (menuOpen && !(event.target as Element).closest?.('.header-menu, .header-more')) {
			menuOpen = false;
		}
	}

	// Zoom state
	let zoomLevel = $state(1);
	let activeVideoLoadId = $state(0);

	$effect(() => {
		const activeSrc = videoSrc;
		return () => {
			if (activeSrc) URL.revokeObjectURL(activeSrc);
		};
	});

	function handleFileSelect(event: Event) {
		const target = event.target as HTMLInputElement;
		const file = target.files?.[0];
		if (file) void loadVideoFile(file);
		target.value = '';
	}

	function isLikelyVideoFile(file: File): boolean {
		if (file.type.startsWith('video/')) return true;
		const lowerName = file.name.toLowerCase();
		return /\.(mp4|m4v|mov|webm|mkv|avi|wmv|flv|m4p|mpg|mpeg|3gp|ogv)$/.test(lowerName);
	}

	let requestId = 0;
	let reviewed = $state<Session | null>(null);
	let requestedTime: number | null = null;
	let seekAfterLoad = $state<number | null>(null);
	let fileProblem = $state('');
	let expectedSession: Session | null = $state(null);

	async function home(): Promise<boolean> {
		const request = ++requestId;
		if (isDirty) {
			const fingerprint = videoFingerprint ?? (await fingerprintPromise?.catch(() => null));
			if (request !== requestId) return false;
			if (fingerprint) videoFingerprint = fingerprint;
			syncDraft();
			await drafts.flush();
			const stored = fingerprint
				? readDraft(await getDraft(fingerprint).catch(() => undefined))
				: null;
			if (request !== requestId) return false;
			if (isDirty && (!stored || sessionSignature(stored.session) !== signature)) {
				if (!confirm('Your changes could not be kept as a draft. Leave without saving?'))
					return false;
			}
		}
		void refreshPendingDrafts();
		videoElement?.pause();
		activeVideoLoadId++;
		videoFingerprint = null;
		draftStored = false;
		videoSrc = null;
		videoFile = null;
		trackPromise = null;
		sessionId = null;
		reviewed = expectedSession = null;
		requestedTime = seekAfterLoad = null;
		fileProblem = '';
		resultsOpen = false;
		notice = null;
		void refreshBackup();
		return true;
	}

	function requestOriginal(session: Session, time: number | null = null) {
		expectedSession = session;
		requestedTime = time;
		fileInputRef?.click();
	}

	$effect(() => {
		if (
			seekAfterLoad !== null &&
			videoElement &&
			duration > 0 &&
			frameRateSettled &&
			sourceFrameRateChecked &&
			frameRateKnown
		) {
			const time = seekAfterLoad;
			seekAfterLoad = null;
			seekToMark(time);
		}
	});

	async function canOpenVideo(file: File) {
		const url = URL.createObjectURL(file);
		const probe = document.createElement('video');
		probe.muted = true;
		probe.playsInline = true;
		probe.hidden = true;
		document.body.append(probe);
		const playable = await new Promise<boolean>((resolve) => {
			const timer = setTimeout(() => resolve(false), 20000);
			const finish = (ok: boolean) => {
				clearTimeout(timer);
				resolve(ok);
			};
			probe.onloadedmetadata = () => finish(probe.videoWidth > 0 && probe.videoHeight > 0);
			probe.onerror = () => finish(false);
			probe.preload = 'metadata';
			probe.src = url;
		});
		probe.onloadedmetadata = probe.onerror = null;
		probe.remove();
		probe.removeAttribute('src');
		probe.load();
		URL.revokeObjectURL(url);
		return playable;
	}

	async function loadVideoFile(file: File) {
		const request = ++requestId;
		fileProblem = '';
		if (!isLikelyVideoFile(file)) {
			fileProblem = 'Choose a video file to continue.';
			return;
		}
		const expected = expectedSession;
		let matchedFingerprint: string | null = null;
		if (expected) {
			try {
				matchedFingerprint = await fingerprintFile(file);
				if (request !== requestId) return;
				if (matchedFingerprint !== expected.media.fingerprint) {
					fileProblem =
						'Different video selected. Choose the original file: ' + expected.media.fileName;
					return;
				}
			} catch {
				if (request === requestId) fileProblem = 'The video could not be read. Choose it again.';
				return;
			}
		}
		if (isDirty) {
			const playable = await canOpenVideo(file);
			if (request !== requestId) return;
			if (!playable) {
				fileProblem = 'Unable to play ' + file.name + '. The video may be unsupported or damaged.';
				return;
			}
		}
		if (isDirty && !confirm(`Discard unsaved changes to "${sessionTitle || defaultTitle}"?`)) {
			return;
		}
		if (videoFingerprint && draftStored) void drafts.set(videoFingerprint, null);
		videoFingerprint = null;
		draftStored = false;
		activeVideoLoadId += 1;
		const loadId = activeVideoLoadId;

		if (videoSrc) {
			videoElement?.pause();
		}

		reviewed = null;
		seekAfterLoad = requestedTime;
		requestedTime = null;
		videoSrc = URL.createObjectURL(file);
		videoFileName = file.name;
		isPlaying = false;
		mediaError = false;
		currentTime = 0;
		duration = 0;
		frameRate = 30;
		sourceFrameRate = null;
		frameTimes = null;
		editGap = 0;
		variableFrameRate = false;
		playbackFrameRate = null;
		sourceFrameRateChecked = false;
		frameRateSettled = false;

		marks = [];
		resultsOpen = false;
		markHistory = [];
		markFuture = [];
		zoomLevel = 1;

		videoFile = file;
		sessionId = null;
		sessionCreatedAt = null;
		sessionTitle = defaultTitle;
		sessionNotes = '';
		jumpType = DEFAULT_JUMP_TYPE;
		sessionRecordedAt = new Date(file.lastModified).toISOString();
		timeScale = 1;
		savedSignature = signature;
		fingerprintPromise = matchedFingerprint
			? Promise.resolve(matchedFingerprint)
			: fingerprintFile(file);
		void restoreSession(loadId, fingerprintPromise);
		expectedSession = null;

		// Read and parse `moov` once; only build the WebCodecs sample index when WebCodecs is supported.
		const decodeSupported = FrameDecoder.supported();
		const parsed = readMoov(file)
			.then((bytes) => {
				if (!bytes) return null;
				return decodeSupported
					? parseVideoTimingAndTrack(bytes)
					: { timing: parseVideoTiming(bytes), track: null };
			})
			.catch(() => null);
		trackPromise = decodeSupported ? parsed.then((res) => res?.track ?? null) : null;
		void parsed
			.then((res) => {
				if (loadId !== activeVideoLoadId) return;
				const detected = res?.timing ?? null;
				const detectedFps = detected?.fps ?? null;
				sourceFrameRate = detectedFps;
				frameTimes = detected?.frameTimes ?? null;
				editGap = detected?.editGap ?? 0;
				variableFrameRate = detected?.variableFrameRate ?? false;
				sourceFrameRateChecked = true;
				if (detectedFps) {
					frameRate = detectedFps;
				}
				if (variableFrameRate) showNotice(VARIABLE_FRAME_RATE);
			})
			.catch(() => {
				if (loadId !== activeVideoLoadId) return;
				sourceFrameRate = null;
				sourceFrameRateChecked = true;
			});
	}

	$effect(() => {
		if (isDirty && notice?.startsWith('Saved')) notice = null;
	});

	function showNotice(text: string) {
		notice = text;
		clearTimeout(noticeTimer);
		noticeTimer = setTimeout(() => (notice = null), 3500);
	}

	function formatSavedAt(iso: string): string {
		return new Date(iso).toLocaleString(undefined, {
			month: 'short',
			day: 'numeric',
			hour: 'numeric',
			minute: '2-digit'
		});
	}

	/** Puts a stored session's edited fields on screen, with a fresh undo history. */
	function applySession(session: Session) {
		sessionTitle = session.title;
		sessionNotes = session.notes;
		jumpType = session.jumpType;
		sessionRecordedAt = session.recordedAt;
		timeScale = session.timeScale;
		marks = sortMarks(session.marks);
		markHistory = [];
		markFuture = [];
	}

	const countMarks = (count: number) => `${count} mark${count === 1 ? '' : 's'}`;

	/**
	 * Restores the saved session for this file, and any unsaved draft on top of it, unless
	 * the user has already started editing.
	 */
	async function restoreSession(loadId: number, fingerprint: Promise<string>) {
		let resolved: string | null = null;
		try {
			resolved = await fingerprint;
			const [saved, draftRecord] = await Promise.all([
				findSessionByFingerprint(resolved),
				getDraft(resolved).catch(() => undefined)
			]);
			if (loadId !== activeVideoLoadId || isDirty) return;
			const restore = pickRestore(saved, readDraft(draftRecord));
			if (restore.staleDraft) void drafts.set(resolved, null);
			if (saved) {
				sessionId = saved.id;
				sessionCreatedAt = saved.createdAt;
				applySession(saved);
				savedSignature = signature;
			}
			if (restore.kind === 'draft') {
				const { draft } = restore;
				applySession(draft.session);
				if (!draft.isNew) {
					sessionId = draft.session.id;
					sessionCreatedAt = draft.session.createdAt;
					// Its saved session is gone, so all of it is unsaved (as after deleting it).
					if (!saved) savedSignature = null;
				}
				draftStored = true;
				showNotice(
					`Recovered ${countMarks(draft.session.marks.length)} you hadn't saved, from ` +
						`${formatSavedAt(draft.updatedAt)} — save to keep them`
				);
				return;
			}
			if (!saved) return;
			showNotice(
				`Restored ${countMarks(saved.marks.length)} · saved ${formatSavedAt(saved.updatedAt)}`
			);
		} catch {
			// No storage available (e.g. private browsing); the video still works unsaved.
		} finally {
			if (resolved && loadId === activeVideoLoadId) videoFingerprint = resolved;
		}
	}

	async function refreshBackup(): Promise<BackupStatus | null> {
		try {
			const readAt = new Date().toISOString();
			const stored = await readSessions();
			savedSessions = stored.sessions;
			savedSessionsReadAt = readAt;
			backup = backupStatus(stored.sessions, lastBackupAt(), {
				unreadable: stored.unreadableIds.length
			});
		} catch {
			savedSessions = null;
			backup = null;
		} finally {
			sessionsRead = true;
		}
		return backup;
	}

	async function handleBackUpNow() {
		if (!savedSessions) return;
		const outcome = await backUp(savedSessions, savedSessionsReadAt);
		if (outcome === 'cancelled') return;
		await refreshBackup();
		showNotice(outcome === 'shared' ? 'Backup shared' : 'Backup downloaded');
	}

	async function handleImport(event: Event) {
		const input = event.target as HTMLInputElement;
		const file = input.files?.[0];
		input.value = '';
		if (!file) return;
		importMessage = null;
		try {
			const result = await importBackup(file);
			importMessage = {
				text:
					importSummary(result) +
					(result.imported ? ' — open each video to bring back its marks.' : '')
			};
			await refreshBackup();
		} catch (error) {
			importMessage = { text: importFailure(error), error: true };
		}
	}

	function backupReminder(status: BackupStatus): string {
		if (status.unreadable > 0) return 'some sessions need a newer Airtime — reload to update';
		return `${status.notBackedUp} sessions not backed up — export from Sessions`;
	}

	onMount(() => {
		saveShortcut = isApplePlatform() ? '⌘S' : 'Ctrl S';
		hintHidden = isHintHidden();
		void refreshBackup();
	});

	let guideCard: HTMLElement | null = $state(null);

	async function toggleGuide() {
		guideOpen = !guideOpen;
		await tick();
		guideCard?.scrollIntoView({ block: 'nearest', behavior: 'smooth' });
	}

	function showSessions(view: 'list' | 'trends') {
		sessionsView = view;
		sessionsOpen = true;
	}

	function closeSessions() {
		sessionsOpen = false;
		void refreshBackup();
	}

	const VARIABLE_FRAME_RATE =
		"This video's frames aren't evenly spaced (variable frame rate). Stepping follows " +
		'its real frames, and timings use their actual times';

	const FRAME_RATE_FAILED =
		"This video can't be marked: its frame rate couldn't be read or measured";

	$effect(() => {
		if (frameRateFailed) showNotice(FRAME_RATE_FAILED);
	});

	/** Says why not when the frame rate isn't known yet, or never will be. */
	function canMark(): boolean {
		if (mediaError) return false;
		if (frameRateKnown) return true;
		showNotice(frameRateFailed ? FRAME_RATE_FAILED : 'Detecting the frame rate…');
		return false;
	}

	/** The session as saving now would write it. */
	function buildSession(file: File, fingerprint: string, now: string): Session {
		return {
			schemaVersion: SCHEMA_VERSION,
			id: sessionId ?? newId(),
			title: sessionTitle.trim() || defaultTitle,
			notes: sessionNotes,
			jumpType,
			createdAt: sessionCreatedAt ?? now,
			updatedAt: now,
			recordedAt: sessionRecordedAt,
			media: {
				fileName: file.name,
				mimeType: file.type,
				sizeBytes: file.size,
				lastModified: new Date(file.lastModified).toISOString(),
				durationSeconds: duration,
				width: videoElement?.videoWidth ?? 0,
				height: videoElement?.videoHeight ?? 0,
				fingerprint
			},
			frameRate: { value: frameRate, source: frameRateSource },
			timeScale,
			marks: $state.snapshot(marks)
		};
	}

	/**
	 * Keeps this video's draft in step with the screen: written while there's unsaved
	 * work, deleted once it's saved or undone back to the saved state.
	 */
	function syncDraft() {
		const fingerprint = videoFingerprint;
		if (!fingerprint || !videoFile) return;
		if (isDirty) {
			const now = new Date().toISOString();
			// The title as typed, so an emptied title doesn't come back as the default.
			const session = { ...buildSession(videoFile, fingerprint, now), title: sessionTitle };
			void drafts.set(fingerprint, makeDraft(session, sessionId === null, now));
			draftStored = true;
		} else if (draftStored) {
			void drafts.set(fingerprint, null);
			draftStored = false;
		}
	}

	// Every edit (a mark, undo, a typed note) writes the draft straight away: a tab killed
	// for memory gets no warning, so there's no later moment to rely on.
	$effect(syncDraft);

	onMount(() => {
		// Belt and braces: on the way out, write whatever the effect hasn't yet.
		const leaving = () => {
			if (document.visibilityState === 'hidden') syncDraft();
		};
		document.addEventListener('visibilitychange', leaving);
		window.addEventListener('pagehide', syncDraft);
		void refreshPendingDrafts();
		return () => {
			document.removeEventListener('visibilitychange', leaving);
			window.removeEventListener('pagehide', syncDraft);
		};
	});

	async function refreshPendingDrafts() {
		try {
			const records = await readDraftRecords();
			pendingDrafts = waitingDrafts(
				records.map(readDraft).filter((draft): draft is Draft => draft !== null)
			);
		} catch {
			pendingDrafts = [];
		}
	}

	async function discardPendingDraft(draft: Draft) {
		const count = countMarks(draft.session.marks.length);
		if (!confirm(`Discard ${count} you hadn't saved on ${draft.session.media.fileName}?`)) return;
		await drafts.set(draft.fingerprint, null);
		await refreshPendingDrafts();
	}

	async function save() {
		if (!videoFile || !fingerprintPromise || !isDirty || isSaving) return;
		if (!canMark()) return;
		const loadId = activeVideoLoadId;
		const savingSignature = signature;
		const now = new Date().toISOString();
		isSaving = true;
		try {
			const fingerprint = await fingerprintPromise;
			if (loadId !== activeVideoLoadId || savingSignature !== signature || !videoFile) return;
			const session = buildSession(videoFile, fingerprint, now);
			await saveSession(session);
			requestPersistentStorage();
			if (loadId !== activeVideoLoadId) return;
			sessionId = session.id;
			sessionCreatedAt = session.createdAt;
			savedSignature = savingSignature;
			const status = await refreshBackup();
			// While the reminder bar is up it already says this.
			if (loadId === activeVideoLoadId && !isDirty)
				showNotice(
					status?.due && !showBackupReminder ? `Saved · ${backupReminder(status)}` : 'Saved'
				);
		} catch {
			showNotice("Couldn't save — browser storage is unavailable");
		} finally {
			isSaving = false;
		}
	}

	function handleSessionDeleted(id: string) {
		if (id === reviewed?.id) void home();
		if (id !== sessionId) return;
		// The open session is gone from storage, so everything on screen is now unsaved.
		// Its ID is kept so saving again (or importing a backup) recreates the same session.
		savedSignature = null;
	}

	async function handleSessionOpen(session: Session) {
		closeSessions();
		if (videoSrc && session.id === sessionId) {
			showResults(true);
			return;
		}
		if (!(await home())) return;
		reviewed = session;
		applySession(session);
		frameRate = session.frameRate.value;
		frameTimes = null;
		sourceFrameRate = null;
		editGap = 0;
	}

	function handleSessionsImported() {
		if (videoSrc && fingerprintPromise && !isDirty) {
			void restoreSession(activeVideoLoadId, fingerprintPromise);
		}
	}

	function handleBeforeUnload(event: BeforeUnloadEvent) {
		if (isDirty) event.preventDefault();
	}

	function flightCount(list: Mark[]): number {
		return analyzeMarks(list, timing, timeScale, jumpType).intervals.filter(
			(i) => i.kind === 'flight'
		).length;
	}

	function commitMarks(next: Mark[]) {
		// Each newly measured jump counts towards retiring the marking hint.
		if (!hintHidden && flightCount(next) > flightCount(marks) && noteMeasuredJump()) {
			hintHidden = true;
		}
		markHistory = [...markHistory, marks];
		markFuture = [];
		marks = next;
	}

	/** Pauses on the frame on screen, so a mark never lands between frames. */
	async function frameToMark(): Promise<number | null> {
		if (!videoElement || !canMark()) return null;
		const loadId = activeVideoLoadId;
		if (!videoElement.paused) videoElement.pause();
		const frame = await settledDisplayedFrame(videoElement, timing);
		return loadId === activeVideoLoadId ? frame : null;
	}

	async function addMark(type: MarkType) {
		const frame = await frameToMark();
		if (frame === null) return;
		commitMarks(placeMark(marks, type, frameStartTime(frame, timing), timing));
	}

	/**
	 * The Mark button (or M): pauses on the frame on screen, then marks the step that
	 * belongs there, opens the editor of the mark on it, or offers the choice of type.
	 */
	async function pressMark(fromKey = false) {
		const frame = await frameToMark();
		if (frame === null) return;
		const action = markAction(marks, frame, timing, jumpType);
		if (action.kind === 'add') {
			commitMarks(placeMark(marks, action.type, frameStartTime(frame, timing), timing));
			return;
		}
		// Brings the playhead onto that frame, so the panel and the button agree on it.
		seekToFrame(frame);
		if (action.kind === 'on-frame') markButtons?.openEditor(fromKey);
		else markButtons?.openChoice(fromKey);
	}

	/** Results: back to the video on a jump's takeoff. */
	function openUnit(unit: JumpUnit) {
		showResults(false);
		const mark = unit.takeoff ?? unit.plant;
		if (mark) seekToMark(mark.time);
	}

	function openMark(mark: Mark) {
		showResults(false);
		seekToMark(mark.time);
	}

	function showResults(show = !resultsOpen) {
		if (show) videoElement?.pause();
		resultsOpen = show;
	}

	function nudgeMark(id: string, frames: number) {
		const mark = marks.find((candidate) => candidate.id === id);
		if (!mark || !canMark()) return;
		const frame = clampFrame(frameOf(mark.time, timing) + frames, duration, timing);
		if (frameTaken(frame, id)) return;
		commitMarks(moveMark(marks, id, frameStartTime(frame, timing)));
		seekToFrame(frame);
	}

	function deleteMark(id: string) {
		commitMarks(removeMark(marks, id));
	}

	function undoMarks() {
		const previous = markHistory.at(-1);
		if (!previous) return;
		markHistory = markHistory.slice(0, -1);
		markFuture = [...markFuture, marks];
		marks = previous;
	}

	function redoMarks() {
		const next = markFuture.at(-1);
		if (!next) return;
		markFuture = markFuture.slice(0, -1);
		markHistory = [...markHistory, marks];
		marks = next;
	}

	const PLAYBACK_RATES = [1, 0.5, 0.25];

	function cyclePlaybackRate() {
		const index = PLAYBACK_RATES.indexOf(playbackRate);
		playbackRate = PLAYBACK_RATES[(index + 1) % PLAYBACK_RATES.length];
	}

	/** Shows the frame by seeking to its middle (see frames.ts). */
	function seekToFrame(frame: number) {
		if (!videoElement) return;
		videoElement.pause();
		const time = frameSeekTime(clampFrame(frame, duration, timing), timing, duration);
		seek(videoElement, time, timing);
		currentTime = time;
	}

	/** Shows the frame a mark's stored time refers to. */
	function seekToMark(time: number) {
		seekToFrame(frameOf(time, timing));
	}

	function seekAdjacentMark(direction: 1 | -1) {
		const frame = videoElement
			? displayedFrame(videoElement, timing)
			: frameAt(currentTime, timing);
		const target =
			direction > 0
				? marks.find((mark) => frameOf(mark.time, timing) > frame)
				: marks.findLast((mark) => frameOf(mark.time, timing) < frame);
		if (target) seekToMark(target.time);
	}

	function handleMarkKeyDown(event: KeyboardEvent) {
		const target = event.target;
		if (menuOpen && event.key === 'Escape') {
			menuOpen = false;
			return;
		}
		if ((event.metaKey || event.ctrlKey) && !event.altKey && event.key.toLowerCase() === 's') {
			event.preventDefault();
			void save();
			return;
		}
		if (
			event.key === '?' &&
			!event.metaKey &&
			!event.ctrlKey &&
			!(target instanceof HTMLElement && target.closest('input, textarea, select'))
		) {
			event.preventDefault();
			keybindsOpen = true;
			return;
		}
		if (
			!videoSrc ||
			mediaError ||
			sessionsOpen ||
			keybindsOpen ||
			event.altKey ||
			(target instanceof HTMLElement &&
				(target.isContentEditable || target.closest('input, textarea, select')))
		) {
			return;
		}
		const key = event.key.toLowerCase();
		// Results has no video on screen: its keys go back to it, and nothing marks unseen.
		if (resultsOpen) {
			const plain = !event.metaKey && !event.ctrlKey;
			if (plain && (key === 'a' || key === 'escape') && !keybindsOpen && !sessionsOpen) {
				event.preventDefault();
				showResults(false);
			}
			return;
		}
		if ((event.metaKey || event.ctrlKey) && key === 'z') {
			event.preventDefault();
			if (event.shiftKey) redoMarks();
			else undoMarks();
			return;
		}
		if (event.ctrlKey && !event.metaKey && key === 'y') {
			event.preventDefault();
			redoMarks();
			return;
		}
		if (event.metaKey || event.ctrlKey) return;
		if (key === 'm' && !event.shiftKey) {
			event.preventDefault();
			void pressMark(true);
		} else if (key === 't' || key === 'l') {
			event.preventDefault();
			addMark(key === 't' ? 'takeoff' : 'landing');
		} else if ((key === 'backspace' || key === 'delete') && activeMark) {
			event.preventDefault();
			deleteMark(activeMark.id);
		} else if (key === '[' || key === ']') {
			event.preventDefault();
			seekAdjacentMark(key === ']' ? 1 : -1);
		} else if (key === 'a') {
			event.preventDefault();
			showResults();
		} else if (key === 'r') {
			event.preventDefault();
			cyclePlaybackRate();
		}
	}

	function handleDrop(event: DragEvent) {
		event.preventDefault();
		isDragging = false;
		if (keybindsOpen || sessionsOpen) return;

		const files = Array.from(event.dataTransfer?.files ?? []);
		const file = files.find((candidate) => isLikelyVideoFile(candidate));
		if (file) {
			void loadVideoFile(file);
		} else if (files.length) fileProblem = 'Choose a video file to continue.';
	}

	function handleDragOver(event: DragEvent) {
		event.preventDefault();
		if (event.dataTransfer) {
			event.dataTransfer.dropEffect = 'copy';
		}
		isDragging = true;
	}

	function handleDragEnter(event: DragEvent) {
		event.preventDefault();
		if ((event.dataTransfer?.types ?? []).includes('Files')) {
			isDragging = true;
		}
	}

	function handleDragLeave(event: DragEvent) {
		event.preventDefault();
		// A null relatedTarget means the drag left the window (or the browser doesn't report it).
		if (!event.relatedTarget) isDragging = false;
	}

	function handleMediaError() {
		mediaError = true;
		isPlaying = false;
	}

	function openFilePicker() {
		expectedSession = null;
		requestedTime = null;
		if (!fileInputRef) return;
		fileInputRef.click();
	}

	// With a timing table the end is one frame past the last one, so a clip that starts
	// late (an edit list) or drops frames still reads as its real length.
	function formatDuration(): string {
		const times = timing.frameTimes;
		if (!times?.length) return formatFrameClock(Math.round(duration * timing.fps), timing);
		return formatFrameClock(frameLabel(times.length - 1, timing) + 1, timing);
	}

	// The playhead's frame number counts from 1, the way people number frames.
	let playheadLabel = $derived(frameLabel(playheadFrame, timing));
</script>

<svelte:head>
	<title>{videoSrc || reviewed ? `${sessionTitle || defaultTitle} · Airtime` : 'Airtime'}</title>
</svelte:head>

<!-- Drag and drop is handled on the window so the app shell stays a plain, non-interactive element. -->
<svelte:window
	onkeydown={handleMarkKeyDown}
	onpointerdown={handleWindowPointerDown}
	onbeforeunload={handleBeforeUnload}
	ondragover={handleDragOver}
	ondrop={handleDrop}
	ondragenter={handleDragEnter}
	ondragleave={handleDragLeave}
/>

<KeybindsDialog
	isOpen={keybindsOpen}
	onClose={() => (keybindsOpen = false)}
	{hintHidden}
	onShowHint={() => {
		setHint(false);
		keybindsOpen = false;
	}}
/>
<SessionsDialog
	isOpen={sessionsOpen}
	bind:view={sessionsView}
	currentSessionId={sessionId}
	onClose={closeSessions}
	onDeleted={handleSessionDeleted}
	onImported={handleSessionsImported}
	onOpen={handleSessionOpen}
/>

<div class="app-shell flex h-dvh flex-col bg-[hsl(var(--at-bg))]">
	<header class="app-header">
		<div class="header-start">
			<a
				class="brand-mark"
				href={resolve('/')}
				onclick={(event) => {
					if (!event.metaKey && !event.ctrlKey && !event.shiftKey) {
						event.preventDefault();
						home();
					}
				}}
				aria-label="Airtime home"
			>
				<svg class="brand-logo" viewBox="0 0 24 24" fill="none" aria-hidden="true">
					<rect width="24" height="24" rx="7" fill="hsl(var(--at-surface-hover))" />
					<path
						d="M6 17.5C7.6 8.8 9.7 6.5 12 6.5s4.4 2.3 6 11"
						stroke="hsl(var(--at-fg) / 0.55)"
						stroke-width="1.6"
						stroke-linecap="round"
						stroke-dasharray="0.1 2.6"
					/>
					<circle cx="6" cy="17.5" r="2.2" fill="hsl(var(--at-takeoff))" />
					<circle cx="18" cy="17.5" r="2.2" fill="hsl(var(--at-landing))" />
				</svg>
				<span class="brand-name">Airtime</span>
			</a>
			{#if videoSrc}
				<div class="header-file" title={videoFileName}>
					<span class="header-file-name">{videoFileName}</span>
					{#if isDirty}
						<span class="header-status unsaved">Unsaved</span>
					{:else if sessionId}
						<span class="header-status"
							>Saved<span class="header-status-detail">to this browser</span></span
						>
					{/if}
				</div>
			{/if}
		</div>
		<div class="header-actions">
			<button
				class="btn btn-icon header-shortcuts header-wide"
				onclick={() => (keybindsOpen = true)}
				aria-label="Keyboard shortcuts"
				title="Keyboard shortcuts (?)"
			>
				<svg
					viewBox="0 0 24 24"
					fill="none"
					stroke="currentColor"
					stroke-width="1.8"
					stroke-linecap="round"
					stroke-linejoin="round"
					aria-hidden="true"
					><circle cx="12" cy="12" r="9" /><path
						d="M9.6 9.4a2.5 2.5 0 0 1 4.85.85c0 1.65-2.45 2.1-2.45 3.6M12 17h.01"
					/></svg
				>
			</button>
			<button
				class="btn header-wide header-sessions"
				onclick={() => (sessionsOpen = true)}
				aria-label="Sessions"
				title={backup?.due ? backupReminder(backup) : 'Saved sessions, export and import'}
			>
				<svg
					viewBox="0 0 24 24"
					fill="none"
					stroke="currentColor"
					stroke-width="1.7"
					stroke-linecap="round"
					stroke-linejoin="round"
					aria-hidden="true"
					><rect x="4" y="4" width="16" height="6" rx="1.8" /><rect
						x="4"
						y="14"
						width="16"
						height="6"
						rx="1.8"
					/><path d="M8 7h.01M8 17h.01" /></svg
				>Sessions{#if backup?.due}<span class="header-more-dot" aria-label="Backup recommended"
					></span>{/if}
			</button>
			{#if videoSrc}<span class="header-divider" aria-hidden="true"></span>{/if}
			<button
				onclick={openFilePicker}
				class="btn header-wide"
				class:header-open-empty={!videoSrc}
				aria-label={videoSrc ? 'Replace video' : 'Open video'}
				title={videoSrc ? 'Change video' : 'Open video'}
			>
				<svg
					viewBox="0 0 24 24"
					fill="none"
					stroke="currentColor"
					stroke-width="1.7"
					stroke-linecap="round"
					stroke-linejoin="round"
					aria-hidden="true"
					><path
						d="M3.5 7.5v9a2 2 0 0 0 2 2h13a2 2 0 0 0 2-2V9.5a2 2 0 0 0-2-2h-6l-2-2h-5a2 2 0 0 0-2 2z"
					/></svg
				>
				{videoSrc ? 'Replace video' : 'Open video'}</button
			>
			{#if videoSrc}
				<button
					class="btn {isDirty ? 'btn-primary' : 'btn-secondary'}"
					onclick={save}
					disabled={!isDirty || isSaving || mediaError}
					title="Save marks to this browser ({saveShortcut})"
				>
					Save{#if isDirty}<kbd class="btn-kbd">{saveShortcut}</kbd>{/if}
				</button>
			{/if}
			<button
				class="btn btn-icon header-more"
				onclick={() => (menuOpen = !menuOpen)}
				aria-label="More"
				aria-haspopup="menu"
				aria-expanded={menuOpen}
			>
				<svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"
					><circle cx="5.5" cy="12" r="1.6" /><circle cx="12" cy="12" r="1.6" /><circle
						cx="18.5"
						cy="12"
						r="1.6"
					/></svg
				>{#if backup?.due}<span class="header-more-dot" aria-label="Backup recommended"></span>{/if}
			</button>
			{#if menuOpen}
				<div class="header-menu" role="menu">
					<button role="menuitem" onclick={() => menuAction(openFilePicker)}
						>{videoSrc ? 'Change video' : 'Open video'}</button
					>
					{#if videoSrc && !resultsOpen && !mediaError && marks.length}
						<select
							aria-label="Go to mark"
							onchange={(e) => {
								const target = marks.find((mark) => mark.id === e.currentTarget.value);
								if (target) menuAction(() => seekToMark(target.time));
							}}
						>
							<option value="">Go to mark…</option>
							{#each marks as mark (mark.id)}<option value={mark.id}
									>{markName(mark)} · frame {frameLabel(frameOf(mark.time, timing), timing) +
										1}</option
								>{/each}
						</select>
					{/if}
					<button role="menuitem" onclick={() => menuAction(() => (sessionsOpen = true))}
						>Sessions{#if backup?.due}<span class="header-backup-dot"></span>{/if}</button
					>
					<button role="menuitem" onclick={() => menuAction(() => (keybindsOpen = true))}
						>Keyboard shortcuts</button
					>
				</div>
			{/if}
		</div>
		<div
			class="app-notice"
			class:visible={notice && !(isDirty && notice.startsWith('Saved'))}
			class:app-notice-low={resultsOpen}
			role="status"
		>
			{notice ?? ''}
		</div>
	</header>
	{#if showBackupReminder && backup}
		<section class="backup-reminder" aria-label="Backup reminder">
			<span class="backup-reminder-dot"></span>
			<span class="backup-reminder-text">
				{backup.notBackedUp} session{backup.notBackedUp === 1 ? '' : 's'} not backed up
			</span>
			<button class="btn btn-primary" onclick={handleBackUpNow}>Back up now</button>
			<button
				class="btn btn-icon"
				onclick={() => (reminderDismissed = true)}
				aria-label="Dismiss backup reminder"
				title="Hide until next visit"
			>
				<svg
					viewBox="0 0 24 24"
					fill="none"
					stroke="currentColor"
					stroke-width="2"
					aria-hidden="true"
				>
					<path d="M17 7 7 17M7 7l10 10" stroke-linecap="round" />
				</svg>
			</button>
		</section>
	{/if}
	{#if fileProblem}
		<div class="file-problem" role="alert">
			{fileProblem}
			<button class="link-btn" onclick={() => fileInputRef?.click()}>Choose video</button>
			<button
				class="link-btn"
				onclick={() => {
					fileProblem = '';
					expectedSession = null;
					requestedTime = null;
				}}>Dismiss</button
			>
		</div>
	{/if}
	<!-- Viewing stage -->
	<div
		class="viewer-stage relative flex min-h-0 flex-1 items-center justify-center overflow-hidden"
		class:overflow-y-auto={!videoSrc && !reviewed}
		class:has-video={videoSrc || reviewed}
	>
		{#if reviewed}
			<JumpResults
				{units}
				unpaired={unpairedMarks(marks, units)}
				best={units.filter((u) => u.flight).length > 1 ? bestUnit(units) : undefined}
				{timing}
				variableFrameRate={false}
				{jumpType}
				{timeScale}
				title={sessionTitle}
				titlePlaceholder={reviewed.media.fileName}
				notes={sessionNotes}
				recordedAt={sessionRecordedAt}
				originalName={reviewed.media.fileName}
				onBack={home}
				onOriginal={() => reviewed && requestOriginal(reviewed)}
				onOpenUnit={(_, unit) =>
					reviewed && requestOriginal(reviewed, unit.takeoff?.time ?? unit.plant?.time ?? null)}
				onOpenMark={(_, mark) => reviewed && requestOriginal(reviewed, mark.time)}
			/>
		{:else if !videoSrc}
			{#snippet pendingDraftList()}
				{#if pendingDrafts.length}
					<!-- Unsaved work a reload interrupted; reopening the video brings it back. -->
					<ul class="empty-drafts" aria-label="Unsaved marks">
						{#each pendingDrafts.slice(0, 3) as draft (draft.fingerprint)}
							<li class="empty-draft">
								<span class="empty-draft-dot" aria-hidden="true"></span>
								<span class="empty-draft-text">
									<strong>Draft · {draft.session.media.fileName}</strong>
									<span
										>{countMarks(draft.session.marks.length)} · {formatSavedAt(draft.updatedAt)}.
										Open this video again to pick up where you left off.</span
									>
								</span>
								<button class="link-btn" onclick={() => requestOriginal(draft.session)}
									>Resume</button
								>
								<button class="link-btn" onclick={() => discardPendingDraft(draft)}>Discard</button>
							</li>
						{/each}
					</ul>
				{/if}
			{/snippet}
			{#snippet openVideo()}
				<button onclick={openFilePicker} class="dropzone" class:dragging={isDragging}>
					<span class="dropzone-icon" aria-hidden="true">
						<svg
							viewBox="0 0 24 24"
							fill="none"
							stroke="currentColor"
							stroke-width="1.6"
							stroke-linecap="round"
							stroke-linejoin="round"
							><path d="M12 15V4m0 0L7.5 8.5M12 4l4.5 4.5" /><path
								d="M4 14.5v3A2.5 2.5 0 0 0 6.5 20h11a2.5 2.5 0 0 0 2.5-2.5v-3"
							/></svg
						>
					</span>
					<span class="dropzone-text">
						<span class="dropzone-title">{isDragging ? 'Drop to open' : 'Open a jump video'}</span>
						<span class="dropzone-sub"
							><span class="pointer-only">Drag a clip here, or browse your files</span><span
								class="touch-only">Choose a clip from your library or files</span
							></span
						>
					</span>
					<span class="btn btn-primary">Choose video</span>
				</button>
			{/snippet}
			{#snippet markingGuide()}
				<!-- An approach jump, as the three marks see it: the plant step and landing
			     are both touchdowns; the takeoff is the last frame a toe touches. -->
				<svg
					class="empty-diagram"
					viewBox="0 14 520 100"
					role="img"
					aria-label="An approach jump: run-up, plant step, takeoff, flight and landing. Contact runs from the plant step to takeoff; flight from takeoff to landing."
				>
					<path class="diagram-ground" d="M16 80H504" />
					<g class="diagram-runup">
						<circle cx="40" cy="80" r="2.5" />
						<circle cx="80" cy="80" r="2.5" />
						<circle cx="118" cy="80" r="2.5" />
						<text x="79" y="108">Run-up</text>
					</g>
					<path class="diagram-flight" d="M226 80C262 14 382 14 418 80" />
					<path class="diagram-span" d="M166 87v4h60v-4" />
					<text class="diagram-span-label" x="196" y="108">Contact</text>
					<text class="diagram-span-label" x="322" y="64">Flight</text>
					<g class="diagram-mark landing">
						<circle cx="166" cy="80" r="6" />
						<text x="166" y="64">1</text>
					</g>
					<g class="diagram-mark takeoff">
						<circle cx="226" cy="80" r="6" />
						<text x="226" y="64">2</text>
					</g>
					<g class="diagram-mark landing">
						<circle cx="418" cy="80" r="6" />
						<text x="418" y="64">3</text>
					</g>
				</svg>
				<ol class="empty-steps">
					<li>
						<span class="empty-step-num">1</span>
						<strong>Plant step</strong>
						<span class="empty-step-text">First frame your plant foot touches the ground.</span>
						<span class="empty-mark landing"><MarkGlyph type="landing" /></span>
					</li>
					<li>
						<span class="empty-step-num">2</span>
						<strong>Takeoff</strong>
						<span class="empty-step-text">Last frame a toe still touches the ground.</span>
						<span class="empty-mark takeoff"><MarkGlyph type="takeoff" /></span>
					</li>
					<li>
						<span class="empty-step-num">3</span>
						<strong>Landing</strong>
						<span class="empty-step-text">First frame your feet touch back down.</span>
						<span class="empty-mark landing"><MarkGlyph type="landing" /></span>
					</li>
				</ol>
				<p class="empty-result">
					Mark takeoff and landing for flight time. Add the plant step for contact time and reactive
					strength index (RSI).
				</p>
			{/snippet}
			{#snippet keptLocal()}
				<span>
					<svg
						viewBox="0 0 24 24"
						fill="none"
						stroke="currentColor"
						stroke-width="1.8"
						stroke-linecap="round"
						stroke-linejoin="round"
						aria-hidden="true"
						><rect x="5" y="11" width="14" height="9" rx="2" /><path
							d="M8 11V8a4 4 0 0 1 8 0v3"
						/></svg
					>
					Videos stay on your device
				</span>
			{/snippet}
			{#if !sessionsRead}
				<!-- Held until storage answers, so a returning athlete never sees the first-run card flash. -->
				<div class="empty"></div>
			{:else if savedSessions?.length}
				<!-- A returning athlete: the way in, then how their jumps are going. -->
				<div class="empty home">
					<h1 class="sr-only">Your jumps</h1>
					<div class="empty-card at-reveal">
						{@render pendingDraftList()}
						{@render openVideo()}
					</div>
					<div class="home-history at-reveal" style="--delay: 40ms">
						<HomeHistory
							sessions={savedSessions}
							onOpenSession={handleSessionOpen}
							onShowAll={showSessions}
						/>
					</div>
					<div class="empty-footer at-reveal" style="--delay: 80ms">
						{@render keptLocal()}
						<button class="link-btn" aria-expanded={guideOpen} onclick={toggleGuide}
							>{guideOpen ? 'Hide how marking works' : 'How marking works'}</button
						>
					</div>
					{#if guideOpen}
						<div class="empty-card home-guide" bind:this={guideCard}>
							{@render markingGuide()}
						</div>
					{/if}
					<p class="empty-import-message" class:error={importMessage?.error} role="status">
						{importMessage?.text ?? ''}
					</p>
				</div>
			{:else}
				<div class="empty">
					<div class="empty-card at-reveal">
						<div class="empty-head">
							<h1 class="empty-title">Time your jumps from video</h1>
							<p class="empty-lede">
								Open an approach jump and mark takeoff and landing to measure flight time.
							</p>
						</div>
						{@render pendingDraftList()}
						{@render openVideo()}
						{@render markingGuide()}
					</div>
					<div class="empty-footer at-reveal" style="--delay: 60ms">
						{@render keptLocal()}
						{#if isAppEmpty}
							<span class="empty-import">
								Have a backup? <button class="link-btn" onclick={() => importInput?.click()}
									>Import backup</button
								>
							</span>
						{/if}
					</div>
					<p class="empty-import-message" class:error={importMessage?.error} role="status">
						{importMessage?.text ?? ''}
					</p>
				</div>
			{/if}
		{:else if mediaError}
			<div class="viewer-overlay z-10">
				<span class="viewer-overlay-icon" aria-hidden="true">
					<svg
						viewBox="0 0 24 24"
						fill="none"
						stroke="currentColor"
						stroke-width="1.7"
						stroke-linecap="round"
						><circle cx="12" cy="12" r="9" /><path d="M12 7.5v5.5M12 16.5h.01" /></svg
					>
				</span>
				<p class="viewer-overlay-title">Unable to play this video</p>
				<p class="viewer-overlay-text">
					The file may be unsupported or damaged. <button class="link-btn" onclick={openFilePicker}
						>Choose another video</button
					>
				</p>
			</div>
		{:else}
			<JumpWorkspace
				{units}
				{marks}
				{timing}
				{variableFrameRate}
				results={resultsOpen}
				active={activeJump}
				onFrame={activeMark ?? null}
				{markName}
				bind:jumpType
				bind:timeScale
				bind:title={sessionTitle}
				titlePlaceholder={defaultTitle}
				bind:notes={sessionNotes}
				bind:recordedAt={sessionRecordedAt}
				canUndo={markHistory.length > 0}
				canRedo={markFuture.length > 0}
				onSeek={(mark) => seekToMark(mark.time)}
				onOpenUnit={openUnit}
				onOpenMark={openMark}
				onResults={showResults}
				nudgeBlocked={(mark, direction) => {
					const frame = frameOf(mark.time, timing) + direction;
					if (clampFrame(frame, duration, timing) !== frame) return 'End of the video';
					return frameTaken(frame, mark.id) ? 'A mark already occupies this frame' : '';
				}}
				onNudge={nudgeMark}
				onUndo={undoMarks}
				onRedo={redoMarks}
				onRemove={deleteMark}
			>
				{#snippet stage()}
					{#key videoSrc}
						<VideoViewer
							bind:videoElement
							{videoSrc}
							{videoFile}
							{trackPromise}
							bind:isPlaying
							bind:currentTime
							bind:duration
							{sourceFrameRate}
							sourceTimingChecked={sourceFrameRateChecked}
							frameTimes={timing.frameTimes}
							{editGap}
							bind:frameRate
							bind:playbackFrameRate
							bind:volume
							bind:isMuted
							bind:zoomLevel
							{playbackRate}
							onFrameRateDetected={() => (frameRateSettled = true)}
							onError={handleMediaError}
						>
							{#snippet overlay()}
								<HoldCue cue={scrubCue} fillMs={HOLD_MS - HOLD_SHOW_MS} />
							{/snippet}
						</VideoViewer>
					{/key}

					{#if isDragging}
						<div class="viewer-overlay drop z-20">
							<span class="viewer-overlay-icon" aria-hidden="true">
								<svg
									viewBox="0 0 24 24"
									fill="none"
									stroke="currentColor"
									stroke-width="1.6"
									stroke-linecap="round"
									stroke-linejoin="round"
									><path d="M12 15V4m0 0L7.5 8.5M12 4l4.5 4.5" /><path
										d="M4 14.5v3A2.5 2.5 0 0 0 6.5 20h11a2.5 2.5 0 0 0 2.5-2.5v-3"
									/></svg
								>
							</span>
							<p class="viewer-overlay-title">Drop to replace video</p>
						</div>
					{/if}
				{/snippet}

				{#snippet hint()}
					{#if !mediaError}
						<MarkingHint
							action={nextAction}
							frameRate={markingStatus}
							{jumpType}
							hidden={hintHidden}
							onHide={() => setHint(true)}
						/>
					{/if}
				{/snippet}

				{#snippet scrubber()}
					<VideoScrubber
						{currentTime}
						{duration}
						{timing}
						{videoElement}
						{marks}
						intervals={analysis.intervals}
						activeMarkId={activeMark?.id ?? null}
						{markName}
						shapedPins
						fineTouch={touchScreen.current}
						holdMark={touchScreen.current ? holdMark : null}
						{holdLabel}
						onHold={handleHold}
						onMoveMark={handleMoveMark}
						bind:cue={scrubCue}
					/>
				{/snippet}

				{#snippet readout()}
					<div class="time-readout">
						<span class="time-current">{formatFrameClock(playheadLabel, timing)}</span>
						<span class="time-separator">/</span>
						<span class="time-duration">{formatDuration()}</span>
						<span class="time-frame">frame {playheadLabel + 1}</span>
						{#if !mediaError}<span
								class="time-fps"
								class:clean={sourceFrameRate && !variableFrameRate}
								><span class="fps-dot" class:uncertain={!sourceFrameRate}
								></span>{#if sourceFrameRate && variableFrameRate}
									<span title={VARIABLE_FRAME_RATE}>{sourceFrameRate} fps · variable</span>
								{:else if sourceFrameRate}
									{sourceFrameRate} fps
								{:else if playbackFrameRate}
									<span title="Couldn't read the frame rate from the file; estimated from playback">
										~{playbackFrameRate} fps · estimated
									</span>
								{:else if frameRateFailed}
									<span title={FRAME_RATE_FAILED}>Frame rate unknown</span>
								{:else}
									Detecting fps…
								{/if}</span
							>{/if}
					</div>
				{/snippet}

				{#snippet controls()}
					{#if !mediaError}<VideoControls
							{isPlaying}
							{currentTime}
							{duration}
							{timing}
							{videoElement}
							bind:volume
							bind:isMuted
							{playbackRate}
							shortcuts={!resultsOpen && !sessionsOpen && !keybindsOpen && !mediaError}
							onCyclePlaybackRate={cyclePlaybackRate}
						/>{/if}
				{/snippet}

				{#snippet mark()}
					<MarkButtons
						bind:this={markButtons}
						{landingStep}
						action={nextAction}
						frameRate={markingStatus}
						{jumpType}
						onPress={() => pressMark()}
						onMark={addMark}
						onNudge={nudgeMark}
						onRemove={deleteMark}
					/>
				{/snippet}
			</JumpWorkspace>
		{/if}
	</div>

	<!-- Hidden file input -->
	<input
		id="video-file-input"
		bind:this={fileInputRef}
		type="file"
		accept="video/*"
		onchange={handleFileSelect}
		oncancel={() => {
			expectedSession = null;
			requestedTime = null;
		}}
		class="sr-only"
	/>
	<input
		bind:this={importInput}
		type="file"
		accept="application/json,.json"
		onchange={handleImport}
		class="sr-only"
	/>
</div>
