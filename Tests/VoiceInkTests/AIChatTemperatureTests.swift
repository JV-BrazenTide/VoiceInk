import XCTest
@testable import VoiceInk

final class AIChatTemperatureTests: XCTestCase {
    func testCerebrasSendsZeroAndOthersKeepPointThree() {
        XCTAssertEqual(AIService.chatTemperature(for: .cerebras), 0)
        for provider in [AIProvider.groq, .openAI, .mistral] {
            XCTAssertEqual(AIService.chatTemperature(for: provider), 0.3, provider.rawValue)
        }
    }
}
