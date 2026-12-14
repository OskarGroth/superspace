import AppKit
import Darwin
import Foundation
import Security
import SuperspaceCore

/// Native, zero-Sparkle macOS self-updater for Superspace.
///
/// Security model:
/// 1. Manifest (`updates.json`) fetched over HTTPS with strict host allowlist + redirect validation + 64 KB cap.
/// 2. Ed25519 signature verified against compile-time pinned public key (`AppUpdater.pinnedPublicKeyBase64`),
///    cross-checked against required `SuperspaceUpdaterPublicEDKey` in `Info.plist` when bundled.
/// 3. Monotonic build anti-downgrade (`manifest.build > currentBuild`, failing closed when running build <= 0)
///    + `minMacOS` check + live on-disk target `Info.plist` re-check right before install.
/// 4. Streaming download with strict size cap + SHA-256 verification + ZIP central-directory uncompressed-size
///    & entry-count bounds check (`AppUpdater.inspectZipBounds`) BEFORE extraction.
/// 5. Private `0700` `getuid()`-owned staging dir (verified via `lstat`, zero symlinks), extraction via
///    `/usr/bin/ditto -x -k`, full bundle walk (no escaping/broken symlinks, no hardlinks `st_nlink != 1`,
///    no world-writable files, no special files, bounded total bytes), `Info.plist` identity/version/build
///    verification, Apple TN3127 Developer ID `SecStaticCodeCheckValidityWithErrors`, AND Gatekeeper
///    notarization assessment (`/usr/sbin/spctl --assess --type exec`).
/// 6. Explicit user-triggered restart ONLY (zero silent auto-install / auto-restart), writing an explicit
///    install receipt before spawning the verified staged binary in headless `--apply-staged-update` mode
///    (zero `/bin/sh` trampoline!). The helper stages a same-parent hidden UUID sibling (never touching any
///    user `.previous` backup), re-verifies TN3127 `SecStaticCodeCheckValidity` + Gatekeeper `spctl` + live
///    on-disk target anti-downgrade RIGHT before swapping, executes a single atomic macOS kernel
///    `renamex_np(..., RENAME_SWAP)` syscall (zero window where `Superspace.app` is missing), re-verifies
///    post-swap, never strips quarantine, and performs an atomic `RENAME_SWAP` rollback on any failure.
final class NativeAppUpdater: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, URLSessionTaskDelegate {
    private static let initialCheckDelaySeconds: TimeInterval = 15.0
    private static let periodicCheckIntervalSeconds: TimeInterval = 6.0 * 3600.0
    private static let staleStagingMinAgeSeconds: TimeInterval = 24.0 * 3600.0
    private static let receiptFilename = "last-install-receipt.json"
    private static let swapSiblingPrefix = ".Superspace.update.swap."
    private static let maxRedirects = 6

    /// Headless atomic swap helper invoked via `<staged>/Contents/MacOS/Superspace --apply-staged-update`.
    /// Positional arguments:
    ///   [0] = parent PID to wait for
    ///   [1] = target Superspace.app path
    ///   [2] = verified staged Superspace.app path
    ///   [3] = unique hidden same-parent sibling swap path (`.Superspace.update.swap.<uuid>`)
    ///   [4] = expected new CFBundleVersion integer
    static func runStagedSwapHelper(arguments: [String]) -> Int32 {
        signal(SIGHUP, SIG_IGN)
        guard arguments.count == 5,
              let parentPID = pid_t(arguments[0]), parentPID > 1,
              let expectedNewBuild = Int(arguments[4]), expectedNewBuild > 0 else {
            return 1
        }
        let targetPath = arguments[1]
        let stagedPath = arguments[2]
        let siblingSwapPath = arguments[3]
        guard !targetPath.isEmpty, !stagedPath.isEmpty, !siblingSwapPath.isEmpty else {
            return 1
        }

        let targetURL = URL(fileURLWithPath: targetPath)
        let stagedURL = URL(fileURLWithPath: stagedPath)
        let siblingURL = URL(fileURLWithPath: siblingSwapPath)
        let parentDir = targetURL.deletingLastPathComponent().path
        guard siblingURL.deletingLastPathComponent().path == parentDir,
              siblingURL.lastPathComponent.hasPrefix(swapSiblingPrefix),
              siblingSwapPath != targetPath else {
            return 1
        }

        // Wait up to 15s for the launching Superspace process to exit cleanly.
        var waited = 0
        while waited < 150 {
            if Darwin.kill(parentPID, 0) != 0 && errno == ESRCH {
                break
            }
            usleep(100_000)
            waited += 1
        }
        if Darwin.kill(parentPID, 0) == 0 || errno != ESRCH {
            return 1
        }

        // Validate real directories (no symlinks) and ensure unique sibling path does not pre-exist.
        var parentStat = stat()
        var targetStat = stat()
        var stagedStat = stat()
        var siblingStat = stat()
        guard lstat(parentDir, &parentStat) == 0, (parentStat.st_mode & S_IFMT) == S_IFDIR,
              lstat(targetPath, &targetStat) == 0, (targetStat.st_mode & S_IFMT) == S_IFDIR,
              lstat(stagedPath, &stagedStat) == 0, (stagedStat.st_mode & S_IFMT) == S_IFDIR,
              lstat(siblingSwapPath, &siblingStat) != 0, errno == ENOENT else {
            return 1
        }

        let cleanupSibling = {
            var st = stat()
            if lstat(siblingSwapPath, &st) == 0 {
                try? FileManager.default.removeItem(atPath: siblingSwapPath)
            }
        }

        // 1. Copy verified staged bundle into same-parent hidden sibling (same APFS volume as target).
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = [stagedPath, siblingSwapPath]
        ditto.standardInput = FileHandle.nullDevice
        ditto.standardOutput = FileHandle.nullDevice
        ditto.standardError = FileHandle.nullDevice
        do {
            try ditto.run()
            ditto.waitUntilExit()
        } catch {
            cleanupSibling()
            return 1
        }
        guard ditto.terminationStatus == 0 else {
            cleanupSibling()
            return 1
        }

        // 2. Pre-swap cryptographic (TN3127 Developer ID), Gatekeeper notarization, & Info.plist verification on sibling.
        guard let siblingIdentity = readBundleIdentity(at: siblingURL),
              siblingIdentity.bundleId == AppUpdater.expectedBundleIdentifier,
              siblingIdentity.build == expectedNewBuild,
              verifyCodeSignatureAndGatekeeper(at: siblingURL) == nil else {
            cleanupSibling()
            return 1
        }

        // 3. Re-read LIVE on-disk target `Info.plist` right before swap to block concurrent-install downgrade races!
        guard let liveTargetIdentity = readBundleIdentity(at: targetURL),
              liveTargetIdentity.bundleId == AppUpdater.expectedBundleIdentifier,
              liveTargetIdentity.build > 0,
              expectedNewBuild > liveTargetIdentity.build else {
            cleanupSibling()
            return 1
        }

        // 4. Single atomic kernel APFS swap (`RENAME_SWAP`): ZERO nanosecond window where Superspace.app is missing!
        //    After swap: `targetPath` = new build, `siblingSwapPath` = old build (backup).
        guard Darwin.renamex_np(siblingSwapPath, targetPath, UInt32(RENAME_SWAP)) == 0 else {
            cleanupSibling()
            return 1
        }

        let atomicRollback = {
            _ = Darwin.renamex_np(siblingSwapPath, targetPath, UInt32(RENAME_SWAP))
            cleanupSibling()
        }

        // 5. Post-swap verification on live `targetPath` BEFORE launching (zero quarantine stripping!).
        guard let installedIdentity = readBundleIdentity(at: targetURL),
              installedIdentity.bundleId == AppUpdater.expectedBundleIdentifier,
              installedIdentity.build == expectedNewBuild,
              verifyCodeSignatureAndGatekeeper(at: targetURL) == nil else {
            atomicRollback()
            return 1
        }

        // 6. Launch updated Superspace.app; atomic kernel rollback if launch fails.
        let opener = Process()
        opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        opener.arguments = ["-n", targetPath]
        opener.standardInput = FileHandle.nullDevice
        opener.standardOutput = FileHandle.nullDevice
        opener.standardError = FileHandle.nullDevice
        do {
            try opener.run()
            opener.waitUntilExit()
        } catch {
            atomicRollback()
            return 1
        }
        guard opener.terminationStatus == 0 else {
            atomicRollback()
            return 1
        }

        // 7. Prune our per-update Caches staging directory safely.
        let stageParent = stagedURL.deletingLastPathComponent().deletingLastPathComponent()
        if let updatesRoot = updatesRootURLIfStrictlyPrivate(createIfNeeded: false),
           let resolvedRoot = realPath(updatesRoot.path),
           let resolvedStageParent = realPath(stageParent.path),
           resolvedStageParent.hasPrefix(resolvedRoot + "/") {
            try? FileManager.default.removeItem(atPath: resolvedStageParent)
        }

        return 0
    }

