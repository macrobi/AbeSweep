import AppKit
import CryptoKit
import Darwin
import Foundation

/// Check type and link count on the descriptor before reading any user-controlled bytes.
func regularFileData(at url: URL, limit: Int) -> Data? {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
    guard fd >= 0 else { return nil }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_nlink == 1, info.st_size <= limit else { return nil }
    do {
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        return data.count <= limit ? data : nil
    } catch {
        return nil
    }
}

enum CleanupError: LocalizedError {
    case noItems
    case hostsCommandTooLarge
    case processesStillRunning(String)
    case authorizationCancelled
    case commandFailed(String)
    case manifestFailed
    case operationCancelled
    case invalidQuarantinePath
    case appDataAccessDenied(String)
    case invalidItemPath(String)
    case invalidManifestItem(String)
    case sourceChanged(String)
    case crossVolumeMove(String)

    var errorDescription: String? {
        switch self {
        case .processesStillRunning(let names): L10n.text(
            "Mentsd el a munkádat, majd zárd be az alábbi alkalmazásokat, és próbáld újra. Az AbeSweep nem kényszeríti a bezárásukat.\n\n\(names)",
            "Save your work, close the following applications, then try again. AbeSweep will not force them to quit.\n\n\(names)"
        )
        case .noItems: L10n.text("Nincs kijelölt elem.", "No items are selected.")
        case .hostsCommandTooLarge: L10n.text(
            "A hosts fájl és a kijelölt elemek együtt túl nagyok a biztonságos visszaállításhoz. Próbáld újra a hosts fájl nélkül.",
            "The hosts file and selected items are too large to restore safely together. Try again without the hosts file."
        )
        case .authorizationCancelled: L10n.text("A rendszergazdai engedélyezés megszakadt.", "Administrator authorization was cancelled.")
        case .commandFailed(let message): L10n.text("A takarítás nem fejeződött be: \(message)", "Cleanup could not be completed: \(message)")
        case .manifestFailed: L10n.text("A visszaállításhoz szükséges jegyzék nem hozható létre.", "The manifest required for restore could not be created.")
        case .operationCancelled: L10n.text("A művelet megszakadt, a módosítások visszaálltak.", "The operation was cancelled and all changes were rolled back.")
        case .invalidQuarantinePath: L10n.text(
            "A karantén biztonságos útvonala nem hozható létre, vagy időközben megváltozott, ezért a művelet leállt.",
            "The secure quarantine path could not be created or changed unexpectedly, so the operation was stopped."
        )
        case .appDataAccessDenied(let path): L10n.text(
            "A macOS nem engedélyezte az Adobe alkalmazásadatainak elérését. Add hozzá az AbeSweepet a Teljes lemezhozzáférés listájához, majd az alkalmazás újraindítása után próbáld újra. A beállítás közvetlenül megnyitható ebből az ablakból vagy a Súgó menüből.\n\nÉrintett elem: \(path)",
            "macOS did not allow access to Adobe application data. Add AbeSweep to Full Disk Access, restart the application, then try again. You can open the setting directly from this alert or the Help menu.\n\nAffected item: \(path)"
        )
        case .invalidItemPath(let path): L10n.text(
            "Az elem útvonala nem biztonságos vagy nem ellenőrzött Adobe-útvonal: \(path)",
            "The item path is unsafe or is not a validated Adobe path: \(path)"
        )
        case .invalidManifestItem(let path): L10n.text(
            "A karanténjegyzék érvénytelen vagy módosított elemet tartalmaz: \(path)",
            "The quarantine manifest contains an invalid or modified item: \(path)"
        )
        case .sourceChanged(let path): L10n.text(
            "Az elem a vizsgálat óta megváltozott vagy lecserélődött: \(path)",
            "The item changed or was replaced after the scan: \(path)"
        )
        case .crossVolumeMove(let path): L10n.text(
            "Az elem és az AbeSweep karanténja külön köteten van, ezért a biztonságos visszagörgetés nem garantálható. Egy kijelölt elem sem lett áthelyezve: \(path)",
            "The item and the AbeSweep quarantine are on different volumes, so safe rollback cannot be guaranteed. No selected item was moved: \(path)"
        )
        }
    }
}

struct CleanupService: @unchecked Sendable {
    typealias TeamIdentifierProvider = @Sendable (String) -> String?

    private let fileManager: FileManager
    private let home: URL
    private let pathPolicy: AdobePathPolicy
    private let logDirectory: URL
    private let quarantineBaseOverrides: [URL]?
    private let trustedOwner: uid_t
    private let systemRoot: URL
    private let teamIdentifierProvider: TeamIdentifierProvider

    init(
        fileManager: FileManager = .default,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        systemLibrary: URL = URL(fileURLWithPath: "/Library"),
        applicationRoots: [URL]? = nil,
        systemRoot: URL = URL(fileURLWithPath: "/"),
        quarantineBaseURLs: [URL]? = nil,
        trustedOwner: uid_t = 0,
        teamIdentifierProvider: @escaping TeamIdentifierProvider = CodeSigningIdentity.validTeamIdentifier
    ) {
        self.fileManager = fileManager
        self.home = home
        self.trustedOwner = trustedOwner
        self.systemRoot = systemRoot
        self.logDirectory = home.appendingPathComponent("Library/Logs/AbeSweep", isDirectory: true)
        self.pathPolicy = AdobePathPolicy(
            fileManager: fileManager,
            home: home,
            systemLibrary: systemLibrary,
            applicationRoots: applicationRoots,
            systemRoot: systemRoot
        )
        self.quarantineBaseOverrides = quarantineBaseURLs
        self.teamIdentifierProvider = teamIdentifierProvider
    }

    var quarantineBaseURL: URL {
        if let override = quarantineBaseOverrides?.first { return override }
        return fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AbeSweep/Quarantine", isDirectory: true)
    }

    private var allowedQuarantineBaseURLs: [URL] {
        quarantineBaseOverrides ?? [
            quarantineBaseURL,
            URL(fileURLWithPath: "/Users/Shared/AbeSweep Quarantine", isDirectory: true)
        ]
    }

    func discoverQuarantineSessions(in baseURLs: [URL]? = nil) -> [CleanupSession] {
        discoverQuarantineRecords(in: baseURLs).map(\.session)
    }

