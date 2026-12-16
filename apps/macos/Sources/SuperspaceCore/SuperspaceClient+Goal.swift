import Foundation

// MARK: - Goal Contract Models (Matches shared/types.ts GoalRecord / CreateGoalRequest / UpdateGoalRequest)

/// Opt-in blind cross-model reviewer selection for a Goal.
/// Zero hardcoded model roles — any signed-in model family can review another, or `auto` chooses fluidly.
public enum GoalVerifyBackendChoice: Equatable, Hashable, Sendable, CaseIterable {
    case off
    case auto
    case claude
    case codex
    case antigravity

    public static let orderedChoices: [GoalVerifyBackendChoice] = [
        .off, .auto, .claude, .codex, .antigravity
    ]

    public var displayLabel: String {
        switch self {
        case .off: return "Off"
        case .auto: return "Auto"
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "Gemini"
        }
    }

    /// Wire value sent to the host (`nil` when `.off`).
    public var wireValue: String? {
        switch self {
        case .off: return nil
        case .auto: return "auto"
        case .claude: return "claude"
        case .codex: return "codex"
        case .antigravity: return "antigravity"
        }
    }

    public init(wireValue: String?) {
        switch wireValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "auto": self = .auto
        case "claude": self = .claude
        case "codex": self = .codex
        case "antigravity", "gemini": self = .antigravity
        default: self = .off
        }
    }
}

/// Three-state patch field distinguishing omitted from explicit JSON `null` (`clear`) vs concrete value (`set`).
public enum GoalPatchValue<Value: Equatable & Sendable>: Equatable, Sendable {
    case omit
    case clear
    case set(Value)
}

public struct GoalCheckReceiptModel: Equatable, Sendable, Codable {
    public let command: String
    public let exitCode: Int?
    public let passed: Bool
    public let timedOut: Bool
    public let durationMs: Double
    public let diffDigest: String
    public let outputTail: String
    public let ranAt: Double

    public init(
        command: String,
        exitCode: Int? = nil,
        passed: Bool,
        timedOut: Bool = false,
        durationMs: Double = 0,
        diffDigest: String = "",
        outputTail: String = "",
        ranAt: Double = 0
    ) {
        self.command = command
        self.exitCode = exitCode
        self.passed = passed
        self.timedOut = timedOut
        self.durationMs = durationMs
        self.diffDigest = diffDigest
        self.outputTail = outputTail
        self.ranAt = ranAt
    }
}

public struct GoalAuditRecordModel: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let goalId: String
    public let round: Int
    public let auditorSessionId: String
    public let backend: String
    public let status: String
    public let verdictExcerpt: String?
    public let createdAt: Double
    public let settledAt: Double?

    public init(
        id: String,
        goalId: String,
        round: Int,
        auditorSessionId: String,
        backend: String,
        status: String,
        verdictExcerpt: String? = nil,
        createdAt: Double = 0,
        settledAt: Double? = nil
    ) {
        self.id = id
        self.goalId = goalId
        self.round = round
        self.auditorSessionId = auditorSessionId
        self.backend = backend
        self.status = status
        self.verdictExcerpt = verdictExcerpt
        self.createdAt = createdAt
        self.settledAt = settledAt
    }
}

