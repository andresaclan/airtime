import Foundation

/// Compressed video sample index and GOP lookup tables parsed directly from an MP4/M4V/MOV
/// `moov` box. Used by the on-demand VideoToolbox decoder (`FrameDecoder`) to seek and decode
/// frames directly from the file without pre-building a scrub cache.

public enum VideoCodecKind: Equatable, Sendable {
	case avc
	case hevc
	case other
}

public struct VideoSample: Equatable, Sendable {
	/// Byte offset of the compressed sample in the file.
	public var offset: UInt64
	public var size: Int
	/// Sync sample (keyframe): decoding can start here.
	public var key: Bool
	/// Composition (presentation) time in media ticks.
	public var cts: Double
	/// Presented frame index in `Timing.frameTimes`, or -1 for decode-only pre-roll/trimmed samples.
	public var frame: Int

	public init(offset: UInt64, size: Int, key: Bool, cts: Double, frame: Int) {
		self.offset = offset
		self.size = size
		self.key = key
		self.cts = cts
		self.frame = frame
	}
}

public struct VideoGop: Equatable, Sendable {
	public var id: Int
	/// Decode-order index of the sync (keyframe) sample.
	public var start: Int
	/// Exclusive decode-order end index.
	public var end: Int
	/// Presented frame index of the sync sample (`start`), or -1 if decode-only pre-roll.
	public var keyFrame: Int
	/// Lowest presented frame index in this GOP, or -1 if none.
	public var minFrame: Int
	/// Highest presented frame index in this GOP, or -1 if none.
	public var maxFrame: Int
}

public struct VideoTrackIndex: Sendable {
	public var codecKind: VideoCodecKind
	public var nalLengthSize: Int
	/// Number of HEVC temporal layers from `hvcC` (0 if unknown, 1 for AVC/other).
	public var numTemporalLayers: Int
	public var timescale: Double
	public var samples: [VideoSample]
	public var frameCount: Int
	public var gops: [VideoGop]
	/// Presented frame index -> decode-order sample index (-1 if absent).
	public var frameToSample: [Int]
	/// Presented frame index -> GOP id (-1 if absent).
	public var frameToGop: [Int]

	public static func build(
		codecKind: VideoCodecKind,
		nalLengthSize: Int,
		numTemporalLayers: Int = 1,
		timescale: Double,
		samples: [VideoSample],
		frameCount: Int
	) -> VideoTrackIndex {
		var gops: [VideoGop] = []
		var frameToSample = [Int](repeating: -1, count: frameCount)
		var frameToGop = [Int](repeating: -1, count: frameCount)

		for (i, sample) in samples.enumerated() {
			if sample.key || gops.isEmpty {
				gops.append(VideoGop(
					id: gops.count,
					start: i,
					end: i + 1,
					keyFrame: sample.frame,
					minFrame: -1,
					maxFrame: -1
				))
			}
			let g = gops.count - 1
			gops[g].end = i + 1
			if sample.frame >= 0 && sample.frame < frameCount {
				frameToSample[sample.frame] = i
				frameToGop[sample.frame] = g
				if gops[g].minFrame == -1 || sample.frame < gops[g].minFrame { gops[g].minFrame = sample.frame }
				if sample.frame > gops[g].maxFrame { gops[g].maxFrame = sample.frame }
			}
		}

		return VideoTrackIndex(
			codecKind: codecKind,
			nalLengthSize: nalLengthSize,
			numTemporalLayers: numTemporalLayers,
			timescale: timescale,
			samples: samples,
			frameCount: frameCount,
			gops: gops,
			frameToSample: frameToSample,
			frameToGop: frameToGop
		)
	}

	/// Parses both timing and video track index from `moov` in a single pass, computing
	/// composition times once instead of three times.
	public static func parseTimingAndTrack(moov bytes: [UInt8]) -> (timing: VideoTiming, index: VideoTrackIndex?)? {
		guard let tables = VideoTiming.sampleTables(bytes) else { return nil }
		let cts = VideoTiming.compositionTimes(tables)
		let (times, ticks, gap) = VideoTiming.presentedFramesAndTicks(tables, precomputedCts: cts)
		guard let analysis = VideoTiming.analyze(times, timescale: tables.timescale) else { return nil }
		let timing = VideoTiming(analysis: analysis, editGap: gap, frameTimes: times, timescale: tables.timescale)
		let index = parse(moov: bytes, tables: tables, precomputedCts: cts, presentedTicks: ticks)
		return (timing, index)
	}

