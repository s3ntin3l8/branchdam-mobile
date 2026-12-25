import Foundation

public struct AppleOtgCandidate: Equatable, Sendable {
    public let url: URL
    public let relativePath: String
    public let fileName: String
    public let sizeBytes: Int64
    public let lastModifiedUnix: Int64
    public let isRaw: BooleanLiteralType
    public let isVideo: BooleanLiteralType

    public init(
        url: URL,
        relativePath: String,
        fileName: String,
        sizeBytes: Int64,
        lastModifiedUnix: Int64,
        isRaw: Bool,
        isVideo: Bool
    ) {
        self.url = url
        self.relativePath = relativePath
        self.fileName = fileName
        self.sizeBytes = sizeBytes
        self.lastModifiedUnix = lastModifiedUnix
        self.isRaw = isRaw
        self.isVideo = isVideo
    }

    /// The engine's local ID for this card file: its URL plus size and
    /// modification time. A reformatted card reuses names like
    /// DCIM/100CANON/IMG_0001.CR3 for new shots; folding size and mtime in
    /// keeps those from being compared against the old file's hash, while
    /// a re-read of the same file that yields different bytes still is.
    public var localID: String {
        "\(url.absoluteURL.absoluteString)#\(sizeBytes)-\(lastModifiedUnix)"
    }

    public static let rawExtensions: Set<String> = [
        "dng", "cr3", "cr2", "arw", "nef", "nrw", "orf", "rw2", "pef", "raf", "3fr", "srw"
    ]

    public static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "heic", "heif", "png", "webp", "tif", "tiff", "gif", "bmp"
    ]

    public static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "avi", "mkv", "webm", "wmv", "mts", "m2ts", "ts",
        "3gp", "flv", "mpg", "mpeg", "lrf", "braw", "r3d", "crm", "ari", "mxf"
    ]

    /// Files cameras write next to the media (thumbnails, proxies, index
    /// and playlist files). Not imported, and not worth telling the user about.
    public static let housekeepingExtensions: Set<String> = [
        "thm", "lrv", "ctg", "bdm", "cpi", "mpl", "dat", "idx"
    ]

    public static func isRawExtension(_ fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return rawExtensions.contains(ext)
    }

    public static func isVideoExtension(_ fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return videoExtensions.contains(ext)
    }

    public static func isSupportedMedia(_ fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return rawExtensions.contains(ext) || imageExtensions.contains(ext) || videoExtensions.contains(ext)
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 B" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useAll]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

/// The files a scan found but will not import, so the user does not format
/// a card believing everything on it was copied.
public struct AppleOtgOtherFiles: Equatable, Sendable {
    public let count: Int
    /// Distinct lowercased extensions, sorted, without the dot.
    public let extensions: [String]

    public init(count: Int = 0, extensions: [String] = []) {
        self.count = count
        self.extensions = extensions
    }

    /// The notice shown to the user, or nil when nothing is left out.
    public var notice: String? {
        guard count > 0 else { return nil }
        guard !extensions.isEmpty else {
            return String(localized: "\(count) other files are not imported")
        }
        let list = extensions.map { ".\($0)" }.joined(separator: ", ")
        return String(localized: "\(count) other files are not imported (\(list))")
    }
}

public struct AppleOtgScanResult: Equatable, Sendable {
    public let deviceLabel: String
    public let rootUrl: URL
    public let candidates: [AppleOtgCandidate]
    public let totalSizeBytes: Int64
    public let rawCount: Int
    public let jpegCount: Int
    public let videoCount: Int
    public let otherFiles: AppleOtgOtherFiles

    public init(
        deviceLabel: String,
        rootUrl: URL,
        candidates: [AppleOtgCandidate],
        otherFiles: AppleOtgOtherFiles = AppleOtgOtherFiles()
    ) {
        self.otherFiles = otherFiles
        self.deviceLabel = deviceLabel
        self.rootUrl = rootUrl
        self.candidates = candidates
        self.totalSizeBytes = candidates.reduce(0) { $0 + $1.sizeBytes }
        self.rawCount = candidates.filter { $0.isRaw }.count
        self.videoCount = candidates.filter { $0.isVideo }.count
        self.jpegCount = candidates.filter { !$0.isRaw && !$0.isVideo }.count
    }

    public var totalCount: Int {
        return candidates.count
    }

    public var formattedTotalSize: String {
        return AppleOtgCandidate.formatBytes(totalSizeBytes)
    }
}

public enum AppleOtgCardScanner {

    public static func scanDirectory(
        at directory: URL,
        deviceLabel: String = "SD Card"
    ) -> AppleOtgScanResult {
        var candidates: [AppleOtgCandidate] = []
        var otherCount = 0
        var otherExtensions: Set<String> = []
        let fileManager = FileManager.default

        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .producesRelativePathURLs]
        ) else {
            return AppleOtgScanResult(deviceLabel: deviceLabel, rootUrl: directory, candidates: [])
        }

        let rootPath = directory.standardizedFileURL.path

        for case let fileURL as URL in enumerator {
            let fileName = fileURL.lastPathComponent
            if fileName.hasPrefix(".") { continue }

            if AppleOtgCandidate.isSupportedMedia(fileName) {
                let resourceValues = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
                guard resourceValues?.isRegularFile == true else { continue }

                let sizeBytes = Int64(resourceValues?.fileSize ?? 0)
                let modDate = resourceValues?.contentModificationDate ?? Date()
                let lastModUnix = Int64(modDate.timeIntervalSince1970)

                let fullPath = fileURL.standardizedFileURL.path
                var relativePath = fullPath
                if fullPath.hasPrefix(rootPath) {
                    relativePath = String(fullPath.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                }
                if relativePath.isEmpty {
                    relativePath = fileName
                }

                candidates.append(
                    AppleOtgCandidate(
                        url: fileURL,
                        relativePath: relativePath,
                        fileName: fileName,
                        sizeBytes: sizeBytes,
                        lastModifiedUnix: lastModUnix,
                        isRaw: AppleOtgCandidate.isRawExtension(fileName),
                        isVideo: AppleOtgCandidate.isVideoExtension(fileName)
                    )
                )
            } else {
                let ext = (fileName as NSString).pathExtension.lowercased()
                if AppleOtgCandidate.housekeepingExtensions.contains(ext) { continue }
                let resourceValues = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
                guard resourceValues?.isRegularFile == true else { continue }
                otherCount += 1
                if !ext.isEmpty { otherExtensions.insert(ext) }
            }
        }

        return AppleOtgScanResult(
            deviceLabel: deviceLabel,
            rootUrl: directory,
            candidates: candidates,
            otherFiles: AppleOtgOtherFiles(count: otherCount, extensions: otherExtensions.sorted())
        )
    }
}
