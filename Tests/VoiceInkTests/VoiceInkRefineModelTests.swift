import SwiftData
import XCTest
@testable import VoiceInk

final class VoiceInkRefineModelTests: XCTestCase {
    private let none = RecordingVocabulary()
    private let words = RecordingVocabulary(savedTerms: ["Groq", "Vite"])

    func testListIsExactlyTheFourInOrder() {
        XCTAssertEqual(
            VoiceInkRefineModel.allCases.map(\.displayName),
            ["Super Cleanup 2B", "Rillo Cleanup 2B", "Spokenly Cleanup 1", "S1-mini"])
        XCTAssertEqual(AIProvider.voiceInkRefine.availableModels, VoiceInkRefineModel.allCases.map(\.rawValue))
    }

    func testFoldersRevisionsAndFilesMatchExistingDownloads() {
        let expected: [(VoiceInkRefineModel, String, String, Int, Int64)] = [
            (.superCleanup, "VoiceInkRefineSuperCleanup2B", "5d5f45f3d5769ecffee8c6781079fee228f3fbe7", 10, 836_450_799),
            (.rilloCleanup, "VoiceInkRefineRilloCleanup2B", "b749a9d1086af0002593d49b61677cd830772a8d", 8, 1_280_110_602),
            (.spokenlyCleanup, "VoiceInkRefineSpokenlyCleanup1Nov4", "cd95b5028cefd3a8cee4cefb4cdf159c88676f91", 11, 1_192_134_935),
            (.s1Mini, "VoiceInkRefineS1Mini", "70dfc7da157101f4e43de68e2a07471e13b0e3b1", 10, 439_825_323),
        ]
        for (model, folder, revision, fileCount, weightBytes) in expected {
            XCTAssertEqual(model.folderName, folder)
            XCTAssertEqual(model.revision, revision)
            XCTAssertEqual(model.files.count, fileCount, folder)
            XCTAssertEqual(model.files.first { $0.path == "model.safetensors" }?.size, weightBytes, folder)
            XCTAssertTrue(model.files.allSatisfy { $0.sha256?.count == 64 }, folder)
            XCTAssertEqual(model.temperature, 0, folder)
        }
    }

    func testMessageLayouts() {
        let superLayout = { (dictionary: String) in
            "App: (none)\nWindow: (none)\nDictionary: \(dictionary)\nScreen:\n(none)\n\nRecent:\n(none)\n\nField:\n(none)\n\nTranscript:\num hello"
        }
        let control = "[Styling: semi-formal] [Structure: lists] [Context: general]\num hello"
        let expected: [(VoiceInkRefineModel, without: String, with: String)] = [
            (.superCleanup, superLayout("(none)"), superLayout("Groq, Vite")),
            (.rilloCleanup, "um hello", "um hello"),
            (.spokenlyCleanup, "text: um hello", "text: um hello"),
            (.s1Mini, control, control),
        ]
        for (model, without, with) in expected {
            XCTAssertEqual(model.userMessage(transcript: "um hello", vocabulary: none), without)
            XCTAssertEqual(model.userMessage(transcript: "um hello", vocabulary: words), with)
            XCTAssertEqual(model.systemMessage(vocabulary: none), model.systemPrompt)
            XCTAssertEqual(
                model.systemMessage(vocabulary: words),
                model == .rilloCleanup ? model.systemPrompt + "\n\nWord list:\nGroq\nVite" : model.systemPrompt)
        }
        XCTAssertEqual(VoiceInkRefineModel.spokenlyCleanup.systemPrompt, "")
    }

