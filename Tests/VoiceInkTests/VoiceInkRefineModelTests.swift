import SwiftData
import XCTest
@testable import VoiceInk

@MainActor
final class VoiceInkRefineModelTests: XCTestCase {
    private let removedNames = [
        "Super Cleanup 2B", "Rillo Cleanup 2B", "Spokenly Cleanup 1", "S1-mini", "VoiceInk Refine Mini",
        "VoiceInk Refine V1",
    ]
    private let removedMessage = "Local cleanup was removed. Choose another AI provider in this mode."

    func testNoLocalCleanupModelIsOffered() {
        XCTAssertTrue(VoiceInkRefineModel.allCases.isEmpty)
        XCTAssertTrue(AIProvider.voiceInkRefine.availableModels.isEmpty)
        XCTAssertFalse(AIService().connectedProviders.contains(.voiceInkRefine))
    }

    func testRemovedNamesResolveToNoModel() {
        for name in removedNames {
            XCTAssertNil(VoiceInkRefineService.service(named: name), name)
            XCTAssertFalse(removedNames.contains(VoiceInkRefineService.resolvedModelName(name)), name)
        }
        XCTAssertFalse(removedNames.contains(VoiceInkRefineService.defaultModelName))
    }

    func testLocalEnhancementSectionIsOllamaAndLocalCLI() {
        let builder = ModelCatalogBuilder(
            localModels: [], providers: [], customTranscriptionModels: [], customEnhancementModels: [],
            controller: LocalModelController(
                whisperModelManager: WhisperModelManager(modelsDirectory: FileManager.default.temporaryDirectory),
                fluidAudioModelManager: FluidAudioModelManager(),
                transcribeCppModelManager: .shared,
                warmupCoordinator: .shared),
            isProviderConnected: { _ in false },
            enhancementModels: { _ in [] })
        let section = builder.sections(scope: nil, query: "", showsAllLocalModels: true)
            .first { $0.id == "local-enhancement" }
        XCTAssertEqual(section?.items.map(\.id), ["ollama", "local-cli"])
    }

    func testModesNamingLocalCleanupKeepTheirChoiceAndFailVisibly() async throws {
        let manager = ModeManager.shared
        let original = manager.configurations
        defer { manager.replaceConfigurations(original) }
        let names: [String?] = removedNames + [nil]
        manager.replaceConfigurations(
            names.map {
                ModeConfig(
                    name: $0 ?? "none", isAIEnhancementEnabled: true,
                    selectedAIProvider: AIProvider.voiceInkRefine.rawValue, selectedAIModel: $0)
            })
        let container = try ModelContainer(
            for: VocabularyWord.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let aiService = AIService()
        let enhancement = AIEnhancementService(aiService: aiService, modelContext: ModelContext(container))

        enhancement.repairModePromptSelections()

        XCTAssertEqual(manager.configurations.map(\.selectedAIModel), names)
        for mode in manager.configurations {
            XCTAssertEqual(mode.selectedAIProvider, "VoiceInk Refine", mode.name)
            let configuration = ModeRuntimeResolver.currentEnhancementConfiguration(
                mode: mode, enhancementService: enhancement, aiService: aiService)
            XCTAssertEqual(configuration.provider, .voiceInkRefine, mode.name)
            XCTAssertTrue(enhancement.isConfigured(for: configuration), mode.name)
            do {
                _ = try await enhancement.enhance(
                    "um hello", configuration: configuration, vocabulary: RecordingVocabulary())
                XCTFail("No model may run for \(mode.name)")
            } catch {
                XCTAssertEqual(
                    EnhancementFailureFormatter.message(for: error), "Enhancement failed: \(removedMessage)", mode.name)
            }
        }
    }

    func testNewModeDoesNotInheritLocalCleanup() {
        var draft = ModeConfigDraft(mode: .add, modeManager: .shared)
        draft.selectedAIProvider = AIProvider.voiceInkRefine.rawValue
        draft.selectedAIModel = "S1-mini"
        draft.applyAddModeDefaults(snapshot: .empty)
        XCTAssertNil(draft.selectedAIProvider)
        XCTAssertNil(draft.selectedAIModel)
    }

    func testProviderShowsLocalCleanupButStoresTheOldValue() {
        XCTAssertEqual(AIProvider.voiceInkRefine.displayName, "Local Cleanup")
        XCTAssertEqual(AIProvider.voiceInkRefine.rawValue, "VoiceInk Refine")
        XCTAssertEqual(AIProvider.groq.displayName, "Groq")
    }
}