    private let feedURL: URL
    private let workQueue = DispatchQueue(label: "sh.superspace.updater.work", qos: .utility)
    private let stateLock = NSLock()

    private lazy var urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 300
        cfg.httpMaximumConnectionsPerHost = 2
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    /// Callback invoked on main thread ONLY when `UpdateStatus` actually changes.
    var onStatusChanged: ((UpdateStatus) -> Void)?

    private var currentStatus: UpdateStatus = .idle
    private var initialCheckTimer: Timer?
    private var periodicCheckTimer: Timer?
    private var isShutDown = false

    // Active manifest check state (guarded by `stateLock`)
    private var manifestTask: URLSessionDataTask?
    private var manifestBuffer = Data()
    private var manifestCheckManual = false
    private var manifestExceededLimit = false
    private var manifestBadHTTPStatus: Int?
    private var manifestPreviousReady: (manifest: UpdateManifest, stagedAppPath: String)?
    private var redirectCounts: [Int: Int] = [:]

    // Active download / staged update state (guarded by `stateLock`)
    private var downloadTask: URLSessionDownloadTask?
    private var downloadManifest: UpdateManifest?
    private var downloadSilent = false
    private var downloadLastReportedProgress: Double = -1.0
    private var downloadAbortReason: String?
    private var activeStagedUpdate: (manifest: UpdateManifest, stagedAppPath: String)?
    private var activeStagingDirNames: Set<String> = []
    private var isInstalling = false

    let currentVersionString: String
    let currentBuildNumber: Int
    let currentBundlePath: String
    let currentBundleIdentifier: String
    let currentOSVersion: String

    init(feedURL: URL = AppUpdater.defaultFeedURL) {
        self.feedURL = feedURL
        let info = Bundle.main.infoDictionary
        self.currentVersionString = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmptyOrFallback("0.2.0") ?? "0.2.0"
        let buildRaw = (info?["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let parsed = Int(buildRaw), parsed > 0 {
            self.currentBuildNumber = parsed
        } else {
            self.currentBuildNumber = 0
        }
        self.currentBundlePath = Bundle.main.bundlePath
        self.currentBundleIdentifier = Bundle.main.bundleIdentifier ?? AppUpdater.expectedBundleIdentifier
        let os = ProcessInfo.processInfo.operatingSystemVersion
        self.currentOSVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        super.init()
    }

    // MARK: - Lifecycle & Calm Schedule

    /// Starts or stops the calm background update schedule (`15s` initial delay, then every `6h`).
    /// Background checks never wake the Metal display link unless an actual update is discovered.
    func syncAutoCheckSchedule(enabled: Bool, inHarnessMode: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.invalidateTimers()
            guard enabled, !inHarnessMode, !self.isShutDown else { return }

            let initial = Timer.scheduledTimer(withTimeInterval: Self.initialCheckDelaySeconds, repeats: false) { [weak self] _ in
                guard let self, !self.isShutDown else { return }
                self.checkForUpdates(manual: false)
                let periodic = Timer.scheduledTimer(withTimeInterval: Self.periodicCheckIntervalSeconds, repeats: true) { [weak self] _ in
                    guard let self, !self.isShutDown else { return }
                    self.checkForUpdates(manual: false)
                }
                periodic.tolerance = 300.0
                self.periodicCheckTimer = periodic
            }
            initial.tolerance = 3.0
            self.initialCheckTimer = initial
        }
    }

