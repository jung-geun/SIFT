import Foundation

/// Keeps live transcript entries sorted by (start, end, id) and replaces
/// overlapping hypotheses. Updates touch only the overlapped neighbourhood and
/// report the first changed index, so long meetings never rescan old speech.
struct LiveTranscriptReducer {
    private(set) var entries = [LiveTranscriptEntry]()
    /// Running maximum of `endMs` over `entries[0...i]`; bounds overlap searches.
    private var prefixMaxEndMs = [Int64]()

    /// Returns the first index whose entry changed, or nil when nothing changed.
    @discardableResult
    mutating func replace(_ entry: LiveTranscriptEntry) -> Int? {
        let hasText = !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasText else { return nil }
        // Entries are sorted by start, so overlaps lie before the first entry
        // starting at or after this end, and stop once no earlier entry reaches
        // past this start.
        var index = firstIndex(startingAtOrAfter: entry.endMs) - 1
        var overlapping = [Int]()
        while index >= 0, prefixMaxEndMs[index] > entry.startMs {
            if entries[index].endMs > entry.startMs { overlapping.append(index) }
            index -= 1
        }
        if !entry.isFinal, overlapping.contains(where: { entries[$0].isFinal }) { return nil }
        var firstChanged = Int.max
        // `overlapping` is descending, so removals keep earlier indices valid.
        for index in overlapping where entry.isFinal || !entries[index].isFinal {
            entries.remove(at: index)
            firstChanged = index
        }
        let insertion = insertionIndex(for: entry)
        entries.insert(entry, at: insertion)
        firstChanged = min(firstChanged, insertion)
        rebuildPrefixMaxEnd(from: firstChanged)
        return firstChanged
    }

    /// First index whose entry ends after `ms`; `entries.count` when none does.
    func firstIndex(endingAfterMs ms: Int64) -> Int {
        var low = 0
        var high = prefixMaxEndMs.count
        while low < high {
            let middle = (low + high) / 2
            if prefixMaxEndMs[middle] > ms { high = middle } else { low = middle + 1 }
        }
        return low
    }

    mutating func reset() {
        entries = []
        prefixMaxEndMs = []
    }

    private func firstIndex(startingAtOrAfter ms: Int64) -> Int {
        var low = 0
        var high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].startMs < ms { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private func insertionIndex(for entry: LiveTranscriptEntry) -> Int {
        var low = 0
        var high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if Self.precedes(entries[middle], entry) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private mutating func rebuildPrefixMaxEnd(from start: Int) {
        prefixMaxEndMs.removeSubrange(min(start, prefixMaxEndMs.count)...)
        var maximum = start > 0 ? prefixMaxEndMs[start - 1] : Int64.min
        for index in start..<entries.count {
            maximum = max(maximum, entries[index].endMs)
            prefixMaxEndMs.append(maximum)
        }
    }

    static func precedes(_ lhs: LiveTranscriptEntry, _ rhs: LiveTranscriptEntry) -> Bool {
        lhs.startMs == rhs.startMs
            ? (lhs.endMs == rhs.endMs ? lhs.id < rhs.id : lhs.endMs < rhs.endMs)
            : lhs.startMs < rhs.startMs
    }
}
