import Foundation

/// Wraps one HEVC intra picture in a HEIF (.heic) container without touching the coded pixels.
struct HEIFWriter {
    var width: Int
    var height: Int
    var depth: Int
    var chroma: Int
    var color: ColorTags
    var orientation: Orientation
    /// ImageIO reads BT.709 `nclx` as sRGB, which shifts midtones. The profile states the video's real curve.
    var iccProfile: Data?

    func makeFile(headers: Data, frame: Data, exif: Data?) throws -> Data {
        let sets = try Self.splitNALs(headers)
        guard let sps = sets.first(where: { ($0[$0.startIndex] >> 1) & 0x3F == 33 }) else {
            throw ExtractionError.encoder("The encoder returned no picture header.")
        }
        let spsBody = [UInt8](Self.removeEmulationPrevention(sps))
        guard spsBody.count > 15 else { throw ExtractionError.encoder("The encoder returned a damaged picture header.") }
        let ptl = Array(spsBody[3..<15])   // profile, tier, level

        let plain8 = depth == 8 && chroma == 420
        let brand = plain8 ? "heic" : "heix"
        var ftyp = Data()
        ftyp.ascii(brand); ftyp.u32(0)
        for b in ["mif1", brand] { ftyp.ascii(b) }

        // Properties, in ipco order. Transforms come last, as the standard requires.
        var props: [(Data, essential: Bool)] = [
            (Self.box("hvcC", hvcC(ptl: ptl, sets: sets)), true),
            (Self.fullBox("ispe") { $0.u32(width); $0.u32(height) }, false),
            (Self.fullBox("pixi") { $0.append(3); $0.append(contentsOf: [UInt8](repeating: UInt8(depth), count: 3)) }, false),
            (Self.box("colr", nclx()), false),
        ]
        if let iccProfile {
            var prof = Data(); prof.ascii("prof"); prof.append(iccProfile)
            props.append((Self.box("colr", prof), false))
        }
        if orientation.mirrored { props.append((Self.box("imir", Data([1])), true)) }
        let ccwTurns = (4 - orientation.quarterTurnsCW) % 4
        if ccwTurns != 0 { props.append((Self.box("irot", Data([UInt8(ccwTurns)])), true)) }

        var ipco = Data()
        props.forEach { ipco.append($0.0) }
        let ipma = Self.fullBox("ipma") {
            $0.u32(1); $0.u16(1); $0.append(UInt8(props.count))
            for (i, p) in props.enumerated() { $0.append(UInt8(i + 1) | (p.essential ? 0x80 : 0)) }
        }

        var exifItem = Data()
        if let exif { exifItem.u32(6); exifItem.ascii("Exif"); exifItem.append(contentsOf: [0, 0]); exifItem.append(exif) }
        let hasExif = !exifItem.isEmpty

        func meta(frameOffset: Int) -> Data {
            var body = Data()
            body.append(Self.fullBox("hdlr") { $0.u32(0); $0.ascii("pict"); $0.append(Data(count: 13)) })
            body.append(Self.fullBox("pitm") { $0.u16(1) })
            body.append(Self.fullBox("iloc") {
                $0.append(contentsOf: [0x44, 0x00]); $0.u16(hasExif ? 2 : 1)
                $0.u16(1); $0.u16(0); $0.u16(1); $0.u32(frameOffset); $0.u32(frame.count)
                if hasExif { $0.u16(2); $0.u16(0); $0.u16(1); $0.u32(frameOffset + frame.count); $0.u32(exifItem.count) }
            })
            body.append(Self.fullBox("iinf") {
                $0.u16(hasExif ? 2 : 1)
                $0.append(Self.fullBox("infe", version: 2) { $0.u16(1); $0.u16(0); $0.ascii("hvc1"); $0.append(0) })
                if hasExif { $0.append(Self.fullBox("infe", version: 2, flags: 1) { $0.u16(2); $0.u16(0); $0.ascii("Exif"); $0.append(0) }) }
            })
            if hasExif {
                body.append(Self.fullBox("iref") {
                    var ref = Data(); ref.u16(2); ref.u16(1); ref.u16(1)
                    $0.append(Self.box("cdsc", ref))
                })
            }
            body.append(Self.box("iprp", Self.box("ipco", ipco) + ipma))
            return Self.fullBox("meta") { $0.append(body) }
        }

        let head = Self.box("ftyp", ftyp)
        let offset = head.count + meta(frameOffset: 0).count + 8
        var file = head
        file.append(meta(frameOffset: offset))
        file.u32(8 + frame.count + exifItem.count); file.ascii("mdat")
        file.append(frame); file.append(exifItem)
        return file
    }

