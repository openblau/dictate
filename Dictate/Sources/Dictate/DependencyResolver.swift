import Foundation

/// These weights and the TinyASR library revision are reviewed together.
/// Setup and bundling verify every file against the same manifest before the
/// app loads local assets.
enum TinyASRModelContract {
    static let repository = "TelegramMessenger/TinyASR"
    static let directoryName = "tinyasr-en-ru-uk"
    static let backendVersion = "0.1.0-c2e03f2"
    static let asrFileName = "en-ru-uk.tzf"
    static let vadFileName = "silero_vad.onnx"
    static let lidFileName = "tinylid.bin"
    static let paraFileName = "tinypar.tpar"
    static let requiredFiles = [
        asrFileName,
        vadFileName,
        lidFileName,
        paraFileName,
    ]

    static var manifestURL: URL {
        #if SWIFT_PACKAGE
            if Bundle.main.bundleURL.pathExtension != "app" {
                return (Bundle.module.resourceURL ?? Bundle.module.bundleURL)
                    .appendingPathComponent("tinyasr-model.json")
            }
        #endif
        return (Bundle.main.resourceURL ?? Bundle.main.bundleURL)
            .appendingPathComponent("tinyasr-model.json")
    }
}

struct TinyASRModelManifest: Decodable, Sendable {
    struct File: Decodable, Sendable {
        let path: String
        let size: UInt64
        let sha256: String
    }

    let repository: String
    let revision: String
    let directory: String
    let tinyasrVersion: String
    let files: [File]
}

enum DependencySearchSource: String, Equatable, Sendable {
    case override
    case bundled
    case development
    case userData
}

struct ResolvedDependencyPath: Equatable, Sendable {
    let url: URL
    let source: DependencySearchSource
}

struct DictateDependencyPreflight: Equatable, Sendable {
    let model: ResolvedDependencyPath

    var diagnosticSummary: String {
        "TinyASR (\(TinyASRModelContract.directoryName)); backend=\(TinyASRModelContract.backendVersion); model source=\(model.source.rawValue)"
    }
}

enum DictateDependencyPreflightFailure: Error, Equatable, Sendable {
    case invalidOverride(variable: String, path: String, requirement: String)
    case missingModel(searchedPaths: [String])
    case invalidModel(path: String, reason: String)
    case modelLoadFailed(TranscriptionDiagnostic)

    var userMessage: String {
        switch self {
        case let .invalidOverride(variable, _, requirement):
            "\(variable) must point to \(requirement). Fix or unset it, then retry TinyASR setup."
        case .missingModel:
            "TinyASR models are missing. Run ./setup.sh from the Dictate checkout, or reinstall Dictate."
        case .invalidModel:
            "TinyASR models are incomplete or invalid. Run ./setup.sh from the Dictate checkout, or reinstall Dictate."
        case .modelLoadFailed:
            "TinyASR could not load its models. Retry setup, or reinstall Dictate."
        }
    }
}

enum DictateDependencyPreflightResult: Equatable, Sendable {
    case ready(DictateDependencyPreflight)
    case failure(DictateDependencyPreflightFailure)
}

struct TinyASRResolverConfiguration: Sendable {
    var environment: [String: String]
    var bundleResourceURL: URL?
    var executableURL: URL?
    var currentDirectoryURL: URL
    var applicationSupportURL: URL
    var manifestURL: URL

    static var production: Self {
        Self(
            environment: ProcessInfo.processInfo.environment,
            bundleResourceURL: Bundle.main.resourceURL,
            executableURL: Bundle.main.executableURL,
            currentDirectoryURL: URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
            applicationSupportURL: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Dictate", isDirectory: true),
            manifestURL: TinyASRModelContract.manifestURL
        )
    }
}

protocol TinyASRModelResolving: Sendable {
    func preflight() -> DictateDependencyPreflightResult
}

struct DictateDependencyResolver: TinyASRModelResolving {
    let configuration: TinyASRResolverConfiguration

    init(configuration: TinyASRResolverConfiguration = .production) {
        self.configuration = configuration
    }

