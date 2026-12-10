import XCTest
@testable import Miisiij

final class ChatViewLogicTests: XCTestCase {

    func testFitKeepsAspectAndNeverScalesUp() {
        XCTAssertTrue(MediaMath.fit(width: 4032, height: 3024, longest: 320) == (320, 240))
        XCTAssertTrue(MediaMath.fit(width: 3024, height: 4032, longest: 320) == (240, 320))
        XCTAssertTrue(MediaMath.fit(width: 100, height: 50, longest: 320) == (100, 50))
        XCTAssertTrue(MediaMath.fit(width: 10_000, height: 1, longest: 320) == (320, 1))
        XCTAssertTrue(MediaMath.fit(width: 0, height: 0, longest: 320) == (1, 1))
    }

    func testWaveformByteMapsDecibels() {
        XCTAssertEqual(MediaMath.waveformByte(dB: 0), 255)
        XCTAssertEqual(MediaMath.waveformByte(dB: 6), 255)
        XCTAssertEqual(MediaMath.waveformByte(dB: -55), 0)
        XCTAssertEqual(MediaMath.waveformByte(dB: -160), 0)
        XCTAssertEqual(MediaMath.waveformByte(dB: -.infinity), 0)
        XCTAssertEqual(MediaMath.waveformByte(dB: .nan), 0)
        let middle = MediaMath.waveformByte(dB: -27.5)
        XCTAssertTrue((126...129).contains(middle))
    }

    func testDownsampleKeepsPeaksAndCapsAt64() {
        // A saw wave with a period of 10 values: every slice of about 15 values holds a peak.
        let long = (0..<1000).map { UInt8(($0 % 10) * 25) }
        let bars = MediaMath.downsample(long)
        XCTAssertEqual(bars.count, 64)
        XCTAssertTrue(bars.allSatisfy { $0 == 225 })

        let spike = [UInt8](repeating: 0, count: 640).enumerated().map { $0.offset == 333 ? UInt8(255) : $0.element }
        XCTAssertEqual(MediaMath.downsample(spike).filter { $0 == 255 }.count, 1, "a short loud syllable survives")

        XCTAssertEqual(MediaMath.downsample([1, 2, 3]), [1, 2, 3])
        XCTAssertEqual(MediaMath.downsample([]), [])
    }

    func testBarsForDrawing() {
        XCTAssertEqual(MediaMath.bars(from: [], count: 5), [24, 24, 24, 24, 24])
        XCTAssertEqual(MediaMath.bars(from: [10, 20], count: 4), [10, 10, 20, 20])
        XCTAssertEqual(MediaMath.bars(from: [1, 2, 3, 4], count: 4), [1, 2, 3, 4])
        XCTAssertEqual(MediaMath.bars(from: [1, 9, 2, 8], count: 2), [9, 8])
    }

    func testDurationLabel() {
        XCTAssertEqual(MediaMath.durationLabel(milliseconds: 0), "0:00")
        XCTAssertEqual(MediaMath.durationLabel(milliseconds: 7_400), "0:07")
        XCTAssertEqual(MediaMath.durationLabel(milliseconds: 65_000), "1:05")
        XCTAssertEqual(MediaMath.durationLabel(milliseconds: -5), "0:00")
    }

    func testFileNamesAreSafeAndHaveExtensions() {
        XCTAssertEqual(MediaMath.fileName(for: "report.pdf", mime: "application/pdf", fallbackStem: "x"), "report.pdf")
        XCTAssertEqual(MediaMath.fileName(for: "../../etc/passwd", mime: "text/plain", fallbackStem: "x"), "etcpasswd.txt")
        XCTAssertEqual(MediaMath.fileName(for: nil, mime: "image/jpeg", fallbackStem: "Attachment"), "Attachment.jpeg")
        XCTAssertEqual(MediaMath.fileName(for: "   ", mime: "audio/mp4", fallbackStem: "Voice message"), "Voice message.mp4")
    }

