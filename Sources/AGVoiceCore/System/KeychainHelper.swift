import Foundation
import LocalAuthentication
import Security

public enum KeychainLoadResult: Equatable, Sendable {
    case found(String)
    case notFound
    case interactionRequired
}

public enum KeychainHelper {
    private static let service = "com.agvoice.app"
    private static let geminiAPIKeyAccount = "gemini_api_key"
    private static let lock = NSLock()
    private static var cachedKey: String?

    @discardableResult
    public static func saveGeminiAPIKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return deleteGeminiAPIKey()
        }

        let data = Data(trimmed.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: geminiAPIKeyAccount
        ]

        SecItemDelete(query as CFDictionary)

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock

        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecSuccess {
            lock.lock()
            cachedKey = trimmed
            lock.unlock()
            return true
        }
        return false
    }

    /// Loads the Gemini API key. When `allowUI` is false, never blocks on a macOS Keychain password dialog.
    public static func loadGeminiAPIKeyDetailed(allowUI: Bool = false) -> KeychainLoadResult {
        lock.lock()
        if let cached = cachedKey, !cached.isEmpty {
            lock.unlock()
            return .found(cached)
        }
        lock.unlock()

        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: geminiAPIKeyAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        if !allowUI {
            let laContext = LAContext()
            laContext.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = laContext
        }

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess,
           let data = result as? Data,
           let value = String(data: data, encoding: .utf8),
           !value.isEmpty {
            lock.lock()
            cachedKey = value
            lock.unlock()
            return .found(value)
        }

        if status == errSecInteractionNotAllowed || status == errSecAuthFailed {
            return .interactionRequired
        }

        if let envKey = ProcessInfo.processInfo.environment["GEMINI_API_KEY"], !envKey.isEmpty {
            return .found(envKey)
        }
        return .notFound
    }

    public static func loadGeminiAPIKey(allowUI: Bool = false) -> String {
        switch loadGeminiAPIKeyDetailed(allowUI: allowUI) {
        case .found(let value):
            return value
        case .notFound, .interactionRequired:
            return ""
        }
    }

    @discardableResult
    public static func deleteGeminiAPIKey() -> Bool {
        lock.lock()
        cachedKey = nil
        lock.unlock()

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: geminiAPIKeyAccount
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
