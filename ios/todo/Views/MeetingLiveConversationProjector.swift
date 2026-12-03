import Foundation

/// Display-ready live transcript turn. Labels and text are resolved once per
/// projection, so rendering does no localization, joining, or formatting.
struct MeetingLiveTranscriptTurnDisplay: Identifiable, Equatable {
    let id: MeetingConversationTimeline.Row.ID
    let lastRowID: MeetingConversationTimeline.Row.ID
    /// Present only on the first turn after a source change.
    let sourceLabel: String?
    let speakerLabel: String
    let text: String
    let time: String?
    let accessibilityValue: String
    let isFirst: Bool

    static func make(turns: [MeetingConversationTimeline.Turn], tracks: [MeetingLiveCaptureTrack]) -> [Self] {
        var labels = Labels(tracks: tracks)
        return turns.indices.map { labels.display(turns, at: $0) }
    }

    /// Per-track source and speaker labels, cached for one set of track snapshots.
    struct Labels {
        private var trackByID = [String: MeetingLiveCaptureTrack]()
        private var profiles = [String: [String: MeetingSpeakerProfile]]()
        private var sourceLabels = [String: String?]()
        private var speakerLabels = [String: String]()

        init(tracks: [MeetingLiveCaptureTrack]) {
            for track in tracks { trackByID[track.meetingID] = track }
        }

        mutating func display(_ turns: [MeetingConversationTimeline.Turn], at index: Int) -> MeetingLiveTranscriptTurnDisplay {
            let turn = turns[index]
            let trackID = turn.id.trackID
            let sourceLabel: String?
            if let cached = sourceLabels[trackID] { sourceLabel = cached }
            else {
                sourceLabel = trackByID[trackID]?.conversationSourceLabel
                sourceLabels[trackID] = .some(sourceLabel)
            }
            let speakerKey = "\(trackID)\u{1F}\(turn.presentation.kind)\u{1F}\(turn.presentation.speakerIDs.joined(separator: "\u{1F}"))"
            let speakerLabel: String
            if let cached = speakerLabels[speakerKey] { speakerLabel = cached }
            else {
                let trackProfiles: [String: MeetingSpeakerProfile]
                if let cached = profiles[trackID] { trackProfiles = cached }
                else {
                    trackProfiles = MeetingSpeakerLabelFormatter.liveProfiles(trackByID[trackID]?.liveSpeakerOrdinals ?? [:])
                    profiles[trackID] = trackProfiles
                }
                speakerLabel = MeetingSpeakerLabelFormatter.label(
                    for: turn.presentation.speakerIDs, profiles: trackProfiles,
                    state: .provisional, kind: turn.presentation.kind)
                speakerLabels[speakerKey] = speakerLabel
            }
            let sourceChanged = index == 0 || turns[index - 1].id.trackID != trackID
            return MeetingLiveTranscriptTurnDisplay(
                id: turn.id,
                lastRowID: turn.rows[turn.rows.count - 1].id,
                sourceLabel: sourceChanged ? (sourceLabel ?? "") : nil,
                speakerLabel: speakerLabel,
                text: turn.text,
                time: turn.startSample.map { sample in
                    let milliseconds = sample * 1_000 / MeetingMediaTimeline.sampleRate
                    return String(format: "%02lld:%02lld", milliseconds / 60_000, (milliseconds / 1_000) % 60)
                },
                accessibilityValue: MeetingSpeakerLabelFormatter.accessibilityValue(
                    speakerLabel: speakerLabel, source: sourceLabel, inherited: turn.presentation.isInherited),
                isFirst: index == 0
            )
        }
    }
}

/// Incremental equivalent of `MeetingConversationTimeline.live` followed by
/// `groupTurns` and `MeetingLiveTranscriptTurnDisplay.make`. Each update merges,
/// re-projects and regroups only the changed tail reported by the tracks' row
/// change logs, so the cost of a new result follows the tail, not the meeting.
@MainActor
final class MeetingLiveConversationProjector {
    typealias Row = MeetingConversationTimeline.Row
    typealias Presentation = MeetingSpeakerContinuity.Presentation

    private struct TrackState {
        let id: String
        let offset: Int64
        var version: UInt64
        var rows: [MeetingLiveTranscriptRow]
        /// Running maximum of `startMs` over `rows[0...i]`, to find tail rows.
        var prefixMaxStartMs: [Int64]
        var ordinals: [String: Int]
        var sourceLabel: String
        var aligned: Bool
    }

    private static let samplesPerMillisecond = MeetingMediaTimeline.sampleRate / 1_000

    private var tracks = [TrackState]()
    private(set) var rows = [Row]()
    private var presentations = [Presentation]()
    private var checkpoints = [MeetingSpeakerContinuity.Checkpoint]()
    private(set) var turns = [MeetingConversationTimeline.Turn]()
    private var turnStartRow = [Int]()
    private var rowTurn = [Int]()
    private(set) var displays = [MeetingLiveTranscriptTurnDisplay]()
    /// Rows re-projected by the latest update; exposes incremental cost to tests.
    private(set) var lastProjectedRowCount = 0
    private var labels = MeetingLiveTranscriptTurnDisplay.Labels(tracks: [])

