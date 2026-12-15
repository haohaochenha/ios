import XCTest
@testable import WatchControliOS

/// 协议层的离线用例，向量来自协议文档和安卓版的单元测试。
final class ProtocolTests: XCTestCase {
    private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    private func part(_ tag: String, _ stamp: Int, _ total: Int, _ end: Int, _ message: Data) -> Data {
        UBJSON.encode(.object([("body", .object([("tag", .string(tag)), ("content", .object([
            ("timestamp", .int(stamp)), ("index", .int(end)), ("total", .int(total)), ("msg", .bytes(message)),
        ]))]))]))
    }

    // MARK: 帧与校验

    func testCrc16MatchesReference() {
        XCTAssertEqual(Wire.crc16(bytes("123456789"), from: 0), 0x4b37)
        let raw: [UInt8] = [0x00, 0x18, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x10] + bytes("heartbeat") + [0x00, 0x01]
        XCTAssertEqual(Wire.crc16(raw, from: 0), 0xdc08)
    }

    func testHeartbeatFrameMatchesProtocolDocument() throws {
        let frame = Wire.frame(sequence: 0, destination: 1, id: 0, info: 0x10, body: Wire.request("heartbeat"))
        let expected: [UInt8] = [0xfc, 0x00, 0x18, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x10]
            + bytes("heartbeat") + [0x00, 0x01, 0xdc, 0x08, 0xcf]
        XCTAssertEqual([UInt8](frame), expected)
    }

    func testFrameCarriesBytesLargerThanOnePacket() throws {
        let body = Wire.ffi("_ping", [Wire.u8(1), Wire.u8(0xff)])
        XCTAssertEqual([UInt8](body), bytes("ffi") + [0x00, 0x01, 0x81, 0x05, 0x00] + bytes("_ping") + [0x01, 0x01, 0x01, 0xff])
        let frame = Wire.frame(sequence: 258, destination: 1, id: 9, info: 0x10, body: body)
        XCTAssertEqual(frame[3], 2)
        var decoder = Wire.Decoder()
        let packets = decoder.receive(frame)
        XCTAssertEqual(packets.count, 1)
        XCTAssertEqual(packets[0].destination, 1)
        XCTAssertEqual(packets[0].id, 9)
        XCTAssertEqual(packets[0].info, 0x10)
        XCTAssertEqual(packets[0].body, body)
    }

    func testDecoderReassemblesSplitFramesAndSkipsNoise() throws {
        let first = Wire.frame(sequence: 0, destination: 0, id: 4, info: 0x40, body: Data([1, 2, 3]))
        let second = Wire.frame(sequence: 1, destination: 0, id: 5, info: 0x80, body: Data())
        var stream = Data([0x00, 0xfc, 0x00, 0x01])
        stream.append(first)
        stream.append(second)
        stream.append(Data([0xfc, 0xcf]))
        var decoder = Wire.Decoder()
        var packets: [Wire.Packet] = []
        var offset = 0
        for size in [3, 1, 7, 2, 11, 5, 4, 6] {
            let end = min(stream.count, offset + size)
            packets += decoder.receive(stream.subdata(in: offset..<end))
            offset = end
            if offset >= stream.count { break }
        }
        if offset < stream.count { packets += decoder.receive(stream.subdata(in: offset..<stream.count)) }
        XCTAssertEqual(packets.map { $0.id }, [4, 5])
        XCTAssertEqual(packets[0].info, 0x40)
        XCTAssertEqual(packets[0].body, Data([1, 2, 3]))
        XCTAssertTrue(decoder.receive(Data(repeating: 0x5a, count: 10)).isEmpty)
    }

    func testCorruptedFrameIsDiscarded() throws {
        var frame = Wire.frame(sequence: 0, destination: 0, id: 1, info: 0x40, body: Data([7]))
        frame[frame.count - 2] ^= 0x01
        var decoder = Wire.Decoder()
        XCTAssertTrue(decoder.receive(frame).isEmpty)
    }

