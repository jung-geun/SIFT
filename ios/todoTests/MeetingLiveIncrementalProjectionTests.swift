import Foundation
import Testing
@testable import todo

/// Each incremental stage must produce exactly what a full recomputation does.
@Suite("Incremental live transcript projection")
@MainActor
struct MeetingLiveIncrementalProjectionTests {
    @Test("reducer matches the full replace-and-sort reference", arguments: 0..<24)
    func reducerMatchesReference(seed: UInt64) {
        var random = SeededRandom(seed: seed)
        var reducer = LiveTranscriptReducer()
        var reference = [LiveTranscriptEntry]()
        var clock: Int64 = 0
        for step in 0..<400 {
            let entry = Self.entry(&random, clock: &clock, id: "e\(step)", timed: false)
            let before = reducer.entries
            let changed = reducer.replace(entry)
            Self.referenceReplace(&reference, entry)
            #expect(reducer.entries == reference)
            if let changed {
                #expect(Array(before.prefix(changed)) == Array(reducer.entries.prefix(changed)))
            } else {
                #expect(before == reducer.entries)
            }
        }
    }

    @Test("row builder updates match a fresh full build", arguments: 0..<16)
    func rowBuilderMatchesFullBuild(seed: UInt64) {
        var random = SeededRandom(seed: seed)
        var track = SimulatedTrack(id: "mic", offset: 0)
        for step in 0..<300 {
            let previous = track.rows
            let firstChanged = track.step(&random, step: step)
            var fresh = MeetingLiveTranscriptRowBuilder()
            #expect(track.rows == fresh.rows(for: track.reducer.entries, timeline: track.timeline))
            let unchanged = firstChanged ?? min(previous.count, track.rows.count)
            #expect(Array(previous.prefix(unchanged)) == Array(track.rows.prefix(unchanged)))
            if firstChanged == nil { #expect(previous == track.rows) }
        }
    }

    @Test("projector matches the full timeline, turns and displays", arguments: 0..<24)
    func projectorMatchesFullPipeline(seed: UInt64) {
        var random = SeededRandom(seed: seed)
        var tracks = [SimulatedTrack(id: "mic", offset: 0), SimulatedTrack(id: "app", offset: 32_017)]
        let projector = MeetingLiveConversationProjector()
        for step in 0..<500 {
            // Seeds cover diarization off, stopped mid-meeting, and always on.
            let speakers = seed % 3 == 2 || (seed % 3 == 1 && step < 250)
            let index = Int(random.next() % 2)
            _ = tracks[index].step(&random, step: step, speakers: speakers)
            // Consumers coalesce publishes: skip some snapshots, and occasionally
            // more updates than the change-log history so a full rebuild runs.
            if step % 97 == 96 {
                for burst in 0..<(MeetingLiveRowChangeLog.capacity + 40) {
                    _ = tracks[0].step(&random, step: 100_000 + step * 1_000 + burst, speakers: speakers)
                }
            } else if random.next() % 3 != 0 {
                continue
            }
            let snapshots = tracks.map(\.snapshot)
            projector.update(snapshots)
            let timeline = MeetingConversationTimeline.live(snapshots)
            let turns = MeetingConversationTimeline.groupTurns(timeline.rows, presentation: timeline.speakerPresentation)
            let displays = MeetingLiveTranscriptTurnDisplay.make(turns: turns, tracks: snapshots)
            #expect(projector.rows == timeline.rows)
            #expect(projector.turns == turns)
            #expect(projector.displays == displays)
            guard projector.displays == displays else { return }
        }
    }

    @Test("a new result re-projects a bounded tail, with and without live speakers", arguments: [false, true])
    func projectorUpdateCostFollowsTail(speakers: Bool) {
        var track = SimulatedTrack(id: "mic", offset: 0)
        var random = SeededRandom(seed: 7)
        let projector = MeetingLiveConversationProjector()
        var step = 0
        // Largest re-projected tail over the next 200 steps, per update.
        func measureWindow() -> Int {
            var largest = 0
            for _ in 0..<200 {
                _ = track.step(&random, step: step, speakers: speakers, steady: true)
                step += 1
                projector.update([track.snapshot])
                largest = max(largest, projector.lastProjectedRowCount)
            }
            return largest
        }
        while step < 1_000 {
            _ = track.step(&random, step: step, speakers: speakers, steady: true)
            step += 1
            projector.update([track.snapshot])
        }
        let earlyRows = projector.rows.count
        let early = measureWindow()
        while step < 6_000 {
            _ = track.step(&random, step: step, speakers: speakers, steady: true)
            step += 1
            projector.update([track.snapshot])
        }
        let lateRows = projector.rows.count
        let late = measureWindow()
        #expect(lateRows > earlyRows * 4)
        // A full re-projection would grow with the row count; the tail must not.
        #expect(late <= early + 32)
        #expect(late < 128)
    }

    // MARK: Simulation

    nonisolated private static func entry(_ random: inout SeededRandom, clock: inout Int64, id: String, timed: Bool,
                                          steady: Bool = false) -> LiveTranscriptEntry {
        // Mostly advancing speech with progressive overlaps and occasional rewinds;
        // steady speech advances past the previous range every time.
        let roll = random.next() % 10
        if steady { clock += 3_000 }
        else if roll < 6 { clock += Int64(random.next() % 1_500) }
        else if roll == 9 { clock = max(0, clock - Int64(random.next() % 4_000)) }
        let start = clock / 100 * 100
        // Steady speech stays inside the 6-hour media clock (6,100 x 3 s).
        let end = start + 100 + Int64(random.next() % (steady ? 29 : 40)) * 100
        let words = ["가나", "다라", "마바", " ", "사아"]
        let first = words[Int(random.next() % 5)]
        let second = words[Int(random.next() % 5)]
        let text = "\(first) \(second)"
        let runs: [MeetingTimedTextRun]? = timed && !first.trimmingCharacters(in: .whitespaces).isEmpty
            ? [MeetingTimedTextRun(utf16Offset: 0, utf16Length: first.utf16.count, startMs: start, endMs: (start + end) / 2),
               MeetingTimedTextRun(utf16Offset: first.utf16.count + 1, utf16Length: second.utf16.count,
                                   startMs: (start + end) / 2, endMs: end)]
            : nil
        return LiveTranscriptEntry(id: id, startMs: start, endMs: end, text: random.next() % 15 == 0 ? " " : text,
                                   timedRuns: runs, isFinal: random.next() % 3 == 0)
    }

    nonisolated private static func referenceReplace(_ entries: inout [LiveTranscriptEntry], _ entry: LiveTranscriptEntry) {
        guard !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let overlapsFinal = entries.contains { $0.isFinal && $0.endMs > entry.startMs && $0.startMs < entry.endMs }
        guard entry.isFinal || !overlapsFinal else { return }
        entries.removeAll {
            $0.endMs > entry.startMs && $0.startMs < entry.endMs && (entry.isFinal || !$0.isFinal)
        }
        entries.append(entry)
        entries.sort {
            $0.startMs == $1.startMs ? ($0.endMs == $1.endMs ? $0.id < $1.id : $0.endMs < $1.endMs) : $0.startMs < $1.startMs
        }
    }

    private struct SimulatedTrack {
        let id: String
        let offset: Int64
        var reducer = LiveTranscriptReducer()
        var builder = MeetingLiveTranscriptRowBuilder()
        var timeline: MeetingLiveSpeakerTimeline?
        var rows = [MeetingLiveTranscriptRow]()
        var changes = MeetingLiveRowChangeLog()
        var clock: Int64 = 0
        var coveredMs: Int64 = 0

        init(id: String, offset: Int64) {
            self.id = id
            self.offset = offset
        }

        var snapshot: MeetingLiveCaptureTrack {
            MeetingLiveCaptureTrack(
                meetingID: id, sourceKind: id == "mic" ? .microphone : .application, sourceLabel: id,
                sessionStartSample: offset, recordedAudioSamples: 0, recordedAudioPartCount: 1,
                liveTranscriptRows: rows, liveTranscriptRowChanges: changes,
                liveSpeakerOrdinals: timeline?.ordinals ?? [:], liveSpeakerPhase: .analyzing,
                liveTranscriptionWarning: nil, liveDiarizationWarning: nil)
        }

        /// One transcription result or speaker update; returns the first changed row.
        mutating func step(_ random: inout SeededRandom, step: Int, speakers: Bool = true, steady: Bool = false) -> Int? {
            var changedEntry: Int?
            if speakers, step == 5 {
                timeline = MeetingLiveSpeakerTimeline(meetingID: id, sessionID: UUID())
            } else if speakers, timeline != nil, random.next() % 4 == 0 {
                let ids = ["A", "B", "C"]
                func interval() -> MeetingSpeakerInterval {
                    let startMs = max(0, coveredMs - Int64(random.next() % 6_000))
                    return MeetingSpeakerInterval(speakerID: ids[Int(random.next() % 3)],
                        startSample: startMs * 16, endSample: (startMs + 200 + Int64(random.next() % 3_000)) * 16)
                }
                coveredMs = steady ? max(coveredMs, clock) : coveredMs + Int64(random.next() % 2_000)
                let closed = (0..<Int(random.next() % 3)).map { _ in interval() }
                let open = (0..<Int(random.next() % 2)).map { _ in interval() }
                _ = timeline!.apply(MeetingDiarizationUpdate(
                    sessionID: timeline!.sessionID, closedIntervals: closed, openIntervals: open,
                    coveredThroughSample: coveredMs * 16))
            } else {
                let entry = MeetingLiveIncrementalProjectionTests.entry(
                    &random, clock: &clock, id: "\(id)-\(step)", timed: random.next() % 2 == 0, steady: steady)
                changedEntry = reducer.replace(entry)
            }
            let update = builder.update(entries: reducer.entries, changedFrom: changedEntry, timeline: timeline)
            if let first = update.firstChangedRow {
                rows = update.rows
                changes.record(from: first)
            }
            return update.firstChangedRow
        }
    }
}

/// Deterministic SplitMix64 so failures reproduce from the seed argument.
private struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
