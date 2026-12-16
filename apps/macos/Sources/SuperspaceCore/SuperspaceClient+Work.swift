import Foundation

// MARK: - Work Surface Grouping & Action Models (100% AppKit-Free)

public enum WorkGroupingMode: String, CaseIterable, Equatable, Sendable {
    case status
    case project

    public var label: String {
        switch self {
        case .status: return "Status"
        case .project: return "Project"
        }
    }
}

public struct WorkListResponseModel: Equatable, Sendable, Codable {
    public let generatedAt: Double
    public let workItems: [FlowWorkItemModel]
    public let unlinkedActiveSessions: [FlowUnlinkedSessionModel]
    public let runningWorkCount: Int

    public init(
        generatedAt: Double = 0,
        workItems: [FlowWorkItemModel] = [],
        unlinkedActiveSessions: [FlowUnlinkedSessionModel] = [],
        runningWorkCount: Int = 0
    ) {
        self.generatedAt = generatedAt
        self.workItems = workItems
        self.unlinkedActiveSessions = unlinkedActiveSessions
        self.runningWorkCount = runningWorkCount
    }

    private enum CodingKeys: String, CodingKey {
        case generatedAt, workItems, items, unlinkedActiveSessions, runningWorkCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.generatedAt = try c.decodeIfPresent(Double.self, forKey: .generatedAt) ?? 0
        if let decodedWork = try c.decodeIfPresent([FlowWorkItemModel].self, forKey: .workItems) {
            self.workItems = decodedWork
        } else {
            self.workItems = try c.decodeIfPresent([FlowWorkItemModel].self, forKey: .items) ?? []
        }
        self.unlinkedActiveSessions = try c.decodeIfPresent([FlowUnlinkedSessionModel].self, forKey: .unlinkedActiveSessions) ?? []
        self.runningWorkCount = try c.decodeIfPresent(Int.self, forKey: .runningWorkCount) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(generatedAt, forKey: .generatedAt)
        try c.encode(workItems, forKey: .workItems)
        try c.encode(unlinkedActiveSessions, forKey: .unlinkedActiveSessions)
        try c.encode(runningWorkCount, forKey: .runningWorkCount)
    }
}

public struct WorkActionResult: Equatable, Sendable {
    public let ok: Bool
    public let workItem: FlowWorkItemModel?
    public let goal: GoalRecordModel?
    public let sessionId: String?
    public let snoozeVersion: Int?
    public let replayed: Bool
    public let statusCode: Int
    public let message: String

    public init(
        ok: Bool,
        workItem: FlowWorkItemModel? = nil,
        goal: GoalRecordModel? = nil,
        sessionId: String? = nil,
        snoozeVersion: Int? = nil,
        replayed: Bool = false,
        statusCode: Int = 0,
        message: String = ""
    ) {
        self.ok = ok
        self.workItem = workItem
        self.goal = goal
        self.sessionId = sessionId
        self.snoozeVersion = snoozeVersion
        self.replayed = replayed
        self.statusCode = statusCode
        self.message = message
    }
}

// MARK: - Worktree Fast-Forward Landing Models (Matches shared/types.ts FinishPreview / FinishResult)

public struct BranchCommitModel: Equatable, Sendable, Codable {
    public let oid: String
    public let shortOid: String
    public let subject: String
    public let authorDate: Double

    public init(oid: String, shortOid: String, subject: String, authorDate: Double = 0) {
        self.oid = oid
        self.shortOid = shortOid
        self.subject = subject
        self.authorDate = authorDate
    }
}

public struct FinishPreviewModel: Equatable, Sendable, Codable {
    public let canFastForward: Bool
    public let reason: String?
    public let baseBranch: String?
    public let baseOid: String?
    public let sourceBranch: String?
    public let sourceOid: String?
    public let mergeBaseOid: String?
    public let ahead: Int
    public let behind: Int
    public let mainRoot: String?
    public let mainBranch: String?
    public let mainClean: Bool
    public let sourceClean: Bool
    public let busyCheckout: String?
    public let commits: [BranchCommitModel]
    public let canRemoveWorktree: Bool
    public let worktreePath: String?

