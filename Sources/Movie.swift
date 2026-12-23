import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Removes metadata from MOV, MP4, M4V and 3GP without recompressing.
///
/// The app edits a copy in place: metadata boxes become blank padding of the same
/// size, so nothing moves. Only the index is loaded into memory, so file size doesn't matter.
enum Movie {
    private struct Box {
        let type: String
        let start: Int, body: Int, end: Int
    }
    private static let odd = StripError("damaged or unusual video, left out")
    private static let keptTracks: Set<String> = ["vide", "auxv", "soun", "sbtl", "subt", "text", "clcp"]

    static func matches(_ url: URL) -> Bool {
        if UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true { return true }
        guard !(UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false),
              let file = try? FileHandle(forReadingFrom: url), let head = try? file.read(upToCount: 12), head.count == 12 else { return false }
        let type = String(decoding: head[4..<8], as: UTF8.self), brand = String(decoding: head[8..<12], as: UTF8.self)
        let imageBrands = ["heic", "heix", "heim", "heis", "hevc", "hevx", "mif1", "msf1", "mif2", "avif", "avis", "crx "]
        return type == "moov" || (type == "ftyp" && !imageBrands.contains(brand))
    }

    static func strip(_ source: URL, to destination: URL) throws {
        let fm = FileManager.default
        // Work under a hidden name, so an interrupted run never leaves a half-cleaned stripped_ file.
        let work = destination.deletingLastPathComponent()
            .appendingPathComponent(".stripping-\(UUID().uuidString)").appendingPathExtension(destination.pathExtension)
        defer { try? fm.removeItem(at: work) }
        try fm.copyItem(at: source, to: work)
        try forgetFileAttributes(work)
        try edit(work)
        try verify(work, against: source)
        try fm.setAttributes([.creationDate: Date(), .modificationDate: Date()], ofItemAtPath: work.path)
        try fm.moveItem(at: work, to: destination)
    }

