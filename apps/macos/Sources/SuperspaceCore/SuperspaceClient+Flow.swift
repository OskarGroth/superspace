import Foundation

// MARK: - Structured Decision Card Payload (Matches shared/types.ts DecisionPayload)

public struct DecisionOptionModel: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let label: String
    public let description: String?
    public let recommended: Bool

    public init(
        id: String,
        label: String,
        description: String? = nil,
        recommended: Bool = false
    ) {
        self.id = id
        self.label = label
        self.description = description
        self.recommended = recommended
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, description, recommended
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.label = try c.decode(String.self, forKey: .label)
        let rawDesc = try c.decodeIfPresent(String.self, forKey: .description)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.description = (rawDesc?.isEmpty == false) ? rawDesc : nil
        self.recommended = try c.decodeIfPresent(Bool.self, forKey: .recommended) ?? false
    }
}

public struct DecisionPayloadModel: Equatable, Sendable, Codable {
    public let question: String
    public let reason: String?
    public let options: [DecisionOptionModel]
    public let artifactId: String?
    public let sessionIds: [String]?
    public let selectedOptionId: String?
    public let customNote: String?
    public let resolvedAt: Double?
    public let resolvedBy: String?
    public let withdrawnAt: Double?
    public let withdrawnReason: String?
    public let withdrawnBy: String?

    public init(
        question: String,
        reason: String? = nil,
        options: [DecisionOptionModel],
        artifactId: String? = nil,
        sessionIds: [String]? = nil,
        selectedOptionId: String? = nil,
        customNote: String? = nil,
        resolvedAt: Double? = nil,
        resolvedBy: String? = nil,
        withdrawnAt: Double? = nil,
        withdrawnReason: String? = nil,
        withdrawnBy: String? = nil
    ) {
        self.question = question
        self.reason = reason
        self.options = options
        self.artifactId = artifactId
        self.sessionIds = sessionIds
        self.selectedOptionId = selectedOptionId
        self.customNote = customNote
        self.resolvedAt = resolvedAt
        self.resolvedBy = resolvedBy
        self.withdrawnAt = withdrawnAt
        self.withdrawnReason = withdrawnReason
        self.withdrawnBy = withdrawnBy
    }

    public static func parse(from content: String) -> DecisionPayloadModel? {
        guard let data = content.data(using: .utf8), !data.isEmpty else { return nil }
        guard let decoded = try? JSONDecoder().decode(DecisionPayloadModel.self, from: data) else {
            return nil
        }
        let q = decoded.question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !decoded.options.isEmpty else { return nil }
        return decoded
    }
}

// MARK: - Adaptive Surface Flow Models (Matches shared/types.ts FlowSnapshot)

public enum FlowItemKind: Equatable, Sendable, Codable {
    case approval
    case plan
    case question
    case goal
    case decision
    case hold
    case outcome
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .approval: return "approval"
        case .plan: return "plan"
        case .question: return "question"
        case .goal: return "goal"
        case .decision: return "decision"
        case .hold: return "hold"
        case .outcome: return "outcome"
        case .unknown(let value): return value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "approval": self = .approval
        case "plan": self = .plan
        case "question": self = .question
        case "goal": self = .goal
        case "decision": self = .decision
        case "hold": self = .hold
        case "outcome": self = .outcome
        default: self = .unknown(rawValue)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = try c.decode(String.self)
        self = FlowItemKind(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(self.rawValue)
    }
}

public enum FlowProofKind: Equatable, Sendable, Codable {
    case diffs
    case branchDiffs
    case pullRequest
    case artifact
    case swiftui
    case simulator
    case preview
    case constellation
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .diffs: return "diffs"
        case .branchDiffs: return "branchDiffs"
        case .pullRequest: return "pullRequest"
        case .artifact: return "artifact"
        case .swiftui: return "swiftui"
        case .simulator: return "simulator"
        case .preview: return "preview"
        case .constellation: return "constellation"
        case .unknown(let value): return value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "diffs": self = .diffs
        case "branchDiffs": self = .branchDiffs
        case "pullRequest": self = .pullRequest
        case "artifact": self = .artifact
        case "swiftui": self = .swiftui
        case "simulator": self = .simulator
        case "preview": self = .preview
        case "constellation": self = .constellation
        default: self = .unknown(rawValue)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = try c.decode(String.self)
        self = FlowProofKind(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(self.rawValue)
    }
}

public struct FlowProofRefModel: Equatable, Sendable, Codable {
    public let kind: FlowProofKind
    public let label: String
    public let sessionId: String
    public let artifactId: String?
    public let artifactKind: String?
    public let port: Int?
    public let url: String?

    public init(
        kind: FlowProofKind,
        label: String,
        sessionId: String,
        artifactId: String? = nil,
        artifactKind: String? = nil,
        port: Int? = nil,
        url: String? = nil
    ) {
        self.kind = kind
        self.label = label
        self.sessionId = sessionId
        self.artifactId = artifactId
        self.artifactKind = artifactKind
        self.port = port
        self.url = url
    }
}

public struct FlowItemModel: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let kind: FlowItemKind
    public let sessionId: String
    public let sessionTitle: String
    public let projectName: String
    public let backend: String?
    public let revision: String
    public let title: String
    public let summary: String
    public let createdAt: Double
    public let defaultToNo: Bool?
    public let requestId: String?
    public let artifactId: String?
    public let workId: String?
    public let goalId: String?
    public let goalRevision: Int?
    public let goalStatus: String?
    public let goalVerified: Bool?
    public let goalCheckPassed: Bool?
    public let goalCheckCommand: String?
    public let goalCheckOutput: String?
    public let goalAuditVerdict: String?
    public let goalAuditBackend: String?
    public let goalProgress: String?
    public let goalCanResume: Bool?
    public let proof: FlowProofRefModel?
    public let snoozedUntil: Double?

    public init(
        id: String,
        kind: FlowItemKind,
        sessionId: String,
        sessionTitle: String,
        projectName: String,
        backend: String? = nil,
        revision: String,
        title: String,
        summary: String,
        createdAt: Double,
        defaultToNo: Bool? = nil,
        requestId: String? = nil,
        artifactId: String? = nil,
        workId: String? = nil,
        goalId: String? = nil,
        goalRevision: Int? = nil,
        goalStatus: String? = nil,
        goalVerified: Bool? = nil,
        goalCheckPassed: Bool? = nil,
        goalCheckCommand: String? = nil,
        goalCheckOutput: String? = nil,
        goalAuditVerdict: String? = nil,
        goalAuditBackend: String? = nil,
        goalProgress: String? = nil,
        goalCanResume: Bool? = nil,
        proof: FlowProofRefModel? = nil,
        snoozedUntil: Double? = nil
    ) {
        self.id = id
        self.kind = kind
        self.sessionId = sessionId
        self.sessionTitle = sessionTitle
        self.projectName = projectName
        self.backend = backend
        self.revision = revision
        self.title = title
        self.summary = summary
        self.createdAt = createdAt
        self.defaultToNo = defaultToNo
        self.requestId = requestId
        self.artifactId = artifactId
        self.workId = workId
        self.goalId = goalId
        self.goalRevision = goalRevision
        self.goalStatus = goalStatus
        self.goalVerified = goalVerified
        self.goalCheckPassed = goalCheckPassed
        self.goalCheckCommand = goalCheckCommand
        self.goalCheckOutput = goalCheckOutput
        self.goalAuditVerdict = goalAuditVerdict
        self.goalAuditBackend = goalAuditBackend
        self.goalProgress = goalProgress
        self.goalCanResume = goalCanResume
        self.proof = proof
        self.snoozedUntil = snoozedUntil
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, sessionId, sessionTitle, projectName, backend, revision
        case title, summary, createdAt, defaultToNo, requestId, artifactId, workId
        case goalId, goalRevision, goalStatus, goalVerified, goalCheckPassed
        case goalCheckCommand, goalCheckOutput, goalAuditVerdict, goalAuditBackend
        case goalProgress, goalCanResume, proof, snoozedUntil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.kind = try c.decode(FlowItemKind.self, forKey: .kind)
        self.sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        self.sessionTitle = try c.decodeIfPresent(String.self, forKey: .sessionTitle) ?? "Session"
        self.projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? "workspace"
        self.backend = try c.decodeIfPresent(String.self, forKey: .backend)
        if let strRev = try? c.decode(String.self, forKey: .revision) {
            self.revision = strRev
        } else if let intRev = try? c.decode(Int.self, forKey: .revision) {
            self.revision = String(intRev)
        } else {
            self.revision = "1"
        }
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        self.createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        self.defaultToNo = try c.decodeIfPresent(Bool.self, forKey: .defaultToNo)
        self.requestId = try c.decodeIfPresent(String.self, forKey: .requestId)
        self.artifactId = try c.decodeIfPresent(String.self, forKey: .artifactId)
        self.workId = try c.decodeIfPresent(String.self, forKey: .workId)
        self.goalId = try c.decodeIfPresent(String.self, forKey: .goalId)
        self.goalRevision = try c.decodeIfPresent(Int.self, forKey: .goalRevision)
        self.goalStatus = try c.decodeIfPresent(String.self, forKey: .goalStatus)
        self.goalVerified = try c.decodeIfPresent(Bool.self, forKey: .goalVerified)
        self.goalCheckPassed = try c.decodeIfPresent(Bool.self, forKey: .goalCheckPassed)
        self.goalCheckCommand = try c.decodeIfPresent(String.self, forKey: .goalCheckCommand)
        self.goalCheckOutput = try c.decodeIfPresent(String.self, forKey: .goalCheckOutput)
        self.goalAuditVerdict = try c.decodeIfPresent(String.self, forKey: .goalAuditVerdict)
        self.goalAuditBackend = try c.decodeIfPresent(String.self, forKey: .goalAuditBackend)
        self.goalProgress = try c.decodeIfPresent(String.self, forKey: .goalProgress)
        self.goalCanResume = try c.decodeIfPresent(Bool.self, forKey: .goalCanResume)
        self.proof = try c.decodeIfPresent(FlowProofRefModel.self, forKey: .proof)
        self.snoozedUntil = try c.decodeIfPresent(Double.self, forKey: .snoozedUntil)
    }
}

public enum FlowStreamState: String, Equatable, Sendable, Codable {
    case needsYou = "needs_you"
    case working
    case ready
    case idle
}

public struct FlowStreamModel: Identifiable, Equatable, Sendable, Codable {
    public var id: String { sessionId }
    public let sessionId: String
    public let title: String
    public let projectName: String
    public let backend: String?
    public let state: FlowStreamState
    public let summary: String
    public let ephemeralStep: String?
    public let workerCount: Int
    public let activeWorkers: Int
    public let needsYouCount: Int
    public let openDecisionCount: Int
    public let goalObjective: String?
    public let goalProgress: String?
    public let proof: FlowProofRefModel?
    public let lastActivity: Double
    public let workId: String?
    public let canBlindAudit: Bool

    public init(
        sessionId: String,
        title: String,
        projectName: String,
        backend: String? = nil,
        state: FlowStreamState,
        summary: String,
        ephemeralStep: String? = nil,
        workerCount: Int = 1,
        activeWorkers: Int = 0,
        needsYouCount: Int = 0,
        openDecisionCount: Int = 0,
        goalObjective: String? = nil,
        goalProgress: String? = nil,
        proof: FlowProofRefModel? = nil,
        lastActivity: Double = 0,
        workId: String? = nil,
        canBlindAudit: Bool = false
    ) {
        self.sessionId = sessionId
        self.title = title
        self.projectName = projectName
        self.backend = backend
        self.state = state
        self.summary = summary
        self.ephemeralStep = ephemeralStep
        self.workerCount = workerCount
        self.activeWorkers = activeWorkers
        self.needsYouCount = needsYouCount
        self.openDecisionCount = openDecisionCount
        self.goalObjective = goalObjective
        self.goalProgress = goalProgress
        self.proof = proof
        self.lastActivity = lastActivity
        self.workId = workId
        self.canBlindAudit = canBlindAudit
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId, title, projectName, backend, state, summary, ephemeralStep
        case workerCount, activeWorkers, needsYouCount, openDecisionCount
        case goalObjective, goalProgress, proof, lastActivity, workId, canBlindAudit
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionId = try c.decode(String.self, forKey: .sessionId)
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Workstream"
        self.projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? "workspace"
        self.backend = try c.decodeIfPresent(String.self, forKey: .backend)
        self.state = try c.decodeIfPresent(FlowStreamState.self, forKey: .state) ?? .idle
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        self.ephemeralStep = try c.decodeIfPresent(String.self, forKey: .ephemeralStep)
        self.workerCount = try c.decodeIfPresent(Int.self, forKey: .workerCount) ?? 1
        self.activeWorkers = try c.decodeIfPresent(Int.self, forKey: .activeWorkers) ?? 0
        self.needsYouCount = try c.decodeIfPresent(Int.self, forKey: .needsYouCount) ?? 0
        self.openDecisionCount = try c.decodeIfPresent(Int.self, forKey: .openDecisionCount) ?? 0
        self.goalObjective = try c.decodeIfPresent(String.self, forKey: .goalObjective)
        self.goalProgress = try c.decodeIfPresent(String.self, forKey: .goalProgress)
        self.proof = try c.decodeIfPresent(FlowProofRefModel.self, forKey: .proof)
        self.lastActivity = try c.decodeIfPresent(Double.self, forKey: .lastActivity) ?? 0
        self.workId = try c.decodeIfPresent(String.self, forKey: .workId)
        self.canBlindAudit = try c.decodeIfPresent(Bool.self, forKey: .canBlindAudit) ?? false
    }
}

