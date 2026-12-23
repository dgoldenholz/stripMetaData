import Foundation

/// Lossless metadata removal for HEIC/AVIF (ISO boxes), DNG (TIFF tags) and SVG (XML).
/// Anything unexpected throws, and the caller decides what to do instead.

// MARK: - HEIC, HEIF, AVIF

enum HEIF {
    private struct Box {
        let type: String
        let start: Int, body: Int, end: Int
    }
    private struct Item {
        let id: Int
        let raw: Range<Int>       // its bytes inside iloc
        let method: Int
        var extents: [Range<Int>] // absolute for method 0, relative to idat for method 1
    }

    // Everything else (Exif, XMP, C2PA and other blobs) is removed.
    private static let imageItems: Set<String> = [
        "hvc1", "hev1", "lhv1", "hvt1", "av01", "avc1", "vvc1", "jpeg", "j2k1", "unci",
        "grid", "iden", "iovl", "tmap", // tmap holds the HDR gain map settings
    ]
    private static let odd = StripError("unusual HEIF layout")

    private static func int(_ b: [UInt8], _ at: Int, _ size: Int) throws -> Int {
        guard at >= 0, size <= 8, at + size <= b.count else { throw odd }
        let value = b[at..<(at + size)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard value < UInt64(1) << 48 else { throw odd }
        return Int(value)
    }

    private static func bytes(_ value: Int, _ size: Int) -> [UInt8] {
        (0..<size).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    private static func boxes(_ b: [UInt8], _ range: Range<Int>) throws -> [Box] {
        var result: [Box] = []
        var i = range.lowerBound
        while i < range.upperBound {
            guard i + 8 <= range.upperBound else { throw odd }
            var size = try int(b, i, 4)
            var header = 8
            if size == 1 { size = try int(b, i + 8, 8); header = 16 }
            if size == 0 { size = range.upperBound - i }
            guard size >= header, i + size <= range.upperBound else { throw odd }
            result.append(Box(type: String(decoding: b[(i + 4)..<(i + 8)], as: UTF8.self), start: i, body: i + header, end: i + size))
            i += size
        }
        return result
    }

    private static func make(_ type: String, _ body: [UInt8]) -> [UInt8] { bytes(body.count + 8, 4) + Array(type.utf8) + body }

    private static func zero(_ b: inout [UInt8], _ range: Range<Int>) {
        for i in range { b[i] = 0 }
    }

    /// Turns a box into empty padding of the same size, so no offsets move.
    private static func blank(_ b: inout [UInt8], _ box: Box) {
        b.replaceSubrange((box.start + 4)..<(box.start + 8), with: Array("free".utf8))
        zero(&b, box.body..<box.end)
    }

    static func strip(_ input: [UInt8], headroom: [Int: Double]) throws -> Data {
        var b = input
        let top = try boxes(b, 0..<b.count)
        guard top.first?.type == "ftyp", let meta = top.first(where: { $0.type == "meta" }) else { throw odd }
        let children = try boxes(b, (meta.body + 4)..<meta.end)
        func child(_ type: String) -> Box? { children.first { $0.type == type } }
        guard let iinf = child("iinf"), let iloc = child("iloc") else { throw odd }

        // Which items go?
        var removed: Set<Int> = []
        var info: [(id: Int, type: String, bytes: [UInt8])] = []
        let wideCount = b[iinf.body] != 0
        for infe in try boxes(b, (iinf.body + (wideCount ? 8 : 6))..<iinf.end) {
            let version = try int(b, infe.body, 1)
            guard infe.type == "infe", version == 2 || version == 3 else { throw odd }
            let idSize = version == 2 ? 2 : 4
            let id = try int(b, infe.body + 4, idSize)
            let typeAt = infe.body + 4 + idSize + 2
            guard typeAt + 4 <= infe.end else { throw odd }
            let type = String(decoding: b[typeAt..<(typeAt + 4)], as: UTF8.self)
            if imageItems.contains(type) { zero(&b, (typeAt + 4)..<infe.end) } else { removed.insert(id) } // clears the free-text name
            info.append((id, type, Array(b[infe.start..<infe.end])))
        }

        // Where does each item's data live?
        let version = try int(b, iloc.body, 1)
        guard version <= 2 else { throw odd }
        let sizes = try int(b, iloc.body + 4, 2)
        let offsetSize = sizes >> 12, lengthSize = sizes >> 8 & 15, baseSize = sizes >> 4 & 15
        let indexSize = version == 0 ? 0 : sizes & 15
        let idSize = version == 2 ? 4 : 2
        var at = iloc.body + 6
        func read(_ size: Int) throws -> Int {
            defer { at += size }
            guard at + size <= iloc.end else { throw odd }
            return try int(b, at, size)
        }
        var items: [Item] = []
        for _ in 0..<(try read(idSize)) {
            let start = at
            let id = try read(idSize)
            let method = version == 0 ? 0 : try read(2) & 15
            let reference = try read(2)
            let base = try read(baseSize)
            var extents: [Range<Int>] = []
            for _ in 0..<(try read(2)) {
                _ = try read(indexSize)
                let offset = base + (try read(offsetSize)), length = try read(lengthSize)
                guard length > 0 else { throw odd }
                extents.append(offset..<(offset + length))
            }
            guard method <= 1, reference == 0 else { throw odd }
            items.append(Item(id: id, raw: start..<at, method: method, extents: extents))
        }
        if let idat = child("idat") {
            for i in items.indices where items[i].method == 1 {
                items[i].extents = items[i].extents.map { ($0.lowerBound + idat.body)..<($0.upperBound + idat.body) }
                guard items[i].extents.allSatisfy({ $0.upperBound <= idat.end }) else { throw odd }
            }
        }
        guard items.allSatisfy({ $0.extents.allSatisfy { $0.upperBound <= b.count } }) else { throw odd }

        // An Apple gain map needs two small notes to display. Swap in new ones that hold nothing else.
        var replacements: [(range: Range<Int>, bytes: [UInt8])] = []
        for entry in info where removed.contains(entry.id) {
            guard let item = items.first(where: { $0.id == entry.id }), item.extents.count == 1, let extent = item.extents.first else { continue }
            var note: [UInt8]?
            var padding: UInt8 = 0
            if entry.type == "Exif", !headroom.isEmpty, !replacements.contains(where: { $0.bytes.first == 0 }) {
                note = DisplayTags.exif(orientation: nil, headroom: headroom).map { [0, 0, 0, 6] + Array("Exif\0\0".utf8) + $0 }
            } else if entry.type == "mime" {
                note = DisplayTags.gainMapXMP(Data(b[extent]))
                padding = UInt8(ascii: " ")
            }
            guard let note, note.count <= extent.count else { continue }
            replacements.append((extent, note + [UInt8](repeating: padding, count: extent.count - note.count)))
            removed.remove(entry.id)
        }
        let kept = items.filter { !removed.contains($0.id) }
        let keptInfo = info.filter { !removed.contains($0.id) }

        // Erase the removed items' data, and any leftovers nothing points to.
        let original = b
        let isSequence = top.contains { $0.type == "moov" }
        for item in items where removed.contains(item.id) { for extent in item.extents { zero(&b, extent) } }
        if !isSequence {
            for box in top where box.type == "mdat" { zero(&b, box.body..<box.end) }
        }
        for item in kept { for e in item.extents { b.replaceSubrange(e, with: original[e]) } }
        for (range, bytes) in replacements { b.replaceSubrange(range, with: bytes) }
        for box in top where !["ftyp", "meta", "mdat", "moov", "moof"].contains(box.type) { blank(&b, box) }
        for box in top where box.type == "moov" { try cleanMovie(&b, box) }

        // Descriptions and dates can also be stored as item properties.
        if let iprp = child("iprp") {
            for ipco in try boxes(b, iprp.body..<iprp.end) where ipco.type == "ipco" {
                for property in try boxes(b, ipco.body..<ipco.end) where ["udes", "crtt", "mdft", "uuid"].contains(property.type) {
                    blank(&b, property)
                }
            }
        }

        // Rebuild the index without the removed items.
        var newMeta = Array(b[meta.body..<(meta.body + 4)])
        for box in children {
            switch box.type {
            case "iinf":
                newMeta += make("iinf", Array(b[iinf.body..<(iinf.body + 4)]) + bytes(keptInfo.count, wideCount ? 4 : 2) + keptInfo.flatMap(\.bytes))
            case "iloc":
                newMeta += make("iloc", Array(b[iloc.body..<(iloc.body + 6)]) + bytes(kept.count, idSize) + kept.flatMap { b[$0.raw] })
            case "iref":
                let size = b[box.body] == 0 ? 2 : 4
                var body = Array(b[box.body..<(box.body + 4)])
                for ref in try boxes(b, (box.body + 4)..<box.end) where !removed.contains(try int(b, ref.body, size)) {
                    let targets = try stride(from: ref.body + size + 2, to: ref.end, by: size).map { try int(b, $0, size) }
                    guard removed.isDisjoint(with: targets) else { throw odd }
                    body += b[ref.start..<ref.end]
                }
                newMeta += make("iref", body)
            case "hdlr", "dinf", "pitm", "iprp", "idat", "grpl", "ipro":
                newMeta += b[box.start..<box.end]
            default:
                break
            }
        }
        // Pad to the old size so that the offsets to pixel data stay valid.
        var replacement = make("meta", newMeta)
        let spare = (meta.end - meta.start) - replacement.count
        guard spare == 0 || spare >= 8 else { throw odd }
        if spare > 0 { replacement += make("free", [UInt8](repeating: 0, count: spare - 8)) }
        b.replaceSubrange(meta.start..<meta.end, with: replacement)
        return Data(b)
    }

    /// Image sequences: blank user data and zero the creation dates.
    private static func cleanMovie(_ b: inout [UInt8], _ parent: Box) throws {
        for box in try boxes(b, parent.body..<parent.end) {
            switch box.type {
            case "trak", "mdia": try cleanMovie(&b, box)
            case "udta", "meta", "uuid": blank(&b, box)
            case "mvhd", "tkhd", "mdhd":
                let dates = (box.body + 4)..<(box.body + (b[box.body] == 1 ? 20 : 12))
                guard dates.upperBound <= box.end else { throw odd }
                zero(&b, dates)
            default: break
            }
        }
    }
}

// MARK: - DNG, including Apple ProRAW

enum DNG {
    /// Tags needed to find, decode and color the image.
    private static func keep(_ tag: Int) -> Bool {
        switch tag {
        case 254...259, 262, 266, 273, 274, 277...279, 282...284, 296, 301, 317...325, 330, 338, 339, 347,
             512...515, 519...521, 529...532, 33421, 33422, 34675:
            return true
        case 50708, 50709: // camera model. Required by the format, so the text is replaced instead
            return true
        case 50735, 50736, 50740, 50741, 50781, 50827, 50828, // serial number, lens, maker data, raw ID, original file
             50966...50969, 50971, 50972, 51043...51088, 51092...51106, 51111, 52548: // preview app and date, reel, digests
            return false
        case 50706...51125, 52525...52600:
            return true
        default:
            return false
        }
    }

    /// `iso` and `keepingModel` put back details that macOS needs to render some files correctly.
    static func strip(_ input: [UInt8], headroom: [Int: Double], iso: Int?, keepingModel: Bool) throws -> Data {
        let damaged = StripError("damaged or unusual DNG, left out")
        var b = input
        guard b.count > 8, b.starts(with: [0x49, 0x49, 42, 0]) || b.starts(with: [0x4D, 0x4D, 0, 42]) else { throw damaged }
        let little = b[0] == 0x49

        func int(_ at: Int, _ size: Int) throws -> Int {
            guard at >= 0, at + size <= b.count else { throw damaged }
            return (0..<size).reduce(0) { $0 | Int(b[at + $1]) << (8 * (little ? $1 : size - 1 - $1)) }
        }
        func valueRange(_ entry: Int) throws -> Range<Int> {
            let unit = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8, 13: 4][try int(entry + 2, 2)] ?? 1
            let size = try int(entry + 4, 4) * unit
            let start = size <= 4 ? entry + 8 : try int(entry + 8, 4)
            guard start + size <= b.count else { throw damaged }
            return start..<(start + size)
        }
        func values(_ entry: Int) throws -> [Int] {
            let size = try int(entry + 2, 2) == 3 ? 2 : 4
            let range = try valueRange(entry)
            return try stride(from: range.lowerBound, to: range.upperBound - size + 1, by: size).map { try int($0, size) }
        }
        func fill(_ range: Range<Int>, _ byte: UInt8 = 0) { for i in range { b[i] = byte } }

        func bytes(_ value: Int, _ size: Int) -> [UInt8] {
            (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * (little ? $0 : size - 1 - $0))) }
        }