    func discoverQuarantineRecords(in baseURLs: [URL]? = nil) -> [QuarantineRecord] {
        let trustedBases = baseURLs ?? [
            quarantineBaseURL,
            URL(fileURLWithPath: "/Users/Shared/AbeSweep Quarantine", isDirectory: true)
        ]
        var records: [QuarantineRecord] = []

        for base in trustedBases {
            guard let children = try? fileManager.contentsOfDirectory(
                at: base,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for child in children {
                let root = child
                guard root.deletingLastPathComponent().path == base.path,
                      let rootValues = try? root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      rootValues.isDirectory == true,
                      rootValues.isSymbolicLink != true
                else { continue }

                let manifest = root.appendingPathComponent("manifest.json")
                guard let manifestValues = try? manifest.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      manifestValues.isRegularFile == true,
                      manifestValues.isSymbolicLink != true,
                      let data = regularFileData(at: manifest, limit: 10_000_000),
                      let session = decodeSessionManifest(data),
                      session.quarantinePath == root.path,
                      let validatedSession = try? validateRestoreSession(
                          session,
                          quarantineBaseURLs: trustedBases,
                          requirePayload: false
                      )
                else { continue }

                records.append(quarantineRecord(for: validatedSession))
            }
        }

        return records.sorted { $0.session.createdAt > $1.session.createdAt }
    }

    func validatedLogURL(_ path: String?) -> URL? {
        guard let path, pathPolicy.isAbsoluteNormalizedPath(path) else { return nil }
        let url = URL(fileURLWithPath: path)
        guard url.deletingLastPathComponent().path == logDirectory.path,
              url.lastPathComponent.hasPrefix("AbeSweep-"), url.pathExtension == "log",
              pathPolicy.hasSafeParentPath(url), isRegularFileWithoutFollowingSymlinks(url)
        else { return nil }
        return url
    }

    func quarantineRecord(for session: CleanupSession) -> QuarantineRecord {
        let root = URL(fileURLWithPath: session.quarantinePath, isDirectory: true)
        let availableItemCount = session.items.reduce(into: 0) { count, item in
            let url = quarantineURL(for: item, destination: root)
            if entryExists(at: url) { count += 1 }
        }
        let hostsBackup = root.appendingPathComponent("hosts/original")
        return QuarantineRecord(
            session: session,
            availableItemCount: availableItemCount,
            hostsBackupAvailable: session.hostsCleanup != nil && entryExists(at: hostsBackup)
        )
    }

    private func decodeSessionManifest(_ data: Data) -> CleanupSession? {
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        if let session = try? isoDecoder.decode(CleanupSession.self, from: data) {
            return session
        }
        return try? JSONDecoder().decode(CleanupSession.self, from: data)
    }

    func validateRestoreSession(
        _ session: CleanupSession,
        quarantineBaseURLs: [URL]? = nil,
        requirePayload: Bool = true
    ) throws -> CleanupSession {
        let bases = quarantineBaseURLs ?? allowedQuarantineBaseURLs
        let root = try validatedQuarantineRoot(session.quarantinePath, allowedBases: bases)
        let payloadRoot = root.appendingPathComponent("payload", isDirectory: true)
        guard pathPolicy.isSafeContainer(payloadRoot) else {
            throw CleanupError.invalidQuarantinePath
        }
        if let hostsCleanup = session.hostsCleanup,
           !isValidSHA256(hostsCleanup.originalSHA256) || !isValidSHA256(hostsCleanup.cleanedSHA256) {
            throw CleanupError.invalidManifestItem("/etc/hosts")
        }

        var seenPaths = Set<String>()
        var validatedItems: [CleanupItem] = []
        for item in session.items {
            guard pathPolicy.isAbsoluteNormalizedPath(item.path),
                  seenPaths.insert(item.path).inserted
            else {
                throw CleanupError.invalidManifestItem(item.path)
            }
            let source = quarantineURL(for: item, destination: root)
            let sourceExists = entryExists(at: source)
            if requirePayload && !sourceExists { continue }
            guard source.path.hasPrefix(payloadRoot.path + "/") else {
                throw CleanupError.invalidManifestItem(item.path)
            }
            if sourceExists,
               !pathPolicy.isSafeContainer(source.deletingLastPathComponent()) {
                throw CleanupError.invalidManifestItem(item.path)
            }
            if sourceExists {
                guard let sourceIdentity = pathPolicy.identity(at: source.path),
                      let destinationIdentity = pathPolicy.nearestExistingParentIdentity(
                          for: item.path
                      )
                else { throw CleanupError.invalidManifestItem(item.path) }
                try validateSameVolumeMove(
                    sourceIdentity: sourceIdentity,
                    destinationIdentity: destinationIdentity,
                    path: item.path
                )
            }
            validatedItems.append(try pathPolicy.validatedManifestItem(
                item,
                sourceURL: sourceExists ? source : nil
            ))
        }

        return CleanupSession(
            createdAt: session.createdAt,
            quarantinePath: root.path,
            items: validatedItems,
            logPath: validatedLogURL(session.logPath)?.path,
            hostsCleanup: requirePayload && !entryExists(at: root.appendingPathComponent("hosts/original"))
                ? nil : session.hostsCleanup
        )
    }

    private func validatedQuarantineRoot(_ path: String, allowedBases: [URL]) throws -> URL {
        guard pathPolicy.isAbsoluteNormalizedPath(path)
        else { throw CleanupError.invalidQuarantinePath }

        let root = URL(fileURLWithPath: path, isDirectory: true)
        guard allowedBases.contains(where: {
            root.deletingLastPathComponent().path == $0.path && root.path != $0.path
        }), pathPolicy.isSafeContainer(root)
        else { throw CleanupError.invalidQuarantinePath }
        return root
    }

    func quarantine(
        _ items: [CleanupItem],
        hostsCleanup: HostsCleanupPlan? = nil,
        context: CleanupRunContext,
        performAdministratorCommand: @Sendable (String) async throws -> Void = CleanupService.runAsAdministrator
    ) async throws -> CleanupSession {
        guard !items.isEmpty || hostsCleanup != nil else { throw CleanupError.noItems }
        let validatedItems = try validateItemsForQuarantine(items)
        try checkHostsSize(hostsCleanup, items: validatedItems)
        try prepareQuarantineBase(for: validatedItems)
        if fileManager.fileExists(atPath: context.cancelURL.path) || Task.isCancelled {
            throw CleanupError.operationCancelled
        }

        for job in unverifiedLaunchJobs(in: validatedItems) {
            appendLog(L10n.text("FIGYELMEZTETÉS | Nem igazolható indítófájl",
                                "WARNING | Unverifiable launch file") + " | " + job.path, context: context)
        }

        if !validatedItems.isEmpty {
            let report = await AdobeProcessController().stopRelevantProcesses(
                includesOfficePDFMaker: validatedItems.contains {
                    AdobeScanner.isAdobeOfficeAddInFilename(URL(fileURLWithPath: $0.path).lastPathComponent)
                }
            )
            for process in report.requested {
                appendLog(
                    L10n.text("LEÁLLÍTÁS KÉRVE", "TERMINATION REQUESTED")
                        + " | \(process.name) | PID \(process.processIdentifier)",
                    context: context
                )
            }
            for process in report.remaining {
                appendLog(
                    L10n.text("FIGYELMEZTETÉS | A folyamat továbbra is fut", "WARNING | Process is still running")
                        + " | \(process.name) | PID \(process.processIdentifier)",
                    context: context
                )
            }
            // Root-owned launch services may need the later administrator
            // bootout. A document application's refusal to quit always stops us.
            let remainingApplications = report.remaining.filter(\.isUserApplication)
            guard remainingApplications.isEmpty else {
                throw CleanupError.processesStillRunning(
                    Array(Set(remainingApplications.map(\.name))).sorted().joined(separator: ", ")
                )
            }
        }
        if fileManager.fileExists(atPath: context.cancelURL.path) || Task.isCancelled {
            throw CleanupError.operationCancelled
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let destination = quarantineBaseURL
            .appendingPathComponent(formatter.string(from: Date()) + "-" + UUID().uuidString.prefix(6))
        guard pathPolicy.isSafeContainer(quarantineBaseURL),
              destination.deletingLastPathComponent().path == quarantineBaseURL.path
        else { throw CleanupError.invalidQuarantinePath }
        let session = CleanupSession(
            createdAt: Date(),
            quarantinePath: destination.path,
            items: validatedItems,
            logPath: context.logURL.path,
            hostsCleanup: hostsCleanup?.record
        )

        let temporaryManifest = fileManager.temporaryDirectory
            .appendingPathComponent("AbeSweep-\(UUID().uuidString).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(session) else { throw CleanupError.manifestFailed }
        try data.write(to: temporaryManifest, options: .atomic)
        defer { try? fileManager.removeItem(at: temporaryManifest) }

        let appDataItems = validatedItems.filter { movesAsUser($0.path) }
        let administratorItems = validatedItems.filter { !movesAsUser($0.path) }
        var directlyMoved: [CleanupItem] = []
        let backupURL = destination.appendingPathComponent("hosts/original")
        var backupIdentity: FileIdentity?

        do {
            // Always let the signed user process create the base and session.
            // Otherwise an administrator-only run could leave the shared parent
            // owned by root and break a later application-container cleanup.
            try fileManager.createDirectory(
                at: destination.appendingPathComponent("payload", isDirectory: true),
                withIntermediateDirectories: true
            )
            try fileManager.copyItem(
                at: temporaryManifest,
                to: destination.appendingPathComponent("manifest.json")
            )
            if let hostsCleanup {
                try fileManager.createDirectory(
                    at: destination.appendingPathComponent("hosts", isDirectory: true),
                    withIntermediateDirectories: false
                )
                try Data(hostsCleanup.originalContent.utf8).write(to: backupURL, options: .withoutOverwriting)
                backupIdentity = pathPolicy.identity(at: backupURL.path)
            }

            for item in appDataItems {
                if fileManager.fileExists(atPath: context.cancelURL.path) {
                    throw CleanupError.operationCancelled
                }
                try writeProgress(
                    completed: directlyMoved.count,
                    total: validatedItems.count,
                    currentPath: item.path,
                    stage: "working",
                    context: context
                )
                appendLog(L10n.text("FELDOLGOZÁS", "PROCESSING") + " | " + item.path, context: context)

                guard entryExists(at: item.url) else {
                    appendLog(
                        L10n.text("KIHAGYVA, MÁR NEM TALÁLHATÓ", "SKIPPED, NO LONGER FOUND") + " | " + item.path,
                        context: context
                    )
                    directlyMoved.append(item)
                    continue
                }

                let target = quarantineURL(for: item, destination: destination)
                guard pathPolicy.isSafeContainer(target.deletingLastPathComponent()) else {
                    throw CleanupError.invalidQuarantinePath
                }
                try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try pathPolicy.validateUnchanged(item)
                guard pathPolicy.isSafeContainer(target.deletingLastPathComponent()) else {
                    throw CleanupError.invalidQuarantinePath
                }
                do {
                    try fileManager.moveItem(at: item.url, to: target)
                } catch {
                    try pathPolicy.validateUnchanged(item)
                    guard pathPolicy.isSafeContainer(target.deletingLastPathComponent()) else {
                        throw CleanupError.sourceChanged(item.path)
                    }
                    throw moveError(error, path: item.path)
                }
                directlyMoved.append(item)
                appendLog(L10n.text("KARANTÉNBA HELYEZVE", "QUARANTINED") + " | " + item.path, context: context)
                try writeProgress(
                    completed: directlyMoved.count,
                    total: validatedItems.count,
                    currentPath: item.path,
                    stage: "working",
                    context: context
                )
            }

            if !administratorItems.isEmpty || hostsCleanup != nil {
                let command = try buildQuarantineCommand(
                    items: administratorItems,
                    hostsCleanup: hostsCleanup,
                    destination: destination,
                    manifest: temporaryManifest,
                    uid: getuid(),
                    context: context
                )
                let total = validatedItems.count + (hostsCleanup == nil ? 0 : 1)
                let offset = appDataItems.count
                try writeProgress(completed: offset, total: total, currentPath: L10n.text(
                    "Rendszergazdai jóváhagyás", "Administrator authorization"
                ), stage: "preparing", context: context)
                let progress = Task {
                    var index = 0
                    while index < administratorItems.count, !Task.isCancelled {
                        let item = administratorItems[index]
                        let target = quarantineURL(for: item, destination: destination)
                        if entryExists(at: target) || !entryExists(at: item.url) {
                            index += 1
                            try? writeProgress(completed: offset + index, total: total,
                                               currentPath: item.path, stage: "working", context: context)
                        } else {
                            try? await Task.sleep(for: .milliseconds(150))
                        }
                    }
                }
                do {
                    try await performAdministratorCommand(command)
                } catch {
                    progress.cancel()
                    await progress.value
                    throw error
                }
                progress.cancel()
                await progress.value
                for item in administratorItems {
                    let stored = entryExists(at: quarantineURL(for: item, destination: destination))
                    let action = stored ? L10n.text("KARANTÉNBA HELYEZVE", "QUARANTINED")
                        : L10n.text("KIHAGYVA, MÁR NEM TALÁLHATÓ", "SKIPPED, NO LONGER FOUND")
                    appendLog(action + " | " + item.path, context: context)
                }
                if hostsCleanup != nil { appendLog(L10n.text("HOSTS KITAKARÍTVA", "HOSTS CLEANED"), context: context) }
            } else {
                if fileManager.fileExists(atPath: context.cancelURL.path) || Task.isCancelled {
                    throw CleanupError.operationCancelled
                }
            }
            reportCompletion(context: context, total: validatedItems.count + (hostsCleanup == nil ? 0 : 1))
            return session
        } catch {
            let rollbackError = rollbackDirectlyMoved(
                directlyMoved,
                destination: destination,
                context: context
            )
            if rollbackError == nil {
                if case CleanupError.authorizationCancelled = error, validatedItems.isEmpty,
                   let hostsCleanup, let backupIdentity,
                   (try? validateHostsBackup(at: backupURL, expectedIdentity: backupIdentity,
                                             expectedSHA256: hostsCleanup.originalSHA256)) != nil {
                    try? fileManager.removeItem(at: backupURL)
                }
                removeFailedSessionIfEmpty(session)
            }
            if let rollbackError {
                throw CleanupError.commandFailed(
                    L10n.text(
                        "Az alkalmazásadatok visszaállítása sem sikerült: \(rollbackError.localizedDescription)",
                        "Application data could not be restored either: \(rollbackError.localizedDescription)"
                    )
                )
            }
            if case CleanupError.operationCancelled = error {
                reportCompletion(context: context, total: validatedItems.count + (hostsCleanup == nil ? 0 : 1),
                                 cancelled: true)
            }
            throw error
        }
    }

    func reportCompletion(context: CleanupRunContext, total: Int, cancelled: Bool = false) {
        let message = cancelled ? L10n.text("MEGSZAKÍTVA", "CANCELLED")
            : L10n.text("SIKERES | A takarítás befejeződött", "SUCCESS | Cleanup completed")
        appendLog(message, context: context)
        try? writeProgress(completed: cancelled ? 0 : total, total: total, currentPath: message,
                           stage: cancelled ? "cancelled" : "finished", context: context)
    }

    func unverifiedLaunchJobs(in items: [CleanupItem]) -> [CleanupItem] {
        items.filter {
            pathPolicy.serviceLocation(of: $0.path)?.isLaunchDirectory == true
                && validatedLaunchService(for: $0, plistURL: $0.url, quarantineRoot: nil) == nil
        }
    }

    struct RestorePlan {
        let session: CleanupSession
        let skipped: [CleanupItem]
        let missing: [CleanupItem]
        let hosts: HostsRestoreOutcome
    }

    // A daemon's program can be selected on its own or inside a normal component.
    // Parse the references even if signature or plist policy rejects the service.
    private func programReferences(in url: URL) -> [String] {
        guard let data = regularFileData(at: url, limit: 1_000_000),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return [] }
        return [plist["Program"] as? String, (plist["ProgramArguments"] as? [String])?.first]
            .compactMap { $0 }.filter(pathPolicy.isAbsoluteNormalizedPath)
    }

    private func rejectedPaths(in session: CleanupSession, root: URL) -> Set<String> {
        var rejected = Set(session.items.filter {
            pathPolicy.serviceLocation(of: $0.path) == .helper
                && !isTrustedHelper(quarantineURL(for: $0, destination: root))
        }.map(\.path))
        let services = session.items.filter { pathPolicy.serviceLocation(of: $0.path)?.isLaunchDirectory == true }
        // One rejected daemon may share a program with another. Re-evaluate only
        // while the set of available components is shrinking.
        var previous: Int
        repeat {
            previous = rejected.count
            let available = session.items.filter { !rejected.contains($0.path) }
            for item in services where !rejected.contains(item.path) {
                guard restorableLaunchService(for: item, quarantineRoot: root, availableItems: available) == nil
                else { continue }
                rejected.insert(item.path)
                guard pathPolicy.serviceLocation(of: item.path) == .daemon else { continue }
                let programs = programReferences(in: quarantineURL(for: item, destination: root))
                for candidate in available where programs.contains(where: {
                    $0 == candidate.path || $0.hasPrefix(candidate.path + "/")
                }) {
                    rejected.insert(candidate.path)
                }
            }
        } while previous != rejected.count
        return rejected
    }

    func restorePlan(for requested: CleanupSession) throws -> RestorePlan {
        let session = try validateRestoreSession(requested)
        let root = URL(fileURLWithPath: session.quarantinePath, isDirectory: true)
        let rejected = rejectedPaths(in: session, root: root)
        let present = Set(session.items.map(\.path))
        let hosts = hostsRestoreOutcome(for: requested, root: root)
        return RestorePlan(
            session: CleanupSession(
                createdAt: session.createdAt,
                quarantinePath: session.quarantinePath,
                items: session.items.filter { !rejected.contains($0.path) },
                logPath: session.logPath,
                hostsCleanup: hosts == .restored ? session.hostsCleanup : nil
            ),
            skipped: session.items.filter { rejected.contains($0.path) },
            missing: requested.items.filter { !present.contains($0.path) },
            hosts: hosts
        )
    }

    func restore(_ requested: CleanupSession) async throws -> CleanupRestoreResult {
        let plan = try restorePlan(for: requested)
        let session = plan.session
        let root = URL(fileURLWithPath: session.quarantinePath, isDirectory: true)
        let appDataItems = session.items.filter { movesAsUser($0.path) }
        let administratorItems = session.items.filter { !movesAsUser($0.path) }

        for item in session.items {
            let source = quarantineURL(for: item, destination: URL(fileURLWithPath: session.quarantinePath))
            guard entryExists(at: source) else { continue }
            if entryExists(at: item.url) {
                throw CleanupError.commandFailed(
                    L10n.text("A cél már létezik: ", "Destination already exists: ") + item.path
                )
            }
        }

        var directlyRestored: [CleanupItem] = []
        do {
            for item in appDataItems {
                let source = quarantineURL(for: item, destination: URL(fileURLWithPath: session.quarantinePath))
                guard entryExists(at: source) else { continue }
                try pathPolicy.validateRestoreMove(
                    source: source,
                    destinationPath: item.path,
                    expectedIdentity: item.sourceIdentity
                )
                try fileManager.createDirectory(at: item.url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try pathPolicy.validateRestoreMove(
                    source: source,
                    destinationPath: item.path,
                    expectedIdentity: item.sourceIdentity
                )
                do {
                    try fileManager.moveItem(at: source, to: item.url)
                } catch {
                    try pathPolicy.validateRestoreMove(
                        source: source,
                        destinationPath: item.path,
                        expectedIdentity: item.sourceIdentity
                    )
                    throw moveError(error, path: item.path)
                }
                directlyRestored.append(item)
            }

            if !administratorItems.isEmpty || session.hostsCleanup != nil {
                let administratorSession = CleanupSession(
                    createdAt: session.createdAt,
                    quarantinePath: session.quarantinePath,
                    items: administratorItems,
                    logPath: session.logPath,
                    hostsCleanup: session.hostsCleanup
                )
                let command = try buildRestoreCommand(
                    session: administratorSession,
                    uid: getuid()
                )
                try await Self.runAsAdministrator(command)
            }
        } catch {
            if let rollbackError = rollbackDirectlyRestored(
                directlyRestored,
                destination: URL(fileURLWithPath: session.quarantinePath)
            ) {
                throw CleanupError.commandFailed(
                    L10n.text(
                        "A visszaállítás visszagörgetése sem sikerült: \(rollbackError.localizedDescription)",
                        "Restore rollback could not be completed either: \(rollbackError.localizedDescription)"
                    )
                )
            }
            throw error
        }
        let restored = session.items.filter {
            $0.sourceIdentity != nil && pathPolicy.identity(at: $0.path) == $0.sourceIdentity
                && !entryExists(at: quarantineURL(for: $0, destination: root))
        }
        let completed = Set(restored.map(\.path))
        let missing = plan.missing + session.items.filter { !completed.contains($0.path) }
        let keepManifest = !plan.skipped.isEmpty || !missing.isEmpty || [.skipped, .missing].contains(plan.hosts)
        if plan.hosts == .alreadyOriginal || plan.hosts == .restored {
            try? fileManager.moveItem(at: root.appendingPathComponent("hosts/original"),
                                      to: root.appendingPathComponent("hosts/restored"))
        }
        if !keepManifest {
            try? fileManager.moveItem(at: root.appendingPathComponent("manifest.json"),
                                      to: root.appendingPathComponent("restored-manifest.json"))
        }
        return CleanupRestoreResult(restored: restored, skipped: plan.skipped, missing: missing, hosts: plan.hosts)
    }

    func validateItemsForQuarantine(_ items: [CleanupItem]) throws -> [CleanupItem] {
        try items.map(pathPolicy.validatedItemForQuarantine)
    }

    private func prepareQuarantineBase(for items: [CleanupItem]) throws {
        guard pathPolicy.isSafeContainer(quarantineBaseURL) else {
            throw CleanupError.invalidQuarantinePath
        }
        try fileManager.createDirectory(at: quarantineBaseURL, withIntermediateDirectories: true)
        guard pathPolicy.isSafeContainer(quarantineBaseURL),
              let quarantineIdentity = pathPolicy.identity(at: quarantineBaseURL.path)
        else { throw CleanupError.invalidQuarantinePath }
        try validateSameVolumeMoves(items, quarantineIdentity: quarantineIdentity)
    }

    func validateSameVolumeMoves(
        _ items: [CleanupItem],
        quarantineIdentity: FileIdentity
    ) throws {
        for item in items {
            guard let sourceIdentity = item.sourceIdentity else {
                throw CleanupError.sourceChanged(item.path)
            }
            try validateSameVolumeMove(
                sourceIdentity: sourceIdentity,
                destinationIdentity: quarantineIdentity,
                path: item.path
            )
        }
    }

    func validateSameVolumeMove(
        sourceIdentity: FileIdentity,
        destinationIdentity: FileIdentity,
        path: String
    ) throws {
        guard sourceIdentity.device == destinationIdentity.device else {
            throw CleanupError.crossVolumeMove(path)
        }
    }

    func permanentlyDeleteQuarantine(_ session: CleanupSession) async throws {
        let command = try buildPermanentDeleteCommand(session: session)
        try await Self.runAsAdministrator(command)
    }

    func buildQuarantineCommand(
        items: [CleanupItem],
        hostsCleanup: HostsCleanupPlan? = nil,
        destination: URL,
        manifest: URL,
        uid: uid_t,
        context: CleanupRunContext? = nil
    ) throws -> String {
        try checkHostsSize(hostsCleanup, items: items)
        let root = destination.path
        let base = destination.deletingLastPathComponent()
        let payload = destination.appendingPathComponent("payload", isDirectory: true)
        let storedManifest = destination.appendingPathComponent("manifest.json")
        guard destination.deletingLastPathComponent().path == base.path,
              pathPolicy.isSafeContainer(base),
              pathPolicy.isSafeContainer(destination),
              pathPolicy.isSafeContainer(payload),
              let baseIdentity = pathPolicy.identity(at: base.path),
              let rootIdentity = pathPolicy.identity(at: root),
              let payloadIdentity = pathPolicy.identity(at: payload.path),
              let manifestIdentity = pathPolicy.identity(at: storedManifest.path),
              isRegularFileWithoutFollowingSymlinks(storedManifest),
              isRegularFileWithoutFollowingSymlinks(manifest),
              let sourceManifestData = try? Data(contentsOf: manifest, options: .mappedIfSafe),
              let storedManifestData = try? Data(contentsOf: storedManifest, options: .mappedIfSafe),
              sha256(sourceManifestData) == sha256(storedManifestData)
        else { throw CleanupError.invalidQuarantinePath }

        let manifestHash = sha256(storedManifestData)
        var quarantineParentIdentities: [String: FileIdentity] = [:]
        for item in items {
            let target = quarantineURL(for: item, destination: destination)
            let parent = target.deletingLastPathComponent()
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            guard pathPolicy.isSafeContainer(parent),
                  let identity = pathPolicy.identity(at: parent.path)
            else { throw CleanupError.invalidQuarantinePath }
            quarantineParentIdentities[item.path] = identity
        }
        let validatedLaunchServices = items.compactMap {
            validatedLaunchService(for: $0, plistURL: $0.url, quarantineRoot: nil)
        }
        // The per-item work lives in shell functions: the whole script is one
        // process argument, and macOS limits those to 1 MiB.
        let itemCalls = try items.enumerated().map { index, item in
            guard let parentIdentity = quarantineParentIdentities[item.path] else {
                throw CleanupError.invalidQuarantinePath
            }
            return "quarantine_item \(index) \(shellItemArguments(item, parentIdentity: parentIdentity))"
        }
        var lines = ["set -e", "payload=\(shellQuote(payload.path))"]
        lines.append(contentsOf: shellPathValidationFunctions())
        lines.append("assert_session_layout() { assert_directory_identity \(shellQuote(base.path)) \(shellQuote(shellIdentity(baseIdentity))) && assert_directory_identity \(shellQuote(root)) \(shellQuote(shellIdentity(rootIdentity))) && assert_directory_identity \(shellQuote(payload.path)) \(shellQuote(shellIdentity(payloadIdentity))); }")
        lines.append("assert_session_layout || { echo \(shellQuote(L10n.text("A karantén útvonala megváltozott.", "The quarantine path changed."))) >&2; exit 45; }")
        lines.append("assert_regular_file_identity_hash \(shellQuote(storedManifest.path)) \(shellQuote(shellIdentity(manifestIdentity))) \(shellQuote(manifestHash)) || { echo \(shellQuote(L10n.text("A karanténjegyzék megváltozott.", "The quarantine manifest changed."))) >&2; exit 45; }")
        if hostsCleanup != nil {
            lines.append("hosts_modified=0")
            lines.append("proof_created=0")
            lines.append(hostsCacheFunction)
        }

        lines.append("cancel_file=\(shellQuote(context?.cancelURL.path ?? ""))")
        lines.append(contentsOf: shellQuarantineFunctions())
        lines.append(contentsOf: [
            "rollback() {",
            "status=$?",
            "set +e",
            "rollback_failed=$move_uncertain",
            "trap - EXIT",
            "if [ \"$status\" -ne 0 ]; then"
        ])
        if let hostsCleanup {
            let proof = shellQuote(hostsProof(for: hostsCleanup.record, root: destination).path)
            lines.append("""
            if [ "$hosts_modified" -eq 1 ]; then
              if assert_hosts_hash \(shellQuote(hostsCleanup.cleanedSHA256)) && \
            [ "$(/usr/bin/shasum -a 256 "$hosts_backup_tmp" | /usr/bin/awk '{print $1}')" = \(shellQuote(hostsCleanup.originalSHA256)) ] && \
            /bin/mv -f "$hosts_backup_tmp" /etc/hosts; then
                hosts_modified=0
                flush_hosts_cache
              else rollback_failed=1; fi
            fi
            if [ "$hosts_modified" -eq 0 ]; then
              if [ -n "${hosts_backup_tmp:-}" ]; then /bin/rm -f "$hosts_backup_tmp" || true; fi
              if [ "$proof_created" -eq 1 ]; then /bin/rmdir \(proof) || true; fi
            fi
            if [ -n "${hosts_tmp:-}" ]; then /bin/rm -f "$hosts_tmp" || true; fi
            """)
        }

        lines.append(contentsOf: itemCalls.reversed().map { "rollback_" + $0 })
        if !validatedLaunchServices.isEmpty { lines.append("if [ \"$rollback_failed\" -eq 0 ]; then") }
        for (index, service) in validatedLaunchServices.enumerated() {
            let validation = shellLaunchServiceValidation(service, plistPath: service.item.path)
            let domain = pathPolicy.serviceLocation(of: service.item.path) == .daemon ? "system" : "gui/\(uid)"
            lines.append("""
            case "$stopped" in
              *" \(index) "*) { \(validation) && /bin/launchctl bootstrap \(domain) \(shellQuote(service.item.path)) 2>/dev/null; } || rollback_failed=1 ;;
            esac
            """)
        }
        if !validatedLaunchServices.isEmpty { lines.append("fi") }
        lines.append(contentsOf: ["fi", "if [ \"$rollback_failed\" -ne 0 ]; then echo ABESWEEP_ROLLBACK_FAILED >&2; exit 52; fi", "exit \"$status\"", "}", "trap rollback EXIT"])

        // Disable selected launch jobs before touching their files so Creative
        // Cloud cannot immediately relaunch CCXProcess or CoreSync. The
        // rollback handler above re-enables them if any later step fails.
        for (index, service) in validatedLaunchServices.enumerated() {
            let item = service.item
            let validation = shellPreMoveValidation(item: item, path: item.path)
            let launchValidation = shellLaunchServiceValidation(service, plistPath: item.path)
            let domain = pathPolicy.serviceLocation(of: item.path) == .daemon ? "system" : "gui/\(uid)"
            lines.append("""
            check_cancelled
            if [ -e \(shellQuote(item.path)) ] || [ -L \(shellQuote(item.path)) ]; then
              \(validation)
              if \(launchValidation) && /bin/launchctl bootout \(domain) \(shellQuote(item.path)) 2>/dev/null; then
                stopped="${stopped}\(index) "
              fi
            fi
            """)
        }

        if let hostsCleanup {
            let proof = hostsProof(for: hostsCleanup.record, root: destination)
            let anchor = shellQuote(proof.deletingLastPathComponent().path)
            let original = shellQuote(hostsCleanup.originalSHA256)
            guard HostsFileService.sha256(hostsCleanup.originalContent) == hostsCleanup.originalSHA256,
                  HostsFileService.sha256(hostsCleanup.cleanedContent) == hostsCleanup.cleanedSHA256,
                  hostsCleanup.originalContent.utf8.count <= 16_777_216
            else { throw CleanupError.invalidManifestItem("/etc/hosts") }
            lines.append("""
            assert_hosts_hash \(original) || exit 47
            assert_trusted_parents \(anchor) || exit 53
            if [ ! -e \(anchor) ]; then /bin/mkdir -m 755 \(anchor) || exit 53; fi
            assert_trusted_directory \(anchor) || exit 53
            /bin/mkdir -m 700 \(shellQuote(proof.path)) || exit 53
            proof_created=1
            hosts_backup_tmp=$(/usr/bin/mktemp /private/etc/hosts.abesweep.backup.XXXXXX)
            /bin/cp -p /etc/hosts "$hosts_backup_tmp"
            [ "$(/usr/bin/shasum -a 256 "$hosts_backup_tmp" | /usr/bin/awk '{print $1}')" = \(original) ] || exit 47
            """)
        }

        lines.append(contentsOf: itemCalls)

        if let hostsCleanup {
            let cleaned = Data(hostsCleanup.cleanedContent.utf8).base64EncodedString()
            lines.append("""
            check_cancelled
            hosts_tmp=$(/usr/bin/mktemp /private/etc/hosts.abesweep.XXXXXX)
            /bin/cp -p /etc/hosts "$hosts_tmp"
            printf '%s' '\(cleaned)' | /usr/bin/base64 -D > "$hosts_tmp"
            [ "$(/usr/bin/shasum -a 256 "$hosts_tmp" | /usr/bin/awk '{print $1}')" = \(shellQuote(hostsCleanup.cleanedSHA256)) ] || exit 51
            assert_hosts_hash \(shellQuote(hostsCleanup.originalSHA256)) || exit 47
            /bin/mv -f "$hosts_tmp" /etc/hosts
            hosts_modified=1
            flush_hosts_cache
            """)
        }

        lines.append("check_cancelled")
        lines.append("assert_session_layout || exit 45")
        lines.append("trap - EXIT")
        if hostsCleanup != nil { lines.append("/bin/rm -f \"$hosts_backup_tmp\" || true") }
        return try checkedCommand(lines, includesHosts: hostsCleanup != nil)
    }

    func buildRestoreCommand(
        session: CleanupSession,
        uid: uid_t,
        keepsManifest: Bool = false
    ) throws -> String {
        guard !session.items.isEmpty || session.hostsCleanup != nil else { throw CleanupError.noItems }
        let session = try validateRestoreSession(session, requirePayload: false)
        let root = session.quarantinePath
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        let baseURL = rootURL.deletingLastPathComponent()
        let payloadURL = rootURL.appendingPathComponent("payload", isDirectory: true)
        guard pathPolicy.isSafeContainer(baseURL),
              pathPolicy.isSafeContainer(rootURL),
              pathPolicy.isSafeContainer(payloadURL),
              let baseIdentity = pathPolicy.identity(at: baseURL.path),
              let rootIdentity = pathPolicy.identity(at: root),
              let payloadIdentity = pathPolicy.identity(at: payloadURL.path)
        else { throw CleanupError.invalidQuarantinePath }

        var validatedLaunchServices: [ValidatedLaunchService] = []
        var payloadParentIdentities: [String: FileIdentity] = [:]
        for item in session.items {
            let source = quarantineURL(for: item, destination: rootURL)
            if entryExists(at: source) {
                let parent = source.deletingLastPathComponent()
                guard pathPolicy.isSafeContainer(parent),
                      let identity = pathPolicy.identity(at: parent.path)
                else { throw CleanupError.invalidQuarantinePath }
                payloadParentIdentities[item.path] = identity
            }
            guard entryExists(at: source), let location = pathPolicy.serviceLocation(of: item.path) else {
                continue
            }
            if location == .helper {
                guard isTrustedHelper(source) else { throw CleanupError.invalidManifestItem(item.path) }
                continue
            }
            guard let service = restorableLaunchService(
                for: item,
                quarantineRoot: rootURL,
                availableItems: session.items
            ) else {
                throw CleanupError.invalidManifestItem(item.path)
            }
            validatedLaunchServices.append(service)
        }
        // Missing folders of the user's own Library are created by the user
        // process; the administrator script would leave them owned by root.
        for item in session.items where item.path.hasPrefix(home.path + "/") && pathPolicy.hasSafeParentPath(item.url) {
            try? fileManager.createDirectory(
                at: item.url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        }

        var lines = ["set -e", "payload=\(shellQuote(payloadURL.path))"]
        lines.append(contentsOf: shellPathValidationFunctions())
        lines.append("assert_session_layout() { assert_directory_identity \(shellQuote(baseURL.path)) \(shellQuote(shellIdentity(baseIdentity))) && assert_directory_identity \(shellQuote(root)) \(shellQuote(shellIdentity(rootIdentity))) && assert_directory_identity \(shellQuote(payloadURL.path)) \(shellQuote(shellIdentity(payloadIdentity))); }")
        lines.append("assert_session_layout || { echo \(shellQuote(L10n.text("A karantén útvonala megváltozott.", "The quarantine path changed."))) >&2; exit 45; }")

        if let record = session.hostsCleanup {
            lines.append(hostsCacheFunction)
            let proof = hostsProof(for: record, root: rootURL)
            guard let backup = verifiedHostsData(record, root: rootURL) else {
                throw CleanupError.invalidManifestItem(root + "/hosts/original")
            }
            guard hostsCommandFits(backup.count, items: session.items) else { throw CleanupError.hostsCommandTooLarge }
            lines.append("""
            assert_trusted_parents \(shellQuote(proof.path)) && assert_trusted_directory \(shellQuote(proof.path)) || exit 53
            hosts_original=\(shellQuote(record.originalSHA256))
            hosts_cleaned=\(shellQuote(record.cleanedSHA256))
            hosts_data='\(backup.base64EncodedString())'
            assert_hosts_hash "$hosts_original" || assert_hosts_hash "$hosts_cleaned" || exit 49
            """)
        }

        // Check every destination before moving anything, so a newly created
        // file can never leave a restore operation half-finished.
        lines.append(contentsOf: shellRestoreFunctions())
        let services = Dictionary(uniqueKeysWithValues: validatedLaunchServices.map { ($0.item.path, $0) })
        // Launch files go last: their executables must already be in place.
        let orderedItems = session.items.sorted {
            let isService = (services[$0.path] != nil, services[$1.path] != nil)
            return isService.0 == isService.1 ? $0.path.count < $1.path.count : isService.1
        }
        let itemArguments = orderedItems.map {
            shellItemArguments($0, parentIdentity: payloadParentIdentities[$0.path])
        }
        lines.append(contentsOf: orderedItems.map { "assert_destination_free \(shellQuote($0.path))" })
        lines.append(contentsOf: [
            "rollback() {",
            "status=$?",
            "set +e",
            "rollback_failed=$move_uncertain",
            "trap - EXIT",
            "if [ \"$status\" -ne 0 ]; then"
        ])
        lines.append(contentsOf: itemArguments.enumerated().reversed().map { "rollback_restored_item \($0) \($1)" })
        lines.append("if [ -n \"${hosts_tmp:-}\" ]; then /bin/rm -f \"$hosts_tmp\" 2>/dev/null || true; fi")
        lines.append(contentsOf: [
            "fi",
            "if [ \"$rollback_failed\" -ne 0 ]; then echo ABESWEEP_ROLLBACK_FAILED >&2; echo \(shellQuote(L10n.text("A visszaállítás visszagörgetése nem fejeződött be.", "Restore rollback did not complete."))) >&2; exit 52; fi",
            "exit \"$status\"",
            "}",
            "trap rollback EXIT"
        ])
        for (index, item) in orderedItems.enumerated() {
            let call = "\(index) \(itemArguments[index])"
            if let service = services[item.path] {
                let stored = quarantineURL(for: item, destination: rootURL).path
                lines.append("{ \(shellRestorableServiceValidation(service, plistPath: stored)); } || item_changed")
                lines.append("restore_item \(call)")
                lines.append("{ \(shellRestorableServiceValidation(service, plistPath: item.path)); } || item_changed")
            } else if pathPolicy.serviceLocation(of: item.path) == .helper {
                lines.append("restore_helper \(call)")
            } else {
                lines.append("restore_item \(call)")
            }
        }

        if session.hostsCleanup != nil {
            lines.append("""
            if ! assert_hosts_hash "$hosts_original"; then
              assert_hosts_hash "$hosts_cleaned" || exit 49
              hosts_tmp=$(/usr/bin/mktemp /private/etc/hosts.abesweep.restore.XXXXXX)
              /bin/cp -p /etc/hosts "$hosts_tmp"
              printf '%s' "$hosts_data" | /usr/bin/base64 -D > "$hosts_tmp"
              [ "$(/usr/bin/shasum -a 256 "$hosts_tmp" | /usr/bin/awk '{print $1}')" = "$hosts_original" ] || exit 53
              assert_hosts_hash "$hosts_cleaned" || exit 49
              /bin/mv -f "$hosts_tmp" /etc/hosts
              flush_hosts_cache
            fi
            """)
        }
        // No fallible data operation follows this commit. Failure to archive
        // metadata must not roll back files after hosts was already restored.
        lines.append("trap - EXIT")
        if let record = session.hostsCleanup {
            lines.append("/bin/rmdir \(shellQuote(hostsProof(for: record, root: rootURL).path)) || true")
        }
        for service in validatedLaunchServices {
            let item = service.item
            let launchValidation = shellLaunchServiceValidation(service, plistPath: item.path)
            if pathPolicy.serviceLocation(of: item.path) == .daemon {
                lines.append("if \(launchValidation); then /bin/launchctl bootstrap system \(shellQuote(item.path)) 2>/dev/null || true; fi")
            } else {
                lines.append("if \(launchValidation); then /bin/launchctl bootstrap gui/\(uid) \(shellQuote(item.path)) 2>/dev/null || true; fi")
            }
        }

        // User-owned manifest and backup archival belongs to the calling app.
        return try checkedCommand(lines, includesHosts: session.hostsCleanup != nil)
    }

    private func movesAsUser(_ path: String) -> Bool {
        path.hasPrefix(home.path + "/") || path.hasPrefix(pathPolicy.sharedFolder.path + "/")
            || path.hasPrefix("/Applications/")
    }

    func requiresAppDataAuthorization(path: String) -> Bool {
        let library = home.appendingPathComponent("Library", isDirectory: true)
        let protectedRoots = [
            library.appendingPathComponent("Containers", isDirectory: true).path,
            library.appendingPathComponent("Group Containers", isDirectory: true).path
        ]
        return protectedRoots.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    private func moveError(_ error: Error, path: String) -> Error {
        guard requiresAppDataAuthorization(path: path) else { return error }
        let code = (error as? CocoaError)?.code
        let posix = (error as? POSIXError)?.code
        guard code == .fileReadNoPermission || code == .fileWriteNoPermission || posix == .EACCES || posix == .EPERM
        else { return error }
        return CleanupError.appDataAccessDenied(path)
    }

    private func quarantineURL(for item: CleanupItem, destination: URL) -> URL {
        destination
            .appendingPathComponent("payload", isDirectory: true)
            .appendingPathComponent(item.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }

    private func entryExists(at url: URL) -> Bool {
        if fileManager.fileExists(atPath: url.path) { return true }
        return (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }

    private func isValidSHA256(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isNumber || ("a"..."f").contains(String($0)) }
    }

    private struct ValidatedLaunchService {
        let item: CleanupItem
        let executablePath: String
        let plistSHA256: String
    }

    private func validatedLaunchService(
        for item: CleanupItem,
        plistURL: URL,
        quarantineRoot: URL?
    ) -> ValidatedLaunchService? {
        guard pathPolicy.isValidatedLaunchServicePath(item),
              isRegularFileWithoutFollowingSymlinks(plistURL),
              pathPolicy.hasSafeParentPath(plistURL),
              let data = regularFileData(at: plistURL, limit: 1_000_000),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = plist as? [String: Any],
              let label = dictionary["Label"] as? String,
              label.lowercased().hasPrefix("com.adobe."),
              label.caseInsensitiveCompare(
                  item.url.deletingPathExtension().lastPathComponent
              ) == .orderedSame,
              !containsUnsafeLaunchdKeys(dictionary)
        else { return nil }

        let program = dictionary["Program"] as? String
        let arguments: [String]?
        if let rawArguments = dictionary["ProgramArguments"] {
            guard let parsedArguments = rawArguments as? [String],
                  !parsedArguments.isEmpty,
                  parsedArguments.count <= 128,
                  parsedArguments.allSatisfy({ !$0.contains("\0") && $0.count <= 16_384 })
            else { return nil }
            arguments = parsedArguments
        } else {
            arguments = nil
        }

        guard program != nil || arguments != nil else { return nil }
        if let program, let firstArgument = arguments?.first,
           program != firstArgument {
            return nil
        }
        guard let executablePath = program ?? arguments?.first,
              pathPolicy.isAllowedAdobeExecutablePath(executablePath)
        else { return nil }

        let installedExecutable = URL(fileURLWithPath: executablePath)
        let quarantinedExecutable = quarantineRoot.map {
            $0.appendingPathComponent("payload", isDirectory: true)
                .appendingPathComponent(
                    executablePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                )
        }
        let signingCandidate = ([installedExecutable] + [quarantinedExecutable].compactMap { $0 })
            .first {
                isRegularFileWithoutFollowingSymlinks($0)
                    && pathPolicy.hasSafeParentPath($0)
                    && teamIdentifierProvider($0.path) == CodeSigningIdentity.adobeTeamIdentifier
            }
        guard signingCandidate != nil else { return nil }

        return ValidatedLaunchService(
            item: item,
            executablePath: executablePath,
            plistSHA256: sha256(data)
        )
    }

    /// A launch service may return only if its Adobe-signed program is available
    /// and, for system-wide services, if no ordinary user could have altered it.
    private func restorableLaunchService(
        for item: CleanupItem,
        quarantineRoot: URL,
        availableItems: [CleanupItem]
    ) -> ValidatedLaunchService? {
        let plistURL = quarantineURL(for: item, destination: quarantineRoot)
        // The place a path will have its content from once the restore is done.
        func resolved(_ path: String) -> URL? {
            let installed = URL(fileURLWithPath: path)
            if availableItems.contains(where: { path == $0.path || path.hasPrefix($0.path + "/") }) {
                return quarantineRoot.appendingPathComponent("payload" + path)
            }
            return entryExists(at: installed) ? installed : nil
        }
        guard let service = validatedLaunchService(for: item, plistURL: plistURL, quarantineRoot: quarantineRoot),
              let executable = resolved(service.executablePath),
              isRegularFileWithoutFollowingSymlinks(executable),
              pathPolicy.hasSafeParentPath(executable),
              teamIdentifierProvider(executable.path) == CodeSigningIdentity.adobeTeamIdentifier
        else { return nil }

        switch pathPolicy.serviceLocation(of: item.path) {
        case .userAgent:
            return service
        case .systemAgent:
            return isTrustedFile(plistURL) ? service : nil
        case .daemon:
            var parents: [URL] = []
            var parent = (service.executablePath as NSString).deletingLastPathComponent
            while parent != "/" {
                if let url = resolved(parent) { parents.append(url) }
                parent = (parent as NSString).deletingLastPathComponent
            }
            let trusted = isTrustedFile(plistURL) && isTrustedFile(executable)
                && parents.allSatisfy(isTrustedDirectory)
            return trusted ? service : nil
        case .helper, nil:
            return nil
        }
    }

    private func isTrustedHelper(_ url: URL) -> Bool {
        isTrustedFile(url) && teamIdentifierProvider(url.path) == CodeSigningIdentity.adobeTeamIdentifier
    }

    /// Owned by root and not writable by anyone else.
    private func isTrustedFile(_ url: URL) -> Bool {
        guard let information = fileInformation(url) else { return false }
        return information.st_mode & S_IFMT == S_IFREG
            && information.st_uid == trustedOwner
            && information.st_mode & 0o022 == 0 && information.st_nlink == 1
            && hasNoAllowACL(url)
    }

    private func isTrustedDirectory(_ url: URL) -> Bool {
        guard let info = fileInformation(url), info.st_mode & S_IFMT == S_IFDIR,
              [0, trustedOwner].contains(info.st_uid), info.st_mode & 0o022 == 0
        else { return false }
        return hasNoAllowACL(url)
    }

    private func hasNoAllowACL(_ url: URL) -> Bool {
        guard let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) else { return errno == ENOENT }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        var index = ACL_FIRST_ENTRY
        while acl_get_entry(acl, index.rawValue, &entry) == 0 {
            var tag = ACL_UNDEFINED_TAG
            guard let entry, acl_get_tag_type(entry, &tag) == 0, tag == ACL_EXTENDED_DENY else { return false }
            index = ACL_NEXT_ENTRY
        }
        return true
    }

    private func fileInformation(_ url: URL) -> stat? {
        var information = stat()
        return url.path.withCString { Darwin.lstat($0, &information) } == 0 ? information : nil
    }

    private func containsUnsafeLaunchdKeys(_ dictionary: [String: Any]) -> Bool {
        let unsafeKeys: Set<String> = [
            "EnvironmentVariables",
            "RootDirectory",
            "WorkingDirectory",
            "StandardInPath",
            "StandardOutPath",
            "StandardErrorPath",
            "UserName",
            "GroupName",
            "InitGroups",
            "SoftResourceLimits",
            "HardResourceLimits",
            "Sockets"
        ]
        return !unsafeKeys.isDisjoint(with: dictionary.keys)
    }

    private func isRegularFileWithoutFollowingSymlinks(_ url: URL) -> Bool {
        fileInformation(url).map { $0.st_mode & S_IFMT == S_IFREG } ?? false
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // The marker is an empty directory below a root-controlled anchor. Its
    // name binds both digests to one caller and one quarantine, without keeping
    // a second persistent copy of the user's hosts file.
    func hostsProof(for record: HostsCleanupRecord, root: URL) -> URL {
        let binding = [String(getuid()), root.path, record.originalSHA256, record.cleanedSHA256]
            .joined(separator: "\0")
        return systemRoot.appendingPathComponent("private/var/db/hu.abesweep.mac")
            .appendingPathComponent(sha256(Data(binding.utf8)), isDirectory: true)
    }

    private func verifiedHostsData(_ record: HostsCleanupRecord, root: URL) -> Data? {
        var proof = hostsProof(for: record, root: root)
        while proof.path != systemRoot.path {
            guard isTrustedDirectory(proof), proof.path != "/" else { return nil }
            proof.deleteLastPathComponent()
        }
        guard let data = regularFileData(at: root.appendingPathComponent("hosts/original"), limit: 16_777_216),
              sha256(data) == record.originalSHA256 else { return nil }
        return data
    }

    // Both shell scripts are passed as a single argument. Leave room below
    // 1 MiB for the environment and check the final byte count as well.
    private static let commandBudget = 700_000

    private func checkedCommand(_ lines: [String], includesHosts: Bool) throws -> String {
        let command = lines.joined(separator: "\n")
        if includesHosts && command.utf8.count > Self.commandBudget { throw CleanupError.hostsCommandTooLarge }
        return command
    }

    private func checkHostsSize(_ plan: HostsCleanupPlan?, items: [CleanupItem]) throws {
        guard let plan else { return }
        let bytes = max(plan.originalContent.utf8.count, plan.cleanedContent.utf8.count)
        guard hostsCommandFits(bytes, items: items) else { throw CleanupError.hostsCommandTooLarge }
    }

    private func hostsCommandFits(_ bytes: Int, items: [CleanupItem]) -> Bool {
        guard bytes <= Self.commandBudget else { return false }
        // Base64 plus fixed functions, session paths and per-item calls.
        // Restore names each file in its preflight, move and rollback.
        var size = 4 * ((bytes + 2) / 3) + 32_768
        for item in items where !movesAsUser(item.path) {
            let pathBytes = shellQuote(item.path).utf8.count
            size += 3 * pathBytes + 256
            if pathPolicy.serviceLocation(of: item.path)?.isLaunchDirectory == true {
                // Service checks repeat the quoted plist and executable paths.
                size += 8 * pathBytes + 2_048 + 7 * 4 * Int(PATH_MAX)
            }
        }
        return size <= Self.commandBudget
    }

    private func hostsRestoreOutcome(for session: CleanupSession, root: URL) -> HostsRestoreOutcome {
        guard let record = session.hostsCleanup else { return .notRequested }
        guard entryExists(at: root.appendingPathComponent("hosts/original")) else { return .missing }
        guard let backup = verifiedHostsData(record, root: root),
              let data = regularFileData(at: systemRoot.appendingPathComponent("private/etc/hosts"), limit: 16_777_216)
        else { return .skipped }
        let current = sha256(data)
        if current == record.originalSHA256 { return .alreadyOriginal }
        return current == record.cleanedSHA256 && hostsCommandFits(backup.count, items: session.items)
            ? .restored : .skipped
    }

    func validateHostsBackup(
        at url: URL,
        expectedIdentity: FileIdentity,
        expectedSHA256: String
    ) throws {
        guard pathPolicy.hasSafeParentPath(url),
              isRegularFileWithoutFollowingSymlinks(url),
              pathPolicy.identity(at: url.path) == expectedIdentity,
              let data = regularFileData(at: url, limit: 16_777_216),
              sha256(data) == expectedSHA256
        else { throw CleanupError.sourceChanged(url.path) }
    }

    private func writeProgress(
        completed: Int,
        total: Int,
        currentPath: String,
        stage: String,
        context: CleanupRunContext
    ) throws {
        let state = CleanupProgressState(
            completed: completed,
            total: total,
            currentPath: currentPath,
            stage: stage
        )
        try context.writeProgress(state)
    }

    private func appendLog(_ message: String, context: CleanupRunContext) {
        let line = "\(Date().formatted(date: .numeric, time: .standard)) | \(message)\n"
        CleanupRunContext.appendLog(line, to: context.logURL)
    }

    func rollbackDirectlyMoved(
        _ items: [CleanupItem],
        destination: URL,
        context: CleanupRunContext
    ) -> Error? {
        guard let firstItem = items.last else { return nil }
        try? writeProgress(
            completed: 0, total: items.count, currentPath: firstItem.path, stage: "rollback", context: context
        )
        appendLog(
            L10n.text("VISSZAÁLLÍTÁS | Az alkalmazásadatok visszagörgetése", "ROLLBACK | Reverting application data"),
            context: context
        )
        var firstError: Error?
        for item in items.reversed() {
            let source = quarantineURL(for: item, destination: destination)
            guard entryExists(at: source) else { continue }
            do {
                guard !entryExists(at: item.url) else {
                    throw CleanupError.commandFailed(L10n.text("A cél már létezik: ", "Destination already exists: ") + item.path)
                }
                try pathPolicy.validateRestoreMove(
                    source: source,
                    destinationPath: item.path,
                    expectedIdentity: item.sourceIdentity
                )
                try fileManager.createDirectory(at: item.url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try pathPolicy.validateRestoreMove(
                    source: source,
                    destinationPath: item.path,
                    expectedIdentity: item.sourceIdentity
                )
                try fileManager.moveItem(at: source, to: item.url)
                appendLog(L10n.text("VISSZAÁLLÍTVA", "RESTORED") + " | " + item.path, context: context)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        return firstError
    }

    private func rollbackDirectlyRestored(
        _ items: [CleanupItem],
        destination: URL
    ) -> Error? {
        var firstError: Error?
        for item in items.reversed() {
            let target = quarantineURL(for: item, destination: destination)
            guard entryExists(at: item.url) else { continue }
            do {
                guard !entryExists(at: target) else {
                    throw CleanupError.commandFailed(L10n.text("A cél már létezik: ", "Destination already exists: ") + target.path)
                }
                try pathPolicy.validateRestoreMove(
                    source: item.url,
                    destinationPath: target.path,
                    expectedIdentity: item.sourceIdentity
                )
                guard pathPolicy.isSafeContainer(target.deletingLastPathComponent()) else {
                    throw CleanupError.invalidQuarantinePath
                }
                try fileManager.createDirectory(
                    at: target.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try pathPolicy.validateRestoreMove(
                    source: item.url,
                    destinationPath: target.path,
                    expectedIdentity: item.sourceIdentity
                )
                guard pathPolicy.isSafeContainer(target.deletingLastPathComponent()) else {
                    throw CleanupError.invalidQuarantinePath
                }
                try fileManager.moveItem(at: item.url, to: target)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        return firstError
    }

    private func removeFailedSessionIfEmpty(_ session: CleanupSession) {
        guard !quarantineRecord(for: session).hasAvailableContent else { return }
        let root = URL(fileURLWithPath: session.quarantinePath).standardizedFileURL
        let base = quarantineBaseURL.standardizedFileURL
        guard root.deletingLastPathComponent().path == base.path,
              root.path != base.path
        else { return }
        try? fileManager.removeItem(at: root)
    }

    func buildPermanentDeleteCommand(session: CleanupSession) throws -> String {
        let rootURL = try validatedQuarantineRoot(session.quarantinePath, allowedBases: allowedQuarantineBaseURLs)
        let baseURL = rootURL.deletingLastPathComponent()
        guard let baseIdentity = pathPolicy.identity(at: baseURL.path),
              let rootIdentity = pathPolicy.identity(at: rootURL.path),
              (try? rootURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        else { throw CleanupError.invalidQuarantinePath }
        return (["set -e"] + shellPathValidationFunctions() + [
            "assert_directory_identity \(shellQuote(baseURL.path)) \(shellQuote(shellIdentity(baseIdentity))) && assert_directory_identity \(shellQuote(rootURL.path)) \(shellQuote(shellIdentity(rootIdentity))) || { echo \(shellQuote(L10n.text("A karantén útvonala megváltozott; a törlés leállt.", "The quarantine path changed; deletion was stopped."))) >&2; exit 43; }",
            "/bin/rm -rf -- \(shellQuote(rootURL.path))"
        ]).joined(separator: "\n")
    }

    func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private var hostsCacheFunction: String {
        "flush_hosts_cache() { /usr/bin/dscacheutil -flushcache 2>/dev/null || true; /usr/bin/killall -HUP mDNSResponder 2>/dev/null || true; }"
    }

    private func shellPathValidationFunctions() -> [String] {
        [
            "assert_hosts_hash() { [ -f /etc/hosts ] && [ ! -L /etc/hosts ] && [ \"$(/usr/bin/shasum -a 256 /etc/hosts | /usr/bin/awk '{print $1}')\" = \"$1\" ]; }",
            "move_uncertain=0",
            "runtime_owner=$(/usr/bin/id -u)",
            "pin_payload() { assert_directory_identity \"$1\" \"$2\" && cd -P -- \"$1\" && assert_identity . \"$2\"; }",
            // The payload side is always relative to a pinned cwd. Once mv has
            // started, rollback cannot claim success until the final state is known.
            """
            move_without_replacing() {
            [ "${1##*/}" = "${2##*/}" ] && [ ! -e "$2" ] && [ ! -L "$2" ] && assert_identity "$1" "$3" || return 1
            move_uncertain=1
            /bin/mv -n "$1" "${2%/*}/" || return 1
            [ ! -e "$1" ] && [ ! -L "$1" ] || return 1; assert_identity "$2" "$3" || return 1
            move_uncertain=0
            }
            """,
            "assert_no_symlink_parents() { candidate=${1%/*}; [ -n \"$candidate\" ] || candidate=/; while [ \"$candidate\" != / ]; do [ ! -L \"$candidate\" ] || return 1; candidate=${candidate%/*}; [ -n \"$candidate\" ] || candidate=/; done; }",
            "assert_identity() { actual=$(/usr/bin/stat -f '%d:%i' \"$1\" 2>/dev/null) || return 1; [ \"$actual\" = \"$2\" ]; }",
            "assert_directory_identity() { [ -d \"$1\" ] && [ ! -L \"$1\" ] && assert_no_symlink_parents \"$1\" && assert_identity \"$1\" \"$2\"; }",
            "assert_regular_file_identity() { [ -f \"$1\" ] && [ ! -L \"$1\" ] && assert_no_symlink_parents \"$1\" && assert_identity \"$1\" \"$2\"; }",
            "assert_regular_file_identity_hash() { assert_regular_file_identity \"$1\" \"$2\" || return 1; actual_hash=$(/usr/bin/shasum -a 256 \"$1\" 2>/dev/null | /usr/bin/awk '{print $1}') || return 1; [ \"$actual_hash\" = \"$3\" ]; }",
            "assert_adobe_signed() { [ -f \"$1\" ] && [ ! -L \"$1\" ] && assert_no_symlink_parents \"$1\" && /usr/bin/codesign --verify --strict \"$1\" >/dev/null 2>&1 && /usr/bin/codesign -dv --verbose=4 \"$1\" 2>&1 | /usr/bin/grep -Fqx 'TeamIdentifier=\(CodeSigningIdentity.adobeTeamIdentifier)'; }",
            """
            check_owner_and_acl() {
            LC_ALL=C /bin/ls -ldne "$1" 2>/dev/null | /usr/bin/awk -v uid="$2" '
              NR == 1 { ok = ($3 == uid || $3 == 0) && substr($1,6,1) != "w" && substr($1,9,1) != "w" }
              NR > 1 && $0 !~ / deny / { ok = 0 }
              END { exit !ok }'
            }
            """,
            "assert_trusted_file() { [ -f \"$1\" ] && [ ! -L \"$1\" ] && [ \"$(/usr/bin/stat -f '%u:%l' \"$1\")\" = '\(trustedOwner):1' ] && check_owner_and_acl \"$1\" \(trustedOwner); }",
            "assert_trusted_directory() { [ -d \"$1\" ] && [ ! -L \"$1\" ] && check_owner_and_acl \"$1\" \"$runtime_owner\"; }",
            """
            assert_trusted_parents() {
            candidate="${1%/*}"
            while [ -n "$candidate" ]; do
              [ ! -L "$candidate" ] || return 1
              if [ -e "$candidate" ]; then assert_trusted_directory "$candidate" || return 1; fi
              candidate="${candidate%/*}"
            done
            }
            """
        ]
    }

    /// Path, identity and quarantine parent identity, in the order every
    /// per-item shell function expects them after the item index.
    private func shellItemArguments(_ item: CleanupItem, parentIdentity: FileIdentity?) -> String {
        "\(shellQuote(item.path)) \(shellIdentity(item.sourceIdentity)) \(shellIdentity(parentIdentity))"
    }

    private func shellQuarantineFunctions() -> [String] {
        let changed = shellQuote(L10n.text(
            "Az elem a vizsgálat óta megváltozott vagy az útvonala hivatkozást tartalmaz.",
            "The item changed after the scan or its path contains a symbolic link."
        ))
        let targetChanged = shellQuote(L10n.text(
            "A karantén célútvonala megváltozott.",
            "The quarantine destination changed."
        ))
        return [
            "moved=' '",
            "stopped=' '",
            "check_cancelled() { if [ -n \"$cancel_file\" ] && [ -e \"$cancel_file\" ]; then echo ABESWEEP_OPERATION_CANCELLED >&2; exit 130; fi; }",
            """
            quarantine_item() {
            check_cancelled
            { assert_session_layout && pin_payload "$payload${2%/*}" "$4"; } || { echo \(targetChanged) >&2; exit 45; }
            if [ -e "$2" ] || [ -L "$2" ]; then
              { assert_trusted_parents "$2" && assert_identity "$2" "$3"; } || { echo \(changed) >&2; exit 45; }
              move_without_replacing "$2" "./${2##*/}" "$3" || { echo \(changed) >&2; exit 1; }
              moved="$moved$1 "
              assert_directory_identity "$payload${2%/*}" "$4" || exit 45
            fi
            }
            """,
            """
            rollback_quarantine_item() {
            case "$moved" in *" $1 "*) ;; *) return 0 ;; esac
            { assert_session_layout && pin_payload "$payload${2%/*}" "$4" && assert_trusted_parents "$2" && \
            move_without_replacing "./${2##*/}" "$2" "$3" && assert_directory_identity "$payload${2%/*}" "$4"; } || rollback_failed=1
            }
            """
        ]
    }

    private func shellRestoreFunctions() -> [String] {
        let changed = shellQuote(L10n.text(
            "A visszaállítandó elem megváltozott.",
            "The quarantined item changed before restore."
        ))
        return [
            "restored=' '",
            "item_changed() { echo \(changed) >&2; exit 45; }",
            "assert_destination_free() { if { [ -e \"$payload$1\" ] || [ -L \"$payload$1\" ]; } && { [ -e \"$1\" ] || [ -L \"$1\" ]; }; then echo \(shellQuote(L10n.text("A cél már létezik: ", "Destination already exists: ")))\"$1\" >&2; exit 42; fi; }",
            """
            restore_item() {
            [ "$4" != missing ] || return 0
            { assert_session_layout && pin_payload "$payload${2%/*}" "$4" && assert_identity "./${2##*/}" "$3"; } || item_changed
            assert_trusted_parents "$2" || item_changed
            /bin/mkdir -p "${2%/*}" || exit 1
            assert_trusted_parents "$2" || item_changed
            move_without_replacing "./${2##*/}" "$2" "$3" || exit 1
            restored="$restored$1 "
            assert_directory_identity "$payload${2%/*}" "$4" || item_changed
            }
            """,
            """
            restore_helper() {
            [ "$4" != missing ] || return 0
            { assert_trusted_file "$payload$2" && assert_adobe_signed "$payload$2"; } || item_changed
            restore_item "$@"
            { assert_trusted_file "$2" && assert_adobe_signed "$2"; } || item_changed
            }
            """,
            """
            rollback_restored_item() {
            case "$restored" in *" $1 "*) ;; *) return 0 ;; esac
            { assert_session_layout && pin_payload "$payload${2%/*}" "$4" && assert_trusted_parents "$2" && \
            move_without_replacing "$2" "./${2##*/}" "$3" && assert_directory_identity "$payload${2%/*}" "$4"; } || rollback_failed=1
            }
            """
        ]
    }

    private func shellIdentity(_ identity: FileIdentity?) -> String {
        guard let identity else { return "missing" }
        return "\(identity.device):\(identity.inode)"
    }

    private func shellPreMoveValidation(item: CleanupItem, path: String) -> String {
        let message = shellQuote(L10n.text(
            "Az elem a vizsgálat óta megváltozott vagy az útvonala hivatkozást tartalmaz.",
            "The item changed after the scan or its path contains a symbolic link."
        ))
        return "assert_no_symlink_parents \(shellQuote(path)) && assert_identity \(shellQuote(path)) \(shellQuote(shellIdentity(item.sourceIdentity))) || { echo \(message) >&2; exit 45; }"
    }

    private func shellLaunchServiceValidation(
        _ service: ValidatedLaunchService,
        plistPath: String
    ) -> String {
        "assert_regular_file_identity_hash \(shellQuote(plistPath)) \(shellQuote(shellIdentity(service.item.sourceIdentity))) \(shellQuote(service.plistSHA256)) && assert_adobe_signed \(shellQuote(service.executablePath))"
    }

    /// Stricter than the bootstrap check: it also proves that no ordinary user
    /// owns or can write what launchd would later run as root.
    private func shellRestorableServiceValidation(_ service: ValidatedLaunchService, plistPath: String) -> String {
        var checks = [shellLaunchServiceValidation(service, plistPath: plistPath)]
        let location = pathPolicy.serviceLocation(of: service.item.path)
        if location != .userAgent { checks.append("assert_trusted_file \(shellQuote(plistPath))") }
        if location == .daemon {
            let executable = shellQuote(service.executablePath)
            checks.append("assert_trusted_file \(executable) && assert_trusted_parents \(executable)")
        }
        return checks.joined(separator: " && ")
    }

    private static func runAsAdministrator(_ command: String) async throws {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        let script = "do shell script \"\(escaped)\" with administrator privileges"

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                    process.arguments = ["-"]
                    let input = Pipe()
                    process.standardInput = input
                    process.standardOutput = FileHandle.nullDevice
                    let errorPipe = Pipe()
                    process.standardError = errorPipe
                    try process.run()
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { try? input.fileHandleForWriting.close() }
                        try? input.fileHandleForWriting.write(contentsOf: Data(script.utf8))
                    }
                    let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    if process.terminationStatus != 0 {
                        let message = String(data: data, encoding: .utf8) ?? ""
                        throw Self.administratorError(message: message)
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func administratorError(message: String) -> CleanupError {
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if message.contains("ABESWEEP_ROLLBACK_FAILED") || message.contains("(52)") {
            return .commandFailed(L10n.text(
                "A visszagörgetés nem fejeződött be. A karanténban maradt adatokat őrizd meg, és ellenőrizd a naplót.",
                "Rollback did not complete. Keep the remaining quarantine data and check the log."
            ))
        }
        if message.contains("ABESWEEP_OPERATION_CANCELLED") { return .operationCancelled }
        if message.hasSuffix("(-128)") { return .authorizationCancelled }
        return .commandFailed(message)
    }
}
