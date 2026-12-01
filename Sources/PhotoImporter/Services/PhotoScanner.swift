import Foundation
import ImageIO
import CoreServices

/// Walks a volume and extracts metadata for every photo. Uses macOS's
/// `ImageIO` framework, which reads EXIF from every mainstream camera
/// format — including CR3 and HEIC — natively on macOS 13+.
enum PhotoScanner {
    /// Scan `root` recursively. Designed to run on a background queue;
    /// callers typically wrap in `Task.detached(priority: .userInitiated)`.
    /// Uses `FileType.allKnownExtensions` so videos are picked up alongside
    /// stills — the template-rule Video filter needs them in the scan list.
    ///
    /// - `excluding`: folder paths not to descend into. A source *folder*
    ///   passes the destination and backup folders, so photos imported into
    ///   a folder inside the source aren't offered for import again.
    /// - `progress`: called with the number of photos/videos found so far,
    ///   every hundred or so — a folder of many card copies can take a while.
    /// - Stops early (returning what it has) when the calling task is
    ///   cancelled, e.g. because another source was clicked.
    static func scan(
        at root: URL,
        excluding excluded: Set<String> = [],
        progress: ((Int) -> Void)? = nil
    ) -> [PhotoFile] {
        let excludedPaths = Set(excluded.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey, .isDirectoryKey]
        let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )
        guard let enumerator else { return [] }

