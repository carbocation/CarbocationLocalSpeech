import CarbocationWhisperBenchmarkSupport
import Darwin
import Foundation

struct CLSSBenchmarkMain {
    static func main() async {
        do {
            var parser = ArgumentParser(arguments: Array(CommandLine.arguments.dropFirst()))
            if parser.consume("compare") {
                let baseline = try parser.requiredValue(for: "--baseline")
                let candidate = try parser.requiredValue(for: "--candidate")
                try parser.finish()
                let baselineReport = try readReport(at: baseline)
                let candidateReport = try readReport(at: candidate)
                print(WhisperBenchmarkReport.comparisonSummary(
                    baseline: baselineReport,
                    candidate: candidateReport
                ))
                return
            }

            if parser.consume("--help") || parser.consume("-h") {
                print(Self.usage)
                return
            }

            let fluidAudioValue = parser.optionalValue(for: "--fluid-audio")
            if fluidAudioValue?.lowercased() == "list" {
                try parser.finish()
                print("Supported --fluid-audio models:\n\(FluidAudioBenchmarkModelAlias.formattedList)")
                return
            }

            let useAppleSpeech = parser.consume("--apple-speech")
            let explicitModelPath = parser.optionalValue(for: "--model")
            let libraryRootPath = parser.optionalValue(for: "--library-root")
            let modelsRootPath = parser.optionalValue(for: "--models-root")
            let variant = parser.optionalValue(for: "--variant") ?? "small.en"
            let audioPath = parser.optionalValue(for: "--audio")
            let referenceArgument = parser.optionalValue(for: "--reference")
            let languageOverride = parser.optionalValue(for: "--language")
            let iterations = try parser.optionalInt(for: "--iterations") ?? 5
            let warmups = try parser.optionalInt(for: "--warmups") ?? 1
            let threadCount = try parser.optionalInt(for: "--threads").map(Int32.init)
            let outputPath = parser.optionalValue(for: "--output")
            let printJSON = parser.consume("--json")
            let useMetal = !parser.consume("--no-metal")
            let useCoreML = parser.consume("--coreml")
            let suppressNativeLogs = !parser.consume("--native-logs")
            try parser.finish()

            let selectedBackends = [
                fluidAudioValue != nil,
                useAppleSpeech,
                explicitModelPath != nil || libraryRootPath != nil
            ].filter { $0 }.count
            if selectedBackends > 1 {
                throw BenchmarkCLIError.conflictingBackends
            }

            let fixture = try resolveFixture(
                audioPath: audioPath,
                referenceArgument: referenceArgument,
                languageOverride: languageOverride
            )

            let report: WhisperBenchmarkReport
            if let fluidAudioValue {
                guard let modelID = FluidAudioBenchmarkModelAlias.resolve(fluidAudioValue) else {
                    throw BenchmarkCLIError.unknownFluidAudioModel(fluidAudioValue)
                }
                report = try await MultiBackendBenchmarkRunner.runFluidAudio(
                    model: modelID,
                    modelsRootPath: modelsRootPath,
                    fixture: fixture,
                    iterations: iterations,
                    warmups: warmups
                )
            } else if useAppleSpeech {
                report = try await MultiBackendBenchmarkRunner.runAppleSpeech(
                    fixture: fixture,
                    iterations: iterations,
                    warmups: warmups
                )
            } else {
                report = try await WhisperBenchmarkRunner.run(
                    configuration: WhisperBenchmarkConfiguration(
                        explicitModelPath: explicitModelPath,
                        libraryRootPath: libraryRootPath,
                        variant: variant,
                        iterations: iterations,
                        warmups: warmups,
                        threadCount: threadCount ?? 4,
                        useMetal: useMetal,
                        useCoreML: useCoreML,
                        suppressNativeLogs: suppressNativeLogs
                    ),
                    fixture: fixture
                )
            }

            if let outputPath {
                try write(report: report, to: outputPath)
            }

            if printJSON {
                let data = try WhisperBenchmarkJSON.encoder().encode(report)
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
            } else {
                print(report.humanSummary())
                if let outputPath {
                    print("JSON: \(expandedPath(outputPath))")
                }
            }
        } catch {
            fputs("clss-benchmark: \(error.localizedDescription)\n\n\(Self.usage)\n", stderr)
            exit(1)
        }
    }

