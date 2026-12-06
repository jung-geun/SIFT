import Darwin
import AVFoundation
import CoreMedia
import Foundation
import Speech

private struct ReplayBundle: Decodable {
    let meetingID: String
    let tracks: [ReplayTrack]
}

private struct ReplayTrack: Decodable {
    let meetingID: String
    let sourceKind: String
    let sourceLabel: String?
    let manifest: ReplayAudioManifest
}

private struct ReplayAudioManifest: Decodable {
    let parts: [ReplayAudioPart]
    let relativeDirectory: String
    let sampleRate: Double
    let totalSamples: Int64
}

private struct ReplayAudioPart: Decodable {
    let fileName: String
    let ownedEndSample: Int64
    let ownedStartSample: Int64
    let partStartSample: Int64
}

private struct ReplayOptions {
    let manifestURL: URL
    let trackID: String?
    let localeTag: String
    let maximumSeconds: Double
    let startSeconds: Double
    let speed: Double
    let installAssets: Bool

    init(arguments: [String]) throws {
        var values = [String: String]()
        var installAssets = false
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--install-assets" {
                installAssets = true
                index += 1
                continue
            }
            guard argument.hasPrefix("--"), arguments.indices.contains(index + 1) else {
                throw ReplayError.usage
            }
            values[argument] = arguments[index + 1]
            index += 2
        }
        guard let manifest = values["--manifest"] else { throw ReplayError.usage }
        manifestURL = URL(fileURLWithPath: manifest).standardizedFileURL
        trackID = values["--track"]
        localeTag = values["--locale"] ?? "ko-KR"
        maximumSeconds = Double(values["--seconds"] ?? "60") ?? 0
        startSeconds = Double(values["--start-seconds"] ?? "0") ?? -1
        speed = Double(values["--speed"] ?? "1") ?? 0
        self.installAssets = installAssets
        guard maximumSeconds > 0, startSeconds >= 0, speed > 0 else { throw ReplayError.usage }
    }
}

private enum ReplayError: LocalizedError {
    case usage
    case invalidManifest(String)
    case inputOverrun
    case analyzerEnded
    case missingInputFormat
    case conversionFailed
    case assetNotInstalled

    var errorDescription: String? {
        switch self {
        case .usage:
            return "Usage: replay_live_transcription --manifest PATH [--track ID] [--locale TAG] [--start-seconds N] [--seconds N] [--speed N] [--install-assets]"
        case .invalidManifest(let reason): return "Invalid recording manifest: \(reason)"
        case .inputOverrun: return "Analyzer input stream dropped an audio buffer."
        case .analyzerEnded: return "Analyzer input stream terminated before replay finished."
        case .missingInputFormat: return "SpeechAnalyzer did not provide a compatible audio format."
        case .conversionFailed: return "Audio format conversion failed."
        case .assetNotInstalled: return "Speech asset is not installed. Pass --install-assets to install the local model."
        }
    }
}

private struct MinuteLatency {
    var maximumAudioGap = 0.0
    var progressiveWallLatencies: [Double] = []
    var finalWallLatencies: [Double] = []
}

private struct ReplaySnapshot {
    let fedFrames: Int64
    let lastResultEnd: Double
    let maximumLag: Double
    let minutes: [Int: MinuteLatency]
    let resultCount: Int
    let finalCount: Int
    let unmappedResults: Int
    let lastError: String?
}

/// Two distinct measurements:
/// - audio gap = fed audio time - newest result end. It also grows through speech
///   pauses, so it is only an upper bound on recognizer delay.
/// - wall latency = result arrival time - wall time its end sample was fed. This
///   is the recognizer's actual delay for audio that produced text.
private final class ReplayMetrics: @unchecked Sendable {
    private let lock = NSLock()
    private let sampleRate: Double
    private let startOffset: Double
    private var fedFrames: Int64 = 0
    private var feedEnds: [Int64] = []
    private var feedTimes: [Double] = []
    private var lastResultEnd = 0.0
    private var maximumLag = 0.0
    private var minutes = [Int: MinuteLatency]()
    private var resultCount = 0
    private var finalCount = 0
    private var unmappedResults = 0
    private var lastError: String?