    func testCrc32MatchesStandard() {
        var crc = CRC32()
        crc.update(Data(bytes("123456789")))
        XCTAssertEqual(crc.checksum, 0xcbf43926)
        XCTAssertEqual(crc.raw, 0xcbf43926 ^ 0xffffffff)
    }

    // MARK: UBJSON 与消息

    func testUbjsonEncodingFollowsAndroidRules() throws {
        XCTAssertEqual([UInt8](UBJSON.encode(.object([("a", .int(1))]))),
                       [0x7b, 0x55, 0x01, 0x61, 0x55, 0x01, 0x7d])
        XCTAssertEqual([UInt8](UBJSON.encode(.object([("b", .bytes(Data([1, 2, 3])))]))),
                       [0x7b, 0x55, 0x01, 0x62, 0x5b, 0x24, 0x55, 0x23, 0x55, 0x03, 0x01, 0x02, 0x03, 0x7d])
        XCTAssertEqual(try UBJSON.decode(UBJSON.encode(.object([("b", .bytes(Data([1, 2, 3])))]))),
                       .object([("b", .bytes(Data([1, 2, 3])))]))
        XCTAssertEqual(try UBJSON.decode(Data([0x69, 0xfd])), .int(-3))
        XCTAssertEqual(try UBJSON.decode(Data([0x49, 0xff, 0xfe])), .int(-2))
        XCTAssertEqual(try UBJSON.decode(Data([0x6c, 0x00, 0x00, 0x00, 0x05])), .int(5))
        XCTAssertThrowsError(try UBJSON.decode(Data([0x5b, 0x24, 0x55, 0x23, 0x6c, 0x7f, 0xff, 0xff, 0xff])))
        XCTAssertEqual(try UBJSON.decode(Data([0x7b, 0x55, 0x01, 0x6b, 0x5b, 0x24, 0x49, 0x23, 0x55, 0x02, 0x00, 0x01, 0x00, 0x02, 0x7d])),
                       .object([("k", .array([.int(1), .int(2)]))]))
    }

    func testMessagePartUsesCumulativeByteOffsets() throws {
        let message = Wire.utf8("手表测试")
        XCTAssertEqual(message.count, 12)
        let header = Wire.request("msg_recv_ubjson")
        var offset = 0
        while offset < message.count {
            let end = min(offset + 5, message.count)
            let packet = try Commands.messagePart(app: "launcher", message: message.subdata(in: offset..<end),
                                                  total: message.count, end: end, timestamp: 72)
            XCTAssertEqual(Array(packet.prefix(header.count)), Array(header))
            let root = try UBJSON.decode(packet.subdata(in: header.count..<packet.count))
            XCTAssertEqual(root["to"]?.stringValue, "launcher")
            XCTAssertEqual(root["body"]?["tag"]?.stringValue, "message")
            let content = root["body"]?["content"]
            XCTAssertEqual(content?["app"]?.stringValue, "launcher")
            XCTAssertEqual(content?["index"]?.intValue, end)
            XCTAssertEqual(content?["timestamp"]?.intValue, 72)
            XCTAssertEqual(content?["total"]?.intValue, 12)
            XCTAssertEqual(content?["msg"]?.bytesValue, message.subdata(in: offset..<end))
            offset = end
        }
        XCTAssertThrowsError(try Commands.messagePart(app: "launcher", message: message, total: 20, end: 9, timestamp: 70))
        XCTAssertTrue(Commands.recordDelivered(Data([0xec, 205])))
        XCTAssertFalse(Commands.recordDelivered(Data([0xec, 204])))
    }