public struct GoalRecordModel: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let sessionId: String
    public let spaceId: String
    public let objective: String
    public let verification: String
    public let constraints: String
    public let checkCommand: String?
    public let status: String
    public let maxTurns: Int
    public let turnsUsed: Int
    public let maxWallMs: Double
    public let verifyBackend: String?
    public let resolvedVerifyBackend: String?
    public let verifyProfile: String?
    public let verifyRoundsUsed: Int
    public let maxVerifyRounds: Int
    public let activeAuditSessionId: String?
    public let lastCheck: GoalCheckReceiptModel?
    public let stagnantTurns: Int
    public let revision: Int
    public let summary: String?
    public let pauseReason: String?
    public let createdBy: String
    public let createdAt: Double
    public let updatedAt: Double
    public let completedAt: Double?
    public let audits: [GoalAuditRecordModel]

    private enum CodingKeys: String, CodingKey {
        case id, sessionId, spaceId, objective, verification, constraints, checkCommand
        case status, maxTurns, turnsUsed, maxWallMs
        case verifyBackend, resolvedVerifyBackend, verifyProfile
        case verifyRoundsUsed, maxVerifyRounds, activeAuditSessionId, lastCheck
        case stagnantTurns, revision, summary, pauseReason
        case createdBy, createdAt, updatedAt, completedAt, audits
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        self.spaceId = try c.decodeIfPresent(String.self, forKey: .spaceId) ?? "main"
        self.objective = try c.decodeIfPresent(String.self, forKey: .objective) ?? ""
        self.verification = try c.decodeIfPresent(String.self, forKey: .verification) ?? ""
        self.constraints = try c.decodeIfPresent(String.self, forKey: .constraints) ?? ""
        self.checkCommand = try c.decodeIfPresent(String.self, forKey: .checkCommand)
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? "active"
        self.maxTurns = try c.decodeIfPresent(Int.self, forKey: .maxTurns) ?? 10
        self.turnsUsed = try c.decodeIfPresent(Int.self, forKey: .turnsUsed) ?? 0
        self.maxWallMs = try c.decodeIfPresent(Double.self, forKey: .maxWallMs) ?? 0
        self.verifyBackend = try c.decodeIfPresent(String.self, forKey: .verifyBackend)
        self.resolvedVerifyBackend = try c.decodeIfPresent(String.self, forKey: .resolvedVerifyBackend)
        self.verifyProfile = try c.decodeIfPresent(String.self, forKey: .verifyProfile)
        self.verifyRoundsUsed = try c.decodeIfPresent(Int.self, forKey: .verifyRoundsUsed) ?? 0
        self.maxVerifyRounds = try c.decodeIfPresent(Int.self, forKey: .maxVerifyRounds) ?? 0
        self.activeAuditSessionId = try c.decodeIfPresent(String.self, forKey: .activeAuditSessionId)
        self.lastCheck = try c.decodeIfPresent(GoalCheckReceiptModel.self, forKey: .lastCheck)
        self.stagnantTurns = try c.decodeIfPresent(Int.self, forKey: .stagnantTurns) ?? 0
        self.revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary)
        self.pauseReason = try c.decodeIfPresent(String.self, forKey: .pauseReason)
        self.createdBy = try c.decodeIfPresent(String.self, forKey: .createdBy) ?? "human"
        self.createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        self.updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? 0
        self.completedAt = try c.decodeIfPresent(Double.self, forKey: .completedAt)
        self.audits = try c.decodeIfPresent([GoalAuditRecordModel].self, forKey: .audits) ?? []
    }
}

public struct GoalActionResult: Equatable, Sendable {
    public let ok: Bool
    public let goal: GoalRecordModel?
    public let statusCode: Int
    public let message: String

    public init(ok: Bool, goal: GoalRecordModel? = nil, statusCode: Int = 0, message: String = "") {
        self.ok = ok
        self.goal = goal
        self.statusCode = statusCode
        self.message = message
    }
}

private struct GoalResponseEnvelope: Decodable {
    let goal: GoalRecordModel?
    let error: String?
}

// MARK: - Goal Client API Extension (100% AppKit-Free)

public extension SuperspaceClient {
    /// Generates a unique per-submission idempotency client id for `POST /api/sessions/:id/goal`
    /// matching server `clientIdOf` (`/^[\w-]{8,64}$/`).
    static func makeGoalClientId() -> String {
        "native-goal-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())"
    }

