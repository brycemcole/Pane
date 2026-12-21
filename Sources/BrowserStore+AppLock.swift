import LocalAuthentication

extension BrowserStore {
    func unlock() async {
        guard !isUnlocking else { return }
        isUnlocking = true
        unlockAttemptedInSession = true
        defer { isUnlocking = false }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            showToast(error?.localizedDescription ?? "Set up Face ID or a device passcode in Settings to unlock Pane.")
            return
        }
        if (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock Pane")) == true {
            isLocked = false
        }
    }
}
