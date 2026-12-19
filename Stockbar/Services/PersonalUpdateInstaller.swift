import Foundation
import Security

/// The installed app supplies this identity. It cannot be changed by the
/// release announcement or by a bundle placed in iCloud Drive.
struct PersonalUpdateIdentity: Sendable {
    let bundleID: String
    let appID: String
    let team: String
    let key: String

    func validate(_ info: [String: Any], build: String) throws {
        guard info["StockbarPersonalRelease"] as? Bool == true,
              info[PersonalUpdate.keyName] as? String == key,
              info["CFBundleIdentifier"] as? String == bundleID,
              info["CFBundleExecutable"] as? String == "Stockbar",
              info["CFBundleVersion"] as? String == build,
              info["SUEnableAutomaticChecks"] as? Bool == false,
              !info.keys.contains(where: { $0.hasSuffix("FeedURL") }) else {
            throw PersonalUpdateError.untrusted
        }
        guard let minimum = info["LSMinimumSystemVersion"] as? String,
              let parts = PersonalUpdate.version(minimum) else { throw PersonalUpdateError.untrusted }
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(
            majorVersion: parts[0], minorVersion: parts[1], patchVersion: parts[2]
        )) else { throw PersonalUpdateError.incompatible }
    }

    func verify(_ app: URL, build: String) throws {
        // Check every architecture and nested component. The Developer ID,
        // team and application identifier must survive certificate renewal.
        let rule = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists "
            + "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        var requirement: SecRequirement?
        var code: SecStaticCode?
        var details: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard app.path == app.resolvingSymlinksInPath().path,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &details) == errSecSuccess,
              let metadata = details as? [String: Any],
              metadata[kSecCodeInfoIdentifier as String] as? String == bundleID,
              metadata[kSecCodeInfoTeamIdentifier as String] as? String == team,
              let entitlements = metadata[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              entitlements["com.apple.application-identifier"] as? String == appID,
              entitlements["com.apple.developer.team-identifier"] as? String == team,
              entitlements.count == 2,
              let info = metadata[kSecCodeInfoPList as String] as? [String: Any] else {
            throw PersonalUpdateError.untrusted
        }
        try validate(info, build: build)
        try Self.run("/usr/sbin/spctl", ["--assess", "--type", "execute", app.path])
    }

    private static func run(_ path: String, _ arguments: [String]) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw PersonalUpdateError.untrusted }
    }

    func stage(_ update: PersonalUpdate, archive: Data, beside app: URL) throws -> StagedPersonalUpdate {
        try update.verifyArchive(archive)
        let manager = FileManager.default
        let directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                        appropriateFor: app, create: true).resolvingSymlinksInPath()
        let stage = StagedPersonalUpdate(directory: directory)
        do {
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let zip = directory.appendingPathComponent(update.archiveName)
            try archive.write(to: zip, options: .withoutOverwriting)
            try Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, directory.path])
            try verify(stage.app, build: update.build)
            return stage
        } catch {
            stage.discard()
            throw error
        }
    }
}

struct StagedPersonalUpdate: Sendable {
    let directory: URL
    var app: URL { directory.appendingPathComponent("Stockbar.app", isDirectory: true) }

    /// Swap on the installation volume. The old copy stays available for
    /// rollback until Launch Services accepts the new one. No admin helper.
    func swap(with installed: URL) throws {
        guard installed.path == installed.resolvingSymlinksInPath().path,
              app.path == app.resolvingSymlinksInPath().path,
              renamex_np(app.path, installed.path, UInt32(RENAME_SWAP)) == 0 else {
            throw PersonalUpdateError.install
        }
    }

    func discard() {
        try? FileManager.default.removeItem(at: directory)
    }
}
