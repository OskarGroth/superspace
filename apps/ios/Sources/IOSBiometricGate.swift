import Foundation
import LocalAuthentication

/// Face ID / Touch ID / device-passcode confirmation gate for high-risk `defaultToNo` approval cards.
/// Always fails closed if authentication is cancelled, unavailable, or errors.
final class IOSBiometricGate {
    func confirm(reason: String, completion: @escaping @MainActor (Bool) -> Void) {
        let context = LAContext()
        context.localizedCancelTitle = "Cancel"

        var authError: NSError?
        let policy: LAPolicy = .deviceOwnerAuthentication
        let safeReason = reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Confirm high-risk Superspace approval"
            : reason

        guard context.canEvaluatePolicy(policy, error: &authError) else {
            Task { @MainActor in
                completion(false)
            }
            return
        }

        context.evaluatePolicy(policy, localizedReason: safeReason) { success, _ in
            Task { @MainActor in
                completion(success)
            }
        }
    }
}