    func testWatchMessagesHandlesAppRequestsAndFragments() throws {
        let messages = WatchMessages()
        var received: String?
        var audio: Data?
        messages.onMessage = { received = $0 }
        messages.onAudio = { audio = $0; return true }
        let tags = ["ping", "appIsInstalled", "launchMobileApp", "noticeLocation", "other"]
        let expected = [203, 201, 206, 0, 204]
        for (index, tag) in tags.enumerated() {
            let data = UBJSON.encode(.object([("body", .object([("tag", .string(tag)),
                ("content", .object([("app", .string("local.watch.control"))]))]))]))
            XCTAssertEqual(messages.receive(data, binary: true, connection: 1), expected[index])
        }
        XCTAssertNil(received)
        XCTAssertNil(audio)

        var opus = Data(count: 4000)
        for index in 0..<opus.count { opus[index] = UInt8(index & 0xff) }
        let packet = UBJSON.encode(.object([("channel", .int(1)), ("buffer", .bytes(opus))]))
        XCTAssertEqual(messages.receive(part("dataChannel", 42, packet.count, 91, packet.prefix(91)), binary: true, connection: 3), 204)
        XCTAssertNil(audio)
        let json = "{\"cmd\":\"ht.record\",\"key\":\"state1\",\"state\":1}"
        let state = UBJSON.encode(.string(json))
        XCTAssertEqual(messages.receive(part("message", 56, state.count, state.count, state), binary: true, connection: 3), 205)
        XCTAssertEqual(received, json)
        XCTAssertEqual(messages.receive(part("dataChannel", 42, packet.count, packet.count, packet.subdata(in: 91..<packet.count)), binary: true, connection: 3), 209)
        XCTAssertEqual(audio, opus)
    }

    func testWatchMessagesRejectsBadLengthsAndChannels() throws {
        let messages = WatchMessages()
        let bad: [Data] = [
            UBJSON.encode(.object([("channel", .int(2)), ("buffer", .bytes(Data(count: 4000)))])),
            UBJSON.encode(.object([("channel", .int(1)), ("buffer", .bytes(Data(count: 3999)))])),
            Data([0x5b, 0x24, 0x55, 0x23, 0x6c, 0x7f, 0xff, 0xff, 0xff]),
        ]
        for packet in bad {
            XCTAssertEqual(messages.receive(part("dataChannel", 4, packet.count, packet.count, packet), binary: true, connection: 1), 208)
        }
        XCTAssertEqual(messages.receive(part("message", 1, Int.max, 2, Data([1, 2])), binary: true, connection: 1), 204)
        // 文本形式的 msg_send 也要能识别出来。
        XCTAssertEqual(messages.receive(Wire.utf8("{\"cmd\":\"ht.device\",\"key\":\"battery\",\"level\":80}"), binary: false, connection: 1), 205)
    }

    // MARK: 返回值解析

    func testScalarBufferAndStatusParsing() throws {
        XCTAssertEqual(try Reply.scalar(Data([1, 0xfd])), -3)
        XCTAssertEqual(try Reply.scalar(Data([4, 0xff, 0xff, 0xff, 0xff])), -1)
        XCTAssertEqual(try Reply.scalar(Data([4, 0x00, 0x00, 0x01, 0x00])), 65536)
        XCTAssertEqual(try Reply.buffer(Data([1, 0x02, 0x81, 0x03, 0x00, 0x01, 0x02, 0x03])), Data([1, 2, 0x03]))
        XCTAssertEqual(try Reply.buffer(Data([4, 0, 0, 0, 0, 0xc1, 0x01, 0x00, 0x09])), Data([9]))
        XCTAssertThrowsError(try Reply.scalar(Data([3, 0])))
        XCTAssertEqual(Reply.ffiStatus(Data([1, 0])), 0)
        XCTAssertEqual(Reply.ffiStatus(Data([4, 0x01, 0x00, 0x00, 0x00])), 1)
        XCTAssertEqual(Reply.ffiStatus(Data([2, 0])), -1)
        XCTAssertEqual(Reply.text(Data([0x68, 0x69, 0x00, 0x00])), "hi")
    }

