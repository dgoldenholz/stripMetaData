import Foundation
import ImageIO
import UniformTypeIdentifiers

struct StripError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Result of processing one dropped file or folder.
struct StripReport {
    let source: URL
    var output: URL?
    var strippedCount = 0
    /// Files that were left out of the output, or that need a second look.
    var problems: [String] = []
    /// True if something dropped has no clean copy.
    var leftSomethingOut = false
}

// MARK: - Files and folders

enum Stripper {
    static let prefix = "stripped_"

    static func process(_ source: URL, progress: @escaping (Int, Int) -> Void = { _, _ in }) -> StripReport {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
            return StripReport(source: source, problems: ["\(source.lastPathComponent): file not found"], leftSomethingOut: true)
        }
        return isDirectory.boolValue
            ? processFolder(source, progress: progress)
            : processFile(source, progress: progress)
    }

    private static func processFile(_ source: URL, progress: (Int, Int) -> Void) -> StripReport {
        var report = StripReport(source: source)
        progress(0, 1)
        do {
            let (output, warning) = try save(source) { availableOutput(for: source, isDirectory: false, addedExtension: $0) }
            report.output = output
            report.strippedCount = 1
            if let warning { report.problems.append("\(source.lastPathComponent): \(warning)") }
        } catch {
            report.problems.append("\(source.lastPathComponent): \(error.localizedDescription)")
            report.leftSomethingOut = true
        }
        progress(1, 1)
        return report
    }

    /// Writes the clean copy. `destination` gets an extension to add if the format had to change.
    private static func save(_ source: URL, to destination: (String?) throws -> URL) throws -> (output: URL, warning: String?) {
        if Movie.matches(source) {
            let ext = source.pathExtension.lowercased()
            guard ["mov", "mp4", "m4v", "3gp", "3g2", "qt", ""].contains(ext) else {
                throw StripError("\(ext.uppercased()) video is not supported, left out")
            }
            let output = try destination(nil)
            do {
                try Movie.strip(source, to: output)
            } catch {
                // Don't leave an empty folder behind. rmdir only removes empty ones.
                rmdir(output.deletingLastPathComponent().path)
                throw error
            }
            return (output, nil)
        }
        let result = try ImageStripper.strip(contentsOf: source)
        let output = try destination(result.addedExtension)
        try result.data.write(to: output, options: .withoutOverwriting)
        return (output, result.warning)
    }

    private static func processFolder(_ source: URL, progress: @escaping (Int, Int) -> Void) -> StripReport {
        var report = StripReport(source: source)
        let fm = FileManager.default
        let paths: [String]
        do {
            // Relative paths. Does not follow symbolic links.
            paths = try fm.subpathsOfDirectory(atPath: source.path).sorted()
        } catch {
            report.problems.append("\(source.lastPathComponent): \(error.localizedDescription)")
            report.leftSomethingOut = true
            return report
        }

        var files: [String] = []
        for path in paths {
            // Skips .DS_Store, ._ sidecars and anything inside a hidden folder.
            if path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { continue }
            let type = try? fm.attributesOfItem(atPath: source.appendingPathComponent(path).path)[.type] as? FileAttributeType
            if type == .typeDirectory { continue }
            if type == .typeRegular {
                files.append(path)
            } else {
                report.problems.append("\(path): not a regular file, left out")
                report.leftSomethingOut = true
            }
        }
        guard !files.isEmpty else {
            report.problems.append("\(source.lastPathComponent): no files inside")
            report.leftSomethingOut = true
            return report
        }

        let output = availableOutput(for: source, isDirectory: true)
        let lock = NSLock()
        var done = 0
        var stripped = 0
        var problems: [Int: String] = [:]
        progress(0, files.count)

        // Four at a time keeps memory reasonable with 48 MP photos.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        for (index, path) in files.enumerated() {
            queue.addOperation {
                autoreleasepool {
                    var problem: String?
                    var succeeded = false
                    do {
                        problem = try save(source.appendingPathComponent(path)) { addedExtension in
                            let destination = output.appendingPathComponent(path + (addedExtension.map { "." + $0 } ?? ""))
                            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                            return destination
                        }.warning
                        succeeded = true
                    } catch {
                        problem = error.localizedDescription
                    }
                    lock.lock()
                    done += 1
                    if succeeded { stripped += 1 }
                    if let problem { problems[index] = "\(path): \(problem)" }
                    progress(done, files.count)
                    lock.unlock()
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()

        report.strippedCount = stripped
        if stripped < files.count { report.leftSomethingOut = true }
        report.output = stripped > 0 ? output : nil
        report.problems += problems.sorted { $0.key < $1.key }.map(\.value)
        return report
    }

    /// "photo.jpg" gives "stripped_photo.jpg", then "stripped_photo 2.jpg" if that name is taken.
    static func availableOutput(for source: URL, isDirectory: Bool, addedExtension: String? = nil) -> URL {
        let parent = source.deletingLastPathComponent()
        let name = prefix + source.lastPathComponent + (addedExtension.map { "." + $0 } ?? "")
        let ext = isDirectory ? "" : (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var candidate = parent.appendingPathComponent(name, isDirectory: isDirectory)
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let numbered = "\(base) \(number)" + (ext.isEmpty ? "" : ".\(ext)")
            candidate = parent.appendingPathComponent(numbered, isDirectory: isDirectory)
            number += 1
        }
        return candidate
    }
}

// MARK: - Images

/// JPEG, PNG, GIF, WebP, HEIC, AVIF, DNG and SVG are edited at the byte level,
/// copying only the parts needed to draw the image, so pixels are untouched.
/// Other formats are decoded and written again, as PNG if macOS cannot write them.
///
/// What stays is what the picture needs to look right: ICC color profiles, rotation, and HDR gain maps.
enum ImageStripper {
    struct Result {
        var data: Data
        var warning: String?
        /// Set when the image had to be saved in a different format.
        var addedExtension: String?
    }

    static func strip(contentsOf url: URL) throws -> Result {
        let data = try Data(contentsOf: url)
        return url.pathExtension.lowercased() == "svg" ? Result(data: try SVG.strip(data)) : try strip(data, name: url.lastPathComponent)
    }

    static func strip(_ input: Data, name: String? = nil) throws -> Result {
        // Several camera RAW formats look like TIFF, and the name tells them apart.
        let hint = name.flatMap { UTType(filenameExtension: ($0 as NSString).pathExtension)?.identifier }
        let options = hint.map { [kCGImageSourceTypeIdentifierHint: $0] as CFDictionary }
        guard let source = CGImageSourceCreateWithData(input as CFData, options),
              let typeID = CGImageSourceGetType(source) as String?,
              CGImageSourceGetCount(source) > 0,
              let before = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { throw StripError("not a readable image, left out") }

        let orientation = (before[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        // How bright an iPhone photo's HDR gain map should get.
        let maker = before[kCGImagePropertyMakerAppleDictionary] as? [String: Any] ?? [:]
        var headroom: [Int: Double] = [:]
        for tag in [33, 48] { if let value = (maker["\(tag)"] as? NSNumber)?.doubleValue, abs(value) < 1000 { headroom[tag] = value } }
        let animated = CGImageSourceGetCount(source) > 1
        var result: Result
        var turned = false // whether the pixels were rotated upright

        // The type comes from the file's contents, so a wrong extension is harmless.
        switch typeID {
        case UTType.jpeg.identifier, "public.mpo-image":
            result = Result(data: try JPEG.strip([UInt8](input), orientation: orientation, headroom: headroom))
        case UTType.png.identifier:
            turned = orientation != 1 && !animated
            result = Result(data: try stripPNG([UInt8](turned ? reencode(source, as: typeID) : input)))
        case UTType.gif.identifier:
            result = Result(data: try stripGIF([UInt8](input)))
        case UTType.webP.identifier:
            result = Result(data: try stripWebP([UInt8](input), orientation: orientation))
        case _ where input.count > 12 && input[input.startIndex + 4..<input.startIndex + 8] == Data("ftyp".utf8)
            && UTType(typeID)?.conforms(to: .rawImage) != true:
            // HEIC and AVIF store rotation as part of the image, so it survives.
            if let data = try? HEIF.strip([UInt8](input), headroom: headroom), decodes(data) {
                result = Result(data: data)
            } else {
                turned = true
                result = try rewrite(source, typeID)
                result.warning = result.warning ?? "stripped, but it had to be recompressed, so HDR and depth data are gone"
            }
        case "com.adobe.raw-image":
            guard let original = rendering(input) else { throw StripError("could not decode the image, left out") }
            let bytes = [UInt8](input)
            let exif = before[kCGImagePropertyExifDictionary] as? [CFString: Any]
            let iso = (exif?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first?.intValue
            // macOS tunes some RAW files by exact camera model and ISO. Start with
            // neither, and put back only what it takes to look the same.
            var attempts: [(iso: Int?, model: Bool)] = [(nil, false), (nil, true)]
            if let iso, (1...65535).contains(iso) { attempts = [(nil, false), (iso, false), (nil, true), (iso, true)] }
            var chosen: Result?
            for (iso, model) in attempts {
                let data = try DNG.strip(bytes, headroom: headroom, iso: iso, keepingModel: model)
                guard difference(original, rendering(data)) < 0.1 else { continue }
                let kept = [model ? "camera model" : nil, iso == nil ? nil : "ISO"].compactMap { $0 }.joined(separator: " and ")
                chosen = Result(data: data, warning: kept.isEmpty ? nil : "stripped, except the \(kept), which macOS needs to show the right colors")
                break
            }
            guard let chosen else { throw StripError("the stripped copy looked different, left out") }
            result = chosen
        default:
            turned = true
            result = try rewrite(source, typeID)
        }

        if orientation != 1, !turned, typeID == UTType.png.identifier {
            result.warning = "stripped, but it relied on a rotation tag and may now show sideways"
        }
        try verify(result.data, before: before, swapped: turned && orientation >= 5, raw: UTType(typeID)?.conforms(to: .rawImage) == true)
        return result
    }

    private static func rewrite(_ source: CGImageSource, _ typeID: String) throws -> Result {
        let writable = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        let isRaw = UTType(typeID)?.conforms(to: .rawImage) == true
        if !isRaw, typeID != UTType.ico.identifier, typeID != UTType.icns.identifier, writable.contains(typeID),
           let data = try? reencode(source, as: typeID) {
            let layered = typeID == "com.adobe.photoshop-image"
            return Result(data: data, warning: layered ? "stripped, with its layers flattened" : nil)
        }
        let kind = UTType(typeID)?.localizedDescription ?? typeID
        return Result(data: try stripPNG([UInt8](reencode(source, as: UTType.png.identifier, firstOnly: true))),
                      warning: "\(kind) was saved as a PNG, because macOS cannot write that format", addedExtension: "png")
    }

    /// A small rendering, to compare how a RAW file looks before and after.
    private static func rendering(_ data: Data) -> [UInt8]? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 512,
              ] as CFDictionary),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.data.map { [UInt8](UnsafeRawBufferPointer(start: $0, count: image.width * image.height * 4)) }
    }

    /// Mean difference per channel, on a 0 to 255 scale.
    private static func difference(_ a: [UInt8], _ b: [UInt8]?) -> Double {
        guard let b, a.count == b.count, !a.isEmpty else { return 255 }
        return Double(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(a.count)
    }

    private static func decodes(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 128,
        ] as CFDictionary) != nil
    }

    /// Refuses to hand back a file that is damaged or still carries metadata.
    private static func verify(_ data: Data, before: [CFString: Any], swapped: Bool, raw: Bool) throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let after = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { throw StripError("the stripped copy was unreadable, left out") }

        func size(_ p: [CFString: Any]) -> [Int] {
            [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight].map { (p[$0] as? NSNumber)?.intValue ?? 0 }
        }
        // RAW files may report the sensor size instead of the picture size.
        guard raw || size(after) == (swapped ? size(before).reversed() : size(before)) else {
            throw StripError("the stripped copy had the wrong size, left out")
        }

        let forbidden = [kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary]
        let maker = after[kCGImagePropertyMakerAppleDictionary] as? [String: Any] ?? [:]
        let exif = after[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        guard forbidden.allSatisfy({ after[$0] == nil }), Set(maker.keys).isSubset(of: ["33", "48"]), exif[kCGImagePropertyExifDateTimeOriginal] == nil else {
            throw StripError("metadata could not be fully removed, left out")
        }
    }

    private static func reencode(_ source: CGImageSource, as typeID: String, firstOnly: Bool = false) throws -> Data {
        let count = firstOnly ? 1 : CGImageSourceGetCount(source)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, typeID as CFString, count, nil) else {
            throw StripError("this Mac cannot write \(UTType(typeID)?.localizedDescription ?? typeID), left out")
        }
        var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.95]
        if typeID == UTType.tiff.identifier {
            options[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFCompression: 5] // LZW, lossless
        }
        for index in 0..<count {
            guard let image = uprightImage(source, index) else { throw StripError("could not decode the image, left out") }
            CGImageDestinationAddImage(destination, image, options as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw StripError("could not write the image, left out") }
        return data as Data
    }

    private static func uprightImage(_ source: CGImageSource, _ index: Int) -> CGImage? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        func number(_ key: CFString) -> Int { (properties[key] as? NSNumber)?.intValue ?? 0 }
        if number(kCGImagePropertyOrientation) <= 1 { return CGImageSourceCreateImageAtIndex(source, index, nil) }
        // A full-size "thumbnail" is ImageIO's way to get rotated pixels.
        return CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(number(kCGImagePropertyPixelWidth), number(kCGImagePropertyPixelHeight)),
        ] as CFDictionary)
    }

    // MARK: PNG

    private static let pngChunks: Set<String> = [
        "IHDR", "PLTE", "IDAT", "IEND", "tRNS", "CgBI",
        "gAMA", "cHRM", "sRGB", "iCCP", "sBIT", "cICP", "mDCV", "cLLI", "bKGD",
        "acTL", "fcTL", "fdAT", // animation
    ]

    static func stripPNG(_ b: [UInt8]) throws -> Data {
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard b.starts(with: signature) else { throw StripError("damaged PNG, left out") }
        var out = Data(signature)
        out.reserveCapacity(b.count)
        var i = 8
        while i + 12 <= b.count {
            let length = b[i..<(i + 4)].reduce(0) { $0 << 8 | Int($1) }
            let end = i + 12 + length
            guard end <= b.count else { break }
            let type = String(decoding: b[(i + 4)..<(i + 8)], as: UTF8.self)
            if pngChunks.contains(type) { out.append(contentsOf: b[i..<end]) }
            if type == "IEND" { return out }
            i = end
        }
        throw StripError("damaged PNG, left out")
    }

    // MARK: GIF

    static func stripGIF(_ b: [UInt8]) throws -> Data {
        let damaged = StripError("damaged GIF, left out")
        guard b.count > 13, b.starts(with: Array("GIF8".utf8)) else { throw damaged }
        func colorTableSize(_ flags: UInt8) -> Int { flags & 0x80 == 0 ? 0 : 3 << (Int(flags & 7) + 1) }
        func endOfSubBlocks(_ start: Int) throws -> Int {
            var i = start
            while i < b.count {
                if b[i] == 0 { return i + 1 }
                i += Int(b[i]) + 1
            }
            throw damaged
        }

        var i = 13 + colorTableSize(b[10])
        guard i <= b.count else { throw damaged }
        var out = Data(b[0..<i])
        var timing: ArraySlice<UInt8> = [] // graphic control block, belongs to the next image
        while i < b.count {
            switch b[i] {
            case 0x3B:
                out.append(0x3B)
                return out
            case 0x2C:
                guard i + 10 < b.count else { throw damaged }
                let data = i + 10 + colorTableSize(b[i + 9]) + 1
                let end = try endOfSubBlocks(data)
                out.append(contentsOf: timing)
                out.append(contentsOf: b[i..<end])
                timing = []
                i = end
            case 0x21:
                guard i + 2 < b.count else { throw damaged }
                let end = try endOfSubBlocks(i + 2)
                if b[i + 1] == 0xF9 {
                    timing = b[i..<end]
                } else if b[i + 1] == 0xFF, i + 19 <= b.count, b[i + 2] == 11, b[i + 14] == 3, b[i + 15] == 1,
                          ["NETSCAPE2.0", "ANIMEXTS1.0"].contains(String(decoding: b[(i + 3)..<(i + 14)], as: UTF8.self)) {
                    out.append(contentsOf: b[i..<(i + 18)]) // loop count only
                    out.append(0)
                } else if b[i + 1] == 0x01 {
                    timing = []
                }
                i = end
            default:
                throw damaged
            }
        }
        throw damaged
    }

    // MARK: WebP

    static func stripWebP(_ b: [UInt8], orientation: Int) throws -> Data {
        let damaged = StripError("damaged WebP, left out")
        func size(_ at: Int) -> Int { (0..<4).reduce(0) { $0 | Int(b[at + $1]) << (8 * $1) } }
        func bytes(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } }
        func filter(_ range: Range<Int>, keeping: Set<String>) throws -> [UInt8] {
            var out: [UInt8] = []
            var i = range.lowerBound
            while i + 8 <= range.upperBound {
                let name = String(decoding: b[i..<(i + 4)], as: UTF8.self)
                let end = i + 8 + size(i + 4)
                guard end <= range.upperBound else { throw damaged }
                if keeping.contains(name) {
                    var payload = Array(b[(i + 8)..<end])
                    if name == "VP8X", !payload.isEmpty {
                        payload[0] &= ~0x0C // the "has Exif" and "has XMP" flags
                        if orientation != 1 { payload[0] |= 0x08 }
                    } else if name == "ANMF" {
                        guard payload.count >= 16 else { throw damaged }
                        payload = Array(payload[0..<16]) + (try filter((i + 24)..<end, keeping: ["ALPH", "VP8 ", "VP8L"]))
                    }
                    out += Array(b[i..<(i + 4)]) + bytes(payload.count) + payload
                    if payload.count % 2 == 1 { out.append(0) }
                }
                i = end + (end - i) % 2
            }
            return out
        }

        guard b.count >= 20, b.starts(with: Array("RIFF".utf8)), Array(b[8..<12]) == Array("WEBP".utf8) else { throw damaged }
        let end = 8 + size(4)
        guard end >= 12, end <= b.count else { throw damaged }
        var body = try filter(12..<end, keeping: ["VP8 ", "VP8L", "VP8X", "ALPH", "ANIM", "ANMF", "ICCP"])
        if orientation != 1, let exif = DisplayTags.exif(orientation: orientation, headroom: [:]) { // 26 bytes, no padding needed
            body += Array("EXIF".utf8) + bytes(exif.count) + exif
        }
        return Data(Array("RIFF".utf8) + bytes(body.count + 4) + Array("WEBP".utf8) + body)
    }
}
