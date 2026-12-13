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

    func testDefaultIsFirstDownloadedOrSuper() {
        let firstDownloaded = VoiceInkRefineService.all.first { $0.isAvailableInModes }
        XCTAssertEqual(VoiceInkRefineService.defaultModelName, firstDownloaded?.modelName ?? "Super Cleanup 2B")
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