    init(sampleRate: Double, startOffset: Double, expectedChunks: Int) {
        self.sampleRate = sampleRate
        self.startOffset = startOffset
        feedEnds.reserveCapacity(expectedChunks)
        feedTimes.reserveCapacity(expectedChunks)
    }

    func recordFed(_ frames: Int64) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        fedFrames += frames
        feedEnds.append(fedFrames)
        feedTimes.append(now)
        recordGapLocked()
        lock.unlock()
    }

    func recordResult(range: CMTimeRange, isFinal: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let end = CMTimeRangeGetEnd(range).seconds
        guard end.isFinite else { return }
        lock.lock()
        defer { lock.unlock() }
        lastResultEnd = max(lastResultEnd, end)
        resultCount += 1
        if isFinal { finalCount += 1 }
        recordGapLocked()
        // First chunk whose cumulative end covers the result's end sample.
        let endFrame = Int64((end * sampleRate).rounded(.up))
        var low = 0, high = feedEnds.count
        while low < high {
            let middle = (low + high) / 2
            if feedEnds[middle] < endFrame { low = middle + 1 } else { high = middle }
        }
        guard low < feedEnds.count else { unmappedResults += 1; return }
        let latency = max(0, now - feedTimes[low])
        let minute = Int((startOffset + end) / 60)
        if isFinal { minutes[minute, default: MinuteLatency()].finalWallLatencies.append(latency) }
        else { minutes[minute, default: MinuteLatency()].progressiveWallLatencies.append(latency) }
    }

    private func recordGapLocked() {
        guard resultCount > 0 else { return }
        let audioSeconds = Double(fedFrames) / sampleRate
        let gap = max(0, audioSeconds - lastResultEnd)
        maximumLag = max(maximumLag, gap)
        let minute = Int((startOffset + audioSeconds) / 60)
        minutes[minute, default: MinuteLatency()].maximumAudioGap =
            max(minutes[minute]?.maximumAudioGap ?? 0, gap)
    }

    func recordError(_ error: Error) {
        lock.lock()
        lastError = String(describing: error)
        lock.unlock()
    }

    func snapshot() -> ReplaySnapshot {
        lock.lock()
        defer { lock.unlock() }
        return ReplaySnapshot(fedFrames: fedFrames, lastResultEnd: lastResultEnd,
                              maximumLag: maximumLag, minutes: minutes,
                              resultCount: resultCount, finalCount: finalCount,
                              unmappedResults: unmappedResults, lastError: lastError)
    }
}

private func percentile(_ values: [Double], _ fraction: Double) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * fraction).rounded()))]
}