// MARK: - Canonical Work Ledger Flow Projection Models (Matches shared/types.ts FlowWorkItem)

public struct WorkLinkModel: Equatable, Sendable, Codable {
    public let workId: String
    public let kind: String
    public let target: String
    public let role: String
    public let version: String?
    public let createdBy: String
    public let createdAt: Double

    public init(
        workId: String,
        kind: String,
        target: String,
        role: String = "linked",
        version: String? = nil,
        createdBy: String = "owner",
        createdAt: Double = 0
    ) {
        self.workId = workId
        self.kind = kind
        self.target = target
        self.role = role
        self.version = version
        self.createdBy = createdBy
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case workId, kind, target, role, version, createdBy, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.workId = try c.decodeIfPresent(String.self, forKey: .workId) ?? ""
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "artifact"
        self.target = try c.decodeIfPresent(String.self, forKey: .target) ?? ""
        self.role = try c.decodeIfPresent(String.self, forKey: .role) ?? "linked"
        self.version = try c.decodeIfPresent(String.self, forKey: .version)
        self.createdBy = try c.decodeIfPresent(String.self, forKey: .createdBy) ?? "owner"
        self.createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
    }
}

public struct FlowWorkProofModel: Equatable, Sendable, Codable {
    public let kind: String
    public let label: String
    public let sessionId: String?
    public let artifactId: String?
    public let artifactKind: String?
    public let port: Int?
    public let target: String?
    public let version: String?

    public init(
        kind: String,
        label: String,
        sessionId: String? = nil,
        artifactId: String? = nil,
        artifactKind: String? = nil,
        port: Int? = nil,
        target: String? = nil,
        version: String? = nil
    ) {
        self.kind = kind
        self.label = label
        self.sessionId = sessionId
        self.artifactId = artifactId
        self.artifactKind = artifactKind
        self.port = port
        self.target = target
        self.version = version
    }

    private enum CodingKeys: String, CodingKey {
        case kind, label, sessionId, artifactId, artifactKind, port, target, version
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "artifact"
        self.label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        self.sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        self.artifactId = try c.decodeIfPresent(String.self, forKey: .artifactId)
        self.artifactKind = try c.decodeIfPresent(String.self, forKey: .artifactKind)
        self.port = try c.decodeIfPresent(Int.self, forKey: .port)
        self.target = try c.decodeIfPresent(String.self, forKey: .target)
        self.version = try c.decodeIfPresent(String.self, forKey: .version)
    }
}

public struct FlowWorkBlockingDependencyModel: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let title: String
    public let status: String
    public let archived: Bool?

    public init(id: String, title: String, status: String = "pending", archived: Bool? = nil) {
        self.id = id
        self.title = title
        self.status = status
        self.archived = archived
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, status, archived
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Untitled work"
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? "pending"
        self.archived = try c.decodeIfPresent(Bool.self, forKey: .archived)
    }
}

public struct FlowWorkItemModel: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let spaceId: String
    public let kind: String
    public let projectKey: String?
    public let projectName: String
    public let parentId: String?
    public let milestoneId: String?
    public let milestoneTitle: String?
    public let title: String
    public let description: String?
    public let status: String
    public let derivedState: String
    public let verified: Bool?
    public let stale: Bool?
    public let snoozedUntil: Double?
    public let snoozeVersion: Int?
    public let needsYouCount: Int
    public let working: Bool
    public let ephemeralStep: String?
    public let activeBackends: [String]?
    public let activeWorkerCount: Int?
    public let stuck: Bool?
    public let stuckReason: String?
    public let isDownstreamBlockedOnly: Bool?
    public let milestoneTotalCount: Int?
    public let milestoneDoneCount: Int?
    public let milestoneCompleted: Bool?
    public let blockingDependencies: [FlowWorkBlockingDependencyModel]?

    public var isMilestone: Bool { kind == "milestone" }
    public let sessionId: String?
    public let delegateThread: String?
    public let backend: String?
    public let goalId: String?
    public let goalRevision: Int?
    public let goalStatus: String?
    public let goalCheckPassed: Bool?
    public let goalCheckCommand: String?
    public let goalCheckOutput: String?
    public let goalAuditVerdict: String?
    public let goalAuditBackend: String?
    public let goalProgress: String?
    public let goalCanResume: Bool?
    public let hasUnlandedWorktree: Bool?
    public let worktreePath: String?
    public let proofs: [FlowWorkProofModel]
    public let proof: FlowProofRefModel?
    public let dependsOn: [String]
    public let outcomeNote: String?
    public let blockedNote: String?
    public let revision: Int
    public let shippedAt: Double?
    public let shippedBy: String?
    public let archivedAt: Double?
    public let createdAt: Double
    public let updatedAt: Double
    public let subItems: [FlowWorkItemModel]
    public let links: [WorkLinkModel]

    public init(
        id: String,
        spaceId: String = "main",
        kind: String = "task",
        projectKey: String? = nil,
        projectName: String = "Workspace",
        parentId: String? = nil,
        milestoneId: String? = nil,
        milestoneTitle: String? = nil,
        title: String,
        description: String? = nil,
        status: String = "pending",
        derivedState: String = "pending",
        verified: Bool? = nil,
        stale: Bool? = nil,
        snoozedUntil: Double? = nil,
        snoozeVersion: Int? = nil,
        needsYouCount: Int = 0,
        working: Bool = false,
        ephemeralStep: String? = nil,
        activeBackends: [String]? = nil,
        activeWorkerCount: Int? = nil,
        stuck: Bool? = nil,
        stuckReason: String? = nil,
        isDownstreamBlockedOnly: Bool? = nil,
        milestoneTotalCount: Int? = nil,
        milestoneDoneCount: Int? = nil,
        milestoneCompleted: Bool? = nil,
        blockingDependencies: [FlowWorkBlockingDependencyModel]? = nil,
        sessionId: String? = nil,
        delegateThread: String? = nil,
        backend: String? = nil,
        goalId: String? = nil,
        goalRevision: Int? = nil,
        goalStatus: String? = nil,
        goalCheckPassed: Bool? = nil,
        goalCheckCommand: String? = nil,
        goalCheckOutput: String? = nil,
        goalAuditVerdict: String? = nil,
        goalAuditBackend: String? = nil,
        goalProgress: String? = nil,
        goalCanResume: Bool? = nil,
        hasUnlandedWorktree: Bool? = nil,
        worktreePath: String? = nil,
        proofs: [FlowWorkProofModel] = [],
        proof: FlowProofRefModel? = nil,
        dependsOn: [String] = [],
        outcomeNote: String? = nil,
        blockedNote: String? = nil,
        revision: Int = 1,
        shippedAt: Double? = nil,
        shippedBy: String? = nil,
        archivedAt: Double? = nil,
        createdAt: Double = 0,
        updatedAt: Double = 0,
        subItems: [FlowWorkItemModel] = [],
        links: [WorkLinkModel] = []
    ) {
        self.id = id
        self.spaceId = spaceId
        self.kind = kind
        self.projectKey = projectKey
        self.projectName = projectName
        self.parentId = parentId
        self.milestoneId = milestoneId
        self.milestoneTitle = milestoneTitle
        self.title = title
        self.description = description
        self.status = status
        self.derivedState = derivedState
        self.verified = verified
        self.stale = stale
        self.snoozedUntil = snoozedUntil
        self.snoozeVersion = snoozeVersion
        self.needsYouCount = needsYouCount
        self.working = working
        self.ephemeralStep = ephemeralStep
        self.activeBackends = activeBackends
        self.activeWorkerCount = activeWorkerCount
        self.stuck = stuck
        self.stuckReason = stuckReason
        self.isDownstreamBlockedOnly = isDownstreamBlockedOnly
        self.milestoneTotalCount = milestoneTotalCount
        self.milestoneDoneCount = milestoneDoneCount
        self.milestoneCompleted = milestoneCompleted
        self.blockingDependencies = blockingDependencies
        self.sessionId = sessionId
        self.delegateThread = delegateThread
        self.backend = backend
        self.goalId = goalId
        self.goalRevision = goalRevision
        self.goalStatus = goalStatus
        self.goalCheckPassed = goalCheckPassed
        self.goalCheckCommand = goalCheckCommand
        self.goalCheckOutput = goalCheckOutput
        self.goalAuditVerdict = goalAuditVerdict
        self.goalAuditBackend = goalAuditBackend
        self.goalProgress = goalProgress
        self.goalCanResume = goalCanResume
        self.hasUnlandedWorktree = hasUnlandedWorktree
        self.worktreePath = worktreePath
        self.proofs = proofs
        self.proof = proof
        self.dependsOn = dependsOn
        self.outcomeNote = outcomeNote
        self.blockedNote = blockedNote
        self.revision = revision
        self.shippedAt = shippedAt
        self.shippedBy = shippedBy
        self.archivedAt = archivedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.subItems = subItems
        self.links = links
    }

    private enum CodingKeys: String, CodingKey {
        case id, spaceId, kind, projectKey, projectName, parentId, milestoneId, milestoneTitle, title, description
        case status, derivedState, verified, stale, snoozedUntil, snoozeVersion, needsYouCount, working
        case ephemeralStep, activeBackends, activeWorkerCount, stuck, stuckReason
        case isDownstreamBlockedOnly, milestoneTotalCount, milestoneDoneCount, milestoneCompleted, blockingDependencies
        case sessionId, delegateThread, backend
        case goalId, goalRevision, goalStatus, goalCheckPassed, goalCheckCommand
        case goalCheckOutput, goalAuditVerdict, goalAuditBackend, goalProgress, goalCanResume
        case hasUnlandedWorktree, worktreePath, proofs, proof, dependsOn
        case outcomeNote, blockedNote, revision, shippedAt, shippedBy, archivedAt
        case createdAt, updatedAt, subItems, links
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.spaceId = try c.decodeIfPresent(String.self, forKey: .spaceId) ?? "main"
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "task"
        self.projectKey = try c.decodeIfPresent(String.self, forKey: .projectKey)
        self.projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? "Workspace"
        self.parentId = try c.decodeIfPresent(String.self, forKey: .parentId)
        self.milestoneId = try c.decodeIfPresent(String.self, forKey: .milestoneId)
        self.milestoneTitle = try c.decodeIfPresent(String.self, forKey: .milestoneTitle)
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.description = try c.decodeIfPresent(String.self, forKey: .description)
        let decodedStatus = try c.decodeIfPresent(String.self, forKey: .status) ?? "pending"
        self.status = decodedStatus
        self.derivedState = try c.decodeIfPresent(String.self, forKey: .derivedState) ?? decodedStatus
        self.verified = try c.decodeIfPresent(Bool.self, forKey: .verified)
        self.stale = try c.decodeIfPresent(Bool.self, forKey: .stale)
        self.snoozedUntil = try c.decodeIfPresent(Double.self, forKey: .snoozedUntil)
        self.snoozeVersion = try c.decodeIfPresent(Int.self, forKey: .snoozeVersion)
        self.needsYouCount = try c.decodeIfPresent(Int.self, forKey: .needsYouCount) ?? 0
        self.working = try c.decodeIfPresent(Bool.self, forKey: .working) ?? false
        self.ephemeralStep = try c.decodeIfPresent(String.self, forKey: .ephemeralStep)
        self.activeBackends = try c.decodeIfPresent([String].self, forKey: .activeBackends)
        self.activeWorkerCount = try c.decodeIfPresent(Int.self, forKey: .activeWorkerCount)
        self.stuck = try c.decodeIfPresent(Bool.self, forKey: .stuck)
        self.stuckReason = try c.decodeIfPresent(String.self, forKey: .stuckReason)
        self.isDownstreamBlockedOnly = try c.decodeIfPresent(Bool.self, forKey: .isDownstreamBlockedOnly)
        self.milestoneTotalCount = try c.decodeIfPresent(Int.self, forKey: .milestoneTotalCount)
        self.milestoneDoneCount = try c.decodeIfPresent(Int.self, forKey: .milestoneDoneCount)
        self.milestoneCompleted = try c.decodeIfPresent(Bool.self, forKey: .milestoneCompleted)
        self.blockingDependencies = try c.decodeIfPresent([FlowWorkBlockingDependencyModel].self, forKey: .blockingDependencies)
        self.sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        self.delegateThread = try c.decodeIfPresent(String.self, forKey: .delegateThread)
        self.backend = try c.decodeIfPresent(String.self, forKey: .backend)
        self.goalId = try c.decodeIfPresent(String.self, forKey: .goalId)
        self.goalRevision = try c.decodeIfPresent(Int.self, forKey: .goalRevision)
        self.goalStatus = try c.decodeIfPresent(String.self, forKey: .goalStatus)
        self.goalCheckPassed = try c.decodeIfPresent(Bool.self, forKey: .goalCheckPassed)
        self.goalCheckCommand = try c.decodeIfPresent(String.self, forKey: .goalCheckCommand)
        self.goalCheckOutput = try c.decodeIfPresent(String.self, forKey: .goalCheckOutput)
        self.goalAuditVerdict = try c.decodeIfPresent(String.self, forKey: .goalAuditVerdict)
        self.goalAuditBackend = try c.decodeIfPresent(String.self, forKey: .goalAuditBackend)
        self.goalProgress = try c.decodeIfPresent(String.self, forKey: .goalProgress)
        self.goalCanResume = try c.decodeIfPresent(Bool.self, forKey: .goalCanResume)
        self.hasUnlandedWorktree = try c.decodeIfPresent(Bool.self, forKey: .hasUnlandedWorktree)
        self.worktreePath = try c.decodeIfPresent(String.self, forKey: .worktreePath)
        self.proofs = try c.decodeIfPresent([FlowWorkProofModel].self, forKey: .proofs) ?? []
        self.proof = try c.decodeIfPresent(FlowProofRefModel.self, forKey: .proof)
        self.dependsOn = try c.decodeIfPresent([String].self, forKey: .dependsOn) ?? []
        self.outcomeNote = try c.decodeIfPresent(String.self, forKey: .outcomeNote)
        self.blockedNote = try c.decodeIfPresent(String.self, forKey: .blockedNote)
        self.revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 1
        self.shippedAt = try c.decodeIfPresent(Double.self, forKey: .shippedAt)
        self.shippedBy = try c.decodeIfPresent(String.self, forKey: .shippedBy)
        self.archivedAt = try c.decodeIfPresent(Double.self, forKey: .archivedAt)
        self.createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        self.updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? 0
        self.subItems = try c.decodeIfPresent([FlowWorkItemModel].self, forKey: .subItems) ?? []
        self.links = try c.decodeIfPresent([WorkLinkModel].self, forKey: .links) ?? []
    }
}