	/// Parses the first video track's sample table and GOP index from a `moov` box.
	public static func parse(
		moov bytes: [UInt8],
		tables preTables: SampleTables? = nil,
		precomputedCts: [Double]? = nil,
		presentedTicks preTicks: [Double]? = nil
	) -> VideoTrackIndex? {
		guard let tables = preTables ?? VideoTiming.sampleTables(bytes) else { return nil }
		let r = BoxReader(bytes: bytes)
		guard let moov = r.boxes(0, bytes.count).first(where: { $0.type == "moov" }) else { return nil }
		if r.child(moov, "mvex") != nil { return nil }

		for trak in r.children(moov) where trak.type == "trak" {
			let mdia = r.child(trak, "mdia")
			guard let hdlr = r.child(mdia, "hdlr"), r.type(hdlr.start + hdlr.headerSize + 8) == "vide" else { continue }
			let stbl = r.child(r.child(mdia, "minf"), "stbl")
			guard let stsd = r.child(stbl, "stsd"),
				let stsz = r.child(stbl, "stsz"),
				let stsc = r.child(stbl, "stsc"),
				let stco = r.child(stbl, "stco") ?? r.child(stbl, "co64")
			else { return nil }

			let (codecKind, nalLen, temporalLayers) = parseCodecInfo(r, stsd: stsd)
			guard let sizes = parseStsz(r, stsz: stsz), !sizes.isEmpty else { return nil }
			guard let stscEntries = r.entries(stsc, size: { _ in 12 }, read: { o, _ -> (Int, Int)? in
				guard let first = r.u32(o), let per = r.u32(o + 4) else { return nil }
				return (Int(first), Int(per))
			}) else { return nil }

			let wide = r.type(stco.start + 4) == "co64"
			guard let chunkOffsets = r.entries(stco, size: { _ in wide ? 8 : 4 }, read: { o, _ -> UInt64? in
				wide ? r.u64(o) : r.u32(o).map(UInt64.init)
			}) else { return nil }

			guard let offsets = computeSampleOffsets(chunkOffsets: chunkOffsets, stsc: stscEntries, sizes: sizes) else { return nil }

			let syncSet: Set<Int>? = r.child(stbl, "stss").flatMap { box in
				r.entries(box, size: { _ in 4 }, read: { o, _ in r.u32(o).map(Int.init) }).map(Set.init)
			}

			let cts = precomputedCts ?? VideoTiming.compositionTimes(tables)
			guard cts.count == sizes.count else { return nil }
			let presentedTicks = preTicks ?? VideoTiming.presentedFramesAndTicks(tables, precomputedCts: cts).ticks
			var frameOfTicks: [Double: Int] = [:]
			frameOfTicks.reserveCapacity(presentedTicks.count)
			for (idx, tick) in presentedTicks.enumerated() {
				if frameOfTicks[tick] == nil { frameOfTicks[tick] = idx }
			}

			var samples: [VideoSample] = []
			samples.reserveCapacity(sizes.count)
			for i in 0..<sizes.count {
				samples.append(VideoSample(
					offset: offsets[i],
					size: sizes[i],
					key: syncSet?.contains(i + 1) ?? true,
					cts: cts[i],
					frame: frameOfTicks[cts[i]] ?? -1
				))
			}

			return build(
				codecKind: codecKind,
				nalLengthSize: nalLen,
				numTemporalLayers: temporalLayers,
				timescale: tables.timescale,
				samples: samples,
				frameCount: presentedTicks.count
			)
		}
		return nil
	}

