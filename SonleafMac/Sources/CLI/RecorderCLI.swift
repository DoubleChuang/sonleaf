import Foundation
import MacRecorderCore

private struct CLIOptions {
    var listSources = false
    var source: AudioSourceMode?
    var deviceQuery: String?
    var durationSeconds: Double?
    var outputPath: String?
    var inputWavPath: String?
    var syntheticTone = false
    var bitrateBps: Int = AudioEncodingConfig.defaultBitrateBps
    var sampleRateHz: Double = AudioEncodingConfig.defaultSampleRateHz
    var stateJsonPath: String?
    var concatInputs: [String] = []
    var probeAudioPath: String?
    var sliceInputPath: String?
    var sliceSeconds: Double = 900.0
    var sliceOutDir: String?
    var jsonOutput = false
    var showHelp = false
}

private struct ListSourcesPayload: Codable {
    let ok: Bool
    let activeSource: String
    let activeSourceLabel: String
    let sources: [SourceEntry]
    let inputDevices: [AudioDeviceDescriptor]
    let virtualLoopbackDevices: [AudioDeviceDescriptor]
    let runningMeetingApps: [DetectedMeetingApp]
    let stateFilePath: String?

    struct SourceEntry: Codable {
        let id: String
        let tag: String
        let label: String
        let description: String
        let includesInternal: Bool
        let includesExternal: Bool
    }
}

private struct CLIErrorPayload: Codable {
    let ok: Bool
    let errorCode: String
    let message: String
}

private func printHelp() {
    let text = """
    meeting-recorder-cli — Mac Meeting Recorder CLI

    Usage:
      meeting-recorder-cli --list-sources [--state-json <path>] [--json]
      meeting-recorder-cli --source <internal|external|both> --synthetic-tone --duration <sec> --output <path> [--state-json <path>] [--json]
      meeting-recorder-cli --source <internal|external|both> --input-wav <wav_path> --output <path> [--state-json <path>] [--json]
      meeting-recorder-cli --source <internal|external|both> [--device <name-or-uid>] --duration <sec> --output <path> [--bitrate 48000] [--json]
      meeting-recorder-cli --concat-input <seg1> [--concat-input <seg2> ...] --output <merged.m4a> [--json]
      meeting-recorder-cli --slice-input <audio> --slice-out-dir <dir> [--slice-seconds 900] [--json]
      meeting-recorder-cli --probe-audio <audio> [--json]

    Options:
      --list-sources            List audio sources, CoreAudio devices, and detected meeting apps (TCC-free)
      --source <mode>           internal | external | both
      --device <name-or-uid>    Select specific microphone or virtual loopback CoreAudio device
      --duration <seconds>      Recording duration in seconds
      --output <path>           Output file path (.m4a or .wav; default AAC 48 kbps .m4a)
      --bitrate <bps>           AAC bitrate in bps (default: 48000)
      --sample-rate <hz>        Sample rate in Hz (default: 48000)
      --input-wav <path>        Deterministic file-backed capture (TCC-free)
      --synthetic-tone          Deterministic synthetic tone capture (TCC-free)
      --state-json <path>       Load/persist AudioSourceState JSON
      --json                    Emit JSON output
      -h, --help                Show help
    """
    print(text)
}