public struct FlowUnlinkedSessionModel: Identifiable, Equatable, Sendable, Codable {
    public var id: String { sessionId }
    public let sessionId: String
    public let title: String
    public let projectName: String
    public let backend: String?
    public let status: String
    public let lastActivity: Double
    public let summary: String?

    public init(
        sessionId: String,
        title: String,
        projectName: String = "Workspace",
        backend: String? = nil,
        status: String = "idle",
        lastActivity: Double = 0,
        summary: String? = nil
    ) {
        self.sessionId = sessionId
        self.title = title
        self.projectName = projectName
        self.backend = backend
        self.status = status
        self.lastActivity = lastActivity
        self.summary = summary
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId, title, projectName, backend, status, lastActivity, summary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionId = try c.decode(String.self, forKey: .sessionId)
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Session"
        self.projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? "Workspace"
        self.backend = try c.decodeIfPresent(String.self, forKey: .backend)
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? "idle"
        self.lastActivity = try c.decodeIfPresent(Double.self, forKey: .lastActivity) ?? 0
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary)
    }
}

public struct FlowDigestHighlightModel: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let kind: String
    public let sessionId: String
    public let projectName: String
    public let title: String
    public let summary: String
    public let workId: String?

    public init(
        id: String,
        kind: String,
        sessionId: String,
        projectName: String,
        title: String,
        summary: String,
        workId: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.sessionId = sessionId
        self.projectName = projectName
        self.title = title
        self.summary = summary
        self.workId = workId
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, sessionId, projectName, title, summary, workId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "working"
        self.sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        self.projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? ""
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        self.workId = try c.decodeIfPresent(String.self, forKey: .workId)
    }
}

public struct FlowWorkBriefItemModel: Identifiable, Equatable, Sendable, Codable {
    public var id: String { workId }
    public let ordinal: Int
    public let workId: String
    public let status: String
    public let derivedState: String
    public let label: String
    public let projectName: String
    public let verified: Bool?
    public let proofKind: String?
    public let hasUnlandedWorktree: Bool?
    public let sessionId: String?

    public init(
        ordinal: Int,
        workId: String,
        status: String,
        derivedState: String? = nil,
        label: String,
        projectName: String = "Workspace",
        verified: Bool? = nil,
        proofKind: String? = nil,
        hasUnlandedWorktree: Bool? = nil,
        sessionId: String? = nil
    ) {
        self.ordinal = ordinal
        self.workId = workId
        self.status = status
        self.derivedState = derivedState ?? status
        self.label = label
        self.projectName = projectName
        self.verified = verified
        self.proofKind = proofKind
        self.hasUnlandedWorktree = hasUnlandedWorktree
        self.sessionId = sessionId
    }

    private enum CodingKeys: String, CodingKey {
        case ordinal, workId, status, derivedState, label, projectName
        case verified, proofKind, hasUnlandedWorktree, sessionId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ordinal = try c.decodeIfPresent(Int.self, forKey: .ordinal) ?? 0
        self.workId = try c.decodeIfPresent(String.self, forKey: .workId) ?? ""
        let decodedStatus = try c.decodeIfPresent(String.self, forKey: .status) ?? "pending"
        self.status = decodedStatus
        self.derivedState = try c.decodeIfPresent(String.self, forKey: .derivedState) ?? decodedStatus
        self.label = try c.decodeIfPresent(String.self, forKey: .label) ?? "Work item"
        self.projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? "Workspace"
        self.verified = try c.decodeIfPresent(Bool.self, forKey: .verified)
        self.proofKind = try c.decodeIfPresent(String.self, forKey: .proofKind)
        self.hasUnlandedWorktree = try c.decodeIfPresent(Bool.self, forKey: .hasUnlandedWorktree)
        self.sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
    }
}

public struct FlowDigestModel: Equatable, Sendable, Codable {
    public let readyCount: Int
    public let distinctProjects: [String]
    public let highlights: [FlowDigestHighlightModel]
    public let spokenBrief: String
    public let workBriefItems: [FlowWorkBriefItemModel]
    public let reviewWorkCount: Int?
    public let verifiedWorkCount: Int?
    public let blockedWorkCount: Int?
    public let needsYouWorkCount: Int?
    public let stuckWorkCount: Int?
    public let runningWorkCount: Int?
    public let unlinkedReadyCount: Int?
    public let unlinkedNeedsYouCount: Int?
    public let unlinkedGoalsWaitingCount: Int?

    public init(
        readyCount: Int = 0,
        distinctProjects: [String] = [],
        highlights: [FlowDigestHighlightModel] = [],
        spokenBrief: String = "",
        workBriefItems: [FlowWorkBriefItemModel] = [],
        reviewWorkCount: Int? = nil,
        verifiedWorkCount: Int? = nil,
        blockedWorkCount: Int? = nil,
        needsYouWorkCount: Int? = nil,
        stuckWorkCount: Int? = nil,
        runningWorkCount: Int? = nil,
        unlinkedReadyCount: Int? = nil,
        unlinkedNeedsYouCount: Int? = nil,
        unlinkedGoalsWaitingCount: Int? = nil
    ) {
        self.readyCount = readyCount
        self.distinctProjects = distinctProjects
        self.highlights = highlights
        self.spokenBrief = spokenBrief
        self.workBriefItems = workBriefItems
        self.reviewWorkCount = reviewWorkCount
        self.verifiedWorkCount = verifiedWorkCount
        self.blockedWorkCount = blockedWorkCount
        self.needsYouWorkCount = needsYouWorkCount
        self.stuckWorkCount = stuckWorkCount
        self.runningWorkCount = runningWorkCount
        self.unlinkedReadyCount = unlinkedReadyCount
        self.unlinkedNeedsYouCount = unlinkedNeedsYouCount
        self.unlinkedGoalsWaitingCount = unlinkedGoalsWaitingCount
    }

    private enum CodingKeys: String, CodingKey {
        case readyCount, distinctProjects, highlights, spokenBrief
        case workBriefItems, reviewWorkCount, verifiedWorkCount, blockedWorkCount
        case needsYouWorkCount, stuckWorkCount, runningWorkCount
        case unlinkedReadyCount, unlinkedNeedsYouCount, unlinkedGoalsWaitingCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.readyCount = try c.decodeIfPresent(Int.self, forKey: .readyCount) ?? 0
        self.distinctProjects = try c.decodeIfPresent([String].self, forKey: .distinctProjects) ?? []
        self.highlights = try c.decodeIfPresent([FlowDigestHighlightModel].self, forKey: .highlights) ?? []
        self.spokenBrief = try c.decodeIfPresent(String.self, forKey: .spokenBrief) ?? ""
        self.workBriefItems = try c.decodeIfPresent([FlowWorkBriefItemModel].self, forKey: .workBriefItems) ?? []
        self.reviewWorkCount = try c.decodeIfPresent(Int.self, forKey: .reviewWorkCount)
        self.verifiedWorkCount = try c.decodeIfPresent(Int.self, forKey: .verifiedWorkCount)
        self.blockedWorkCount = try c.decodeIfPresent(Int.self, forKey: .blockedWorkCount)
        self.needsYouWorkCount = try c.decodeIfPresent(Int.self, forKey: .needsYouWorkCount)
        self.stuckWorkCount = try c.decodeIfPresent(Int.self, forKey: .stuckWorkCount)
        self.runningWorkCount = try c.decodeIfPresent(Int.self, forKey: .runningWorkCount)
        self.unlinkedReadyCount = try c.decodeIfPresent(Int.self, forKey: .unlinkedReadyCount)
        self.unlinkedNeedsYouCount = try c.decodeIfPresent(Int.self, forKey: .unlinkedNeedsYouCount)
        self.unlinkedGoalsWaitingCount = try c.decodeIfPresent(Int.self, forKey: .unlinkedGoalsWaitingCount)
    }
}

public struct FlowSnapshotModel: Equatable, Sendable, Codable {
    public let generatedAt: Double
    public let focus: FlowItemModel?
    public let decisions: [FlowItemModel]
    public let snoozed: [FlowItemModel]
    public let streams: [FlowStreamModel]
    public let outcomes: [FlowItemModel]
    public let workingCount: Int
    public let needsYouCount: Int
    public let openDecisionCount: Int
    public let goalsWaitingCount: Int
    public let workItems: [FlowWorkItemModel]
    public let unlinkedActiveSessions: [FlowUnlinkedSessionModel]
    public let runningWorkCount: Int
    public let digest: FlowDigestModel?

