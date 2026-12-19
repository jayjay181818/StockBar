import CryptoKit
import Foundation

enum PersonalUpdateError: Error, LocalizedError {
    case drive, waiting, untrusted, install, incompatible

    var errorDescription: String? {
        switch self {
        case .drive: "Check iCloud Drive access and make sure Stockbar Private Updates is a private, unshared folder."
        case .waiting: "Waiting for iCloud Drive to finish syncing the update. Try again shortly."
        case .untrusted: "Stockbar couldn’t verify the private update. Your current copy is unchanged."
        case .install: "Couldn’t replace Stockbar. Check that you can write to its Applications folder."
        case .incompatible: "This update needs a newer version of macOS."
        }
    }
}

/// A release consists of two immutable files. Only a signed announcement
/// names a build, and it binds the exact ZIP bytes before any extraction.
struct PersonalUpdate: Sendable {
    static let keyName = "StockbarPersonalUpdateKey"
    static let folderName = "Stockbar Private Updates"
    static let prefix = "Stockbar-Personal-"
    static let maximumArchive = 128 * 1_024 * 1_024
    let build: String
    let digest: Data

    var archiveName: String { Self.prefix + build + ".zip" }
    var announcementName: String { Self.prefix + build + ".update" }

    static func version(_ string: String) -> [Int]? {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var result = [0, 0, 0]
        for (index, part) in parts.enumerated() {
            guard part.count <= 9, let number = Int(part), number >= 0, String(number) == part else { return nil }
            result[index] = number
        }
        return result
    }

    static func newest(in names: [String]) -> String? {
        names.compactMap { name -> String? in
            guard name.hasPrefix(prefix), name.hasSuffix(".update") else { return nil }
            let build = String(name.dropFirst(prefix.count).dropLast(".update".count))
            return version(build) == nil ? nil : build
        }.max { (version($0) ?? []).lexicographicallyPrecedes(version($1) ?? []) }
    }

    func isNewer(than current: String) -> Bool {
        guard let installed = Self.version(current), let candidate = Self.version(build) else { return false }
        return installed.lexicographicallyPrecedes(candidate)
    }

    static func verify(_ data: Data, build: String, key: String) throws -> PersonalUpdate {
        guard version(build) != nil, data.count <= 1_024,
              let bytes = Data(base64Encoded: key),
              let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: bytes),
              verifier.isValidSignature(data.prefix(64), for: data.dropFirst(64)) else {
            throw PersonalUpdateError.untrusted
        }
        // The domain and exact canonical build are signed, not taken on trust from a filename.
        let header = Data("Stockbar-Personal-v1\n\(build)\n".utf8)
        let payload = data.dropFirst(64)
        guard payload.starts(with: header), payload.count == header.count + SHA256.byteCount else {
            throw PersonalUpdateError.untrusted
        }
        return Self(build: build, digest: Data(payload.suffix(SHA256.byteCount)))
    }

    func verifyArchive(_ data: Data) throws {
        guard !data.isEmpty, data.count <= Self.maximumArchive, Data(SHA256.hash(data: data)) == digest else {
            throw PersonalUpdateError.untrusted
        }
    }
}

/// Shared with the local publisher. Only direct children of the user's
/// private iCloud Drive are used. No URL or path comes from the announcement.
enum PersonalUpdateDrive {
    static func validate(_ url: URL, directory: Bool) throws {
        let flags = try url.resourceValues(forKeys: [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isUbiquitousItemKey,
            .ubiquitousItemIsSharedKey, .ubiquitousItemHasUnresolvedConflictsKey
        ])
        guard url.path == url.resolvingSymlinksInPath().path,
              flags.isSymbolicLink == false, flags.isUbiquitousItem == true,
              flags.ubiquitousItemIsShared == false, flags.ubiquitousItemHasUnresolvedConflicts != true,
              directory ? flags.isDirectory == true : flags.isRegularFile == true else {
            throw PersonalUpdateError.drive
        }
    }

    static func folder(create: Bool = false) throws -> URL {
        let manager = FileManager.default
        let drive = manager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        try validate(drive, directory: true)
        let folder = drive.appendingPathComponent(PersonalUpdate.folderName, isDirectory: true)
        if create && !manager.fileExists(atPath: folder.path) {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try validate(folder, directory: true)
        return folder
    }

    static func read(_ file: URL, limit: Int) throws -> Data {
        try validate(file.deletingLastPathComponent(), directory: true)
        guard FileManager.default.fileExists(atPath: file.path) else { throw PersonalUpdateError.waiting }
        try validate(file, directory: false)
        let values = try file.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
        if values.ubiquitousItemDownloadingStatus != .current {
            try FileManager.default.startDownloadingUbiquitousItem(at: file)
            throw PersonalUpdateError.waiting
        }
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw PersonalUpdateError.drive }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_nlink == 1,
              status.st_size > 0, status.st_size <= limit,
              let data = try handle.read(upToCount: Int(status.st_size) + 1), data.count == status.st_size else {
            throw PersonalUpdateError.untrusted
        }
        return data
    }

    static func latest(key: String) throws -> PersonalUpdate {
        let directory = try folder()
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        guard let build = PersonalUpdate.newest(in: names) else { throw PersonalUpdateError.waiting }
        let url = directory.appendingPathComponent(PersonalUpdate.prefix + build + ".update")
        return try PersonalUpdate.verify(read(url, limit: 1_024), build: build, key: key)
    }

    static func archive(for update: PersonalUpdate) throws -> Data {
        let url = try folder().appendingPathComponent(update.archiveName)
        let data = try read(url, limit: PersonalUpdate.maximumArchive)
        try update.verifyArchive(data)
        return data
    }
}
