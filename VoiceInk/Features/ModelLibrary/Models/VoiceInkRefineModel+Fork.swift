import Foundation

/// What the fork's cleanup models need beyond upstream's definition; each layout follows the model's own card.
extension VoiceInkRefineModel {
    var publisher: String {
        switch self {
        case .superCleanup: return "Kayetic"
        case .rilloCleanup: return "Rillo"
        case .spokenlyCleanup: return "Spokenly"
        case .s1Mini: return "Superwhisper"
        case .mini, .v1: return "VoiceInk"
        }
    }

    var temperature: Float {
        switch self {
        case .superCleanup, .rilloCleanup, .spokenlyCleanup, .s1Mini: return 0
        case .mini, .v1: return 0.3
        }
    }

    func systemMessage(vocabulary: RecordingVocabulary) -> String {
        let vocabularySection: String
        switch self {
        case .rilloCleanup:
            vocabularySection = vocabulary.terms.isEmpty
                ? "" : "Word list:\n" + vocabulary.terms.joined(separator: "\n")
        case .superCleanup, .spokenlyCleanup, .s1Mini:
            vocabularySection = ""
        case .mini, .v1:
            vocabularySection = vocabulary.enhancementSection
        }
        return [systemPrompt, vocabularySection].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    func userMessage(transcript: String, vocabulary: RecordingVocabulary) -> String {
        switch self {
        case .superCleanup:
            let dictionary = vocabulary.terms.isEmpty ? "(none)" : vocabulary.terms.joined(separator: ", ")
            return "App: (none)\nWindow: (none)\nDictionary: \(dictionary)\nScreen:\n(none)\n\nRecent:\n(none)\n\nField:\n(none)\n\nTranscript:\n\(transcript)"
        case .spokenlyCleanup:
            return "text: " + transcript
        case .s1Mini:
            return "[Styling: semi-formal] [Structure: lists] [Context: general]\n" + transcript
        case .rilloCleanup, .mini, .v1:
            return transcript
        }
    }

    static let superCleanupFiles: [ModelFile] = [
        ModelFile(path: ".gitattributes", size: 1_519, sha256: "11ad7efa24975ee4b0c3c3a38ed18737f0658a5f75a0a96787b576a78a023361"),
        ModelFile(path: "README.md", size: 4_216, sha256: "374c9b9e5a42657390d41e8f0ddffba099280766116640746876fbfc0fe8a751"),
        ModelFile(path: "chat_template.jinja", size: 7_755, sha256: "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"),
        ModelFile(path: "config.json", size: 2_813, sha256: "8c1a4a0739674d6ab561b1966af8d1467784b14eb9fbc0aae1e282dbc58866bb"),
        ModelFile(path: "generation_config.json", size: 114, sha256: "95aa5659058fac5d70a72dda5a7e83024ae6bd993e843ca6007d16a77ef3d715"),
        ModelFile(path: "model.safetensors", size: 836_450_799, sha256: "22643a584b5dc6417172f68c23e1f4af8432f36c71a9373ecfd4ce7b04aa67fa"),
        ModelFile(path: "model.safetensors.index.json", size: 60_785, sha256: "ada50ca0ec7ac6dbaee8c1a6b55b1a2a47470b30e8ba520fcbcc74b48309a6d3"),
        ModelFile(path: "super-cleanup.json", size: 91, sha256: "839d6dfaa1f4faaab204b58864545f018f47363dda600671a304d83b1eeb770e"),
        ModelFile(path: "tokenizer.json", size: 3_876_270, sha256: "39023c5fbcdd6433d7a0164eb1104337ff692351e269a534e40cee1578909f2f"),
        ModelFile(path: "tokenizer_config.json", size: 1_499, sha256: "de3cbc7b52cae68ad3d3b0aa50a83de63321cd37cb563ecc50b25b666745874b"),
    ]

    static let rilloCleanupFiles: [ModelFile] = [
        ModelFile(path: ".gitattributes", size: 1_519, sha256: "11ad7efa24975ee4b0c3c3a38ed18737f0658a5f75a0a96787b576a78a023361"),
        ModelFile(path: "README.md", size: 1_275, sha256: "e7482d622604ac3f80cfe22c5c6847b7204369a828b97b7247c353ab5192584f"),
        ModelFile(path: "chat_template.jinja", size: 7_755, sha256: "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"),
        ModelFile(path: "config.json", size: 2_364, sha256: "17d8df7f28fe1c80fa15fbe25f0e6e83d6d88945d8e76dc3033df838885d4ec4"),
        ModelFile(path: "generation_config.json", size: 160, sha256: "9eb5c5bbcd23c2efeeaa6535a56c9474f689399fddc7a5c3a3143a404e53f7cf"),
        ModelFile(path: "model.safetensors", size: 1_280_110_602, sha256: "81ef41b86017af5c6691616e6cea2b0e4ba8f367bdb648c3c9acb608ca8ba27e"),
        ModelFile(path: "tokenizer.json", size: 3_404_620, sha256: "ed0d2c23267bfc3179ffcde662d961d88e4bb6d762d8f0e5bbee7c4d50f171f4"),
        ModelFile(path: "tokenizer_config.json", size: 1_502, sha256: "4d2fc7899270dc76b57a7aa1d5ec3234e6a25934c6e2aea6166f989f1d453892"),
    ]

    static let spokenlyCleanupFiles: [ModelFile] = [
        ModelFile(path: ".gitattributes", size: 1_689, sha256: "c43a0d1db6927b335944768a334f87bfd14e0999b879393b02290f74cf9fadf5"),
        ModelFile(path: "LICENSE", size: 11_358, sha256: "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"),
        ModelFile(path: "NOTICE", size: 504, sha256: "e4b812b85722038ee8e9a5ca8cd4cf361fbf4229f4ee0faf67f69a8c2d512828"),
        ModelFile(path: "README.md", size: 7_574, sha256: "fa2965679955ab57730fd42078e70b47e8d583889311f3c768e6d5f02d8f5fe8"),
        ModelFile(path: "chat_template.jinja", size: 186, sha256: "d00ac771aa8c51ef9627472bf895be6ea546e5110e67e4dded3807a46c818320"),
        ModelFile(path: "config.json", size: 784, sha256: "ed95e4674e2d31732f5c24fc51ae5722556792b9565bb40569b45d305595db7c"),
        ModelFile(path: "generation_config.json", size: 138, sha256: "8c970692323e3ea0e9b8b0a4dca79388d31226e41f83c9fd6014804280ebf6e8"),
        ModelFile(path: "model.safetensors", size: 1_192_134_935, sha256: "8821cea26e9c5b213362b5bfea0ccb966630c08e2b69d4e002d3b0e4bc1f8651"),
        ModelFile(path: "model.safetensors.index.json", size: 22_187, sha256: "90681e31419773af1b89d8597c1f4f5153f092fec6e55d09ac268e62462a008e"),
        ModelFile(path: "tokenizer.json", size: 11_422_650, sha256: "be75606093db2094d7cd20f3c2f385c212750648bd6ea4fb2bf507a6a4c55506"),
        ModelFile(path: "tokenizer_config.json", size: 696, sha256: "5f007d04324afa93876e2a484190e868136c69dfe0e1a29a1063eae583df9d32"),
    ]

    static let s1MiniFiles: [ModelFile] = [
        ModelFile(path: ".gitattributes", size: 1_519, sha256: "11ad7efa24975ee4b0c3c3a38ed18737f0658a5f75a0a96787b576a78a023361"),
        ModelFile(path: "LICENSE", size: 12_033, sha256: "f715982df6ce767ae64864d74b95644e5d658aab54717dbceeb252eb3cbcb421"),
        ModelFile(path: "NOTICE", size: 470, sha256: "4feae786f1766dc58e807bcae1e7bdd06bf3610a03a23d0621b6c6c4d05f2980"),
        ModelFile(path: "README.md", size: 986, sha256: "aa5da9398453694a34a9dd56ac23e32f00e031041b8e87ee36aa787eed741aa5"),
        ModelFile(path: "chat_template.jinja", size: 4_168, sha256: "a55ee1b1660128b7098723e0abcd92caa0788061051c62d51cbe87d9cf1974d8"),
        ModelFile(path: "config.json", size: 917, sha256: "8ff1e29a68d17766c3e9c859c2a4c774a03a5d075a4964f89117b38c2e208e0e"),
        ModelFile(path: "generation_config.json", size: 156, sha256: "4156c81cdbe9134ac80a8723b3a3d316bc217e35b17522dfbe2f7f67f2c2915b"),
        ModelFile(path: "model.safetensors", size: 439_825_323, sha256: "8093298f7a990023fe7cc9cd89f08cab7725a60e21a652edc51b02351b403ee8"),
        ModelFile(path: "tokenizer.json", size: 3_459_982, sha256: "c6aa28b573de6b04c6acb5ebbd2073b3564e21859aa65f96b24469b3674e6979"),
        ModelFile(path: "tokenizer_config.json", size: 728, sha256: "b001d07c42c37b2844dc8867fcf8b0ecf7cddfe529e74dc593ea234a33c538a4"),
    ]
}
