import Darwin
import Foundation
import Testing
@testable import AbeSweep

func makeTestFixtureRoot(_ name: String, filePath: String = #filePath) throws -> URL {
    let repositoryRoot = URL(fileURLWithPath: filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let fixtures = repositoryRoot
        .appendingPathComponent("Output/verification/TestFixtures", isDirectory: true)
    try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: true)
    let root = fixtures.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
}

struct CleanupServiceTests {
    @Test(arguments: [false, true])
    func unusedHostsBackupIsDiscardedOnlyAfterDeniedAuthorization(denied: Bool) async throws {
        let root = try makeTestFixtureRoot("UnusedHosts")
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("Quarantine")
        let service = CleanupService(home: root, systemRoot: root, quarantineBaseURLs: [base])
        let plan = try #require(HostsFileService().plan(content: "0.0.0.0 activate.adobe.com\n"))
        let context = testContext(root)
        try FileManager.default.createDirectory(at: context.directory, withIntermediateDirectories: true)
        do {
            _ = try await service.quarantine([], hostsCleanup: plan, context: context) { _ in
                throw denied ? CleanupError.authorizationCancelled : CleanupError.commandFailed("unknown outcome")
            }
            Issue.record("Expected the administrator request to fail")
        } catch CleanupError.authorizationCancelled {
            #expect(denied)
        } catch CleanupError.commandFailed {
            #expect(!denied)
        }
        let sessions = try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
        #expect(sessions.count == (denied ? 0 : 1))
        if !denied {
            let backup = try #require(sessions.first).appendingPathComponent("hosts/original")
            #expect(try String(contentsOf: backup, encoding: .utf8) == plan.originalContent)
        }
    }