    public init(
        canFastForward: Bool,
        reason: String? = nil,
        baseBranch: String? = nil,
        baseOid: String? = nil,
        sourceBranch: String? = nil,
        sourceOid: String? = nil,
        mergeBaseOid: String? = nil,
        ahead: Int = 0,
        behind: Int = 0,
        mainRoot: String? = nil,
        mainBranch: String? = nil,
        mainClean: Bool = true,
        sourceClean: Bool = true,
        busyCheckout: String? = nil,
        commits: [BranchCommitModel] = [],
        canRemoveWorktree: Bool = false,
        worktreePath: String? = nil
    ) {
        self.canFastForward = canFastForward
        self.reason = reason
        self.baseBranch = baseBranch
        self.baseOid = baseOid
        self.sourceBranch = sourceBranch
        self.sourceOid = sourceOid
        self.mergeBaseOid = mergeBaseOid
        self.ahead = ahead
        self.behind = behind
        self.mainRoot = mainRoot
        self.mainBranch = mainBranch
        self.mainClean = mainClean
        self.sourceClean = sourceClean
        self.busyCheckout = busyCheckout
        self.commits = commits
        self.canRemoveWorktree = canRemoveWorktree
        self.worktreePath = worktreePath
    }

    private enum CodingKeys: String, CodingKey {
        case canFastForward, reason, baseBranch, baseOid, sourceBranch, sourceOid, mergeBaseOid
        case ahead, behind, mainRoot, mainBranch, mainClean, sourceClean, busyCheckout
        case commits, canRemoveWorktree, worktreePath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.canFastForward = try c.decodeIfPresent(Bool.self, forKey: .canFastForward) ?? false
        self.reason = try c.decodeIfPresent(String.self, forKey: .reason)
        self.baseBranch = try c.decodeIfPresent(String.self, forKey: .baseBranch)
        self.baseOid = try c.decodeIfPresent(String.self, forKey: .baseOid)
        self.sourceBranch = try c.decodeIfPresent(String.self, forKey: .sourceBranch)
        self.sourceOid = try c.decodeIfPresent(String.self, forKey: .sourceOid)
        self.mergeBaseOid = try c.decodeIfPresent(String.self, forKey: .mergeBaseOid)
        self.ahead = try c.decodeIfPresent(Int.self, forKey: .ahead) ?? 0
        self.behind = try c.decodeIfPresent(Int.self, forKey: .behind) ?? 0
        self.mainRoot = try c.decodeIfPresent(String.self, forKey: .mainRoot)
        self.mainBranch = try c.decodeIfPresent(String.self, forKey: .mainBranch)
        self.mainClean = try c.decodeIfPresent(Bool.self, forKey: .mainClean) ?? false
        self.sourceClean = try c.decodeIfPresent(Bool.self, forKey: .sourceClean) ?? false
        self.busyCheckout = try c.decodeIfPresent(String.self, forKey: .busyCheckout)
        self.commits = try c.decodeIfPresent([BranchCommitModel].self, forKey: .commits) ?? []
        self.canRemoveWorktree = try c.decodeIfPresent(Bool.self, forKey: .canRemoveWorktree) ?? false
        self.worktreePath = try c.decodeIfPresent(String.self, forKey: .worktreePath)
    }
}

public struct FinishResultModel: Equatable, Sendable, Codable {
    public let ok: Bool
    public let landedOid: String
    public let baseBranch: String
    public let sourceBranch: String
    public let mainRoot: String
    public let commitsLanded: Int

    public init(
        ok: Bool = true,
        landedOid: String,
        baseBranch: String,
        sourceBranch: String,
        mainRoot: String,
        commitsLanded: Int
    ) {
        self.ok = ok
        self.landedOid = landedOid
        self.baseBranch = baseBranch
        self.sourceBranch = sourceBranch
        self.mainRoot = mainRoot
        self.commitsLanded = commitsLanded
    }
}

private struct WorkMutationEnvelope: Decodable {
    let workItem: FlowWorkItemModel?
    let goal: GoalRecordModel?
    let sessionId: String?
    let snoozeVersion: Int?
    let replayed: Bool?
    let error: String?
}

// MARK: - Work Ledger Client API Extension (100% AppKit-Free)

public extension SuperspaceClient {
    /// Generates a stable idempotency operation identifier (`/^[\w:-]{8,64}$/`) for `/api/work*` mutations.
    static func makeWorkOperationId(prefix: String = "native-work") -> String {
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
        return "\(prefix)-\(nonce)"
    }

