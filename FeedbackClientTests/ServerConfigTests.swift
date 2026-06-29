//
//  ServerConfigTests.swift
//  FeedbackClientTests
//
//  Phase 1 Task 3: ServerConfig model tests
//

import XCTest
@testable import FeedbackClient

final class ServerConfigTests: XCTestCase {
    
    // MARK: - Default Values
    
    func testDefaultValues() {
        let config = ServerConfig(
            host: ServerConfig.defaultHost,
            port: ServerConfig.defaultPort
        )
        
        XCTAssertEqual(config.host, "", "Default host should be empty string")
        XCTAssertEqual(config.port, 8000, "Default port should be 8000")
    }
    
    // MARK: - Validation: Invalid Cases
    
    func testIsValidFalseWhenHostIsEmpty() {
        let config = ServerConfig(host: "", port: 8000)
        
        XCTAssertFalse(config.isValid, "Config should be invalid when host is empty")
    }
    
    func testIsValidFalseWhenPortIsZero() {
        let config = ServerConfig(host: "192.168.1.100", port: 0)
        
        XCTAssertFalse(config.isValid, "Config should be invalid when port is 0")
    }
    
    func testIsValidFalseWhenPortIs65536() {
        let config = ServerConfig(host: "192.168.1.100", port: 65536)
        
        XCTAssertFalse(config.isValid, "Config should be invalid when port is 65536")
    }
    
    // MARK: - Validation: Valid Cases
    
    func testIsValidTrueWhenHostIsNonEmptyAndPortIsInRange() {
        let config = ServerConfig(host: "192.168.1.100", port: 8000)
        
        XCTAssertTrue(config.isValid, "Config should be valid when host is non-empty and port is in 1...65535")
    }
    
    func testIsValidTrueWithMinimumPort() {
        let config = ServerConfig(host: "localhost", port: 1)
        
        XCTAssertTrue(config.isValid, "Config should be valid with port 1")
    }
    
    func testIsValidTrueWithMaximumPort() {
        let config = ServerConfig(host: "localhost", port: 65535)
        
        XCTAssertTrue(config.isValid, "Config should be valid with port 65535")
    }
    
    // MARK: - Base URL Construction: Invalid Cases
    
    func testBaseURLIsNilWhenConfigIsInvalid() {
        let config = ServerConfig(host: "", port: 8000)
        
        XCTAssertNil(config.baseURL, "baseURL should be nil when config is invalid")
    }
    
    func testBaseURLIsNilWhenPortIsInvalid() {
        let config = ServerConfig(host: "192.168.1.100", port: 0)
        
        XCTAssertNil(config.baseURL, "baseURL should be nil when port is invalid")
    }
    
    // MARK: - Base URL Construction: Valid Cases
    
    func testBaseURLConstructsCorrectURLWhenValid() {
        let config = ServerConfig(host: "192.168.1.100", port: 8000)
        
        XCTAssertNotNil(config.baseURL, "baseURL should not be nil when config is valid")
        
        guard let url = config.baseURL else {
            XCTFail("baseURL should not be nil when config is valid")
            return
        }
        
        XCTAssertEqual(url.absoluteString, "http://192.168.1.100:8000", "baseURL should construct correct URL")
    }
    
    func testBaseURLSchemeIsHTTP() {
        let config = ServerConfig(host: "192.168.1.100", port: 8000)
        
        XCTAssertNotNil(config.baseURL, "baseURL should not be nil when config is valid")
        
        guard let url = config.baseURL else {
            XCTFail("baseURL should not be nil when config is valid")
            return
        }
        
        XCTAssertEqual(url.scheme, "http", "baseURL scheme should be 'http'")
    }
    
    func testBaseURLHostComponentMatches() {
        let config = ServerConfig(host: "192.168.1.100", port: 8000)
        
        XCTAssertNotNil(config.baseURL, "baseURL should not be nil when config is valid")
        
        guard let url = config.baseURL else {
            XCTFail("baseURL should not be nil when config is valid")
            return
        }
        
        XCTAssertEqual(url.host, "192.168.1.100", "baseURL host should match config host")
    }
    
    func testBaseURLPortComponentMatches() {
        let config = ServerConfig(host: "192.168.1.100", port: 8000)
        
        XCTAssertNotNil(config.baseURL, "baseURL should not be nil when config is valid")
        
        guard let url = config.baseURL else {
            XCTFail("baseURL should not be nil when config is valid")
            return
        }
        
        XCTAssertEqual(url.port, 8000, "baseURL port should match config port")
    }
    
    func testBaseURLWithHostnameInsteadOfIP() {
        let config = ServerConfig(host: "feedback.local", port: 8000)
        
        XCTAssertNotNil(config.baseURL, "baseURL should not be nil when config is valid")
        
        guard let url = config.baseURL else {
            XCTFail("baseURL should not be nil when config is valid")
            return
        }
        
        XCTAssertEqual(url.absoluteString, "http://feedback.local:8000", "baseURL should work with hostname")
        XCTAssertEqual(url.host, "feedback.local", "baseURL host should match hostname")
    }
}
