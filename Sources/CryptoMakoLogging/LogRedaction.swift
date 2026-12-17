import Foundation

/// Error text that is safe to log with `privacy: .public`.
///
/// Error descriptions can carry cleartext file names (Cocoa quotes them), paths, URLs
/// with credentials or presigned queries, and tokens. `describe` keeps the error type,
/// domain, and code and replaces those sensitive parts with placeholders.
public enum LogRedaction {
    public static func describe(_ error: Error) -> String {
        let ns = error as NSError
        let kind = String(describing: type(of: error))
        let raw: String
        if let localized = ns.userInfo[NSLocalizedDescriptionKey] as? String, !localized.isEmpty {
            raw = localized
        } else {
            raw = String(describing: error)
        }
        let text = scrub(raw)
        return "\(kind) [\(ns.domain) \(ns.code)] \(text)"
    }

    /// Replace quoted names, paths, URLs, JWTs, AWS access key IDs, and long opaque
    /// tokens in `text`. The result is capped at 300 characters.
    public static func scrub(_ text: String) -> String {
        var s = text
        // JWTs first (they contain dots that the token rule would split).
        s = replace(#"eyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]*"#, in: s, with: "<jwt>")
        // URLs: keep scheme and host, drop user info, path, and query.
        s = replace(#"([a-zA-Z][a-zA-Z0-9+.-]*)://(?:[^/\s@"']*@)?([^/\s"'?#:]+)(?::\d+)?[^\s"']*"#, in: s, with: "$1://$2/<redacted>")
        // Quoted names: “name”, "name", 'name'.
        s = replace(#"“[^”]*”"#, in: s, with: "“<name>”")
        s = replace(#""[^"]*""#, in: s, with: "\"<name>\"")
        s = replace(#"(?<![A-Za-z])'[^'\n]+'"#, in: s, with: "'<name>'")
        // Absolute and home paths.
        s = replace(#"(?<![A-Za-z0-9<:/])(?:~|/)(?:[^\s/:,;)\]]+/)*[^\s/:,;)\]]*"#, in: s, with: "<path>")
        // AWS access key IDs.
        s = replace(#"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b"#, in: s, with: "<key>")
        // Long opaque tokens (base64 / hex / base32, 24+ chars).
        s = replace(#"[A-Za-z0-9+/=_-]{24,}"#, in: s, with: "<redacted>")
        if s.count > 300 { s = String(s.prefix(300)) + "…" }
        return s
    }

    private static func replace(_ pattern: String, in text: String, with template: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return re.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}
