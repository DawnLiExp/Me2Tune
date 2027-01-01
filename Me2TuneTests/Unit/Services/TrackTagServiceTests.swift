import Foundation
import Testing
@testable import Me2Tune

@Suite("Tag editing file transactions")
struct TrackTagServiceTests {
    static let names = ["id3v3.mp3", "id3v4.mp3", "vorbis.flac", "aac.m4a", "alac.m4a",
                        "vorbis.ogg", "opus.opus", "monkey.ape", "pcm.wav"]
    static var fixtures: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/Tags")
    }
    func setup(_ name: String) throws -> (URL, TrackTagService) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TagTest-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try FileManager.default.copyItem(at: Self.fixtures.appendingPathComponent(name), to: url)
        return (url, TrackTagService(recoveryURL: dir.appendingPathComponent("recovery/pending.json")))
    }

    @Test("Selective edit preserves multiple values, second artwork, lyrics and file backup", arguments: names)
    func roundTrip(_ name: String) async throws {
        let (url, service) = try setup(name)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = try Data(contentsOf: url)
        let before = try await service.read(url: url)
        #expect(before.values(.artist).count == 2)
        #expect(before.pictures.count == 2)
        #expect(before.text(.trackTotal) == "12")
        let patch = TagPatch(fields: ["TITLE":"中文标题 🎵", "COMMENT":"", "TRACKTOTAL":"15"], artworkChanged: true, artwork: nil)
        let receipt = try await service.save(trackID: UUID(), baseline: before, patch: patch)
        #expect(try Data(contentsOf: receipt.backupURL) == original)
        let after = try await service.read(url: url)
        #expect(after.text(.title) == "中文标题 🎵")
        #expect(after.text(.comment).isEmpty)
        #expect(after.text(.trackTotal) == "15")
        #expect(after.text(.trackNumber) == "2")
        #expect(after.values(.artist) == before.values(.artist))
        #expect(after.values(.lyrics) == before.values(.lyrics))
        #expect(after.pictures == Array(before.pictures.dropFirst()))
        if name.hasPrefix("id3") {
            #expect(try Data(contentsOf: url)[3] == (name == "id3v3.mp3" ? 3 : 4))
        } else if name == "pcm.wav" {
            #expect(try Data(contentsOf: url).range(of: Data("ID3\u{3}".utf8)) != nil)
        }
        try await service.finishSave(receipt: receipt)
        #expect(try await service.pendingRecovery() == nil)
        #expect(!FileManager.default.fileExists(atPath: receipt.backupURL.path))
    }

    @Test("Artwork and single embedded lyrics can be replaced", arguments: names)
    func artworkAndLyrics(_ name: String) async throws {
        let (url, service) = try setup(name)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let before = try await service.read(url: url)
        let jpeg = try Data(contentsOf: Self.fixtures.appendingPathComponent("cover.jpg"))
        let receipt = try await service.save(trackID: UUID(), baseline: before,
            patch: TagPatch(fields: ["LYRICS":"[00:01.00] 新歌词\n[00:02.00] 第二行"], artworkChanged: true, artwork: jpeg))
        let after = try await service.read(url: url)
        #expect(after.artwork == jpeg)
        #expect(after.pictures.count == before.pictures.count)
        #expect(after.text(.lyrics).contains("新歌词"))
        try await service.finishSave(receipt: receipt)
        let png = try await TagArtworkImporter.load(from: TagArtworkImporterTests.fixtures.appendingPathComponent("transparent.webp"))
        let cleared = try await service.save(trackID: UUID(), baseline: after,
            patch: TagPatch(fields: ["LYRICS":""], artworkChanged: true, artwork: png))
        let final = try await service.read(url: url)
        #expect(final.artwork == png)
        #expect(final.text(.lyrics).isEmpty)
        #expect(final.pictures.dropFirst() == before.pictures.dropFirst())
        try await service.finishSave(receipt: cleared)
    }

    @Test("Editing text keeps an existing GIF cover byte-for-byte")
    func legacyArtwork() async throws {
        let (url, service) = try setup("legacy-gif.mp3")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let before = try await service.read(url: url)
        let cover = try #require(before.artwork)
        #expect(cover.starts(with: Data("GIF".utf8)))
        let patch = TagPatch(fields: ["TITLE": "Retitled"], artworkChanged: false, artwork: cover)
        let receipt = try await service.save(trackID: UUID(), baseline: before, patch: patch)
        let after = try await service.read(url: url)
        #expect(after.text(.title) == "Retitled")
        #expect(after.pictures == before.pictures)
        try await service.finishSave(receipt: receipt)
    }

    @Test("Editing only a total preserves the number stored in legacy MP3 tags")
    @MainActor
    func legacyTrackPair() async throws {
        let (url, service) = try setup("id3v4.mp3")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = try Data(contentsOf: url)
        // Leave the legacy tags in place. Editing the total creates a partial ID3v2 tag.
        let size = original[6..<10].reduce(0) { ($0 << 7) | Int($1) }
        try Data(original.dropFirst(10 + size)).write(to: url)
        #expect(TrackImportReader.read(url).title == "Original")
        let before = try await service.read(url: url)
        #expect(before.text(.trackNumber) == "2")
        let receipt = try await service.save(trackID: UUID(), baseline: before,
            patch: TagPatch(fields: ["TRACKTOTAL": "15"]))
        let after = try await service.read(url: url)
        #expect(after.text(.trackNumber) == "2")
        #expect(after.text(.trackTotal) == "15")
        #expect(after.text(.title) == before.text(.title))
        let synced = try await service.readLibraryMetadata(url: url)
        #expect(synced.displayTitle(for: url) == "Original")
        #expect(TrackImportReader.read(url).title == "Original")
        try await service.finishSave(receipt: receipt)
    }

    @Test("An ID3 title keeps all APE title values visible and read-only")
    func mixedAPETitles() async throws {
        let (url, service) = try setup("id3v4.mp3")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var original = try Data(contentsOf: url)
        let range = try #require(original.range(of: Data("Title\0Original".utf8)))
        original.replaceSubrange(range, with: Data("Title\0One\0Four".utf8))
        try original.write(to: url)
        let snapshot = try await service.read(url: url)
        #expect(snapshot.values(.title) == ["Original", "One", "Four"])
        #expect(snapshot.isReadOnly(.title))
        await #expect(throws: TagEditError.validation) {
            try await service.save(trackID: UUID(), baseline: snapshot, patch: TagPatch(fields: ["TITLE": "overwrite"]))
        }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test("Preferred scalar tags cannot overwrite multiple fallback values", arguments: ["vorbis.flac", "id3v4.mp3"])
    func mixedTagProtection(_ name: String) async throws {
        let (url, service) = try setup(name)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var original = try Data(contentsOf: url)
        let field: TagField
        if name == "vorbis.flac" {
            // Keep the single Xiph lyric and prepend two ID3 lyrics in different languages.
            let mp3 = try Data(contentsOf: Self.fixtures.appendingPathComponent("multiple-lyrics.mp3"))
            let size = mp3[6..<10].reduce(0) { ($0 << 7) | Int($1) }
            original.insert(contentsOf: mp3.prefix(10 + size), at: 0)
            field = .lyrics
        } else {
            // Replace two APE items with equal-sized comment aliases behind a single ID3 comment.
            func item(_ key: String, _ value: String) -> Data {
                littleEndian(UInt32(value.utf8.count)) + littleEndian(UInt32(0)) + Data("\(key)\0\(value)".utf8)
            }
            for (old, new) in [(item("Title", "Original"), item("Comment", "source")),
                               (item("CUSTOM_APE", "keep"), item("Description", "alt"))] {
                let range = try #require(original.range(of: old))
                original.replaceSubrange(range, with: new)
            }
            field = .comment
        }
        try original.write(to: url)
        let before = try await service.read(url: url)
        let values = field == .lyrics ? ["Lyrics", "另一组歌词"] : ["Comment", "source", "alt"]
        #expect(before.values(field) == values)
        #expect(before.isReadOnly(field))
        await #expect(throws: TagEditError.validation) {
            try await service.save(trackID: UUID(), baseline: before, patch: TagPatch(fields: [field.rawValue: "overwrite"]))
        }
        #expect(try Data(contentsOf: url) == original)
        let receipt = try await service.save(trackID: UUID(), baseline: before, patch: TagPatch(fields: ["TITLE": "Retitled"]))
        let after = try await service.read(url: url)
        #expect(after.text(.title) == "Retitled")
        #expect(after.values(field) == values)
        #expect(after.isReadOnly(field))
        try await service.finishSave(receipt: receipt)
    }

    @Test("Empty, invalid, multi-value, and conflicting patches never touch source")
    func rejectedPatches() async throws {
        let (url, service) = try setup("multiple-lyrics.mp3")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let before = try await service.read(url: url)
        let original = try Data(contentsOf: url)
        #expect(before.values(.lyrics).count == 2)
        for patch in [TagPatch(), TagPatch(fields: ["ARTIST":"overwrite"]), TagPatch(fields: ["LYRICS":"overwrite"]),
                      TagPatch(fields: ["TRACKNUMBER":"13"]), TagPatch(fields: ["TRACKNUMBER":"-1"]),
                      TagPatch(artworkChanged: true, artwork: Data([1,2,3]))] {
            await #expect(throws: (any Error).self) { try await service.save(trackID: UUID(), baseline: before, patch: patch) }
            #expect(try Data(contentsOf: url) == original)
            #expect(try await service.pendingRecovery() == nil)
        }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: url.path)
        await #expect(throws: (any Error).self) {
            try await service.save(trackID: UUID(), baseline: before, patch: TagPatch(fields: ["TITLE":"conflict"]))
        }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test("Unfinished transaction survives service recreation and blocks a second save")
    func recovery() async throws {
        let (url, service) = try setup("aac.m4a")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let before = try await service.read(url: url)
        let receipt = try await service.save(trackID: UUID(), baseline: before, patch: TagPatch(fields: ["TITLE":"saved"]))
        let restarted = TrackTagService(recoveryURL: url.deletingLastPathComponent().appendingPathComponent("recovery/pending.json"))
        #expect(try await restarted.pendingRecovery()?.id == receipt.id)
        let newBaseline = try await restarted.read(url: url)
        await #expect(throws: (any Error).self) {
            try await restarted.save(trackID: UUID(), baseline: newBaseline, patch: TagPatch(fields: ["TITLE":"blocked"]))
        }
        #expect(try await restarted.read(url: url).text(.title) == "saved")
        try await restarted.finishSave(receipt: receipt)
    }
    @Test("Failure at each transaction stage preserves source or recovery material", arguments: [TagSaveStage.copy, .write, .verify, .replace])
    func failures(stage: TagSaveStage) async throws {
        let (url, _) = try setup("aac.m4a")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = try Data(contentsOf: url)
        let service = TrackTagService(recoveryURL: url.deletingLastPathComponent().appendingPathComponent("pending.json"),
            beforeStage: { if $0 == stage { throw CocoaError(.fileWriteUnknown) } })
        let baseline = try await service.read(url: url)
        await #expect(throws: (any Error).self) {
            try await service.save(trackID: UUID(), baseline: baseline, patch: TagPatch(fields: ["TITLE":"new"]))
        }
        #expect(try Data(contentsOf: url) == original)
        if stage == .replace {
            let pending = try #require(try await service.pendingRecovery())
            #expect(FileManager.default.fileExists(atPath: pending.temporaryURL.path))
            try await service.finishSave(receipt: pending)
        } else { #expect(try await service.pendingRecovery() == nil) }
    }

    @Test("A retargeted library link cannot overwrite either file", arguments: [false, true])
    func changedLink(duringWrite: Bool) async throws {
        let (url, _) = try setup("aac.m4a")
        let dir = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = try Data(contentsOf: url)
        let other = dir.appending(path: "other.m4a")
        let link = dir.appending(path: "alias.m4a")
        try original.write(to: other)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        @Sendable func retarget() throws {
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        }
        let service = TrackTagService(recoveryURL: dir.appending(path: "pending.json")) { stage in
            if duringWrite && stage == .verify { try retarget() }
        }
        let baseline = try await service.read(url: link)
        if !duringWrite { try retarget() }
        await #expect(throws: TagEditError.conflict) {
            try await service.save(trackID: UUID(), baseline: baseline, patch: TagPatch(fields: ["TITLE": "Wrong file"]))
        }
        #expect(try Data(contentsOf: url) == original)
        #expect(try Data(contentsOf: other) == original)
        #expect(try await service.pendingRecovery() == nil)
    }

    @Test("External change during write prevents replacement")
    func conflictDuringSave() async throws {
        let (url, _) = try setup("aac.m4a")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = try Data(contentsOf: url)
        let service = TrackTagService(recoveryURL: url.deletingLastPathComponent().appendingPathComponent("pending.json"),
            beforeStage: { stage in
                if stage == .verify { try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: url.path) }
            })
        let baseline = try await service.read(url: url)
        await #expect(throws: (any Error).self) {
            try await service.save(trackID: UUID(), baseline: baseline, patch: TagPatch(fields: ["TITLE":"new"]))
        }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test("Read-only formats show all available fields and prefer the front cover")
    func readOnlyMetadata() async throws {
        let (url, service) = try setup("readonly.aiff")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = try Data(contentsOf: url)
        let snapshot = try await service.read(url: url)
        let expected: [TagField: String] = [
            .title: "Original", .artist: "Singer", .album: "Album", .albumArtist: "Band",
            .composer: "Composer", .genre: "Rock", .date: "2026-01-02", .trackNumber: "2",
            .trackTotal: "12", .discNumber: "1", .discTotal: "3", .comment: "Comment", .lyrics: "Lyrics",
        ]
        for (field, value) in expected {
            #expect(snapshot.text(field) == value)
            #expect(snapshot.isReadOnly(field))
        }
        let cover = try Data(contentsOf: Self.fixtures.appendingPathComponent("cover.png"))
        #expect(snapshot.pictures.count == 2)
        #expect(snapshot.artwork == cover)
        let playback = await FileMetadataReader().metadata(for: url, includingArtworkData: true)
        #expect(playback?.artworkData == cover)
        #expect(playback?.lyricsText == "Lyrics")
        await #expect(throws: TagEditError.unsupported) {
            try await service.save(trackID: UUID(), baseline: snapshot, patch: TagPatch(fields: ["TITLE": "changed"]))
        }
        #expect(try Data(contentsOf: url) == original)
        #expect(try await service.pendingRecovery() == nil)
    }

    @Test("Read-only file is rejected before creating recovery materials")
    func readOnly() async throws {
        let (url, service) = try setup("aac.m4a")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        let baseline = try await service.read(url: url)
        await #expect(throws: (any Error).self) { try await service.preflight(baseline: baseline) }
        #expect(try await service.pendingRecovery() == nil)
    }

    @Test("All scalar fields round trip and explicit deletion removes legacy values", arguments: names)
    func scalars(_ name: String) async throws {
        let (url, service) = try setup(name)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let fields = ["TITLE":"标题", "ALBUM":"新专辑", "ALBUMARTIST":"专辑艺术家", "COMPOSER":"作曲者", "GENRE":"测试流派",
                      "DATE":"2026-10-22", "TRACKNUMBER":"3", "TRACKTOTAL":"20", "DISCNUMBER":"1", "DISCTOTAL":"2", "COMMENT":"备注"]
        var baseline = try await service.read(url: url)
        let receipt = try await service.save(trackID: UUID(), baseline: baseline, patch: TagPatch(fields: fields))
        baseline = try await service.read(url: url)
        for (key, value) in fields { #expect(baseline.fields[key]?.first == value) }
        try await service.finishSave(receipt: receipt)
        let cleared = try await service.save(trackID: UUID(), baseline: baseline,
            patch: TagPatch(fields: fields.mapValues { _ in "" }))
        let after = try await service.read(url: url)
        for key in fields.keys {
            let value = after.fields[key]?.first ?? ""
            #expect(value.isEmpty)
        }
        try await service.finishSave(receipt: cleared)
    }

    @Test("ffprobe and decoded audio agree after editing", .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/local/bin/ffmpeg")), arguments: names)
    func independentValidation(_ name: String) async throws {
        let (url, service) = try setup(name)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let before = try command("ffmpeg", ["-v","error","-i",url.path,"-map","0:a:0","-f","hash","-hash","sha256","-"])
        let snapshot = try await service.read(url: url)
        let receipt = try await service.save(trackID: UUID(), baseline: snapshot,
            patch: TagPatch(fields: ["TITLE":"交叉验证", "LYRICS":"[00:01.00] 中文歌词"]))
        let after = try command("ffmpeg", ["-v","error","-i",url.path,"-map","0:a:0","-f","hash","-hash","sha256","-"])
        #expect(before == after)
        let probe = try command("ffprobe", ["-v","error","-show_format","-show_streams","-of","json",url.path])
        let json = try #require(try JSONSerialization.jsonObject(with: probe) as? [String: Any])
        let format = json["format"] as? [String: Any]
        let streams = json["streams"] as? [[String: Any]]
        let audio = streams?.first { $0["codec_type"] as? String == "audio" }
        let tags = try #require((format?["tags"] ?? audio?["tags"]) as? [String: String])
        #expect(tags.first { $0.key.lowercased() == "title" }?.value == "交叉验证")
        if ["vorbis.ogg", "opus.opus", "monkey.ape"].contains(name) {
            let gain = name == "opus.opus" ? "R128_TRACK_GAIN" : "REPLAYGAIN_TRACK_GAIN"
            #expect(tags[gain] == (name == "opus.opus" ? "-573" : "-3.0 dB"))
            #expect(tags["CUSTOM_KEEP"] == "untouched")
        }
        try await service.finishSave(receipt: receipt)
    }

    private func littleEndian<T: FixedWidthInteger>(_ number: T) -> Data {
        withUnsafeBytes(of: number.littleEndian) { Data($0) }
    }

    private func chunk(_ id: String, _ payload: Data) -> Data {
        var data = Data(id.utf8)
        data += littleEndian(UInt32(payload.count))
        data += payload
        if payload.count % 2 != 0 { data.append(0) }
        return data
    }

    // A short, mono 8 kHz stream with optional metadata before the samples.
    private func wave(extra: Data, format: UInt16 = 1, container: String = "RIFF") -> Data {
        let width: UInt16 = format == 3 ? 4 : 2
        var fmt = littleEndian(format) + littleEndian(UInt16(1))
        fmt += littleEndian(UInt32(8000)) + littleEndian(UInt32(8000) * UInt32(width))
        fmt += littleEndian(width) + littleEndian(width * 8)
        let samples = Data(repeating: 0, count: 800 * Int(width))
        var body = chunk("fmt ", fmt) + extra + chunk("data", samples)
        if container == "RIFF" { return chunk(container, Data("WAVE".utf8) + body) }
        var sizes = littleEndian(UInt64(40 + body.count)) + littleEndian(UInt64(samples.count))
        sizes += littleEndian(UInt64(800)) + littleEndian(UInt32(0))
        body = chunk("ds64", sizes) + body
        return Data(container.utf8) + littleEndian(UInt32.max) + Data("WAVE".utf8) + body
    }

    @Test("Adding WAVE ID3v2.4 preserves all existing chunks", arguments: [false, true])
    func addWaveMetadata(withSoftware: Bool) async throws {
        let (url, service) = try setup("pcm.wav")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let software = chunk("LIST", Data("INFO".utf8) + chunk("ISFT", Data("Recorder\0".utf8)))
        let original = wave(extra: (withSoftware ? software : Data()) + chunk("JUNK", Data([1, 2, 3])))
        try original.write(to: url)
        let baseline = try await service.read(url: url)
        let png = try Data(contentsOf: Self.fixtures.appendingPathComponent("cover.png"))
        let receipt = try await service.save(trackID: UUID(), baseline: baseline,
            patch: TagPatch(fields: ["TITLE": "录音", "LYRICS": "歌词"], artworkChanged: true, artwork: png))
        let bytes = try Data(contentsOf: url)
        #expect(bytes[8..<original.count] == original.dropFirst(8))
        #expect(bytes.range(of: Data("ID3\u{4}".utf8)) != nil)
        let snapshot = try await service.read(url: url)
        #expect(snapshot.text(.title) == "录音")
        #expect(snapshot.text(.lyrics) == "歌词")
        #expect(snapshot.artwork == png)
        try await service.finishSave(receipt: receipt)
    }

    @Test("WAVE metadata and non-PCM variants remain read-only", arguments: ["INFO", "iXML", "bext", "RF64", "BW64", "float"])
    func restrictedWaves(_ kind: String) async throws {
        let (url, service) = try setup("pcm.wav")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original: Data
        switch kind {
        case "INFO":
            let info = Data("INFO".utf8) + chunk("INAM", Data("Recording\0".utf8)) + chunk("IART", Data([0xE9, 0]))
            original = wave(extra: chunk("LIST", info))
        case "iXML": original = wave(extra: chunk("iXML", Data("<BWFXML/>\0\0".utf8)))
        case "bext": original = wave(extra: chunk("bext", Data(repeating: 0, count: 602)))
        case "float": original = wave(extra: Data(), format: 3)
        default: original = wave(extra: Data(), container: kind)
        }
        try original.write(to: url)
        let snapshot = try await service.read(url: url)
        if kind == "INFO" { #expect(snapshot.text(.title) == "Recording") }
        #expect(!snapshot.writableFormat)
        await #expect(throws: TagEditError.unsupported) {
            try await service.save(trackID: UUID(), baseline: snapshot, patch: TagPatch(fields: ["TITLE": "new"]))
        }
        #expect(try Data(contentsOf: url) == original)
        #expect(try await service.pendingRecovery() == nil)
    }

    @Test("APE aliases, combined disc values, binary items and ID3v1 fallback survive edits")
    func apeMetadata() async throws {
        let (url, service) = try setup("monkey.ape")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var original = try Data(contentsOf: url)
        var legacy = Data(repeating: 0, count: 128)
        legacy.replaceSubrange(0..<6, with: "TAGOld".utf8)
        original.append(legacy)
        try original.write(to: url)
        let before = try await service.read(url: url)
        #expect(before.text(.albumArtist) == "Band")
        #expect(before.text(.date) == "2026")
        #expect(before.values(.artist) == ["Artist A", "Artist B"])
        let receipt = try await service.save(trackID: UUID(), baseline: before,
            patch: TagPatch(fields: ["TITLE": "", "DISCTOTAL": "3", "TRACKNUMBER": "4"]))
        let after = try await service.read(url: url)
        #expect(after.text(.title).isEmpty)
        #expect(after.text(.discTotal) == "3" && after.text(.discNumber) == "1")
        #expect(after.text(.trackNumber) == "4" && after.text(.trackTotal) == "12")
        let binary = Data("Binary keep".utf8) + Data([0, 1, 2, 0, 5])
        #expect(try Data(contentsOf: url).range(of: binary) != nil)
        try await service.finishSave(receipt: receipt)
    }

    @Test("Ogg tag editing follows the stream codec", arguments: ["opus.opus", "vorbis.ogg"])
    func oggContainer(_ name: String) async throws {
        let (original, service) = try setup(name)
        defer { try? FileManager.default.removeItem(at: original.deletingLastPathComponent()) }
        let url = original.deletingPathExtension().appendingPathExtension(name == "opus.opus" ? "ogg" : "oga")
        try FileManager.default.moveItem(at: original, to: url)
        let baseline = try await service.read(url: url)
        let receipt = try await service.save(trackID: UUID(), baseline: baseline,
                                             patch: TagPatch(fields: ["LYRICS": "新歌词"]))
        let playback = await FileMetadataReader().metadata(for: url, includingArtworkData: true)
        #expect(playback?.lyricsText == "新歌词")
        #expect(playback?.artworkData == baseline.artwork)
        let codec = await TrackImportReader.read(url).format.codec
        #expect(codec == (name == "opus.opus" ? "Ogg Opus" : "Ogg Vorbis"))
        try await service.finishSave(receipt: receipt)
    }

    @Test("Ogg FLAC remains readable without enabling Vorbis or Opus writes")
    func oggFLACReadOnly() async throws {
        let (url, service) = try setup("flac.oga")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let snapshot = try await service.read(url: url)
        #expect(snapshot.text(.title) == "Ogg FLAC")
        #expect(!snapshot.writableFormat)
        await #expect(throws: TagEditError.unsupported) { try await service.preflight(baseline: snapshot) }
    }

    @Test("Embedded covers can be removed down to zero and added again", arguments: ["vorbis.ogg", "opus.opus", "monkey.ape"])
    func removeAndRestorePictures(_ name: String) async throws {
        let (url, service) = try setup(name)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var snapshot = try await service.read(url: url)
        let cover = try #require(snapshot.artwork)
        for count in [1, 0] {
            let saved = try await service.save(trackID: UUID(), baseline: snapshot,
                                               patch: TagPatch(artworkChanged: true))
            snapshot = try await service.read(url: url)
            #expect(snapshot.pictures.count == count)
            try await service.finishSave(receipt: saved)
        }
        let saved = try await service.save(trackID: UUID(), baseline: snapshot,
                                           patch: TagPatch(artworkChanged: true, artwork: cover))
        let restored = try await service.read(url: url)
        #expect(restored.artwork == cover)
        #expect(restored.pictures.map(\.type) == [3])
        try await service.finishSave(receipt: saved)
    }

    private func command(_ name: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/local/bin/" + name)
        process.arguments = arguments
        let pipe = Pipe(); process.standardOutput = pipe
        try process.run()
        let result = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return result
    }

    @Test("Native synchronized lyrics are displayed without allowing destructive conversion")
    func structuredLyrics() async throws {
        let (url, service) = try setup("synchronized-lyrics.mp3")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let snapshot = try await service.read(url: url)
        #expect(snapshot.text(.lyrics) == "Synchronized text")
        #expect(snapshot.hasSynchronizedLyrics)
        #expect(snapshot.isReadOnly(.lyrics))
        await #expect(throws: (any Error).self) {
            try await service.save(trackID: UUID(), baseline: snapshot, patch: TagPatch(fields: ["LYRICS":"replace"]))
        }
        let receipt = try await service.save(trackID: UUID(), baseline: snapshot, patch: TagPatch(fields: ["TITLE":"changed"]))
        #expect(try await service.read(url: url).text(.lyrics) == "Synchronized text")
        try await service.finishSave(receipt: receipt)
    }

}