        // The replacement Exif directory goes at the end of the file.
        let newExif = b.count + b.count % 2
        var exif: [UInt8] = []
        if iso != nil || !headroom.isEmpty {
            let count = (iso == nil ? 0 : 1) + (headroom.isEmpty ? 0 : 1)
            exif = bytes(count, 2)
            if let iso { exif += bytes(34855, 2) + bytes(3, 2) + bytes(1, 4) + bytes(iso, 2) + [0, 0] }
            let note = headroom.isEmpty ? [] : DisplayTags.makerNote(headroom)
            if !note.isEmpty { exif += bytes(37500, 2) + bytes(7, 2) + bytes(note.count, 4) + bytes(newExif + 2 + 12 * count + 4, 4) }
            exif += bytes(0, 4) + note
        }
        var linked = false

        var seen: Set<Int> = []
        /// Erases a whole Exif, GPS or similar directory.
        func erase(_ offset: Int) throws {
            guard offset != 0, seen.insert(offset).inserted else { return }
            let count = try int(offset, 2)
            guard offset + 6 + 12 * count <= b.count else { throw damaged }
            for n in 0..<count {
                let entry = offset + 2 + 12 * n
                if try int(entry, 2) == 40965 { for child in try values(entry) { try erase(child) } }
                fill(try valueRange(entry))
            }
            fill(offset..<(offset + 6 + 12 * count))
        }
        /// Embedded preview JPEGs can have Exif of their own.
        func cleanPreview(_ range: Range<Int>) throws {
            guard range.count > 4, range.upperBound <= b.count, b[range.lowerBound] == 0xFF, b[range.lowerBound + 1] == 0xD8 else { return }
            let marker = b[range.lowerBound + 3]
            guard (0xE0...0xEF).contains(marker) || marker == 0xFE else { return } // sensor data has none of these
            let clean = [UInt8](try JPEG.strip(Array(b[range]), orientation: 1, headroom: [:]))
            guard clean.count <= range.count else { throw damaged }
            b.replaceSubrange(range, with: clean + [UInt8](repeating: 0, count: range.count - clean.count))
        }
        func clean(_ offset: Int) throws {
            guard offset != 0, seen.insert(offset).inserted else { return }
            let count = try int(offset, 2)
            let end = offset + 2 + 12 * count
            guard end + 4 <= b.count else { throw damaged }
            var kept: [UInt8] = []
            var starts: [Int] = [], lengths: [Int] = []
            for n in 0..<count {
                let entry = offset + 2 + 12 * n
                let tag = try int(entry, 2)
                switch tag {
                case 330: for child in try values(entry) { try clean(child) }
                case 34665, 34853, 40965:
                    for child in try values(entry) { try erase(child) }
                    if tag == 34665, !exif.isEmpty, !linked {
                        linked = true
                        kept += bytes(34665, 2) + bytes(4, 2) + bytes(1, 4) + bytes(newExif, 4)
                    }
                case 273, 324, 513: starts += try values(entry)
                case 279, 325, 514: lengths += try values(entry)
                case 50708 where !keepingModel, 50709 where !keepingModel:
                    let text = try valueRange(entry)
                    if text.count > 1 { fill(text.dropLast(), UInt8(ascii: "X")) }
                default: break
                }
                if keep(tag) { kept += b[entry..<(entry + 12)] } else { fill(try valueRange(entry)) }
            }
            for (start, length) in zip(starts, lengths) { try cleanPreview(start..<(start + length)) }

            let next = Array(b[end..<(end + 4)])
            let keptCount = kept.count / 12
            let countBytes = [UInt8(keptCount & 255), UInt8(keptCount >> 8)]
            let directory = (little ? countBytes : countBytes.reversed()) + kept + next
            fill(offset..<(end + 4))
            b.replaceSubrange(offset..<(offset + directory.count), with: directory)
            try clean(next.enumerated().reduce(0) { $0 | Int($1.element) << (8 * (little ? $1.offset : 3 - $1.offset)) })
        }
        try clean(try int(4, 4))
        if linked { b += [UInt8](repeating: 0, count: newExif - b.count) + exif }
        return Data(b)
    }
}

