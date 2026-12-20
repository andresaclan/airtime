import AirtimeKit
import Foundation
import Testing

@Suite("Demux")
struct DemuxTests {
	private func makeNalu(_ payload: [UInt8]) -> [UInt8] {
		let len = UInt32(payload.count)
		return [
			UInt8((len >> 24) & 0xff),
			UInt8((len >> 16) & 0xff),
			UInt8((len >> 8) & 0xff),
			UInt8(len & 0xff),
		] + payload
	}

	@Test("identifies non-reference H.264 and HEVC samples")
	func identifiesNonReferenceSamples() {
		let avcNonRef = makeNalu([0x01, 0xaa, 0xbb])
		let avcRef = makeNalu([0x41, 0xaa, 0xbb])
		let avcIdr = makeNalu([0x65, 0xaa, 0xbb])
		#expect(avcNonRef.withUnsafeBufferPointer { VideoTrackIndex.isNonReferenceSample(codecKind: .avc, lengthSize: 4, bytes: $0) })
		#expect(!avcRef.withUnsafeBufferPointer { VideoTrackIndex.isNonReferenceSample(codecKind: .avc, lengthSize: 4, bytes: $0) })
		#expect(!avcIdr.withUnsafeBufferPointer { VideoTrackIndex.isNonReferenceSample(codecKind: .avc, lengthSize: 4, bytes: $0) })

		let hevcTrailN = makeNalu([0x00, 0x01, 0xff])
		let hevcRaslN = makeNalu([0x10, 0x01, 0xff])
		let hevcTrailR = makeNalu([0x02, 0x01, 0xff])
		let hevcCra = makeNalu([0x2a, 0x01, 0xff])
		#expect(hevcTrailN.withUnsafeBufferPointer { VideoTrackIndex.isNonReferenceSample(codecKind: .hevc, lengthSize: 4, bytes: $0) })
		#expect(hevcRaslN.withUnsafeBufferPointer { VideoTrackIndex.isNonReferenceSample(codecKind: .hevc, lengthSize: 4, bytes: $0) })
		#expect(!hevcTrailR.withUnsafeBufferPointer { VideoTrackIndex.isNonReferenceSample(codecKind: .hevc, lengthSize: 4, bytes: $0) })
		#expect(!hevcCra.withUnsafeBufferPointer { VideoTrackIndex.isNonReferenceSample(codecKind: .hevc, lengthSize: 4, bytes: $0) })
	}

	@Test("builds GOP index and parses fixture moov tables")
	func parsesFixtures() throws {
		let fixturesDir = URL(fileURLWithPath: #filePath)
			.deletingLastPathComponent()
			.appendingPathComponent("../../../tests/frame-stepping/fixtures")
			.standardizedFileURL
		for name in ["bframes.mp4", "hevc.mov", "portrait.mov", "preroll.mov", "trim.mp4"] {
			let url = fixturesDir.appendingPathComponent(name)
			let moov = try #require(VideoTiming.readMoov(url))
			let timing = try #require(VideoTiming.parse(moov: moov))
			let index = try #require(VideoTrackIndex.parse(moov: moov))
			#expect(index.frameCount == timing.frameTimes.count)
			#expect(!index.gops.isEmpty)
			for f in 0..<index.frameCount {
				#expect(index.frameToSample[f] >= 0)
				#expect(index.frameToGop[f] >= 0)
			}
		}
	}

	@Test("evicts farthest frame and preserves direction of travel")
	func ringEvictionAndRetention() {
		#expect(VideoTrackIndex.pickEvictFrame(frames: [5, 10, 15], target: 10, direction: 1) == 5)
		#expect(VideoTrackIndex.pickEvictFrame(frames: [5, 10, 15], target: 10, direction: -1) == 15)
		#expect(VideoTrackIndex.pickEvictFrame(frames: [10], target: 10, direction: 1) == nil)
		#expect(VideoTrackIndex.nearestRingFrame(frames: [10, 20, 30], target: 22, within: 10) == 20)
		#expect(VideoTrackIndex.shouldKeepDecoded(frame: 12, target: 10, gopMin: 0, gopMax: 59, fast: true, capacity: 24, direction: 1))
	}
}
