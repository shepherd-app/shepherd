import Foundation

/// What an agent's error says about its provider's login.
public enum SignInFailure {
    /// A failure that means the login no longer works: a refresh token that rotated elsewhere (`invalid_grant`), a revoked or
    /// expired token.
    public static func matches(_ message: String) -> Bool {
        expiredProvider(in: message) != nil
            || message.range(of: #"invalid_grant|token (?:has been )?(?:revoked|expired)|refresh token"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// "OAuth refresh failed for anthropic" (pi-ai: auth/resolve.js).
    public static func expiredProvider(in message: String) -> String? {
        let pattern = #"OAuth refresh (?:failed|returned a token that expires too soon) for ([A-Za-z0-9._-]+)"#
        guard let match = message.range(of: pattern, options: .regularExpression) else { return nil }
        let text = String(message[match])
        return text.split(separator: " ").last.map(String.init)
    }
}

extension NativeTurnError {
    /// Whether its card offers Sign in again: the provider rejected the credential, or its refresh failed.
    public var offersSignIn: Bool { kind == .auth || SignInFailure.matches(copyText) }
}
