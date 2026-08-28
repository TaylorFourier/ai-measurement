import Combine
import Foundation
import Security

@MainActor
final class Werk24ConfigurationStore: ObservableObject {
    @Published private(set) var endpoint: String
    @Published private(set) var hasAccessToken: Bool

    private let defaults: UserDefaults
    private let endpointKey = "werk24.proxy.endpoint"
    private let keychainService = "com.local.AIMeasureDemo.werk24-proxy"
    private let keychainAccount = "access-token"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        endpoint = defaults.string(forKey: endpointKey) ?? ""
        hasAccessToken = Self.readToken(
            service: keychainService,
            account: keychainAccount
        ) != nil
    }

    var configuration: Werk24ProxyClient.Configuration? {
        guard let url = URL(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https",
              url.host != nil else { return nil }
        return Werk24ProxyClient.Configuration(
            baseURL: url,
            accessToken: Self.readToken(service: keychainService, account: keychainAccount)
        )
    }

    func save(endpoint: String, accessToken: String) throws {
        let trimmedEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedEndpoint),
              url.scheme?.lowercased() == "https",
              url.host != nil else {
            throw Werk24ProxyClient.ClientError.invalidConfiguration
        }

        let trimmedToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            try Self.storeToken(
                trimmedToken,
                service: keychainService,
                account: keychainAccount
            )
        } else if !hasAccessToken {
            Self.deleteToken(service: keychainService, account: keychainAccount)
        }
        defaults.set(trimmedEndpoint, forKey: endpointKey)
        self.endpoint = trimmedEndpoint
        hasAccessToken = Self.readToken(
            service: keychainService,
            account: keychainAccount
        ) != nil
    }

    func removeAccessToken() {
        Self.deleteToken(service: keychainService, account: keychainAccount)
        hasAccessToken = false
    }

    private static func readToken(service: String, account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func storeToken(
        _ token: String,
        service: String,
        account: String
    ) throws {
        deleteToken(service: service, account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw Werk24ConfigurationError.keychain(status)
        }
    }

    private static func deleteToken(service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

private enum Werk24ConfigurationError: LocalizedError {
    case keychain(OSStatus)

    var errorDescription: String? {
        "无法安全保存代理访问令牌，请稍后重试。"
    }
}