    func shutdown() {
        isShutDown = true
        invalidateTimers()
        stateLock.lock()
        let mTask = manifestTask
        let dTask = downloadTask
        manifestTask = nil
        downloadTask = nil
        stateLock.unlock()
        mTask?.cancel()
        dTask?.cancel()
        urlSession.invalidateAndCancel()
    }

    private func invalidateTimers() {
        initialCheckTimer?.invalidate()
        initialCheckTimer = nil
        periodicCheckTimer?.invalidate()
        periodicCheckTimer = nil
    }

    /// Removes ONLY a backup bundle confirmed by our explicit `last-install-receipt.json`
    /// and prunes staging directories older than 24 hours (skipping active staging dirs and the receipt).
    func cleanupPreviousBackupIfHealthy() {
        let runningBundlePath = currentBundlePath
        let runningBuild = currentBuildNumber
        workQueue.async { [weak self] in
            guard let self else { return }
            guard let updatesRoot = Self.updatesRootURLIfStrictlyPrivate(createIfNeeded: false) else {
                return
            }

            let receiptURL = updatesRoot.appendingPathComponent(Self.receiptFilename)
            Self.processAndRemoveInstallReceipt(
                at: receiptURL,
                runningBundlePath: runningBundlePath,
                runningBuild: runningBuild
            )

            self.stateLock.lock()
            let protectedDirNames = self.activeStagingDirNames
            let readyDirName: String? = self.activeStagedUpdate.map {
                URL(fileURLWithPath: $0.stagedAppPath)
                    .deletingLastPathComponent()
                    .deletingLastPathComponent()
                    .lastPathComponent
            }
            self.stateLock.unlock()

            let nowEpoch = Date().timeIntervalSince1970
            let children = (try? FileManager.default.contentsOfDirectory(
                at: updatesRoot,
                includingPropertiesForKeys: nil,
                options: []
            )) ?? []
            for child in children {
                let name = child.lastPathComponent
                if name == Self.receiptFilename || protectedDirNames.contains(name) || name == readyDirName {
                    continue
                }
                var st = stat()
                guard lstat(child.path, &st) == 0 else { continue }
                let mtimeEpoch = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
                if (nowEpoch - mtimeEpoch) < Self.staleStagingMinAgeSeconds {
                    continue
                }
                try? FileManager.default.removeItem(at: child)
            }
        }
    }

    // MARK: - Public Actions