// MARK: - SVG

enum SVG {
    static func strip(_ data: Data) throws -> Data {
        guard let document = try? XMLDocument(data: data, options: [.nodePreserveWhitespace, .nodePreserveCDATA, .nodeLoadExternalEntitiesNever]),
              let root = document.rootElement(), root.localName == "svg"
        else { throw StripError("not a readable image, left out") }
        for node in document.children ?? [] where node.kind == .comment || node.kind == .processingInstruction { node.detach() }
        try clean(root)
        return document.xmlData(options: [.nodePreserveWhitespace, .nodePreserveCDATA])
    }

    private static func isEditorData(_ node: XMLNode) -> Bool {
        let name = node.name ?? ""
        return ["inkscape:", "sodipodi:", "rdf:", "dc:", "cc:", "xmp:", "i:"].contains { name.hasPrefix($0) }
    }

    private static func clean(_ element: XMLElement) throws {
        for attribute in element.attributes ?? [] {
            let name = attribute.name ?? ""
            if isEditorData(attribute) || name.hasPrefix("data-") {
                element.removeAttribute(forName: name)
            } else if name == "href" || name == "xlink:href", let value = attribute.stringValue, value.hasPrefix("data:image/"),
                      let comma = value.firstIndex(of: ","), value[..<comma].hasSuffix(";base64") {
                // A picture embedded in the drawing has metadata of its own.
                guard let picture = Data(base64Encoded: String(value[value.index(after: comma)...]), options: .ignoreUnknownCharacters) else {
                    throw StripError("contains an unreadable embedded picture, left out")
                }
                let result = try ImageStripper.strip(picture)
                let header = result.addedExtension == nil ? String(value[..<comma]) : "data:image/png;base64"
                attribute.stringValue = header + "," + result.data.base64EncodedString()
            }
        }
        for child in element.children ?? [] {
            if child.kind == .comment || child.kind == .processingInstruction {
                child.detach()
            } else if let child = child as? XMLElement {
                if isEditorData(child) || ["metadata", "title", "desc"].contains(child.localName ?? "") { child.detach() } else { try clean(child) }
            }
        }
    }
}