    /// Builds the canonical JSON payload for `POST /api/sessions/:id/goal`.
    static func buildCreateGoalPayload(
        objective: String,
        checkCommand: String? = nil,
        maxTurns: Int? = nil,
        verifyBackend: GoalVerifyBackendChoice = .off,
        clientId: String? = nil
    ) -> [String: Any] {
        var body: [String: Any] = [
            "objective": objective.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
        if let rawCmd = checkCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCmd.isEmpty {
            body["checkCommand"] = rawCmd
        }
        if let maxTurns, maxTurns > 0 {
            body["maxTurns"] = maxTurns
        }
        if let wire = verifyBackend.wireValue {
            body["verifyBackend"] = wire
        }
        if let rawCid = clientId?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCid.isEmpty {
            body["clientId"] = rawCid
        } else {
            body["clientId"] = makeGoalClientId()
        }
        return body
    }

    /// Builds the canonical JSON payload for `PATCH /api/goals/:id`, carefully distinguishing
    /// `.omit` (field absent) from `.clear` (explicit JSON `null`) vs `.set(...)`.
    static func buildUpdateGoalPayload(
        verifyBackend: GoalPatchValue<GoalVerifyBackendChoice> = .omit,
        checkCommand: GoalPatchValue<String> = .omit,
        addTurns: Int? = nil,
        expectedRevision: Int? = nil
    ) -> [String: Any] {
        var body: [String: Any] = [:]

        switch verifyBackend {
        case .omit:
            break
        case .clear:
            body["verifyBackend"] = NSNull()
        case .set(let choice):
            if let wire = choice.wireValue {
                body["verifyBackend"] = wire
            } else {
                body["verifyBackend"] = NSNull()
            }
        }

        switch checkCommand {
        case .omit:
            break
        case .clear:
            body["checkCommand"] = NSNull()
        case .set(let cmd):
            let trimmed = cmd.trimmingCharacters(in: .whitespacesAndNewlines)
            body["checkCommand"] = trimmed.isEmpty ? NSNull() : trimmed
        }

        if let addTurns, addTurns > 0 {
            body["addTurns"] = addTurns
        }
        if let expectedRevision {
            body["expectedRevision"] = expectedRevision
        }
        return body
    }

    /// Encodes a Goal payload dictionary to deterministic JSON data (sorted keys for predictable tests).
    static func encodeGoalPayloadJSON(_ payload: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(payload) else { return nil }
        return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    /// Creates and launches an autonomous Goal on `sessionId` via `POST /api/sessions/:id/goal`.
    @discardableResult
    func createGoal(
        sessionId: String,
        objective: String,
        checkCommand: String? = nil,
        maxTurns: Int? = 10,
        verifyBackend: GoalVerifyBackendChoice = .off,
        clientId: String? = nil,
        expectedHostGen: UInt64? = nil
    ) async -> GoalActionResult {
        let trimmedObj = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sessionId.isEmpty else {
            return GoalActionResult(ok: false, message: "Select a thread before starting a Goal.")
        }
        guard !trimmedObj.isEmpty else {
            return GoalActionResult(ok: false, message: "Enter an objective for the Goal.")
        }

        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return GoalActionResult(ok: false, message: "Host changed before starting Goal.")
        }
        guard let encodedSid = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/sessions/\(encodedSid)/goal", relativeTo: snap.context.baseURL) else {
            return GoalActionResult(ok: false, message: "Invalid session identifier.")
        }

        let body = Self.buildCreateGoalPayload(
            objective: trimmedObj,
            checkCommand: checkCommand,
            maxTurns: maxTurns,
            verifyBackend: verifyBackend,
            clientId: clientId
        )
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: snap.context)

        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(GoalResponseEnvelope.self, from: data)
            if (200..<300).contains(code) {
                if currentHostSwitchGen == hostGen {
                    fetchOrchestration(sessionId: sessionId)
                    _ = await fetchFlowSnapshot()
                }
                return GoalActionResult(ok: true, goal: decoded?.goal, statusCode: code, message: "Goal started")
            }
            let errMsg = Self.extractGoalError(data: data, decodedError: decoded?.error, fallback: "Couldn’t start Goal (HTTP \(code))")
            return GoalActionResult(ok: false, goal: nil, statusCode: code, message: errMsg)
        } catch {
            return GoalActionResult(ok: false, goal: nil, statusCode: 0, message: "Couldn’t reach host to start Goal.")
        }
    }

    /// Patches a live or exhausted Goal via `PATCH /api/goals/:id`.
    /// Supports explicitly clearing `verifyBackend` or `checkCommand` (`null`) vs omitting them,
    /// as well as granting extra turns (`addTurns`).
    @discardableResult
    func updateGoal(
        goalId: String,
        verifyBackend: GoalPatchValue<GoalVerifyBackendChoice> = .omit,
        checkCommand: GoalPatchValue<String> = .omit,
        addTurns: Int? = nil,
        expectedRevision: Int? = nil,
        expectedHostGen: UInt64? = nil
    ) async -> GoalActionResult {
        guard !goalId.isEmpty else {
            return GoalActionResult(ok: false, message: "Missing Goal identifier.")
        }
        let body = Self.buildUpdateGoalPayload(
            verifyBackend: verifyBackend,
            checkCommand: checkCommand,
            addTurns: addTurns,
            expectedRevision: expectedRevision
        )
        guard !body.isEmpty else {
            return GoalActionResult(ok: false, message: "No Goal changes provided.")
        }

        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return GoalActionResult(ok: false, message: "Host changed before updating Goal.")
        }
        guard let encodedGoal = Self.encodePathSegment(goalId),
              let url = URL(string: "/api/goals/\(encodedGoal)", relativeTo: snap.context.baseURL) else {
            return GoalActionResult(ok: false, message: "Invalid Goal identifier.")
        }

        let req = Self.makeAuthenticatedPatch(url: url, body: body, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(GoalResponseEnvelope.self, from: data)
            if (200..<300).contains(code) {
                if currentHostSwitchGen == hostGen {
                    if let sid = decoded?.goal?.sessionId ?? currentActiveSessionId, !sid.isEmpty {
                        fetchOrchestration(sessionId: sid)
                    }
                    _ = await fetchFlowSnapshot()
                }
                return GoalActionResult(ok: true, goal: decoded?.goal, statusCode: code, message: "Goal updated")
            }
            if code == 409 && currentHostSwitchGen == hostGen {
                _ = await fetchFlowSnapshot()
            }
            let errMsg = Self.extractGoalError(data: data, decodedError: decoded?.error, fallback: "Couldn’t update Goal (HTTP \(code))")
            return GoalActionResult(ok: false, goal: nil, statusCode: code, message: errMsg)
        } catch {
            return GoalActionResult(ok: false, goal: nil, statusCode: 0, message: "Couldn’t reach host to update Goal.")
        }
    }

    /// Resumes a paused or blocked Goal via `POST /api/goals/:id/resume`.
    @discardableResult
    func resumeGoal(
        goalId: String,
        expectedRevision: Int? = nil,
        expectedHostGen: UInt64? = nil
    ) async -> GoalActionResult {
        await performGoalLifecycleAction(
            goalId: goalId,
            action: "resume",
            expectedRevision: expectedRevision,
            expectedHostGen: expectedHostGen
        )
    }

    /// Stops an open Goal via `POST /api/goals/:id/stop`.
    @discardableResult
    func stopGoal(
        goalId: String,
        expectedRevision: Int? = nil,
        expectedHostGen: UInt64? = nil
    ) async -> GoalActionResult {
        await performGoalLifecycleAction(
            goalId: goalId,
            action: "stop",
            expectedRevision: expectedRevision,
            expectedHostGen: expectedHostGen
        )
    }

    /// Determines whether `continueGoalWithExtraTurns` should chain `POST /api/goals/:id/resume`
    /// after `PATCH /api/goals/:id`. Only chains when the original card explicitly required resume
    /// (`paused` / `needs_human`), the Goal is still paused/blocked, AND the server incremented
    /// revision by exactly +1 (never overriding a concurrent human pause).
    static func shouldChainResumeAfterExtend(
        shouldChainResume: Bool,
        expectedRevision: Int,
        updatedGoal: GoalRecordModel?
    ) -> Bool {
        guard shouldChainResume, let updated = updatedGoal else { return false }
        guard updated.status == "paused" || updated.status == "needs_human" else { return false }
        return updated.revision == expectedRevision + 1
    }

    /// Formats the actual host-reported turn budget after extending a Goal (honest when clamped at 50).
    static func formatExtendedTurnsStatus(goal: GoalRecordModel?, requestedAddTurns: Int, resumed: Bool = false) -> String {
        if let goal {
            return resumed
                ? "Budget extended to \(goal.maxTurns) turns & resumed"
                : "Budget extended to \(goal.maxTurns) turns"
        }
        return "Added +\(requestedAddTurns) turns"
    }

    /// Grants `+addTurns` via `PATCH /api/goals/:id`; if `shouldChainResume == true` (for `paused`/`needs_human`,
    /// never for `exhausted` which the host auto-resumes) AND the server advanced revision by exactly +1,
    /// follows up with `resumeGoal` and surfaces any resume error honestly.
    @discardableResult
    func continueGoalWithExtraTurns(
        goalId: String,
        addTurns: Int = 5,
        expectedRevision: Int,
        shouldChainResume: Bool,
        expectedHostGen: UInt64? = nil
    ) async -> GoalActionResult {
        let patchRes = await updateGoal(
            goalId: goalId,
            addTurns: addTurns,
            expectedRevision: expectedRevision,
            expectedHostGen: expectedHostGen
        )
        guard patchRes.ok else { return patchRes }
        if Self.shouldChainResumeAfterExtend(
            shouldChainResume: shouldChainResume,
            expectedRevision: expectedRevision,
            updatedGoal: patchRes.goal
        ), let updated = patchRes.goal {
            let resumeRes = await resumeGoal(
                goalId: goalId,
                expectedRevision: updated.revision,
                expectedHostGen: expectedHostGen
            )
            if !resumeRes.ok {
                return GoalActionResult(
                    ok: false,
                    goal: updated,
                    statusCode: resumeRes.statusCode,
                    message: "Budget extended to \(updated.maxTurns) turns, but couldn’t resume: \(resumeRes.message)"
                )
            }
            let finalGoal = resumeRes.goal ?? updated
            return GoalActionResult(
                ok: true,
                goal: finalGoal,
                statusCode: resumeRes.statusCode,
                message: Self.formatExtendedTurnsStatus(goal: finalGoal, requestedAddTurns: addTurns, resumed: true)
            )
        }
        return GoalActionResult(
            ok: true,
            goal: patchRes.goal,
            statusCode: patchRes.statusCode,
            message: Self.formatExtendedTurnsStatus(goal: patchRes.goal, requestedAddTurns: addTurns, resumed: false)
        )
    }

    private func performGoalLifecycleAction(
        goalId: String,
        action: String,
        expectedRevision: Int?,
        expectedHostGen: UInt64?
    ) async -> GoalActionResult {
        guard !goalId.isEmpty, ["pause", "resume", "stop"].contains(action) else {
            return GoalActionResult(ok: false, message: "Invalid Goal action.")
        }
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return GoalActionResult(ok: false, message: "Host changed before Goal action.")
        }
        guard let encodedGoal = Self.encodePathSegment(goalId),
              let url = URL(string: "/api/goals/\(encodedGoal)/\(action)", relativeTo: snap.context.baseURL) else {
            return GoalActionResult(ok: false, message: "Invalid Goal identifier.")
        }

        var body: [String: Any] = [:]
        if let expectedRevision {
            body["revision"] = expectedRevision
        }
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: snap.context)

        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(GoalResponseEnvelope.self, from: data)
            if (200..<300).contains(code) {
                if currentHostSwitchGen == hostGen {
                    if let sid = decoded?.goal?.sessionId ?? currentActiveSessionId, !sid.isEmpty {
                        fetchOrchestration(sessionId: sid)
                    }
                    _ = await fetchFlowSnapshot()
                }
                let okMsg: String = {
                    switch action {
                    case "resume": return "Goal resumed"
                    case "stop": return "Goal stopped"
                    case "pause": return "Goal paused"
                    default: return "Goal updated"
                    }
                }()
                return GoalActionResult(ok: true, goal: decoded?.goal, statusCode: code, message: okMsg)
            }
            if code == 409 && currentHostSwitchGen == hostGen {
                _ = await fetchFlowSnapshot()
            }
            let errMsg = Self.extractGoalError(
                data: data,
                decodedError: decoded?.error,
                fallback: code == 409 ? "Goal changed — refreshed status" : "Goal action failed (HTTP \(code))"
            )
            return GoalActionResult(ok: false, goal: nil, statusCode: code, message: errMsg)
        } catch {
            return GoalActionResult(ok: false, goal: nil, statusCode: 0, message: "Couldn’t reach host for Goal action.")
        }
    }

    private static func extractGoalError(data: Data, decodedError: String?, fallback: String) -> String {
        if let err = decodedError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
            return err
        }
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let err = (obj["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !err.isEmpty {
            return err
        }
        return fallback
    }
}
