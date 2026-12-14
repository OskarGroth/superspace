import Foundation

// MARK: - Human Simulator Grant Model (Matches shared/types.ts SimGrantRecord)

/// Explicit, time-bounded human authorization allowing one active agent session
/// to interact with a specific iOS Simulator UDID on the host Mac.
public struct SimGrantModel: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let sessionId: String
    public let udid: String
    public let deviceName: String?
    public let grantedBy: String
    public let createdAt: Double
    public let expiresAt: Double
    public let revokedAt: Double?

    public init(
        id: String,
        sessionId: String,
        udid: String,
        deviceName: String? = nil,
        grantedBy: String = "human",
        createdAt: Double,
        expiresAt: Double,
        revokedAt: Double? = nil
    ) {
        self.id = id
        self.sessionId = sessionId
        self.udid = udid
        self.deviceName = deviceName
        self.grantedBy = grantedBy
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, sessionId, udid, deviceName, grantedBy, createdAt, expiresAt, revokedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.sessionId = try c.decode(String.self, forKey: .sessionId)
        self.udid = try c.decode(String.self, forKey: .udid)
        let rawName = try c.decodeIfPresent(String.self, forKey: .deviceName)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.deviceName = (rawName?.isEmpty == false) ? rawName : nil
        self.grantedBy = try c.decodeIfPresent(String.self, forKey: .grantedBy) ?? "human"
        self.createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        self.expiresAt = try c.decodeIfPresent(Double.self, forKey: .expiresAt) ?? 0
        self.revokedAt = try c.decodeIfPresent(Double.self, forKey: .revokedAt)
    }

    /// Whether this grant is currently active (not revoked and not expired).
    public func isActive(nowMs: Double = Date().timeIntervalSince1970 * 1000.0) -> Bool {
        revokedAt == nil && expiresAt > nowMs
    }

    /// Remaining validity rounded up to whole minutes (minimum 1 while active, 0 once expired/revoked).
    public func remainingMinutes(nowMs: Double = Date().timeIntervalSince1970 * 1000.0) -> Int {
        guard isActive(nowMs: nowMs) else { return 0 }
        return max(1, Int(ceil((expiresAt - nowMs) / 60_000.0)))
    }
}

private struct SimGrantsListEnvelope: Codable {
    let grants: [SimGrantModel]
}

private struct SimGrantSingleEnvelope: Codable {
    let grant: SimGrantModel
}

// MARK: - Simulator Human Grants Client Extension

public extension SuperspaceClient {
    /// Decodes a `GET /api/swiftui/simulators/grants` response payload (`{ "grants": [...] }` or bare array).
    static func parseSimGrants(_ data: Data) -> [SimGrantModel] {
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(SimGrantsListEnvelope.self, from: data) {
            return envelope.grants
        }
        if let bare = try? decoder.decode([SimGrantModel].self, from: data) {
            return bare
        }
        return []
    }

    /// Decodes a `POST /api/swiftui/simulators/grants` response payload (`{ "grant": {...} }` or bare object).
    static func parseSimGrantResponse(_ data: Data) -> SimGrantModel? {
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(SimGrantSingleEnvelope.self, from: data) {
            return envelope.grant
        }
        return try? decoder.decode(SimGrantModel.self, from: data)
    }

