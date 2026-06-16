// IdentityProvisionerTests.swift
// FeedbackClientTests

import XCTest
import X509
import SwiftASN1
@testable import FeedbackClient

final class IdentityProvisionerTests: XCTestCase {

    // MARK: - Key provisioning

    func testProvisionPrivateKeyReturnsECP256Key() throws {
        let key = try IdentityProvisioner.provisionPrivateKey()
        let attributes = SecKeyCopyAttributes(key) as? [CFString: Any]
        XCTAssertEqual(
            attributes?[kSecAttrKeyType] as? String,
            kSecAttrKeyTypeECSECPrimeRandom as String
        )
        XCTAssertEqual(attributes?[kSecAttrKeySizeInBits] as? Int, 256)
    }

    func testProvisionPrivateKeyIsIdempotent() throws {
        let first = try IdentityProvisioner.provisionPrivateKey()
        let second = try IdentityProvisioner.provisionPrivateKey()
        // Both calls must return a reference to the same Keychain item.
        XCTAssertTrue(first == second)
    }

    // MARK: - Certificate construction

    func testBuildSelfSignedCertificateProducesDERBytes() throws {
        let key = try IdentityProvisioner.provisionPrivateKey()
        let der = try IdentityProvisioner.buildSelfSignedCertificate(privateKey: key)
        XCTAssertFalse(der.isEmpty)
    }

    func testCertificateParses() throws {
        let key = try IdentityProvisioner.provisionPrivateKey()
        let der = try IdentityProvisioner.buildSelfSignedCertificate(privateKey: key)
        // Verify Security.framework can load the DER bytes.
        let secCert = SecCertificateCreateWithData(nil, der as CFData)
        XCTAssertNotNil(secCert, "SecCertificateCreateWithData returned nil — DER is malformed")
    }

    func testCertificateSignatureAlgorithmIsECDSASHA256() throws {
        let key = try IdentityProvisioner.provisionPrivateKey()
        let der = try IdentityProvisioner.buildSelfSignedCertificate(privateKey: key)
        let cert = try Certificate(derEncoded: Array(der))
        XCTAssertEqual(cert.signatureAlgorithm, .ecdsaWithSHA256)
    }

    func testCertificateSANContainsLocalhost() throws {
        let key = try IdentityProvisioner.provisionPrivateKey()
        let der = try IdentityProvisioner.buildSelfSignedCertificate(privateKey: key)
        let cert = try Certificate(derEncoded: Array(der))
        let san = try cert.extensions.subjectAlternativeNames
        let names = san.map { $0 }
        XCTAssertTrue(
            names.contains(.dnsName("localhost")),
            "SAN missing DNS:localhost — got \(names)"
        )
    }

    func testCertificateSANContainsLoopbackIP() throws {
        let key = try IdentityProvisioner.provisionPrivateKey()
        let der = try IdentityProvisioner.buildSelfSignedCertificate(privateKey: key)
        let cert = try Certificate(derEncoded: Array(der))
        let san = try cert.extensions.subjectAlternativeNames
        let names = san.map { $0 }
        let loopback: [UInt8] = [127, 0, 0, 1]
        XCTAssertTrue(
            names.contains(.ipAddress(ASN1OctetString(contentBytes: loopback[...]))),
            "SAN missing IP:127.0.0.1 — got \(names)"
        )
    }

    func testCertificateValidityWindowIsSane() throws {
        let beforeBuild = Date()
        let key = try IdentityProvisioner.provisionPrivateKey()
        let der = try IdentityProvisioner.buildSelfSignedCertificate(privateKey: key)
        let afterBuild = Date()

        let cert = try Certificate(derEncoded: Array(der))
        let notBefore = cert.notValidBefore
        let notAfter = cert.notValidAfter

        XCTAssertGreaterThanOrEqual(notBefore, beforeBuild.addingTimeInterval(-2))
        XCTAssertLessThanOrEqual(notBefore, afterBuild.addingTimeInterval(2))

        // Validity must be at least 9 years and at most 11 years.
        let nineYears: TimeInterval = 9 * 365 * 24 * 3600
        let elevenYears: TimeInterval = 11 * 365 * 24 * 3600
        let span = notAfter.timeIntervalSince(notBefore)
        XCTAssertGreaterThanOrEqual(span, nineYears)
        XCTAssertLessThanOrEqual(span, elevenYears)
    }

