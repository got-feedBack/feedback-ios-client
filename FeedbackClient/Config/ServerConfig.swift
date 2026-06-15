//
//  ServerConfig.swift
//  FeedbackClient
//
//  Phase 1 Task 3: Server configuration model
//

import Foundation

/// Configuration for the feedBack server connection.
///
/// `ServerConfig` is a value type that stores the server host and port.
/// It provides validation logic and URL construction, but does not perform
/// any network calls or persistence operations itself.
///
/// Instances are validated via `isValid` and can construct a base URL via `baseURL`.
struct ServerConfig {
    
    // MARK: - Properties
    
    /// The server host address (IP or hostname).
    var host: String
    
    /// The server port number.
    var port: Int
    
    // MARK: - Defaults
    
    /// Default host value (empty string, requiring user input).
    static let defaultHost: String = ""
    
    /// Default port value for the feedBack server.
    static let defaultPort: Int = 8000
    
    // MARK: - UserDefaults Keys
    
    /// UserDefaults key for storing the server host.
    private static let hostKey: String = "serverConfig.host"
    
    /// UserDefaults key for storing the server port.
    private static let portKey: String = "serverConfig.port"
    
    // MARK: - Validation
    
    /// Whether this configuration is valid.
    ///
    /// A configuration is valid when:
    /// - The host is non-empty
    /// - The port is in the valid range 1...65535
    var isValid: Bool {
        !host.isEmpty && (1...65535).contains(port)
    }
    
    // MARK: - URL Construction
    
    /// Constructs the base URL for the feedBack server.
    ///
    /// Returns `nil` if the configuration is not valid.
    /// The URL scheme is always `http` (the local HTTPS proxy layer
    /// handles secure context; the feedBack server itself serves HTTP).
    ///
    /// - Returns: A URL of the form `http://<host>:<port>`, or `nil` if invalid.
    var baseURL: URL? {
        guard isValid else {
            return nil
        }
        
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = port
        
        return components.url
    }
}