    /// Fetches active human Simulator grants (`GET /api/swiftui/simulators/grants`) and syncs `state.simGrants`.
    @discardableResult
    func fetchSimGrants(sessionId: String? = nil) async -> [SimGrantModel] {
        let reqOrigin = originString
        var components = URLComponents()
        components.path = "/api/swiftui/simulators/grants"
        if let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            components.queryItems = [URLQueryItem(name: "sessionId", value: sid)]
        }
        guard let url = components.url(relativeTo: baseURL) else { return [] }
        var req = URLRequest(url: url)
        req.setValue(reqOrigin, forHTTPHeaderField: "Origin")
        applyAuthHeaders(to: &req)
        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }
            let grants = Self.parseSimGrants(data)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.originString == reqOrigin, let s = self.state else { return }
                s.simGrants = grants
                s.markDirty()
            }
            return grants
        } catch {
            return []
        }
    }

    /// Explicitly grants an active session time-bounded access to a Simulator UDID
    /// (`POST /api/swiftui/simulators/grants` via an atomic host/auth request snapshot).
    @discardableResult
    internal func grantSimAccess(
        sessionId: String,
        udid: String,
        ttlMs: Int = 900_000,
        capturedContext: AtomicRequestContext? = nil,
        capturedHostGen: UInt64? = nil
    ) async -> SimGrantModel? {
        let cleanSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUdid = udid.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = snapshotRequestContextWithHostGen()
        let ctx = capturedContext ?? fallback.context
        let myHostGen = capturedHostGen ?? fallback.hostGen
        guard stateLock.withLock({ self.hostSwitchGen == myHostGen }),
              !cleanSid.isEmpty,
              !cleanUdid.isEmpty,
              let url = URL(string: "/api/swiftui/simulators/grants", relativeTo: ctx.baseURL) else {
            return nil
        }
        let clampedTTL = max(60_000, ttlMs)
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
            "sessionId": cleanSid,
            "udid": cleanUdid,
            "ttlMs": clampedTTL
        ])
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code >= 200 && code < 300, let grant = Self.parseSimGrantResponse(data) else {
                let errObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let errMsg = (errObj?["error"] as? String) ?? "Could not grant Simulator access (HTTP \(code))"
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.stateLock.withLock({ self.hostSwitchGen == myHostGen }),
                          self.originString == ctx.origin, let s = self.state else { return }
                    s.composerStatusNote = errMsg
                    s.composerStatusExpiry = s.elapsedTime + 3.0
                    s.markDirty()
                }
                return nil
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.stateLock.withLock({ self.hostSwitchGen == myHostGen }),
                      self.originString == ctx.origin, let s = self.state else { return }
                s.simGrants.removeAll { $0.id == grant.id || ($0.sessionId == grant.sessionId && $0.udid.caseInsensitiveCompare(grant.udid) == .orderedSame) }
                s.simGrants.append(grant)
                let mins = max(1, grant.remainingMinutes())
                s.composerStatusNote = "Agent granted Simulator access for \(mins)m"
                s.composerStatusExpiry = s.elapsedTime + 2.8
                s.markDirty()
            }
            if stateLock.withLock({ self.hostSwitchGen == myHostGen }) {
                _ = await fetchSimGrants()
            }
            return grant
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.stateLock.withLock({ self.hostSwitchGen == myHostGen }),
                      self.originString == ctx.origin, let s = self.state else { return }
                s.composerStatusNote = "Could not grant Simulator access"
                s.composerStatusExpiry = s.elapsedTime + 3.0
                s.markDirty()
            }
            return nil
        }
    }

    /// Immediately revokes an active human Simulator grant (`DELETE /api/swiftui/simulators/grants/<id>`).
    @discardableResult
    internal func revokeSimGrant(
        grantId: String,
        capturedContext: AtomicRequestContext? = nil,
        capturedHostGen: UInt64? = nil
    ) async -> Bool {
        let cleanId = grantId.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = snapshotRequestContextWithHostGen()
        let ctx = capturedContext ?? fallback.context
        let myHostGen = capturedHostGen ?? fallback.hostGen
        guard stateLock.withLock({ self.hostSwitchGen == myHostGen }),
              !cleanId.isEmpty,
              let encoded = Self.encodePathSegment(cleanId),
              let url = URL(string: "/api/swiftui/simulators/grants/\(encoded)", relativeTo: ctx.baseURL) else {
            return false
        }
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
            let ok = (code >= 200 && code < 300)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.stateLock.withLock({ self.hostSwitchGen == myHostGen }),
                      self.originString == ctx.origin, let s = self.state else { return }
                if ok {
                    s.simGrants.removeAll { $0.id == cleanId }
                    s.composerStatusNote = "Simulator access revoked"
                    s.composerStatusExpiry = s.elapsedTime + 2.6
                } else {
                    s.composerStatusNote = "Revocation failed (HTTP \(code)) — access may still be active"
                    s.composerStatusExpiry = s.elapsedTime + 4.0
                }
                s.markDirty()
            }
            if stateLock.withLock({ self.hostSwitchGen == myHostGen }) {
                _ = await fetchSimGrants()
            }
            return ok
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.stateLock.withLock({ self.hostSwitchGen == myHostGen }),
                      self.originString == ctx.origin, let s = self.state else { return }
                s.composerStatusNote = "Revocation failed — access may still be active"
                s.composerStatusExpiry = s.elapsedTime + 4.0
                s.markDirty()
            }
            if stateLock.withLock({ self.hostSwitchGen == myHostGen }) {
                _ = await fetchSimGrants()
            }
            return false
        }
    }
}