    func testNothingResolvesToMiniOrV1() {
        let four = VoiceInkRefineModel.allCases.map(\.rawValue)
        XCTAssertTrue(four.contains(VoiceInkRefineService.defaultModelName))
        for name in ["VoiceInk Refine Mini", "VoiceInk Refine V1", "removed", nil] {
            XCTAssertNil(VoiceInkRefineService.service(named: name))
            XCTAssertTrue(four.contains(VoiceInkRefineService.resolvedModelName(name)))
        }
    }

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
        return VoiceInkRefineModel.allCases.map { VoiceInkRefineService(model: $0, modelsDirectory: root) }
    }

    func testMissingModelStaysSelectedAndFailsByName() async throws {
        for downloaded: [VoiceInkRefineModel] in [[], [.s1Mini]] {
            let services = try services(downloaded: downloaded)
            let name = VoiceInkRefineService.resolvedModelName("Rillo Cleanup 2B", among: services)
            XCTAssertEqual(name, "Rillo Cleanup 2B")
            XCTAssertEqual(
                VoiceInkRefineService.modelNames(selected: name, among: services),
                [name] + downloaded.map(\.rawValue))
            XCTAssertEqual(
                VoiceInkRefineService.pickerTitle(for: name, among: services), "Rillo Cleanup 2B (not downloaded)")
            do {
                _ = try await services[1].enhance(transcript: "um hello", vocabulary: none)
                XCTFail("A missing model must not run")
            } catch {
                XCTAssertEqual(error.localizedDescription, "Rillo Cleanup 2B is not downloaded.")
            }
        }
    }

    func testDefaultOnlyAppliesToAnEmptyOrUnknownName() throws {
        let some = try services(downloaded: [.spokenlyCleanup, .s1Mini])
        let empty = try services(downloaded: [])
        for name in [nil, "", "VoiceInk Refine Mini"] {
            XCTAssertEqual(VoiceInkRefineService.resolvedModelName(name, among: some), "Spokenly Cleanup 1")
            XCTAssertEqual(VoiceInkRefineService.resolvedModelName(name, among: empty), "Super Cleanup 2B")
        }
    }

    @MainActor
    func testRepairKeepsNamedModelsAndSavesDefaultForUnknownOnes() throws {
        let manager = ModeManager.shared
        let original = manager.configurations
        defer { manager.replaceConfigurations(original) }
        let names: [String?] = VoiceInkRefineModel.allCases.map(\.rawValue) + ["VoiceInk Refine Mini", nil]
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

        let fallback = VoiceInkRefineService.defaultModelName
        XCTAssertEqual(
            manager.configurations.map(\.selectedAIModel),
            VoiceInkRefineModel.allCases.map(\.rawValue) + [fallback, fallback])
        for mode in manager.configurations {
            let configuration = ModeRuntimeResolver.currentEnhancementConfiguration(
                mode: mode, enhancementService: enhancement, aiService: aiService)
            XCTAssertEqual(configuration.provider, .voiceInkRefine)
            XCTAssertEqual(configuration.modelName, mode.selectedAIModel)
            XCTAssertTrue(enhancement.isConfigured(for: configuration))
        }
    }

    func testProviderShowsLocalCleanupButStoresTheOldValue() {
        XCTAssertEqual(AIProvider.voiceInkRefine.displayName, "Local Cleanup")
        XCTAssertEqual(AIProvider.voiceInkRefine.rawValue, "VoiceInk Refine")
        XCTAssertEqual(AIProvider.groq.displayName, "Groq")
    }

    @MainActor
    func testTwoModesKeepDifferentModels() throws {
        let manager = ModeManager.shared
        let original = manager.configurations
        defer { manager.replaceConfigurations(original) }
        let modes = ["Super Cleanup 2B", "Rillo Cleanup 2B"].map {
            ModeConfig(
                name: $0, isAIEnhancementEnabled: true,
                selectedAIProvider: AIProvider.voiceInkRefine.rawValue, selectedAIModel: $0)
        }
        manager.replaceConfigurations(modes)
        let tabSelection = UserDefaults.standard.string(forKey: "VoiceInk RefineSelectedModel")

        var draft = ModeConfigDraft(mode: .edit(modes[0]), modeManager: manager)
        draft.selectedAIModel = "S1-mini"
        manager.updateConfiguration(draft.makeConfig(mode: .edit(modes[0])))

        XCTAssertEqual(manager.getConfiguration(with: modes[0].id)?.selectedAIModel, "S1-mini")
        XCTAssertEqual(manager.getConfiguration(with: modes[1].id)?.selectedAIModel, "Rillo Cleanup 2B")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "VoiceInk RefineSelectedModel"), tabSelection)
    }
}