	/// True when every VCL NALU in a compressed H.264/HEVC sample is strictly non-reference
	/// (never referenced by any other frame in the GOP). Skipping these when chasing across a GOP
	/// cuts decode work by up to 2× with zero decode corruption.
	public static func isNonReferenceSample(
		codecKind: VideoCodecKind,
		lengthSize: Int,
		numTemporalLayers: Int = 1,
		bytes: UnsafeBufferPointer<UInt8>
	) -> Bool {
		guard codecKind == .avc || codecKind == .hevc, lengthSize >= 1, lengthSize <= 4 else { return false }
		if codecKind == .hevc && numTemporalLayers < 1 { return false }
		var offset = 0
		var sawVcl = false
		let count = bytes.count
		while offset + lengthSize < count {
			var len = 0
			for i in 0..<lengthSize {
				len = (len << 8) | Int(bytes[offset + i])
			}
			offset += lengthSize
			if len <= 0 || offset + len > count { return false }
			let b0 = bytes[offset]
			if codecKind == .avc {
				let nalType = b0 & 0x1f
				if nalType >= 1 && nalType <= 5 {
					sawVcl = true
					let nri = (b0 >> 5) & 0x03
					if nri != 0 { return false }
				}
			} else {
				if len < 2 { return false }
				let nalType = (b0 >> 1) & 0x3f
				if nalType <= 31 {
					sawVcl = true
					// ITU-T H.265 Table 7-1 strictly non-reference VCL picture types:
					// 0=TRAIL_N, 2=TSA_N, 4=STSA_N, 6=RADL_N, 8=RASL_N.
					if nalType > 8 || (nalType & 1) == 1 { return false }
					// Must sit on the highest temporal layer so no higher layer can reference it.
					let temporalIdPlus1 = Int(bytes[offset + 1] & 0x07)
					if temporalIdPlus1 < numTemporalLayers { return false }
				}
			}
			offset += len
		}
		return sawVcl
	}

	/// Evicts frames behind the current direction of travel before frames ahead of it,
	/// so backward lookahead batches don't immediately evict their own newest frames.
	public static func pickEvictFrame(frames: some Sequence<Int>, target: Int, direction: Int) -> Int? {
		var worstFrame: Int?
		var worstScore = -1.0
		for frame in frames where frame != target {
			let delta = frame - target
			let behind = delta * direction < 0
			let score = behind ? 1e9 + Double(abs(delta)) : Double(abs(delta))
			if score > worstScore {
				worstScore = score
				worstFrame = frame
			}
		}
		return worstFrame
	}

	/// Frame in `frames` nearest `target` strictly closer than `within`.
	public static func nearestRingFrame(frames: some Sequence<Int>, target: Int, within: Int = Int.max) -> Int? {
		var best: Int?
		var bestDist = within
		for frame in frames {
			let d = abs(frame - target)
			if d < bestDist || (d == bestDist && best != nil && frame < best!) {
				bestDist = d
				best = frame
			}
		}
		return best
	}

	/// Whether a newly decoded frame should be kept in the active playhead ring.
	public static func shouldKeepDecoded(
		frame: Int,
		target: Int,
		gopMin: Int,
		gopMax: Int,
		fast: Bool,
		capacity: Int,
		direction: Int = 1
	) -> Bool {
		if frame == target { return true }
		let ahead = (frame - target) * direction
		if ahead > 0 && ahead <= min(8, capacity) { return true }
		if !fast { return abs(frame - target) < capacity }
		if frame == gopMin { return true }
		let gopSpan = max(1, gopMax - gopMin + 1)
		let budget = max(4, Int(Double(capacity) * 0.85))
		let stride = max(1, (gopSpan + budget - 1) / budget)
		return (frame - gopMin) % stride == 0
	}
}

private struct BoxSpan {
	var type: String
	var start: Int
	var end: Int
	var headerSize: Int
}

private let demuxContainers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl", "edts", "udta", "meta"]