    var lastRowID: Row.ID? { rows.last?.id }

    /// Returns true when `displays` changed.
    @discardableResult
    func update(_ snapshots: [MeetingLiveCaptureTrack]) -> Bool {
        let sameStructure = snapshots.count == tracks.count && zip(snapshots, tracks).allSatisfy {
            $0.meetingID == $1.id && $0.sessionStartSample == $1.offset
        }
        guard sameStructure else {
            rebuildAll(snapshots)
            return true
        }
        let labelsChanged = zip(snapshots, tracks).contains {
            $0.liveSpeakerOrdinals != $1.ordinals || $0.conversationSourceLabel != $1.sourceLabel
        }
        if labelsChanged {
            labels = MeetingLiveTranscriptTurnDisplay.Labels(tracks: snapshots)
            for (index, snapshot) in snapshots.enumerated() {
                tracks[index].ordinals = snapshot.liveSpeakerOrdinals
                tracks[index].sourceLabel = snapshot.conversationSourceLabel
            }
        }
        // Earliest merged sample whose rows may differ, across changed tracks.
        var boundary = Int64.max
        for (index, snapshot) in snapshots.enumerated() {
            let state = tracks[index]
            guard let reported = snapshot.liveTranscriptRowChanges.firstChangedRow(since: state.version) else { continue }
            let changed = min(reported, state.rows.count, snapshot.liveTranscriptRows.count)
            let newTail = snapshot.liveTranscriptRows[changed...]
            if !state.aligned || !Self.isAligned(newTail, offset: state.offset) {
                rebuildAll(snapshots)
                return true
            }
            let earliestMs = (newTail.map(\.startMs) + state.rows[changed...].map(\.startMs)).min()
            if let earliestMs { boundary = min(boundary, state.offset + earliestMs * Self.samplesPerMillisecond) }
            tracks[index].version = snapshot.liveTranscriptRowChanges.version
            tracks[index].rows = snapshot.liveTranscriptRows
            tracks[index].prefixMaxStartMs.removeSubrange(changed...)
            var maximum = changed > 0 ? state.prefixMaxStartMs[changed - 1] : Int64.min
            for row in newTail {
                maximum = max(maximum, row.startMs)
                tracks[index].prefixMaxStartMs.append(maximum)
            }
        }
        guard boundary != .max else {
            if labelsChanged { rebuildDisplays(fromTurn: 0) }
            return labelsChanged
        }
        let firstRowChange = replaceMergedTail(from: boundary)
        guard let firstRowChange else {
            if labelsChanged { rebuildDisplays(fromTurn: 0) }
            return labelsChanged
        }
        reproject(changedRow: firstRowChange)
        if labelsChanged { rebuildDisplays(fromTurn: 0) }
        return true
    }

    // MARK: Merge

    private func rebuildAll(_ snapshots: [MeetingLiveCaptureTrack]) {
        labels = MeetingLiveTranscriptTurnDisplay.Labels(tracks: snapshots)
        tracks = snapshots.map { snapshot in
            var maximum = Int64.min
            let offset = snapshot.sessionStartSample
            return TrackState(
                id: snapshot.meetingID, offset: offset,
                version: snapshot.liveTranscriptRowChanges.version,
                rows: snapshot.liveTranscriptRows,
                prefixMaxStartMs: snapshot.liveTranscriptRows.map { maximum = max(maximum, $0.startMs); return maximum },
                ordinals: snapshot.liveSpeakerOrdinals,
                sourceLabel: snapshot.conversationSourceLabel,
                aligned: offset >= 0 && offset <= MeetingMediaTimeline.maximumSamples
                    && Self.isAligned(snapshot.liveTranscriptRows[...], offset: offset))
        }
        rows = []
        _ = replaceMergedTail(from: .min)
        presentations = []
        checkpoints = []
        turns = []
        turnStartRow = []
        rowTurn = []
        displays = []
        reproject(changedRow: 0)
    }

    /// Matches `MeetingConversationTimeline` common-time validation for non-blank rows.
    private static func isAligned(_ rows: ArraySlice<MeetingLiveTranscriptRow>, offset: Int64) -> Bool {
        rows.allSatisfy { row in
            row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || (row.startMs >= 0 && row.endMs > row.startMs
                    && row.endMs <= (MeetingMediaTimeline.maximumSamples - offset) / samplesPerMillisecond)
        }
    }