    public init(
        generatedAt: Double,
        focus: FlowItemModel? = nil,
        decisions: [FlowItemModel] = [],
        snoozed: [FlowItemModel] = [],
        streams: [FlowStreamModel] = [],
        outcomes: [FlowItemModel] = [],
        workingCount: Int = 0,
        needsYouCount: Int = 0,
        openDecisionCount: Int = 0,
        goalsWaitingCount: Int = 0,
        workItems: [FlowWorkItemModel] = [],
        unlinkedActiveSessions: [FlowUnlinkedSessionModel] = [],
        runningWorkCount: Int = 0,
        digest: FlowDigestModel? = nil
    ) {
        self.generatedAt = generatedAt
        self.focus = focus
        self.decisions = decisions
        self.snoozed = snoozed
        self.streams = streams
        self.outcomes = outcomes
        self.workingCount = workingCount
        self.needsYouCount = needsYouCount
        self.openDecisionCount = openDecisionCount
        self.goalsWaitingCount = goalsWaitingCount
        self.workItems = workItems
        self.unlinkedActiveSessions = unlinkedActiveSessions
        self.runningWorkCount = runningWorkCount
        self.digest = digest
    }

    private enum CodingKeys: String, CodingKey {
        case generatedAt, focus, decisions, snoozed, streams, outcomes
        case workingCount, needsYouCount, openDecisionCount, goalsWaitingCount
        case workItems, unlinkedActiveSessions, runningWorkCount, digest
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.generatedAt = try c.decodeIfPresent(Double.self, forKey: .generatedAt) ?? 0
        self.focus = try c.decodeIfPresent(FlowItemModel.self, forKey: .focus)
        let decodedDecisions = try c.decodeIfPresent([FlowItemModel].self, forKey: .decisions) ?? []
        self.decisions = decodedDecisions
        self.snoozed = try c.decodeIfPresent([FlowItemModel].self, forKey: .snoozed) ?? []
        self.streams = try c.decodeIfPresent([FlowStreamModel].self, forKey: .streams) ?? []
        self.outcomes = try c.decodeIfPresent([FlowItemModel].self, forKey: .outcomes) ?? []
        self.workingCount = try c.decodeIfPresent(Int.self, forKey: .workingCount) ?? 0
        self.needsYouCount = try c.decodeIfPresent(Int.self, forKey: .needsYouCount) ?? 0
        self.openDecisionCount = try c.decodeIfPresent(Int.self, forKey: .openDecisionCount) ?? 0
        self.goalsWaitingCount = try c.decodeIfPresent(Int.self, forKey: .goalsWaitingCount) ?? decodedDecisions.filter { $0.kind == .goal }.count
        self.workItems = try c.decodeIfPresent([FlowWorkItemModel].self, forKey: .workItems) ?? []
        self.unlinkedActiveSessions = try c.decodeIfPresent([FlowUnlinkedSessionModel].self, forKey: .unlinkedActiveSessions) ?? []
        self.runningWorkCount = try c.decodeIfPresent(Int.self, forKey: .runningWorkCount) ?? 0
        self.digest = try c.decodeIfPresent(FlowDigestModel.self, forKey: .digest)
    }
}

// MARK: - Ari Voice Pulse Briefing Composer

public extension FlowSnapshotModel {
    /// Synthesizes a concise, natural-English spoken Ari Voice Pulse briefing (targeting 20–55 words)
    /// from host-owned counts, top focused approval/decision, active streams, and recent outcomes.
    /// Never instructs or implies voice auto-approval for runtime approvals.
    func composeVoicePulseBrief() -> String {
        func spokenNumber(_ n: Int, capitalized: Bool = false) -> String {
            let word: String
            switch n {
            case 0: word = "zero"
            case 1: word = "one"
            case 2: word = "two"
            case 3: word = "three"
            case 4: word = "four"
            case 5: word = "five"
            case 6: word = "six"
            case 7: word = "seven"
            case 8: word = "eight"
            case 9: word = "nine"
            case 10: word = "ten"
            default: word = "\(n)"
            }
            if capitalized, let first = word.first {
                return first.uppercased() + word.dropFirst()
            }
            return word
        }

        func cleanPhrase(_ raw: String, maxWords: Int) -> String {
            let collapsed = raw
                .replacingOccurrences(of: "\n", with: " ")
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
            let sliced = Array(collapsed.prefix(maxWords)).joined(separator: " ")
            return sliced.trimmingCharacters(in: CharacterSet(charactersIn: " .,:;!?-–—"))
        }

        func formatProjectName(_ raw: String) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "your workspace" }
            if trimmed == trimmed.lowercased(), let first = trimmed.first {
                return first.uppercased() + trimmed.dropFirst()
            }
            return trimmed
        }

        let approvals = max(0, needsYouCount)
        let goalsWaiting = max(0, goalsWaitingCount > 0 ? goalsWaitingCount : decisions.filter { $0.kind == .goal }.count)
        let openDecisions = max(0, openDecisionCount)
        let working = max(0, workingCount)
        let topItem = focus ?? decisions.first

        var parts: [String] = []

        if approvals > 0 || goalsWaiting > 0 || openDecisions > 0 {
            var nounParts: [String] = []
            if approvals > 0 {
                nounParts.append("\(spokenNumber(approvals, capitalized: nounParts.isEmpty)) \(approvals == 1 ? "approval" : "approvals")")
            }
            if goalsWaiting > 0 {
                nounParts.append("\(spokenNumber(goalsWaiting, capitalized: nounParts.isEmpty)) \(goalsWaiting == 1 ? "goal" : "goals")")
            }
            if openDecisions > 0 {
                nounParts.append("\(spokenNumber(openDecisions, capitalized: nounParts.isEmpty)) \(openDecisions == 1 ? "decision" : "decisions")")
            }

            if nounParts.count == 1 {
                if approvals > 0 {
                    let appPhrase = approvals == 1 ? "approval is" : "approvals are"
                    parts.append("\(spokenNumber(approvals, capitalized: true)) \(appPhrase) waiting for your review.")
                } else if goalsWaiting > 0 {
                    let goalPhrase = goalsWaiting == 1 ? "goal is" : "goals are"
                    parts.append("\(spokenNumber(goalsWaiting, capitalized: true)) \(goalPhrase) waiting for your review.")
                } else {
                    let decPhrase = openDecisions == 1 ? "decision is" : "decisions are"
                    parts.append("\(spokenNumber(openDecisions, capitalized: true)) \(decPhrase) waiting for your call.")
                }
            } else if nounParts.count == 2 {
                parts.append("\(nounParts[0]) and \(nounParts[1]) are waiting.")
            } else {
                parts.append("\(nounParts[0]), \(nounParts[1]), and \(nounParts[2]) are waiting.")
            }

            if working > 0 {
                let agentPhrase = working == 1 ? "agent is" : "agents are"
                parts.append("\(spokenNumber(working, capitalized: true)) \(agentPhrase) still working in the background.")
            }

            if topItem?.proof != nil {
                parts.append("Review details on screen, or say show proof, snooze, or open thread.")
            } else {
                parts.append("Review details on screen, or say snooze or open thread.")
            }
        } else if working > 0 {
            let readyCount = streams.filter { $0.state == .ready }.count
            let agentPhrase = working == 1 ? "agent is" : "agents are"
            parts.append("All clear. \(spokenNumber(working, capitalized: true)) \(agentPhrase) working quietly in the background.")

            if readyCount > 0 {
                let streamPhrase = readyCount == 1 ? "workstream is" : "workstreams are"
                parts.append("\(spokenNumber(readyCount, capitalized: true)) \(streamPhrase) ready to review on screen.")
            } else {
                parts.append("No approvals or decisions are waiting right now.")
            }
        } else if !outcomes.isEmpty || streams.contains(where: { $0.state == .ready }) {
            let count = max(outcomes.count, streams.filter { $0.state == .ready }.count)
            let outcomePhrase = count == 1 ? "recent outcome is" : "recent outcomes are"
            parts.append("All clear and quiet right now. \(spokenNumber(count, capitalized: true)) \(outcomePhrase) ready on screen. Say open thread to inspect or tell me what to tackle next.")
        } else {
            parts.append("All clear. No approvals or decisions are waiting, and no agents are running right now. Whenever you are ready, just tell me what to work on.")
        }

        // Enforce concise <= 55 word ceiling cleanly at word boundaries
        let joined = parts.joined(separator: " ")
        let words = joined.split(whereSeparator: { $0.isWhitespace })
        if words.count <= 55 {
            return joined
        }
        let capped = words.prefix(54).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ,;:-–—"))
        return capped.hasSuffix(".") || capped.hasSuffix("?") || capped.hasSuffix("!") ? capped : "\(capped)."
    }
}

// MARK: - Demo Fixtures & Client Flow API Extension

public extension SuperspaceClient {
    static let demoDecisionArtifactId = "demo-decision-flow-caching"
    static let demoComparisonArtifactId = "demo-surface-cache-comparison"

    static var demoDecisionArtifact: SpaceArtifact {
        let json = """
        {
          "question": "Which cache invalidation strategy should the sync worker ship?",
          "reason": "Two parallel workers benchmarked WAL change-feed vs. versioned ETag polling across 1,400 local sessions.",
          "artifactId": "\(demoComparisonArtifactId)",
          "options": [
            {
              "id": "wal-stream",
              "label": "SQLite WAL change-feed",
              "description": "Sub-2ms invalidation with zero polling wakeups at 0Hz idle.",
              "recommended": true
            },
            {
              "id": "etag-poll",
              "label": "Versioned ETag polling",
              "description": "Simpler cross-process contract; adds a 4s background check."
            },
            {
              "id": "hybrid-fallback",
              "label": "Hybrid WAL + reconnect ETag",
              "description": "Instant locally, automatic ETag reconciliation after Tailscale sleep."
            }
          ]
        }
        """
        return SpaceArtifact(
            id: demoDecisionArtifactId,
            kind: "decision",
            title: "Sync worker cache invalidation",
            content: json,
            sessionId: "demo-flow-sync",
            updatedAt: 1_760_000_120_000,
            surfacePayload: nil,
            interactive: false,
            appearance: nil,
            revision: 3,
            previousRevision: 2,
            reviewState: "review"
        )
    }

    static var demoComparisonArtifact: SpaceArtifact {
        SpaceArtifact(
            id: demoComparisonArtifactId,
            kind: "surface",
            title: "Cache invalidation benchmark",
            content: "",
            sessionId: "demo-flow-sync",
            updatedAt: 1_760_000_110_000,
            surfacePayload: NativeSurfacePayload(
                subtitle: "Measured across 1,400 local sessions on M4 Max",
                blocks: [
                    .compare(
                        title: "Latency and idle cost",
                        columns: ["WAL feed", "ETag poll", "Hybrid"],
                        rows: [
                            NativeSurfaceCompareRow(label: "Invalidation p95", cells: ["1.4 ms", "2,100 ms", "1.6 ms"]),
                            NativeSurfaceCompareRow(label: "Idle wakeups", cells: ["0 / min", "15 / min", "0 / min"]),
                            NativeSurfaceCompareRow(label: "Sleep recovery", cells: ["Full rescan", "Delta ETag", "Delta ETag"])
                        ]
                    )
                ]
            ),
            revision: 1
        )
    }

