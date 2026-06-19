// IdentityProvisioner.swift
// FeedbackClient

import Foundation
import Security
import X509
import SwiftASN1

// NOTE: Secure Enclave (SE) keys are technically compatible with swift-certificates'
// Certificate.PrivateKey(secKey:) path. SE is not used here for two reasons:
// (1) SecKeyCreateRandomKey with kSecAttrTokenIDSecureEnclave fails on the iOS Simulator,
// which remains the required target for xcodebuild unit tests; (2) the key protects only
// a device-local TLS credential with no user data at stake — the security benefit of SE
// does not justify the simulator-incompatibility cost for this use case. Revisit if the
// app is ever distributed with a paid Developer account that enables on-device testing in CI.

/// Errors thrown during TLS identity provisioning.
enum IdentityProvisionerError: Error, LocalizedError {
    /// EC P-256 key generation failed; the underlying reason is included.
    case keyGenerationFailed(String)
    /// A Keychain operation returned an unexpected OSStatus.
    case keychainOperationFailed(OSStatus)
    /// X.509 certificate construction or DER serialization failed; the underlying reason is included.
    case certificateConstructionFailed(String)
    /// The private key and certificate could not be paired into a `SecIdentity`; the reason is included.
    case identityPairingFailed(String)

    var errorDescription: String? {
        switch self {
        case .keyGenerationFailed(let reason):
            return "EC P-256 key generation failed: \(reason)"
        case .keychainOperationFailed(let status):
            let detail = SecCopyErrorMessageString(status, nil).map { $0 as String } ?? "unknown"
            return "Keychain operation failed (OSStatus \(status)): \(detail)"
        case .certificateConstructionFailed(let reason):
            return "Certificate construction failed: \(reason)"
        case .identityPairingFailed(let reason):
            return "Identity pairing failed: \(reason)"
        }
    }
}

/// Provisions and manages the localhost TLS identity stored in the app's Keychain.
///
/// Three operations are exposed, each idempotent:
/// - `provisionPrivateKey()` — retrieves or generates the EC P-256 private key.
/// - `buildSelfSignedCertificate(privateKey:)` — constructs a self-signed X.509
///   certificate covering `localhost` and `127.0.0.1`.
/// - `provisionIdentity()` — top-level entry point that returns a matched
///   `SecIdentity` (private key + certificate pair) ready for use with
///   `NWProtocolTLS.Options`.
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
    /// in the certificate-construction step.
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

// MARK: - Certificate Construction

extension IdentityProvisioner {

    /// Build a self-signed X.509 v3 certificate for localhost TLS.
    ///
    /// The certificate carries a Subject Alternative Name with `localhost` (DNS) and
    /// `127.0.0.1` (IP), and is valid for ten years from the moment of construction.
    /// The returned bytes are DER-encoded and suitable for import via
    /// `SecCertificateCreateWithData`.
    ///
    /// - Parameter privateKey: The EC P-256 private key returned by `provisionPrivateKey()`.
    /// - Returns: DER-encoded certificate bytes.
    static func buildSelfSignedCertificate(privateKey: SecKey) throws -> Data {
        do {
            let certPrivateKey = try Certificate.PrivateKey(privateKey)

            let subjectName = try DistinguishedName {
                CommonName("FeedbackClient localhost TLS")
            }

            let ipOctets: [UInt8] = [127, 0, 0, 1]
            let san = SubjectAlternativeNames([
                .dnsName("localhost"),
                .ipAddress(ASN1OctetString(contentBytes: ipOctets[...])),
            ])

            let extensions = try Certificate.Extensions {
                san
            }

            let now = Date()
            // Ten years — covers the device lifecycle; no CA/Browser Forum constraint applies
            // to a device-local, self-signed certificate.
            let notValidAfter = now.addingTimeInterval(315_360_000)

            let cert = try Certificate(
                version: .v3,
                serialNumber: Certificate.SerialNumber(),
                publicKey: certPrivateKey.publicKey,
                notValidBefore: now,
                notValidAfter: notValidAfter,
                issuer: subjectName,
                subject: subjectName,
                signatureAlgorithm: .ecdsaWithSHA256,
                extensions: extensions,
                issuerPrivateKey: certPrivateKey
            )

            var coder = DER.Serializer()
            try coder.serialize(cert)
            return Data(coder.serializedBytes)
        } catch let error as IdentityProvisionerError {
            throw error
        } catch {
            throw IdentityProvisionerError.certificateConstructionFailed(error.localizedDescription)
        }
    }
}

// MARK: - Keychain Import and Identity Pairing

extension IdentityProvisioner {

    // Cosmetic label stored on the certificate Keychain item.  kSecAttrLabel is NOT
    // part of the identity-matching algorithm (see Question F in PLAN.md — matching
    // uses kSecAttrApplicationLabel on the key vs kSecAttrPublicKeyHash on the cert).
    // The label is used only as a discriminator when querying for kSecClassIdentity items.
    private static let certificateLabel: String =
        "com.feedback.FeedbackClient.proxy.localhost-tls-cert"