    /// Replaces merged rows starting at `boundary` samples with freshly projected
    /// track rows. Returns the first merged index that changed, or nil.
    private func replaceMergedTail(from boundary: Int64) -> Int? {
        var cut = rows.count
        var low = 0
        while low < cut {
            let middle = (low + cut) / 2
            if rows[middle].startSample! < boundary { low = middle + 1 } else { cut = middle }
        }
        var tail = [Row]()
        for track in tracks where track.aligned {
            // Rows sort by onset; every row at or after the boundary is in the tail,
            // including all rows sharing an onset, so onset ranks stay exact.
            let boundaryMs = boundary == .min ? Int64.min
                : Self.ceilDivide(boundary - track.offset, Self.samplesPerMillisecond)
            var candidates = [MeetingLiveTranscriptRow]()
            var index = track.rows.count - 1
            while index >= 0, track.prefixMaxStartMs[index] >= boundaryMs {
                if track.rows[index].startMs >= boundaryMs { candidates.append(track.rows[index]) }
                index -= 1
            }
            candidates.sort { ($0.startMs, $0.id) < ($1.startMs, $1.id) }
            var rank = 0
            for (position, row) in candidates.enumerated() {
                rank = position > 0 && candidates[position - 1].startMs == row.startMs ? rank + 1 : 0
                guard !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                tail.append(Row(
                    id: Row.ID(trackID: track.id, localID: "\(row.startMs)#\(rank)"),
                    localStartMs: row.startMs, localEndMs: row.endMs,
                    startSample: track.offset + row.startMs * Self.samplesPerMillisecond,
                    endSample: track.offset + row.endMs * Self.samplesPerMillisecond,
                    text: row.text, speakerIDs: row.speakerIDs,
                    evidenceSpeakerIDs: row.evidenceSpeakerIDs))
            }
        }
        tail.sort {
            if $0.startSample != $1.startSample { return $0.startSample! < $1.startSample! }
            if $0.endSample != $1.endSample { return $0.endSample! < $1.endSample! }
            if $0.id.trackID != $1.id.trackID { return $0.id.trackID < $1.id.trackID }
            return $0.id.localID < $1.id.localID
        }
        var firstChange: Int?
        for (offset, row) in tail.enumerated() where cut + offset >= rows.count || rows[cut + offset] != row {
            firstChange = cut + offset
            break
        }
        if firstChange == nil, cut + tail.count != rows.count { firstChange = cut + tail.count }
        if let firstChange {
            rows.removeSubrange(firstChange...)
            rows.append(contentsOf: tail[(firstChange - cut)...])
        }
        return firstChange
    }

    private static func ceilDivide(_ value: Int64, _ divisor: Int64) -> Int64 {
        let quotient = value / divisor
        return value % divisor > 0 ? quotient + 1 : quotient
    }

    // MARK: Presentation and turns

    private func reproject(changedRow: Int) {
        let start = MeetingSpeakerContinuity.resumeIndex(rows, changed: changedRow, checkpoints: checkpoints)
        lastProjectedRowCount = rows.count - start
        // Only rows before the merged change can keep their presentation; copy
        // just that window to find where presentations really start to differ.
        let unchangedEnd = min(changedRow, presentations.count)
        let previous = start < unchangedEnd ? Array(presentations[start..<unchangedEnd]) : []
        MeetingSpeakerContinuity.project(rows, from: start, presentations: &presentations, checkpoints: &checkpoints)
        var firstChange = min(changedRow, rows.count)
        for (offset, presentation) in previous.enumerated() where presentation != presentations[start + offset] {
            firstChange = start + offset
            break
        }
        // Regroup from the turn holding the row before the first change: a changed
        // row may now continue that turn instead of starting its own. That turn's
        // first row keeps its presentation and predecessor, so it still starts a turn.
        let anchorRow = max(0, firstChange - 1)
        let turnIndex = anchorRow < rowTurn.count ? rowTurn[anchorRow] : turns.count
        let firstRow = turnIndex < turnStartRow.count ? turnStartRow[turnIndex] : rowTurn.count
        turns.removeSubrange(turnIndex...)
        turnStartRow.removeSubrange(turnIndex...)
        rowTurn.removeSubrange(min(firstRow, rowTurn.count)...)
        for index in firstRow..<rows.count {
            let row = rows[index]
            let presentation = presentations[index]
            let canAppend = index > firstRow && turns.last.map {
                $0.rows[0].id.trackID == row.id.trackID && $0.rows.count < 32
            } == true
            if presentation.startsTurn || !canAppend {
                turns.append(MeetingConversationTimeline.Turn(rows: [row], presentation: presentation))
                turnStartRow.append(index)
            } else {
                let last = turns.count - 1
                let existing = turns[last].presentation
                turns[last].presentation = Presentation(
                    speakerIDs: existing.speakerIDs,
                    isInherited: existing.isInherited && presentation.isInherited,
                    startsTurn: true, kind: existing.kind)
                turns[last].rows.append(row)
            }
            rowTurn.append(turns.count - 1)
        }
        rebuildDisplays(fromTurn: turnIndex)
    }

    private func rebuildDisplays(fromTurn turnIndex: Int) {
        let start = min(turnIndex, displays.count)
        displays.removeSubrange(start...)
        for index in start..<turns.count { displays.append(labels.display(turns, at: index)) }
    }
}
