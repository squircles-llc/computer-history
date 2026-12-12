@testable import App

/// Decisions a test can change between permission checks. Unspecified permissions are allowed.
@MainActor final class TestPermissions {
    private var decisions: [Permission: PermissionState] = [:]

    subscript(_ permission: Permission) -> PermissionState {
        get { decisions[permission] ?? .allowed }
        set { decisions[permission] = newValue }
    }
}
