import AppKit
import Security

struct PersonalUpdateSource: Sendable {
    static let automaticKey = "personal.updates.automatic"
    static let lastCheckKey = "personal.updates.lastCheck"
    static let relaunchArgument = "--stockbar-personal-relaunch"

    let identity: PersonalUpdateIdentity
    let installed: URL
    let build: String

    static func current() -> Self? {
        #if DEBUG
        return nil
        #else
        guard StockbarProviderAccessPolicy.current.liveRequestsAllowed, PersonalRelease.canSync,
              let task = SecTaskCreateFromSelf(nil),
              let team = SecTaskCopyValueForEntitlement(task, "com.apple.developer.team-identifier" as CFString, nil) as? String,
              let appID = SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil) as? String,
              let bundleID = Bundle.main.bundleIdentifier,
              let info = Bundle.main.infoDictionary,
              let build = info["CFBundleVersion"] as? String, PersonalUpdate.version(build) != nil,
              let key = info[PersonalUpdate.keyName] as? String, Data(base64Encoded: key)?.count == 32 else { return nil }
        let identity = PersonalUpdateIdentity(bundleID: bundleID, appID: appID, team: team, key: key)
        guard (try? identity.validate(info, build: build)) != nil else { return nil }
        return Self(identity: identity, installed: Bundle.main.bundleURL, build: build)
        #endif
    }

    static func automatic(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: automaticKey) as? Bool ?? true
    }

    static func isDue(lastCheck: Date?, now: Date) -> Bool {
        guard let lastCheck, lastCheck <= now else { return true }
        return now.timeIntervalSince(lastCheck) >= 86_400
    }

    func check() throws -> PersonalUpdate? {
        let update = try PersonalUpdateDrive.latest(key: identity.key)
        guard update.isNewer(than: build) else { return nil }
        _ = try PersonalUpdateDrive.archive(for: update)
        return update
    }

    func install(_ update: PersonalUpdate) throws -> StagedPersonalUpdate {
        guard update.isNewer(than: build) else { throw PersonalUpdateError.untrusted }
        // The notice may have been open for hours. Re-read and verify the
        // archive, and refuse to replace a copy changed under the running app.
        let data = try PersonalUpdateDrive.archive(for: update)
        let stage = try identity.stage(update, archive: data, beside: installed)
        do {
            try identity.verify(installed, build: build)
            try stage.swap(with: installed)
            return stage
        } catch {
            stage.discard()
            throw error
        }
    }

    /// Wait asynchronously *after* AppKit launch. Launch Services won't
    /// acknowledge the new process if its main thread waits for the old one.
    static var previousInstance: pid_t? {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: relaunchArgument), args.indices.contains(flag + 1),
              PersonalRelease.isPersonal, StockbarProviderAccessPolicy.current.liveRequestsAllowed,
              let pid = Int32(args[flag + 1]), pid > 1, pid != getpid() else { return nil }
        return pid
    }

    static func waitForExit(_ pid: pid_t) async -> Bool {
        for _ in 0..<300 {
            if kill(pid, 0) != 0 { return errno == ESRCH }
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch { break }
        }
        return false
    }
}

@MainActor
extension AppUpdateService {
    func schedulePrivateChecks() {
        privateSchedule?.cancel()
        guard privateSource != nil, automaticallyChecks else { return }
        privateSchedule = Task { [weak self] in
            while !Task.isCancelled {
                if let self, self.canCheckForUpdates, PersonalUpdateSource.isDue(lastCheck: self.lastCheckDate, now: Date()) {
                    self.checkPersonal(manual: false)
                }
                do {
                    try await Task.sleep(for: .seconds(900), clock: .continuous)
                } catch { return }
            }
        }
    }

    func checkPersonal(manual: Bool) {
        guard let source = privateSource, canCheckForUpdates else { return }
        canCheckForUpdates = false
        privateStatus = "Checking iCloud Drive…"
        Task {
            do {
                let update = try await Task.detached(priority: .utility) { try source.check() }.value
                lastCheckDate = Date()
                defaults.set(lastCheckDate, forKey: PersonalUpdateSource.lastCheckKey)
                if let update {
                    privateStatus = "Build \(update.build) is available."
                    if (manual || automaticallyChecks) && offer(update) {
                        try await install(update, from: source)
                        return
                    }
                } else {
                    privateStatus = "Your personal copy is up to date."
                    if manual { showStatus() }
                }
            } catch {
                privateStatus = (error as? PersonalUpdateError ?? .drive).localizedDescription
                if manual || installing { showStatus() }
            }
            installing = false
            canCheckForUpdates = true
        }
    }

    private func offer(_ update: PersonalUpdate) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Install Stockbar build \(update.build)?"
        alert.informativeText = "A signed personal update is available in iCloud Drive. Stockbar will verify it, quit and reopen. Your settings, portfolio and Keychain stay in place."
        alert.addButton(withTitle: "Install and Relaunch")
        alert.addButton(withTitle: "Later")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func showStatus() {
        let alert = NSAlert()
        alert.messageText = "Stockbar Updates"
        alert.informativeText = privateStatus ?? ""
        alert.runModal()
    }

    private func install(_ update: PersonalUpdate, from source: PersonalUpdateSource) async throws {
        installing = true
        privateStatus = "Verifying and installing the update…"
        let stage = try await Task.detached(priority: .userInitiated) { try source.install(update) }.value
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [PersonalUpdateSource.relaunchArgument, String(getpid())]
        do {
            let app = try await NSWorkspace.shared.openApplication(at: source.installed, configuration: configuration)
            guard app.processIdentifier != getpid(), !app.isTerminated else { throw PersonalUpdateError.install }
        } catch {
            try stage.swap(with: source.installed)
            stage.discard()
            throw PersonalUpdateError.install
        }
        // macOS reclaims the item replacement directory after quit.
        NSApplication.shared.terminate(nil)
    }
}