    /// Builds the canonical JSON payload for `POST /api/work`.
    static func buildCreateWorkPayload(
        title: String,
        kind: String? = nil,
        projectKey: String? = nil,
        cwd: String? = nil,
        description: String? = nil,
        parentId: String? = nil,
        startGoal: Bool = false,
        createWorktree: Bool = false,
        operationId: String? = nil
    ) -> [String: Any] {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedOpId: String = {
            if let existing = operationId?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
                return existing
            }
            return makeWorkOperationId(prefix: "native-work-create")
        }()
        var body: [String: Any] = [
            "title": trimmedTitle,
            "operationId": resolvedOpId
        ]
        if let rawKind = kind?.trimmingCharacters(in: .whitespacesAndNewlines), !rawKind.isEmpty {
            body["kind"] = rawKind
        }
        if let pk = projectKey?.trimmingCharacters(in: .whitespacesAndNewlines), !pk.isEmpty {
            body["projectKey"] = pk
        }
        if let rawCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCwd.isEmpty {
            body["cwd"] = rawCwd
        }
        if let rawDesc = description?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDesc.isEmpty {
            body["description"] = rawDesc
        }
        if let rawParent = parentId?.trimmingCharacters(in: .whitespacesAndNewlines), !rawParent.isEmpty {
            body["parentId"] = rawParent
        }
        if createWorktree {
            body["createWorktree"] = true
        }
        if startGoal {
            var goalSpec: [String: Any] = [
                "objective": trimmedTitle
            ]
            if createWorktree {
                goalSpec["createWorktree"] = true
            }
            if let rawCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCwd.isEmpty {
                goalSpec["cwd"] = rawCwd
            }
            body["startGoal"] = goalSpec
        }
        return body
    }

    /// Builds the canonical JSON payload for `PATCH /api/work/:id`, ALWAYS including `expectedRevision`
    /// and a stable `operationId`.
    /// - `snoozeUntil`: Pass an epoch-ms timestamp in the future to snooze (`snooze: { durationMs }`),
    ///   pass `0` to explicitly clear an active snooze (`snooze: false`), or `nil` to omit.
    static func buildUpdateWorkPayload(
        status: String? = nil,
        title: String? = nil,
        description: String? = nil,
        snoozeUntil: Double? = nil,
        expectedSnoozeVersion: Int? = nil,
        archived: Bool? = nil,
        expectedRevision: Int,
        operationId: String? = nil,
        nowMs: Double = Date().timeIntervalSince1970 * 1000.0
    ) -> [String: Any] {
        let resolvedOpId: String = {
            if let existing = operationId?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
                return existing
            }
            return makeWorkOperationId(prefix: "native-work-patch")
        }()
        var body: [String: Any] = [
            "expectedRevision": expectedRevision,
            "operationId": resolvedOpId
        ]
        if let status = status?.trimmingCharacters(in: .whitespacesAndNewlines), !status.isEmpty {
            body["status"] = status
        }
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            body["title"] = title
        }
        if let description {
            let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
            body["description"] = trimmed.isEmpty ? NSNull() : trimmed
        }
        if let snoozeUntil {
            if snoozeUntil <= 0 {
                body["snooze"] = false
            } else {
                let durationMs = max(60_000, Int((snoozeUntil - nowMs).rounded()))
                body["snooze"] = ["durationMs": durationMs]
            }
        }
        if let expectedSnoozeVersion {
            body["expectedSnoozeVersion"] = expectedSnoozeVersion
        }
        if let archived {
            body["archive"] = archived
        }
        return body
    }

    /// Builds the canonical JSON payload for `POST /api/work/:id/promote-session`.
    static func buildPromoteSessionPayload(
        title: String? = nil,
        operationId: String? = nil
    ) -> [String: Any] {
        let resolvedOpId: String = {
            if let existing = operationId?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
                return existing
            }
            return makeWorkOperationId(prefix: "native-work-promote")
        }()
        var body: [String: Any] = [
            "operationId": resolvedOpId
        ]
        if let rawTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTitle.isEmpty {
            body["title"] = rawTitle
        }
        return body
    }

    /// Builds the canonical JSON payload for `POST /api/work/:id/goal`.
    static func buildLaunchGoalOnWorkPayload(
        objective: String? = nil,
        checkCommand: String? = nil,
        maxTurns: Int? = nil,
        backend: String? = nil,
        verifyBackend: GoalVerifyBackendChoice = .off,
        createWorktree: Bool = false,
        operationId: String? = nil
    ) -> [String: Any] {
        let resolvedOpId: String = {
            if let existing = operationId?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
                return existing
            }
            return makeWorkOperationId(prefix: "native-work-goal")
        }()
        var body: [String: Any] = [
            "operationId": resolvedOpId,
            "clientId": resolvedOpId
        ]
        if let rawObj = objective?.trimmingCharacters(in: .whitespacesAndNewlines), !rawObj.isEmpty {
            body["objective"] = rawObj
        }
        if let rawCmd = checkCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCmd.isEmpty {
            body["checkCommand"] = rawCmd
        }
        if let maxTurns, maxTurns > 0 {
            body["maxTurns"] = maxTurns
        }
        if let rawBackend = backend?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawBackend.isEmpty {
            body["backend"] = rawBackend
        }
        if let wire = verifyBackend.wireValue {
            body["verifyBackend"] = wire
        }
        if createWorktree {
            body["createWorktree"] = true
        }
        return body
    }

    /// Builds the canonical JSON payload for `POST /api/work/:id/archive`.
    static func buildArchiveWorkPayload(
        expectedRevision: Int,
        operationId: String? = nil
    ) -> [String: Any] {
        let resolvedOpId: String = {
            if let existing = operationId?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
                return existing
            }
            return makeWorkOperationId(prefix: "native-work-archive")
        }()
        return [
            "expectedRevision": expectedRevision,
            "operationId": resolvedOpId
        ]
    }

    /// Encodes a Work payload dictionary to deterministic JSON data (`sortedKeys` for unit tests).
    static func encodeWorkPayloadJSON(_ payload: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(payload) else { return nil }
        return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    /// Fetches canonical Work Ledger items via `GET /api/work`.
    @discardableResult
    func fetchWorkItems(
        includeDone: Bool = false,
        includeArchived: Bool = false,
        completedFetchSeq: Int? = nil
    ) async -> WorkListResponseModel? {
        let captured = snapshotRequestContextWithHostGen()
        let ctx = captured.context
        let myHostGen = captured.hostGen
        let myWorkDoneGen: UInt64? = includeDone ? stateLock.withLock {
            workWithDoneFetchGen &+= 1
            return workWithDoneFetchGen
        } : nil
        var queryItems: [URLQueryItem] = []
        if includeDone {
            queryItems.append(URLQueryItem(name: "includeDone", value: "1"))
        }
        if includeArchived {
            queryItems.append(URLQueryItem(name: "includeArchived", value: "1"))
        }
        guard var comps = URLComponents(url: ctx.baseURL.appendingPathComponent("api/work"), resolvingAgainstBaseURL: false) else {
            return nil
        }
        if !queryItems.isEmpty {
            comps.queryItems = queryItems
        }
        guard let url = comps.url else { return nil }
        let req = Self.makeAuthenticatedGet(url: url, context: ctx)
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let decoded = try? JSONDecoder().decode(WorkListResponseModel.self, from: data) else {
                return nil
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == myHostGen, self.originString == ctx.origin, let s = self.state else { return }
                if includeDone, let myDoneGen = myWorkDoneGen {
                    let allowApply = self.stateLock.withLock { () -> Bool in
                        guard self.hostSwitchGen == myHostGen, myDoneGen > self.lastAppliedWorkWithDoneFetchGen else {
                            return false
                        }
                        self.lastAppliedWorkWithDoneFetchGen = myDoneGen
                        return true
                    }
                    guard allowApply else { return }
                    if let seq = completedFetchSeq {
                        guard s.applyCompletedWorkItemsIfCurrent(decoded.workItems, fetchSeq: seq) else { return }
                    } else {
                        guard s.workShowDone else { return }
                        s.workItemsWithDone = decoded.workItems
                    }
                }
                if s.flowSnapshot == nil {
                    s.applyFlowSnapshot(FlowSnapshotModel(
                        generatedAt: decoded.generatedAt,
                        workItems: decoded.workItems,
                        unlinkedActiveSessions: decoded.unlinkedActiveSessions,
                        runningWorkCount: decoded.runningWorkCount
                    ))
                } else {
                    s.markDirty()
                }
            }
            return decoded
        } catch {
            return nil
        }
    }

    /// Creates a new Work Ledger item (and optionally starts a Goal in a fresh CoW worktree) via `POST /api/work`.
    @discardableResult
    func createWorkItem(
        title: String,
        kind: String? = nil,
        projectKey: String? = nil,
        cwd: String? = nil,
        description: String? = nil,
        parentId: String? = nil,
        startGoal: Bool = false,
        createWorktree: Bool = false,
        operationId: String? = nil,
        expectedHostGen: UInt64? = nil
    ) async -> WorkActionResult {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return WorkActionResult(ok: false, message: "Enter a title to add work.")
        }
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return WorkActionResult(ok: false, message: "Host changed before creating work.")
        }
        guard let url = URL(string: "/api/work", relativeTo: snap.context.baseURL) else {
            return WorkActionResult(ok: false, message: "Invalid host URL.")
        }
        let body = Self.buildCreateWorkPayload(
            title: trimmed,
            kind: kind,
            projectKey: projectKey,
            cwd: cwd,
            description: description,
            parentId: parentId,
            startGoal: startGoal,
            createWorktree: createWorktree,
            operationId: operationId
        )
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(WorkMutationEnvelope.self, from: data)
            if (200..<300).contains(code) {
                await refreshAfterWorkMutation(hostGen: hostGen, refreshSessionsList: startGoal)
                return WorkActionResult(
                    ok: true,
                    workItem: decoded?.workItem,
                    goal: decoded?.goal,
                    sessionId: decoded?.sessionId,
                    replayed: decoded?.replayed ?? false,
                    statusCode: code,
                    message: startGoal ? "Work created & Goal started" : "Work added"
                )
            }
            let errMsg = Self.extractWorkError(data: data, decodedError: decoded?.error, fallback: "Couldn’t add work (HTTP \(code))")
            return WorkActionResult(ok: false, statusCode: code, message: errMsg)
        } catch {
            return WorkActionResult(ok: false, message: "Couldn’t reach host to add work.")
        }
    }

    /// Patches a Work Ledger item via `PATCH /api/work/:id`, always sending `expectedRevision` and `operationId`.
    @discardableResult
    func updateWorkItem(
        workId: String,
        status: String? = nil,
        title: String? = nil,
        description: String? = nil,
        snoozeUntil: Double? = nil,
        expectedSnoozeVersion: Int? = nil,
        archived: Bool? = nil,
        expectedRevision: Int,
        operationId: String? = nil,
        expectedHostGen: UInt64? = nil
    ) async -> WorkActionResult {
        guard !workId.isEmpty else {
            return WorkActionResult(ok: false, message: "Missing work item identifier.")
        }
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return WorkActionResult(ok: false, message: "Host changed before updating work.")
        }
        guard let encodedId = Self.encodePathSegment(workId),
              let url = URL(string: "/api/work/\(encodedId)", relativeTo: snap.context.baseURL) else {
            return WorkActionResult(ok: false, message: "Invalid work item identifier.")
        }
        let body = Self.buildUpdateWorkPayload(
            status: status,
            title: title,
            description: description,
            snoozeUntil: snoozeUntil,
            expectedSnoozeVersion: expectedSnoozeVersion,
            archived: archived,
            expectedRevision: expectedRevision,
            operationId: operationId
        )
        let req = Self.makeAuthenticatedPatch(url: url, body: body, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(WorkMutationEnvelope.self, from: data)
            if (200..<300).contains(code) {
                await refreshAfterWorkMutation(hostGen: hostGen, refreshSessionsList: false)
                return WorkActionResult(
                    ok: true,
                    workItem: decoded?.workItem,
                    snoozeVersion: decoded?.snoozeVersion,
                    replayed: decoded?.replayed ?? false,
                    statusCode: code,
                    message: "Work updated"
                )
            }
            if code == 409 {
                await refreshAfterWorkMutation(hostGen: hostGen, refreshSessionsList: false)
            }
            let errMsg = Self.extractWorkError(
                data: data,
                decodedError: decoded?.error,
                fallback: code == 409 ? "Work item changed — refreshed" : "Couldn’t update work (HTTP \(code))"
            )
            return WorkActionResult(ok: false, statusCode: code, message: errMsg)
        } catch {
            return WorkActionResult(ok: false, message: "Couldn’t reach host to update work.")
        }
    }

    /// Promotes an unlinked active session into a tracked Work Ledger item via `POST /api/work/:id/promote-session`.
    @discardableResult
    func promoteSessionToWork(
        sessionId: String,
        title: String? = nil,
        operationId: String? = nil,
        expectedHostGen: UInt64? = nil
    ) async -> WorkActionResult {
        guard !sessionId.isEmpty else {
            return WorkActionResult(ok: false, message: "Missing session identifier.")
        }
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return WorkActionResult(ok: false, message: "Host changed before promoting session.")
        }
        guard let encodedId = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/work/\(encodedId)/promote-session", relativeTo: snap.context.baseURL) else {
            return WorkActionResult(ok: false, message: "Invalid session identifier.")
        }
        let body = Self.buildPromoteSessionPayload(title: title, operationId: operationId)
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(WorkMutationEnvelope.self, from: data)
            if (200..<300).contains(code) {
                await refreshAfterWorkMutation(hostGen: hostGen, refreshSessionsList: false)
                return WorkActionResult(
                    ok: true,
                    workItem: decoded?.workItem,
                    replayed: decoded?.replayed ?? false,
                    statusCode: code,
                    message: "Promoted to Work"
                )
            }
            let errMsg = Self.extractWorkError(data: data, decodedError: decoded?.error, fallback: "Couldn’t promote session (HTTP \(code))")
            return WorkActionResult(ok: false, statusCode: code, message: errMsg)
        } catch {
            return WorkActionResult(ok: false, message: "Couldn’t reach host to promote session.")
        }
    }

    /// Launches a Goal on a Work Ledger item (optionally in a fresh isolated CoW worktree) via `POST /api/work/:id/goal`.
    @discardableResult
    func launchGoalOnWorkItem(
        workId: String,
        objective: String? = nil,
        checkCommand: String? = nil,
        maxTurns: Int? = 10,
        backend: String? = nil,
        verifyBackend: GoalVerifyBackendChoice = .off,
        createWorktree: Bool = true,
        operationId: String? = nil,
        expectedHostGen: UInt64? = nil
    ) async -> WorkActionResult {
        guard !workId.isEmpty else {
            return WorkActionResult(ok: false, message: "Missing work item identifier.")
        }
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return WorkActionResult(ok: false, message: "Host changed before starting Goal.")
        }
        guard let encodedId = Self.encodePathSegment(workId),
              let url = URL(string: "/api/work/\(encodedId)/goal", relativeTo: snap.context.baseURL) else {
            return WorkActionResult(ok: false, message: "Invalid work item identifier.")
        }
        let body = Self.buildLaunchGoalOnWorkPayload(
            objective: objective,
            checkCommand: checkCommand,
            maxTurns: maxTurns,
            backend: backend,
            verifyBackend: verifyBackend,
            createWorktree: createWorktree,
            operationId: operationId
        )
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(WorkMutationEnvelope.self, from: data)
            if (200..<300).contains(code) {
                await refreshAfterWorkMutation(hostGen: hostGen, refreshSessionsList: true)
                return WorkActionResult(
                    ok: true,
                    workItem: decoded?.workItem,
                    goal: decoded?.goal,
                    sessionId: decoded?.sessionId,
                    replayed: decoded?.replayed ?? false,
                    statusCode: code,
                    message: createWorktree ? "Goal started in worktree" : "Goal started"
                )
            }
            if code == 409 {
                await refreshAfterWorkMutation(hostGen: hostGen, refreshSessionsList: false)
            }
            let errMsg = Self.extractWorkError(data: data, decodedError: decoded?.error, fallback: "Couldn’t start Goal (HTTP \(code))")
            return WorkActionResult(ok: false, statusCode: code, message: errMsg)
        } catch {
            return WorkActionResult(ok: false, message: "Couldn’t reach host to start Goal.")
        }
    }

    /// Archives a Work Ledger item cleanly without deleting history via `POST /api/work/:id/archive`.
    @discardableResult
    func archiveWorkItem(
        workId: String,
        expectedRevision: Int,
        operationId: String? = nil,
        expectedHostGen: UInt64? = nil
    ) async -> WorkActionResult {
        guard !workId.isEmpty else {
            return WorkActionResult(ok: false, message: "Missing work item identifier.")
        }
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return WorkActionResult(ok: false, message: "Host changed before archiving work.")
        }
        guard let encodedId = Self.encodePathSegment(workId),
              let url = URL(string: "/api/work/\(encodedId)/archive", relativeTo: snap.context.baseURL) else {
            return WorkActionResult(ok: false, message: "Invalid work item identifier.")
        }
        let body = Self.buildArchiveWorkPayload(expectedRevision: expectedRevision, operationId: operationId)
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(WorkMutationEnvelope.self, from: data)
            if (200..<300).contains(code) {
                await refreshAfterWorkMutation(hostGen: hostGen, refreshSessionsList: false)
                return WorkActionResult(
                    ok: true,
                    workItem: decoded?.workItem,
                    replayed: decoded?.replayed ?? false,
                    statusCode: code,
                    message: "Archived"
                )
            }
            if code == 409 {
                await refreshAfterWorkMutation(hostGen: hostGen, refreshSessionsList: false)
            }
            let errMsg = Self.extractWorkError(
                data: data,
                decodedError: decoded?.error,
                fallback: code == 409 ? "Work item changed — refreshed" : "Couldn’t archive work (HTTP \(code))"
            )
            return WorkActionResult(ok: false, statusCode: code, message: errMsg)
        } catch {
            return WorkActionResult(ok: false, message: "Couldn’t reach host to archive work.")
        }
    }

    /// Read-only dry-run preview for fast-forward landing a worktree branch (`GET /api/sessions/:id/finish/preview`).
    @discardableResult
    func fetchFinishPreview(sessionId: String, baseBranch: String? = nil) async -> FinishPreviewModel? {
        guard !sessionId.isEmpty else { return nil }
        let snap = snapshotRequestContextWithHostGen()
        guard let encodedSid = Self.encodePathSegment(sessionId),
              var comps = URLComponents(url: snap.context.baseURL.appendingPathComponent("api/sessions/\(encodedSid)/finish/preview"), resolvingAgainstBaseURL: false) else {
            return nil
        }
        if let base = baseBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty {
            comps.queryItems = [URLQueryItem(name: "base", value: base)]
        }
        guard let url = comps.url else { return nil }
        let req = Self.makeAuthenticatedGet(url: url, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return try? JSONDecoder().decode(FinishPreviewModel.self, from: data)
        } catch {
            return nil
        }
    }

    /// Executes guarded fast-forward landing of a worktree branch onto its base branch (`POST /api/sessions/:id/finish`).
    @discardableResult
    func finishFastForward(
        sessionId: String,
        expectedBaseBranch: String,
        expectedBaseOid: String,
        expectedSourceOid: String,
        confirmTarget: String,
        expectedHostGen: UInt64? = nil
    ) async -> (ok: Bool, statusCode: Int, result: FinishResultModel?, message: String) {
        guard !sessionId.isEmpty,
              !expectedBaseBranch.isEmpty,
              !expectedBaseOid.isEmpty,
              !expectedSourceOid.isEmpty,
              !confirmTarget.isEmpty else {
            return (false, 400, nil, "Missing landing confirmation parameters.")
        }
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return (false, 0, nil, "Host changed before landing branch.")
        }
        guard let encodedSid = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/sessions/\(encodedSid)/finish", relativeTo: snap.context.baseURL) else {
            return (false, 400, nil, "Invalid session identifier.")
        }
        let body: [String: Any] = [
            "expectedBaseBranch": expectedBaseBranch,
            "expectedBaseOid": expectedBaseOid,
            "expectedSourceOid": expectedSourceOid,
            "confirmTarget": confirmTarget
        ]
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(code) {
                let decoded = try? JSONDecoder().decode(FinishResultModel.self, from: data)
                await refreshAfterWorkMutation(hostGen: hostGen, refreshSessionsList: false)
                let branchLabel = decoded?.baseBranch ?? expectedBaseBranch
                return (true, code, decoded, "Landed onto \(branchLabel)")
            }
            let errObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let errMsg = Self.extractWorkError(
                data: data,
                decodedError: errObj?["error"] as? String,
                fallback: code == 409 ? "Branch state changed — preview refreshed" : "Couldn’t land branch (HTTP \(code))"
            )
            return (false, code, nil, errMsg)
        } catch {
            return (false, 0, nil, "Couldn’t reach host to land branch.")
        }
    }

    // MARK: - Internal Refresh & Error Helpers

    private func refreshAfterWorkMutation(hostGen: UInt64, refreshSessionsList: Bool) async {
        _ = refreshSessionsList
        guard currentHostSwitchGen == hostGen else { return }
        _ = await fetchFlowSnapshot()
        let shouldFetchDone: Bool = await MainActor.run {
            self.state?.workShowDone ?? false
        }
        if shouldFetchDone && currentHostSwitchGen == hostGen {
            _ = await fetchWorkItems(includeDone: true)
        }
    }

    private static func extractWorkError(data: Data, decodedError: String?, fallback: String) -> String {
        if let err = decodedError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
            return err
        }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let raw = obj["error"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return fallback
    }

    // MARK: - Demo Work Fixtures (For Demo Mode & Offline Previews)

    static var demoWorkItems: [FlowWorkItemModel] {
        let sub1 = FlowWorkItemModel(
            id: "work-sub-atlas",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            parentId: "work-metal-flow",
            title: "Verify glyph atlas alpha premultiplication on Light Opal",
            status: "done",
            derivedState: "done",
            verified: true,
            revision: 3,
            shippedAt: 1_760_000_050_000,
            shippedBy: "human",
            createdAt: 1_760_000_010_000,
            updatedAt: 1_760_000_050_000
        )
        let sub2 = FlowWorkItemModel(
            id: "work-sub-keyboard",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            parentId: "work-metal-flow",
            title: "Add stable workId keyboard grammar (J/K/Space/Return/H/Esc)",
            status: "active",
            derivedState: "review",
            verified: true,
            sessionId: "demo-flow-ios",
            revision: 2,
            createdAt: 1_760_000_020_000,
            updatedAt: 1_760_000_090_000
        )
        let readyItem = FlowWorkItemModel(
            id: "work-metal-flow",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            title: "Half-float shader precision & Light Opal contrast parity",
            description: "Eliminate subtle dark banding across the 4-pass Dual-Kawase blur pyramid and keep Light Opal legibility crisp.",
            status: "active",
            derivedState: "review",
            verified: true,
            sessionId: "demo-flow-ios",
            delegateThread: "demo-flow-ios",
            backend: "codex",
            goalId: "goal-metal-precision",
            goalRevision: 4,
            goalStatus: "met",
            goalCheckPassed: true,
            goalCheckCommand: "swift test -Xswiftc -warnings-as-errors",
            goalCheckOutput: "Executed 412 tests, with 0 failures in 1.84s",
            goalAuditVerdict: "approved",
            goalAuditBackend: "claude",
            goalProgress: "Turn 4/10 · verified",
            hasUnlandedWorktree: true,
            worktreePath: "/Users/oskar/superspace/.superspace/worktrees/metal-precision",
            proofs: [
                FlowWorkProofModel(
                    kind: "uncommittedChanges",
                    label: "Shader & Metal pass diff",
                    sessionId: "demo-flow-ios"
                ),
                FlowWorkProofModel(
                    kind: "artifact",
                    label: "Cache invalidation benchmark",
                    sessionId: "demo-flow-sync",
                    artifactId: demoComparisonArtifactId,
                    artifactKind: "surface"
                )
            ],
            proof: FlowProofRefModel(
                kind: .diffs,
                label: "Shader diff",
                sessionId: "demo-flow-ios"
            ),
            outcomeNote: "All 8 shader passes verified with zero regression; branch ready to fast-forward onto main.",
            revision: 5,
            createdAt: 1_760_000_000_000,
            updatedAt: 1_760_000_118_000,
            subItems: [sub1, sub2],
            links: [
                WorkLinkModel(workId: "work-metal-flow", kind: "session", target: "demo-flow-ios", role: "builder"),
                WorkLinkModel(workId: "work-metal-flow", kind: "worktree", target: "/Users/oskar/superspace/.superspace/worktrees/metal-precision", role: "builder")
            ]
        )
        let blockedItem = FlowWorkItemModel(
            id: "work-cache-sync",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            title: "Sync worker cache invalidation strategy",
            description: "Pick WAL change-feed vs hybrid reconnect ETag invalidation across 1,400 local sessions.",
            status: "blocked",
            derivedState: "needs_you",
            needsYouCount: 1,
            sessionId: "demo-flow-sync",
            delegateThread: "demo-flow-sync",
            backend: "claude",
            goalId: "goal-cache-sync",
            goalRevision: 2,
            goalStatus: "needs_human",
            goalProgress: "Turn 3/10 · waiting",
            goalCanResume: true,
            proofs: [
                FlowWorkProofModel(
                    kind: "artifact",
                    label: "Cache invalidation benchmark",
                    sessionId: "demo-flow-sync",
                    artifactId: demoComparisonArtifactId,
                    artifactKind: "surface"
                )
            ],
            proof: FlowProofRefModel(
                kind: .artifact,
                label: "Benchmark comparison",
                sessionId: "demo-flow-sync",
                artifactId: demoComparisonArtifactId,
                artifactKind: "surface"
            ),
            blockedNote: "Waiting on your architecture choice before wiring the WAL watcher.",
            revision: 3,
            createdAt: 1_760_000_030_000,
            updatedAt: 1_760_000_120_000
        )
        let runningItem = FlowWorkItemModel(
            id: "work-ios-shell",
            projectKey: "/Users/oskar/superspace-ios",
            projectName: "superspace-ios",
            title: "Pure-Metal iPhone gesture physics & Dynamic Island clearance",
            status: "active",
            derivedState: "working",
            working: true,
            sessionId: "demo-flow-metal",
            delegateThread: "demo-flow-metal",
            backend: "antigravity",
            goalId: "goal-ios-shell",
            goalRevision: 1,
            goalStatus: "active",
            goalProgress: "Turn 2/10",
            proof: FlowProofRefModel(
                kind: .constellation,
                label: "Agent constellation",
                sessionId: "demo-flow-metal"
            ),
            revision: 2,
            createdAt: 1_760_000_040_000,
            updatedAt: 1_760_000_115_000
        )
        let pendingItem = FlowWorkItemModel(
            id: "work-voice-captions",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            title: "Stream live word-level captions in Voice Mode",
            status: "pending",
            derivedState: "pending",
            revision: 1,
            createdAt: 1_760_000_045_000,
            updatedAt: 1_760_000_045_000
        )
        return [readyItem, blockedItem, runningItem, pendingItem]
    }

    static var demoUnlinkedSessions: [FlowUnlinkedSessionModel] {
        [
            FlowUnlinkedSessionModel(
                sessionId: "demo-unlinked-perf",
                title: "Explore Metal command buffer pooling",
                projectName: "superspace",
                backend: "claude",
                status: "idle",
                lastActivity: 1_760_000_080_000,
                summary: "Benchmarked triple-buffered ring pools on M4 Max."
            )
        ]
    }
}
