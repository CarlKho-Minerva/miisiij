import Foundation

/// The five connection-health states from DESIGN.md, drawn with the wordmark's four dots.
enum ConnectionHealth: Int, CaseIterable, Sendable {
    case reconnecting = 0
    case poor = 1
    case weak = 2
    case good = 3
    case excellent = 4

    var litDots: Int { rawValue }

    /// Plain words for VoiceOver and for anyone who cannot tell the dots apart.
    var accessibilityLabel: String {
        switch self {
        case .excellent: return "Excellent"
        case .good: return "Good"
        case .weak: return "Weak"
        case .poor: return "Poor"
        case .reconnecting: return "Reconnecting"
        }
    }
}