private func parseOptions(_ args: [String]) throws -> CLIOptions {
    var opts = CLIOptions()
    var i = 1
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            opts.showHelp = true
        case "--list-sources":
            opts.listSources = true
        case "--synthetic-tone":
            opts.syntheticTone = true
        case "--json":
            opts.jsonOutput = true
        case "--source":
            i += 1
            guard i < args.count else { throw AudioCaptureError.invalidInput("Missing value for --source") }
            guard let mode = AudioSourceMode(flexible: args[i]) else {
                throw AudioCaptureError.invalidInput("Invalid --source '\(args[i])'. Expected internal|external|both.")
            }
            opts.source = mode
        case "--device":
            i += 1
            guard i < args.count else { throw AudioCaptureError.invalidInput("Missing value for --device") }
            opts.deviceQuery = args[i]
        case "--duration":
            i += 1
            guard i < args.count, let val = Double(args[i]), val > 0 else {
                throw AudioCaptureError.invalidInput("Invalid --duration value.")
            }
            opts.durationSeconds = val
        case "--output":
            i += 1
            guard i < args.count else { throw AudioCaptureError.invalidInput("Missing value for --output") }
            opts.outputPath = args[i]
        case "--input-wav":
            i += 1
            guard i < args.count else { throw AudioCaptureError.invalidInput("Missing value for --input-wav") }
            opts.inputWavPath = args[i]
        case "--bitrate":
            i += 1
            guard i < args.count, let val = Int(args[i]), val >= 16_000 else {
                throw AudioCaptureError.invalidInput("Invalid --bitrate value.")
            }
            opts.bitrateBps = val
        case "--sample-rate":
            i += 1
            guard i < args.count, let val = Double(args[i]), val >= 16_000 else {
                throw AudioCaptureError.invalidInput("Invalid --sample-rate value.")
            }
            opts.sampleRateHz = val
        case "--state-json":
            i += 1
            guard i < args.count else { throw AudioCaptureError.invalidInput("Missing value for --state-json") }
            opts.stateJsonPath = args[i]
        case "--concat-input":
            i += 1
            guard i < args.count else { throw AudioCaptureError.invalidInput("Missing value for --concat-input") }
            opts.concatInputs.append(args[i])
        case "--probe-audio":
            i += 1
            guard i < args.count else { throw AudioCaptureError.invalidInput("Missing value for --probe-audio") }
            opts.probeAudioPath = args[i]
        case "--slice-input":
            i += 1
            guard i < args.count else { throw AudioCaptureError.invalidInput("Missing value for --slice-input") }
            opts.sliceInputPath = args[i]
        case "--slice-seconds":
            i += 1
            guard i < args.count, let val = Double(args[i]), val >= 30 else {
                throw AudioCaptureError.invalidInput("Invalid --slice-seconds value (expected >= 30).")
            }
            opts.sliceSeconds = val
        case "--slice-out-dir":
            i += 1
            guard i < args.count else { throw AudioCaptureError.invalidInput("Missing value for --slice-out-dir") }
            opts.sliceOutDir = args[i]
        default:
            throw AudioCaptureError.invalidInput("Unknown argument: \(arg)")
        }
        i += 1
    }
    return opts
}

private func printJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

