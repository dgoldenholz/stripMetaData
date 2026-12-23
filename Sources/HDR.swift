import Foundation

/// The few display settings that have to be written back so a clean picture still
/// looks right: rotation, and how bright an HDR gain map should get.
enum DisplayTags {
    static let isoGainMap = Array("urn:iso:std:iso:ts:21496:-1\0".utf8)
    private static let gainMapNamespaces = [
        "http://ns.adobe.com/hdr-gain-map/1.0/": "hdrgm",
        "http://ns.apple.com/HDRGainMap/1.0/": "HDRGainMap",
        "http://ns.apple.com/pixeldatainfo/1.0/": "apdi",
    ]

    private static func be(_ value: Int, _ size: Int) -> [UInt8] {
        (0..<size).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    /// macOS reads headroom for iPhone photos only from Apple maker note tags 33 and 48.
    static func makerNote(_ headroom: [Int: Double]) -> [UInt8] {
        let tags = headroom.keys.sorted()
        var note = Array("Apple iOS\0\0\u{1}MM".utf8) + be(tags.count, 2)
        let valuesAt = note.count + 12 * tags.count + 4
        for (n, tag) in tags.enumerated() { note += be(tag, 2) + be(10, 2) + be(1, 4) + be(valuesAt + 8 * n, 4) }
        note += be(0, 4)
        for tag in tags { note += be(Int((headroom[tag]! * 1_000_000).rounded()), 4) + be(1_000_000, 4) }
        return note
    }

    /// A new Exif block with nothing but the rotation and the HDR headroom.
    static func exif(orientation: Int?, headroom: [Int: Double]) -> [UInt8]? {
        guard orientation != nil || !headroom.isEmpty else { return nil }
        let entries = (orientation == nil ? 0 : 1) + (headroom.isEmpty ? 0 : 1)
        var out: [UInt8] = [0x4D, 0x4D, 0, 42] + be(8, 4) + be(entries, 2)
        if let orientation { out += be(274, 2) + be(3, 2) + be(1, 4) + be(orientation, 2) + [0, 0] }
        let exifDirectory = 8 + 2 + 12 * entries + 4
        if !headroom.isEmpty { out += be(34665, 2) + be(4, 2) + be(1, 4) + be(exifDirectory, 4) }
        out += be(0, 4)
        if !headroom.isEmpty {
            let note = makerNote(headroom)
            out += be(1, 2) + be(37500, 2) + be(7, 2) + be(note.count, 4) + be(exifDirectory + 18, 4) + be(0, 4) + note
        }
        return out
    }

    /// Rebuilds XMP with only the numbers that describe a gain map. Nil if there are none.
    static func gainMapXMP(_ data: Data) -> [UInt8]? {
        guard let document = try? XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever) else { return nil }
        let number = #"^(True|False|[-+0-9.eE]{1,24})$"#
        var used: Set<String> = []
        var attributes = "", elements = ""
        var isGainMap = false

        func name(_ node: XMLNode, value: String) -> String? {
            guard let uri = node.uri, let prefix = gainMapNamespaces[uri], let local = node.localName,
                  local.range(of: "^[A-Za-z]{1,40}$", options: .regularExpression) != nil else { return nil }
            let pattern = prefix == "apdi" ? #"^[A-Za-z0-9:]{1,64}$"# : number
            guard value.range(of: pattern, options: .regularExpression) != nil else { return nil }
            used.insert(uri)
            if prefix != "apdi" || value.contains("hdrgainmap") { isGainMap = true }
            return "\(prefix):\(local)"
        }
        func visit(_ element: XMLElement) {
            for attribute in element.attributes ?? [] {
                let value = attribute.stringValue ?? ""
                if let name = name(attribute, value: value) { attributes += " \(name)=\"\(value)\"" }
            }
            let children = (element.children ?? []).compactMap { $0 as? XMLElement }
            if children.isEmpty {
                let value = (element.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let name = name(element, value: value) { attributes += " \(name)=\"\(value)\"" }
            } else if children.count == 1, children[0].localName == "Seq" { // one number per color channel
                let values = (children[0].children ?? []).compactMap { ($0 as? XMLElement)?.stringValue }
                if !values.isEmpty, let name = name(element, value: values[0]),
                   values.allSatisfy({ $0.range(of: number, options: .regularExpression) != nil }) {
                    elements += "<\(name)><rdf:Seq>" + values.map { "<rdf:li>\($0)</rdf:li>" }.joined() + "</rdf:Seq></\(name)>"
                }
            } else {
                children.forEach(visit)
            }
        }
        if let root = document.rootElement() { visit(root) }
        guard isGainMap else { return nil }
        let namespaces = used.sorted().map { " xmlns:\(gainMapNamespaces[$0]!)=\"\($0)\"" }.joined()
        return packet(namespaces + attributes, elements)
    }

    static func packet(_ attributes: String, _ body: String) -> [UInt8] {
        Array("""
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about=""\(attributes)>\(body)</rdf:Description></rdf:RDF></x:xmpmeta>
        """.utf8)
    }
}

enum JPEG {
    private static let xmpHeader = Array("http://ns.adobe.com/xap/1.0/\0".utf8)
    private static let mpfHeader = Array("MPF\0".utf8)