    func preflight() -> DictateDependencyPreflightResult {
        let manifest: TinyASRModelManifest
        do {
            manifest = try JSONDecoder().decode(
                TinyASRModelManifest.self,
                from: Data(contentsOf: configuration.manifestURL)
            )
        } catch {
            return .failure(.invalidModel(path: configuration.manifestURL.path, reason: "model manifest is unreadable"))
        }
        guard manifest.repository == TinyASRModelContract.repository,
              manifest.directory == TinyASRModelContract.directoryName,
              manifest.tinyasrVersion == TinyASRModelContract.backendVersion,
              TinyASRModelContract.requiredFiles.allSatisfy({ required in
                  manifest.files.contains { $0.path == required }
              }) else {
            return .failure(.invalidModel(
                path: configuration.manifestURL.path,
                reason: "model manifest does not match the backend"
            ))
        }

        if let override = configuration.environment["DICTATE_MODEL_PATH"], !override.isEmpty {
            let url = resolveDirectory(override)
            if let reason = validationFailure(at: url, manifest: manifest) {
                return .failure(.invalidOverride(
                    variable: "DICTATE_MODEL_PATH",
                    path: url.path,
                    requirement: "a complete TinyASR model directory (\(reason))"
                ))
            }
            return .ready(DictateDependencyPreflight(model: ResolvedDependencyPath(url: url, source: .override)))
        }

        let candidates = modelCandidates()
        for candidate in candidates where FileManager.default.fileExists(atPath: candidate.url.path) {
            // An invalid preferred bundle must never silently select different weights.
            if let reason = validationFailure(at: candidate.url, manifest: manifest) {
                return .failure(.invalidModel(path: candidate.url.path, reason: reason))
            }
            return .ready(DictateDependencyPreflight(model: candidate))
        }
        return .failure(.missingModel(searchedPaths: candidates.map { $0.url.path }))
    }

    private func resolveDirectory(_ path: String) -> URL {
        if path.hasPrefix("/") { return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL }
        return configuration.currentDirectoryURL.appendingPathComponent(path, isDirectory: true).standardizedFileURL
    }

    private func modelCandidates() -> [ResolvedDependencyPath] {
        var candidates: [ResolvedDependencyPath] = []
        func append(_ root: URL, source: DependencySearchSource) {
            let url = root.appendingPathComponent("models", isDirectory: true)
                .appendingPathComponent(TinyASRModelContract.directoryName, isDirectory: true).standardizedFileURL
            if !candidates.contains(where: { $0.url == url }) {
                candidates.append(ResolvedDependencyPath(url: url, source: source))
            }
        }
        if let resourceURL = configuration.bundleResourceURL { append(resourceURL, source: .bundled) }
        if let root = configuration.environment["DICTATE_DEVELOPMENT_ROOT"], !root.isEmpty {
            append(resolveDirectory(root), source: .development)
        }
        if let executableURL = configuration.executableURL {
            var ancestor = executableURL.deletingLastPathComponent()
            while ancestor.path != "/" {
                if ancestor.lastPathComponent == ".build" {
                    append(ancestor.deletingLastPathComponent().deletingLastPathComponent(), source: .development)
                    break
                }
                ancestor.deleteLastPathComponent()
            }
        }
        append(configuration.currentDirectoryURL, source: .development)
        append(configuration.currentDirectoryURL.deletingLastPathComponent(), source: .development)
        append(configuration.applicationSupportURL, source: .userData)
        return candidates
    }

    private func validationFailure(at root: URL, manifest: TinyASRModelManifest) -> String? {
        let fileManager = FileManager.default
        guard let values = try? root.resourceValues(forKeys: [.isDirectoryKey]), values.isDirectory == true else {
            return "directory is missing"
        }
        for entry in manifest.files {
            let file = root.appendingPathComponent(entry.path).standardizedFileURL
            guard file.path.hasPrefix(root.standardizedFileURL.path + "/"),
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  fileManager.isReadableFile(atPath: file.path),
                  values.fileSize.map({ UInt64($0) == entry.size }) == true else {
                return "a required file is missing, unreadable, or has the wrong size"
            }
        }
        return nil
    }
}