@main
private struct LiveTranscriptionReplay {
    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("ERROR: \(error.localizedDescription)\n".utf8))
            Darwin.exit(2)
        }
    }

    private static func run() async throws {
        let options = try ReplayOptions(arguments: Array(CommandLine.arguments.dropFirst()))
        let manifestData = try Data(contentsOf: options.manifestURL)
        let bundle = try JSONDecoder().decode(ReplayBundle.self, from: manifestData)
        let track = try selectedTrack(in: bundle, requestedID: options.trackID)
        let rootURL = options.manifestURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let audioDirectory = try containedURL(rootURL: rootURL, relativePath: track.manifest.relativeDirectory)
        let inputRate = track.manifest.sampleRate
        guard inputRate > 0, track.manifest.totalSamples > 0 else {
            throw ReplayError.invalidManifest("invalid sample rate or total sample count")
        }

        let locale = Locale(identifier: options.localeTag)
        let transcriber = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
        let assetStatus = await AssetInventory.status(forModules: [transcriber])
        if assetStatus != .installed {
            guard options.installAssets else { throw ReplayError.assetNotInstalled }
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
            guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
                throw ReplayError.assetNotInstalled
            }
        }
        guard let outputFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw ReplayError.missingInputFormat
        }
        let inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: inputRate,
                                        channels: 1, interleaved: true)!
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw ReplayError.conversionFailed
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let stream = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(128))
        let startFrame = Int64((options.startSeconds * inputRate).rounded(.down))
        guard startFrame < track.manifest.totalSamples else { throw ReplayError.usage }
        var remainingFrames = min(track.manifest.totalSamples - startFrame,
                                  Int64((options.maximumSeconds * inputRate).rounded(.down)))
        let metrics = ReplayMetrics(sampleRate: inputRate, startOffset: Double(startFrame) / inputRate,
                                    expectedChunks: Int(remainingFrames / 4_000) + 1)
        let resultsTask = Task {
            do {
                for try await result in transcriber.results {
                    metrics.recordResult(range: result.range, isFinal: result.isFinal)
                }
            } catch {
                metrics.recordError(error)
            }
        }
        let analysisTask = Task {
            let last = try await analyzer.analyzeSequence(stream.stream)
            if let last {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            }
        }

        let wallStart = ProcessInfo.processInfo.systemUptime
        do {
            for part in track.manifest.parts {
                guard remainingFrames > 0 else { break }
                guard part.ownedEndSample > startFrame else { continue }
                guard part.ownedEndSample >= part.ownedStartSample,
                      part.ownedStartSample >= part.partStartSample else {
                    throw ReplayError.invalidManifest("invalid owned sample range")
                }
                let fileName = URL(fileURLWithPath: part.fileName).lastPathComponent
                guard !fileName.isEmpty, fileName != ".", fileName != "..", fileName == part.fileName else {
                    throw ReplayError.invalidManifest("audio part must be a filename")
                }
                let resolvedAudioDirectory = audioDirectory.resolvingSymlinksInPath().standardizedFileURL
                let fileURL = audioDirectory.appendingPathComponent(fileName).resolvingSymlinksInPath().standardizedFileURL
                guard fileURL.path.hasPrefix(resolvedAudioDirectory.path + "/") else {
                    throw ReplayError.invalidManifest("audio part escapes track directory")
                }
                let file = try AVAudioFile(forReading: fileURL, commonFormat: .pcmFormatInt16, interleaved: true)
                guard abs(file.processingFormat.sampleRate - inputRate) < 0.5,
                      file.processingFormat.channelCount == 1 else {
                    throw ReplayError.invalidManifest("audio part format differs from manifest")
                }
                let skippedFrames = max(0, startFrame - part.ownedStartSample)
                let localStart = part.ownedStartSample - part.partStartSample
                let ownedFrames = part.ownedEndSample - part.ownedStartSample
                guard localStart >= 0, localStart + ownedFrames <= file.length else {
                    throw ReplayError.invalidManifest("audio part does not cover its owned range")
                }
                file.framePosition = AVAudioFramePosition(localStart + skippedFrames)
                var partRemaining = min(ownedFrames - skippedFrames, remainingFrames)
                while partRemaining > 0 {
                    let frameCount = AVAudioFrameCount(min(partRemaining, 4_000))
                    guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount) else {
                        throw ReplayError.conversionFailed
                    }
                    let chunkStart = ProcessInfo.processInfo.systemUptime
                    try file.read(into: input, frameCount: frameCount)
                    guard input.frameLength == frameCount else {
                        throw ReplayError.invalidManifest("audio part ended before its owned range")
                    }
                    for converted in try convert(input, with: converter, outputFormat: outputFormat) {
                        switch stream.continuation.yield(AnalyzerInput(buffer: converted)) {
                        case .enqueued: break
                        case .dropped: throw ReplayError.inputOverrun
                        case .terminated: throw ReplayError.analyzerEnded
                        @unknown default: throw ReplayError.inputOverrun
                        }
                    }
                    metrics.recordFed(Int64(input.frameLength))
                    partRemaining -= Int64(input.frameLength)
                    remainingFrames -= Int64(input.frameLength)
                    let targetSeconds = Double(input.frameLength) / inputRate / options.speed
                    let elapsed = ProcessInfo.processInfo.systemUptime - chunkStart
                    if elapsed < targetSeconds {
                        try await Task.sleep(nanoseconds: UInt64((targetSeconds - elapsed) * 1_000_000_000))
                    }
                }
            }
            for converted in try finish(converter, outputFormat: outputFormat) {
                switch stream.continuation.yield(AnalyzerInput(buffer: converted)) {
                case .enqueued: break
                case .dropped: throw ReplayError.inputOverrun
                case .terminated: throw ReplayError.analyzerEnded
                @unknown default: throw ReplayError.inputOverrun
                }
            }
            stream.continuation.finish()
            try await analysisTask.value
            await resultsTask.value
        } catch {
            stream.continuation.finish()
            await analyzer.cancelAndFinishNow()
            _ = await analysisTask.result
            await resultsTask.value
            throw error
        }

        let elapsed = ProcessInfo.processInfo.systemUptime - wallStart
        let result = metrics.snapshot()
        let fedSeconds = Double(result.fedFrames) / inputRate
        print("meeting=\(bundle.meetingID) track=\(track.meetingID) source=\(track.sourceKind) label=\(track.sourceLabel ?? "")")
        print("locale=\(options.localeTag) asset=installed speed=\(options.speed)x startSeconds=\(String(format: "%.2f", Double(startFrame) / inputRate)) fedSeconds=\(String(format: "%.2f", fedSeconds)) wallSeconds=\(String(format: "%.2f", elapsed))")
        let lag = result.resultCount == 0 ? "unmeasured" : String(format: "%.2f", max(0, result.maximumLag))
        print("results=\(result.resultCount) finalResults=\(result.finalCount) unmappedResults=\(result.unmappedResults) transcribedThroughSeconds=\(String(format: "%.2f", Double(startFrame) / inputRate + result.lastResultEnd)) maxAudioGapUpperBoundSeconds=\(lag)")
        func format(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "-" }
        print("minute,audioGapMax,progressiveCount,progressiveWallP50,progressiveWallP95,progressiveWallMax,finalCount,finalWallP50,finalWallMax")
        for minute in result.minutes.keys.sorted() {
            let bucket = result.minutes[minute]!
            let progressive = bucket.progressiveWallLatencies
            let finals = bucket.finalWallLatencies
            print([String(minute), format(bucket.maximumAudioGap), String(progressive.count),
                   format(percentile(progressive, 0.5)), format(percentile(progressive, 0.95)), format(progressive.max()),
                   String(finals.count), format(percentile(finals, 0.5)), format(finals.max())].joined(separator: ","))
        }
        if let error = result.lastError { print("resultStreamError=\(error)") }
    }

    private static func selectedTrack(in bundle: ReplayBundle, requestedID: String?) throws -> ReplayTrack {
        if let requestedID {
            guard let track = bundle.tracks.first(where: { $0.meetingID == requestedID }) else {
                throw ReplayError.invalidManifest("track ID not found")
            }
            return track
        }
        guard let track = bundle.tracks.first(where: { $0.sourceKind == "application" }) ?? bundle.tracks.first else {
            throw ReplayError.invalidManifest("no audio tracks")
        }
        return track
    }

    private static func containedURL(rootURL: URL, relativePath: String) throws -> URL {
        guard !relativePath.hasPrefix("/"), !relativePath.split(separator: "/").contains("..") else {
            throw ReplayError.invalidManifest("track directory escapes bundle")
        }
        let resolvedRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let url = resolvedRoot.appendingPathComponent(relativePath).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(resolvedRoot.path + "/") else {
            throw ReplayError.invalidManifest("track directory escapes bundle")
        }
        return url
    }

    private static func convert(_ input: AVAudioPCMBuffer, with converter: AVAudioConverter,
                                outputFormat: AVAudioFormat) throws -> [AVAudioPCMBuffer] {
        let ratio = outputFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 8
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            throw ReplayError.conversionFailed
        }
        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, outputStatus in
            guard !supplied else {
                outputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outputStatus.pointee = .haveData
            return input
        }
        guard status != .error, conversionError == nil else { throw conversionError ?? ReplayError.conversionFailed }
        return output.frameLength > 0 ? [output] : []
    }

    private static func finish(_ converter: AVAudioConverter, outputFormat: AVAudioFormat) throws -> [AVAudioPCMBuffer] {
        var buffers = [AVAudioPCMBuffer]()
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 4_096) else {
                throw ReplayError.conversionFailed
            }
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                inputStatus.pointee = .endOfStream
                return nil
            }
            if output.frameLength > 0 { buffers.append(output) }
            if let conversionError { throw conversionError }
            switch status {
            case .endOfStream, .inputRanDry: return buffers
            case .haveData: continue
            case .error: throw ReplayError.conversionFailed
            @unknown default: throw ReplayError.conversionFailed
            }
        }
    }
}
