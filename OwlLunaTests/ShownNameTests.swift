import XCTest
@testable import OwlLuna

/// The app is called Divit wherever someone can read its name, in every language it speaks.
final class ShownNameTests: XCTestCase {
    private let languages = ["en", "de", "es", "fr", "zh-Hans", "zh-Hant"]

    private var widgets: Bundle {
        get throws { try XCTUnwrap(Bundle.main.builtInPlugInsURL.flatMap { Bundle(url: $0.appending(path: "OwlLunaWidgets.appex")) }) }
    }

    private func language(_ code: String, in bundle: Bundle) throws -> Bundle {
        try XCTUnwrap(bundle.path(forResource: code, ofType: "lproj").flatMap(Bundle.init(path:)), "\(code) is built in")
    }

    /// An Info.plist value as the system shows it: the language's own, or else the one in the Info.plist.
    private func info(_ key: String, _ code: String, in bundle: Bundle = .main) throws -> String {
        let plain = try XCTUnwrap(bundle.infoDictionary?[key] as? String, key)
        return try language(code, in: bundle).localizedString(forKey: key, value: plain, table: "InfoPlist")
    }

    /// Every piece of text under a value of a built strings file, with its plural and device forms.
    private func texts(in value: Any) -> [String] {
        switch value {
        case let text as String: [text]
        case let forms as [String: Any]: forms.values.flatMap(texts(in:))
        case let list as [Any]: list.flatMap(texts(in:))
        default: []
        }
    }

    /// The built strings files of one language.
    private func tables(_ code: String, in bundle: Bundle) throws -> [[String: Any]] {
        let folder = try language(code, in: bundle).bundleURL
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { ["strings", "stringsdict"].contains($0.pathExtension) }
            .map { try XCTUnwrap(NSDictionary(contentsOf: $0) as? [String: Any], $0.lastPathComponent) }
    }

    func testTheAppAndItsWidgetsAreCalledDivit() throws {
        for code in languages {
            XCTAssertEqual(try info("CFBundleDisplayName", code), "Divit", code)
            XCTAssertEqual(try info("CFBundleDisplayName", code, in: widgets), "Divit", "\(code), widgets")
            XCTAssertEqual(try info("CFBundleName", code), "Divit", "\(code), the Mac's menu bar")
        }
    }

    func testEveryPermissionPromptNamesDivit() throws {
        let prompts = ["NSCalendarsFullAccessUsageDescription", "NSCameraUsageDescription", "NSFaceIDUsageDescription", "NSMicrophoneUsageDescription",
                       "NSPhotoLibraryAddUsageDescription", "NSPhotoLibraryUsageDescription", "NSSpeechRecognitionUsageDescription"]
        for code in languages {
            for prompt in prompts {
                let text = try info(prompt, code)
                XCTAssertTrue(text.contains("Divit"), "\(code): \(text)")
                XCTAssertFalse(text.contains("OwlLuna"), "\(code): \(text)")
            }
        }
    }

    func testTheAppsOwnFileKindsNameDivit() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        func kinds(_ list: String, _ name: String) throws -> [String] {
            try XCTUnwrap(info[list] as? [[String: Any]], list).compactMap { $0[name] as? String }
        }
        let names = try kinds("UTExportedTypeDeclarations", "UTTypeDescription") + kinds("UTImportedTypeDeclarations", "UTTypeDescription")
            + kinds("CFBundleDocumentTypes", "CFBundleTypeName").filter { $0 != "PDF document" }
        XCTAssertEqual(names.count, 12)
        for code in languages {
            for name in names {
                let text = try language(code, in: .main).localizedString(forKey: name, value: nil, table: "InfoPlist")
                XCTAssertTrue(text.contains("Divit"), "\(code): \(text)")
                XCTAssertFalse(text.contains("OwlLuna"), "\(code): \(text)")
            }
        }
    }

    func testNoBuiltTextSaysOwlLuna() throws {
        for bundle in [Bundle.main, try widgets] {
            for code in languages {
                let built = try tables(code, in: bundle)
                XCTAssertFalse(built.isEmpty, code)
                let old = built.flatMap { Array($0.keys) + texts(in: $0) }.filter { $0.contains("OwlLuna") }
                XCTAssertEqual(old, [], code)
            }
        }
    }

    func testEverySentenceThatNamesDivitIsTranslated() throws {
        for (bundle, fewest) in [(Bundle.main, 40), (try widgets, 1)] {
            let translations = languages.filter { $0 != "en" }
            let sentences = Set(try translations.flatMap { try tables($0, in: bundle).flatMap(\.keys) }.filter { $0.contains("Divit") && $0 != "Divit" })
            XCTAssertGreaterThanOrEqual(sentences.count, fewest)
            for code in translations {
                let built = try tables(code, in: bundle)
                for sentence in sentences {
                    let found = built.compactMap { $0[sentence] }.flatMap(texts(in:))
                    XCTAssertFalse(found.isEmpty, "\(code) lacks: \(sentence)")
                    XCTAssertFalse(found.contains(sentence), "\(code) is in English: \(sentence)")
                }
            }
        }
    }

    func testTheOpeningScreensWordmarkIsDivit() {
        XCTAssertEqual(BentoWordTile.wordmark, "DIVIT")
    }
}