    private func nclx() -> Data {
        var d = Data()
        d.ascii("nclx"); d.u16(color.primaries); d.u16(color.transfer); d.u16(color.matrix)
        d.append(color.fullRange ? 0x80 : 0)
        return d
    }

    private func hvcC(ptl: [UInt8], sets: [Data]) -> Data {
        var d = Data([1])
        d.append(contentsOf: ptl)
        d.append(contentsOf: [0xF0, 0x00, 0xFC])
        d.append(0xFC | UInt8(chroma == 420 ? 1 : chroma == 422 ? 2 : 3))
        d.append(contentsOf: [0xF8 | UInt8(depth - 8), 0xF8 | UInt8(depth - 8), 0, 0])
        d.append(0x0F)                       // one temporal layer, nested, 4-byte lengths
        d.append(UInt8(sets.count))
        for s in sets {
            d.append(0x80 | ((s[s.startIndex] >> 1) & 0x3F)); d.u16(1); d.u16(s.count); d.append(s)
        }
        return d
    }

    static func splitNALs(_ data: Data) throws -> [Data] {
        var out: [Data] = [], i = data.startIndex
        while i + 4 <= data.endIndex {
            let n = data[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }
            guard n > 0, i + 4 + n <= data.endIndex else { throw ExtractionError.encoder("The encoder returned damaged data.") }
            out.append(data[(i + 4)..<(i + 4 + n)]); i += 4 + n
        }
        return out
    }

    static func removeEmulationPrevention(_ d: Data) -> Data {
        var out = Data(), zeros = 0
        for b in d {
            if zeros >= 2 && b == 3 { zeros = 0; continue }
            zeros = b == 0 ? zeros + 1 : 0
            out.append(b)
        }
        return out
    }

    static func box(_ type: String, _ body: Data) -> Data {
        var d = Data(capacity: body.count + 8); d.u32(body.count + 8); d.ascii(type); d.append(body); return d
    }
    static func fullBox(_ type: String, version: UInt8 = 0, flags: UInt8 = 0, _ fill: (inout Data) -> Void) -> Data {
        var b = Data([version, 0, 0, flags]); fill(&b); return box(type, b)
    }
}

/// Minimal Exif block: capture date and camera, so frames sort correctly in Photos.
struct ExifBuilder {
    var make: String?, model: String?, date: Date?, timeZone: TimeZone = .current

    static func stamp(_ date: Date, _ tz: TimeZone) -> (date: String, sub: String, offset: String) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = tz
        func s(_ p: String) -> String { f.dateFormat = p; return f.string(from: date) }
        return (s("yyyy:MM:dd HH:mm:ss"), s("SSS"), s("xxx"))
    }

    func build() -> Data? {
        var ifd0: [(Int, String)] = [], sub: [(Int, String)] = []
        if let make { ifd0.append((0x010F, make)) }
        if let model { ifd0.append((0x0110, model)) }
        if let date {
            let s = Self.stamp(date, timeZone)
            ifd0.append((0x0132, s.date))
            sub = [(0x9003, s.date), (0x9011, s.offset), (0x9291, s.sub)]
        }
        guard !ifd0.isEmpty else { return nil }
        var d = Data(); d.ascii("MM"); d.u16(42); d.u32(8)
        func write(_ tags: [(Int, String)], pointer: Bool) {
            let count = tags.count + (pointer ? 1 : 0)
            var dataAt = d.count + 2 + count * 12 + 4
            var payload = Data()
            d.u16(count)
            for (tag, value) in tags {
                let bytes = Data(value.utf8) + Data([0])
                d.u16(tag); d.u16(2); d.u32(bytes.count)
                if bytes.count <= 4 { d.append(bytes); d.append(Data(count: 4 - bytes.count)) }
                else {
                    d.u32(dataAt); payload.append(bytes); dataAt += bytes.count
                    if bytes.count % 2 == 1 { payload.append(0); dataAt += 1 }
                }
            }
            if pointer { d.u16(0x8769); d.u16(4); d.u32(1); d.u32(dataAt) }
            d.u32(0); d.append(payload)
        }
        write(ifd0, pointer: !sub.isEmpty)
        if !sub.isEmpty { write(sub, pointer: false) }
        return d
    }
}

extension Data {
    mutating func u16(_ v: Int) { append(contentsOf: [UInt8(v >> 8 & 255), UInt8(v & 255)]) }
    mutating func u32(_ v: Int) { append(contentsOf: [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]) }
    mutating func ascii(_ s: String) { append(contentsOf: s.utf8) }
}
