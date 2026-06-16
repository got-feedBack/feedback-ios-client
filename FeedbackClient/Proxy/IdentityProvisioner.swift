// IdentityProvisioner.swift
// FeedbackClient

import Foundation
import Security

// NOTE(phase-2): Secure Enclave keys are technically compatible with swift-certificates'
// Certificate.PrivateKey(secKey:) path (signing via SecKeyCreateSignature works in-enclave,
// public key export works). SE is not used here because SecKeyCreateRandomKey with
// kSecAttrTokenIDSecureEnclave fails on the iOS Simulator, which is the required test target
// through Phase 4. Evaluate SE hardening in Phase 5 when physical-device testing begins.

/// Errors thrown during TLS identity provisioning.
enum IdentityProvisionerError: Error, LocalizedError {
    /// EC P-256 key generation failed; the underlying reason is included.
    case keyGenerationFailed(String)
    /// A Keychain operation returned an unexpected OSStatus.
    case keychainOperationFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .keyGenerationFailed(let reason):
            return "EC P-256 key generation failed: \(reason)"
        case .keychainOperationFailed(let status):
            let detail = SecCopyErrorMessageString(status, nil).map { $0 as String } ?? "unknown"
            return "Keychain operation failed (OSStatus \(status)): \(detail)"
        }
    }
}

/// Manages the localhost TLS identity stored in the app's Keychain.
///
/// All entry points are idempotent. This type is extended in subsequent chunks to add
/// certificate construction (CHUNK 3), Keychain import and SecIdentity pairing (CHUNK 4),
/// and the full `provisionIdentity()` integration surface (CHUNK 5).
struct IdentityProvisioner {

    // Reverse-DNS tag that uniquely identifies the localhost TLS private key in this
    // app's Keychain, distinguishing it from any other key this app might create.
    private static let privateKeyTag: Data = {
        // SAFETY: the string literal is valid ASCII (subset of UTF-8); .utf8 encoding
        // of an ASCII string literal cannot return nil.
        "com.feedback.FeedbackClient.proxy.localhost-tls-key".data(using: .utf8)!
    }()

    /// Retrieve or generate the EC P-256 private key for the localhost TLS certificate.
    ///
    /// Idempotent: if a key bearing the application tag already exists in the app's
    /// Keychain it is returned directly. A new key is generated and persisted only when
    /// none is found.
    ///
    /// The returned `SecKey` is suitable for wrapping with `Certificate.PrivateKey(_:)`
    /// in the certificate-construction step (CHUNK 3).
    ///
    /// - Returns: The existing or newly generated EC P-256 private key.
    /// - Throws: `IdentityProvisionerError` on key-generation or Keychain failure.
    static func provisionPrivateKey() throws -> SecKey {
        if let existing = try findExistingPrivateKey() {
            return existing
        }
        return try generateAndStorePrivateKey()
    }

    // MARK: - Private

    /// Look up the persisted private key by application tag.
    ///
    /// - Returns: The `SecKey` if found, or `nil` if no matching item exists.
    /// - Throws: `IdentityProvisionerError.keychainOperationFailed` for errors other
    ///   than `errSecItemNotFound`.
    private static func findExistingPrivateKey() throws -> SecKey? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag: privateKeyTag,
            kSecReturnRef: true,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)

        switch status {
        case errSecSuccess:
            guard let item else {
                // errSecSuccess with a nil item should never happen; treat as internal error.
                throw IdentityProvisionerError.keychainOperationFailed(errSecInternalError)
            }
            // SAFETY: SecItemCopyMatching with kSecReturnRef: true on kSecClassKey always
            // yields a SecKey on errSecSuccess (Security.framework API contract). A conditional
            // cast (as? SecKey) is a compiler error for CF types because the syntax is
            // indistinguishable from a no-op unwrap; the forced cast is the correct form here.
            return item as! SecKey
        case errSecItemNotFound:
            return nil
        default:
            throw IdentityProvisionerError.keychainOperationFailed(status)
        }
    }

    /// Generate an EC P-256 key pair and persist the private key in the Keychain.
    ///
    /// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` ensures the key is available
    /// as long as the device has been unlocked since boot, is not backed up or migrated,
    /// and cannot be restored on a different device — appropriate for a locally generated
    /// TLS credential.
    ///
    /// - Returns: The newly generated private `SecKey`.
    /// - Throws: `IdentityProvisionerError.keyGenerationFailed` if generation fails.
    private static func generateAndStorePrivateKey() throws -> SecKey {
        let privateKeyAttributes: [CFString: Any] = [
            kSecAttrIsPermanent: true,
            kSecAttrApplicationTag: privateKeyTag,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let keyAttributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
            kSecPrivateKeyAttrs: privateKeyAttributes,
        ]

        var cfError: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(keyAttributes as CFDictionary, &cfError) else {
            let reason = cfError?.takeRetainedValue().localizedDescription
                ?? "SecKeyCreateRandomKey returned nil without providing an error"
            throw IdentityProvisionerError.keyGenerationFailed(reason)
        }
        return privateKey
    }
}