    func testMimeTypeForFileName() {
        XCTAssertEqual(MediaMath.mimeType(forFileName: "a.pdf"), "application/pdf")
        XCTAssertEqual(MediaMath.mimeType(forFileName: "a.jpg"), "image/jpeg")
        XCTAssertEqual(MediaMath.mimeType(forFileName: "noextension"), "application/octet-stream")
    }

    func testBubbleSizeRespectsLimits() {
        let landscape = MediaMath.bubbleSize(width: 4000, height: 3000)
        XCTAssertEqual(landscape.width, 240, accuracy: 0.01)
        XCTAssertEqual(landscape.height, 180, accuracy: 0.01)
        let portrait = MediaMath.bubbleSize(width: 1000, height: 4000)
        XCTAssertEqual(portrait.height, 320, accuracy: 0.01)
        XCTAssertEqual(portrait.width, 80, accuracy: 0.01)
        let unknown = MediaMath.bubbleSize(width: nil, height: nil)
        XCTAssertEqual(unknown.width, unknown.height, accuracy: 0.01)
    }

    func testTypingWords() {
        XCTAssertNil(TypingWords.sentence([]))
        XCTAssertEqual(TypingWords.sentence(["Mira"]), "Mira is typing.")
        XCTAssertEqual(TypingWords.sentence(["Mira", "Sam"]), "Mira and Sam are typing.")
        XCTAssertEqual(TypingWords.sentence(["Mira", "Sam", "Ana"]), "Mira and 2 others are typing.")
    }

    @MainActor
    func testThumbnailFitsTheLimits() throws {
        // A noisy 1200 by 900 image compresses badly, which exercises the quality and size steps.
        // Scale 1, so the image is 1200 by 900 pixels whatever the simulator's screen scale is.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 900), format: format)
        let image = renderer.image { context in
            var generator = SystemRandomNumberGenerator()
            for x in stride(from: 0, to: 1200, by: 6) {
                for y in stride(from: 0, to: 900, by: 6) {
                    UIColor(red: .random(in: 0...1, using: &generator), green: .random(in: 0...1, using: &generator),
                            blue: .random(in: 0...1, using: &generator), alpha: 1).setFill()
                    context.fill(CGRect(x: x, y: y, width: 6, height: 6))
                }
            }
        }
        let thumb = try XCTUnwrap(AttachmentPreparer.thumbnail(for: image))
        XCTAssertLessThan(thumb.count, MediaMath.thumbMaxBytes)
        let decoded = try XCTUnwrap(UIImage(data: thumb))
        XCTAssertLessThanOrEqual(max(decoded.size.width * decoded.scale, decoded.size.height * decoded.scale), 320)

        let prepared = try AttachmentPreparer.photo(image: image, name: "beach.heic")
        XCTAssertEqual(prepared.mime, "image/jpeg")
        XCTAssertEqual(prepared.name, "beach.jpg")
        XCTAssertEqual(prepared.width, 1200)
        XCTAssertEqual(prepared.height, 900)
        XCTAssertNotNil(prepared.meta["thumb"] as? String)
        XCTAssertNil(prepared.meta["voice"])
    }

    func testVoiceMetaCarriesWaveformAndDuration() {
        let voice = PreparedAttachment(data: Data([1, 2, 3]), mime: "audio/mp4", name: "Voice message.m4a",
                                       durationMS: 4200, voice: true, waveform: [0, 128, 255])
        XCTAssertEqual(voice.meta["voice"] as? Bool, true)
        XCTAssertEqual(voice.meta["duration_ms"] as? Int, 4200)
        // base64url without padding, as the engine reads it ("AID/" in standard base64 was dropped).
        XCTAssertEqual(voice.meta["waveform"] as? String, "AID_")
        XCTAssertEqual(voice.meta["mime"] as? String, "audio/mp4")
    }
}
