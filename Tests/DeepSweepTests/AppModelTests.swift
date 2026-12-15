import Foundation
import Testing
@testable import AbeSweep

struct AppModelTests {
    @Test func skippedItemsDoNotImplyEverythingElseWasRestored() {
        let skipped = item("com.adobe.unverified.plist")
        let result = CleanupRestoreResult(
            restored: [item("com.adobe.restored.plist")],
            skipped: [skipped],
            missing: [item("com.adobe.missing.plist")],
            hosts: .restored
        )
        let message = AppModel.restoreMessage(for: result)
        #expect(message.contains(L10n.text("1 elem visszaállítva.", "1 item restored.")))
        #expect(message.contains(L10n.text("1 elem hiányzik a karanténból.", "1 item missing from quarantine.")))
        #expect(message.contains(skipped.displayName))
        #expect(message.contains(L10n.text("A hosts fájl visszaállítva.", "The hosts file was restored.")))
        #expect(!message.contains(L10n.text("A többi elem visszakerült", "All other items were returned")))
    }

    @Test func noOpRestoreReportsZeroAndAlreadyOriginalHosts() {
        let result = CleanupRestoreResult(restored: [], skipped: [], missing: [], hosts: .alreadyOriginal)
        let message = AppModel.restoreMessage(for: result)
        #expect(message.contains(L10n.text("0 elem visszaállítva.", "0 items restored.")))
        #expect(message.contains(L10n.text(
            "A hosts fájl már az eredeti állapotban volt.",
            "The hosts file was already in its original state."
        )))
        #expect(!message.contains(L10n.text("A hosts fájl visszaállítva.", "The hosts file was restored.")))
    }

    @Test func skippedHostsAndMissingBackupHaveDifferentResults() {
        let skipped = CleanupRestoreResult(restored: [], skipped: [], missing: [], hosts: .skipped)
        let missing = CleanupRestoreResult(restored: [], skipped: [], missing: [], hosts: .missing)
        #expect(AppModel.restoreMessage(for: skipped).contains(L10n.text(
            "A hosts fájl változatlan.",
            "The hosts file was unchanged."
        )))
        #expect(AppModel.restoreMessage(for: missing).contains(L10n.text(
            "A hosts mentése hiányzik a karanténból.",
            "The hosts backup is missing from quarantine."
        )))
    }

    @Test func cleanupConfirmationWarnsAboutEachUnverifiedLaunchJob() throws {
        let items = [item("com.adobe.first.plist"), item("com.adobe.second.plist")]
        let warning = try #require(AppModel.launchJobWarning(for: items, unverified: items))
        for item in items {
            #expect(warning.contains(item.displayName))
        }
        #expect(warning.contains(L10n.text(
            "eltávolítás után is futhatnak",
            "may keep running after removal"
        )))
        #expect(warning.contains(L10n.text(
            "az automatikus visszaállításuk nem garantált",
            "automatic restoration is not guaranteed"
        )))
        #expect(AppModel.launchJobWarning(for: [], unverified: []) == nil)
    }

    @Test func cleanupConfirmationWarnsAboutVerifiedUserLaunchAgent() throws {
        let fileManager = FileManager.default
        let root = try makeTestFixtureRoot("UserLaunchAgentWarning")
        defer { try? fileManager.removeItem(at: root) }
        let home = root.appendingPathComponent("Home")
        let systemLibrary = root.appendingPathComponent("Library")
        let agents = home.appendingPathComponent("Library/LaunchAgents")
        let userJob = item("com.adobe.ccxprocess.plist", directory: agents.path)
        let program = systemLibrary.appendingPathComponent("Application Support/Adobe/CCXProcess")
        try fileManager.createDirectory(at: agents, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: program)
        try PropertyListSerialization.data(
            fromPropertyList: ["Label": "com.adobe.ccxprocess", "Program": program.path],
            format: .xml,
            options: 0
        ).write(to: userJob.url)

        let service = CleanupService(
            home: home, systemLibrary: systemLibrary, applicationRoots: [], systemRoot: root,
            teamIdentifierProvider: { $0 == program.path ? CodeSigningIdentity.adobeTeamIdentifier : nil }
        )
        let pathPolicy = AdobePathPolicy(home: home, systemLibrary: systemLibrary, applicationRoots: [], systemRoot: root)
        let unverified = service.unverifiedLaunchJobs(in: [userJob])
        try #require(unverified.isEmpty)
        let warning = try #require(AppModel.launchJobWarning(for: [userJob], unverified: unverified, pathPolicy: pathPolicy))
        #expect(warning.contains(userJob.displayName))
        #expect(warning.contains(L10n.text("eltávolítás után is futhatnak", "may keep running after removal")))
        #expect(warning.contains(L10n.text("nem töltődnek újra automatikusan", "are not reloaded automatically")))

        let systemJob = item("com.adobe.ccxprocess.system.plist", directory: systemLibrary.appendingPathComponent("LaunchDaemons").path)
        let selection = [userJob, systemJob]
        let combined = try #require(AppModel.launchJobWarning(
            for: selection, unverified: service.unverifiedLaunchJobs(in: selection), pathPolicy: pathPolicy
        ))
        #expect(combined.contains(warning))
        #expect(combined.contains(systemJob.displayName))
        #expect(combined.contains(L10n.text("nem sikerült igazolni", "could not be verified")))
    }

    private func item(_ name: String, directory: String = "/Library/LaunchDaemons") -> CleanupItem {
        CleanupItem(
            path: "\(directory)/\(name)",
            category: .service,
            risk: .medium,
            size: 1,
            reason: "Fixture",
            bundleIdentifier: nil,
            scope: .creativeCloudInfrastructure
        )
    }
}