    private struct Parsed {
        var jfif: [UInt8] = []
        var rest: [UInt8] = []       // every segment needed to draw, through the last pixel
        var gainMapXMP: [UInt8]?
        var orientation: Int?
        var isoGainMap: [UInt8]?     // numeric settings from ISO 21496-1
        var otherImages: [Int] = []  // where the file says more JPEGs start
        var end = 0
    }

    private static func segment(_ marker: UInt8, _ payload: [UInt8]) -> [UInt8] {
        [0xFF, marker, UInt8((payload.count + 2) >> 8), UInt8((payload.count + 2) & 255)] + payload
    }

    /// Returns the clean file, keeping the HDR gain map if there is one.
    static func strip(_ b: [UInt8], orientation: Int, headroom: [Int: Double]) throws -> Data {
        let main = try parse(b, at: 0)
        var gainMap: Parsed?
        for start in main.otherImages + [main.end] where gainMap == nil && start > 0 && start + 4 < b.count {
            guard b[start] == 0xFF, b[start + 1] == 0xD8, let image = try? parse(b, at: start) else { continue }
            if image.gainMapXMP != nil || image.isoGainMap != nil { gainMap = image }
        }

        // macOS overlooks a rotation tag that isn't near the start of the file. Other viewers don't.
        let orientation = main.orientation ?? orientation
        var out: [UInt8] = [0xFF, 0xD8] + main.jfif
        if let exif = DisplayTags.exif(orientation: orientation == 1 ? nil : orientation, headroom: gainMap == nil ? [:] : headroom) {
            out += segment(0xE1, Array("Exif\0\0".utf8) + exif)
        }
        guard let gainMap else { return Data(out + main.rest + [0xFF, 0xD9]) }

        var second: [UInt8] = [0xFF, 0xD8] + gainMap.jfif
        if let xmp = gainMap.gainMapXMP { second += segment(0xE1, xmpHeader + xmp) }
        if let iso = gainMap.isoGainMap { second += segment(0xE2, iso) }
        second += gainMap.rest + [0xFF, 0xD9]

        if let xmp = gainMap.gainMapXMP, String(decoding: xmp, as: UTF8.self).contains("hdrgm:") {
            // Android's Ultra HDR finds the gain map through this directory.
            let attributes = #" xmlns:Container="http://ns.google.com/photos/1.0/container/" xmlns:Item="http://ns.google.com/photos/1.0/container/item/" xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" hdrgm:Version="1.0""#
            let body = #"<Container:Directory><rdf:Seq><rdf:li rdf:parseType="Resource"><Container:Item Item:Semantic="Primary" Item:Mime="image/jpeg"/></rdf:li><rdf:li rdf:parseType="Resource"><Container:Item Item:Semantic="GainMap" Item:Mime="image/jpeg" Item:Length="\#(second.count)"/></rdf:li></rdf:Seq></Container:Directory>"#
            out += segment(0xE1, xmpHeader + DisplayTags.packet(attributes, body))
        }
        if gainMap.isoGainMap != nil { out += segment(0xE2, DisplayTags.isoGainMap + [0, 0, 0, 0]) }

        // The multi-picture index, listing the photo and its gain map.
        func be(_ value: Int, _ size: Int) -> [UInt8] { (0..<size).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let indexStart = out.count + 8 // offsets count from the TIFF header inside this segment
        let mainSize = out.count + 90 + main.rest.count + 2
        let index: [UInt8] = [0x4D, 0x4D, 0, 42] + be(8, 4) + be(3, 2)
            + be(0xB000, 2) + be(7, 2) + be(4, 4) + Array("0100".utf8)
            + be(0xB001, 2) + be(4, 2) + be(1, 4) + be(2, 4)
            + be(0xB002, 2) + be(7, 2) + be(32, 4) + be(50, 4) + be(0, 4)
            + be(0x030000, 4) + be(mainSize, 4) + be(0, 8)
            + be(0, 4) + be(second.count, 4) + be(mainSize - indexStart, 4) + be(0, 4)
        out += segment(0xE2, mpfHeader + index)
        out += main.rest + [0xFF, 0xD9]
        guard out.count == mainSize else { throw StripError("could not rebuild the HDR JPEG, left out") }
        return Data(out + second)
    }

    private static func parse(_ b: [UInt8], at origin: Int) throws -> Parsed {
        let damaged = StripError("damaged JPEG, left out")
        guard b.count > origin + 4, b[origin] == 0xFF, b[origin + 1] == 0xD8 else { throw damaged }
        var result = Parsed()
        var i = origin + 2
        while true {
            guard i + 1 < b.count, b[i] == 0xFF else { throw damaged }
            let marker = b[i + 1]
            if marker == 0xFF { i += 1; continue } // fill byte
            if marker == 0xD9 { result.end = i + 2; return result }
            guard i + 3 < b.count else { throw damaged }
            let length = Int(b[i + 2]) << 8 | Int(b[i + 3])
            let end = i + 2 + length
            guard length >= 2, end <= b.count else { throw damaged }
            let payload = b[(i + 4)..<end]

            switch marker {
            case 0xE0 where payload.starts(with: Array("JFIF\0".utf8)) && payload.count >= 14:
                // Keep the 14-byte header without its optional thumbnail.
                result.jfif = segment(0xE0, payload.prefix(12) + [0, 0])
            case 0xE1 where payload.starts(with: xmpHeader):
                result.gainMapXMP = result.gainMapXMP ?? DisplayTags.gainMapXMP(Data(payload.dropFirst(xmpHeader.count)))
            case 0xE1 where payload.starts(with: Array("Exif\0\0".utf8)):
                if result.orientation == nil { result.orientation = orientation(b, (i + 10)..<end) }
            case 0xE2 where payload.starts(with: DisplayTags.isoGainMap):
                result.isoGainMap = Array(payload)
            case 0xE2 where payload.starts(with: mpfHeader):
                result.otherImages = imageOffsets(b, (i + 8)..<end).map { $0 + i + 8 }
            case 0xE2 where payload.starts(with: Array("ICC_PROFILE\0".utf8)),
                 0xEE where payload.starts(with: Array("Adobe".utf8)): // says how colors are encoded
                result.rest += b[i..<end]
            case 0xE0...0xEF, 0xFE:
                break // Exif, XMP, IPTC, C2PA, comments and the rest
            default:
                result.rest += b[i..<end]
            }
            i = end

            if marker == 0xDA { // compressed pixels run until the next real marker
                let start = i
                while i + 1 < b.count, !(b[i] == 0xFF && b[i + 1] != 0 && b[i + 1] != 0xFF && !(0xD0...0xD7).contains(b[i + 1])) {
                    i += 1
                }
                guard i + 1 < b.count else { throw StripError("incomplete JPEG, left out") }
                result.rest += b[start..<i]
            }
        }
    }

    /// A number from a TIFF block, in that block's byte order.
    private static func tiffInt(_ b: [UInt8], _ range: Range<Int>, _ at: Int, _ size: Int) -> Int? {
        let start = range.lowerBound + at
        guard at >= 0, start + size <= range.upperBound else { return nil }
        let little = b[range.lowerBound] == 0x49
        return (0..<size).reduce(0) { $0 | Int(b[start + $1]) << (8 * (little ? $1 : size - 1 - $1)) }
    }

    private static func orientation(_ b: [UInt8], _ range: Range<Int>) -> Int? {
        guard let directory = tiffInt(b, range, 4, 4), let count = tiffInt(b, range, directory, 2) else { return nil }
        for n in 0..<count where tiffInt(b, range, directory + 2 + 12 * n, 2) == 274 {
            return tiffInt(b, range, directory + 2 + 12 * n + 8, 2).flatMap { (1...8).contains($0) ? $0 : nil }
        }
        return nil
    }

    /// Image positions from a multi-picture index, relative to its TIFF header.
    private static func imageOffsets(_ b: [UInt8], _ range: Range<Int>) -> [Int] {
        func int(_ at: Int, _ size: Int) -> Int? { tiffInt(b, range, at, size) }
        guard let directory = int(4, 4), let count = int(directory, 2) else { return [] }
        for n in 0..<count {
            let entry = directory + 2 + 12 * n
            guard int(entry, 2) == 0xB002, let size = int(entry + 4, 4), let at = int(entry + 8, 4), size < 4096 else { continue }
            return stride(from: at, to: at + size, by: 16).compactMap { int($0 + 8, 4) }.filter { $0 > 0 }
        }
        return []
    }
}
