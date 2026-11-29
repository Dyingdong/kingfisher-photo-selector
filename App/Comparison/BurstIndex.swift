import Foundation
import ImageIO

struct ComparisonGroup: Identifiable, Codable {
    let id: String
    let photos: [URL]
    let dates: [URL: Date]
}

enum BurstIndex {
    private struct Frame {
        let url: URL
        let time: Date?
        let fraction: Double?
        let modified: Date
        let camera: String
        let focalLength: Double?
        let sequence: Int?
    }

    struct FileStamp: Codable, Equatable {
        let modified: Date?
        let bytes: Int?
    }

    struct Snapshot: Codable {
        let files: [URL: FileStamp]
        let groups: [ComparisonGroup]
    }

    static func scan(_ directory: URL) throws -> [ComparisonGroup] {
        try scanSnapshot(directory).groups
    }

    static func scanSnapshot(_ directory: URL, cached: Snapshot? = nil) throws -> Snapshot {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        var readError: Error?
        let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        ) { _, error in
            readError = error
            return false
        }
        guard let enumerator else { throw CocoaError(.fileReadUnknown) }
        var files: [URL: FileStamp] = [:]
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            guard MetadataWriter.isRAW(url) else { continue }
            let values = try url.resourceValues(forKeys: keys)
            guard values.isRegularFile == true else { continue }
            files[url] = FileStamp(modified: values.contentModificationDate, bytes: values.fileSize)
        }
        if let readError { throw readError }
        if let cached, cached.files == files {
            let members = cached.groups.flatMap(\.photos)
            if members.count == files.count, Set(members) == Set(files.keys),
               Set(cached.groups.map(\.id)).count == cached.groups.count,
               cached.groups.allSatisfy({ !$0.photos.isEmpty }) {
                return cached
            }
        }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let frames = try files.map { url, stamp in
            try Task.checkCancellation()
            return frame(url, modified: stamp.modified, parser: parser)
        }
        return Snapshot(files: files, groups: groups(frames))
    }

    private static func frame(_ url: URL, modified: Date?, parser: DateFormatter) -> Frame {
        let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [String: Any] ?? [:]
        let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        let auxiliary = properties[kCGImagePropertyExifAuxDictionary as String] as? [String: Any] ?? [:]
        let canon = properties[kCGImagePropertyMakerCanonDictionary as String] as? [String: Any] ?? [:]
        let make = tiff[kCGImagePropertyTIFFMake as String] as? String ?? ""
        let model = tiff[kCGImagePropertyTIFFModel as String] as? String ?? ""
        let serial = (exif[kCGImagePropertyExifBodySerialNumber as String]
                      ?? auxiliary[kCGImagePropertyExifAuxSerialNumber as String]
                      ?? canon[kCGImagePropertyMakerCanonCameraSerialNumber as String])
            .map { String(describing: $0) } ?? ""
        let fraction = (exif[kCGImagePropertyExifSubsecTimeOriginal as String] ?? exif["SubSecTimeOriginal"]).flatMap {
            let digits = String(describing: $0).trimmingCharacters(in: .whitespacesAndNewlines)
            return digits.isEmpty ? nil : Double("0." + digits)
        }
        let time = (exif[kCGImagePropertyExifDateTimeOriginal as String] as? String).flatMap { parser.date(from: $0) }
        return Frame(url: url, time: time, fraction: fraction, modified: modified ?? .distantPast,
                     camera: model.isEmpty ? "" : [make, model, serial].joined(separator: "|"),
                     focalLength: exif[kCGImagePropertyExifFocalLength as String] as? Double,
                     sequence: (canon["SequenceNumber"] as? Int).flatMap { $0 > 0 ? $0 : nil })
    }

    private static func order(_ frame: Frame) -> Date {
        frame.time?.addingTimeInterval(frame.fraction ?? 0) ?? frame.modified
    }

    private static func follows(_ previous: Frame, _ next: Frame) -> Bool {
        guard let earlier = previous.time, let later = next.time else { return false }
        if let first = previous.focalLength, let second = next.focalLength, abs(first - second) > 1 {
            return false
        }
        if let first = previous.sequence, let second = next.sequence {
            return second > first && second - first == 1 && later.timeIntervalSince(earlier) <= 1
        }
        if previous.fraction != nil, next.fraction != nil {
            return order(next).timeIntervalSince(order(previous)) <= 0.45
        }
        // 只有整秒时间时，按同秒聚合，避免把跨秒散拍串成一组。
        return earlier == later
    }

    private static func groups(_ frames: [Frame]) -> [ComparisonGroup] {
        let sorted = frames.sorted {
            let first = order($0), second = order($1)
            return first == second ? $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending : first < second
        }
        let cameras = Dictionary(grouping: sorted.indices) { index in
            let frame = sorted[index]
            return frame.url.deletingLastPathComponent().path + "\u{0}" + frame.camera
        }
        var bursts: [[Int]] = []
        var singles: [Int] = []
        for indices in cameras.values {
            var sequence: [Int] = []
            for index in indices {
                if let last = sequence.last,
                   sorted[index].camera.isEmpty || !follows(sorted[last], sorted[index]) {
                    if sequence.count > 1 { bursts.append(sequence) } else { singles.append(last) }
                    sequence.removeAll(keepingCapacity: true)
                }
                sequence.append(index)
            }
            if sequence.count > 1 { bursts.append(sequence) } else { singles.append(contentsOf: sequence) }
        }
        return (bursts + singles.map { [$0] }).sorted { $0[0] < $1[0] }.map { indices in
            let photos = indices.map { sorted[$0].url }
            let dates = Dictionary(uniqueKeysWithValues: indices.map { (sorted[$0].url, order(sorted[$0])) })
            return ComparisonGroup(id: photos[0].path, photos: photos, dates: dates)
        }
    }
}