    @Test(arguments: [false, true])
    func hostsCommandSizeAccountsForBothDirections(large: Bool) async throws {
        let f = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = CleanupService(
            home: f.root.appendingPathComponent("Home"), systemLibrary: f.systemLibrary, systemRoot: f.root,
            quarantineBaseURLs: [f.sessionRoot.deletingLastPathComponent()], trustedOwner: getuid()
        )
        let comment = String(repeating: "x", count: large ? 825_000 : 100)
        let plan = try #require(HostsFileService().plan(content: """
        127.0.0.1 localhost
        ## ADOBE_BLOCKLIST_START ##
        # \(comment)
        0.0.0.0 activate.adobe.com
        ## ADOBE_BLOCKLIST_END ##
        """))
        let manifest = f.root.appendingPathComponent("source.json")
        if large {
            let base = f.root.appendingPathComponent("Preflight")
            let preflight = CleanupService(home: f.root, systemRoot: f.root, quarantineBaseURLs: [base])
            do {
                _ = try await preflight.quarantine([], hostsCleanup: plan, context: testContext(f.root)) { _ in
                    Issue.record("Oversized hosts data reached the administrator request")
                }
                Issue.record("An oversized hosts backup was accepted")
            } catch CleanupError.hostsCommandTooLarge {
                #expect(!FileManager.default.fileExists(atPath: base.path))
            }
        }
        try prepareQuarantineLayout(destination: f.sessionRoot, manifest: manifest)
        let accepted = (try? service.buildQuarantineCommand(
            items: [], hostsCleanup: plan, destination: f.sessionRoot, manifest: manifest, uid: getuid()
        )) != nil
        #expect(accepted == !large)

        let item = testItem(f.systemLibrary.appendingPathComponent("Preferences/com.adobe.test.plist"), .settings)
        try writeFile(storedURL(item.url, in: f.sessionRoot), "fixture")
        try writeFile(f.sessionRoot.appendingPathComponent("hosts/original"), plan.originalContent)
        try writeFile(f.root.appendingPathComponent("private/etc/hosts"), plan.cleanedContent)
        try FileManager.default.createDirectory(
            at: service.hostsProof(for: plan.record, root: f.sessionRoot), withIntermediateDirectories: true
        )
        let session = CleanupSession(
            createdAt: Date(), quarantinePath: f.sessionRoot.path, items: [item], logPath: nil, hostsCleanup: plan.record
        )
        let restore = try service.restorePlan(for: session)
        #expect(restore.hosts == (large ? .skipped : .restored))
        #expect(restore.session.items.map(\.path) == [item.path])
        let direct = (try? service.buildRestoreCommand(session: session, uid: getuid())) != nil
        #expect(direct == !large)
        let command = try service.buildRestoreCommand(session: restore.session, uid: getuid())
        #expect(command.utf8.count < 1_048_576)
    }

    @Test(arguments: ["cancelled", "stopped", "inactive"])
    func rollbackOnlyReloadsServicesActuallyStopped(_ state: String) throws {
        let f = try makeLaunchServiceFixture(teamIdentifier: CodeSigningIdentity.adobeTeamIdentifier)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let items = try f.service.validateItemsForQuarantine([
            testItem(f.plist, .service, scope: .creativeCloudInfrastructure)
        ])
        let context = testContext(f.root)
        let log = f.root.appendingPathComponent("requests")
        try writeFile(log, "")
        try FileManager.default.createDirectory(at: context.directory, withIntermediateDirectories: true)
        if state == "cancelled" { try Data().write(to: context.cancelURL) }
        let hooks = """
        assert_adobe_signed() { [ -f "$1" ]; }
        stop_fixture() {
          echo stop >> \(f.service.shellQuote(log.path))
          : > "$cancel_file"
          return \(state == "stopped" ? 0 : 1)
        }
        start_fixture() { echo start >> \(f.service.shellQuote(log.path)); }
        trap rollback EXIT
        """
        let command = try f.service.buildQuarantineCommand(
            items: items, destination: f.sessionRoot, manifest: f.manifest, uid: getuid(), context: context
        ).replacingOccurrences(of: "trap rollback EXIT", with: hooks)
            .replacingOccurrences(of: "/bin/launchctl bootout", with: "stop_fixture")
            .replacingOccurrences(of: "/bin/launchctl bootstrap", with: "start_fixture")
        #expect(try runShell(command) == 130)
        let expected = state == "cancelled" ? "" : (state == "stopped" ? "stop\nstart\n" : "stop\n")
        #expect(try String(contentsOf: log, encoding: .utf8) == expected)
        #expect(FileManager.default.fileExists(atPath: f.plist.path))
    }

    @Test(arguments: ["conflict", "ordinary", "protected"])
    func directMoveErrorsOfferAccessOnlyForProtectedData(_ kind: String) async throws {
        final class RefusingMoves: FileManager, @unchecked Sendable {
            override func moveItem(at srcURL: URL, to dstURL: URL) throws {
                throw CocoaError(dstURL.lastPathComponent == "com.adobe.conflict" ? .fileWriteFileExists : .fileWriteNoPermission)
            }
        }
        let f = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let home = f.root.appendingPathComponent("Home")
        let folder = kind == "ordinary" ? "Preferences" : "Containers"
        let item = testItem(home.appendingPathComponent("Library/\(folder)/com.adobe.\(kind)"), .settings)
        try writeFile(storedURL(item.url, in: f.sessionRoot), "fixture")
        let service = CleanupService(
            fileManager: RefusingMoves(), home: home, quarantineBaseURLs: [f.sessionRoot.deletingLastPathComponent()]
        )
        do {
            _ = try await service.restore(manifestSession(root: f.sessionRoot, item: item))
            Issue.record("The original error was not reported")
        } catch CleanupError.appDataAccessDenied {
            #expect(kind == "protected")
        } catch let error as CocoaError {
            #expect(kind != "protected")
            #expect(error.code == (kind == "conflict" ? .fileWriteFileExists : .fileWriteNoPermission))
        }
    }

    @Test func runContextResolvesSystemStyleTemporaryDirectorySymlink() throws {
        let fileManager = FileManager.default
        let testRoot = try makeTestFixtureRoot("TemporaryAlias")
        defer { try? fileManager.removeItem(at: testRoot) }
        let realTemporaryDirectory = testRoot.appendingPathComponent("private-temporary")
        let temporaryAlias = testRoot.appendingPathComponent("var-style-alias")
        let logDirectory = testRoot.appendingPathComponent("logs")
        try fileManager.createDirectory(at: realTemporaryDirectory, withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(
            at: temporaryAlias,
            withDestinationURL: realTemporaryDirectory
        )

        let context = try CleanupRunContext.create(
            items: [],
            fileManager: fileManager,
            temporaryDirectory: temporaryAlias,
            logDirectory: logDirectory
        )
        #expect(context.directory.deletingLastPathComponent().path == realTemporaryDirectory.path)

        let destination = testRoot.appendingPathComponent("Quarantine/session")
        let manifest = testRoot.appendingPathComponent("manifest.json")
        try prepareQuarantineLayout(destination: destination, manifest: manifest)
        let command = try CleanupService(
            home: testRoot,
            quarantineBaseURLs: [testRoot.appendingPathComponent("Quarantine")]
        ).buildQuarantineCommand(
            items: [],
            destination: destination,
            manifest: manifest,
            uid: getuid(),
            context: context
        )

        #expect(!command.contains(context.logURL.path))
        #expect(!command.contains(context.statusURL.path))
    }

    @Test func hostsCleanupCommandBacksUpValidatesAndRewritesAtomically() throws {
        let fileManager = FileManager.default
        let testRoot = try makeTestFixtureRoot("HostsCommand")
        defer { try? fileManager.removeItem(at: testRoot) }
        let plan = try #require(HostsFileService().plan(content: "127.0.0.1 localhost\n0.0.0.0 activate.adobe.com\n"))
        let destination = testRoot.appendingPathComponent("Quarantine/session")
        let manifest = testRoot.appendingPathComponent("manifest.json")
        let preparedHosts = testRoot.appendingPathComponent("hosts-cleaned")
        try fileManager.createDirectory(at: testRoot, withIntermediateDirectories: true)
        try Data(plan.cleanedContent.utf8).write(to: preparedHosts)
        try prepareQuarantineLayout(
            destination: destination,
            manifest: manifest,
            needsHostsDirectory: true
        )
        let command = try CleanupService(
            home: testRoot,
            quarantineBaseURLs: [testRoot.appendingPathComponent("Quarantine")]
        ).buildQuarantineCommand(
            items: [],
            hostsCleanup: plan,
            destination: destination,
            manifest: manifest,
            uid: 501
        )

        #expect(command.contains(plan.originalSHA256))
        #expect(command.contains("/private/var/db/hu.abesweep.mac/"))
        #expect(command.contains("mktemp /private/etc/hosts.abesweep.XXXXXX"))
        #expect(command.contains("mktemp /private/etc/hosts.abesweep.backup.XXXXXX"))
        #expect(!command.contains(preparedHosts.path))
        #expect(command.contains(Data(plan.cleanedContent.utf8).base64EncodedString()))
        #expect(command.contains("assert_hosts_hash \(CleanupService().shellQuote(plan.originalSHA256)) || exit 47"))
        #expect(command.contains("dscacheutil -flushcache"))
        #expect(command.contains("rollback_failed=1"))
        #expect(!command.contains("/bin/cp -p '\(URL(fileURLWithPath: "/tmp/AbeSweep-Hosts-Test/hosts/original").path)' /etc/hosts || true"))
    }

    @Test func hostsRestoreRefusesToOverwriteLaterChanges() throws {
        let fileManager = FileManager.default
        let testRoot = try makeTestFixtureRoot("HostsRestore")
        defer { try? fileManager.removeItem(at: testRoot) }
        let plan = try #require(HostsFileService().plan(content: "0.0.0.0 activate.adobe.com\n"))
        let quarantineBase = testRoot.appendingPathComponent("Quarantine")
        let quarantine = quarantineBase.appendingPathComponent("session")
        let backup = quarantine.appendingPathComponent("hosts/original")
        try fileManager.createDirectory(
            at: quarantine.appendingPathComponent("payload"),
            withIntermediateDirectories: true
        )
        try fileManager.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(plan.originalContent.utf8).write(to: backup)
        let session = CleanupSession(
            createdAt: Date(),
            quarantinePath: quarantine.path,
            items: [],
            logPath: nil,
            hostsCleanup: plan.record
        )

        let service = CleanupService(home: testRoot, systemRoot: testRoot,
                                     quarantineBaseURLs: [quarantineBase], trustedOwner: getuid())
        let proof = service.hostsProof(for: plan.record, root: quarantine)
        try fileManager.createDirectory(at: proof, withIntermediateDirectories: true)
        let command = try service.buildRestoreCommand(session: session, uid: 501)
        #expect(command.contains(proof.path))
        #expect(!command.contains(backup.path))
        #expect(command.contains("/bin/cp -p /etc/hosts"))
        #expect(command.contains(plan.cleanedSHA256))
        #expect(command.contains("assert_regular_file_identity_hash"))
        #expect(command.contains(plan.originalSHA256))
        #expect(command.contains("exit 53"))
        #expect(command.contains("exit 49"))
        #expect(command.contains("hosts.abesweep.restore.XXXXXX"))
    }

    @Test func manifestRestoreRejectsMalformedHostsHashes() throws {
        let service = CleanupService(
            quarantineBaseURLs: [URL(fileURLWithPath: "/private/tmp")]
        )
        let session = CleanupSession(
            createdAt: Date(),
            quarantinePath: "/private/tmp/AbeSweep-Invalid-Hosts-Manifest",
            items: [],
            logPath: nil,
            hostsCleanup: HostsCleanupRecord(
                originalSHA256: "not-a-digest",
                cleanedSHA256: String(repeating: "0", count: 64),
                removedHostnames: []
            )
        )

        #expect(throws: CleanupError.self) {
            try service.validateRestoreSession(session, requirePayload: false)
        }
    }

    @Test func olderSessionManifestWithoutHostsFieldStillDecodes() throws {
        let json = """
        {"createdAt":0,"items":[],"logPath":null,"quarantinePath":"/tmp/old-session"}
        """
        let session = try JSONDecoder().decode(CleanupSession.self, from: Data(json.utf8))
        #expect(session.hostsCleanup == nil)
    }

    @Test func shellQuotingHandlesApostrophes() {
        let service = CleanupService()
        #expect(service.shellQuote("/tmp/Adobe's file") == "'/tmp/Adobe'\\''s file'")
    }

    @Test func commandPreservesAbsoluteDirectoryStructure() throws {
        let fileManager = FileManager.default
        let testRoot = try makeTestFixtureRoot("CommandStructure")
        defer { try? fileManager.removeItem(at: testRoot) }
        let source = testRoot.appendingPathComponent("Library/Preferences/com.adobe.test.plist")
        try fileManager.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("test".utf8).write(to: source)
        let destination = testRoot.appendingPathComponent("Quarantine/session")
        let manifest = testRoot.appendingPathComponent("manifest.json")
        try prepareQuarantineLayout(destination: destination, manifest: manifest)
        let service = CleanupService(
            home: testRoot,
            systemLibrary: testRoot.appendingPathComponent("Library"),
            quarantineBaseURLs: [testRoot.appendingPathComponent("Quarantine")]
        )
        let item = try #require(service.validateItemsForQuarantine([CleanupItem(
            path: source.path,
            category: .settings,
            risk: .medium,
            size: 12,
            reason: "Test",
            bundleIdentifier: nil,
            scope: .adobeProduct
        )]).first)
        let command = try service.buildQuarantineCommand(
            items: [item],
            destination: destination,
            manifest: manifest,
            uid: 501
        )
        #expect(try runShell(command) == 0)
        #expect(fileManager.fileExists(atPath: storedURL(source, in: destination).path))
        #expect(!command.contains("chown"))
    }

    @Test func administratorCommandDisablesOnlyValidatedLaunchJobsWithoutNameOnlyProcessKills() throws {
        let fixture = try makeLaunchServiceFixture(teamIdentifier: CodeSigningIdentity.adobeTeamIdentifier)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let item = try #require(fixture.service.validateItemsForQuarantine([CleanupItem(
            path: fixture.plist.path,
            category: .service,
            risk: .medium,
            size: 12,
            reason: "Test",
            bundleIdentifier: nil,
            scope: .creativeCloudInfrastructure
        )]).first)
        let command = try fixture.service.buildQuarantineCommand(
            items: [item],
            destination: fixture.sessionRoot,
            manifest: fixture.manifest,
            uid: 501
        )

        let bootout = try #require(command.range(of: "launchctl bootout system"))
        let move = try #require(command.range(of: "\nquarantine_item 0 \(fixture.service.shellQuote(fixture.plist.path))"))
        #expect(bootout.lowerBound < move.lowerBound)
        #expect(!command.contains("pkill"))
    }

    @Test func creativeCloudProcessesAreRecognizedOutsideRunningApplications() {
        let controller = AdobeProcessController { path in
            path.contains("/Adobe/") ? CodeSigningIdentity.adobeTeamIdentifier : nil
        }
        let snapshots = [
            AdobeProcessSnapshot(
                processIdentifier: 101,
                name: "CCXProcess",
                executablePath: "/Library/Application Support/Adobe/CCXProcess/CCXProcess.app/Contents/MacOS/CCXProcess",
                bundleIdentifier: nil
            ),
            AdobeProcessSnapshot(
                processIdentifier: 102,
                name: "CoreSync",
                executablePath: nil,
                bundleIdentifier: nil
            ),
            AdobeProcessSnapshot(
                processIdentifier: 103,
                name: "Preview",
                executablePath: "/System/Applications/Preview.app/Contents/MacOS/Preview",
                bundleIdentifier: "com.apple.Preview"
            )
        ]

        let relevant = controller.relevantProcesses(
            from: snapshots,
            includesOfficePDFMaker: false
        )
        #expect(relevant.map(\.processIdentifier) == [101])
    }

    @Test func nonAdobeProcessWithAdobeProcessNameIsNotTerminated() {
        let impostor = AdobeProcessSnapshot(
            processIdentifier: 104,
            name: "CCXProcess",
            executablePath: "/Applications/Example.app/Contents/MacOS/CCXProcess",
            bundleIdentifier: "com.example.ccxprocess"
        )

        let nonAdobeSigner: AdobeProcessController.TeamIdentifierProvider = { _ in "NOT-ADOBE" }
        let isRelevant = AdobeProcessController.isRelevant(
            impostor,
            includesOfficePDFMaker: false,
            teamIdentifierProvider: nonAdobeSigner
        )
        #expect(!isRelevant)
    }

    @Test func adobeBundleIdentifiersAndOfficePDFMakerHostsAreRecognized() {
        let adobe = AdobeProcessSnapshot(
            processIdentifier: 201,
            name: "Unusual helper name",
            executablePath: "/private/tmp/AdobeHelper",
            bundleIdentifier: "com.adobe.ccxprocess"
        )
        let word = AdobeProcessSnapshot(
            processIdentifier: 202,
            name: "Microsoft Word",
            executablePath: "/private/tmp/MicrosoftWord",
            bundleIdentifier: "com.microsoft.Word"
        )

        let adobeSigner: AdobeProcessController.TeamIdentifierProvider = {
            _ in CodeSigningIdentity.adobeTeamIdentifier
        }
        let microsoftSigner: AdobeProcessController.TeamIdentifierProvider = {
            _ in CodeSigningIdentity.microsoftTeamIdentifier
        }
        let adobeIsRelevant = AdobeProcessController.isRelevant(
            adobe,
            includesOfficePDFMaker: false,
            teamIdentifierProvider: adobeSigner
        )
        let wordWithoutPDFMakerIsRelevant = AdobeProcessController.isRelevant(
            word,
            includesOfficePDFMaker: false,
            teamIdentifierProvider: microsoftSigner
        )
        let wordWithPDFMakerIsRelevant = AdobeProcessController.isRelevant(
            word,
            includesOfficePDFMaker: true,
            teamIdentifierProvider: microsoftSigner
        )
        #expect(adobeIsRelevant)
        #expect(!wordWithoutPDFMakerIsRelevant)
        #expect(wordWithPDFMakerIsRelevant)
    }

    @Test func spoofedAdobeBundleIdentifierAndPathAreRejectedWithoutAdobeSigningIdentity() {
        let spoofedBundle = AdobeProcessSnapshot(
            processIdentifier: 203,
            name: "Helper",
            executablePath: "/Applications/Example.app/Contents/MacOS/Helper",
            bundleIdentifier: "com.adobe.ccxprocess"
        )
        let spoofedPath = AdobeProcessSnapshot(
            processIdentifier: 204,
            name: "CCXProcess",
            executablePath: "/Library/Application Support/Adobe/CCXProcess/CCXProcess",
            bundleIdentifier: nil
        )

        let attackerSigner: AdobeProcessController.TeamIdentifierProvider = { _ in "ATTACKERTEAM" }
        for process in [spoofedBundle, spoofedPath] {
            let isRelevant = AdobeProcessController.isRelevant(
                process,
                includesOfficePDFMaker: false,
                teamIdentifierProvider: attackerSigner
            )
            #expect(!isRelevant)
        }
    }

    @Test func protectedApplicationContainersAreHandledByTheAppProcess() {
        let service = CleanupService()
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        #expect(service.requiresAppDataAuthorization(
            path: home + "/Library/Containers/com.adobe.ContextMenuExtension"
        ))
        #expect(service.requiresAppDataAuthorization(
            path: home + "/Library/Group Containers/UBF8T346G9.Office/User Content/Startup/PDFMaker.dotm"
        ))
        #expect(!service.requiresAppDataAuthorization(
            path: home + "/Library/Caches/Adobe/CoreSync"
        ))
        #expect(!service.requiresAppDataAuthorization(
            path: "/Library/Application Support/Adobe"
        ))
    }

    @Test func administratorProgressContinuesAfterApplicationData() throws {
        let fileManager = FileManager.default
        let testRoot = try makeTestFixtureRoot("Progress")
        defer { try? fileManager.removeItem(at: testRoot) }
        let source = testRoot.appendingPathComponent("Library/Preferences/com.adobe.test.plist")
        try fileManager.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("test".utf8).write(to: source)
        let item = CleanupItem(
            path: source.path,
            category: .settings,
            risk: .medium,
            size: 12,
            reason: "Test",
            bundleIdentifier: nil,
            scope: .adobeProduct
        )
        let destination = testRoot.appendingPathComponent("Quarantine/session")
        let manifest = testRoot.appendingPathComponent("manifest.json")
        let context = CleanupRunContext(
            directory: testRoot.appendingPathComponent("run"),
            statusURL: testRoot.appendingPathComponent("run/status.json"),
            cancelURL: testRoot.appendingPathComponent("run/cancel"),
            logURL: testRoot.appendingPathComponent("run/operation.log")
        )
        try prepareQuarantineLayout(destination: destination, manifest: manifest, context: context)
        let service = CleanupService(
            home: testRoot,
            systemLibrary: testRoot.appendingPathComponent("Library"),
            quarantineBaseURLs: [testRoot.appendingPathComponent("Quarantine")]
        )
        let validatedItem = try #require(service.validateItemsForQuarantine([item]).first)
        let command = try service.buildQuarantineCommand(
            items: [validatedItem],
            destination: destination,
            manifest: manifest,
            uid: 501,
            context: context
        )

        #expect(!command.contains(context.statusURL.path))
        try context.writeProgress(CleanupProgressState(completed: 2, total: 3, currentPath: item.path, stage: "working"))
        #expect(CleanupRunContext.readProgress(from: context.statusURL)?.completed == 2)
        service.reportCompletion(context: context, total: 3)
        #expect(CleanupRunContext.readProgress(from: context.statusURL)?.completed == 3)
    }

    @Test func restoreRefusesToOverwriteAndRestartsService() throws {
        let fixture = try makeLaunchServiceFixture(teamIdentifier: CodeSigningIdentity.adobeTeamIdentifier)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let scannedItem = CleanupItem(
            path: fixture.plist.path,
            category: .service,
            risk: .medium,
            size: 12,
            reason: "Test",
            bundleIdentifier: nil,
            scope: .creativeCloudInfrastructure
        )
        let item = try #require(fixture.service.validateItemsForQuarantine([scannedItem]).first)
        let stored = fixture.sessionRoot.appendingPathComponent("payload")
            .appendingPathComponent(item.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        try FileManager.default.createDirectory(at: stored.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: fixture.plist, to: stored)
        let session = CleanupSession(
            createdAt: Date(),
            quarantinePath: fixture.sessionRoot.path,
            items: [item],
            logPath: nil
        )
        let command = try fixture.service.buildRestoreCommand(session: session, uid: 501)
        #expect(command.contains(L10n.text("A cél már létezik", "Destination already exists")))
        #expect(command.contains("exit 42"))
        #expect(command.contains("launchctl bootstrap system"))
        #expect(command.contains("trap rollback EXIT"))
        #expect(command.contains("trap - EXIT"))
    }

    @Test(arguments: [false, true])
    func unverifiableLaunchServiceDoesNotBlockCleanupAndIsNeverRestoredAutomatically(executableExists: Bool) throws {
        let fileManager = FileManager.default
        let fixture = try makeLaunchServiceFixture(teamIdentifier: "ATTACKERTEAM")
        defer { try? fileManager.removeItem(at: fixture.root) }
        if !executableExists { try fileManager.removeItem(at: fixture.executable) }
        let preference = fixture.root.appendingPathComponent("Library/Preferences/com.adobe.example.plist")
        try writeFile(preference, "preference")

        let items = try fixture.service.validateItemsForQuarantine([
            testItem(fixture.plist, .service, scope: .creativeCloudInfrastructure),
            testItem(preference, .settings)
        ])
        let command = try fixture.service.buildQuarantineCommand(
            items: items, destination: fixture.sessionRoot, manifest: fixture.manifest, uid: getuid()
        )
        #expect(!command.contains("launchctl"))
        #expect(try runShell(command) == 0)
        #expect(!fileManager.fileExists(atPath: fixture.plist.path))
        #expect(!fileManager.fileExists(atPath: preference.path))

        let session = CleanupSession(
            createdAt: Date(), quarantinePath: fixture.sessionRoot.path, items: items, logPath: nil
        )
        let plan = try fixture.service.restorePlan(for: session)
        #expect(plan.skipped.map(\.path) == [fixture.plist.path])
        let restore = try fixture.service.buildRestoreCommand(
            session: plan.session, uid: getuid(), keepsManifest: true
        )
        #expect(try runShell(restore) == 0)
        #expect(try String(contentsOf: preference, encoding: .utf8) == "preference")
        #expect(!fileManager.fileExists(atPath: fixture.plist.path))
        #expect(fileManager.fileExists(atPath: storedURL(fixture.plist, in: fixture.sessionRoot).path))
        #expect(fileManager.fileExists(atPath: fixture.sessionRoot.appendingPathComponent("manifest.json").path))
        // Building a command for the unverifiable service directly stays refused.
        #expect(throws: CleanupError.self) {
            try fixture.service.buildRestoreCommand(session: session, uid: getuid())
        }
    }

    @Test func restoreOfOnlySkippedItemsNeedsNoAdministratorAndKeepsThem() async throws {
        let fixture = try makeLaunchServiceFixture(teamIdentifier: "ATTACKERTEAM")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let item = testItem(fixture.plist, .service, scope: .creativeCloudInfrastructure)
        let stored = storedURL(fixture.plist, in: fixture.sessionRoot)
        try FileManager.default.createDirectory(at: stored.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: fixture.plist, to: stored)
        let skipped = try await fixture.service.restore(manifestSession(root: fixture.sessionRoot, item: item))
        #expect(skipped.skipped.map(\.path) == [fixture.plist.path])
        #expect(FileManager.default.fileExists(atPath: stored.path))
    }

    @Test func logReplacedBySymlinkDuringCleanupNeverReachesItsTarget() throws {
        let fileManager = FileManager.default
        let fixture = try makeManifestFixture()
        defer { try? fileManager.removeItem(at: fixture.root) }
        let source = fixture.systemLibrary.appendingPathComponent("Preferences/com.adobe.example.plist")
        try writeFile(source, "original")
        let items = try fixture.service.validateItemsForQuarantine([testItem(source, .settings)])
        let manifest = fixture.root.appendingPathComponent("manifest.json")
        let context = testContext(fixture.root)
        try prepareQuarantineLayout(destination: fixture.sessionRoot, manifest: manifest, context: context)
        let victim = fixture.root.appendingPathComponent("root-owned-file")
        try writeFile(victim, "untouched")
        let quote = fixture.service.shellQuote
        let swap = "/bin/rm \(quote(context.logURL.path)); /bin/ln -s \(quote(victim.path)) \(quote(context.logURL.path))"
        for ending in ["", "exit 1\n"] {
            let called = fixture.root.appendingPathComponent("chown-called")
            let command = try fixture.service.buildQuarantineCommand(
                items: items, destination: fixture.sessionRoot, manifest: manifest, uid: getuid(), context: context
            ).replacingOccurrences(of: "trap rollback EXIT\n", with: "trap rollback EXIT\n\(swap)\n\(ending)")
            let failed = try runShell("chown() { /usr/bin/touch \(quote(called.path)); }\n" + command) != 0
            #expect(failed == !ending.isEmpty)
            #expect(!fileManager.fileExists(atPath: called.path))
            #expect(try String(contentsOf: victim, encoding: .utf8) == "untouched")
            // Put the original situation back for the failing variant.
            try fileManager.removeItem(at: context.logURL)
            try Data().write(to: context.logURL)
            if fileManager.fileExists(atPath: storedURL(source, in: fixture.sessionRoot).path) {
                try fileManager.moveItem(at: storedURL(source, in: fixture.sessionRoot), to: source)
            }
        }
    }

    @Test func progressFileIsReadableByTheAppAndDoesNotFollowASymlink() throws {
        let fileManager = FileManager.default
        let fixture = try makeManifestFixture()
        defer { try? fileManager.removeItem(at: fixture.root) }
        let manifest = fixture.root.appendingPathComponent("manifest.json")
        let context = testContext(fixture.root)
        try prepareQuarantineLayout(destination: fixture.sessionRoot, manifest: manifest, context: context)
        let victim = fixture.root.appendingPathComponent("victim")
        try writeFile(victim, "untouched")
        try fileManager.createSymbolicLink(at: context.statusURL, withDestinationURL: victim)
        // Control characters and quoting must survive native JSON encoding.
        let source = fixture.systemLibrary.appendingPathComponent("Preferences/com.adobe.odd\"na\\me.plist")
        try writeFile(source, "x")
        let items = try fixture.service.validateItemsForQuarantine([testItem(source, .settings)])
        let command = try fixture.service.buildQuarantineCommand(
            items: items, destination: fixture.sessionRoot, manifest: manifest, uid: getuid(), context: context
        )
        #expect(try runShell("umask 077\n" + command) == 0)
        try context.writeProgress(CleanupProgressState(
            completed: 1, total: 1, currentPath: source.path + "\t\n", stage: "working"
        ))
        #expect(try String(contentsOf: victim, encoding: .utf8) == "untouched")
        let state = try JSONDecoder().decode(CleanupProgressState.self, from: Data(contentsOf: context.statusURL))
        #expect(state.currentPath == source.path + "\t\n")
        #expect(state.completed == 1)
        let mode = try fileManager.attributesOfItem(atPath: context.statusURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func helperNotOwnedByRootStaysInQuarantineWhileOthersAreRestored() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let helper = fixture.systemLibrary.appendingPathComponent("PrivilegedHelperTools/com.adobe.acc.installer.v2")
        let preference = fixture.systemLibrary.appendingPathComponent("Preferences/com.adobe.example.plist")
        try writeFile(storedURL(helper, in: fixture.sessionRoot), "swapped by a user process")
        try writeFile(storedURL(preference, in: fixture.sessionRoot), "settings")
        let session = CleanupSession(
            createdAt: Date(), quarantinePath: fixture.sessionRoot.path,
            items: [testItem(helper, .service, scope: .creativeCloudInfrastructure), testItem(preference, .settings)],
            logPath: nil
        )
        #expect(throws: CleanupError.self) {
            try fixture.service.buildRestoreCommand(session: session, uid: getuid())
        }
        let plan = try fixture.service.restorePlan(for: session)
        #expect(plan.skipped.map(\.path) == [helper.path])
        #expect(try runShell(fixture.service.buildRestoreCommand(session: plan.session, uid: getuid())) == 0)
        #expect(FileManager.default.fileExists(atPath: preference.path))
        #expect(!FileManager.default.fileExists(atPath: helper.path))
    }

    @Test(arguments: ["trusted", "writable", "unsigned"])
    func helperIsCheckedAgainByTheAdministratorCommand(variant: String) throws {
        let fileManager = FileManager.default
        let root = try makeTestFixtureRoot("Helper")
        defer { try? fileManager.removeItem(at: root) }
        let library = root.appendingPathComponent("Library")
        let helper = library.appendingPathComponent("PrivilegedHelperTools/com.adobe.helper")
        let sessionRoot = root.appendingPathComponent("Quarantine/session")
        let stored = storedURL(helper, in: sessionRoot)
        try writeFile(stored, "helper")
        let service = CleanupService(
            home: root.appendingPathComponent("Home"), systemLibrary: library, applicationRoots: [],
            quarantineBaseURLs: [root.appendingPathComponent("Quarantine")], trustedOwner: getuid(),
            teamIdentifierProvider: { _ in CodeSigningIdentity.adobeTeamIdentifier }
        )
        let session = manifestSession(root: sessionRoot, item: testItem(helper, .service))
        #expect(try service.restorePlan(for: session).skipped.isEmpty)
        var command = try service.buildRestoreCommand(session: session, uid: getuid())
        // No Adobe-signed binary exists in the fixtures; only the codesign call is replaced.
        if variant != "unsigned" {
            command = command.replacingOccurrences(of: "trap rollback EXIT", with: "assert_adobe_signed() { [ -f \"$1\" ]; }\ntrap rollback EXIT")
        }
        if variant == "writable" {
            try fileManager.setAttributes([.posixPermissions: 0o666], ofItemAtPath: stored.path)
        }
        #expect(try runShell(command) == (variant == "trusted" ? 0 : 45))
        #expect(fileManager.fileExists(atPath: helper.path) == (variant == "trusted"))
        #expect(fileManager.fileExists(atPath: stored.path) == (variant != "trusted"))
    }

    @Test func launchDaemonWithUntrustedExecutableStaysInQuarantine() throws {
        let fixture = try makeLaunchServiceFixture(teamIdentifier: CodeSigningIdentity.adobeTeamIdentifier)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let items = [
            testItem(fixture.plist, .service, scope: .creativeCloudInfrastructure),
            testItem(fixture.executable, .sharedComponent, scope: .creativeCloudInfrastructure)
        ]
        for url in [fixture.plist, fixture.executable] {
            let stored = storedURL(url, in: fixture.sessionRoot)
            try FileManager.default.createDirectory(at: stored.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: stored)
        }
        let session = CleanupSession(createdAt: Date(), quarantinePath: fixture.sessionRoot.path, items: items, logPath: nil)
        #expect(try fixture.service.restorePlan(for: session).skipped.isEmpty)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o777], ofItemAtPath: storedURL(fixture.executable, in: fixture.sessionRoot).path
        )
        #expect(try fixture.service.restorePlan(for: session).skipped.map(\.path) == [fixture.plist.path, fixture.executable.path])
    }

    @Test(arguments: [false, true])
    func launchDaemonIsRestoredAfterItsTrustedExecutable(executableAltered: Bool) throws {
        let fileManager = FileManager.default
        let fixture = try makeLaunchServiceFixture(teamIdentifier: CodeSigningIdentity.adobeTeamIdentifier)
        defer { try? fileManager.removeItem(at: fixture.root) }
        let urls = [fixture.plist, fixture.executable]
        for url in urls {
            let stored = storedURL(url, in: fixture.sessionRoot)
            try fileManager.createDirectory(at: stored.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.moveItem(at: url, to: stored)
        }
        let session = CleanupSession(createdAt: Date(), quarantinePath: fixture.sessionRoot.path, items: [
            testItem(fixture.plist, .service, scope: .creativeCloudInfrastructure),
            testItem(fixture.executable, .sharedComponent, scope: .creativeCloudInfrastructure)
        ], logPath: nil)
        let started = fixture.root.appendingPathComponent("started")
        let command = try fixture.service.buildRestoreCommand(session: session, uid: getuid())
            .replacingOccurrences(of: "trap rollback EXIT", with: "assert_adobe_signed() { [ -f \"$1\" ]; }\ntrap rollback EXIT")
            .replacingOccurrences(of: "/bin/launchctl bootstrap", with: "/usr/bin/touch \(fixture.service.shellQuote(started.path)); : ")
        if executableAltered {
            try fileManager.setAttributes(
                [.posixPermissions: 0o777], ofItemAtPath: storedURL(fixture.executable, in: fixture.sessionRoot).path
            )
        }
        #expect(try runShell(command) == (executableAltered ? 45 : 0))
        #expect(urls.allSatisfy { fileManager.fileExists(atPath: $0.path) == !executableAltered })
        #expect(urls.allSatisfy { fileManager.fileExists(atPath: storedURL($0, in: fixture.sessionRoot).path) == executableAltered })
        #expect(fileManager.fileExists(atPath: started.path) == !executableAltered)
    }

    @Test func missingUserFoldersAreCreatedBeforeTheAdministratorCommandRuns() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cache = fixture.root.appendingPathComponent("Home/Library/Caches/Adobe/Example")
        try writeFile(storedURL(cache, in: fixture.sessionRoot), "x")
        _ = try fixture.service.buildRestoreCommand(
            session: manifestSession(root: fixture.sessionRoot, item: testItem(cache, .cache)), uid: getuid()
        )
        #expect(FileManager.default.fileExists(atPath: cache.deletingLastPathComponent().path))
    }

    @Test func hundredsOfItemsFitIntoOneAdministratorCommand() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let sources = (0..<600).map {
            fixture.systemLibrary.appendingPathComponent("Application Support/Adobe/Product component \($0)")
        }
        for source in sources { try writeFile(source, "x") }
        let items = try fixture.service.validateItemsForQuarantine(sources.map { testItem($0, .sharedComponent) })
        let manifest = fixture.root.appendingPathComponent("manifest.json")
        let context = testContext(fixture.root)
        try prepareQuarantineLayout(destination: fixture.sessionRoot, manifest: manifest, context: context)
        let quarantine = try fixture.service.buildQuarantineCommand(
            items: items, destination: fixture.sessionRoot, manifest: manifest, uid: getuid(), context: context
        )
        // macOS limits all arguments and the environment together to 1 MiB.
        #expect(quarantine.utf8.count < 700_000)
        for source in sources {
            let stored = storedURL(source, in: fixture.sessionRoot)
            try FileManager.default.createDirectory(at: stored.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: source, to: stored)
        }
        let restore = try fixture.service.buildRestoreCommand(
            session: CleanupSession(createdAt: Date(), quarantinePath: fixture.sessionRoot.path, items: items, logPath: nil),
            uid: getuid()
        )
        #expect(restore.utf8.count < 700_000)
        #expect(try runShell("exit 0\n" + quarantine) == 0)
        #expect(try runShell("exit 0\n" + restore) == 0)
    }

    @Test func manyItemsAreQuarantinedRolledBackAndRestored() throws {
        let fileManager = FileManager.default
        let fixture = try makeManifestFixture()
        defer { try? fileManager.removeItem(at: fixture.root) }
        let sources = (0..<12).map {
            fixture.systemLibrary.appendingPathComponent("Application Support/Adobe/It's component \($0)")
        }
        for source in sources { try writeFile(source, source.lastPathComponent) }
        let items = try fixture.service.validateItemsForQuarantine(sources.map { testItem($0, .sharedComponent) })
        let manifest = fixture.root.appendingPathComponent("manifest.json")
        try prepareQuarantineLayout(destination: fixture.sessionRoot, manifest: manifest)
        let command = try fixture.service.buildQuarantineCommand(
            items: items, destination: fixture.sessionRoot, manifest: manifest, uid: getuid()
        )
        func allIntact() -> Bool {
            sources.allSatisfy { (try? String(contentsOf: $0, encoding: .utf8)) == $0.lastPathComponent }
        }
        let failing = command.replacingOccurrences(of: "\nassert_session_layout || exit 45\ntrap - EXIT", with: "\nexit 9")
        #expect(failing != command)
        #expect(try runShell(failing) == 9)
        #expect(allIntact())
        #expect(try runShell(command) == 0)
        #expect(sources.allSatisfy { !fileManager.fileExists(atPath: $0.path) })
        let session = CleanupSession(createdAt: Date(), quarantinePath: fixture.sessionRoot.path, items: items, logPath: nil)
        #expect(try runShell(fixture.service.buildRestoreCommand(session: session, uid: getuid())) == 0)
        #expect(allIntact())
    }

    @Test func recreatedAdobeFolderConflictsWithLegacyPayload() throws {
        let fileManager = FileManager.default
        let fixture = try makeManifestFixture()
        defer { try? fileManager.removeItem(at: fixture.root) }
        let folder = fixture.systemLibrary.appendingPathComponent("Application Support/Adobe")
        try fileManager.createDirectory(at: storedURL(folder, in: fixture.sessionRoot), withIntermediateDirectories: true)
        let session = manifestSession(root: fixture.sessionRoot, item: testItem(folder, .sharedComponent))
        #expect(try fixture.service.restorePlan(for: session).session.items.count == 1)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let plan = try fixture.service.restorePlan(for: session)
        #expect(plan.session.items.map(\.path) == [folder.path])
        #expect(plan.skipped.isEmpty)
        #expect(try runShell(fixture.service.buildRestoreCommand(session: plan.session, uid: getuid())) == 42)
        #expect(fileManager.fileExists(atPath: storedURL(folder, in: fixture.sessionRoot).path))
    }

    @Test func permanentDeleteTargetsOnlyOneAbeSweepSession() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = CleanupSession(
            createdAt: Date(), quarantinePath: fixture.sessionRoot.path,
            items: [], logPath: fixture.root.appendingPathComponent("kept.log").path
        )
        let sibling = fixture.sessionRoot.deletingLastPathComponent().appendingPathComponent("kept")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        let command = try fixture.service.buildPermanentDeleteCommand(session: session)
        #expect(!command.contains("kept.log"))
        #expect(try runShell(command) == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.sessionRoot.path))
        #expect(FileManager.default.fileExists(atPath: sibling.path))
    }

    @Test func newQuarantineIsInsideTheCurrentUsersWritableApplicationSupport() throws {
        let service = CleanupService()
        let expected = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AbeSweep/Quarantine", isDirectory: true)
        #expect(service.quarantineBaseURL.standardizedFileURL.path == expected.standardizedFileURL.path)

        let session = CleanupSession(
            createdAt: Date(),
            quarantinePath: expected.appendingPathComponent("nonexistent-\(UUID().uuidString)").path,
            items: [],
            logPath: nil
        )
        // A plausible path alone is insufficient: the session must exist.
        #expect(throws: CleanupError.self) {
            try service.buildPermanentDeleteCommand(session: session)
        }
    }

    @Test func existingQuarantineSessionsAreRecoveredFromTrustedManifests() throws {
        let fileManager = FileManager.default
        let base = try makeTestFixtureRoot("Discovery")
        defer { try? fileManager.removeItem(at: base) }
        let olderRoot = base.appendingPathComponent("older")
        let newerRoot = base.appendingPathComponent("newer")
        try fileManager.createDirectory(at: olderRoot, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: newerRoot, withIntermediateDirectories: true)

        let older = CleanupSession(
            createdAt: Date(timeIntervalSince1970: 100),
            quarantinePath: olderRoot.path,
            items: [],
            logPath: nil
        )
        let newer = CleanupSession(
            createdAt: Date(timeIntervalSince1970: 200),
            quarantinePath: newerRoot.path,
            items: [],
            logPath: nil
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(older).write(to: olderRoot.appendingPathComponent("manifest.json"))
        try encoder.encode(newer).write(to: newerRoot.appendingPathComponent("manifest.json"))

        let sessions = CleanupService().discoverQuarantineSessions(in: [base])

        #expect(sessions.map(\.quarantinePath) == [newerRoot.path, olderRoot.path])

        let records = CleanupService().discoverQuarantineRecords(in: [base])
        #expect(records.count == 2)
        #expect(records.allSatisfy { !$0.hasAvailableContent })
    }

    @Test func quarantineRecordCountsOnlyContentThatActuallyStillExists() throws {
        let fileManager = FileManager.default
        let base = try makeTestFixtureRoot("Contents")
        defer { try? fileManager.removeItem(at: base) }
        let root = base.appendingPathComponent("session")
        let originalPath = "/Library/Application Support/Adobe/example.dat"
        let stored = root.appendingPathComponent("payload/Library/Application Support/Adobe/example.dat")
        try fileManager.createDirectory(at: stored.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("test".utf8).write(to: stored)

        let session = CleanupSession(
            createdAt: Date(),
            quarantinePath: root.path,
            items: [CleanupItem(
                path: originalPath,
                category: .sharedComponent,
                risk: .medium,
                size: 4,
                reason: "test",
                bundleIdentifier: nil,
                scope: .adobeProduct
            )],
            logPath: "/tmp/separate.log"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(session).write(to: root.appendingPathComponent("manifest.json"))

        let record = try #require(CleanupService().discoverQuarantineRecords(in: [base]).first)
        #expect(record.availableItemCount == 1)
        #expect(record.availableContentCount == 1)
        #expect(record.hasAvailableContent)

        try fileManager.removeItem(at: stored)
        let metadataOnly = CleanupService().quarantineRecord(for: session)
        #expect(!metadataOnly.hasAvailableContent)
    }

    @Test func discoveryKeepsSessionWhenBundleIdentifiedApplicationPayloadIsMissing() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let applications = fixture.root.appendingPathComponent("Applications")
        let application = applications.appendingPathComponent("Acrobat.app")
        let infoPlist = application.appendingPathComponent("Contents/Info.plist")
        try FileManager.default.createDirectory(
            at: infoPlist.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": "com.adobe.Acrobat",
                "CFBundlePackageType": "APPL"
            ],
            format: .xml,
            options: 0
        ).write(to: infoPlist)

        let preference = fixture.systemLibrary
            .appendingPathComponent("Preferences/com.adobe.remaining.plist")
        try FileManager.default.createDirectory(
            at: preference.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("remaining".utf8).write(to: preference)

        let items = try fixture.service.validateItemsForQuarantine([
            CleanupItem(
                path: application.path,
                category: .application,
                risk: .medium,
                size: 1,
                reason: "Test",
                bundleIdentifier: "com.adobe.Acrobat",
                scope: .adobeProduct
            ),
            CleanupItem(
                path: preference.path,
                category: .settings,
                risk: .medium,
                size: 9,
                reason: "Test",
                bundleIdentifier: nil,
                scope: .adobeProduct
            )
        ])
        let preferenceItem = try #require(items.first { $0.path == preference.path })
        let storedPreference = fixture.sessionRoot.appendingPathComponent("payload")
            .appendingPathComponent(String(preference.path.dropFirst()))
        try FileManager.default.createDirectory(
            at: storedPreference.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.moveItem(at: preference, to: storedPreference)
        try FileManager.default.removeItem(at: application)

        let session = CleanupSession(
            createdAt: Date(),
            quarantinePath: fixture.sessionRoot.path,
            items: items,
            logPath: nil
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(session).write(
            to: fixture.sessionRoot.appendingPathComponent("manifest.json")
        )

        let record = try #require(
            fixture.service.discoverQuarantineRecords(
                in: [fixture.sessionRoot.deletingLastPathComponent()]
            ).first
        )
        #expect(record.availableItemCount == 1)
        #expect(record.hasAvailableContent)
        #expect(record.session.items.count == 2)
        #expect(record.session.items.first { $0.path == application.path }?.sourceIdentity == nil)
        #expect(record.session.items.first { $0.path == preferenceItem.path }?.sourceIdentity != nil)
    }

    @Test func quarantineDiscoveryRejectsManifestPointingOutsideItsTrustedFolder() throws {
        let fileManager = FileManager.default
        let base = try makeTestFixtureRoot("DiscoverySafety")
        defer { try? fileManager.removeItem(at: base) }
        let root = base.appendingPathComponent("session")
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)

        let forged = CleanupSession(
            createdAt: Date(),
            quarantinePath: "/Users/Shared/not-an-abesweep-session",
            items: [],
            logPath: nil
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(forged).write(to: root.appendingPathComponent("manifest.json"))

        #expect(CleanupService().discoverQuarantineSessions(in: [base]).isEmpty)
    }

    @Test func manifestRestoreRejectsRelativeTraversalAndOutOfScopePaths() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let unsafePaths = [
            "Library/LaunchDaemons/com.adobe.relative.plist",
            fixture.systemLibrary.path + "/LaunchDaemons/../Preferences/com.adobe.traversal.plist",
            fixture.root.appendingPathComponent("Documents/unrelated.txt").path,
            "/etc/hosts"
        ]

        for path in unsafePaths {
            let session = manifestSession(
                root: fixture.sessionRoot,
                item: CleanupItem(
                    path: path,
                    category: .service,
                    risk: .medium,
                    size: 1,
                    reason: "Forged manifest",
                    bundleIdentifier: nil,
                    scope: .adobeProduct
                )
            )
            #expect(throws: CleanupError.self) {
                try fixture.service.validateRestoreSession(session, requirePayload: false)
            }
        }
    }

    @Test(arguments: [true, false])
    func manifestRestoreRejectsNonAdjacentDuplicatePaths(hasPayload: Bool) throws {
        let fixture = try makeManifestFixture()
        let fileManager = FileManager.default
        defer { try? fileManager.removeItem(at: fixture.root) }
        let plist = fixture.systemLibrary.appendingPathComponent("LaunchDaemons/com.adobe.valid.plist")
        let preferences = fixture.systemLibrary.appendingPathComponent("Preferences/com.adobe.valid.plist")
        let service = testItem(plist, .service)
        let settings = testItem(preferences, .settings)
        if hasPayload {
            for item in [service, settings] {
                let stored = storedURL(item.url, in: fixture.sessionRoot)
                try fileManager.createDirectory(at: stored.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: stored)
            }
        }

        let session = CleanupSession(
            createdAt: Date(),
            quarantinePath: fixture.sessionRoot.path,
            items: [service, settings, service],
            logPath: nil
        )

        #expect(throws: CleanupError.self) {
            try fixture.service.validateRestoreSession(session)
        }
    }

    @Test func manifestRestoreRejectsCategoryMismatch() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let item = CleanupItem(
            path: fixture.systemLibrary.appendingPathComponent("LaunchDaemons/com.adobe.valid.plist").path,
            category: .cache,
            risk: .low,
            size: 1,
            reason: "Forged category",
            bundleIdentifier: nil,
            scope: .adobeProduct
        )

        #expect(throws: CleanupError.self) {
            try fixture.service.validateRestoreSession(
                manifestSession(root: fixture.sessionRoot, item: item),
                requirePayload: false
            )
        }
    }

    @Test func manifestRestoreRejectsScopeMismatch() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let item = CleanupItem(
            path: fixture.systemLibrary.appendingPathComponent("LaunchAgents/com.adobe.ccxprocess.plist").path,
            category: .service,
            risk: .medium,
            size: 1,
            reason: "Forged scope",
            bundleIdentifier: nil,
            scope: .adobeProduct
        )

        #expect(throws: CleanupError.self) {
            try fixture.service.validateRestoreSession(
                manifestSession(root: fixture.sessionRoot, item: item),
                requirePayload: false
            )
        }
    }

    @Test func restoreNeverBootstrapsAdobeHelpersOutsideLaunchDirectories() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let item = CleanupItem(
            path: fixture.systemLibrary.appendingPathComponent("PrivilegedHelperTools/com.adobe.helper").path,
            category: .service,
            risk: .medium,
            size: 1,
            reason: "Adobe helper",
            bundleIdentifier: nil,
            scope: .adobeProduct
        )

        let command = try fixture.service.buildRestoreCommand(
            session: manifestSession(root: fixture.sessionRoot, item: item),
            uid: 501
        )
        #expect(!command.contains("launchctl bootstrap"))
    }

    @Test func scanThenReplaceIsRejectedBeforeQuarantine() async throws {
        let fileManager = FileManager.default
        let home = try makeTestFixtureRoot("Replace")
        defer { try? fileManager.removeItem(at: home) }
        let source = home.appendingPathComponent("Library/Caches/com.adobe.swap")
        try fileManager.createDirectory(at: source, withIntermediateDirectories: true)
        let scanned = try #require(await AdobeScanner(
            fileManager: FileManager(),
            home: home,
            systemLibrary: home.appendingPathComponent("SystemLibrary"),
            applicationRoots: [home.appendingPathComponent("Applications")]
        ).scan().first { $0.path == source.path })

        try fileManager.moveItem(at: source, to: source.appendingPathExtension("original"))
        try Data("replacement".utf8).write(to: source)
        let service = CleanupService(
            home: home,
            systemLibrary: home.appendingPathComponent("SystemLibrary"),
            applicationRoots: [home.appendingPathComponent("Applications")]
        )

        #expect(throws: CleanupError.self) {
            try service.validateItemsForQuarantine([scanned])
        }
    }

    @Test func privilegedQuarantineRejectsPayloadDirectoryReplacedBySymlink() throws {
        let fileManager = FileManager.default
        let testRoot = try makeTestFixtureRoot("PayloadSwap")
        defer { try? fileManager.removeItem(at: testRoot) }
        let source = testRoot.appendingPathComponent("Library/Caches/Adobe/CCXProcess")
        let destination = testRoot.appendingPathComponent("Quarantine/session")
        let manifest = testRoot.appendingPathComponent("manifest.json")
        let external = testRoot.appendingPathComponent("external")
        try fileManager.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: external, withIntermediateDirectories: true)
        try Data("source".utf8).write(to: source)
        try prepareQuarantineLayout(destination: destination, manifest: manifest)
        let service = CleanupService(
            home: testRoot,
            systemLibrary: testRoot.appendingPathComponent("SystemLibrary"),
            quarantineBaseURLs: [testRoot.appendingPathComponent("Quarantine")]
        )
        let item = try #require(service.validateItemsForQuarantine([CleanupItem(
            path: source.path,
            category: .cache,
            risk: .low,
            size: 6,
            reason: "Test",
            bundleIdentifier: nil,
            scope: .creativeCloudInfrastructure
        )]).first)
        let command = try service.buildQuarantineCommand(
            items: [item],
            destination: destination,
            manifest: manifest,
            uid: getuid()
        )

        let payload = destination.appendingPathComponent("payload")
        try fileManager.removeItem(at: payload)
        try fileManager.createSymbolicLink(at: payload, withDestinationURL: external)

        #expect(try runShell(command) == 45)
        #expect(fileManager.fileExists(atPath: source.path))
        #expect((try fileManager.contentsOfDirectory(atPath: external.path)).isEmpty)
    }

    @Test func privilegedQuarantineRejectsSessionDirectoryReplacedBySymlink() throws {
        let fileManager = FileManager.default
        let testRoot = try makeTestFixtureRoot("SessionSwap")
        defer { try? fileManager.removeItem(at: testRoot) }
        let source = testRoot.appendingPathComponent("Library/Caches/Adobe/CCXProcess")
        let destination = testRoot.appendingPathComponent("Quarantine/session")
        let displaced = testRoot.appendingPathComponent("displaced-session")
        let manifest = testRoot.appendingPathComponent("manifest.json")
        let external = testRoot.appendingPathComponent("external")
        try fileManager.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: external, withIntermediateDirectories: true)
        try Data("source".utf8).write(to: source)
        try prepareQuarantineLayout(destination: destination, manifest: manifest)
        let service = CleanupService(
            home: testRoot,
            systemLibrary: testRoot.appendingPathComponent("SystemLibrary"),
            quarantineBaseURLs: [testRoot.appendingPathComponent("Quarantine")]
        )
        let item = try #require(service.validateItemsForQuarantine([CleanupItem(
            path: source.path,
            category: .cache,
            risk: .low,
            size: 6,
            reason: "Test",
            bundleIdentifier: nil,
            scope: .creativeCloudInfrastructure
        )]).first)
        let command = try service.buildQuarantineCommand(
            items: [item],
            destination: destination,
            manifest: manifest,
            uid: getuid()
        )

        try fileManager.moveItem(at: destination, to: displaced)
        try fileManager.createSymbolicLink(at: destination, withDestinationURL: external)

        #expect(try runShell(command) == 45)
        #expect(fileManager.fileExists(atPath: source.path))
        #expect((try fileManager.contentsOfDirectory(atPath: external.path)).isEmpty)
    }

    @Test func hostsBackupReplacementIsRejectedAtPointOfUseValidation() throws {
        let fileManager = FileManager.default
        let testRoot = try makeTestFixtureRoot("HostsSwap")
        defer { try? fileManager.removeItem(at: testRoot) }
        let backup = testRoot.appendingPathComponent("session/hosts/original")
        let displaced = testRoot.appendingPathComponent("original-displaced")
        let plan = try #require(HostsFileService().plan(content: "0.0.0.0 activate.adobe.com\n"))
        try fileManager.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(plan.originalContent.utf8).write(to: backup)
        let identity = try fileIdentity(at: backup)
        let service = CleanupService(home: testRoot)
        try service.validateHostsBackup(
            at: backup,
            expectedIdentity: identity,
            expectedSHA256: plan.originalSHA256
        )

        try fileManager.moveItem(at: backup, to: displaced)
        try Data(plan.originalContent.utf8).write(to: backup)

        #expect(throws: CleanupError.self) {
            try service.validateHostsBackup(
                at: backup,
                expectedIdentity: identity,
                expectedSHA256: plan.originalSHA256
            )
        }
    }

    @Test func permanentDeleteRejectsPathsOutsideAbeSweepQuarantine() {
        let unsafePaths = [
            "/Users/Shared/AbeSweep Quarantine",
            CleanupService().quarantineBaseURL.path,
            "/Users/example/Documents",
            "/"
        ]

        for path in unsafePaths {
            let session = CleanupSession(
                createdAt: Date(),
                quarantinePath: path,
                items: [],
                logPath: nil
            )
            #expect(throws: CleanupError.self) {
                try CleanupService().buildPermanentDeleteCommand(session: session)
            }
        }
    }

    @Test func quarantineAndRestoreRoundTrip() throws {
        let fileManager = FileManager.default
        let testRoot = try makeTestFixtureRoot("RoundTrip")
        defer { try? fileManager.removeItem(at: testRoot) }
        let source = testRoot.appendingPathComponent("Library/Caches/Adobe/CoreSync")
        let sourceFile = source.appendingPathComponent("test.dat")
        let quarantineBase = testRoot.appendingPathComponent("Quarantine")
        let quarantine = quarantineBase.appendingPathComponent("session")
        let manifest = testRoot.appendingPathComponent("source-manifest.json")
        let runDirectory = testRoot.appendingPathComponent("run")
        let log = testRoot.appendingPathComponent("operation.log")
        try fileManager.createDirectory(at: source, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: runDirectory, withIntermediateDirectories: true)
        try Data("sample".utf8).write(to: sourceFile)
        try Data("{}".utf8).write(to: manifest)
        try Data().write(to: log)
        let context = CleanupRunContext(
            directory: runDirectory,
            statusURL: runDirectory.appendingPathComponent("status.json"),
            cancelURL: runDirectory.appendingPathComponent("cancel"),
            logURL: log
        )

        let unvalidatedItem = CleanupItem(
            path: source.path,
            category: .cache,
            risk: .low,
            size: 6,
            reason: "Test",
            bundleIdentifier: nil,
            scope: .creativeCloudInfrastructure
        )
        let service = CleanupService(home: testRoot, quarantineBaseURLs: [quarantineBase])
        let item = try #require(service.validateItemsForQuarantine([unvalidatedItem]).first)
        try prepareQuarantineLayout(destination: quarantine, manifest: manifest)
        let quarantineCommand = try service.buildQuarantineCommand(
            items: [item],
            destination: quarantine,
            manifest: manifest,
            uid: getuid(),
            context: context
        )
        #expect(try runShell(quarantineCommand) == 0)
        #expect(!fileManager.fileExists(atPath: item.path))
        service.reportCompletion(context: context, total: 1)
        let progressData = try Data(contentsOf: context.statusURL)
        let progress = try JSONDecoder().decode(CleanupProgressState.self, from: progressData)
        #expect(progress.stage == "finished")
        #expect(progress.completed == 1)
        #expect(try String(contentsOf: log, encoding: .utf8).contains(L10n.text("SIKERES", "SUCCESS")))

        let session = CleanupSession(
            createdAt: Date(),
            quarantinePath: quarantine.path,
            items: [item],
            logPath: nil
        )
        #expect(try runShell(service.buildRestoreCommand(session: session, uid: getuid())) == 0)
        #expect(fileManager.fileExists(atPath: sourceFile.path))
    }

    @Test func quarantinePreflightRejectsDifferentVolumeBeforeMove() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source = fixture.systemLibrary
            .appendingPathComponent("Preferences/com.adobe.cross-volume.plist")
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("original".utf8).write(to: source)
        let validated = try #require(fixture.service.validateItemsForQuarantine([
            CleanupItem(
                path: source.path,
                category: .settings,
                risk: .medium,
                size: 8,
                reason: "Test",
                bundleIdentifier: nil,
                scope: .adobeProduct
            )
        ]).first)
        let sourceIdentity = try #require(validated.sourceIdentity)
        let mismatched = CleanupItem(
            path: validated.path,
            category: validated.category,
            risk: validated.risk,
            size: validated.size,
            reason: validated.reason,
            bundleIdentifier: validated.bundleIdentifier,
            scope: validated.scope,
            sourceIdentity: FileIdentity(
                device: sourceIdentity.device == UInt64.max ? 0 : sourceIdentity.device + 1,
                inode: sourceIdentity.inode
            )
        )

        #expect(throws: CleanupError.self) {
            try fixture.service.validateSameVolumeMoves(
                [mismatched],
                quarantineIdentity: try fileIdentity(at: fixture.sessionRoot)
            )
        }
        #expect(try String(contentsOf: source, encoding: .utf8) == "original")
        #expect(try FileManager.default.contentsOfDirectory(
            at: fixture.sessionRoot.appendingPathComponent("payload"),
            includingPropertiesForKeys: nil
        ).isEmpty)
    }

    @Test func restorePreflightRejectsDifferentDestinationVolumeBeforeMove() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let destination = fixture.systemLibrary
            .appendingPathComponent("Preferences/com.adobe.cross-volume.plist")
        let stored = fixture.sessionRoot.appendingPathComponent("payload")
            .appendingPathComponent(String(destination.path.dropFirst()))
        try FileManager.default.createDirectory(
            at: stored.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("stored".utf8).write(to: stored)
        let storedIdentity = try fileIdentity(at: stored)
        let actualDestinationParentIdentity = try #require(AdobePathPolicy(
            home: fixture.root,
            systemLibrary: fixture.systemLibrary,
            applicationRoots: [fixture.root.appendingPathComponent("Applications")]
        ).nearestExistingParentIdentity(for: destination.path))
        let expectedDestinationParentIdentity = try fileIdentity(at: fixture.root)
        #expect(actualDestinationParentIdentity == expectedDestinationParentIdentity)
        let mismatchedDestinationParentIdentity = FileIdentity(
            device: storedIdentity.device == UInt64.max ? 0 : storedIdentity.device + 1,
            inode: actualDestinationParentIdentity.inode
        )

        #expect(throws: CleanupError.self) {
            try fixture.service.validateSameVolumeMove(
                sourceIdentity: storedIdentity,
                destinationIdentity: mismatchedDestinationParentIdentity,
                path: destination.path
            )
        }
        #expect(try String(contentsOf: stored, encoding: .utf8) == "stored")
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func restoreIgnoresExistingDestinationWhenItsQuarantineSourceIsAlreadyGone() throws {
        let fileManager = FileManager.default
        let testRoot = try makeTestFixtureRoot("PartialRestore")
        defer { try? fileManager.removeItem(at: testRoot) }
        let quarantineBase = testRoot.appendingPathComponent("Quarantine")
        let quarantine = quarantineBase.appendingPathComponent("session")
        let alreadyRestored = testRoot.appendingPathComponent("Library/Preferences/Adobe Already Restored")
        let stillQuarantined = testRoot.appendingPathComponent("Library/Preferences/Adobe Still Quarantined")
        let stored = quarantine
            .appendingPathComponent("payload")
            .appendingPathComponent(stillQuarantined.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        try fileManager.createDirectory(at: alreadyRestored.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("existing".utf8).write(to: alreadyRestored)
        try fileManager.createDirectory(at: stored.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stored".utf8).write(to: stored)

        let items = [alreadyRestored, stillQuarantined].map {
            CleanupItem(
                path: $0.path,
                category: .settings,
                risk: .high,
                size: 1,
                reason: "Test",
                bundleIdentifier: nil,
                scope: .adobeProduct
            )
        }
        let session = CleanupSession(
            createdAt: Date(),
            quarantinePath: quarantine.path,
            items: items,
            logPath: nil
        )

        let service = CleanupService(home: testRoot, quarantineBaseURLs: [quarantineBase])
        #expect(try runShell(service.buildRestoreCommand(session: session, uid: getuid())) == 0)
        #expect(try String(contentsOf: alreadyRestored, encoding: .utf8) == "existing")
        #expect(try String(contentsOf: stillQuarantined, encoding: .utf8) == "stored")
    }

    @Test func cancellationIsReportedWithoutMovingSource() throws {
        let fileManager = FileManager.default
        let testRoot = try makeTestFixtureRoot("Cancel")
        defer { try? fileManager.removeItem(at: testRoot) }
        let source = testRoot.appendingPathComponent("Library/Caches/com.adobe.cancel")
        let quarantine = testRoot.appendingPathComponent("Quarantine")
        let manifest = testRoot.appendingPathComponent("manifest.json")
        let runDirectory = testRoot.appendingPathComponent("run")
        let log = testRoot.appendingPathComponent("operation.log")
        try fileManager.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: runDirectory, withIntermediateDirectories: true)
        try Data("sample".utf8).write(to: source)
        try Data("{}".utf8).write(to: manifest)
        try Data().write(to: log)

        let context = CleanupRunContext(
            directory: runDirectory,
            statusURL: runDirectory.appendingPathComponent("status.json"),
            cancelURL: runDirectory.appendingPathComponent("cancel"),
            logURL: log
        )
        try Data().write(to: context.cancelURL)
        let unvalidatedItem = CleanupItem(
            path: source.path,
            category: .cache,
            risk: .low,
            size: 6,
            reason: "Test",
            bundleIdentifier: nil,
            scope: .adobeProduct
        )
        let service = CleanupService(home: testRoot)
        let item = try #require(service.validateItemsForQuarantine([unvalidatedItem]).first)
        try prepareQuarantineLayout(destination: quarantine, manifest: manifest)
        let command = try service.buildQuarantineCommand(
            items: [item],
            destination: quarantine,
            manifest: manifest,
            uid: getuid(),
            context: context
        )

        #expect(try runShell(command) == 130)
        service.reportCompletion(context: context, total: 1, cancelled: true)
        #expect(fileManager.fileExists(atPath: source.path))
        let progress = try JSONDecoder().decode(
            CleanupProgressState.self,
            from: Data(contentsOf: context.statusURL)
        )
        #expect(progress.stage == "cancelled")
        #expect(try String(contentsOf: log, encoding: .utf8).contains(L10n.text("MEGSZAKÍTVA", "CANCELLED")))
    }

    @Test func rollbackFailureTakesPrecedenceOverCancellation() {
        let error = CleanupService.administratorError(
            message: "ABESWEEP_OPERATION_CANCELLED\nABESWEEP_ROLLBACK_FAILED (52)"
        )
        guard case .commandFailed = error else {
            Issue.record("Incomplete rollback was incorrectly reported as cancellation")
            return
        }
        guard case .authorizationCancelled = CleanupService.administratorError(message: "User canceled. (-128)") else {
            Issue.record("Authorization cancellation was not recognized")
            return
        }
        guard case .commandFailed = CleanupService.administratorError(message: "Could not move /cache/cancelled-file") else {
            Issue.record("A path containing cancel must not be treated as authorization cancellation")
            return
        }
        guard case .commandFailed = CleanupService.administratorError(message: "Cannot move file (-128).log (1)") else {
            Issue.record("Only an actual cancellation code permits dropping the staged hosts backup")
            return
        }
    }

    @Test func directCleanupRollbackPublishesProgressBeforeRestoringTheFirstItem() throws {
        final class ProgressRecordingFileManager: FileManager, @unchecked Sendable {
            let statusURL: URL
            private(set) var progressAtMove: CleanupProgressState?

            init(statusURL: URL) {
                self.statusURL = statusURL
                super.init()
            }

            override func moveItem(at srcURL: URL, to dstURL: URL) throws {
                progressAtMove = try JSONDecoder().decode(CleanupProgressState.self, from: Data(contentsOf: statusURL))
                try super.moveItem(at: srcURL, to: dstURL)
            }
        }

        let fixture = try makeManifestFixture()
        let fileManager = FileManager.default
        defer { try? fileManager.removeItem(at: fixture.root) }
        let home = fixture.root.appendingPathComponent("Home")
        let source = home.appendingPathComponent("Library/Preferences/com.adobe.rollback-progress")
        try writeFile(source, "fixture")
        let item = try #require(fixture.service.validateItemsForQuarantine([testItem(source, .settings)]).first)
        let stored = storedURL(source, in: fixture.sessionRoot)
        try fileManager.createDirectory(at: stored.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.moveItem(at: source, to: stored)

        let context = testContext(fixture.root)
        try fileManager.createDirectory(at: context.directory, withIntermediateDirectories: true)
        try context.writeProgress(CleanupProgressState(completed: 1, total: 1, currentPath: source.path, stage: "working"))
        let observer = ProgressRecordingFileManager(statusURL: context.statusURL)
        let service = CleanupService(fileManager: observer, home: home)

        #expect(service.rollbackDirectlyMoved([item], destination: fixture.sessionRoot, context: context) == nil)
        let progress = try #require(observer.progressAtMove)
        #expect(progress.stage == "rollback")
        #expect(progress.completed == 0)
        #expect(progress.total == 1)
        #expect(progress.currentPath == source.path)
        #expect(try String(contentsOf: source, encoding: .utf8) == "fixture")
    }

    @Test func permanentDeleteRejectsReplacedRootAfterCommandPreparation() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = CleanupSession(createdAt: Date(), quarantinePath: fixture.sessionRoot.path, items: [], logPath: nil)
        let command = try fixture.service.buildPermanentDeleteCommand(session: session)
        let saved = fixture.root.appendingPathComponent("saved")
        try FileManager.default.moveItem(at: fixture.sessionRoot, to: saved)
        try FileManager.default.createDirectory(at: fixture.sessionRoot, withIntermediateDirectories: false)
        let unrelated = fixture.sessionRoot.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: unrelated)
        #expect(try runShell(command) == 43)
        #expect(try String(contentsOf: unrelated, encoding: .utf8) == "keep")
    }

    @Test func permanentDeleteRejectsSymlinkedAncestorAfterPreparation() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = CleanupSession(createdAt: Date(), quarantinePath: fixture.sessionRoot.path, items: [], logPath: nil)
        let command = try fixture.service.buildPermanentDeleteCommand(session: session)
        let base = fixture.sessionRoot.deletingLastPathComponent()
        let savedBase = fixture.root.appendingPathComponent("saved-base")
        try FileManager.default.moveItem(at: base, to: savedBase)
        try FileManager.default.createSymbolicLink(at: base, withDestinationURL: savedBase)
        #expect(throws: CleanupError.self) { try fixture.service.buildPermanentDeleteCommand(session: session) }
        #expect(try runShell(command) == 43)
        #expect(FileManager.default.fileExists(atPath: savedBase.appendingPathComponent("session").path))
    }

    @Test func missingHostsBackupDoesNotBlockRemainingPayload() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let item = CleanupItem(
            path: fixture.systemLibrary.appendingPathComponent("Preferences/com.adobe.example.plist").path,
            category: .settings, risk: .medium, size: 1, reason: "Test",
            bundleIdentifier: nil, scope: .adobeProduct
        )
        let stored = fixture.sessionRoot.appendingPathComponent("payload")
            .appendingPathComponent(String(item.path.dropFirst()))
        try FileManager.default.createDirectory(at: stored.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("settings".utf8).write(to: stored)
        let plan = try #require(HostsFileService().plan(content: "0.0.0.0 activate.adobe.com\n"))
        let session = CleanupSession(
            createdAt: Date(), quarantinePath: fixture.sessionRoot.path,
            items: [item], logPath: nil, hostsCleanup: plan.record
        )
        let validated = try fixture.service.validateRestoreSession(session)
        #expect(validated.items.count == 1)
        #expect(validated.hostsCleanup == nil)
        #expect(try runShell(fixture.service.buildRestoreCommand(session: validated, uid: getuid())) == 0)
        #expect(try String(contentsOfFile: item.path, encoding: .utf8) == "settings")
    }

    @Test func failedQuarantineRollbackPreservesNewDestination() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source = fixture.systemLibrary.appendingPathComponent("Preferences/com.adobe.example.plist")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("original".utf8).write(to: source)
        let item = try #require(fixture.service.validateItemsForQuarantine([CleanupItem(
            path: source.path, category: .settings, risk: .medium, size: 8, reason: "Test",
            bundleIdentifier: nil, scope: .adobeProduct
        )]).first)
        let manifest = fixture.root.appendingPathComponent("manifest.json")
        try prepareQuarantineLayout(destination: fixture.sessionRoot, manifest: manifest)
        let command = try fixture.service.buildQuarantineCommand(
            items: [item], destination: fixture.sessionRoot, manifest: manifest, uid: getuid()
        ).replacingOccurrences(
            of: "moved=\"$moved$1 \"",
            with: "moved=\"$moved$1 \"; /usr/bin/printf newer > \(fixture.service.shellQuote(source.path)); exit 1"
        )
        #expect(try runShell(command) == 52)
        #expect(try String(contentsOf: source, encoding: .utf8) == "newer")
        let stored = fixture.sessionRoot.appendingPathComponent("payload").appendingPathComponent(String(source.path.dropFirst()))
        #expect(try String(contentsOf: stored, encoding: .utf8) == "original")
    }

    @Test func restoreRefusesDirectoryCreatedAfterPreflight() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source = fixture.systemLibrary.appendingPathComponent("Preferences/com.adobe.example.plist")
        let stored = fixture.sessionRoot.appendingPathComponent("payload").appendingPathComponent(String(source.path.dropFirst()))
        try FileManager.default.createDirectory(at: stored.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("original".utf8).write(to: stored)
        let item = CleanupItem(path: source.path, category: .settings, risk: .medium, size: 8, reason: "Test", bundleIdentifier: nil, scope: .adobeProduct)
        let session = manifestSession(root: fixture.sessionRoot, item: item)
        let move = "restore_item 0 "
        let command = try fixture.service.buildRestoreCommand(session: session, uid: getuid())
            .replacingOccurrences(of: move, with: "mkdir -p \(fixture.service.shellQuote(source.path)); " + move)
        #expect(try runShell(command) != 0)
        #expect(try String(contentsOf: stored, encoding: .utf8) == "original")
        #expect(try FileManager.default.contentsOfDirectory(atPath: source.path).isEmpty)
    }

    @Test func commitReportingFailureDoesNotUndoQuarantine() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source = fixture.systemLibrary.appendingPathComponent("Preferences/com.adobe.example.plist")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("original".utf8).write(to: source)
        let item = try #require(fixture.service.validateItemsForQuarantine([CleanupItem(
            path: source.path, category: .settings, risk: .medium, size: 8, reason: "Test", bundleIdentifier: nil, scope: .adobeProduct
        )]).first)
        let manifest = fixture.root.appendingPathComponent("manifest.json")
        let run = fixture.root.appendingPathComponent("run")
        let context = CleanupRunContext(directory: run, statusURL: run.appendingPathComponent("status.json"), cancelURL: run.appendingPathComponent("cancel"), logURL: fixture.root.appendingPathComponent("run.log"))
        try prepareQuarantineLayout(destination: fixture.sessionRoot, manifest: manifest, context: context)
        let command = try fixture.service.buildQuarantineCommand(
            items: [item], destination: fixture.sessionRoot, manifest: manifest, uid: getuid(), context: context
        )
        #expect(try runShell(command) == 0)
        try FileManager.default.removeItem(at: run)
        try FileManager.default.removeItem(at: context.logURL)
        fixture.service.reportCompletion(context: context, total: 1)
        #expect(!FileManager.default.fileExists(atPath: context.logURL.path))
        #expect(!FileManager.default.fileExists(atPath: source.path))
        let stored = fixture.sessionRoot.appendingPathComponent("payload").appendingPathComponent(String(source.path.dropFirst()))
        #expect(try String(contentsOf: stored, encoding: .utf8) == "original")
    }

    @Test func quarantinePreservesUnselectedParentDirectoryIdentityAndMode() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let parent = fixture.systemLibrary.appendingPathComponent("Application Support/Adobe")
        let source = parent.appendingPathComponent("Component")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        let parentIdentity = try fileIdentity(at: parent)
        try Data("original".utf8).write(to: source)
        let item = try #require(fixture.service.validateItemsForQuarantine([CleanupItem(
            path: source.path, category: .sharedComponent, risk: .high, size: 8, reason: "Test", bundleIdentifier: nil, scope: .adobeProduct
        )]).first)
        let manifest = fixture.root.appendingPathComponent("manifest.json")
        try prepareQuarantineLayout(destination: fixture.sessionRoot, manifest: manifest)
        let command = try fixture.service.buildQuarantineCommand(
            items: [item], destination: fixture.sessionRoot, manifest: manifest, uid: getuid()
        )
        #expect(try runShell(command) == 0)
        #expect(try fileIdentity(at: parent) == parentIdentity)
        #expect(try FileManager.default.attributesOfItem(atPath: parent.path)[.posixPermissions] as? Int == 0o700)
    }

    @Test func manifestLogCannotPointOutsideApplicationLogsOrThroughSymlinks() throws {
        let fixture = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let sensitive = fixture.root.appendingPathComponent("user-document.txt")
        try Data("keep".utf8).write(to: sensitive)
        let logs = fixture.root.appendingPathComponent("Home/Library/Logs/AbeSweep")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let valid = logs.appendingPathComponent("AbeSweep-test.log")
        try Data("log".utf8).write(to: valid)
        #expect(fixture.service.validatedLogURL(valid.path) == valid)
        #expect(fixture.service.validatedLogURL(sensitive.path) == nil)
        let session = CleanupSession(createdAt: Date(), quarantinePath: fixture.sessionRoot.path, items: [], logPath: sensitive.path)
        #expect(try fixture.service.validateRestoreSession(session).logPath == nil)
        try FileManager.default.removeItem(at: valid)
        try FileManager.default.createSymbolicLink(at: valid, withDestinationURL: sensitive)
        #expect(fixture.service.validatedLogURL(valid.path) == nil)
        #expect(try String(contentsOf: sensitive, encoding: .utf8) == "keep")
    }

    private func writeFile(_ url: URL, _ content: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    private func testItem(
        _ url: URL, _ category: CleanupCategory, scope: ComponentScope = .adobeProduct
    ) -> CleanupItem {
        CleanupItem(
            path: url.path, category: category, risk: .medium, size: 1,
            reason: "Test", bundleIdentifier: nil, scope: scope
        )
    }

    private func storedURL(_ url: URL, in sessionRoot: URL) -> URL {
        sessionRoot.appendingPathComponent("payload").appendingPathComponent(String(url.path.dropFirst()))
    }

    private func testContext(_ root: URL) -> CleanupRunContext {
        let run = root.appendingPathComponent("run")
        return CleanupRunContext(
            directory: run, statusURL: run.appendingPathComponent("status.json"),
            cancelURL: run.appendingPathComponent("cancel"), logURL: root.appendingPathComponent("run.log")
        )
    }

    private func runShell(_ command: String) throws -> Int32 {
        try #require(geteuid() != 0)
        let local = command.replacingOccurrences(of: "/usr/bin/codesign", with: "/usr/bin/false")
        for forbidden in ["/bin/launchctl", "/usr/bin/osascript", "/usr/bin/killall", "/usr/bin/dscacheutil"] {
            try #require(!local.contains(forbidden))
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", local]
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func prepareQuarantineLayout(
        destination: URL,
        manifest: URL,
        context: CleanupRunContext? = nil,
        needsHostsDirectory: Bool = false
    ) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: destination.appendingPathComponent("payload", isDirectory: true),
            withIntermediateDirectories: true
        )
        if needsHostsDirectory {
            try fileManager.createDirectory(
                at: destination.appendingPathComponent("hosts", isDirectory: true),
                withIntermediateDirectories: false
            )
        }
        if !fileManager.fileExists(atPath: manifest.path) {
            try fileManager.createDirectory(
                at: manifest.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("{}".utf8).write(to: manifest)
        }
        try fileManager.copyItem(
            at: manifest,
            to: destination.appendingPathComponent("manifest.json")
        )
        if let context {
            try fileManager.createDirectory(at: context.directory, withIntermediateDirectories: true)
            try Data().write(to: context.logURL)
        }
    }

    private func makeLaunchServiceFixture(teamIdentifier: String) throws -> (
        root: URL,
        plist: URL,
        executable: URL,
        sessionRoot: URL,
        manifest: URL,
        service: CleanupService
    ) {
        let fileManager = FileManager.default
        let root = try makeTestFixtureRoot("LaunchService")
        let home = root.appendingPathComponent("Home")
        let systemLibrary = root.appendingPathComponent("Library")
        let plist = systemLibrary.appendingPathComponent("LaunchDaemons/com.adobe.ccxprocess.plist")
        let executable = systemLibrary.appendingPathComponent("Application Support/Adobe/CCXProcess")
        let quarantineBase = root.appendingPathComponent("Quarantine")
        let sessionRoot = quarantineBase.appendingPathComponent("session")
        let manifest = root.appendingPathComponent("manifest.json")
        try fileManager.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("executable".utf8).write(to: executable)
        let plistObject: [String: Any] = [
            "Label": "com.adobe.ccxprocess",
            "Program": executable.path,
            "ProgramArguments": [executable.path, "--background"]
        ]
        try PropertyListSerialization.data(
            fromPropertyList: plistObject,
            format: .xml,
            options: 0
        ).write(to: plist)
        try prepareQuarantineLayout(destination: sessionRoot, manifest: manifest)
        let service = CleanupService(
            home: home,
            systemLibrary: systemLibrary,
            applicationRoots: [root.appendingPathComponent("Applications")],
            quarantineBaseURLs: [quarantineBase],
            trustedOwner: getuid(),
            teamIdentifierProvider: { path in
                path.hasSuffix(executable.path) ? teamIdentifier : nil
            }
        )
        return (root, plist, executable, sessionRoot, manifest, service)
    }

    private func fileIdentity(at url: URL) throws -> FileIdentity {
        var information = stat()
        let result = url.path.withCString { Darwin.lstat($0, &information) }
        guard result == 0 else { throw CleanupError.sourceChanged(url.path) }
        return FileIdentity(device: UInt64(information.st_dev), inode: UInt64(information.st_ino))
    }

    private func makeManifestFixture() throws -> (
        root: URL,
        systemLibrary: URL,
        sessionRoot: URL,
        service: CleanupService
    ) {
        let fileManager = FileManager.default
        let root = try makeTestFixtureRoot("Manifest")
        let home = root.appendingPathComponent("Home")
        let systemLibrary = root.appendingPathComponent("Library")
        let quarantineBase = root.appendingPathComponent("Quarantine")
        let sessionRoot = quarantineBase.appendingPathComponent("session")
        try fileManager.createDirectory(
            at: sessionRoot.appendingPathComponent("payload"),
            withIntermediateDirectories: true
        )
        return (
            root,
            systemLibrary,
            sessionRoot,
            CleanupService(
                home: home,
                systemLibrary: systemLibrary,
                applicationRoots: [root.appendingPathComponent("Applications")],
                quarantineBaseURLs: [quarantineBase]
            )
        )
    }

    private func manifestSession(root: URL, item: CleanupItem) -> CleanupSession {
        CleanupSession(
            createdAt: Date(),
            quarantinePath: root.path,
            items: [item],
            logPath: nil
        )
    }
}

// Regression fixtures for Audit 2.0. All file mutations stay below TestFixtures.
extension CleanupServiceTests {
    private func audit2RunDataCommand(_ command: String) throws -> Int32 {
        try #require(geteuid() != 0)
        let local = command.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            if line.hasPrefix("assert_hosts_hash()") { return "assert_hosts_hash() { return 91; }" }
            if line.hasPrefix("assert_adobe_signed()") { return "assert_adobe_signed() { return 92; }" }
            return String(line)
        }.joined(separator: "\n")
        for prohibited in ["/etc/hosts", "launchctl", "codesign", "osascript", "killall", "dscacheutil", "/private/var/tmp"] {
            try #require(!local.contains(prohibited))
        }
        try #require(local.contains("/Output/verification/TestFixtures/"))
        return try runShell(local)
    }

    private func audit2SaveSession(_ session: CleanupSession, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(session).write(to: url)
    }

    @Test func Audit2ProbeUntrustedDaemonExecutableStaysWithItsPlist() throws {
        let f = try makeLaunchServiceFixture(teamIdentifier: CodeSigningIdentity.adobeTeamIdentifier)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let manager = FileManager.default
        let items = try f.service.validateItemsForQuarantine([
            testItem(f.plist, .service, scope: .creativeCloudInfrastructure),
            testItem(f.executable, .sharedComponent, scope: .creativeCloudInfrastructure)
        ])
        for original in [f.plist, f.executable] {
            let stored = storedURL(original, in: f.sessionRoot)
            try manager.createDirectory(at: stored.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.moveItem(at: original, to: stored)
        }
        let session = CleanupSession(createdAt: Date(), quarantinePath: f.sessionRoot.path, items: items, logPath: nil)
        let baseline = try f.service.restorePlan(for: session)
        try #require(baseline.skipped.isEmpty && baseline.session.items.count == 2)
        let storedProgram = storedURL(f.executable, in: f.sessionRoot)
        try manager.setAttributes([.posixPermissions: 0o666], ofItemAtPath: storedProgram.path)
        let plan = try f.service.restorePlan(for: session)
        let plistSkipped = plan.skipped.contains { $0.path == f.plist.path }
        let programIncluded = plan.session.items.contains { $0.path == f.executable.path }
        print("Audit2Probe daemon: baseline=\(baseline.session.items.count), mode=0666, plistSkipped=\(plistSkipped), programIncluded=\(programIncluded)")
        try #require(plistSkipped)
        #expect(!programIncluded, "A daemon executable rejected as writable should not be scheduled as a shared component")
    }

    @Test func Audit2ProbeRecreatedSourceReportsIncompleteRollback() throws {
        let f = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let source = f.systemLibrary.appendingPathComponent("Preferences/com.adobe.sample.plist")
        try writeFile(source, "original")
        let items = try f.service.validateItemsForQuarantine([testItem(source, .settings)])
        let manifest = f.root.appendingPathComponent("source.json")
        try audit2SaveSession(
            CleanupSession(createdAt: Date(), quarantinePath: f.sessionRoot.path, items: items, logPath: nil),
            to: manifest
        )
        try prepareQuarantineLayout(destination: f.sessionRoot, manifest: manifest)
        let command = try f.service.buildQuarantineCommand(
            items: items, destination: f.sessionRoot, manifest: manifest, uid: getuid()
        )
        // A second writer recreates a preference just after the real mv succeeds.
        // This deterministic test hook writes only the absent synthetic source.
        let checkpoint = #"[ ! -e "$1" ] && [ ! -L "$1" ] || return 1; assert_identity "$2" "$3""#
        try #require(command.components(separatedBy: checkpoint).count == 2)
        let hook = "if [ \"$1\" = \(f.service.shellQuote(source.path)) ] && [ ! -e \"$1\" ]; then /usr/bin/printf '%s' newer > \"$1\"; fi; "
        let instrumented = command.replacingOccurrences(of: checkpoint, with: hook + checkpoint)
        let status = try audit2RunDataCommand(instrumented)
        let origin = (try? String(contentsOf: source, encoding: .utf8)) == "newer"
        let payload = (try? String(contentsOf: storedURL(source, in: f.sessionRoot), encoding: .utf8)) == "original"
        print("Audit2Probe move: command=\(status), newerAtSource=\(origin), originalInPayload=\(payload)")
        try #require(origin && payload)
        #expect(status == 52, "An incomplete rollback must be reported to the user")
    }

    @Test func Audit2ProbeUntrustedHostsBackupAndEditedManifestAreRejected() throws {
        try #require(geteuid() != 0)
        let f = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let original = try #require(HostsFileService().plan(content: "127.0.0.1 localhost\n0.0.0.0 activate.adobe.com\n"))
        let backup = f.sessionRoot.appendingPathComponent("hosts/original")
        let manifest = f.sessionRoot.appendingPathComponent("manifest.json")
        try writeFile(backup, original.originalContent)
        let initial = CleanupSession(
            createdAt: Date(), quarantinePath: f.sessionRoot.path, items: [], logPath: nil,
            hostsCleanup: original.record
        )
        try audit2SaveSession(initial, to: manifest)
        let replacement = "# harmless synthetic replacement\n"
        try writeFile(backup, replacement)
        let staleRejected = (try? f.service.buildRestoreCommand(session: initial, uid: getuid())) == nil
        try #require(staleRejected)
        let edited = HostsCleanupRecord(
            originalSHA256: HostsFileService.sha256(replacement),
            cleanedSHA256: original.cleanedSHA256, removedHostnames: original.record.removedHostnames
        )
        try audit2SaveSession(
            CleanupSession(createdAt: initial.createdAt, quarantinePath: f.sessionRoot.path,
                           items: [], logPath: nil, hostsCleanup: edited),
            to: manifest
        )
        let discovered = f.service.discoverQuarantineRecords()
        let planned = try discovered.first.map { try f.service.restorePlan(for: $0.session) }
        // No shell execution, no process launch and no read of the actual hosts file.
        let accepted = planned.map {
            (try? f.service.buildRestoreCommand(session: $0.session, uid: getuid())) != nil
        } ?? false
        print("Audit2Probe hosts: staleHashRejected=\(staleRejected), records=\(discovered.count), editedHashAccepted=\(accepted), commandExecuted=false")
        #expect(!accepted, "A writable backup and its writable digest must not authorize system restoration")
    }

    @Test func Audit2ProbePrivilegedScriptNeverOpensUserReportingFiles() throws {
        let f = try makeManifestFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let context = testContext(f.root)
        let manifest = f.root.appendingPathComponent("source.json")
        try prepareQuarantineLayout(destination: f.sessionRoot, manifest: manifest, context: context)
        let command = try f.service.buildQuarantineCommand(
            items: [], destination: f.sessionRoot, manifest: manifest, uid: getuid(), context: context
        )
        let opensLog = command.contains(context.logURL.path)
        let opensStatus = command.contains(context.statusURL.path)
        let publicTemporaryFile = command.contains("/private/var/tmp/abesweep-status")
        #expect(!opensLog && !opensStatus && !publicTemporaryFile)
    }

    @Test func Audit2ProbeUntrustedDaemonBundleStaysWithItsPlist() throws {
        let f = try makeLaunchServiceFixture(teamIdentifier: CodeSigningIdentity.adobeTeamIdentifier)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let folder = f.executable
        let child = folder.appendingPathComponent("Contents/MacOS/agent")
        let manager = FileManager.default
        try manager.removeItem(at: folder)
        try writeFile(child, "agent")
        try PropertyListSerialization.data(
            fromPropertyList: ["Label": "com.adobe.ccxprocess", "Program": child.path],
            format: .xml, options: 0
        ).write(to: f.plist)
        let service = CleanupService(
            home: f.root.appendingPathComponent("Home"), systemLibrary: f.root.appendingPathComponent("Library"),
            quarantineBaseURLs: [f.sessionRoot.deletingLastPathComponent()], trustedOwner: getuid(),
            teamIdentifierProvider: { _ in CodeSigningIdentity.adobeTeamIdentifier }
        )
        let items = try service.validateItemsForQuarantine([
            testItem(f.plist, .service, scope: .creativeCloudInfrastructure),
            testItem(folder, .sharedComponent, scope: .creativeCloudInfrastructure)
        ])
        for original in [f.plist, folder] {
            let stored = storedURL(original, in: f.sessionRoot)
            try manager.createDirectory(at: stored.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.moveItem(at: original, to: stored)
        }
        let session = CleanupSession(createdAt: Date(), quarantinePath: f.sessionRoot.path, items: items, logPath: nil)
        try #require(try service.restorePlan(for: session).session.items.count == 2)
        try manager.setAttributes([.posixPermissions: 0o775], ofItemAtPath: storedURL(folder, in: f.sessionRoot).path)
        let plan = try service.restorePlan(for: session)
        #expect(plan.session.items.isEmpty && plan.skipped.count == 2)
    }
}