    func checkForUpdates(manual: Bool) {
        guard !isShutDown else { return }

        guard currentBuildNumber > 0 else {
            if manual {
                publishStatus(.error("Move Superspace.app into /Applications to enable 1-click updates."))
            }
            return
        }

        if let keyErr = verifyBundledPublicKeyConsistency() {
            if manual {
                publishStatus(.error(keyErr))
            }
            return
        }

        guard AppUpdater.isAllowedDownloadURL(feedURL) else {
            if manual {
                publishStatus(.error("Update feed URL is not on the allowed host list."))
            }
            return
        }

        stateLock.lock()
        if isInstalling || downloadTask != nil {
            stateLock.unlock()
            return
        }
        if manifestTask != nil {
            if manual {
                manifestCheckManual = true
            }
            stateLock.unlock()
            if manual {
                publishStatus(.checking)
            }
            return
        }

        // Preserve any already-staged update across manual recheck so we restore it without re-downloading.
        let previousReady: (manifest: UpdateManifest, stagedAppPath: String)?
        if case .readyToInstall(let m, let p) = currentStatus {
            previousReady = (m, p)
        } else {
            previousReady = activeStagedUpdate
        }

        manifestBuffer = Data()
        manifestCheckManual = manual
        manifestExceededLimit = false
        manifestBadHTTPStatus = nil
        manifestPreviousReady = previousReady
        var req = URLRequest(url: feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.httpMethod = "GET"
        req.setValue("Superspace/\(currentVersionString) (\(currentBuildNumber))", forHTTPHeaderField: "User-Agent")
        let task = urlSession.dataTask(with: req)
        manifestTask = task
        redirectCounts[task.taskIdentifier] = 0
        stateLock.unlock()

        if manual {
            publishStatus(.checking)
        }
        task.resume()
    }

    func downloadAvailableUpdate() {
        guard !isShutDown else { return }
        stateLock.lock()
        let status = currentStatus
        stateLock.unlock()
        guard case .available(let manifest) = status else { return }
        downloadAndStage(manifest: manifest, silent: false)
    }

    func downloadAndStage(manifest: UpdateManifest, silent: Bool = false) {
        guard !isShutDown else { return }

        guard currentBuildNumber > 0 else {
            if !silent {
                publishStatus(.error("Move Superspace.app into /Applications to enable 1-click updates."))
            }
            return
        }

        if let keyErr = verifyBundledPublicKeyConsistency() {
            if !silent {
                publishStatus(.error(keyErr))
            }
            return
        }

        if case .failure(let err) = AppUpdater.verifyManifest(manifest, publicKeyBase64: AppUpdater.pinnedPublicKeyBase64) {
            if !silent {
                publishStatus(.error(err.localizedDescription))
            }
            return
        }

        guard AppUpdater.isNewer(manifest, currentBuild: currentBuildNumber, currentOSVersion: currentOSVersion) else {
            if !silent {
                publishStatus(.upToDate(checkedAtEpoch: Date().timeIntervalSince1970))
            }
            return
        }

        if case .ineligible(let reason) = AppUpdater.evaluateInstallEligibility(bundlePath: currentBundlePath) {
            if !silent {
                publishStatus(.error(reason))
            }
            return
        }

        guard let dlURL = URL(string: manifest.downloadURL),
              AppUpdater.isAllowedDownloadURL(dlURL) else {
            if !silent {
                publishStatus(.error("Update download URL is not permitted."))
            }
            return
        }

        stateLock.lock()
        if isInstalling || downloadTask != nil {
            if !silent && downloadSilent {
                downloadSilent = false
            }
            stateLock.unlock()
            return
        }
        downloadManifest = manifest
        downloadSilent = silent
        downloadLastReportedProgress = -1.0
        downloadAbortReason = nil

        var req = URLRequest(url: dlURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        req.httpMethod = "GET"
        req.setValue("Superspace/\(currentVersionString) (\(currentBuildNumber))", forHTTPHeaderField: "User-Agent")
        let task = urlSession.downloadTask(with: req)
        downloadTask = task
        redirectCounts[task.taskIdentifier] = 0
        stateLock.unlock()

        if !silent {
            publishStatus(.downloading(manifest, progress: 0.0))
        }
        task.resume()
    }

    /// Installs a verified staged update and restarts Superspace.
    /// MUST ONLY be invoked on explicit user click (`Restart to Update`).
    func installReadyUpdate() {
        guard !isShutDown else { return }

        guard currentBuildNumber > 0 else {
            publishStatus(.error("Move Superspace.app into /Applications to enable 1-click updates."))
            return
        }

        if let keyErr = verifyBundledPublicKeyConsistency() {
            publishStatus(.error(keyErr))
            return
        }

        stateLock.lock()
        guard !isInstalling,
              case .readyToInstall(let manifest, let stagedAppPath) = currentStatus else {
            stateLock.unlock()
            return
        }
        isInstalling = true
        stateLock.unlock()

        if case .ineligible(let reason) = AppUpdater.evaluateInstallEligibility(bundlePath: currentBundlePath) {
            resetInstallingAndError(reason)
            return
        }

        // Verify running bundle is a real directory (not a symlink) and its parent directory is writable.
        var targetStat = stat()
        guard lstat(currentBundlePath, &targetStat) == 0,
              (targetStat.st_mode & S_IFMT) == S_IFDIR else {
            resetInstallingAndError("Running Superspace.app path is not a replaceable application bundle.")
            return
        }

        let parentDir = (currentBundlePath as NSString).deletingLastPathComponent
        var parentStat = stat()
        guard lstat(parentDir, &parentStat) == 0,
              (parentStat.st_mode & S_IFMT) == S_IFDIR,
              FileManager.default.isWritableFile(atPath: parentDir) else {
            resetInstallingAndError("Superspace does not have write permission to \(parentDir). Move Superspace.app into /Applications.")
            return
        }

        publishStatus(.installing(manifest))

        let bundlePath = currentBundlePath
        let siblingSwapPath = (parentDir as NSString).appendingPathComponent("\(Self.swapSiblingPrefix)\(UUID().uuidString)")

        workQueue.async { [weak self] in
            guard let self else { return }

            // Re-verify manifest cryptographic signature and anti-downgrade against running build.
            if case .failure(let err) = AppUpdater.verifyManifest(manifest, publicKeyBase64: AppUpdater.pinnedPublicKeyBase64) {
                self.resetInstallingAndError(err.localizedDescription)
                return
            }
            guard AppUpdater.isNewer(manifest, currentBuild: self.currentBuildNumber, currentOSVersion: self.currentOSVersion) else {
                self.resetInstallingAndError("Staged update is no longer newer than the running build.")
                return
            }

            // Re-read LIVE on-disk target `Info.plist` right before swap to prevent a stale process
            // from downgrading a newer build already installed at `bundlePath`.
            guard let liveTargetInfo = Self.readBundleIdentity(at: URL(fileURLWithPath: bundlePath)),
                  liveTargetInfo.bundleId == AppUpdater.expectedBundleIdentifier,
                  liveTargetInfo.build > 0 else {
                self.resetInstallingAndError("Target Superspace.app on disk is missing a valid Info.plist.")
                return
            }
            guard AppUpdater.isNewer(manifest, currentBuild: liveTargetInfo.build, currentOSVersion: self.currentOSVersion) else {
                self.resetInstallingAndError("A newer or equal Superspace build (\(liveTargetInfo.build)) is already installed on disk.")
                return
            }

            // Confirm stagedAppPath lives strictly inside our private `0700` `getuid()`-owned Updates staging dir.
            guard let updatesRoot = Self.updatesRootURLIfStrictlyPrivate(createIfNeeded: false),
                  let resolvedRoot = Self.realPath(updatesRoot.path),
                  let resolvedStaged = Self.realPath(stagedAppPath),
                  resolvedStaged.hasPrefix(resolvedRoot + "/") else {
                self.resetInstallingAndError("Staged update path failed containment verification.")
                return
            }

            // Full pre-swap verification: symlinks, hardlinks, world-writable bits, size cap, Info.plist, TN3127 codesign & Gatekeeper spctl.
            let stagedURL = URL(fileURLWithPath: stagedAppPath)
            if let validationErr = Self.validateStagedApp(at: stagedURL, manifest: manifest) {
                let stageParent = stagedURL.deletingLastPathComponent().deletingLastPathComponent()
                try? FileManager.default.removeItem(at: stageParent)
                self.clearStagedUpdateState(stageDirName: stageParent.lastPathComponent)
                self.resetInstallingAndError(validationErr)
                return
            }

            // Write explicit install receipt BEFORE spawning the verified staged swap helper so post-restart
            // cleanup ONLY ever deletes our unique hidden `.Superspace.update.swap.<uuid>` backup bundle.
            let receiptURL = updatesRoot.appendingPathComponent(Self.receiptFilename)
            let receipt = UpdateInstallReceipt(
                backupPath: siblingSwapPath,
                targetAppPath: bundlePath,
                installedBuild: manifest.build,
                previousBuild: liveTargetInfo.build,
                bundleIdentifier: AppUpdater.expectedBundleIdentifier,
                createdAtEpoch: Date().timeIntervalSince1970
            )
            guard Self.writeInstallReceipt(receipt, to: receiptURL) else {
                self.resetInstallingAndError("Could not persist update install receipt.")
                return
            }

            // Spawn the verified staged binary itself in headless `--apply-staged-update` mode
            // (zero `/bin/sh` trampoline; direct macOS kernel `renamex_np(..., RENAME_SWAP)` atomic swap).
            let helperExecutable = stagedURL.appendingPathComponent("Contents/MacOS/Superspace")
            let proc = Process()
            proc.executableURL = helperExecutable
            proc.arguments = [
                "--apply-staged-update",
                "\(ProcessInfo.processInfo.processIdentifier)",
                bundlePath,
                stagedAppPath,
                siblingSwapPath,
                "\(manifest.build)"
            ]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            proc.currentDirectoryURL = URL(fileURLWithPath: "/")

            do {
                try proc.run()
            } catch {
                try? FileManager.default.removeItem(at: receiptURL)
                self.resetInstallingAndError("Failed to launch update installer: \(error.localizedDescription)")
                return
            }

            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        }
    }

    // MARK: - URLSessionTaskDelegate (Strict Redirect Allowlist)

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        stateLock.lock()
        let count = (redirectCounts[task.taskIdentifier] ?? 0) + 1
        redirectCounts[task.taskIdentifier] = count
        let isDownload = (task.taskIdentifier == downloadTask?.taskIdentifier)
        stateLock.unlock()

        guard count <= Self.maxRedirects,
              let url = request.url,
              AppUpdater.isAllowedDownloadURL(url) else {
            if isDownload {
                stateLock.lock()
                downloadAbortReason = "Update download redirected to a disallowed host."
                stateLock.unlock()
            }
            completionHandler(nil)
            task.cancel()
            return
        }

        var cleanRequest = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: request.timeoutInterval)
        cleanRequest.httpMethod = "GET"
        cleanRequest.setValue("Superspace/\(currentVersionString) (\(currentBuildNumber))", forHTTPHeaderField: "User-Agent")
        completionHandler(cleanRequest)
    }