@main
struct RecorderCLIEntry {
    static func main() async {
        do {
            let opts = try parseOptions(CommandLine.arguments)
            if opts.showHelp {
                printHelp()
                return
            }

            if let probePath = opts.probeAudioPath {
                let res = try await AudioSegmentProcessor.probe(inputURL: URL(fileURLWithPath: probePath))
                if opts.jsonOutput {
                    printJSON(res)
                } else {
                    print("Audio probe: \(res.inputPath) (\(String(format: "%.2f", res.durationSeconds))s, \(res.fileSizeBytes) bytes)")
                }
                return
            }

            if !opts.concatInputs.isEmpty {
                guard let outputPath = opts.outputPath else {
                    throw AudioCaptureError.invalidInput("Missing --output <path> for --concat-input.")
                }
                let enc = AudioEncodingConfig(
                    format: .m4a,
                    bitrateBps: opts.bitrateBps,
                    sampleRateHz: opts.sampleRateHz,
                    channelCount: 1
                )
                let res = try await AudioSegmentProcessor.concatenate(
                    inputURLs: opts.concatInputs.map { URL(fileURLWithPath: $0) },
                    outputURL: URL(fileURLWithPath: outputPath),
                    encoding: enc
                )
                if opts.jsonOutput {
                    printJSON(res)
                } else {
                    print("Concatenated \(res.inputCount) segments -> \(res.outputPath) (\(String(format: "%.2f", res.durationSeconds))s, \(res.fileSizeBytes) bytes, \(res.method))")
                }
                return
            }

            if let slicePath = opts.sliceInputPath {
                guard let outDir = opts.sliceOutDir else {
                    throw AudioCaptureError.invalidInput("Missing --slice-out-dir <dir> for --slice-input.")
                }
                let res = try await AudioSegmentProcessor.slice(
                    inputURL: URL(fileURLWithPath: slicePath),
                    outputDirectory: URL(fileURLWithPath: outDir),
                    sliceSeconds: opts.sliceSeconds
                )
                if opts.jsonOutput {
                    printJSON(res)
                } else {
                    print("Sliced \(res.inputPath) (\(String(format: "%.2f", res.totalDurationSeconds))s) into \(res.slices.count) files in \(outDir)")
                }
                return
            }

            // Load or initialize persisted AudioSourceState
            let stateURL = opts.stateJsonPath.map { URL(fileURLWithPath: $0) }
            var state: AudioSourceState
            if let stateURL, FileManager.default.fileExists(atPath: stateURL.path) {
                state = try AudioSourceState.load(from: stateURL)
            } else {
                state = AudioSourceState()
            }

            if let requestedSource = opts.source {
                state.switchSource(requestedSource)
            }
            let runningApps = MeetingAppDetector.detectRunningApps()
            state.detectedMeetingApp = runningApps.first?.canonicalName

            if let query = opts.deviceQuery {
                if let matched = AudioDeviceInventory.resolveDevice(query: query) {
                    if state.activeSource == .internalSystem && matched.isVirtualLoopback {
                        state.selectLoopbackDevice(matched)
                    } else {
                        state.selectInputDevice(matched)
                    }
                }
            }

            if let stateURL {
                try state.save(to: stateURL)
            }

            if opts.listSources {
                let inputDevices = AudioDeviceInventory.inputDevices()
                let loopbackDevices = AudioDeviceInventory.virtualLoopbackDevices()
                let payload = ListSourcesPayload(
                    ok: true,
                    activeSource: state.activeSource.rawValue,
                    activeSourceLabel: state.activeSource.displayName,
                    sources: AudioSourceMode.allCases.map {
                        ListSourcesPayload.SourceEntry(
                            id: $0.rawValue,
                            tag: $0.sourceTag,
                            label: $0.displayName,
                            description: $0.descriptionText,
                            includesInternal: $0.includesInternal,
                            includesExternal: $0.includesExternal
                        )
                    },
                    inputDevices: inputDevices,
                    virtualLoopbackDevices: loopbackDevices,
                    runningMeetingApps: runningApps,
                    stateFilePath: stateURL?.path
                )

                if opts.jsonOutput {
                    printJSON(payload)
                } else {
                    print("目前錄音音源 (Active Audio Source): \(state.activeSource.displayName)")
                    print("\n可用音源模式:")
                    for s in payload.sources {
                        print("  - [\(s.id)] \(s.label): \(s.description)")
                    }
                    print("\n輸入音訊裝置 (\(inputDevices.count)):")
                    for d in inputDevices {
                        let tag = d.isVirtualLoopback ? " [Virtual Loopback]" : ""
                        print("  - \(d.name) (\(d.uid))\(tag)")
                    }
                    print("\n偵測到發聲或會議 App:")
                    if runningApps.isEmpty {
                        print("  - (目前無正在發聲的 App 或開啟中的會議視窗)")
                    } else {
                        for app in runningApps {
                            print("  - [\(app.signal.badgePrefix)] \(app.canonicalName) (\(app.bundleIdentifier))")
                        }
                    }
                }
                return
            }

            guard let outputPath = opts.outputPath else {
                if opts.stateJsonPath != nil && opts.source != nil {
                    if opts.jsonOutput {
                        printJSON(state)
                    } else {
                        print("已更新音源狀態：\(state.activeSource.displayName)")
                    }
                    return
                }
                throw AudioCaptureError.invalidInput("Missing --output <path> (or use --list-sources).")
            }

            let outputURL = URL(fileURLWithPath: outputPath)
            let format = AudioOutputFormat(pathExtension: outputURL.pathExtension) ?? .m4a
            let encoding = AudioEncodingConfig(
                format: format,
                bitrateBps: opts.bitrateBps,
                sampleRateHz: opts.sampleRateHz,
                channelCount: 1
            )

            let inputURL = opts.inputWavPath.map { URL(fileURLWithPath: $0) }
            let effectiveDeviceQuery = state.effectiveDeviceQuery(explicitQuery: opts.deviceQuery)
            let request = AudioCaptureRequest(
                source: state.activeSource,
                outputURL: outputURL,
                encoding: encoding,
                durationSeconds: opts.durationSeconds,
                inputFileURL: inputURL,
                syntheticTone: opts.syntheticTone,
                deviceQuery: effectiveDeviceQuery
            )

            let result = try await AudioCaptureCoordinator.runTimedCapture(request: request)
            if opts.jsonOutput {
                printJSON(result)
            } else {
                print("錄音完成 [\(result.sourceLabel)]")
                print("輸出檔案: \(result.outputPath)")
                print("格式: \(result.format) (\(result.bitrateBps) bps, \(Int(result.sampleRateHz)) Hz), 時長: \(String(format: "%.2f", result.durationSeconds))s, 大小: \(result.fileSizeBytes) bytes")
            }
        } catch {
            let errCode: String
            if let capErr = error as? AudioCaptureError {
                switch capErr {
                case .invalidInput: errCode = "INVALID_INPUT"
                case .fileNotFound: errCode = "FILE_NOT_FOUND"
                case .deviceNotFound: errCode = "DEVICE_NOT_FOUND"
                case .permissionDenied: errCode = "PERMISSION_DENIED"
                case .backendFailure: errCode = "CAPTURE_FAILED"
                case .encodingFailure: errCode = "ENCODING_FAILED"
                }
            } else {
                errCode = "CAPTURE_ERROR"
            }
            if CommandLine.arguments.contains("--json") {
                printJSON(CLIErrorPayload(ok: false, errorCode: errCode, message: error.localizedDescription))
            } else {
                fputs("Error [\(errCode)]: \(error.localizedDescription)\n", stderr)
            }
            Foundation.exit(1)
        }
    }
}