    static var demoFlowSnapshot: FlowSnapshotModel {
        let decisionItem = FlowItemModel(
            id: "decision:\(demoDecisionArtifactId)",
            kind: .decision,
            sessionId: "demo-flow-sync",
            sessionTitle: "Sync worker cache invalidation",
            projectName: "superspace",
            backend: "claude",
            revision: "3",
            title: "Choose cache invalidation strategy",
            summary: "Two parallel workers benchmarked WAL change-feed vs. versioned ETag polling across 1,400 local sessions.",
            createdAt: 1_760_000_120_000,
            defaultToNo: false,
            requestId: nil,
            artifactId: demoDecisionArtifactId,
            proof: FlowProofRefModel(
                kind: .artifact,
                label: "Cache invalidation benchmark",
                sessionId: "demo-flow-sync",
                artifactId: demoComparisonArtifactId,
                artifactKind: "surface"
            ),
            snoozedUntil: nil
        )

        let holdItem = FlowItemModel(
            id: "hold:demo-flow-ios",
            kind: .hold,
            sessionId: "demo-flow-ios",
            sessionTitle: "Metal shader precision audit",
            projectName: "superspace",
            backend: "codex",
            revision: "1",
            title: "Review half-float banding fix on Light Opal",
            summary: "Codex blind auditor confirmed zero regression across 8 shader passes and prepared a 2-file diff.",
            createdAt: 1_760_000_060_000,
            defaultToNo: false,
            requestId: nil,
            artifactId: nil,
            proof: FlowProofRefModel(
                kind: .diffs,
                label: "Shader diff",
                sessionId: "demo-flow-ios"
            ),
            snoozedUntil: nil
        )

        let streams: [FlowStreamModel] = [
            FlowStreamModel(
                sessionId: "demo-flow-sync",
                title: "Sync worker cache invalidation",
                projectName: "superspace",
                backend: "claude",
                state: .needsYou,
                summary: "Waiting on your strategy choice between WAL feed and Hybrid.",
                ephemeralStep: nil,
                workerCount: 3,
                activeWorkers: 1,
                needsYouCount: 1,
                openDecisionCount: 1,
                goalObjective: "Cut idle wakeups to zero",
                goalProgress: "2/3 steps",
                proof: FlowProofRefModel(
                    kind: .artifact,
                    label: "Benchmark comparison",
                    sessionId: "demo-flow-sync",
                    artifactId: demoComparisonArtifactId,
                    artifactKind: "surface"
                ),
                lastActivity: 1_760_000_120_000
            ),
            FlowStreamModel(
                sessionId: "demo-flow-metal",
                title: "Native Adaptive Flow surface",
                projectName: "superspace",
                backend: "antigravity",
                state: .working,
                summary: "Verifying Dark Obsidian and Light Opal parity across Focus and Overview lanes.",
                ephemeralStep: "Running Swift unit tests",
                workerCount: 2,
                activeWorkers: 2,
                needsYouCount: 0,
                openDecisionCount: 0,
                goalObjective: "Ship Milestone 1B",
                goalProgress: "4/5 steps",
                proof: FlowProofRefModel(
                    kind: .constellation,
                    label: "Agent constellation",
                    sessionId: "demo-flow-metal"
                ),
                lastActivity: 1_760_000_115_000
            ),
            FlowStreamModel(
                sessionId: "demo-flow-ios",
                title: "Metal shader precision audit",
                projectName: "superspace",
                backend: "codex",
                state: .ready,
                summary: "Ready to review — 2 files changed, all 120Hz frame budgets green.",
                ephemeralStep: nil,
                workerCount: 1,
                activeWorkers: 0,
                needsYouCount: 0,
                openDecisionCount: 0,
                proof: FlowProofRefModel(
                    kind: .diffs,
                    label: "Shader diff",
                    sessionId: "demo-flow-ios"
                ),
                lastActivity: 1_760_000_060_000,
                canBlindAudit: true
            )
        ]

        let digest = FlowDigestModel(
            readyCount: 1,
            distinctProjects: ["superspace"],
            highlights: [
                FlowDigestHighlightModel(
                    id: decisionItem.id,
                    kind: "decision",
                    sessionId: decisionItem.sessionId,
                    projectName: decisionItem.projectName,
                    title: decisionItem.title,
                    summary: decisionItem.summary
                ),
                FlowDigestHighlightModel(
                    id: "stream:demo-flow-ios",
                    kind: "ready",
                    sessionId: "demo-flow-ios",
                    projectName: "superspace",
                    title: "Metal shader precision audit",
                    summary: "Ready to review — 2 files changed, all 120Hz frame budgets green."
                )
            ],
            spokenBrief: "1 open decision and 1 stream ready to review. Top item: Choose cache invalidation strategy."
        )

        return FlowSnapshotModel(
            generatedAt: 1_760_000_120_000,
            focus: decisionItem,
            decisions: [decisionItem, holdItem],
            snoozed: [],
            streams: streams,
            outcomes: [],
            workingCount: 2,
            needsYouCount: 1,
            openDecisionCount: 1,
            workItems: demoWorkItems,
            unlinkedActiveSessions: demoUnlinkedSessions,
            runningWorkCount: 1,
            digest: digest
        )
    }

    static func parseFlowSnapshot(_ data: Data) -> FlowSnapshotModel? {
        try? JSONDecoder().decode(FlowSnapshotModel.self, from: data)
    }