    private static let usage = """
    Usage:
      clss-benchmark --library-root <SpeechModels> [--variant small.en] [--iterations 5] [--warmups 1] [--output report.json]
      clss-benchmark --model <path/to/ggml-model.bin> [--iterations 5] [--warmups 1] [--output report.json]
      clss-benchmark --fluid-audio <model|list> [--models-root <dir>] [--iterations 5] [--warmups 1] [--output report.json]
      clss-benchmark --apple-speech [--iterations 5] [--warmups 1] [--output report.json]
      clss-benchmark compare --baseline baseline.json --candidate candidate.json

    Options:
      --audio <path>        Audio file to benchmark (defaults to bundled JFK sample).
      --reference <val>     Reference transcript text or path to a UTF-8 .txt file for WER.
      --language <code>     BCP-47 language code override (defaults to 'en' for JFK).
      --models-root <dir>   Custom cache directory for --fluid-audio models.
      --threads <n>         Thread count for whisper.cpp decoding. Defaults to 4.
      --no-metal            Disable Metal/GPU backend (Whisper only).
      --coreml              Mark the report as an explicitly requested CoreML run (Whisper only).
      --native-logs         Let whisper.cpp native logs print during the run.
      --json                Print the JSON report to stdout.

    FluidAudio models (--fluid-audio):
    \(FluidAudioBenchmarkModelAlias.formattedList)
    """

    private static func resolveFixture(
        audioPath: String?,
        referenceArgument: String?,
        languageOverride: String?
    ) throws -> KnownSpeechFixture {
        guard let audioPath else {
            var jfk = try KnownSpeechFixture.jfk()
            if let referenceArgument {
                jfk.referenceText = try loadReferenceText(referenceArgument)
            }
            if let languageOverride {
                jfk.language = languageOverride
            }
            return jfk
        }

        let audioURL = URL(fileURLWithPath: expandedPath(audioPath))
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw BenchmarkCLIError.missingAudioFile(audioURL.path)
        }
        let referenceText = try referenceArgument.map(loadReferenceText) ?? ""
        return KnownSpeechFixture(
            name: audioURL.deletingPathExtension().lastPathComponent,
            audioURL: audioURL,
            referenceText: referenceText,
            language: languageOverride ?? "en"
        )
    }

    private static func loadReferenceText(_ value: String) throws -> String {
        let candidatePath = expandedPath(value)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidatePath, isDirectory: &isDirectory), !isDirectory.boolValue {
            return try String(contentsOfFile: candidatePath, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func write(report: WhisperBenchmarkReport, to path: String) throws {
        let url = URL(fileURLWithPath: expandedPath(path))
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try WhisperBenchmarkJSON.encoder().encode(report)
        try data.write(to: url, options: .atomic)
    }

    private static func readReport(at path: String) throws -> WhisperBenchmarkReport {
        let url = URL(fileURLWithPath: expandedPath(path))
        let data = try Data(contentsOf: url)
        return try WhisperBenchmarkJSON.decoder().decode(WhisperBenchmarkReport.self, from: data)
    }

    private static func expandedPath(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }
}

private struct ArgumentParser {
    private var arguments: [String]

    init(arguments: [String]) {
        self.arguments = arguments
    }

    mutating func consume(_ token: String) -> Bool {
        guard let index = arguments.firstIndex(of: token) else { return false }
        arguments.remove(at: index)
        return true
    }

    mutating func optionalValue(for flag: String) -> String? {
        guard let index = arguments.firstIndex(of: flag),
              arguments.indices.contains(index + 1)
        else {
            return nil
        }
        let value = arguments.remove(at: index + 1)
        arguments.remove(at: index)
        return value
    }

    mutating func requiredValue(for flag: String) throws -> String {
        guard let value = optionalValue(for: flag), !value.isEmpty else {
            throw BenchmarkCLIError.missingValue(flag)
        }
        return value
    }

    mutating func optionalInt(for flag: String) throws -> Int? {
        guard let value = optionalValue(for: flag) else { return nil }
        guard let integer = Int(value), integer >= 0 else {
            throw BenchmarkCLIError.invalidInteger(flag, value)
        }
        return integer
    }

    func finish() throws {
        if let unknown = arguments.first {
            throw BenchmarkCLIError.unknownArgument(unknown)
        }
    }
}

private enum BenchmarkCLIError: LocalizedError {
    case missingValue(String)
    case invalidInteger(String, String)
    case unknownArgument(String)
    case conflictingBackends
    case unknownFluidAudioModel(String)
    case missingAudioFile(String)

    var errorDescription: String? {
        switch self {
        case .missingValue(let flag):
            return "Missing value for \(flag)."
        case .invalidInteger(let flag, let value):
            return "\(flag) expects a non-negative integer, got '\(value)'."
        case .unknownArgument(let argument):
            return "Unknown argument '\(argument)'."
        case .conflictingBackends:
            return "Specify only one backend: --model/--library-root (Whisper), --fluid-audio, or --apple-speech."
        case .unknownFluidAudioModel(let value):
            return "Unknown --fluid-audio model '\(value)'. Run 'clss-benchmark --fluid-audio list' to view options."
        case .missingAudioFile(let path):
            return "Audio file not found: \(path)"
        }
    }
}

await CLSSBenchmarkMain.main()
