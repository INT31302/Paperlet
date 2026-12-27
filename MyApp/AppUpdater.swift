#if os(macOS)
import AppKit
import CryptoKit
import Foundation
import Observation
import SwiftUI

struct SemanticVersion: Comparable, Sendable, Equatable {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: [String]

    init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
        let withoutBuild = stripped.split(separator: "+", maxSplits: 1).first.map(String.init) ?? stripped
        let parts = withoutBuild.split(separator: "-", maxSplits: 1).map(String.init)
        let core = parts[0].split(separator: ".").compactMap { Int($0) }
        guard !core.isEmpty, core.count <= 3 else { return nil }
        self.major = core[0]
        self.minor = core.count > 1 ? core[1] : 0
        self.patch = core.count > 2 ? core[2] : 0
        self.prerelease = parts.count > 1 ? parts[1].split(separator: ".").map(String.init) : []
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }
        for (l, r) in zip(lhs.prerelease, rhs.prerelease) {
            if l == r { continue }
            if let li = Int(l), let ri = Int(r) { return li < ri }
            return l < r
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

struct OTAReleaseInfo: Sendable, Equatable {
    let tagName: String
    let version: String
    let title: String
    let notes: String
    let htmlURL: URL
    let dmgName: String?
    let dmgDownloadURL: URL?
    let sha256DownloadURL: URL?
}

@MainActor
@Observable
final class AppUpdater {
    enum State: Equatable {
        case idle
        case checking
        case upToDate(Date)
        case available(OTAReleaseInfo)
        case downloading(OTAReleaseInfo, Double)
        case installing(OTAReleaseInfo, String)
        case openedDMG(OTAReleaseInfo, URL)
        case error(String)
    }

    static let shared = AppUpdater()

    let repository = "INT31302/Paperlet"
    let appName = "Paperlet"

    private let autoCheckKey = "ota.autoCheckEnabled"
    private let lastCheckedKey = "ota.lastCheckedAt"
    private let checkInterval: TimeInterval = 12 * 60 * 60

    var state: State = .idle
    var autoCheckEnabled: Bool {
        didSet { UserDefaults.standard.set(autoCheckEnabled, forKey: autoCheckKey) }
    }

    private var activeTask: Task<Void, Never>?
    private var shouldPresentAlertOnCompletion = false

    var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.3.0"
    }

    var currentBuild: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
    }

    var displayVersion: String {
        "v\(currentVersion)"
    }

    var shortVersionLabel: String {
        "v\(currentVersion)"
    }

    var availableRelease: OTAReleaseInfo? {
        switch state {
        case .available(let info), .downloading(let info, _), .installing(let info, _), .openedDMG(let info, _):
            return info
        default:
            return nil
        }
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .installing:
            return true
        default:
            return false
        }
    }

    var releasesPageURL: URL {
        URL(string: "https://github.com/\(repository)/releases")!
    }

    private init() {
        if UserDefaults.standard.object(forKey: autoCheckKey) == nil {
            UserDefaults.standard.set(true, forKey: autoCheckKey)
        }
        self.autoCheckEnabled = UserDefaults.standard.bool(forKey: autoCheckKey)
    }

    func checkForUpdatesIfNeeded() {
        guard autoCheckEnabled else { return }
        if let last = UserDefaults.standard.object(forKey: lastCheckedKey) as? Date,
           Date().timeIntervalSince(last) < checkInterval {
            return
        }
        checkForUpdates(userInitiated: false)
    }

    func presentUpdateCheckPopup() {
        switch state {
        case .available(let release):
            presentAvailableReleaseAlert(release)
        case .downloading(let release, let progress):
            presentInfoAlert(
                title: "Paperlet \(release.tagName) 다운로드 중",
                message: "업데이트 파일을 다운로드하고 있습니다. (\(Int(progress * 100))%)"
            )
        case .installing(let release, let status):
            presentInfoAlert(
                title: "Paperlet \(release.tagName) 설치 준비 중",
                message: status
            )
        case .openedDMG(let release, _):
            presentInfoAlert(
                title: "Paperlet \(release.tagName) 설치 파일 열림",
                message: "열린 DMG 창에서 Paperlet.app을 Applications 폴더로 드래그해 업데이트를 완료하세요."
            )
        case .checking:
            shouldPresentAlertOnCompletion = true
        case .idle, .upToDate, .error:
            checkForUpdates(userInitiated: true, presentAlert: true)
        }
    }

    func checkForUpdates(userInitiated: Bool = true, presentAlert: Bool = false) {
        if isBusy {
            if presentAlert {
                shouldPresentAlertOnCompletion = true
            }
            return
        }
        activeTask?.cancel()
        shouldPresentAlertOnCompletion = presentAlert
        if userInitiated {
            state = .checking
        }
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let release = try await self.fetchLatestRelease()
                UserDefaults.standard.set(Date(), forKey: self.lastCheckedKey)
                let current = SemanticVersion(self.currentVersion)
                let latest = SemanticVersion(release.version)
                let showAlert = self.shouldPresentAlertOnCompletion
                self.shouldPresentAlertOnCompletion = false

                if let current, let latest, latest > current {
                    self.state = .available(release)
                    if showAlert {
                        self.presentAvailableReleaseAlert(release)
                    }
                } else if userInitiated {
                    self.state = .upToDate(Date())
                    if showAlert {
                        self.presentInfoAlert(
                            title: "최신 버전을 사용 중입니다",
                            message: "Paperlet \(self.displayVersion)이(가) 현재 최신 버전입니다."
                        )
                    }
                }
            } catch is CancellationError {
                self.shouldPresentAlertOnCompletion = false
                if userInitiated { self.state = .idle }
            } catch {
                let showAlert = self.shouldPresentAlertOnCompletion
                self.shouldPresentAlertOnCompletion = false
                if userInitiated {
                    self.state = .error(error.localizedDescription)
                    if showAlert {
                        self.presentErrorAlert(error.localizedDescription)
                    }
                }
            }
        }
    }

    func downloadAndInstall(_ release: OTAReleaseInfo) {
        guard !isBusy else { return }
        guard let dmgURL = release.dmgDownloadURL, let dmgName = release.dmgName else {
            NSWorkspace.shared.open(release.htmlURL)
            return
        }

        activeTask?.cancel()
        state = .downloading(release, 0)
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let updaterRef = self
                let downloadedDMG = try await self.downloadFile(from: dmgURL, fileName: dmgName) { progress in
                    Task { @MainActor in
                        updaterRef.state = .downloading(release, progress)
                    }
                }

                if let shaURL = release.sha256DownloadURL {
                    self.state = .installing(release, "SHA-256 무결성 검증 중…")
                    try await self.verifyChecksum(dmgFile: downloadedDMG, sha256URL: shaURL)
                }

                self.state = .installing(release, "업데이트 패키지 준비 중…")
                let expectedBundleID = Bundle.main.bundleIdentifier
                let currentBundleURL = Bundle.main.bundleURL
                let appName = self.appName

                let result = try await Task.detached(priority: .userInitiated) {
                    try Self.prepareInstallation(
                        dmgFile: downloadedDMG,
                        expectedAppName: appName,
                        expectedBundleID: expectedBundleID,
                        currentBundleURL: currentBundleURL
                    )
                }.value

                switch result {
                case .stagedForSwap(let swapScriptURL):
                    self.state = .installing(release, "앱을 교체하고 다시 시작하는 중…")
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/bin/sh")
                    proc.arguments = [swapScriptURL.path]
                    try proc.run()
                    try? await Task.sleep(for: .milliseconds(250))
                    NSApp.terminate(nil)

                case .openDMGManually(let dmgFile):
                    NSWorkspace.shared.open(dmgFile)
                    self.state = .openedDMG(release, dmgFile)
                    self.presentInfoAlert(
                        title: "Paperlet \(release.tagName) DMG를 열었습니다",
                        message: "Paperlet.app을 Applications 폴더로 드래그해 업데이트를 완료하세요."
                    )
                }
            } catch is CancellationError {
                self.state = .available(release)
            } catch {
                self.state = .error(error.localizedDescription)
                self.presentErrorAlert(error.localizedDescription)
            }
        }
    }

    private func presentInfoAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.icon = NSApp.applicationIconImage
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "확인")
        alert.runModal()
    }

    private func presentErrorAlert(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.icon = NSApp.applicationIconImage
        alert.messageText = "업데이트를 확인하지 못했습니다"
        alert.informativeText = message
        alert.addButton(withTitle: "확인")
        alert.addButton(withTitle: "릴리즈 페이지 열기")
        if alert.runModal() == .alertSecondButtonReturn {
            openReleasesPage()
        }
    }

    private func presentAvailableReleaseAlert(_ release: OTAReleaseInfo) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.icon = NSApp.applicationIconImage
        alert.messageText = "새 버전 \(release.tagName)을(를) 사용할 수 있습니다"

        var info = "현재 버전은 \(displayVersion)입니다.\n지금 다운로드하고 설치한 뒤 Paperlet을 자동으로 재시작할까요?"
        let trimmedNotes = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNotes.isEmpty {
            let previewLines = trimmedNotes.components(separatedBy: .newlines).prefix(8).joined(separator: "\n")
            info += "\n\n\(previewLines)"
        }
        alert.informativeText = info
        alert.addButton(withTitle: "지금 설치 및 재시작")
        alert.addButton(withTitle: "나중에")
        alert.addButton(withTitle: "릴리즈 노트")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            downloadAndInstall(release)
        case .alertThirdButtonReturn:
            NSWorkspace.shared.open(release.htmlURL)
        default:
            break
        }
    }

    func openReleasesPage() {
        NSWorkspace.shared.open(availableRelease?.htmlURL ?? releasesPageURL)
    }

    // MARK: - Networking

    private struct GitHubReleaseDTO: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: URL
            let url: URL
            let size: Int

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
                case url
                case size
            }
        }

        let tagName: String
        let name: String?
        let body: String?
        let htmlURL: URL
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case htmlURL = "html_url"
            case assets
        }
    }

    private func makeRequest(url: URL, accept: String) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("\(appName)/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func fetchLatestRelease() async throws -> OTAReleaseInfo {
        guard let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest") else {
            throw OTAError.invalidURL
        }
        let request = makeRequest(url: url, accept: "application/vnd.github+json")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OTAError.network("서버 응답을 읽을 수 없습니다.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw OTAError.network("업데이트 서버 오류 (HTTP \(http.statusCode))")
        }

        let dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
        let dmgAsset = dto.assets.first { $0.name.lowercased().hasSuffix(".dmg") }
        let shaAsset = dto.assets.first { $0.name.lowercased().hasSuffix(".dmg.sha256") }
        let version = dto.tagName.hasPrefix("v") ? String(dto.tagName.dropFirst()) : dto.tagName

        return OTAReleaseInfo(
            tagName: dto.tagName,
            version: version,
            title: dto.name ?? dto.tagName,
            notes: dto.body ?? "",
            htmlURL: dto.htmlURL,
            dmgName: dmgAsset?.name,
            dmgDownloadURL: dmgAsset?.browserDownloadURL,
            sha256DownloadURL: shaAsset?.browserDownloadURL
        )
    }

    private func downloadFile(
        from url: URL,
        fileName: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let request = makeRequest(url: url, accept: "application/octet-stream")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw OTAError.network("업데이트 파일 다운로드에 실패했습니다.")
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ota-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let destination = tempDir.appendingPathComponent(fileName)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        let expectedLength = http.expectedContentLength
        var received: Int64 = 0
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)
        var lastReported: Double = -1

        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 64 * 1024 {
                try handle.write(contentsOf: buffer)
                received += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if expectedLength > 0 {
                    let progress = min(1.0, Double(received) / Double(expectedLength))
                    if progress - lastReported >= 0.02 {
                        lastReported = progress
                        onProgress(progress)
                    }
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
        }
        onProgress(1.0)
        return destination
    }

    private func verifyChecksum(dmgFile: URL, sha256URL: URL) async throws {
        let request = makeRequest(url: sha256URL, accept: "application/octet-stream")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8),
              let expected = text.split(whereSeparator: { $0.isWhitespace }).first.map({ String($0).lowercased() }),
              expected.count == 64 else {
            throw OTAError.checksum("체크섬 정보를 확인할 수 없습니다.")
        }

        let computed = try await Task.detached(priority: .userInitiated) {
            let fileData = try Data(contentsOf: dmgFile, options: .mappedIfSafe)
            let digest = SHA256.hash(data: fileData)
            return digest.map { String(format: "%02x", $0) }.joined()
        }.value

        guard computed == expected else {
            try? FileManager.default.removeItem(at: dmgFile)
            throw OTAError.checksum("다운로드된 DMG 체크섬이 일치하지 않습니다.")
        }
    }

    // MARK: - Installation Helpers

    private enum InstallPreparationResult: Sendable {
        case stagedForSwap(URL)
        case openDMGManually(URL)
    }

    private nonisolated static func prepareInstallation(
        dmgFile: URL,
        expectedAppName: String,
        expectedBundleID: String?,
        currentBundleURL: URL
    ) throws -> InstallPreparationResult {
        guard isReplaceableInstallLocation(currentBundleURL) else {
            return .openDMGManually(dmgFile)
        }

        let attachResult = try runProcess(
            "/usr/bin/hdiutil",
            arguments: ["attach", "-nobrowse", "-readonly", "-plist", dmgFile.path]
        )
        guard attachResult.status == 0 else {
            return .openDMGManually(dmgFile)
        }

        guard let plist = try? PropertyListSerialization.propertyList(from: attachResult.stdout, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPointPath = entities.compactMap({ $0["mount-point"] as? String }).first else {
            return .openDMGManually(dmgFile)
        }

        defer {
            _ = try? runProcess("/usr/bin/hdiutil", arguments: ["detach", "-force", mountPointPath])
        }

        let mountURL = URL(fileURLWithPath: mountPointPath, isDirectory: true)
        let contents = (try? FileManager.default.contentsOfDirectory(at: mountURL, includingPropertiesForKeys: nil)) ?? []
        let mountedApp = contents.first { $0.lastPathComponent == "\(expectedAppName).app" }
            ?? contents.first { $0.pathExtension == "app" }

        guard let sourceApp = mountedApp else {
            throw OTAError.install("DMG 안에서 앱 번들을 찾지 못했습니다.")
        }

        if let expectedBundleID,
           let newBundleID = Bundle(url: sourceApp)?.bundleIdentifier,
           newBundleID != expectedBundleID {
            throw OTAError.install("업데이트 앱의 번들 식별자가 일치하지 않습니다.")
        }

        let verifyResult = try runProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", sourceApp.path])
        guard verifyResult.status == 0 else {
            throw OTAError.install("새 앱 번들의 코드 서명 검증에 실패했습니다.")
        }

        let stageDir = FileManager.default.temporaryDirectory.appendingPathComponent("ota-stage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let stagedApp = stageDir.appendingPathComponent(currentBundleURL.lastPathComponent)

        let dittoResult = try runProcess("/usr/bin/ditto", arguments: [sourceApp.path, stagedApp.path])
        guard dittoResult.status == 0 else {
            throw OTAError.install("새 앱 번들을 준비하는 중 오류가 발생했습니다.")
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        let scriptURL = stageDir.appendingPathComponent("apply-update.sh")
        let targetPath = shellQuoted(currentBundleURL.path)
        let stagedPath = shellQuoted(stagedApp.path)
        let stageDirPath = shellQuoted(stageDir.path)
        let dmgDirPath = shellQuoted(dmgFile.deletingLastPathComponent().path)
        let backupPath = shellQuoted(currentBundleURL.path + ".ota-backup")

        let script = """
        #!/bin/sh
        set -eu
        PID=\(pid)
        TARGET=\(targetPath)
        STAGED=\(stagedPath)
        BACKUP=\(backupPath)
        STAGE_DIR=\(stageDirPath)
        DMG_DIR=\(dmgDirPath)

        i=0
        while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 60 ]; do
          sleep 0.25
          i=$((i + 1))
        done

        rm -rf "$BACKUP"
        if [ -d "$TARGET" ]; then
          mv "$TARGET" "$BACKUP"
        fi

        if mv "$STAGED" "$TARGET"; then
          /usr/bin/xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
          rm -rf "$BACKUP" "$STAGE_DIR" "$DMG_DIR"
          /usr/bin/open -n "$TARGET"
        else
          if [ -d "$BACKUP" ]; then
            mv "$BACKUP" "$TARGET" || true
          fi
          rm -rf "$STAGE_DIR" "$DMG_DIR"
          exit 1
        fi
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        return .stagedForSwap(scriptURL)
    }

    private nonisolated static func isReplaceableInstallLocation(_ bundleURL: URL) -> Bool {
        let path = bundleURL.path
        guard bundleURL.pathExtension == "app" else { return false }
        if path.hasPrefix("/Volumes/") || path.contains("/DerivedData/") || path.contains("/.build/") || path.contains("/AppTranslocation/") {
            return false
        }
        let parent = bundleURL.deletingLastPathComponent().path
        return FileManager.default.isWritableFile(atPath: parent)
    }

    private nonisolated static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private nonisolated static func runProcess(_ executable: String, arguments: [String]) throws -> (status: Int32, stdout: Data, stderr: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        let stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
        let stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, stdout, stderr)
    }
}

private enum OTAError: LocalizedError {
    case invalidURL
    case network(String)
    case checksum(String)
    case install(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: "업데이트 URL이 올바르지 않습니다."
        case .network(let msg), .checksum(let msg), .install(let msg): msg
        }
    }
}

struct PaperletSettingsView: View {
    @Environment(NoteStore.self) private var store
    @Bindable var updater = AppUpdater.shared
    @Bindable var mcpServer = PaperletMCPServer.shared
    @State private var portInput: String = String(PaperletMCPServer.shared.port)
    @State private var portError: String?
    @State private var copiedLabel: String?

    var body: some View {
        Form {
            Section("보안 및 저장소") {
                LabeledContent("메모 암호화") {
                    HStack(spacing: 6) {
                        Image(systemName: store.isStorageLocked ? "exclamationmark.lock.fill" : "lock.shield.fill")
                            .foregroundStyle(store.isStorageLocked ? .red : .green)
                        Text(store.isStorageLocked ? "키체인 잠김" : (store.isEncryptedStorageActive ? "AES-256-GCM 활성" : "미암호화"))
                            .foregroundStyle(store.isStorageLocked ? .red : .secondary)
                    }
                }
                LabeledContent("키 보관 위치", value: "macOS 키체인 (이 기기 전용)")
                if store.isStorageLocked {
                    Button("키체인 다시 불러오기") {
                        store.reload()
                    }
                }
                Text("모든 메모는 AES-256-GCM으로 자동 암호화되어 저장되며, 암호화 키는 macOS 키체인에 안전하게 보관됩니다. 앱 업데이트 후 키체인 접근 팝업이 표시되면 '항상 허용'을 선택하세요.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("MCP 서버 (로컬 HTTP)") {
                Toggle("Paperlet 실행 중 MCP 서버 켜기", isOn: $mcpServer.isEnabled)

                LabeledContent("상태") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(mcpStatusColor)
                            .frame(width: 8, height: 8)
                        Text(mcpServer.statusLabel)
                            .foregroundStyle(mcpStatusTextColor)
                    }
                }

                HStack(spacing: 8) {
                    Text("포트")
                    Spacer()
                    TextField("41923", text: $portInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 84)
                        .multilineTextAlignment(.trailing)
                        .onSubmit { applyPort() }
                    Button("적용") { applyPort() }
                        .disabled(portInput.trimmingCharacters(in: .whitespacesAndNewlines) == String(mcpServer.port))
                }

                if let portError {
                    Text(portError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                LabeledContent("엔드포인트") {
                    Text(mcpServer.endpointURLString)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Button("URL 복사") {
                            copyToPasteboard(mcpServer.endpointURLString, label: "URL 복사됨")
                        }
                        Button("JSON 복사") {
                            copyToPasteboard(mcpServer.jsonConfigSnippet, label: "T3 Code / Antigravity JSON 복사됨")
                        }
                        Button("Codex 명령 복사") {
                            copyToPasteboard(mcpServer.codexCommandSnippet, label: "Codex CLI 명령 복사됨")
                        }
                        Button("TOML 복사") {
                            copyToPasteboard(mcpServer.codexTomlSnippet, label: "Codex TOML 복사됨")
                        }
                    }
                    .controlSize(.small)

                    if let copiedLabel {
                        Label(copiedLabel, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }

                    Text("T3 Code, Codex, Antigravity에서 위 Streamable HTTP URL로 연결하면 Paperlet이 켜져 있는 동안 메모 조회·검색·작성·수정·체크리스트 토글·바탕화면 창 제어를 바로 사용할 수 있습니다. (127.0.0.1 로컬 전용)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("소프트웨어 업데이트") {
                LabeledContent("현재 버전", value: updater.displayVersion)
                Toggle("자동으로 업데이트 확인", isOn: $updater.autoCheckEnabled)

                HStack {
                    Button("업데이트 확인…") {
                        updater.presentUpdateCheckPopup()
                    }
                    .disabled(updater.isBusy)

                    Spacer()

                    Button("릴리즈 노트") {
                        updater.openReleasesPage()
                    }
                    .buttonStyle(.link)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .padding(.vertical, 8)
        .onAppear {
            portInput = String(mcpServer.port)
        }
    }

    private var mcpStatusColor: Color {
        switch mcpServer.state {
        case .running: .green
        case .starting: .orange
        case .error: .red
        case .stopped: .secondary.opacity(0.5)
        }
    }

    private var mcpStatusTextColor: Color {
        if case .error = mcpServer.state { return .red }
        return .secondary
    }

    private func applyPort() {
        let trimmed = portInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Int(trimmed), (1024...65535).contains(parsed) else {
            portError = "포트는 1024~65535 사이의 숫자로 입력해 주세요."
            return
        }
        portError = nil
        mcpServer.port = UInt16(parsed)
    }

    private func copyToPasteboard(_ value: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copiedLabel = label
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if copiedLabel == label {
                copiedLabel = nil
            }
        }
    }
}
#endif
