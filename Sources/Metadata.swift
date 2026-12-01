import Foundation

struct MetaSnapshot {
    var keywords: [String] = []
    var description: String = ""
    var instructions: String = ""
    var label: String = ""
    /// 本软件写入的鸟种（kf:BirdSpecies 辅助字段），用于精确更新/清除 xmp:Label 里的鸟种段。
    var bird: String?
    /// xmp:Rating，0~5 星；-1 表示 Bridge 的「拒绝」。nil 表示未评分。
    var rating: Int?
    var isRejected: Bool { rating == -1 }
    var hasSidecar = false
    var hasEmbeddedXMP = false
}

struct WriteOutcome {
    let fileName: String
    let method: String
    let note: String
}

enum MetaError: Error, LocalizedError {
    case jpegMalformed
    case xmpTooLarge
    case xmpUnreadable
    case unsupportedFormat(String)

    var errorDescription: String? {
        switch self {
        case .jpegMalformed: return "JPEG 结构无法解析，已跳过写入以保护原片"
        case .xmpTooLarge: return "XMP 数据超过 APP1 段上限"
        case .xmpUnreadable: return "已有 XMP 无法解析，为保护原元数据已跳过"
        case .unsupportedFormat(let e): return "暂不支持写入该格式：\(e)"
        }
    }
}

enum MetadataWriter {
    static let headerBytes: [UInt8] = Array("http://ns.adobe.com/xap/1.0/".utf8) + [0x00]
    static let packetBegin = "<?xpacket begin=\"\u{FEFF}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>"
    static let packetEnd = "<?xpacket end=\"w\"?>"

    static let jpgExts: Set<String> = ["jpg", "jpeg", "jpe", "jfif"]
    static let rawExts: Set<String> = [
        "arw", "arq", "sr2", "srf", "cr2", "cr3", "crw", "nef", "nrw", "dng",
        "raf", "rw2", "orf", "rwl", "3fr", "fff", "iiq", "pef", "srw", "x3f",
        "raw", "mos", "mrw", "k25", "kdc", "dcr", "erf", "mef", "pxn", "r3d"
    ]

    static func isJPEG(_ u: URL) -> Bool { jpgExts.contains(u.pathExtension.lowercased()) }
    static func isRAW(_ u: URL) -> Bool { rawExts.contains(u.pathExtension.lowercased()) }
    static func isSupported(_ u: URL) -> Bool { isJPEG(u) || isRAW(u) }
    static func sidecar(_ u: URL) -> URL { u.deletingPathExtension().appendingPathExtension("xmp") }

    // 同一侧车的读取、备份与原子替换共用锁。固定锁池避免按照片永久持有锁。
    private static let writeLocks = (0..<64).map { _ in NSLock() }
    private static func writeLock(for url: URL) -> NSLock {
        let path = sidecar(url).resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        return writeLocks[Int(UInt(bitPattern: path.hashValue) % UInt(writeLocks.count))]
    }

    static func child(_ el: XMLElement, _ local: String) -> XMLElement? {
        for case let c as XMLElement in (el.children ?? []) {
            if c.localName == local || c.name == local || c.name?.hasSuffix(":" + local) == true {
                return c
            }
        }
        return nil
    }

    static func firstDescription(_ node: XMLNode) -> XMLElement? {
        if let el = node as? XMLElement,
           el.localName == "Description" || el.name?.hasSuffix(":Description") == true { return el }
        for c in node.children ?? [] { if let f = firstDescription(c) { return f } }
        return nil
    }

    private static let birdSeparator = " / "
    private static let xmpNamespace = "http://ns.adobe.com/xap/1.0/"

    private static func xmpNodes(_ property: String, in root: XMLNode) -> [XMLNode] {
        var nodes: [XMLNode] = []
        if let element = root as? XMLElement,
           element.localName == "Description",
           element.uri == "http://www.w3.org/1999/02/22-rdf-syntax-ns#" {
            nodes = (element.attributes ?? []) + (element.children ?? [])
            return nodes.filter { $0.localName == property && $0.uri == xmpNamespace }
        }
        return (root.children ?? []).flatMap { xmpNodes(property, in: $0) }
    }

    private static func updateRating(_ rating: Int, root: XMLElement, description: XMLElement) {
        let nodes = xmpNodes("Rating", in: root)
        if let first = nodes.first {
            first.stringValue = String(rating)
            for duplicate in nodes.dropFirst() { duplicate.detach() }
        } else {
            ensureNS(description, "xmp", xmpNamespace)
            let node = XMLElement(name: "xmp:Rating", stringValue: String(rating))
            description.addChild(node)
        }
    }