    func testFirmwareVersionDetection() {
        let data = Data([4, 5, 0, 0, 0, 0xc1, 32, 0]) + Data(bytes("2.4.5"))
        XCTAssertEqual(Reply.firmware(data), "2.4.5")
        XCTAssertEqual(Reply.firmware(Data([4, 3, 0, 0, 0, 0xc1, 32, 0]) + Data(bytes("abc"))), "")
        XCTAssertTrue(Reply.modernTime("2.4.5"))
        XCTAssertFalse(Reply.modernTime("2.4.0"))
        XCTAssertFalse(Reply.modernTime("2.3.9"))
    }

    func testDialListUnwrapsUbjsonString() throws {
        let json = "[{\"id\":\"a\",\"name\":\"A\"}]"
        let wrapped = Data([UInt8(ascii: "S"), UInt8(ascii: "U"), UInt8(json.count)]) + Data(bytes(json))
        let value = try Reply.jsonValue(wrapped)
        XCTAssertEqual((value as? [[String: Any]])?.first?["id"] as? String, "a")
        XCTAssertEqual((value as? [[String: Any]])?.first?["name"] as? String, "A")
        XCTAssertEqual(Reply.ffiStatus(try Data()), -1)
        XCTAssertThrowsError(try Reply.jsonValue(Data(bytes("not json"))))
    }

    // MARK: 录音

    func testRecordingTimestampAndGrouping() throws {
        let formatter = RecordingText.full
        XCTAssertEqual(RecordingGrouping.timestamp(in: "20261212093000.wav").map { formatter.string(from: $0) },
                       "2026年12月12日 09:30")
        XCTAssertNil(RecordingGrouping.timestamp(in: "voice.opus"))
        let entries = [
            WatchEntry(name: "20261212093000.opus", directory: false),
            WatchEntry(name: "20261212093000.WAV", directory: false),
            WatchEntry(name: "20261211080000.wav", directory: false),
            WatchEntry(name: "notes.txt", directory: false),
            WatchEntry(name: "voice.opus", directory: false),
        ]
        let clips = RecordingGrouping.clips(from: entries)
        XCTAssertEqual(clips.count, 3)
        XCTAssertEqual(clips[0].wav, "20261212093000.WAV")
        XCTAssertEqual(clips[0].opus, "20261212093000.opus")
        XCTAssertTrue(clips[0].playable)
        XCTAssertFalse(clips[2].playable)
        let groups = RecordingGrouping.groups(clips)
        XCTAssertEqual(groups.count, 3)
        XCTAssertEqual(groups[0].clips.map { $0.stem }, ["20261212093000"])
        XCTAssertEqual(groups[1].clips.map { $0.stem }, ["20261211080000"])
        XCTAssertFalse(groups[2].dated)
    }

    func testWavDurationAndSizes() throws {
        func chunk(_ id: String, _ size: UInt32) -> [UInt8] {
            bytes(id) + [UInt8(size & 0xff), UInt8((size >> 8) & 0xff), UInt8((size >> 16) & 0xff), UInt8((size >> 24) & 0xff)]
        }
        let fmt: [UInt8] = [1, 0, 1, 0, 0x80, 0x3e, 0, 0, 0x00, 0x7d, 0, 0, 2, 0, 16, 0]
        var header: [UInt8] = bytes("RIFF")
        header += [0x10, 0x27, 0, 0] as [UInt8]
        header += bytes("WAVE")
        header += chunk("fmt ", 16)
        header += fmt
        header += chunk("data", 64000)
        XCTAssertEqual(RecordingLibrary.duration(fromHeader: Data(header)), 2.0)
        XCTAssertNil(RecordingLibrary.duration(fromHeader: Data(bytes("RIFF"))))
        XCTAssertEqual(RecordingLibrary.clock(65), "01:05")
        XCTAssertEqual(RecordingLibrary.size(2048), "2 KB")
        XCTAssertTrue(WatchSession.validName("a.wav"))
        XCTAssertFalse(WatchSession.validName("../x"))
        let path = try WatchSession.child("/sdcard/records", "a.wav")
        XCTAssertEqual(path, "/sdcard/records/a.wav")
    }
}
