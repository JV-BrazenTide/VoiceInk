import Foundation

/// The fork sends Cerebras temperature 0 so the same transcript always gets the same cleanup.
extension AIService {
    static func chatTemperature(for provider: AIProvider) -> Double {
        provider == .cerebras ? 0 : 0.3
    }
}