        var results: [PhotoFile] = []
        var sidecars: [(url: URL, size: Int64)] = []
        var visited = 0
        for case let url as URL in enumerator {
            visited += 1
            if visited % 64 == 0 && Task.isCancelled { break }
            if !excludedPaths.isEmpty, excludedPaths.contains(url.standardizedFileURL.path),
               (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                enumerator.skipDescendants()
                continue
            }
            let ext = url.pathExtension.lowercased()
            let isSidecar = FileType.sidecarExtensions.contains(ext)
            guard isSidecar || FileType.allKnownExtensions.contains(ext) else { continue }
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile ?? false else { continue }
            let size = Int64(values?.fileSize ?? 0)
            if isSidecar {
                sidecars.append((url, size))
                continue
            }
            let meta = extractMeta(from: url)
            results.append(PhotoFile(path: url, sizeBytes: size, meta: meta))
            if let progress, results.count % 100 == 0 { progress(results.count) }
        }
        attachSidecars(sidecars, to: &results)
        return results
    }

    /// Hang each sidecar (`.AAE`) on the photo or video with the same folder
    /// and base name — or, for iOS's second edit record `IMG_O1234.AAE`, the
    /// name without the `O` — preferring a JPEG/HEIC over a RAW over a video
    /// when a stem has several. A sidecar with no matching file is dropped:
    /// on its own it describes nothing.
    static func attachSidecars(_ sidecars: [(url: URL, size: Int64)], to photos: inout [PhotoFile]) {
        guard !sidecars.isEmpty else { return }
        func key(_ url: URL) -> String {
            url.deletingLastPathComponent().path + "\u{1F}"
                + url.deletingPathExtension().lastPathComponent.lowercased()
        }
        func rank(_ p: PhotoFile) -> Int {
            let ext = p.path.pathExtension.lowercased()
            if FileType.jpgExtensions.contains(ext) { return 0 }
            if FileType.rawExtensions.contains(ext) { return 1 }
            return 2
        }
        var owner: [String: Int] = [:]
        for (i, p) in photos.enumerated() {
            let k = key(p.path)
            if let current = owner[k], rank(photos[current]) <= rank(p) { continue }
            owner[k] = i
        }
        var touched: Set<Int> = []
        for sidecar in sidecars {
            let stem = sidecar.url.deletingPathExtension().lastPathComponent
            var match = owner[key(sidecar.url)]
            if match == nil, let r = stem.range(of: "_O", options: [.caseInsensitive]),
               r.upperBound < stem.endIndex {
                // IMG_O5539 → IMG_5539
                let plain = stem.replacingCharacters(in: r, with: "_")
                let candidate = sidecar.url.deletingLastPathComponent()
                    .appendingPathComponent(plain).appendingPathExtension(sidecar.url.pathExtension)
                match = owner[key(candidate)]
            }
            guard let i = match else { continue }
            photos[i].companions.append(CompanionFile(
                path: sidecar.url,
                sizeBytes: sidecar.size,
                suffix: CompanionFile.sidecarSuffix(
                    photoStem: photos[i].path.deletingPathExtension().lastPathComponent,
                    sidecarStem: stem
                )
            ))
            touched.insert(i)
        }
        for i in touched {
            photos[i].companions = CompanionFile.uniquified(photos[i].companions)
        }
    }

    static func extractMeta(from url: URL) -> PhotoMeta {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        else {
            return mtimeFallback(url: url)
        }
        return meta(fromProperties: props, fallbackDate: fileMtime(url: url))
    }

    /// Build `PhotoMeta` from an ImageIO-style properties dictionary
    /// (`{Exif}`, `{TIFF}`, … sub-dictionaries). Shared by the card scanner,
    /// which gets it from `CGImageSource`, and connected devices, where
    /// ImageCaptureCore returns the same shape from the camera's metadata.
    ///
    /// `fallbackDate` stands in when the dictionary carries no capture date
    /// (file mtime for a card, the device's own capture date for a device).
    static func meta(fromProperties props: [String: Any], fallbackDate: @autoclosure () -> Date?) -> PhotoMeta {
        let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        func exifValue(_ key: CFString, _ fallbackKey: String) -> Any? {
            exif?[key as String] ?? exif?[fallbackKey]
        }
        let make = tiff?[kCGImagePropertyTIFFMake as String] as? String
        let model = tiff?[kCGImagePropertyTIFFModel as String] as? String
        let lens = exifValue(kCGImagePropertyExifLensModel, "LensModel") as? String
        let serial = exifValue(kCGImagePropertyExifBodySerialNumber, "BodySerialNumber") as? String
        let owner = exifValue(kCGImagePropertyExifCameraOwnerName, "CameraOwnerName") as? String
        let subsec = exifValue(kCGImagePropertyExifSubsecTimeOriginal, "SubsecTimeOriginal") as? String
        let iso: Int? = {
            let raw = exif?[kCGImagePropertyExifISOSpeedRatings as String]
            if let arr = raw as? [NSNumber], let first = arr.first {
                return first.intValue
            }
            if let n = raw as? NSNumber {
                return n.intValue
            }
            return nil
        }()
        let shutter: String? = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber).map(rationalString(seconds:))
        let aperture: String? = (exif?[kCGImagePropertyExifFNumber as String] as? NSNumber).map { String(format: "%.1f", $0.doubleValue) }
        let fl: String? = (exif?[kCGImagePropertyExifFocalLength as String] as? NSNumber).map { String(format: "%.1f mm", $0.doubleValue) }

        var date: Date? = nil
        if let ds = exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String {
            date = parseExifDateTime(ds)
        }
        if date == nil, let ds = exif?[kCGImagePropertyExifDateTimeDigitized as String] as? String {
            date = parseExifDateTime(ds)
        }
        if date == nil, let ds = tiff?[kCGImagePropertyTIFFDateTime as String] as? String {
            date = parseExifDateTime(ds)
        }

        let anyTag = date != nil || make != nil || model != nil || lens != nil
            || iso != nil || shutter != nil || aperture != nil || fl != nil
            || serial != nil || owner != nil || subsec != nil

        if !anyTag {
            return PhotoMeta(
                date: fallbackDate(),
                cameraMake: nil, cameraModel: nil, cameraSerial: nil, cameraOwner: nil,
                lens: nil,
                iso: nil, shutter: nil, aperture: nil, focalLength: nil,
                subSecond: nil,
                fromExif: false
            )
        }
        // If ImageIO resolved some fields but not a date, still fall back
        // for the date so folder templates involving {date:...} work.
        let resolvedDate = date ?? fallbackDate()
        return PhotoMeta(
            date: resolvedDate,
            cameraMake: make.nilIfEmpty,
            cameraModel: model.nilIfEmpty,
            cameraSerial: serial.nilIfEmpty,
            cameraOwner: owner.nilIfEmpty,
            lens: lens.nilIfEmpty,
            iso: iso,
            shutter: shutter.nilIfEmpty,
            aperture: aperture.nilIfEmpty,
            focalLength: fl.nilIfEmpty,
            subSecond: subsec.nilIfEmpty,
            fromExif: true
        )
    }

    private static func mtimeFallback(url: URL) -> PhotoMeta {
        PhotoMeta(
            date: fileMtime(url: url),
            cameraMake: nil, cameraModel: nil, cameraSerial: nil, cameraOwner: nil,
            lens: nil,
            iso: nil, shutter: nil, aperture: nil, focalLength: nil,
            subSecond: nil,
            fromExif: false
        )
    }

    private static func fileMtime(url: URL) -> Date? {
        let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        return vals?.contentModificationDate
    }

    /// EXIF DateTime format: `YYYY:MM:DD HH:MM:SS` in local time.
    private static func parseExifDateTime(_ s: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.date(from: s.trimmingCharacters(in: .whitespaces))
    }

    /// Convert a shutter speed (e.g. 0.005) to its usual `1/200` rendering.
    private static func rationalString(seconds: NSNumber) -> String {
        let v = seconds.doubleValue
        if v <= 0 { return "0" }
        if v >= 1 {
            // "2.5" or "30"
            if v.rounded() == v { return "\(Int(v))" }
            return String(format: "%.1f", v)
        }
        let denom = Int((1.0 / v).rounded())
        return "1/\(denom)"
    }
}

private extension Optional where Wrapped == String {
    /// Trim surrounding whitespace and newlines, then nil out empties. EXIF
    /// values from some cameras arrive padded (e.g. `"AF 27-1.2 XF     "`
    /// from a Fuji lens tag); trailing whitespace in a path component is
    /// both ugly and surprising, so it gets stripped at the source.
    var nilIfEmpty: String? {
        switch self {
        case .some(let s):
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        case .none: return nil
        }
    }
}