private struct BoxReader {
	let bytes: [UInt8]
	func u8(_ o: Int) -> UInt8? { o >= 0 && o < bytes.count ? bytes[o] : nil }
	func u32(_ o: Int) -> UInt32? {
		guard o >= 0, o + 4 <= bytes.count else { return nil }
		return UInt32(bytes[o]) << 24 | UInt32(bytes[o + 1]) << 16 | UInt32(bytes[o + 2]) << 8 | UInt32(bytes[o + 3])
	}
	func u64(_ o: Int) -> UInt64? {
		guard let hi = u32(o), let lo = u32(o + 4) else { return nil }
		return UInt64(hi) << 32 | UInt64(lo)
	}
	func type(_ o: Int) -> String {
		guard o >= 0, o + 4 <= bytes.count else { return "" }
		return String(decoding: bytes[o..<o + 4], as: UTF8.self)
	}
	func boxes(_ start: Int, _ end: Int) -> [BoxSpan] {
		var result: [BoxSpan] = []
		var offset = start
		while offset + 8 <= end {
			guard let size32 = u32(offset) else { break }
			let t = type(offset + 4)
			var boxSize = Int(size32)
			var headerSize = 8
			if size32 == 1 {
				guard offset + 16 <= end, let size64 = u64(offset + 8), size64 > 16, size64 < UInt64(Int.max) else { break }
				boxSize = Int(size64)
				headerSize = 16
			} else if size32 == 0 {
				boxSize = end - offset
			}
			if boxSize < headerSize { break }
			let boxEnd = offset + boxSize
			if boxEnd > end { break }
			result.append(BoxSpan(type: t, start: offset, end: boxEnd, headerSize: headerSize))
			offset = boxEnd
		}
		return result
	}
	func children(_ box: BoxSpan) -> [BoxSpan] {
		guard demuxContainers.contains(box.type) else { return [] }
		var payload = box.start + box.headerSize
		if box.type == "meta" {
			if payload + 4 > box.end { return [] }
			payload += 4
		}
		return boxes(payload, box.end)
	}
	func child(_ parent: BoxSpan?, _ type: String) -> BoxSpan? {
		guard let parent else { return nil }
		return children(parent).first { $0.type == type }
	}
	func entries<T>(_ box: BoxSpan, size: (UInt8) -> Int, read: (Int, UInt8) -> T?) -> [T]? {
		let payload = box.start + box.headerSize
		if payload + 8 > box.end { return nil }
		guard let version = u8(payload), let count = u32(payload + 4) else { return nil }
		let entrySize = size(version)
		if payload + 8 + Int(count) * entrySize > box.end { return nil }
		var out: [T] = []
		out.reserveCapacity(Int(count))
		for i in 0..<Int(count) {
			guard let entry = read(payload + 8 + i * entrySize, version) else { return nil }
			out.append(entry)
		}
		return out
	}
}

private func parseCodecInfo(_ r: BoxReader, stsd: BoxSpan) -> (VideoCodecKind, Int, Int) {
	let entryStart = stsd.start + stsd.headerSize + 8
	guard let entry = r.boxes(entryStart, stsd.end).first else { return (.other, 4, 1) }
	let body = entry.start + entry.headerSize
	guard body + 78 <= entry.end else { return (.other, 4, 1) }
	let children = r.boxes(body + 78, entry.end)
	if let avcC = children.first(where: { $0.type == "avcC" }) {
		let p = avcC.start + avcC.headerSize
		let len = r.u8(p + 4).map { Int($0 & 0x03) + 1 } ?? 4
		return (.avc, len, 1)
	}
	if let hvcC = children.first(where: { $0.type == "hvcC" }) {
		let p = hvcC.start + hvcC.headerSize
		let b21 = r.u8(p + 21)
		let len = b21.map { Int($0 & 0x03) + 1 } ?? 4
		let temporalLayers = b21.map { Int(($0 >> 3) & 0x07) } ?? 0
		return (.hevc, len, temporalLayers)
	}
	return (.other, 4, 1)
}

private func parseStsz(_ r: BoxReader, stsz: BoxSpan) -> [Int]? {
	let payload = stsz.start + stsz.headerSize
	guard payload + 12 <= stsz.end, let fixed = r.u32(payload + 4), let count = r.u32(payload + 8) else { return nil }
	if fixed != 0 { return [Int](repeating: Int(fixed), count: Int(count)) }
	guard payload + 12 + Int(count) * 4 <= stsz.end else { return nil }
	var sizes: [Int] = []
	sizes.reserveCapacity(Int(count))
	for i in 0..<Int(count) {
		guard let s = r.u32(payload + 12 + i * 4) else { return nil }
		sizes.append(Int(s))
	}
	return sizes
}

private func computeSampleOffsets(chunkOffsets: [UInt64], stsc: [(Int, Int)], sizes: [Int]) -> [UInt64]? {
	var offsets: [UInt64] = []
	offsets.reserveCapacity(sizes.count)
	var sample = 0
	for run in 0..<stsc.count {
		let first = stsc[run].0 - 1
		let last = run + 1 < stsc.count ? stsc[run + 1].0 - 1 : chunkOffsets.count
		guard first >= 0, first <= last, last <= chunkOffsets.count, stsc[run].1 >= 0 else { return nil }
		for chunk in first..<last where sample < sizes.count {
			guard chunk < chunkOffsets.count else { return nil }
			var offset = chunkOffsets[chunk]
			for _ in 0..<stsc[run].1 where sample < sizes.count {
				offsets.append(offset)
				offset += UInt64(sizes[sample])
				sample += 1
			}
		}
	}
	return offsets.count == sizes.count ? offsets : nil
}