    /// The copy inherits Finder tags, comments and download addresses from the original.
    private static func forgetFileAttributes(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o644, .immutable: false], ofItemAtPath: url.path)
        let size = listxattr(url.path, nil, 0, 0)
        guard size > 0 else { return }
        var names = [UInt8](repeating: 0, count: size)
        let used = names.withUnsafeMutableBytes { listxattr(url.path, $0.baseAddress!.assumingMemoryBound(to: CChar.self), size, 0) }
        for name in names.prefix(max(used, 0)).split(separator: 0) { removexattr(url.path, String(decoding: name, as: UTF8.self), 0) }
    }

    // MARK: Box editing

    private static func int(_ b: [UInt8], _ at: Int, _ size: Int) throws -> Int {
        guard at >= 0, at + size <= b.count else { throw odd }
        let value = b[at..<(at + size)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard value < UInt64(1) << 60 else { throw odd }
        return Int(value)
    }

    private static func boxes(_ b: [UInt8], _ range: Range<Int>) throws -> [Box] {
        var result: [Box] = []
        var i = range.lowerBound
        while i + 8 <= range.upperBound {
            var size = try int(b, i, 4), header = 8
            if size == 0 { break } // QuickTime ends some lists with a zero
            if size == 1 { size = try int(b, i + 8, 8); header = 16 }
            guard size >= header, i + size <= range.upperBound else { throw odd }
            result.append(Box(type: String(decoding: b[(i + 4)..<(i + 8)], as: UTF8.self), start: i, body: i + header, end: i + size))
            i += size
        }
        return result
    }

    private static func zero(_ b: inout [UInt8], _ range: Range<Int>) { for i in range { b[i] = 0 } }

    private static func blank(_ b: inout [UInt8], _ box: Box) {
        b.replaceSubrange((box.start + 4)..<(box.start + 8), with: Array("free".utf8))
        zero(&b, box.body..<box.end)
    }

    private static func edit(_ url: URL) throws {
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let fileSize = Int(try file.seekToEnd())

        // Top level, reading only the headers.
        var top: [Box] = []
        var i = 0
        while i + 8 <= fileSize {
            try file.seek(toOffset: UInt64(i))
            let head = [UInt8](try file.read(upToCount: 16) ?? Data())
            var size = try int(head, 0, 4), header = 8
            if size == 1 { size = try int(head, 8, 8); header = 16 }
            if size == 0 { size = fileSize - i }
            guard size >= header, i + size <= fileSize else { throw odd }
            top.append(Box(type: String(decoding: head[4..<8], as: UTF8.self), start: i, body: i + header, end: i + size))
            i += size
        }
        let movies = top.filter { $0.type == "moov" }
        guard movies.count == 1, let movie = movies.first, movie.end - movie.start < 1 << 30 else { throw odd }

        try file.seek(toOffset: UInt64(movie.start))
        var b = [UInt8](try file.read(upToCount: movie.end - movie.start) ?? Data())
        let root = try boxes(b, 0..<b.count)
        guard let moov = root.first else { throw odd }
        let (samples, removedTracks) = try cleanMovie(&b, moov)

        let fragmented = top.contains { $0.type == "moof" }
        if fragmented && removedTracks { throw StripError("streaming-style video with a metadata track, left out") }
        try file.seek(toOffset: UInt64(movie.start))
        try file.write(contentsOf: Data(b))

        func erase(_ range: Range<Int>) throws {
            var at = range.lowerBound
            try file.seek(toOffset: UInt64(at))
            while at < range.upperBound {
                let count = min(1 << 20, range.upperBound - at)
                try file.write(contentsOf: Data(count: count))
                at += count
            }
        }
        for box in top {
            switch box.type {
            case "ftyp", "moov", "moof", "mfra", "sidx", "styp", "wide": break
            case "mdat":
                // Erase whatever no picture or sound track uses: GPS logs, metadata tracks, trimmed-off parts.
                if fragmented { break }
                var at = box.body
                for used in samples where used.upperBound > box.body && used.lowerBound < box.end {
                    if used.lowerBound > at { try erase(at..<used.lowerBound) }
                    at = max(at, used.upperBound)
                }
                if at < box.end { try erase(at..<box.end) }
            default:
                try file.seek(toOffset: UInt64(box.start + 4))
                try file.write(contentsOf: Data("free".utf8))
                try erase(box.body..<box.end)
            }
        }
        if i < fileSize { try erase(i..<fileSize) }
        try file.synchronize()
    }

    /// Cleans the index. Returns the file ranges that hold pictures and sound, in order.
    private static func cleanMovie(_ b: inout [UInt8], _ moov: Box) throws -> (samples: [Range<Int>], removedTracks: Bool) {
        var samples: [Range<Int>] = []
        var removed: Set<Int> = []
        var references: [Box] = []
        for box in try boxes(b, moov.body..<moov.end) {
            switch box.type {
            case "mvhd": try zeroDates(&b, box)
            case "mvex": break
            case "trak":
                let parts = try boxes(b, box.body..<box.end)
                guard let header = parts.first(where: { $0.type == "tkhd" }), let media = parts.first(where: { $0.type == "mdia" }) else { throw odd }
                let mediaParts = try boxes(b, media.body..<media.end)
                guard let handler = mediaParts.first(where: { $0.type == "hdlr" }), handler.end >= handler.body + 24 else { throw odd }
                let kind = String(decoding: b[(handler.body + 8)..<(handler.body + 12)], as: UTF8.self)
                guard keptTracks.contains(kind) else {
                    removed.insert(try int(b, header.body + (b[header.body] == 1 ? 20 : 12), 4))
                    blank(&b, box)
                    continue
                }
                for part in parts {
                    switch part.type {
                    case "tkhd": try zeroDates(&b, part)
                    case "tref": references += try boxes(b, part.body..<part.end)
                    case "mdia", "edts", "tapt", "clip", "matt", "load", "txas", "tagc": break
                    default: blank(&b, part)
                    }
                }
                for part in mediaParts {
                    switch part.type {
                    case "mdhd": try zeroDates(&b, part)
                    case "hdlr": zero(&b, (part.body + 24)..<part.end) // free-text name
                    case "elng": break
                    case "minf": samples += try cleanMedia(&b, part, isVideo: kind == "vide" || kind == "auxv")
                    default: blank(&b, part)
                    }
                }
            case "cmov": throw odd // compressed index, not seen since the 1990s
            default: blank(&b, box)
            }
        }
        for reference in references {
            let targets = try stride(from: reference.body, to: reference.end - 3, by: 4).map { try int(b, $0, 4) }
            if !removed.isDisjoint(with: targets) { blank(&b, reference) }
        }
        return (samples.sorted { $0.lowerBound < $1.lowerBound }, !removed.isEmpty)
    }

    private static func zeroDates(_ b: inout [UInt8], _ box: Box) throws {
        let dates = (box.body + 4)..<(box.body + (b[box.body] == 1 ? 20 : 12))
        guard dates.upperBound <= box.end else { throw odd }
        zero(&b, dates)
    }

    private static func cleanMedia(_ b: inout [UInt8], _ minf: Box, isVideo: Bool) throws -> [Range<Int>] {
        for box in try boxes(b, minf.body..<minf.end) {
            if box.type == "hdlr", box.end >= box.body + 24 { zero(&b, (box.body + 24)..<box.end) }
            if ["udta", "meta", "uuid"].contains(box.type) { blank(&b, box) }
        }
        guard let stbl = try boxes(b, minf.body..<minf.end).first(where: { $0.type == "stbl" }) else { throw odd }
        let tables = try boxes(b, stbl.body..<stbl.end)
        for box in tables where ["udta", "meta", "uuid"].contains(box.type) { blank(&b, box) }
        func table(_ name: String) -> Box? { tables.first { $0.type == name } }

        if isVideo, let descriptions = table("stsd") {
            for entry in try boxes(b, (descriptions.body + 8)..<descriptions.end) where entry.end >= entry.start + 82 {
                zero(&b, (entry.start + 20)..<(entry.start + 24)) // encoder vendor
                zero(&b, (entry.start + 50)..<(entry.start + 82)) // encoder name
            }
        }

        guard let sizes = table("stsz"), let chunkMap = table("stsc"), let offsets = table("stco") ?? table("co64") else { throw odd }
        let wide = offsets.type == "co64" ? 8 : 4
        let chunkCount = try int(b, offsets.body + 4, 4)
        let fixedSize = try int(b, sizes.body + 4, 4), sampleCount = try int(b, sizes.body + 8, 4)
        let runs = try int(b, chunkMap.body + 4, 4)
        guard offsets.body + 8 + chunkCount * wide <= offsets.end, chunkMap.body + 8 + runs * 12 <= chunkMap.end,
              fixedSize != 0 || sizes.body + 12 + sampleCount * 4 <= sizes.end else { throw odd }
        // Older QuickTime sound tables give a placeholder sample size, so take the
        // larger of that and the size worked out from the sound format.
        var result: [Range<Int>] = []
        var sample = 0, run = 0
        for chunk in 0..<chunkCount {
            while run + 1 < runs, try int(b, chunkMap.body + 8 + (run + 1) * 12, 4) <= chunk + 1 { run += 1 }
            let perChunk = try int(b, chunkMap.body + 8 + run * 12 + 4, 4)
            let start = try int(b, offsets.body + 8 + chunk * wide, wide)
            var length = 0
            if fixedSize != 0 {
                length = perChunk * fixedSize
                if !isVideo { length = max(length, try uncompressedLength(b, table("stsd"), samples: perChunk)) }
            } else {
                for n in sample..<min(sample + perChunk, sampleCount) { length += try int(b, sizes.body + 12 + n * 4, 4) }
            }
            sample += perChunk
            result.append(start..<(start + length))
        }
        return result
    }

    /// QuickTime sound with fixed-size samples: bytes for a chunk, from the sound description.
    private static func uncompressedLength(_ b: [UInt8], _ stsd: Box?, samples: Int) throws -> Int {
        guard let stsd, let entry = try boxes(b, (stsd.body + 8)..<stsd.end).first, entry.end >= entry.start + 36 else { throw odd }
        let version = try int(b, entry.start + 16, 2)
        let channels = try int(b, entry.start + 24, 2), bits = try int(b, entry.start + 26, 2)
        if version == 1, entry.end >= entry.start + 52 {
            let samplesPerPacket = try int(b, entry.start + 36, 4), bytesPerFrame = try int(b, entry.start + 44, 4)
            if samplesPerPacket > 0 { return (samples + samplesPerPacket - 1) / samplesPerPacket * bytesPerFrame }
        }
        if version == 2, entry.end >= entry.start + 72 {
            let bytesPerPacket = try int(b, entry.start + 64, 4), framesPerPacket = try int(b, entry.start + 68, 4)
            if framesPerPacket > 0 { return (samples + framesPerPacket - 1) / framesPerPacket * bytesPerPacket }
        }
        return samples * channels * ((bits + 7) / 8)
    }

    // MARK: Checking

    private struct Summary {
        var video = 0, audio = 0, duration = 0.0, metadata = 0, frame = false
    }

    private static func summary(_ url: URL) throws -> Summary {
        final class Holder: @unchecked Sendable { var result: Swift.Result<Summary, Error> = .failure(StripError("unreadable")) }
        let holder = Holder(), done = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let asset = AVURLAsset(url: url)
                var s = Summary()
                s.video = try await asset.loadTracks(withMediaType: .video).count
                s.audio = try await asset.loadTracks(withMediaType: .audio).count
                s.duration = try await asset.load(.duration).seconds
                for format in try await asset.load(.availableMetadataFormats) { s.metadata += try await asset.loadMetadata(for: format).count }
                let generator = AVAssetImageGenerator(asset: asset)
                generator.maximumSize = CGSize(width: 64, height: 64)
                if s.video > 0 { s.frame = (try? await generator.image(at: .zero)) != nil }
                holder.result = .success(s)
            } catch { holder.result = .failure(error) }
            done.signal()
        }
        done.wait()
        return try holder.result.get()
    }

    private static func verify(_ copy: URL, against source: URL) throws {
        let before: Summary
        do { before = try summary(source) } catch { throw StripError("macOS cannot read this video, left out") }
        guard let after = try? summary(copy), after.video == before.video, after.audio == before.audio,
              abs(after.duration - before.duration) < 0.05, after.frame || !before.frame
        else { throw StripError("the stripped copy was unreadable, left out") }
        guard after.metadata == 0 else { throw StripError("metadata could not be fully removed, left out") }
    }
}
