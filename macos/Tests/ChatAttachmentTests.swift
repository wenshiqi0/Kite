import XCTest
@testable import Kite

final class ChatAttachmentTests: XCTestCase {
    func testAttachmentKindAndInlinePlacementFollowAndroid() {
        let image = attachment("image.HEIC", mime: "application/octet-stream")
        let audio = attachment("memo", mime: "Audio/WAV; charset=binary")
        let video = attachment("clip.mov", mime: "")
        let text = attachment("report", mime: "application/json; charset=UTF-8")
        let other = attachment("bundle.zip", mime: "application/zip")

        XCTAssertEqual(ChatAttachmentKind(image), .image)
        XCTAssertEqual(ChatAttachmentKind(audio), .audio)
        XCTAssertEqual(ChatAttachmentKind(video), .video)
        XCTAssertEqual(ChatAttachmentKind(text), .text)
        XCTAssertEqual(ChatAttachmentKind(other), .other)
        XCTAssertEqual([image, audio, video, text, other].map(isInlineChatAttachment), [false, false, false, true, true])
    }

    func testOnlyCanonicalIndicesInTheCurrentRunCanOpen() throws {
        let valid = try XCTUnwrap(URL(string: "kite-attachment:1"))
        XCTAssertEqual(chatAttachmentLinkIndex(valid, count: 2), 1)
        XCTAssertNil(chatAttachmentLinkIndex(valid, count: 1))
        for raw in ["kite-attachment://host/0", "kite-attachment:0#fragment", "kite-attachment:0?foo",
                    "kite-attachment:%30", "kite-attachment:00", "kite-attachment:+0", "kite-attachment:-1",
                    "kite-attachment:9223372036854775808", "file:///tmp/0", "https://example.com/0"] {
            XCTAssertNil(chatAttachmentLinkIndex(try XCTUnwrap(URL(string: raw)), count: 2), raw)
        }
    }

    func testSVGUsesTheImageDecoderWithOrWithoutMIME() async throws {
        let data = Data("""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 80 40">
          <rect width="80" height="40" fill="#d73162"/>
        </svg>
        """.utf8)
        for file in [attachment("chart", mime: "image/svg+xml; charset=utf-8"),
                     attachment("chart.SVG", mime: "application/octet-stream"),
                     attachment("chart.svg", mime: "text/xml")] {
            XCTAssertEqual(ChatAttachmentKind(file), .image)
            XCTAssertFalse(isInlineChatAttachment(file))
            let decoded = await decodeChatAttachmentImage(data, file: file, maxPixels: 160)
            let image = try XCTUnwrap(decoded)
            XCTAssertEqual(image.width, 160)
            XCTAssertEqual(image.height, 80)
        }
    }

    func testSaveNameStripsPathAndControlScalarsAndRetainsExtension() {
        XCTAssertEqual(chatAttachmentSaveName("../../folder\\subfolder:re\u{202E}port\ntest.txt"), "reporttest.txt")
        XCTAssertFalse(chatAttachmentSaveName("folder/\u{FE0F}report.txt").contains("/"))
        XCTAssertEqual(chatAttachmentSaveName(".."), "attachment")
        let name = chatAttachmentSaveName(String(repeating: "图", count: 120) + ".png")
        XCTAssertLessThanOrEqual(name.utf8.count, 240)
        XCTAssertTrue(name.hasSuffix(".png"))
    }

    func testLiteralTextPreviewHandlesBOMWithBoundedUnicodeDecoding() {
        var utf8 = Data([0, 0xEF, 0xBB, 0xBF])
        utf8.append(Data("A图Z".utf8))
        let full = ChatAttachmentText(data: utf8.dropFirst())
        XCTAssertEqual(full.text, "A图Z")
        XCTAssertFalse(full.truncated)
        let capped = ChatAttachmentText(data: utf8.dropFirst(), maxBytes: 3)
        XCTAssertEqual(capped.text, "A")
        XCTAssertTrue(capped.truncated)

        let littleEndian = Data([0xFF, 0xFE, 0x41, 0x00, 0x3D, 0xD8, 0x00, 0xDE, 0x5A, 0x00])
        let bigEndian = Data([0xFE, 0xFF, 0x00, 0x41, 0xD8, 0x3D, 0xDE, 0x00, 0x00, 0x5A])
        for data in [littleEndian, bigEndian] {
            XCTAssertEqual(ChatAttachmentText(data: data).text, "A😀Z")
            let capped = ChatAttachmentText(data: data, maxBytes: 5)
            XCTAssertEqual(capped.text, "A")
            XCTAssertTrue(capped.truncated)
        }
    }

    @MainActor
    func testOnlyTwoThumbnailDownloadsRunAndCanceledWaiterNeverFetches() async throws {
        let queue = ChatAttachmentThumbnailDownloads()
        let gates = (0..<2).map { _ in AsyncStream<Void>.makeStream() }
        defer { for gate in gates { gate.continuation.finish() } }
        let started = expectation(description: "both active downloads reached Core")
        started.expectedFulfillmentCount = 2
        let active = gates.enumerated().map { index, gate in
            Task {
                try await queue.load {
                    started.fulfill()
                    for await _ in gate.stream { }
                    return Data([UInt8(index)])
                }
            }
        }
        await fulfillment(of: [started], timeout: 5)

        let waiting = expectation(description: "queued request entered the download limit")
        let canceled = expectation(description: "queued request canceled before either active download completed")
        let queued = Task {
            waiting.fulfill()
            do {
                _ = try await queue.load {
                    XCTFail("A third request reached Core while both slots were occupied")
                    return Data()
                }
                XCTFail("The queued request should throw when canceled")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            canceled.fulfill()
        }
        await fulfillment(of: [waiting], timeout: 5)
        queued.cancel()
        await fulfillment(of: [canceled], timeout: 5)
        for (index, gate) in gates.enumerated() {
            gate.continuation.finish()
            let data = try await active[index].value
            XCTAssertEqual(data, Data([UInt8(index)]))
        }
        let afterCancellation = try await queue.load { Data([7]) }
        XCTAssertEqual(afterCancellation, Data([7]))
    }

    private func attachment(_ name: String, mime: String) -> AttachmentInfo {
        AttachmentInfo(id: name, name: name, mime: mime, size: 1, generatedImage: false)
    }
}
