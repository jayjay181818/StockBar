// Compiled alongside the app's reader and installer by package_personal.py.
// Private folder and release filenames are fixed, never supplied as paths.
import Foundation

@main
struct PublishPersonal {
    static func main() {
        do {
            try publish()
        } catch {
            FileHandle.standardError.write(Data("Private iCloud publication failed.\n".utf8))
            exit(1)
        }
    }

    private static func publish() throws {
        let args = CommandLine.arguments
        guard args.count == 8, let build = PersonalUpdate.version(args[1]) else { throw PersonalUpdateError.untrusted }
        let identity = PersonalUpdateIdentity(bundleID: args[2], appID: args[3], team: args[4], key: args[5])
        let notice = try Data(contentsOf: URL(fileURLWithPath: args[6]))
        let update = try PersonalUpdate.verify(notice, build: args[1], key: identity.key)
        let archive = try Data(contentsOf: URL(fileURLWithPath: args[7]))
        // Dry-run precisely the checks the receiving app will perform.
        let stage = try identity.stage(update, archive: archive, beside: URL(fileURLWithPath: args[7]))
        defer { stage.discard() }

        let folder = try PersonalUpdateDrive.folder(create: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        if let last = PersonalUpdate.newest(in: names) {
            let current = try PersonalUpdateDrive.latest(key: identity.key)
            guard current.build == last, let previous = PersonalUpdate.version(last),
                  previous.lexicographicallyPrecedes(build) || last == update.build else {
                throw PersonalUpdateError.untrusted
            }
        }
        try deliver(archive, named: update.archiveName, in: folder)
        // A partial sync never advertises a new release before its ZIP is written.
        try deliver(notice, named: update.announcementName, in: folder)
        let readback = try PersonalUpdateDrive.latest(key: identity.key)
        guard readback.build == update.build, try PersonalUpdateDrive.archive(for: readback) == archive else {
            throw PersonalUpdateError.untrusted
        }
    }

    private static func deliver(_ data: Data, named name: String, in folder: URL) throws {
        try PersonalUpdateDrive.validate(folder, directory: true)
        let target = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: target.path) {
            // No replacement even if an iCloud conflict arrived during staging.
            let temp = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
            try data.write(to: temp, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: temp) }
            guard renamex_np(temp.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
                throw PersonalUpdateError.drive
            }
        }
        // Allow File Provider a moment to register the new item.
        for _ in 0..<30 {
            if let stored = try? PersonalUpdateDrive.read(target, limit: data.count), stored == data { return }
            Thread.sleep(forTimeInterval: 0.5)
        }
        throw PersonalUpdateError.drive
    }
}
