import SwiftData
import XCTest
@testable import VoiceInk

@MainActor
final class VoiceInkRefineModelTests: XCTestCase {
    private let offeredNames = ["VoiceInk Refine Mini", "VoiceInk Refine V1"]
    private let removedNames = ["Super Cleanup 2B", "Rillo Cleanup 2B", "Spokenly Cleanup 1", "S1-mini"]
    private let removedMessage =
        "This mode's cleanup model is no longer available. Choose another model in this mode."

    /// Services over a temporary folder where only `downloaded` exist, as empty files of the right size.
    private func services(downloaded: [VoiceInkRefineModel]) throws -> [VoiceInkRefineService] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        for model in downloaded {
            let folder = root.appendingPathComponent(model.folderName)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in model.files {
                let url = folder.appendingPathComponent(file.path)
                XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
                let handle = try FileHandle(forWritingTo: url)
                try handle.truncate(atOffset: UInt64(file.size))
                try handle.close()
            }
        }
        return VoiceInkRefineModel.allCases.map {
            VoiceInkRefineService(
                model: $0, modelsDirectory: root, architectureIsAppleSilicon: true, physicalMemory: 32 << 30)
        }
    }

    func testMiniAndV1AreOffered() {
        XCTAssertEqual(VoiceInkRefineModel.allCases.map(\.displayName), offeredNames)
        XCTAssertEqual(AIProvider.voiceInkRefine.availableModels, offeredNames)
        XCTAssertEqual(
            AIService().connectedProviders.contains(.voiceInkRefine), VoiceInkRefineService.isAnyAvailableInModes)
        XCTAssertEqual(offeredNames.map { VoiceInkRefineService.service(named: $0)?.model }, [.mini, .v1])
        for name in removedNames {
            XCTAssertNil(VoiceInkRefineService.service(named: name), name)
        }
    }

    func testNamedModelIsKeptAndOnlyNoNameGetsTheDefault() throws {
        let cases: [(downloaded: [VoiceInkRefineModel], fallback: String)] = [
            ([], "VoiceInk Refine Mini"), ([.mini], "VoiceInk Refine Mini"), ([.v1], "VoiceInk Refine V1"),
            ([.mini, .v1], "VoiceInk Refine Mini"),
        ]
        for (downloaded, fallback) in cases {
            let services = try services(downloaded: downloaded)
            XCTAssertEqual(services.filter(\.isAvailableInModes).map(\.model), downloaded)
            for name in offeredNames + removedNames {
                XCTAssertEqual(VoiceInkRefineService.resolvedModelName(name, among: services), name)
            }
            for name in [nil, ""] {
                XCTAssertEqual(VoiceInkRefineService.resolvedModelName(name, among: services), fallback)
            }
        }
    }

    func testPickerListsDownloadedModelsAndTheModesOwnChoice() throws {
        let both = try services(downloaded: [.mini, .v1])
        XCTAssertEqual(VoiceInkRefineService.modelNames(selected: offeredNames[0], among: both), offeredNames)
        XCTAssertEqual(
            offeredNames.map { VoiceInkRefineService.pickerTitle(for: $0, among: both) }, offeredNames)

        let onlyMini = try services(downloaded: [.mini])
        XCTAssertEqual(VoiceInkRefineService.modelNames(selected: offeredNames[0], among: onlyMini), [offeredNames[0]])
        XCTAssertEqual(VoiceInkRefineService.modelNames(selected: offeredNames[1], among: onlyMini), offeredNames)
        XCTAssertEqual(
            VoiceInkRefineService.pickerTitle(for: offeredNames[1], among: onlyMini),
            "VoiceInk Refine V1 (not downloaded)")
        XCTAssertEqual(
            VoiceInkRefineService.modelNames(selected: "S1-mini", among: onlyMini), ["S1-mini", offeredNames[0]])
        XCTAssertEqual(VoiceInkRefineService.pickerTitle(for: "S1-mini", among: onlyMini), "S1-mini")
    }

    func testPickerListsOnlyDownloadedModelsForAModeOnAnotherProvider() throws {
        for downloaded: [VoiceInkRefineModel] in [[], [.mini], [.v1], [.mini, .v1]] {
            XCTAssertEqual(
                VoiceInkRefineService.modelNames(selected: nil, among: try services(downloaded: downloaded)),
                downloaded.map(\.rawValue))
        }
    }

    func testOpeningAndSavingAModeKeepsItsProviderAndModel() {
        let choices: [(String, String?)] =
            (offeredNames + removedNames).map { (AIProvider.voiceInkRefine.rawValue, $0) }
            + [(AIProvider.cerebras.rawValue, "a-model-no-longer-listed"), (AIProvider.localCLI.rawValue, nil)]
        for (provider, model) in choices {
            let mode = ModeConfig(
                name: "kept", isAIEnhancementEnabled: true, selectedAIProvider: provider, selectedAIModel: model)
            var draft = ModeConfigDraft(mode: .edit(mode), modeManager: .shared)
            draft.ensurePromptSelection(firstPromptId: UUID())
            draft.applyOutputRules(canRespond: false)
            let saved = draft.makeConfig(mode: .edit(mode))
            XCTAssertEqual(saved.selectedAIProvider, provider)
            XCTAssertEqual(saved.selectedAIModel, model)
        }
    }

    func testMissingModelFailsByName() async throws {
        for service in try services(downloaded: []) {
            do {
                _ = try await service.enhance(transcript: "um hello")
                XCTFail("A missing model must not run")
            } catch {
                XCTAssertEqual(error.localizedDescription, "\(service.modelName) is not downloaded.")
            }
        }
    }

    func testLocalEnhancementSectionListsRefineOllamaAndLocalCLI() {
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
        XCTAssertEqual(
            section?.items.map(\.id), [ModelCatalogItem.refine(.mini).id, ModelCatalogItem.refine(.v1).id, "ollama", "local-cli"])
    }

    func testModesKeepTheirChoiceAndRemovedModelsFailVisibly() async throws {
        let manager = ModeManager.shared
        let original = manager.configurations
        defer { manager.replaceConfigurations(original) }
        let names: [String?] = offeredNames + removedNames + [nil]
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

        XCTAssertEqual(
            manager.configurations.map(\.selectedAIModel),
            offeredNames + removedNames + [VoiceInkRefineService.defaultModelName])
        for mode in manager.configurations {
            XCTAssertEqual(mode.selectedAIProvider, "VoiceInk Refine", mode.name)
            let configuration = ModeRuntimeResolver.currentEnhancementConfiguration(
                mode: mode, enhancementService: enhancement, aiService: aiService)
            XCTAssertEqual(configuration.provider, .voiceInkRefine, mode.name)
            XCTAssertEqual(configuration.modelName, mode.selectedAIModel, mode.name)
            XCTAssertTrue(enhancement.isConfigured(for: configuration), mode.name)
            // Mini and V1 would really run here on a Mac that has them.
            guard removedNames.contains(mode.name) else { continue }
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

    func testEditedModeSavesEitherModel() {
        for name in offeredNames {
            let mode = ModeConfig(
                name: name, isAIEnhancementEnabled: true, selectedAIProvider: AIProvider.voiceInkRefine.rawValue,
                selectedAIModel: "S1-mini")
            var draft = ModeConfigDraft(mode: .edit(mode), modeManager: .shared)
            XCTAssertEqual(draft.selectedAIModel, "S1-mini")
            draft.selectedAIModel = name
            XCTAssertEqual(draft.makeConfig(mode: .edit(mode)).selectedAIModel, name)
        }
    }

    func testProviderShowsLocalCleanupButStoresTheOldValue() {
        XCTAssertEqual(AIProvider.voiceInkRefine.displayName, "Local Cleanup")
        XCTAssertEqual(AIProvider.voiceInkRefine.rawValue, "VoiceInk Refine")
        XCTAssertEqual(AIProvider.groq.displayName, "Groq")
    }
}