    @discardableResult
    func fetchFlowSnapshot() async -> FlowSnapshotModel? {
        let captured = snapshotRequestContextWithHostGen()
        let ctx = captured.context
        let myHostGen = captured.hostGen
        guard let url = URL(string: "/api/flow", relativeTo: ctx.baseURL) else { return nil }
        let myGen: UInt64 = stateLock.withLock {
            flowFetchGen &+= 1
            return flowFetchGen
        }
        var req = URLRequest(url: url)
        if let key = ctx.verifiedSecret {
            req.setValue(key, forHTTPHeaderField: "x-superspace-key")
        }
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let snap = Self.parseFlowSnapshot(data) else {
                return nil
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let s = self.state else { return }
                let stillValid = self.stateLock.withLock { () -> Bool in
                    guard self.hostSwitchGen == myHostGen, myGen > self.lastAppliedFlowFetchGen else {
                        return false
                    }
                    self.lastAppliedFlowFetchGen = myGen
                    return true
                }
                guard stillValid, self.originString == ctx.origin else { return }
                s.applyFlowSnapshot(snap)
                if s.workShowDone {
                    Task { [weak self] in
                        _ = await self?.fetchWorkItems(includeDone: true)
                    }
                }
            }
            return snap
        } catch {
            return nil
        }
    }

    @discardableResult
    internal func snoozeFlowItem(
        itemId: String,
        revision: String,
        durationMs: Int = 900_000,
        capturedContext: AtomicRequestContext? = nil,
        capturedHostGen: UInt64? = nil
    ) async -> Bool {
        let fallback = snapshotRequestContextWithHostGen()
        let ctx = capturedContext ?? fallback.context
        let myHostGen = capturedHostGen ?? fallback.hostGen
        guard stateLock.withLock({ self.hostSwitchGen == myHostGen }),
              !itemId.isEmpty,
              let url = URL(string: "/api/flow/snooze", relativeTo: ctx.baseURL) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(ctx.origin, forHTTPHeaderField: "Origin")
        if let devId = clientDeviceId, !devId.isEmpty {
            req.setValue(devId, forHTTPHeaderField: "X-Superspace-Device-Id")
        }
        if let key = ctx.verifiedSecret {
            req.setValue(key, forHTTPHeaderField: "x-superspace-key")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "itemId": itemId,
            "revision": revision,
            "durationMs": max(60_000, durationMs)
        ])
        do {
            let (_, resp) = try await ctx.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if stateLock.withLock({ self.hostSwitchGen == myHostGen }) {
                _ = await fetchFlowSnapshot()
            }
            return code >= 200 && code < 300
        } catch {
            if stateLock.withLock({ self.hostSwitchGen == myHostGen }) {
                _ = await fetchFlowSnapshot()
            }
            return false
        }
    }

    @discardableResult
    internal func unsnoozeFlowItem(
        itemId: String,
        capturedContext: AtomicRequestContext? = nil,
        capturedHostGen: UInt64? = nil
    ) async -> Bool {
        let fallback = snapshotRequestContextWithHostGen()
        let ctx = capturedContext ?? fallback.context
        let myHostGen = capturedHostGen ?? fallback.hostGen
        guard stateLock.withLock({ self.hostSwitchGen == myHostGen }),
              let encoded = Self.encodePathSegment(itemId),
              let url = URL(string: "/api/flow/snooze/\(encoded)", relativeTo: ctx.baseURL) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        req.setValue(ctx.origin, forHTTPHeaderField: "Origin")
        if let devId = clientDeviceId, !devId.isEmpty {
            req.setValue(devId, forHTTPHeaderField: "X-Superspace-Device-Id")
        }
        if let key = ctx.verifiedSecret {
            req.setValue(key, forHTTPHeaderField: "x-superspace-key")
        }
        do {
            let (_, resp) = try await ctx.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if stateLock.withLock({ self.hostSwitchGen == myHostGen }) {
                _ = await fetchFlowSnapshot()
            }
            return code >= 200 && code < 300
        } catch {
            if stateLock.withLock({ self.hostSwitchGen == myHostGen }) {
                _ = await fetchFlowSnapshot()
            }
            return false
        }
    }

    @discardableResult
    internal func submitDecisionChoice(
        artifactId: String,
        optionId: String,
        expectedRevision: Int,
        capturedContext: AtomicRequestContext? = nil,
        capturedHostGen: UInt64? = nil
    ) async -> Bool {
        let fallback = snapshotRequestContextWithHostGen()
        let ctx = capturedContext ?? fallback.context
        let myHostGen = capturedHostGen ?? fallback.hostGen
        guard stateLock.withLock({ self.hostSwitchGen == myHostGen }),
              let encoded = Self.encodePathSegment(artifactId),
              !optionId.isEmpty,
              let url = URL(string: "/api/artifacts/\(encoded)/review", relativeTo: ctx.baseURL) else { return false }
        let stableClientId = "native-dec-\(artifactId)-\(expectedRevision)-\(optionId)"
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(ctx.origin, forHTTPHeaderField: "Origin")
        if let devId = clientDeviceId, !devId.isEmpty {
            req.setValue(devId, forHTTPHeaderField: "X-Superspace-Device-Id")
        }
        if let key = ctx.verifiedSecret {
            req.setValue(key, forHTTPHeaderField: "x-superspace-key")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "action": "decide",
            "optionId": optionId,
            "expectedRevision": expectedRevision,
            "clientId": stableClientId
        ])
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code >= 200 && code < 300 {
                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let delivered = (obj?["delivered"] as? Bool) ?? true
                let artObj = obj?["artifact"] as? [String: Any]
                let pendingDelivery = (artObj?["reviewPendingDelivery"] as? Bool) ?? !delivered
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.stateLock.withLock({ self.hostSwitchGen == myHostGen }),
                          self.originString == ctx.origin, let s = self.state else { return }
                    s.composerStatusNote = pendingDelivery
                        ? "Choice saved — waiting for session delivery"
                        : "Choice confirmed"
                    s.composerStatusExpiry = s.elapsedTime + 3.0
                    s.markDirty()
                }
                if stateLock.withLock({ self.hostSwitchGen == myHostGen }) {
                    await fetchSpaceSnapshot()
                    _ = await fetchFlowSnapshot()
                }
                return !pendingDelivery
            }
            DispatchQueue.main.async { [weak self] in
                guard let s = self?.state else { return }
                s.composerStatusNote = (code == 409)
                    ? "Decision updated — refreshing"
                    : "Could not submit choice (HTTP \(code))"
                s.composerStatusExpiry = s.elapsedTime + 3.0
                s.markDirty()
            }
            await fetchSpaceSnapshot()
            _ = await fetchFlowSnapshot()
            return false
        } catch {
            return false
        }
    }

    /// Server-enforced maximum feedback note length in UTF-16 code units (`server/spaces.ts`).
    static let maxDocumentReviewNoteUTF16: Int = 2_000

    /// Builds the canonical `POST /api/artifacts/:id/review` payload for reviewable `document`/plan artifacts.
    /// Maps `"request_changes"` -> server-canonical `"changes_requested"`, attaches `expectedRevision`,
    /// and generates a unique per-submission idempotency `clientId` (`/^[\w:-]{1,120}$/`) unless explicitly
    /// retrying a prior delivery with its saved `clientId`.
    static func buildDocumentReviewPayload(
        artifactId: String,
        action: String,
        note: String? = nil,
        expectedRevision: Int,
        clientId: String? = nil
    ) -> (action: String, clientId: String, body: [String: Any]) {
        let normalizedAction: String = (action == "request_changes" || action == "changes_requested")
            ? "changes_requested"
            : "approve"
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedClientId: String = {
            if let existing = clientId?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
                return String(existing.prefix(120))
            }
            let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let raw = "native-doc-\(expectedRevision)-\(normalizedAction)-\(nonce)"
            return String(raw.prefix(120))
        }()

        var body: [String: Any] = [
            "action": normalizedAction,
            "expectedRevision": expectedRevision,
            "clientId": resolvedClientId
        ]
        if let trimmedNote, !trimmedNote.isEmpty {
            body["note"] = trimmedNote
        }
        return (normalizedAction, resolvedClientId, body)
    }

    /// Submits a human-authenticated review (`"approve"` or `"changes_requested"`) for a reviewable `document` artifact
    /// via `POST /api/artifacts/:id/review` with an atomic host/auth snapshot (`Origin` + pairing headers).
    /// Handles `delivered == false` by surfacing a calm retry banner strictly scoped to `(artifactId, revision, clientId)`.
    @discardableResult
    func submitDocumentReview(
        artifactId: String,
        action: String,
        note: String? = nil,
        expectedRevision: Int,
        retryClientId: String? = nil
    ) async -> Bool {
        let ctx = snapshotRequestContext()
        guard let encoded = Self.encodePathSegment(artifactId),
              let url = URL(string: "/api/artifacts/\(encoded)/review", relativeTo: ctx.baseURL) else {
            return false
        }
        let built = Self.buildDocumentReviewPayload(
            artifactId: artifactId,
            action: action,
            note: note,
            expectedRevision: expectedRevision,
            clientId: retryClientId
        )
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        if built.action == "changes_requested" && (trimmedNote?.isEmpty != false) && retryClientId == nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.originString == ctx.origin, let s = self.state else { return }
                s.composerStatusNote = "Add a brief note describing the requested changes"
                s.composerStatusExpiry = s.elapsedTime + 2.8
                s.markDirty()
            }
            return false
        }
        if let trimmedNote, trimmedNote.utf16.count > Self.maxDocumentReviewNoteUTF16 {
            let count = trimmedNote.utf16.count
            DispatchQueue.main.async { [weak self] in
                guard let self, self.originString == ctx.origin, let s = self.state else { return }
                s.composerStatusNote = "Feedback exceeds 2,000 characters (\(count)/2,000)"
                s.composerStatusExpiry = s.elapsedTime + 3.2
                s.markDirty()
            }
            return false
        }

        let submitKey = "\(artifactId)#\(expectedRevision)"
        DispatchQueue.main.async { [weak self] in
            guard let self, self.originString == ctx.origin, let s = self.state else { return }
            s.documentReviewSubmittingKey = submitKey
            s.markDirty()
        }

        let req = Self.makeAuthenticatedPost(url: url, body: built.body, context: ctx)
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if code >= 200 && code < 300 {
                let delivered = (obj?["delivered"] as? Bool) ?? true
                let deliveryError = obj?["deliveryError"] as? String
                let artObj = obj?["artifact"] as? [String: Any]
                let updatedRevision = (artObj?["revision"] as? Int)
                    ?? (artObj?["revision"] as? Double).map { Int($0) }
                    ?? expectedRevision
                let returnedClientId = artObj?["reviewClientId"] as? String
                let matchesSubmittedOp = (returnedClientId == built.clientId)
                let pendingDelivery = (artObj?["reviewPendingDelivery"] as? Bool) ?? !delivered
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.originString == ctx.origin, let s = self.state else { return }
                    if s.documentReviewSubmittingKey == submitKey {
                        s.documentReviewSubmittingKey = nil
                    }
                    let ownsOpenEditor = (s.documentReviewFeedbackOpenForKey == submitKey)
                    if pendingDelivery {
                        if matchesSubmittedOp {
                            s.documentReviewRetryBanner = DocumentReviewPendingRetry(
                                artifactId: artifactId,
                                revision: updatedRevision,
                                action: built.action,
                                note: trimmedNote,
                                clientId: built.clientId,
                                errorMessage: deliveryError
                            )
                            s.composerStatusNote = "Review saved — waiting for session delivery"
                        } else {
                            if s.documentReviewRetryBanner?.artifactId == artifactId {
                                s.documentReviewRetryBanner = nil
                            }
                            s.composerStatusNote = "Document updated — refreshing"
                        }
                        if ownsOpenEditor {
                            s.documentReviewFeedbackOpenForKey = nil
                            if s.focusTarget == .documentReviewNote {
                                s.focusTarget = .none
                            }
                        }
                    } else {
                        if s.documentReviewRetryBanner?.artifactId == artifactId {
                            s.documentReviewRetryBanner = nil
                        }
                        if ownsOpenEditor {
                            s.documentReviewFeedbackOpenForKey = nil
                            s.documentReviewNoteEditor.setText("", selectEnd: true, recordUndo: false)
                            if s.focusTarget == .documentReviewNote {
                                s.focusTarget = .none
                            }
                        }
                        s.composerStatusNote = (built.action == "approve") ? "Approved — proceeding" : "Changes requested"
                    }
                    s.composerStatusExpiry = s.elapsedTime + 3.0
                    s.markDirty()
                }
                await fetchSpaceSnapshot()
                _ = await fetchFlowSnapshot()
                return !pendingDelivery
            }

            let errMsg = (obj?["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.originString == ctx.origin, let s = self.state else { return }
                if s.documentReviewSubmittingKey == submitKey {
                    s.documentReviewSubmittingKey = nil
                }
                if code == 409 {
                    if s.documentReviewFeedbackOpenForKey == submitKey {
                        s.documentReviewFeedbackOpenForKey = nil
                        if s.focusTarget == .documentReviewNote {
                            s.focusTarget = .none
                        }
                    }
                    if s.documentReviewRetryBanner?.artifactId == artifactId {
                        s.documentReviewRetryBanner = nil
                    }
                    s.composerStatusNote = "Document updated — refreshing"
                } else {
                    s.composerStatusNote = (errMsg?.isEmpty == false)
                        ? errMsg!
                        : "Could not submit review (HTTP \(code))"
                }
                s.composerStatusExpiry = s.elapsedTime + 3.2
                s.markDirty()
            }
            await fetchSpaceSnapshot()
            _ = await fetchFlowSnapshot()
            return false
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.originString == ctx.origin, let s = self.state else { return }
                if s.documentReviewSubmittingKey == submitKey {
                    s.documentReviewSubmittingKey = nil
                }
                s.composerStatusNote = "Could not reach host to submit review"
                s.composerStatusExpiry = s.elapsedTime + 3.0
                s.markDirty()
            }
            return false
        }
    }

    /// Selects a contrasting model family for a 1-click blind cross-model audit (`claude` -> `codex`,
    /// `codex` -> `claude`, `antigravity` -> `codex`, default `codex`).
    static func contrastingAuditBackend(for sourceBackend: String?) -> String {
        switch sourceBackend?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude": return "codex"
        case "codex": return "claude"
        case "antigravity": return "codex"
        default: return "codex"
        }
    }

    static func displayAuditBackendLabel(_ backend: String) -> String {
        switch backend.lowercased() {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "antigravity", "gemini": return "Gemini"
        default: return backend.prefix(1).uppercased() + backend.dropFirst()
        }
    }

    /// Generates a unique per-click client id matching server `clientIdOf` (`/^[\\w-]{8,64}$/`).
    static func makeBlindAuditClientId() -> String {
        "native-audit-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())"
    }

    /// Launches a 1-click blind cross-model audit via `POST /api/sessions/:id/review`.
    @discardableResult
    func launchBlindAudit(sessionId: String, sourceBackend: String?) async -> Bool {
        let snap = snapshotRequestContextWithHostGen()
        return await launchBlindAudit(
            sessionId: sessionId,
            sourceBackend: sourceBackend,
            capturedContext: snap.context,
            capturedHostGen: snap.hostGen
        )
    }

    /// Launches a 1-click blind cross-model audit via `POST /api/sessions/:id/review` using a synchronously
    /// captured host/auth snapshot (`Origin` + pairing key) + host generation, contrasting backend, and unique
    /// per-click `clientId`. Guarantees in-flight reservation cleanup on every exit and across host switches.
    @discardableResult
    internal func launchBlindAudit(
        sessionId: String,
        sourceBackend: String?,
        capturedContext: AtomicRequestContext,
        capturedHostGen: UInt64
    ) async -> Bool {
        let ctx = capturedContext
        let hostGen = capturedHostGen
        let releaseReservationOnMain: (@MainActor () -> Void) = { [weak self] in
            guard let self, self.currentHostSwitchGen == hostGen, let s = self.state else { return }
            s.blindAuditLaunchingSessionIds.remove(sessionId)
            s.markDirty()
        }
        guard !sessionId.isEmpty,
              let encoded = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/sessions/\(encoded)/review", relativeTo: ctx.baseURL) else {
            await releaseReservationOnMain()
            return false
        }
        let targetBackend = Self.contrastingAuditBackend(for: sourceBackend)
        let targetLabel = Self.displayAuditBackendLabel(targetBackend)
        let clientId = Self.makeBlindAuditClientId()

        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentHostSwitchGen == hostGen, let s = self.state else { return }
            s.blindAuditLaunchingSessionIds.insert(sessionId)
            s.markDirty()
        }

        let req = Self.makeAuthenticatedPost(
            url: url,
            body: [
                "backend": targetBackend,
                "clientId": clientId
            ],
            context: ctx
        )
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if code >= 200 && code < 300 {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentHostSwitchGen == hostGen, let s = self.state else { return }
                    s.blindAuditLaunchingSessionIds.remove(sessionId)
                    s.composerStatusNote = "Blind audit started with \(targetLabel)"
                    s.composerStatusExpiry = s.elapsedTime + 3.0
                    s.markDirty()
                }
                if currentHostSwitchGen == hostGen {
                    _ = await fetchFlowSnapshot()
                }
                return true
            }
            let errMsg = (obj?["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == hostGen, let s = self.state else { return }
                s.blindAuditLaunchingSessionIds.remove(sessionId)
                s.composerStatusNote = (errMsg?.isEmpty == false)
                    ? errMsg!
                    : "Could not start blind audit (HTTP \(code))"
                s.composerStatusExpiry = s.elapsedTime + 3.2
                s.markDirty()
            }
            if currentHostSwitchGen == hostGen {
                _ = await fetchFlowSnapshot()
            }
            return false
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == hostGen, let s = self.state else { return }
                s.blindAuditLaunchingSessionIds.remove(sessionId)
                s.composerStatusNote = "Could not reach host to start blind audit"
                s.composerStatusExpiry = s.elapsedTime + 3.0
                s.markDirty()
            }
            return false
        }
    }

    // MARK: - Native Two-Step Forward Review & 1-Click Cross-Model Council

    /// Canonical operation key for prose `forward-review` idempotency caching and post-success eviction.
    static func forwardReviewOperationKey(
        sessionId: String,
        targetId: String,
        replyDigest: String,
        info: ReviewForwardInfoModel,
        allowStale: Bool
    ) -> String {
        let effectiveAllowStale = info.effectiveAllowStale(allowStale)
        let staleKey = effectiveAllowStale
            ? "stale:\(info.currentDiffDigest ?? ""):\(info.currentHeadOid ?? "")"
            : "fresh"
        return "\(sessionId):\(targetId):\(replyDigest):\(staleKey)"
    }

    /// Generates a unique per-submission idempotency client id for `POST /api/sessions/:id/forward-review`
    /// matching server `clientIdOf` (`/^[\w-]{8,64}$/`).
    static func makeForwardReviewClientId() -> String {
        "native-fwd-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())"
    }

    /// Generates a unique per-click idempotency client id for `POST /api/sessions/:id/council`
    /// matching server `clientIdOf` (`/^[\w-]{8,64}$/`).
    static func makeCouncilClientId() -> String {
        "native-council-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())"
    }

    /// Builds the canonical digest-bound payload for `POST /api/sessions/:id/forward-review`.
    /// Never omits `expectedTargetId`, `expectedReplyDigest`, `allowResume`, or `clientId`.
    static func buildForwardReviewPayload(
        info: ReviewForwardInfoModel,
        clientId: String? = nil,
        allowStale: Bool = false
    ) -> [String: Any]? {
        guard !info.reviewOf.isEmpty,
              let digest = info.replyDigest, !digest.isEmpty else {
            return nil
        }
        let resolvedClientId: String = {
            if let existing = clientId?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
                return existing
            }
            return makeForwardReviewClientId()
        }()
        let effectiveAllowStale = info.effectiveAllowStale(allowStale)
        var payload: [String: Any] = [
            "expectedTargetId": info.reviewOf,
            "expectedReplyDigest": digest,
            "allowResume": info.needsResume,
            "allowStale": effectiveAllowStale,
            "clientId": resolvedClientId
        ]
        if effectiveAllowStale {
            if let diffDigest = info.currentDiffDigest, !diffDigest.isEmpty {
                payload["expectedCurrentDiffDigest"] = diffDigest
            }
            if let headOid = info.currentHeadOid, !headOid.isEmpty {
                payload["expectedCurrentHeadOid"] = headOid
            }
        }
        return payload
    }

    /// Builds the canonical revision-bound payload for `POST /api/sessions/:id/review-fix-selected`.
    static func buildFixSelectedFindingsPayload(
        info: ReviewForwardInfoModel,
        findingIds: [String],
        clientId: String? = nil,
        allowStale: Bool = false
    ) -> [String: Any]? {
        let cleanIds = findingIds
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !info.reviewOf.isEmpty, !cleanIds.isEmpty else {
            return nil
        }
        let effectiveAllowStale = info.effectiveAllowStale(allowStale)
        if info.stale && !effectiveAllowStale {
            return nil
        }
        let resolvedClientId: String = {
            if let existing = clientId?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
                return existing
            }
            return makeForwardReviewClientId()
        }()
        var payload: [String: Any] = [
            "expectedTargetId": info.reviewOf,
            "findingIds": cleanIds,
            "allowResume": info.needsResume,
            "allowStale": effectiveAllowStale,
            "clientId": resolvedClientId
        ]
        if effectiveAllowStale {
            if let diffDigest = info.currentDiffDigest, !diffDigest.isEmpty {
                payload["expectedCurrentDiffDigest"] = diffDigest
            }
            if let headOid = info.currentHeadOid, !headOid.isEmpty {
                payload["expectedCurrentHeadOid"] = headOid
            }
        }
        return payload
    }

    /// Builds the canonical payload for `POST /api/sessions/:id/council`.
    static func buildCouncilLaunchPayload(clientId: String? = nil) -> [String: Any] {
        let resolvedClientId: String = {
            if let existing = clientId?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
                return existing
            }
            return makeCouncilClientId()
        }()
        return ["clientId": resolvedClientId]
    }

    /// Fetches authoritative blind-review forwarding metadata from `GET /api/sessions/:id/review-info`.
    @discardableResult
    func fetchReviewForwardInfo(sessionId: String, preserveError: Bool = false) async -> ReviewForwardInfoModel? {
        let snap = snapshotRequestContextWithHostGen()
        return await fetchReviewForwardInfo(
            sessionId: sessionId,
            capturedContext: snap.context,
            capturedHostGen: snap.hostGen,
            preserveError: preserveError
        )
    }

    /// Fetches `GET /api/sessions/:id/review-info` with a synchronously allocated `reviewForwardInfoGen`,
    /// atomic host/auth snapshot, and strict `currentHostSwitchGen == hostGen && state.activeSessionId == sessionId` guard.
    @discardableResult
    internal func fetchReviewForwardInfo(
        sessionId: String,
        capturedContext: AtomicRequestContext,
        capturedHostGen: UInt64,
        capturedGen: UInt64? = nil,
        preserveError: Bool = false
    ) async -> ReviewForwardInfoModel? {
        let ctx = capturedContext
        let hostGen = capturedHostGen
        let myGen: UInt64 = capturedGen ?? beginReviewForwardInfoFetch()
        let isStillCurrent: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.currentHostSwitchGen == hostGen &&
                self.stateLock.withLock { self.reviewForwardInfoGen == myGen }
        }
        guard !sessionId.isEmpty,
              let encoded = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/sessions/\(encoded)/review-info", relativeTo: ctx.baseURL) else {
            DispatchQueue.main.async { [weak self] in
                guard let self, isStillCurrent(), let s = self.state, s.activeSessionId == sessionId else { return }
                s.reviewForwardInfoStale = true
                s.markDirty()
            }
            return nil
        }

        // Verify session & generation match BEFORE setting `reviewForwardLoading = true` so a stale/other-session fetch can never wedge loading.
        let mySeq: UInt64? = await MainActor.run { [weak self] in
            guard let self, isStillCurrent(), let s = self.state, s.activeSessionId == sessionId else { return nil }
            let seq = s.beginActiveReviewInfoFetch()
            if !preserveError {
                s.reviewForwardError = nil
            }
            s.markDirty()
            return seq
        }
        guard let mySeq else {
            return nil
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.setValue(ctx.origin, forHTTPHeaderField: "Origin")
        if let devId = ctx.clientDeviceId, !devId.isEmpty {
            req.setValue(devId, forHTTPHeaderField: "X-Superspace-Device-Id")
        }
        if let key = ctx.verifiedSecret {
            req.setValue(key, forHTTPHeaderField: "x-superspace-key")
        }

        do {
            let (data, resp) = try await ctx.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(code),
               let decoded = ReviewForwardInfoModel.decode(from: data, sessionId: sessionId) {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let s = self.state else { return }
                    guard s.activeSessionId == sessionId, isStillCurrent() else {
                        s.finishActiveReviewInfoFetch(seq: mySeq)
                        s.markDirty()
                        return
                    }
                    guard s.livePhase != "working" && s.livePhase != "starting" else {
                        s.resetReviewForwardPanelState()
                        s.markDirty()
                        return
                    }
                    _ = s.applyReviewForwardInfo(decoded, ifMatchingSeq: mySeq)
                    s.markDirty()
                }
                return decoded
            }
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let serverErr = (obj?["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = (serverErr?.isEmpty == false) ? serverErr! : "Couldn’t load review details (\(code))"
            DispatchQueue.main.async { [weak self] in
                guard let self, let s = self.state else { return }
                s.finishActiveReviewInfoFetch(seq: mySeq)
                guard s.activeSessionId == sessionId, isStillCurrent() else {
                    s.markDirty()
                    return
                }
                s.reviewForwardInfoStale = true
                if !preserveError {
                    s.reviewForwardError = msg
                }
                s.markDirty()
            }
            return nil
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, let s = self.state else { return }
                s.finishActiveReviewInfoFetch(seq: mySeq)
                guard s.activeSessionId == sessionId, isStillCurrent() else {
                    s.markDirty()
                    return
                }
                s.reviewForwardInfoStale = true
                if !preserveError {
                    s.reviewForwardError = "Couldn’t reach host to load review details"
                }
                s.markDirty()
            }
            return nil
        }
    }

    /// Confirms and sends digest-bound blind audit findings back to the original builder session via
    /// `POST /api/sessions/:id/forward-review`. Never auto-invoked without explicit human confirmation.
    @discardableResult
    func submitForwardReview(
        sessionId: String,
        info: ReviewForwardInfoModel,
        clientId: String? = nil,
        allowStale: Bool = false
    ) async -> Bool {
        let snap = snapshotRequestContextWithHostGen()
        let sendGen = beginReviewForwardSend()
        return await submitForwardReview(
            sessionId: sessionId,
            info: info,
            capturedContext: snap.context,
            capturedHostGen: snap.hostGen,
            capturedSendGen: sendGen,
            clientId: clientId,
            allowStale: allowStale
        )
    }

    /// Submits `POST /api/sessions/:id/forward-review` with `(expectedTargetId, expectedReplyDigest, allowResume, allowStale, clientId)`
    /// using an atomic host/auth snapshot, hostGen guard, synchronously allocated `reviewForwardSendGen`,
    /// and stable per-operation `clientId` so retries honor server idempotency.
    @discardableResult
    internal func submitForwardReview(
        sessionId: String,
        info: ReviewForwardInfoModel,
        capturedContext: AtomicRequestContext,
        capturedHostGen: UInt64,
        capturedSendGen: UInt64? = nil,
        clientId: String? = nil,
        allowStale: Bool = false
    ) async -> Bool {
        let ctx = capturedContext
        let hostGen = capturedHostGen
        let myGen: UInt64 = capturedSendGen ?? beginReviewForwardSend()
        let isStillCurrent: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.currentHostSwitchGen == hostGen &&
                self.stateLock.withLock { self.reviewForwardSendGen == myGen }
        }

        let effectiveAllowStale = info.effectiveAllowStale(allowStale)
        guard !sessionId.isEmpty,
              info.blockedReason == nil,
              (!info.stale || effectiveAllowStale),
              let digest = info.replyDigest, !digest.isEmpty,
              let payload = Self.buildForwardReviewPayload(info: info, clientId: clientId, allowStale: effectiveAllowStale),
              let encoded = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/sessions/\(encoded)/forward-review", relativeTo: ctx.baseURL) else {
            DispatchQueue.main.async { [weak self] in
                guard let self, isStillCurrent(), let s = self.state, s.activeSessionId == sessionId else { return }
                s.reviewForwardSending = false
                s.markDirty()
            }
            return false
        }

        let opKey = Self.forwardReviewOperationKey(
            sessionId: sessionId,
            targetId: info.reviewOf,
            replyDigest: digest,
            info: info,
            allowStale: effectiveAllowStale
        )
        DispatchQueue.main.async { [weak self] in
            guard let self, isStillCurrent(), let s = self.state, s.activeSessionId == sessionId else { return }
            s.reviewForwardSending = true
            s.reviewForwardError = nil
            s.markDirty()
        }

        let req = Self.makeAuthenticatedPost(url: url, body: payload, context: ctx)
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if (200..<300).contains(code) {
                let targetTitle = info.cleanTargetTitle
                DispatchQueue.main.async { [weak self] in
                    guard let self, isStillCurrent(), let s = self.state, s.activeSessionId == sessionId else { return }
                    s.reviewForwardSending = false
                    s.reviewForwardInfoStale = false
                    s.reviewForwardAllowStale = false
                    s.reviewForwardSentDigestBySession[sessionId] = digest
                    s.reviewForwardClientIdByOpKey.removeValue(forKey: opKey)
                    s.reviewForwardOpen = false
                    s.reviewForwardError = nil
                    s.composerStatusNote = "Sent findings to \(targetTitle)"
                    s.composerStatusExpiry = s.elapsedTime + 3.0
                    s.markDirty()
                }
                if currentHostSwitchGen == hostGen {
                    fetchOrchestration(sessionId: sessionId)
                    _ = await fetchFlowSnapshot()
                }
                return true
            }

            let serverErr = (obj?["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let errMsg = (serverErr?.isEmpty == false) ? serverErr! : "Couldn’t send findings (HTTP \(code))"
            DispatchQueue.main.async { [weak self] in
                guard let self, isStillCurrent(), let s = self.state, s.activeSessionId == sessionId else { return }
                s.reviewForwardSending = false
                s.reviewForwardError = errMsg
                s.markDirty()
            }
            if isStillCurrent() {
                let infoGen = beginReviewForwardInfoFetch()
                _ = await fetchReviewForwardInfo(
                    sessionId: sessionId,
                    capturedContext: ctx,
                    capturedHostGen: hostGen,
                    capturedGen: infoGen,
                    preserveError: true
                )
            }
            return false
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, isStillCurrent(), let s = self.state, s.activeSessionId == sessionId else { return }
                s.reviewForwardSending = false
                s.reviewForwardError = "Couldn’t reach host to send findings"
                s.markDirty()
            }
            if isStillCurrent() {
                let infoGen = beginReviewForwardInfoFetch()
                _ = await fetchReviewForwardInfo(
                    sessionId: sessionId,
                    capturedContext: ctx,
                    capturedHostGen: hostGen,
                    capturedGen: infoGen,
                    preserveError: true
                )
            }
            return false
        }
    }

    /// Dispatches selected structured review findings via `POST /api/sessions/:id/review-fix-selected`.
    @discardableResult
    func submitFixSelectedFindings(
        sessionId: String,
        info: ReviewForwardInfoModel,
        findingIds: [String],
        allowStale: Bool = false,
        clientId: String? = nil
    ) async -> ForwardSelectedFindingsResultModel? {
        let snap = snapshotRequestContextWithHostGen()
        let sendGen = beginReviewForwardSend()
        return await submitFixSelectedFindings(
            sessionId: sessionId,
            info: info,
            findingIds: findingIds,
            allowStale: allowStale,
            capturedContext: snap.context,
            capturedHostGen: snap.hostGen,
            capturedSendGen: sendGen,
            clientId: clientId
        )
    }

    @discardableResult
    internal func submitFixSelectedFindings(
        sessionId: String,
        info: ReviewForwardInfoModel,
        findingIds: [String],
        allowStale: Bool = false,
        capturedContext: AtomicRequestContext,
        capturedHostGen: UInt64,
        capturedSendGen: UInt64? = nil,
        clientId: String? = nil
    ) async -> ForwardSelectedFindingsResultModel? {
        let ctx = capturedContext
        let hostGen = capturedHostGen
        let myGen: UInt64 = capturedSendGen ?? beginReviewForwardSend()
        let isStillCurrent: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.currentHostSwitchGen == hostGen &&
                self.stateLock.withLock { self.reviewForwardSendGen == myGen }
        }

        let effectiveAllowStale = info.effectiveAllowStale(allowStale)
        guard !sessionId.isEmpty,
              info.blockedReason == nil,
              (!info.stale || effectiveAllowStale),
              let payload = Self.buildFixSelectedFindingsPayload(
                  info: info,
                  findingIds: findingIds,
                  clientId: clientId,
                  allowStale: effectiveAllowStale
              ),
              let encoded = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/sessions/\(encoded)/review-fix-selected", relativeTo: ctx.baseURL) else {
            DispatchQueue.main.async { [weak self] in
                guard let self, isStillCurrent(), let s = self.state, s.activeSessionId == sessionId else { return }
                s.reviewForwardSending = false
                s.markDirty()
            }
            return nil
        }

        let staleKey = effectiveAllowStale
            ? "stale:\(info.currentDiffDigest ?? ""):\(info.currentHeadOid ?? "")"
            : "fresh"
        let opKey = "fix:\(sessionId):\(info.reviewOf):\(findingIds.sorted().joined(separator: ",")):\(staleKey)"
        // Invalidate any in-flight `review-info` refresh started before this mutation AND clear its loading flag so UI never wedges.
        _ = beginReviewForwardInfoFetch()
        DispatchQueue.main.async { [weak self] in
            guard let self, isStillCurrent(), let s = self.state, s.activeSessionId == sessionId else { return }
            _ = s.bumpReviewInfoFetchSeq(invalidatingLoading: true)
            s.reviewForwardSending = true
            s.reviewForwardError = nil
            s.markDirty()
        }

        let req = Self.makeAuthenticatedPost(url: url, body: payload, context: ctx)
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(code),
               let result = try? JSONDecoder().decode(ForwardSelectedFindingsResultModel.self, from: data) {
                let targetTitle = info.cleanTargetTitle
                let sentSet = Set(result.findingIds)
                DispatchQueue.main.async { [weak self] in
                    guard let self, isStillCurrent(), let s = self.state, s.activeSessionId == sessionId else { return }
                    s.reviewForwardSending = false
                    s.reviewForwardInfoStale = false
                    s.reviewForwardAllowStale = false
                    s.reviewForwardClientIdByOpKey.removeValue(forKey: opKey)
                    if var curInfo = s.reviewForwardInfo, curInfo.sessionId == sessionId {
                        for idx in curInfo.findings.indices where sentSet.contains(curInfo.findings[idx].id) {
                            curInfo.findings[idx].state = "sent"
                        }
                        s.reviewForwardInfo = curInfo
                    }
                    s.reviewForwardSelectedFindingIds.subtract(sentSet)
                    s.reviewForwardSentSelectedSummary = (
                        sentCount: result.sentCount,
                        omittedCount: result.omittedIds?.count ?? 0
                    )
                    s.reviewForwardError = nil
                    let noun = result.sentCount == 1 ? "finding" : "findings"
                    s.composerStatusNote = "Sent \(result.sentCount) \(noun) to \(targetTitle)"
                    s.composerStatusExpiry = s.elapsedTime + 3.2
                    s.markDirty()
                }
                if currentHostSwitchGen == hostGen {
                    fetchOrchestration(sessionId: sessionId)
                    _ = await fetchFlowSnapshot()
                }
                return result
            }

            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let serverErr = (obj?["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let errMsg = (serverErr?.isEmpty == false) ? serverErr! : "Couldn’t send selected findings (HTTP \(code))"
            DispatchQueue.main.async { [weak self] in
                guard let self, isStillCurrent(), let s = self.state, s.activeSessionId == sessionId else { return }
                s.reviewForwardSending = false
                s.reviewForwardError = errMsg
                s.markDirty()
            }
            if isStillCurrent() {
                let infoGen = beginReviewForwardInfoFetch()
                _ = await fetchReviewForwardInfo(
                    sessionId: sessionId,
                    capturedContext: ctx,
                    capturedHostGen: hostGen,
                    capturedGen: infoGen,
                    preserveError: true
                )
            }
            return nil
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, isStillCurrent(), let s = self.state, s.activeSessionId == sessionId else { return }
                s.reviewForwardSending = false
                s.reviewForwardError = "Couldn’t reach host to send selected findings"
                s.markDirty()
            }
            if isStillCurrent() {
                let infoGen = beginReviewForwardInfoFetch()
                _ = await fetchReviewForwardInfo(
                    sessionId: sessionId,
                    capturedContext: ctx,
                    capturedHostGen: hostGen,
                    capturedGen: infoGen,
                    preserveError: true
                )
            }
            return nil
        }
    }

    /// Updates a structured review finding's state (`"dismissed"` | `"open"` | `"addressed"`)
    /// via `POST /api/reviews/findings/:findingId/state`.
    @discardableResult
    func updateReviewFindingState(
        sessionId: String,
        findingId: String,
        newState: String
    ) async -> ReviewFindingModel? {
        let snap = snapshotRequestContextWithHostGen()
        return await updateReviewFindingState(
            sessionId: sessionId,
            findingId: findingId,
            newState: newState,
            capturedContext: snap.context,
            capturedHostGen: snap.hostGen
        )
    }

    @discardableResult
    internal func updateReviewFindingState(
        sessionId: String,
        findingId: String,
        newState: String,
        capturedContext: AtomicRequestContext,
        capturedHostGen: UInt64
    ) async -> ReviewFindingModel? {
        let ctx = capturedContext
        let hostGen = capturedHostGen
        let cleanState = newState.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleanState == "open" || cleanState == "dismissed" || cleanState == "addressed",
              !findingId.isEmpty,
              let encodedId = Self.encodePathSegment(findingId),
              let url = URL(string: "/api/reviews/findings/\(encodedId)/state", relativeTo: ctx.baseURL) else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == hostGen, let s = self.state, s.activeSessionId == sessionId else { return }
                if s.reviewForwardUpdatingFindingId == findingId {
                    s.reviewForwardUpdatingFindingId = nil
                }
                s.markDirty()
            }
            return nil
        }

        // Invalidate any in-flight `review-info` refresh ONLY if this session is still active, and clear its loading flag so UI never wedges.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentHostSwitchGen == hostGen, let s = self.state, s.activeSessionId == sessionId else { return }
            _ = self.beginReviewForwardInfoFetch()
            _ = s.bumpReviewInfoFetchSeq(invalidatingLoading: true)
            s.reviewForwardUpdatingFindingId = findingId
            s.reviewForwardError = nil
            if cleanState == "dismissed" {
                s.reviewForwardSelectedFindingIds.remove(findingId)
            }
            s.markDirty()
        }

        let req = Self.makeAuthenticatedPost(url: url, body: ["state": cleanState], context: ctx)
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            struct Envelope: Decodable {
                let ok: Bool?
                let finding: ReviewFindingModel
            }
            if (200..<300).contains(code),
               let decoded = try? JSONDecoder().decode(Envelope.self, from: data) {
                let updated = decoded.finding
                // Bump generation & seq ONLY if this session is still active so a late completion from a previous session never invalidates the current session's refresh.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentHostSwitchGen == hostGen, let s = self.state, s.activeSessionId == sessionId else { return }
                    _ = self.beginReviewForwardInfoFetch()
                    _ = s.bumpReviewInfoFetchSeq(invalidatingLoading: true)
                    if var curInfo = s.reviewForwardInfo, curInfo.sessionId == sessionId {
                        if let idx = curInfo.findings.firstIndex(where: { $0.id == findingId }) {
                            curInfo.findings[idx].state = updated.state
                            curInfo.findings[idx].updatedAt = updated.updatedAt
                            s.reviewForwardInfo = curInfo
                        }
                    }
                    if updated.state == "dismissed" {
                        s.reviewForwardSelectedFindingIds.remove(findingId)
                    }
                    if s.reviewForwardUpdatingFindingId == findingId {
                        s.reviewForwardUpdatingFindingId = nil
                    }
                    s.markDirty()
                }
                return updated
            }

            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let serverErr = (obj?["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let errMsg = (serverErr?.isEmpty == false) ? serverErr! : "Couldn’t update finding (HTTP \(code))"
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == hostGen, let s = self.state, s.activeSessionId == sessionId else { return }
                if s.reviewForwardUpdatingFindingId == findingId {
                    s.reviewForwardUpdatingFindingId = nil
                }
                s.reviewForwardError = errMsg
                s.markDirty()
            }
            return nil
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == hostGen, let s = self.state, s.activeSessionId == sessionId else { return }
                if s.reviewForwardUpdatingFindingId == findingId {
                    s.reviewForwardUpdatingFindingId = nil
                }
                s.reviewForwardError = "Couldn’t reach host to update finding"
                s.markDirty()
            }
            return nil
        }
    }

    /// Launches a 1-click cross-model council via `POST /api/sessions/:id/council`.
    @discardableResult
    func launchCouncil(sessionId: String) async -> Bool {
        let snap = snapshotRequestContextWithHostGen()
        guard tryReserveCouncilLaunch(sessionId: sessionId) else { return false }
        return await launchCouncil(
            sessionId: sessionId,
            capturedContext: snap.context,
            capturedHostGen: snap.hostGen,
            alreadyReserved: true
        )
    }

    /// Launches a 1-click cross-model council via `POST /api/sessions/:id/council` using a synchronously
    /// captured host/auth snapshot + hostGen guard, centrally deduped via `inFlightCouncilSessionIds` with
    /// guaranteed cleanup on every exit and across host switches.
    @discardableResult
    internal func launchCouncil(
        sessionId: String,
        capturedContext: AtomicRequestContext,
        capturedHostGen: UInt64,
        alreadyReserved: Bool = false
    ) async -> Bool {
        let ctx = capturedContext
        let hostGen = capturedHostGen
        if !alreadyReserved {
            guard tryReserveCouncilLaunch(sessionId: sessionId) else { return false }
        }
        defer {
            releaseCouncilLaunch(sessionId: sessionId, expectedHostGen: hostGen)
        }
        let releaseReservationOnMain: (@MainActor () -> Void) = { [weak self] in
            guard let self, self.currentHostSwitchGen == hostGen, let s = self.state else { return }
            s.councilLaunchingSessionIds.remove(sessionId)
            s.markDirty()
        }
        guard !sessionId.isEmpty,
              let encoded = Self.encodePathSegment(sessionId),
              let url = URL(string: "/api/sessions/\(encoded)/council", relativeTo: ctx.baseURL) else {
            await releaseReservationOnMain()
            return false
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentHostSwitchGen == hostGen, let s = self.state else { return }
            s.councilLaunchingSessionIds.insert(sessionId)
            s.markDirty()
        }

        let payload = Self.buildCouncilLaunchPayload()
        let req = Self.makeAuthenticatedPost(url: url, body: payload, context: ctx)
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if (200..<300).contains(code) {
                let auditorsCount = (obj?["auditors"] as? [[String: Any]])?.count ?? 0
                let statusMsg: String = {
                    if auditorsCount == 1 {
                        return "Council started (1 auditor)"
                    } else if auditorsCount > 1 {
                        return "Council started (\(auditorsCount) auditors)"
                    } else {
                        return "Council started"
                    }
                }()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentHostSwitchGen == hostGen, let s = self.state else { return }
                    s.councilLaunchingSessionIds.remove(sessionId)
                    s.composerStatusNote = statusMsg
                    s.composerStatusExpiry = s.elapsedTime + 3.2
                    s.markDirty()
                }
                if currentHostSwitchGen == hostGen {
                    fetchOrchestration(sessionId: sessionId)
                    _ = await fetchFlowSnapshot()
                }
                return true
            }
            let errMsg = (obj?["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == hostGen, let s = self.state else { return }
                s.councilLaunchingSessionIds.remove(sessionId)
                s.composerStatusNote = (errMsg?.isEmpty == false)
                    ? errMsg!
                    : "Could not start council (HTTP \(code))"
                s.composerStatusExpiry = s.elapsedTime + 3.2
                s.markDirty()
            }
            if currentHostSwitchGen == hostGen {
                _ = await fetchFlowSnapshot()
            }
            return false
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == hostGen, let s = self.state else { return }
                s.councilLaunchingSessionIds.remove(sessionId)
                s.composerStatusNote = "Could not reach host to start council"
                s.composerStatusExpiry = s.elapsedTime + 3.0
                s.markDirty()
            }
            return false
        }
    }

    internal func scheduleDebouncedFlowRefresh() {
        let prevTask: Task<Void, Never>? = stateLock.withLock {
            let old = flowDebounceTask
            flowDebounceTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, let self else { return }
                _ = await self.fetchFlowSnapshot()
            }
            return old
        }
        prevTask?.cancel()
    }
}