    /// Retrieve or provision the localhost TLS identity.
    ///
    /// Idempotent: if a matched `SecIdentity` (private key + certificate pair) already
    /// exists in the app's Keychain, it is returned directly. A new certificate is
    /// generated and imported only when none is found.
    ///
    /// The returned identity is suitable for configuring `NWProtocolTLS.Options`.
    ///
    /// - Returns: A `SecIdentity` whose certificate covers `localhost` / `127.0.0.1`
    ///   and whose private key is accessible via `SecIdentityCopyPrivateKey`.
    /// - Throws: `IdentityProvisionerError` on any Keychain, key, or construction failure.
    static func provisionIdentity() throws -> SecIdentity {
        // Ensure the private key is present first; provisionPrivateKey() is idempotent.
        let privateKey = try provisionPrivateKey()

        // Return early when a paired identity is already in the Keychain.
        if let existing = try findExistingIdentity() {
            return existing
        }

        // Build the self-signed certificate from the in-Keychain private key.
        let derBytes = try buildSelfSignedCertificate(privateKey: privateKey)

        guard let secCert = SecCertificateCreateWithData(nil, derBytes as CFData) else {
            throw IdentityProvisionerError.certificateConstructionFailed(
                "SecCertificateCreateWithData rejected the DER bytes"
            )
        }

        // Read the private key's kSecAttrApplicationLabel.  The system assigns this
        // automatically at key-generation time (SecKeyCreateRandomKey) as the SHA-1
        // hash of the public key.  Setting the same value as kSecAttrPublicKeyHash on
        // the certificate item tells Security.framework how to pair the two into a
        // SecIdentity.  kSecAttrPublicKeyHash is also auto-derived from the certificate's
        // embedded public key at import time; the explicit value here is a belt-and-
        // suspenders measure to make the matching intent unambiguous.
        guard let keyAttrs = SecKeyCopyAttributes(privateKey) as? [CFString: Any],
              let appLabel = keyAttrs[kSecAttrApplicationLabel] as? Data else {
            throw IdentityProvisionerError.keychainOperationFailed(errSecInvalidAttributeKey)
        }

        let addAttrs: [CFString: Any] = [
            kSecClass: kSecClassCertificate,
            kSecValueRef: secCert,
            kSecAttrLabel: certificateLabel,
            kSecAttrPublicKeyHash: appLabel,
        ]
        let addStatus = SecItemAdd(addAttrs as CFDictionary, nil)
        // errSecDuplicateItem is accepted: the certificate may already be present (e.g.
        // from a prior run where findExistingIdentity() returned nil for an unrelated
        // reason).  This acceptance is only safe because the SecIdentity pairing is
        // re-verified immediately below via findExistingIdentity() /
        // SecIdentityCopyPrivateKey — do not treat that verification as redundant.
        guard addStatus == errSecSuccess || addStatus == errSecDuplicateItem else {
            throw IdentityProvisionerError.keychainOperationFailed(addStatus)
        }

        // Verify the pairing was formed successfully.
        guard let identity = try findExistingIdentity() else {
            throw IdentityProvisionerError.identityPairingFailed(
                "SecIdentity not found after certificate import — "
                    + "kSecAttrPublicKeyHash / kSecAttrApplicationLabel may be misaligned"
            )
        }
        return identity
    }

    // MARK: - Private

    /// Look up an existing matched `SecIdentity` in the Keychain by the certificate label.
    ///
    /// - Returns: The `SecIdentity` if one is present and its private key is accessible,
    ///   or `nil` if no matching identity exists.
    /// - Throws: `IdentityProvisionerError.identityPairingFailed` when an identity item is
    ///   found but `SecIdentityCopyPrivateKey` fails (broken pairing).
    /// - Throws: `IdentityProvisionerError.keychainOperationFailed` for unexpected Keychain
    ///   API errors.
    private static func findExistingIdentity() throws -> SecIdentity? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassIdentity,
            kSecAttrLabel: certificateLabel,
            kSecReturnRef: true,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)

        switch status {
        case errSecSuccess:
            guard let item else {
                throw IdentityProvisionerError.keychainOperationFailed(errSecInternalError)
            }
            // SAFETY: SecItemCopyMatching with kSecReturnRef: true on kSecClassIdentity
            // always yields a SecIdentity on errSecSuccess (Security.framework API contract).
            let identity = item as! SecIdentity

            // Confirm the pairing is intact before returning.
            var keyRef: SecKey?
            let copyStatus = SecIdentityCopyPrivateKey(identity, &keyRef)
            guard copyStatus == errSecSuccess, keyRef != nil else {
                throw IdentityProvisionerError.identityPairingFailed(
                    "SecIdentityCopyPrivateKey failed with OSStatus \(copyStatus)"
                )
            }
            return identity

        case errSecItemNotFound:
            return nil

        default:
            throw IdentityProvisionerError.keychainOperationFailed(status)
        }
    }
}
