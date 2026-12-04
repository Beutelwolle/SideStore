import SideSign
import SwiftUI
import UniformTypeIdentifiers

struct WatchSigningView: View {
    @State private var watchID = ""
    @State private var companionID = ""
    @State private var isImporting = false
    @State private var isSigning = false
    @State private var errorMessage: String?
    @State private var export: URL?
    @State private var isSharing = false

    var body: some View {
        Form {
            Section("Registered Apple Watch") {
                TextField("Watch UDID", text: $watchID)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                Text("Register the watch under Developer Services → Devices first.")
                    .font(.footnote)
            }
            Section("Watch companion") {
                TextField("Installed iPhone app bundle ID (optional)", text: $companionID)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                Text("Enter the iPhone app’s signed bundle ID if its signer changed it.")
                    .font(.footnote)
            }
            Section("Sign only") {
                if isSigning {
                    ProgressView("Signing watch app…")
                } else {
                    SwiftUI.Button("Choose IPA") { isImporting = true }
                        .disabled(watchID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if export != nil {
                    SwiftUI.Button("Share signed watch IPA") { isSharing = true }
                }
                Text("Exports the signed watch bundle for a separate installation tool. This screen does not install or refresh apps.")
                    .font(.footnote)
            }
        }
        .navigationTitle("Watch signing (test)")
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .archive]) { result in
            do {
                sign(try result.get())
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        .sheet(isPresented: $isSharing) {
            if let export { ActivityViewController(items: [export]) }
        }
        .alert("Watch signing", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            SwiftUI.Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func sign(_ ipa: URL) {
        guard !isSigning else { return }
        isSigning = true
        let udid = watchID.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = companionID.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            defer { isSigning = false }
            do {
                let newExport = try await WatchSigning.sign(ipa, watchID: udid, companionID: host)
                if let export { try? FileManager.default.removeItem(at: export.deletingLastPathComponent()) }
                export = newExport
                isSharing = true
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private enum WatchSigning {
    enum Failure: LocalizedError {
        case invalidArchive, missingWatchApp, unsupportedWatchApp, invalidBundleID
        case watchNotRegistered, profileMismatch, missingCertificate

        var errorDescription: String? {
            switch self {
            case .invalidArchive: return "The selected file is not a supported IPA archive."
            case .missingWatchApp: return "The IPA must contain exactly one watchOS device app."
            case .unsupportedWatchApp: return "This test supports watch apps with no app extensions."
            case .invalidBundleID: return "The app or companion bundle identifier is invalid."
            case .watchNotRegistered: return "The Watch UDID is not registered with your current development team."
            case .profileMismatch: return "Apple did not return a valid development profile containing the selected watch."
            case .missingCertificate: return "SideStore has no local signing certificate that matches the watch profile."
            }
        }
    }

    static func sign(_ ipa: URL, watchID: String, companionID: String) async throws -> URL {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        var keepExport = false
        defer { if !keepExport { try? fm.removeItem(at: work) } }

        let staging = work.appendingPathComponent("Staging", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        let input = staging.appendingPathComponent("Input.ipa")
        let accessed = ipa.startAccessingSecurityScopedResource()
        do {
            defer { if accessed { ipa.stopAccessingSecurityScopedResource() } }
            try fm.copyItem(at: ipa, to: input)
        }
        try validateArchive(input)
        let host = try fm.unzipAppBundle(at: input, toDirectory: staging)
        let bundle = try findWatchApp(in: host)
        guard bundle.appExtensions.isEmpty else { throw Failure.unsupportedWatchApp }

        let portal = DeveloperPortalProxy.shared
        let team = try await AuthManager.shared.getAuthenticatedTeam()
        let devices = try await portal.fetchDevices(for: team, types: .appleWatch)
        guard devices.contains(where: {
            $0.type.contains(.appleWatch) && $0.identifier.caseInsensitiveCompare(watchID) == .orderedSame
        }) else { throw Failure.watchNotRegistered }

        var plist = try InfoPlistParser(plistURL: bundle.infoPlistURL).rawDictionary
        let oldHost = plist["WKCompanionAppBundleIdentifier"] as? String
        let identifier: String
        if let oldHost, !oldHost.isEmpty {
            guard bundle.bundleIdentifier.hasPrefix(oldHost + ".") else { throw Failure.invalidBundleID }
            let newHost = companionID.isEmpty ? oldHost : companionID
            guard isBundleID(newHost) else { throw Failure.invalidBundleID }
            identifier = newHost + bundle.bundleIdentifier.dropFirst(oldHost.count)
            plist["WKCompanionAppBundleIdentifier"] = newHost
        } else {
            guard companionID.isEmpty else { throw Failure.invalidBundleID }
            identifier = bundle.bundleIdentifier + "." + team.identifier
        }
        guard isBundleID(identifier) else { throw Failure.invalidBundleID }

        let ids = try await portal.fetchAppIDs(for: team)
        let appID: ALTAppID
        if let existing = ids.first(where: { $0.bundleIdentifier == identifier }) {
            appID = existing
        } else {
            appID = try await portal.addAppID(name: bundle.name + " Watch",
                                             bundleIdentifier: identifier, team: team)
        }
        let profile = try await portal.downloadProvisioningProfile(for: appID, deviceType: .appleWatch, team: team)
        guard profile.bundleIdentifier == identifier,
              profile.teamIdentifier == team.identifier,
              profile.expirationDate > Date(),
              profile.deviceIDs.contains(where: { $0.caseInsensitiveCompare(watchID) == .orderedSame }),
              profile.entitlements["get-task-allow"] as? Bool == true else {
            throw Failure.profileMismatch
        }
        guard let certificate = ProfileManager.shared.getMatchingCertificate(for: profile) else {
            throw Failure.missingCertificate
        }

        plist["CFBundleIdentifier"] = identifier
        try InfoPlistParser(dictionary: plist).write(to: bundle.infoPlistURL)
        let signature = bundle.fileURL.appendingPathComponent("_CodeSignature")
        if fm.fileExists(atPath: signature.path) { try fm.removeItem(at: signature) }
        let signer = ALTSigner(team: team, certificate: certificate)
        try await signer.signApp(at: bundle.fileURL, provisioningProfiles: [profile])

        let archive = try fm.zipAppBundle(at: bundle.fileURL)
        let output = work.appendingPathComponent("Signed-Watch.ipa")
        try fm.moveItem(at: archive, to: output)
        try fm.removeItem(at: staging)
        keepExport = true
        return output
    }

    private static func validateArchive(_ url: URL) throws {
        let reader = try Archive.Reader.open(at: url)
        try reader.goToFirstFile()
        var hasPayload = false
        repeat {
            let path = try reader.currentFilename()
            let parts = path.split(separator: "/")
            let fileType = (reader.currentFileExternalAttributes() >> 16) & 0o170000
            guard !path.hasPrefix("/"), !path.contains("\\"), !parts.contains(".."),
                  !parts.contains("."), fileType == 0 || fileType == 0o100000 || fileType == 0o040000 else {
                throw Failure.invalidArchive
            }
            hasPayload = hasPayload || parts.first == "Payload"
        } while reader.goToNextFile()
        guard hasPayload else { throw Failure.invalidArchive }
    }

    private static func findWatchApp(in host: URL) throws -> ALTApplication {
        let fm = FileManager.default
        var candidates = [host]
        for folder in ["Watch", "PlugIns"] {
            let directory = host.appendingPathComponent(folder, isDirectory: true)
            if fm.fileExists(atPath: directory.path) {
                candidates += try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            }
        }
        let watches = candidates.filter { $0.pathExtension.lowercased() == "app" }
            .compactMap { ALTApplication(fileURL: $0) }
            .filter { ($0.infoPlist["CFBundleSupportedPlatforms"] as? [String])?.contains("WatchOS") == true }
        guard watches.count == 1, let watch = watches.first else { throw Failure.missingWatchApp }
        return watch
    }

    private static func isBundleID(_ value: String) -> Bool {
        value.range(of: #"^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil
    }
}
