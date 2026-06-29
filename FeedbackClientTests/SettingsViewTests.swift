//
//  SettingsViewTests.swift
//  FeedbackClientTests
//
//  Phase 1 Task 4: Settings view model validation tests
//

import XCTest
@testable import FeedbackClient

/// Tests for the validation logic that drives SettingsView's Connect button state.
///
/// These tests exercise the `ServerConfig.isValid` property that determines whether
/// the Connect button should be enabled in the UI. They document the connection between
/// the model's validation logic and the view's disabled state.
final class SettingsViewTests: XCTestCase {
    
    // MARK: - Invalid Configurations (Connect button should be disabled)
    
    func testEmptyHostMakesConfigInvalid() {
        let config = ServerConfig(host: "", port: 8000)
        
        XCTAssertFalse(config.isValid, "Config with empty host should be invalid (Connect button disabled)")
    }
    
    func testPortZeroMakesConfigInvalid() {
        let config = ServerConfig(host: "192.168.1.1", port: 0)
        
        XCTAssertFalse(config.isValid, "Config with port 0 should be invalid (Connect button disabled)")
    }
    
    func testPortAbove65535MakesConfigInvalid() {
        let config = ServerConfig(host: "192.168.1.1", port: 65536)
        
        XCTAssertFalse(config.isValid, "Config with port 65536 should be invalid (Connect button disabled)")
    }
    
    // MARK: - Valid Configurations (Connect button should be enabled)
    
    func testValidHostAndPortMakesConfigValid() {
        let config = ServerConfig(host: "192.168.1.1", port: 8000)
        
        XCTAssertTrue(config.isValid, "Config with valid host and port should be valid (Connect button enabled)")
    }
    
    func testMaximumValidPortMakesConfigValid() {
        let config = ServerConfig(host: "192.168.1.1", port: 65535)
        
        XCTAssertTrue(config.isValid, "Config with port 65535 should be valid (Connect button enabled)")
    }
}
