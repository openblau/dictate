import Foundation
import XCTest
@testable import Dictate

final class DependencyResolverContractTests: XCTestCase {
    private var root: URL!
    private var manifestURL: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Dictate-TinyASRResolver-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        manifestURL = root.appendingPathComponent("manifest.json")
        let manifest: [String: Any] = [
            "repository": TinyASRModelContract.repository,
            "revision": String(repeating: "a", count: 40),
            "directory": TinyASRModelContract.directoryName,
            "tinyasrVersion": TinyASRModelContract.backendVersion,
            "files": TinyASRModelContract.requiredFiles.map {
                ["path": $0, "size": 3, "sha256": String(repeating: "b", count: 64)] as [String: Any]
            },
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testBundledModelIsPreferredWithoutAnExternalExecutable() throws {
        let bundled = try stageModels(under: root.appendingPathComponent("resources"))
        _ = try stageModels(under: root.appendingPathComponent("checkout"))
        let ready = try resolved(configuration(environment: ["DICTATE_DEVELOPMENT_ROOT": root.appendingPathComponent("checkout").path]))
        XCTAssertEqual(ready.model.url, bundled)
        XCTAssertEqual(ready.model.source, .bundled)
    }

    func testInvalidExplicitOverrideFailsBeforeBundledFallback() throws {
        _ = try stageModels(under: root.appendingPathComponent("resources"))
        let result = DictateDependencyResolver(configuration: configuration(environment: ["DICTATE_MODEL_PATH": "missing"])).preflight()
        guard case .failure(.invalidOverride) = result else { return XCTFail("Expected override failure") }
    }

    func testRelativeOverrideResolvesAgainstWorkingDirectory() throws {
        let model = try stageModels(under: root)
        let ready = try resolved(configuration(environment: ["DICTATE_MODEL_PATH": "models/" + TinyASRModelContract.directoryName]))
        XCTAssertEqual(ready.model.url, model)
        XCTAssertEqual(ready.model.source, .override)
    }

    func testSwiftPMExecutableFindsCheckoutModelsFromAnotherWorkingDirectory() throws {
        let checkout = root.appendingPathComponent("checkout")
        let model = try stageModels(under: checkout)
        var config = configuration()
        config.currentDirectoryURL = root.appendingPathComponent("elsewhere")
        config.executableURL = checkout.appendingPathComponent("Dictate/.build/arm64-apple-macosx/debug/Dictate")
        let ready = try resolved(config)
        XCTAssertEqual(ready.model.url, model)
        XCTAssertEqual(ready.model.source, .development)
    }

    func testIncompletePreferredBundleCannotFallBackToOtherWeights() throws {
        let bundle = try stageModels(under: root.appendingPathComponent("resources"))
        _ = try stageModels(under: root.appendingPathComponent("checkout"))
        try FileManager.default.removeItem(at: bundle.appendingPathComponent(TinyASRModelContract.vadFileName))
        let config = configuration(environment: ["DICTATE_DEVELOPMENT_ROOT": root.appendingPathComponent("checkout").path])
        guard case .failure(.invalidModel) = DictateDependencyResolver(configuration: config).preflight() else {
            return XCTFail("Expected the incomplete bundled model to fail")
        }
    }

    func testTruncatedModelAndUnreadableManifestAreRejected() throws {
        let model = try stageModels(under: root.appendingPathComponent("resources"))
        try Data().write(to: model.appendingPathComponent(TinyASRModelContract.asrFileName))
        guard case .failure(.invalidModel) = DictateDependencyResolver(configuration: configuration()).preflight() else {
            return XCTFail("Expected a truncated model to fail")
        }
        try Data("invalid json".utf8).write(to: manifestURL)
        guard case .failure(.invalidModel) = DictateDependencyResolver(configuration: configuration()).preflight() else {
            return XCTFail("Expected an invalid manifest to fail")
        }
    }

    func testMissingModelsReportFailureInsteadOfDownloading() {
        guard case .failure(.missingModel) = DictateDependencyResolver(configuration: configuration()).preflight() else {
            return XCTFail("Expected missing local models")
        }
    }

    func testLegacyParakeetRepositoryCannotSatisfyTinyASRContract() throws {
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        manifest["repository"] = "FluidInference/parakeet-ultra-coreml"
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        _ = try stageModels(under: root.appendingPathComponent("resources"))
        guard case .failure(.invalidModel) = DictateDependencyResolver(configuration: configuration()).preflight() else {
            return XCTFail("TinyASR must reject a manifest for the legacy Parakeet repository")
        }
    }

    func testMissingRequiredTinyASRComponentIsRejected() throws {
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        var files = try XCTUnwrap(manifest["files"] as? [[String: Any]])
        files.removeAll { ($0["path"] as? String) == TinyASRModelContract.lidFileName }
        manifest["files"] = files
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        _ = try stageModels(under: root.appendingPathComponent("resources"))
        guard case .failure(.invalidModel) = DictateDependencyResolver(configuration: configuration()).preflight() else {
            return XCTFail("TinyASR must reject a manifest missing a required model component")
        }
    }

    func testReviewedManifestPinsCompleteWeightsAndBackendVersion() throws {
        let manifest = try JSONDecoder().decode(TinyASRModelManifest.self, from: Data(contentsOf: TinyASRModelContract.manifestURL))
        XCTAssertEqual(manifest.repository, TinyASRModelContract.repository)
        XCTAssertEqual(manifest.directory, TinyASRModelContract.directoryName)
        XCTAssertEqual(manifest.tinyasrVersion, TinyASRModelContract.backendVersion)
        XCTAssertNotNil(manifest.revision.range(of: "^[0-9a-f]{40}$", options: .regularExpression))
        for required in TinyASRModelContract.requiredFiles {
            XCTAssertTrue(manifest.files.contains { $0.path == required }, "Missing \(required) in reviewed manifest")
        }
        for file in manifest.files {
            XCTAssertGreaterThan(file.size, 0)
            XCTAssertNotNil(file.sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression))
        }
    }

    private func configuration(environment: [String: String] = [:]) -> TinyASRResolverConfiguration {
        TinyASRResolverConfiguration(
            environment: environment,
            bundleResourceURL: root.appendingPathComponent("resources"),
            executableURL: nil,
            currentDirectoryURL: root,
            applicationSupportURL: root.appendingPathComponent("support"),
            manifestURL: manifestURL
        )
    }

    private func resolved(_ config: TinyASRResolverConfiguration) throws -> DictateDependencyPreflight {
        switch DictateDependencyResolver(configuration: config).preflight() {
        case let .ready(value): value
        case let .failure(failure): throw failure
        }
    }

    private func stageModels(under parent: URL) throws -> URL {
        let model = parent.appendingPathComponent("models").appendingPathComponent(TinyASRModelContract.directoryName, isDirectory: true)
        let manifest = try JSONDecoder().decode(TinyASRModelManifest.self, from: Data(contentsOf: manifestURL))
        for file in manifest.files {
            let url = model.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("abc".utf8).write(to: url)
        }
        return model
    }
}