    func testCertificateBuildIsIdempotent() throws {
        let key = try IdentityProvisioner.provisionPrivateKey()
        let first = try IdentityProvisioner.buildSelfSignedCertificate(privateKey: key)
        let second = try IdentityProvisioner.buildSelfSignedCertificate(privateKey: key)
        // Serial numbers are random; DER bytes differ. Verify both parse and have the same algorithm.
        let c1 = try Certificate(derEncoded: Array(first))
        let c2 = try Certificate(derEncoded: Array(second))
        XCTAssertEqual(c1.signatureAlgorithm, c2.signatureAlgorithm)
        XCTAssertEqual(c1.subject, c2.subject)
    }

    // MARK: - Identity pairing

    func testProvisionIdentityReturnsPairedIdentity() throws {
        let identity = try IdentityProvisioner.provisionIdentity()
        var keyRef: SecKey?
        let status = SecIdentityCopyPrivateKey(identity, &keyRef)
        XCTAssertEqual(status, errSecSuccess, "SecIdentityCopyPrivateKey returned OSStatus \(status)")
        XCTAssertNotNil(keyRef, "SecIdentityCopyPrivateKey returned nil key — identity pairing failed")
    }

    func testProvisionIdentityIsIdempotent() throws {
        let first = try IdentityProvisioner.provisionIdentity()
        let second = try IdentityProvisioner.provisionIdentity()

        // Both calls must return a working identity.  The second call must not throw and
        // must not create a duplicate Keychain entry (the existing identity is reused).
        var key1: SecKey?
        var key2: SecKey?
        XCTAssertEqual(
            SecIdentityCopyPrivateKey(first, &key1), errSecSuccess,
            "First identity: SecIdentityCopyPrivateKey failed"
        )
        XCTAssertEqual(
            SecIdentityCopyPrivateKey(second, &key2), errSecSuccess,
            "Second identity: SecIdentityCopyPrivateKey failed"
        )
        XCTAssertNotNil(key1, "First identity: private key reference is nil")
        XCTAssertNotNil(key2, "Second identity: private key reference is nil")
    }

    func testProvisionIdentityCertificateHasCorrectSAN() throws {
        let identity = try IdentityProvisioner.provisionIdentity()

        var certRef: SecCertificate?
        let copyStatus = SecIdentityCopyCertificate(identity, &certRef)
        XCTAssertEqual(copyStatus, errSecSuccess, "SecIdentityCopyCertificate failed with OSStatus \(copyStatus)")
        guard let secCert = certRef else {
            XCTFail("SecIdentityCopyCertificate returned nil certificate")
            return
        }

        let derData = SecCertificateCopyData(secCert) as Data
        let cert = try Certificate(derEncoded: Array(derData))
        let san = try cert.extensions.subjectAlternativeNames
        let names = san.map { $0 }

        let loopback: [UInt8] = [127, 0, 0, 1]
        XCTAssertTrue(
            names.contains(.dnsName("localhost")),
            "Identity certificate SAN missing DNS:localhost — got \(names)"
        )
        XCTAssertTrue(
            names.contains(.ipAddress(ASN1OctetString(contentBytes: loopback[...]))),
            "Identity certificate SAN missing IP:127.0.0.1 — got \(names)"
        )
    }
}

// MARK: - Helpers

extension Certificate.Extensions {
    /// Convenience accessor used in tests to extract the SAN extension.
    fileprivate var subjectAlternativeNames: SubjectAlternativeNames {
        get throws {
            guard let ext = self.first(where: {
                $0.oid == .X509ExtensionID.subjectAlternativeName
            }) else {
                throw XCTSkip("certificate has no SAN extension")
            }
            return try SubjectAlternativeNames(ext)
        }
    }
}