    // MARK: - URLSessionDataDelegate (Manifest Fetch with 64 KB Cap)

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        stateLock.lock()
        let isManifest = (dataTask.taskIdentifier == manifestTask?.taskIdentifier)
        stateLock.unlock()
        guard isManifest else {
            completionHandler(.cancel)
            return
        }

        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            stateLock.lock()
            manifestBadHTTPStatus = http.statusCode
            stateLock.unlock()
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > Int64(AppUpdater.maxManifestBytes) {
            stateLock.lock()
            manifestExceededLimit = true
            stateLock.unlock()
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        stateLock.lock()
        guard dataTask.taskIdentifier == manifestTask?.taskIdentifier else {
            stateLock.unlock()
            return
        }
        if manifestBuffer.count + data.count > AppUpdater.maxManifestBytes {
            manifestExceededLimit = true
            stateLock.unlock()
            dataTask.cancel()
            return
        }
        manifestBuffer.append(data)
        stateLock.unlock()
    }

    // MARK: - URLSessionDownloadDelegate (Streaming Archive Download + Verification)

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        stateLock.lock()
        guard downloadTask.taskIdentifier == self.downloadTask?.taskIdentifier,
              let manifest = downloadManifest else {
            stateLock.unlock()
            return
        }
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            downloadAbortReason = "Update server returned HTTP \(http.statusCode)."
            stateLock.unlock()
            downloadTask.cancel()
            return
        }
        if totalBytesWritten > manifest.sizeBytes || totalBytesWritten > AppUpdater.maxArchiveBytes
            || (totalBytesExpectedToWrite > 0 && totalBytesExpectedToWrite > AppUpdater.maxArchiveBytes) {
            downloadAbortReason = "Update archive exceeded expected size limit."
            stateLock.unlock()
            downloadTask.cancel()
            return
        }

        let silent = downloadSilent
        let denom = Double(max(1, manifest.sizeBytes))
        let progress = max(0.0, min(1.0, Double(totalBytesWritten) / denom))
        let shouldPublish = !silent && (downloadLastReportedProgress < 0 || (progress - downloadLastReportedProgress) >= 0.03)
        if shouldPublish {
            downloadLastReportedProgress = progress
        }
        stateLock.unlock()

        if shouldPublish {
            publishStatus(.downloading(manifest, progress: progress))
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        stateLock.lock()
        guard downloadTask.taskIdentifier == self.downloadTask?.taskIdentifier,
              let manifest = downloadManifest else {
            stateLock.unlock()
            return
        }
        let silent = downloadSilent
        let httpStatus = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        stateLock.unlock()

        guard httpStatus == 200 else {
            finishDownloadError("Update server returned HTTP \(httpStatus).", silent: silent)
            return
        }

        guard let stageDir = Self.createPrivateStagingDirectory() else {
            finishDownloadError("Could not create private update staging directory.", silent: silent)
            return
        }
        let stageDirName = stageDir.lastPathComponent
        stateLock.lock()
        activeStagingDirNames.insert(stageDirName)
        stateLock.unlock()

        let archiveURL = stageDir.appendingPathComponent("archive.zip")
        do {
            try FileManager.default.moveItem(at: location, to: archiveURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archiveURL.path)
        } catch {
            try? FileManager.default.removeItem(at: stageDir)
            clearStagedUpdateState(stageDirName: stageDirName)
            finishDownloadError("Failed to stage downloaded archive: \(error.localizedDescription)", silent: silent)
            return
        }

        if !silent {
            publishStatus(.verifying(manifest))
        }

        workQueue.async { [weak self] in
            guard let self else {
                try? FileManager.default.removeItem(at: stageDir)
                return
            }

            // 1. Verify exact size + SHA-256 BEFORE inspecting or extracting!
            if case .failure(let err) = AppUpdater.verifySHA256(
                fileURL: archiveURL,
                expectedHex: manifest.sha256,
                expectedSizeBytes: manifest.sizeBytes
            ) {
                try? FileManager.default.removeItem(at: stageDir)
                self.clearStagedUpdateState(stageDirName: stageDirName)
                self.finishDownloadError(err.localizedDescription, silent: silent)
                return
            }

            // 2. Enforce ZIP central-directory uncompressed-size & entry-count bounds BEFORE extraction (anti-zip-bomb).
            if case .failure(let zipErr) = AppUpdater.inspectZipBounds(fileURL: archiveURL) {
                try? FileManager.default.removeItem(at: stageDir)
                self.clearStagedUpdateState(stageDirName: stageDirName)
                self.finishDownloadError(zipErr.localizedDescription, silent: silent)
                return
            }

            // 3. Create private `0700` extraction directory and unpack via `/usr/bin/ditto -x -k`
            let extractDir = stageDir.appendingPathComponent("extracted", isDirectory: true)
            guard Self.ensureStrictPrivateDirectory(extractDir, createIfNeeded: true) else {
                try? FileManager.default.removeItem(at: stageDir)
                self.clearStagedUpdateState(stageDirName: stageDirName)
                self.finishDownloadError("Failed to create private extraction folder.", silent: silent)
                return
            }

            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-x", "-k", archiveURL.path, extractDir.path]
            ditto.standardInput = FileHandle.nullDevice
            ditto.standardOutput = FileHandle.nullDevice
            ditto.standardError = FileHandle.nullDevice
            do {
                try ditto.run()
                ditto.waitUntilExit()
            } catch {
                try? FileManager.default.removeItem(at: stageDir)
                self.clearStagedUpdateState(stageDirName: stageDirName)
                self.finishDownloadError("Failed to unpack update archive.", silent: silent)
                return
            }

            // Remove archive immediately after extraction
            try? FileManager.default.removeItem(at: archiveURL)

            guard ditto.terminationStatus == 0 else {
                try? FileManager.default.removeItem(at: stageDir)
                self.clearStagedUpdateState(stageDirName: stageDirName)
                self.finishDownloadError("Update archive extraction failed (status \(ditto.terminationStatus)).", silent: silent)
                return
            }

            let extractedAppURL = extractDir.appendingPathComponent("Superspace.app", isDirectory: true)
            if let validationErr = Self.validateStagedApp(at: extractedAppURL, manifest: manifest) {
                try? FileManager.default.removeItem(at: stageDir)
                self.clearStagedUpdateState(stageDirName: stageDirName)
                self.finishDownloadError(validationErr, silent: silent)
                return
            }

            self.stateLock.lock()
            let previousStagedPath = self.activeStagedUpdate?.stagedAppPath
            self.downloadTask = nil
            self.downloadManifest = nil
            self.downloadAbortReason = nil
            self.activeStagedUpdate = (manifest, extractedAppURL.path)
            self.stateLock.unlock()

            // Remove any superseded staged update directory from an earlier check in this process
            if let prevPath = previousStagedPath, prevPath != extractedAppURL.path {
                let prevStageDir = URL(fileURLWithPath: prevPath).deletingLastPathComponent().deletingLastPathComponent()
                let prevName = prevStageDir.lastPathComponent
                if prevName != stageDirName {
                    try? FileManager.default.removeItem(at: prevStageDir)
                    self.stateLock.lock()
                    self.activeStagingDirNames.remove(prevName)
                    self.stateLock.unlock()
                }
            }

            self.publishStatus(.readyToInstall(manifest, stagedAppPath: extractedAppURL.path))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        stateLock.lock()
        redirectCounts.removeValue(forKey: task.taskIdentifier)

        if task.taskIdentifier == manifestTask?.taskIdentifier {
            let data = manifestBuffer
            let manual = manifestCheckManual
            let exceeded = manifestExceededLimit
            let badHTTP = manifestBadHTTPStatus
            let previousReady = manifestPreviousReady
            manifestTask = nil
            manifestBuffer = Data()
            manifestExceededLimit = false
            manifestBadHTTPStatus = nil
            manifestPreviousReady = nil
            stateLock.unlock()

            handleManifestCompletion(
                data: data,
                manual: manual,
                exceeded: exceeded,
                badHTTP: badHTTP,
                previousReady: previousReady,
                error: error
            )
            return
        }

        if task.taskIdentifier == downloadTask?.taskIdentifier {
            let silent = downloadSilent
            let abortReason = downloadAbortReason
            if error != nil {
                downloadTask = nil
                downloadManifest = nil
                downloadAbortReason = nil
                stateLock.unlock()
                let msg = abortReason ?? error?.localizedDescription ?? "Update download failed."
                finishDownloadError(msg, silent: silent)
                return
            }
            stateLock.unlock()
            return
        }

        stateLock.unlock()
    }

    // MARK: - Manifest Processing

    private func handleManifestCompletion(
        data: Data,
        manual: Bool,
        exceeded: Bool,
        badHTTP: Int?,
        previousReady: (manifest: UpdateManifest, stagedAppPath: String)?,
        error: Error?
    ) {
        if exceeded {
            if manual {
                publishStatus(.error("Update manifest exceeded maximum allowed size."))
            }
            return
        }
        if let code = badHTTP {
            // Never falsely report `.upToDate` on HTTP 404 or any non-200 status!
            if manual {
                publishStatus(.error("Update feed unavailable (HTTP \(code))."))
            }
            return
        }
        if let error {
            if manual {
                publishStatus(.error("Could not check for updates: \(error.localizedDescription)"))
            }
            return
        }

        let manifest: UpdateManifest
        do {
            manifest = try JSONDecoder().decode(UpdateManifest.self, from: data)
        } catch {
            if manual {
                publishStatus(.error("Update manifest could not be parsed."))
            }
            return
        }

        if case .failure(let validationErr) = AppUpdater.verifyManifest(
            manifest,
            publicKeyBase64: AppUpdater.pinnedPublicKeyBase64
        ) {
            if manual {
                publishStatus(.error(validationErr.localizedDescription))
            }
            return
        }

        guard AppUpdater.isNewer(
            manifest,
            currentBuild: currentBuildNumber,
            currentOSVersion: currentOSVersion
        ) else {
            if manual {
                publishStatus(.upToDate(checkedAtEpoch: Date().timeIntervalSince1970))
            }
            return
        }

        // Preserve any already-staged ready update matching this exact `(build, sha256)` across manual rechecks!
        if let prev = previousReady,
           prev.manifest.build == manifest.build,
           prev.manifest.sha256.lowercased() == manifest.sha256.lowercased(),
           FileManager.default.fileExists(atPath: prev.stagedAppPath) {
            publishStatus(.readyToInstall(manifest, stagedAppPath: prev.stagedAppPath))
            return
        }

        publishStatus(.available(manifest))

        // Background auto-checks silently pre-stage if install-eligible; restarting STILL requires user click.
        if !manual,
           AppUpdater.evaluateInstallEligibility(bundlePath: currentBundlePath) == .eligible {
            downloadAndStage(manifest: manifest, silent: true)
        }
    }

    // MARK: - Verification Helpers

    private func verifyBundledPublicKeyConsistency() -> String? {
        guard currentBundlePath.hasSuffix(".app") else { return nil }
        guard let plistKey = Bundle.main.infoDictionary?["SuperspaceUpdaterPublicEDKey"] as? String else {
            return "Bundled app is missing SuperspaceUpdaterPublicEDKey in Info.plist."
        }
        let trimmed = plistKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != AppUpdater.pinnedPublicKeyBase64 {
            return "Bundled updater public key does not match pinned binary key."
        }
        return nil
    }

    /// Reads `(CFBundleIdentifier, Int(CFBundleVersion))` directly from `<appURL>/Contents/Info.plist`,
    /// rejecting symlinked `Info.plist` files.
    private static func readBundleIdentity(at appURL: URL) -> (bundleId: String, version: String, build: Int)? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        var plistStat = stat()
        guard lstat(plistURL.path, &plistStat) == 0,
              (plistStat.st_mode & S_IFMT) == S_IFREG,
              let plistData = try? Data(contentsOf: plistURL),
              let plistObj = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        let bundleId = (plistObj["CFBundleIdentifier"] as? String) ?? ""
        let shortVer = (plistObj["CFBundleShortVersionString"] as? String) ?? ""
        let buildStr = (plistObj["CFBundleVersion"] as? String) ?? ""
        guard let build = Int(buildStr) else { return nil }
        return (bundleId, shortVer, build)
    }

    /// Validates an extracted `Superspace.app`:
    /// 1. Real directory (not symlink), non-world-writable.
    /// 2. Zero escaping/broken symlinks, zero hardlinks (`st_nlink == 1`), zero world-writable files,
    ///    zero special files, bounded total extracted byte size (`<= AppUpdater.maxUncompressedArchiveBytes`).
    /// 3. `Info.plist` matches `sh.superspace.app`, `manifest.version`, and `manifest.build`.
    /// 4. Strict Apple TN3127 Developer ID code signature (`SecStaticCodeCheckValidityWithErrors`).
    /// 5. Apple notarization / Gatekeeper assessment (`/usr/sbin/spctl --assess --type exec`).
    static func validateStagedApp(at appURL: URL, manifest: UpdateManifest) -> String? {
        var rootStat = stat()
        guard lstat(appURL.path, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return "Staged archive does not contain a valid Superspace.app directory."
        }
        guard (rootStat.st_mode & 0o002) == 0 else {
            return "Staged Superspace.app is world-writable."
        }
        guard let resolvedRoot = realPath(appURL.path) else {
            return "Could not resolve staged Superspace.app canonical path."
        }

        guard let enumerator = FileManager.default.enumerator(
            at: appURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return "Could not inspect staged Superspace.app contents."
        }

        var entryCount = 0
        var totalExtractedBytes: Int64 = 0

        for case let itemURL as URL in enumerator {
            entryCount += 1
            if entryCount > AppUpdater.maxArchiveEntryCount {
                return "Staged update exceeds maximum allowed file count."
            }
            var st = stat()
            guard lstat(itemURL.path, &st) == 0 else {
                return "Could not inspect entry inside staged update."
            }
            let ftype = st.st_mode & S_IFMT
            if ftype == S_IFLNK {
                guard let resolved = realPath(itemURL.path),
                      (resolved == resolvedRoot || resolved.hasPrefix(resolvedRoot + "/")) else {
                    return "Staged update contains an unsafe or broken symlink."
                }
            } else if ftype == S_IFREG {
                if (st.st_mode & 0o002) != 0 {
                    return "Staged update contains a world-writable file."
                }
                if st.st_nlink != 1 {
                    return "Staged update contains a disallowed hardlinked file."
                }
                let fileBytes = Int64(max(0, st.st_size))
                let (nextTotal, overflow) = totalExtractedBytes.addingReportingOverflow(fileBytes)
                if overflow || nextTotal > AppUpdater.maxUncompressedArchiveBytes {
                    return "Staged update exceeds maximum allowed uncompressed size."
                }
                totalExtractedBytes = nextTotal
            } else if ftype == S_IFDIR {
                if (st.st_mode & 0o002) != 0 {
                    return "Staged update contains a world-writable directory."
                }
            } else {
                return "Staged update contains a disallowed special file."
            }
        }

        // Verify Info.plist is a regular file and matches expected bundle ID, version, and build.
        guard let identity = readBundleIdentity(at: appURL) else {
            return "Staged Superspace.app is missing a readable Info.plist."
        }
        guard identity.bundleId == AppUpdater.expectedBundleIdentifier else {
            return "Staged bundle identifier mismatch (\(identity.bundleId))."
        }
        guard identity.version == manifest.version, identity.build == manifest.build else {
            return "Staged Info.plist version/build does not match signed manifest."
        }

        return verifyCodeSignatureAndGatekeeper(at: appURL)
    }

    private static func verifyCodeSignatureAndGatekeeper(at appURL: URL) -> String? {
        // Strict Apple TN3127 Developer ID Application code-signature verification via Security.framework
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(appURL as CFURL, SecCSFlags(), &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else {
            return "Failed to inspect code signature of Superspace.app."
        }

        var requirement: SecRequirement?
        let reqStatus = SecRequirementCreateWithString(
            AppUpdater.developerIDDesignatedRequirement as CFString,
            SecCSFlags(),
            &requirement
        )
        guard reqStatus == errSecSuccess, let req = requirement else {
            return "Failed to construct Developer ID code-signing requirement."
        }

        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        var cfError: Unmanaged<CFError>?
        let verifyStatus = SecStaticCodeCheckValidityWithErrors(code, flags, req, &cfError)
        guard verifyStatus == errSecSuccess else {
            let detail = (cfError?.takeRetainedValue() as Error?)?.localizedDescription ?? "OSStatus \(verifyStatus)"
            return "Superspace.app failed Developer ID signature verification: \(detail)"
        }

        // Enforce Apple notarization / Gatekeeper assessment via built-in macOS `spctl`
        let spctl = Process()
        spctl.executableURL = URL(fileURLWithPath: "/usr/sbin/spctl")
        spctl.arguments = ["--assess", "--type", "exec", appURL.path]
        spctl.standardInput = FileHandle.nullDevice
        spctl.standardOutput = FileHandle.nullDevice
        spctl.standardError = FileHandle.nullDevice
        do {
            try spctl.run()
            spctl.waitUntilExit()
        } catch {
            return "Failed to run Gatekeeper assessment on Superspace.app."
        }
        guard spctl.terminationStatus == 0 else {
            return "Superspace.app failed Apple Gatekeeper / notarization assessment."
        }

        return nil
    }

    // MARK: - Install Receipt Helpers (Strict Ownership + Backup Verification)

    private static func writeInstallReceipt(_ receipt: UpdateInstallReceipt, to url: URL) -> Bool {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(receipt) else { return false }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".receipt.\(UUID().uuidString).tmp")
        do {
            try data.write(to: tmp, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
    }

    private static func processAndRemoveInstallReceipt(
        at receiptURL: URL,
        runningBundlePath: String,
        runningBuild: Int
    ) {
        var rStat = stat()
        guard lstat(receiptURL.path, &rStat) == 0 else { return }
        defer { try? FileManager.default.removeItem(at: receiptURL) }

        guard (rStat.st_mode & S_IFMT) == S_IFREG,
              rStat.st_uid == getuid(),
              let data = try? Data(contentsOf: receiptURL),
              let receipt = try? JSONDecoder().decode(UpdateInstallReceipt.self, from: data) else {
            return
        }

        let backupURL = URL(fileURLWithPath: receipt.backupPath)
        let targetParent = URL(fileURLWithPath: receipt.targetAppPath).deletingLastPathComponent().path
        guard receipt.bundleIdentifier == AppUpdater.expectedBundleIdentifier,
              runningBundlePath == receipt.targetAppPath,
              runningBuild > 0,
              runningBuild == receipt.installedBuild,
              receipt.previousBuild > 0,
              backupURL.deletingLastPathComponent().path == targetParent,
              backupURL.lastPathComponent.hasPrefix(swapSiblingPrefix) else {
            return
        }

        var bStat = stat()
        guard lstat(receipt.backupPath, &bStat) == 0,
              (bStat.st_mode & S_IFMT) == S_IFDIR,
              bStat.st_uid == getuid() else {
            return
        }

        guard let backupIdentity = readBundleIdentity(at: URL(fileURLWithPath: receipt.backupPath)),
              backupIdentity.bundleId == AppUpdater.expectedBundleIdentifier,
              backupIdentity.build == receipt.previousBuild else {
            return
        }

        try? FileManager.default.removeItem(atPath: receipt.backupPath)
    }

    // MARK: - Private Staging Directory Helpers (`0700`, `getuid()`, Zero Symlinks)

    private static func ensureStrictPrivateDirectory(_ url: URL, createIfNeeded: Bool) -> Bool {
        let uid = getuid()
        var st = stat()
        if lstat(url.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == uid else {
                return false
            }
            if (st.st_mode & 0o777) != 0o700 {
                do {
                    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
                } catch {
                    return false
                }
                var recheck = stat()
                guard lstat(url.path, &recheck) == 0,
                      (recheck.st_mode & S_IFMT) == S_IFDIR,
                      recheck.st_uid == uid,
                      (recheck.st_mode & 0o777) == 0o700 else {
                    return false
                }
            }
            return true
        }

        guard createIfNeeded else { return false }
        do {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            var created = stat()
            guard lstat(url.path, &created) == 0,
                  (created.st_mode & S_IFMT) == S_IFDIR,
                  created.st_uid == uid else {
                return false
            }
            if (created.st_mode & 0o777) != 0o700 {
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
                var recheck = stat()
                guard lstat(url.path, &recheck) == 0,
                      (recheck.st_mode & S_IFMT) == S_IFDIR,
                      recheck.st_uid == uid,
                      (recheck.st_mode & 0o777) == 0o700 else {
                    return false
                }
            }
            return true
        } catch {
            return false
        }
    }

    private static func updatesRootURLIfStrictlyPrivate(createIfNeeded: Bool) -> URL? {
        guard let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let appCacheDir = cachesDir.appendingPathComponent(AppUpdater.expectedBundleIdentifier, isDirectory: true)
        let updatesDir = appCacheDir.appendingPathComponent("Updates", isDirectory: true)

        guard ensureStrictPrivateDirectory(appCacheDir, createIfNeeded: createIfNeeded),
              ensureStrictPrivateDirectory(updatesDir, createIfNeeded: createIfNeeded) else {
            return nil
        }
        return updatesDir
    }

    private static func createPrivateStagingDirectory() -> URL? {
        guard let updatesRoot = updatesRootURLIfStrictlyPrivate(createIfNeeded: true) else {
            return nil
        }
        let stageDir = updatesRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard ensureStrictPrivateDirectory(stageDir, createIfNeeded: true) else {
            return nil
        }
        return stageDir
    }

    private static func realPath(_ path: String) -> String? {
        guard let ptr = Darwin.realpath(path, nil) else { return nil }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    // MARK: - State Publishing (Strict 0Hz Discipline)

    private func clearStagedUpdateState(stageDirName: String) {
        stateLock.lock()
        activeStagingDirNames.remove(stageDirName)
        if let active = activeStagedUpdate {
            let activeName = URL(fileURLWithPath: active.stagedAppPath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .lastPathComponent
            if activeName == stageDirName {
                activeStagedUpdate = nil
            }
        }
        stateLock.unlock()
    }

    private func finishDownloadError(_ reason: String, silent: Bool) {
        stateLock.lock()
        downloadTask = nil
        downloadManifest = nil
        downloadAbortReason = nil
        stateLock.unlock()

        if !silent {
            publishStatus(.error(reason))
        }
    }

    private func resetInstallingAndError(_ reason: String) {
        stateLock.lock()
        isInstalling = false
        stateLock.unlock()
        publishStatus(.error(reason))
    }

    private func publishStatus(_ newStatus: UpdateStatus) {
        stateLock.lock()
        let changed = (newStatus != currentStatus)
        if changed {
            currentStatus = newStatus
        }
        stateLock.unlock()

        guard changed else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isShutDown else { return }
            self.onStatusChanged?(newStatus)
        }
    }
}

private extension String {
    func nonEmptyOrFallback(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }
}