    private static func labelParts(in nodes: [XMLNode]) -> [String] {
        var seen = Set<String>()
        return nodes.compactMap(\.stringValue)
            .flatMap { $0.components(separatedBy: birdSeparator) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    static func attributeNode(_ name: String, _ value: String) -> XMLNode {
        XMLNode.attribute(withName: name, stringValue: value) as! XMLNode
    }

    static func ensureNS(_ desc: XMLElement, _ prefix: String, _ uri: String) {
        let key = "xmlns:\(prefix)"
        if desc.attribute(forName: key) != nil { return }
        var node: XMLNode? = desc
        while let n = node {
            if let e = n as? XMLElement,
               let list = e.namespaces,
               list.contains(where: { $0.name == prefix }) { return }
            node = n.parent
        }
        desc.addAttribute(attributeNode(key, uri))
    }

    private static func parseForWriting(_ existing: String) throws -> (XMLElement, XMLElement) {
        let data = Data(existing.utf8)
        let parser = XMLParser(data: data)
        guard parser.parse(), parser.parserError == nil,
              let doc = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              let root = doc.rootElement(), let desc = firstDescription(root) else {
            throw MetaError.xmpUnreadable
        }
        return (root, desc)
    }

    static func embeddedXMP(_ data: Data) -> String? {
        try? readEmbeddedXMP(data)
    }

    /// 同一套 JPEG 段边界用于读取和替换。遇到重复的标准 XMP 包时无法确定应改哪一份。
    private static func jpegXMPLocation(_ bytes: [UInt8]) throws -> (packet: Range<Int>?, insertAt: Int) {
        guard bytes.starts(with: [0xFF, 0xD8]) else { throw MetaError.jpegMalformed }
        var i = 2
        var packet: Range<Int>?
        var insertAt: Int?
        while i + 1 < bytes.count {
            guard bytes[i] == 0xFF else { throw MetaError.jpegMalformed }
            let marker = bytes[i + 1]
            if marker == 0xFF { i += 1; continue }
            if marker == 0xDA || marker == 0xD9 { return (packet, insertAt ?? i) }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { i += 2; continue }
            guard marker != 0, i + 3 < bytes.count else { throw MetaError.jpegMalformed }
            let length = (Int(bytes[i + 2]) << 8) | Int(bytes[i + 3])
            let end = i + 2 + length
            guard length >= 2, end <= bytes.count else { throw MetaError.jpegMalformed }
            if marker == 0xE1, bytes[(i + 4)..<end].starts(with: headerBytes) {
                guard packet == nil else { throw MetaError.xmpUnreadable }
                packet = i..<end
            }
            if insertAt == nil && marker != 0xE0 { insertAt = i }
            i = end
        }
        throw MetaError.jpegMalformed
    }

    private static func readEmbeddedXMP(_ data: Data) throws -> String? {
        let bytes = [UInt8](data)
        guard let packet = try jpegXMPLocation(bytes).packet else { return nil }
        let start = packet.lowerBound + 4 + headerBytes.count
        guard let value = String(bytes: bytes[start..<packet.upperBound], encoding: .utf8) else {
            throw MetaError.xmpUnreadable
        }
        return value
    }

    static func snapshot(_ u: URL) -> MetaSnapshot {
        var s = MetaSnapshot()
        let sc = sidecar(u)
        if FileManager.default.fileExists(atPath: sc.path) { s.hasSidecar = true }
        var existing: String?
        if isJPEG(u), let d = try? Data(contentsOf: u), let x = embeddedXMP(d) {
            s.hasEmbeddedXMP = true
            existing = x
        }
        if existing == nil, s.hasSidecar {
            existing = try? String(contentsOf: sc, encoding: .utf8)
        }
        guard let existing, let data = existing.data(using: .utf8),
              let doc = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              let root = doc.rootElement(), let desc = firstDescription(root) else { return s }
        if let subject = child(desc, "subject"), let bag = child(subject, "Bag") {
            s.keywords = (bag.children ?? []).compactMap { $0.stringValue }
        }
        if let d = child(desc, "description"), let alt = child(d, "Alt") {
            s.description = (alt.children ?? []).compactMap { $0.stringValue }.joined(separator: " | ")
        }
        s.instructions = child(desc, "Instructions")?.stringValue ?? ""
        s.label = labelParts(in: xmpNodes("Label", in: root)).joined(separator: birdSeparator)
        s.bird = child(desc, "BirdSpecies")?.stringValue
        if let r = xmpNodes("Rating", in: root).last?.stringValue,
           let v = Int(r.trimmingCharacters(in: .whitespacesAndNewlines)), (-1...5).contains(v) {
            s.rating = v
        }
        return s
    }

    /// 只改 xmp:Rating，不动说明/关键词/标签。rating 为 0~5 星，-1 表示拒绝。
    static func setRating(to u: URL, rating: Int, backupDir: URL) throws -> WriteOutcome {
        let lock = writeLock(for: u)
        lock.lock()
        defer { lock.unlock() }

        let backup = backupDir.appendingPathComponent(u.lastPathComponent + ".before-rating.xmp")
        return try writeMetadata(to: u, backup: backup, note: "星级 \(rating)") {
            try ratingOnlyXMP(existing: $0, rating: rating)
        }
    }

    /// 在已有 XMP 上只设置 Rating；没有现成 XMP 时生成一个最小合法包。
    private static func ratingOnlyXMP(existing: String?, rating: Int) throws -> String {
        guard let existing else {
            return """
            \(packetBegin)
            <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Kingfisher-PhotoSelector">
              <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/">
                  <xmp:Rating>\(rating)</xmp:Rating>
                </rdf:Description>
              </rdf:RDF>
            </x:xmpmeta>
            \(packetEnd)
            """
        }
        let (root, desc) = try parseForWriting(existing)
        updateRating(rating, root: root, description: desc)
        return packetBegin + "\n" + root.xmlString + "\n" + packetEnd
    }

    static func injectXMP(into data: Data, xmp: String) throws -> Data {
        let b = [UInt8](data)
        guard b.count > 4, b[0] == 0xFF, b[1] == 0xD8 else { throw MetaError.jpegMalformed }
        let payload = headerBytes + Array(xmp.utf8)
        let segLen = payload.count + 2
        guard segLen <= 0xFFFF else { throw MetaError.xmpTooLarge }
        let segment: [UInt8] = [0xFF, 0xE1, UInt8(segLen >> 8), UInt8(segLen & 0xFF)] + payload

        let location = try jpegXMPLocation(b)
        let range = location.packet ?? (location.insertAt..<location.insertAt)
        var out = Data()
        out.reserveCapacity(b.count - range.count + segment.count)
        out.append(contentsOf: b[..<range.lowerBound])
        out.append(contentsOf: segment)
        out.append(contentsOf: b[range.upperBound...])
        return out
    }

    private static func readSidecar(_ url: URL) throws -> String? {
        do { return try String(contentsOf: url, encoding: .utf8) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private static func writeMetadata(to url: URL, backup: URL, note: String,
                                      update: (String?) throws -> String) throws -> WriteOutcome {
        guard isSupported(url) else { throw MetaError.unsupportedFormat(url.pathExtension) }
        let sc = sidecar(url)
        let side = try readSidecar(sc)
        if isJPEG(url) {
            let original = try Data(contentsOf: url)
            let embedded = try readEmbeddedXMP(original)
            let updated = try update(embedded ?? side)
            let updatedSide = try side.map { try update($0) }
            let photo = try injectXMP(into: original, xmp: updated)
            try backupJPEG(embedded: embedded, side: side, to: backup)
            try writeJPEG(photo, original: original, to: url, side: updatedSide)
            return WriteOutcome(fileName: url.lastPathComponent, method: "JPG 内嵌 XMP", note: note)
        }
        let updated = try update(side)
        if let side { try writeBackupIfMissing(side, to: backup) }
        try updated.write(to: sc, atomically: true, encoding: .utf8)
        return WriteOutcome(fileName: url.lastPathComponent, method: "同名 .xmp 侧车", note: note)
    }

    private static func backupJPEG(embedded: String?, side: String?, to backup: URL) throws {
        let originals = [embedded.map { "EMBEDDED\n" + $0 }, side.map { "SIDECAR\n" + $0 }].compactMap { $0 }
        if !originals.isEmpty { try writeBackupIfMissing(originals.joined(separator: "\n---\n"), to: backup) }
    }

    private static func writeJPEG(_ photo: Data?, original: Data, to url: URL, side: String?) throws {
        if let photo { try photo.write(to: url, options: .atomic) }
        do { try side?.write(to: sidecar(url), atomically: true, encoding: .utf8) }
        catch {
            if photo != nil { try original.write(to: url, options: .atomic) }
            throw error
        }
    }

    /// 备份原始元数据：**已存在时不覆盖**——永远保留第一次写入前的原始状态，
    /// 避免反复写入时把最初备份冲掉（备份随照片放在同目录，2026-11-20 用户要求）。
    private static func writeBackupIfMissing(_ content: String, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var directory: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &directory) {
            if directory.boolValue { throw CocoaError(.fileWriteFileExists) }
            return
        }
        try content.write(to: url, atomically: true, encoding: .utf8)
    }
}
