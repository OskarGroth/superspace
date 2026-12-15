import Foundation
import SuperspaceCore

/// Authenticated HTTPS/Tailscale long-poll transport (`POST /api/desktop/remote/register`,
/// `POST /api/desktop/remote/poll`, `POST /api/desktop/remote/respond`) activated strictly when
/// `Superspace.app` is paired to a remote Tailscale host (`*.ts.net` or `100.64.0.0/10`).
///
/// Delegates wire auth, `remoteToken` parsing/binding/401-refresh, and long-poll framing directly
/// to `SuperspaceCore.DesktopRemoteBridgeWireClient` while hydrating & unlinking local ephemeral
/// screenshot temp files safely via `DesktopObserver`.
final class DesktopRemoteBridgeTransport: @unchecked Sendable {
    typealias RPCDispatchHandler = @Sendable (
        _ reqId: String,
        _ method: String,
        _ params: [String: Any],
        _ connGen: UInt64,
        _ respond: @escaping @Sendable (_ ok: Bool, _ result: Any?, _ error: DesktopAXError?) -> Void
    ) -> Void

    private let wireClient: DesktopRemoteBridgeWireClient

    init(
        deviceId: String,
        hostURLProvider: @escaping @Sendable () -> URL,
        secretProvider: @escaping @Sendable () -> String?,
        capabilitiesProvider: @escaping @Sendable () -> DesktopTCCCapabilities,
        onReleaseAllEvent: @escaping @Sendable (_ reason: String?) -> Void,
        onRPCRequest: @escaping RPCDispatchHandler,
        onSessionConnected: @escaping @Sendable () -> UInt64,
        onSessionDisconnected: @escaping @Sendable (_ connGen: UInt64) -> Void,
        isConnectionValid: @escaping @Sendable (_ connGen: UInt64) -> Bool
    ) {
        self.wireClient = DesktopRemoteBridgeWireClient(
            deviceId: deviceId,
            hostURLProvider: hostURLProvider,
            secretProvider: secretProvider,
            capabilitiesProvider: {
                capabilitiesProvider().jsonDictionary
            },
            onReleaseAllEvent: onReleaseAllEvent,
            onRPCRequest: { reqId, method, params, connGen, respond in
                onRPCRequest(reqId, method, params, connGen) { ok, result, axErr in
                    let wireErr = axErr.map {
                        DesktopRemoteWireError(status: $0.status, code: $0.code, message: $0.message)
                    }
                    respond(ok, result, wireErr)
                }
            },
            onSessionConnected: onSessionConnected,
            onSessionDisconnected: onSessionDisconnected,
            isConnectionValid: isConnectionValid,
            payloadPreparer: { ok, result, error in
                // Hydrate any local ephemeral `imagePath` into bounded `imageBase64` for remote Tailscale transport,
                // ALWAYS strip `imagePath` so local filesystem paths never leave this Mac, unlink the local file
                // immediately, and FAIL CLOSED if reading the ephemeral file fails.
                var tempPathToUnlink: String? = nil
                var effectiveOK = ok
                var effectiveError = error
                var wireResult: Any? = result

                if var dict = result as? [String: Any], let imgPath = dict["imagePath"] as? String {
                    tempPathToUnlink = imgPath
                    dict.removeValue(forKey: "imagePath")
                    if effectiveOK {
                        if dict["imageBase64"] == nil {
                            if let data = DesktopRemoteBridgeTransport.readBoundedTempImage(atPath: imgPath) {
                                dict["imageBase64"] = data.base64EncodedString()
                                if dict["bytes"] == nil {
                                    dict["bytes"] = data.count
                                }
                                wireResult = dict
                            } else {
                                effectiveOK = false
                                wireResult = nil
                                effectiveError = DesktopRemoteWireError(
                                    status: 500,
                                    code: "ephemeral_image_unavailable",
                                    message: "Failed to read ephemeral desktop image for remote Tailscale handoff."
                                )
                            }
                        } else {
                            wireResult = dict
                        }
                    } else {
                        wireResult = nil
                    }
                }

                let cleanupPath = tempPathToUnlink
                return (
                    ok: effectiveOK,
                    result: wireResult,
                    error: effectiveError,
                    cleanup: {
                        DesktopObserver.unlinkTempImageIfPresent(cleanupPath)
                    }
                )
            }
        )
    }

    var activeTokenBinding: DesktopRemoteTokenBinding? {
        wireClient.activeTokenBinding
    }

    /// Starts the remote Tailscale supervision loop if not already running.
    func start() {
        wireClient.start()
    }

    /// Immediately stops the remote Tailscale supervision loop and cancels any in-flight poll or respond tasks.
    func stop() {
        wireClient.stop()
    }

    /// Cancels the current remote poll session so it re-registers cleanly against the new host URL.
    func restartForHostChange() {
        wireClient.restartForHostChange()
    }

    private static func readBoundedTempImage(atPath path: String) -> Data? {
        let dirPrefix = DesktopObserver.tempFramesDirectoryURL.path + "/"
        guard path.hasPrefix(dirPrefix) else { return nil }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              !data.isEmpty,
              data.count <= DesktopObserver.maxEncodedImageBytes else {
            return nil
        }
        return data
    }
}
