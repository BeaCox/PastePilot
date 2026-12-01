import CryptoKit
import Foundation
import LocalAuthentication
import os
import Security

public enum ProtectedHistoryError: LocalizedError {
    case authenticationUnavailable
    case keychain(OSStatus)
    case locked
    case invalidPayload

    public var errorDescription: String? {
        switch self {
        case .authenticationUnavailable:
            "This Mac cannot authenticate access to protected history.".localized
        case let .keychain(status):
            "Keychain error (%d).".localized(Int(status))
        case .locked:
            "Protected history is locked.".localized
        case .invalidPayload:
            "Protected history data is invalid.".localized
        }
    }
}

public protocol ProtectedHistoryKeyStoring: Sendable {
    func loadOrCreateKey(authenticationContext: LAContext?) throws -> Data
}

public struct KeychainProtectedHistoryKeyStore: ProtectedHistoryKeyStoring {
    private let service = "com.beacox.PastePilot.protected-history"
    private let account = "encryption-key-v1"

    public init() {}

    public func loadOrCreateKey(authenticationContext: LAContext?) throws -> Data {
        var lookup: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let authenticationContext {
            lookup[kSecUseAuthenticationContext as String] = authenticationContext
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecSuccess {
            guard let data = result as? Data, data.count == 32 else {
                throw ProtectedHistoryError.invalidPayload
            }
            return data
        }
        guard status == errSecItemNotFound else {
            throw ProtectedHistoryError.keychain(status)
        }

        var key = Data(count: 32)
        let randomStatus = key.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, 32, bytes.baseAddress!)
        }
        guard randomStatus == errSecSuccess else {
            throw ProtectedHistoryError.keychain(randomStatus)
        }
        let addition: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: key,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let addStatus = SecItemAdd(addition as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            return try loadOrCreateKey(authenticationContext: authenticationContext)
        }
        guard addStatus == errSecSuccess else {
            throw ProtectedHistoryError.keychain(addStatus)
        }
        return key
    }
}

public final class ProtectedHistoryVault: Sendable {
    private struct State: Sendable {
        var keyData: Data?
        var expiresAt: Date?

        mutating func discardExpiredKey() {
            guard let expiresAt, expiresAt <= Date() else { return }
            zeroAndClearKeyData()
        }

        mutating func zeroAndClearKeyData() {
            if var data = keyData {
                keyData = nil
                if !data.isEmpty {
                    data.resetBytes(in: 0..<data.count)
                }
            }
            expiresAt = nil
        }
    }

    private let keyStore: any ProtectedHistoryKeyStoring
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(keyStore: any ProtectedHistoryKeyStoring = KeychainProtectedHistoryKeyStore()) {
        self.keyStore = keyStore
    }

    public var isUnlocked: Bool {
        state.withLock { state in
            state.discardExpiredKey()
            return state.keyData != nil
        }
    }

    public func unlock(
        timeout: TimeInterval,
        authenticationContext: LAContext? = nil
    ) throws {
        let key = try keyStore.loadOrCreateKey(
            authenticationContext: authenticationContext
        )
        guard key.count == 32 else { throw ProtectedHistoryError.invalidPayload }
        state.withLock { state in
            state.zeroAndClearKeyData()
            state.keyData = key
            state.expiresAt = timeout > 0 ? Date().addingTimeInterval(timeout) : nil
        }
    }

    public func lockVault() {
        state.withLock { state in
            state.zeroAndClearKeyData()
        }
    }

    public func encrypt(_ plaintext: Data) throws -> Data {
        let key = try symmetricKey()
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else {
            throw ProtectedHistoryError.invalidPayload
        }
        return combined
    }

    public func decrypt(_ ciphertext: Data) throws -> Data {
        let key = try symmetricKey()
        do {
            let box = try AES.GCM.SealedBox(combined: ciphertext)
            return try AES.GCM.open(box, using: key)
        } catch {
            throw ProtectedHistoryError.invalidPayload
        }
    }

    private func symmetricKey() throws -> SymmetricKey {
        try state.withLock { state in
            state.discardExpiredKey()
            guard let keyData = state.keyData else { throw ProtectedHistoryError.locked }
            return SymmetricKey(data: keyData)
        }
    }
}

public protocol ProtectedHistoryAuthenticating: Sendable {
    func authenticate() async throws -> LAContext
}

public struct ProtectedHistoryAuthenticator: ProtectedHistoryAuthenticating {
    public init() {}

    public func authenticate() async throws -> LAContext {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            throw error ?? ProtectedHistoryError.authenticationUnavailable
        }
        try await context.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: "Unlock protected PastePilot history".localized
        )
        return context
    }
}
