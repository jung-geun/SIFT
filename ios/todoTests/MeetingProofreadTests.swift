import Foundation
import SwiftData
import Testing
@testable import todo

// MARK: - AI 검수 결과 diff (FM 불필요, 결정론적)
//
// 교정 전(raw) ↔ 교정 후(current) 전사를 비교해 무엇이 바뀌었는지 계산하는
// 순수 로직 검증. 시뮬레이터에서 AFM/MLX 없이 실행 가능.

extension CloudSyncIsolationTests {
    @Suite("MeetingProofread 교정 diff")
    struct MeetingProofreadTests {}
}

extension CloudSyncIsolationTests.MeetingProofreadTests {

    private func seg(_ start: Int64, _ text: String) -> MeetingSegment {
        MeetingSegment(id: "seg-\(start)", startMs: start, endMs: start + 1_000, text: text)
    }

    private func result(_ segments: [MeetingSegment], revision: Int = 0) -> MeetingResult {
        MeetingResult(transcriptRevision: revision, segments: segments)
    }

    @MainActor
    private func persistedMeeting() throws -> (ModelContext, MeetingRecord) {
        let configuration = ModelConfiguration(
            schema: AppDataContainer.meetingSchema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: AppDataContainer.meetingSchema, configurations: configuration)
        let context = ModelContext(container)
        let record = MeetingRecord(meetingID: UUID().uuidString.lowercased(), languageTag: "en-US")
        try record.replaceTranscriptionBase(result([seg(0, "Original words")], revision: 2), status: .ready)
        context.insert(record)
        try context.save()
        return (context, record)
    }
    @Test("cloud protection retains each independently processing source and its parent")
    @MainActor
    func cloudProtectionNestsWithoutReleasingOtherSources() {
        let parent = UUID().uuidString
        let microphone = UUID().uuidString
        let application = UUID().uuidString
        let first = MeetingCloudSyncProtection.begin(meetingIDs: [parent, microphone])
        let second = MeetingCloudSyncProtection.begin(meetingIDs: [parent, application])
        #expect(MeetingCaptureCoordinator.cloudSyncProtectedMeetingIDs().isSuperset(of: [parent, microphone, application]))
        MeetingCloudSyncProtection.end(first)
        #expect(!MeetingCaptureCoordinator.cloudSyncProtectedMeetingIDs().contains(microphone))
        #expect(MeetingCaptureCoordinator.cloudSyncProtectedMeetingIDs().isSuperset(of: [parent, application]))
        MeetingCloudSyncProtection.end(second)
        #expect(MeetingCaptureCoordinator.cloudSyncProtectedMeetingIDs().isDisjoint(with: [parent, microphone, application]))
    }

    @Test("file authorization cannot revive after a transient meeting mutation")
    func cloudFileAuthorizationFencesOwnershipTransitions() {
        let fence = MeetingCloudSyncFence()
        let id = UUID().uuidString
        let unrelated = UUID().uuidString
        let unrelatedBefore = fence.authorization(for: unrelated)
        let before = fence.authorization(for: id)
        #expect(before())
        fence.update(protectedIDs: [id], unscoped: false)
        #expect(!before())
        #expect(unrelatedBefore())
        #expect(!fence.authorization(for: id)())
        #expect(fence.authorization(for: unrelated)())
        let during = fence.authorization(for: unrelated)
        fence.update(protectedIDs: [], unscoped: false)
        #expect(!before())
        #expect(during())
        #expect(unrelatedBefore())
        #expect(fence.authorization(for: id)())
    }

    @Test("actor-discovered namespaces remain independent and fence transient ownership")
    func cloudNamespaceAuthorizationScopesDiscoveredIDs() {
        let fence = MeetingCloudSyncFence()
        let authorize = fence.namespaceAuthorization()
        // This ID is discovered only after the authorization snapshot, as with
        // a remote-only audio namespace encountered inside CloudFileStore.
        let remoteOnly = UUID().uuidString
        let unrelated = UUID().uuidString
        #expect(authorize(remoteOnly))
        fence.update(protectedIDs: [unrelated], unscoped: false)
        #expect(authorize(remoteOnly))
        #expect(!authorize(unrelated))
        let during = fence.namespaceAuthorization()
        fence.update(protectedIDs: [], unscoped: false)
        #expect(authorize(remoteOnly))
        #expect(during(remoteOnly))
        #expect(!authorize(unrelated))
        #expect(!during(unrelated))

        fence.update(protectedIDs: [remoteOnly], unscoped: false)
        #expect(!authorize(remoteOnly))
        fence.update(protectedIDs: [], unscoped: false)
        #expect(!authorize(remoteOnly))
        #expect(fence.namespaceAuthorization()(remoteOnly))

        let fresh = fence.namespaceAuthorization()
        fence.update(protectedIDs: [], unscoped: true)
        #expect(!fresh(UUID().uuidString))
        fence.update(protectedIDs: [], unscoped: false)
        #expect(!fresh(UUID().uuidString))
    }

    @Test("postprocessing ownership does not masquerade as active recording")
    @MainActor
    func processingScopeDoesNotSetCaptureFlag() {
        let id = UUID().uuidString
        let captureWasActive = MeetingCaptureCoordinator.hasActiveCaptureForCloudSync
        let token = MeetingCloudSyncProtection.begin(meetingIDs: [id])
        #expect(MeetingCaptureCoordinator.cloudSyncProtectedMeetingIDs().contains(id))
        #expect(MeetingCaptureCoordinator.hasActiveMeetingWorkForCloudSync)
        #expect(MeetingCaptureCoordinator.hasActiveCaptureForCloudSync == captureWasActive)
        MeetingCloudSyncProtection.end(token)
    }

    @Test("unknown processing ownership holds the whole meeting family")
    @MainActor
    func unscopedCloudWorkNeverAuthorizesAMeetingWrite() {
        let id = UUID().uuidString
        let fence = MeetingCloudSyncFence()
        let before = fence.authorization(for: id)
        #expect(before())
        fence.update(protectedIDs: [], unscoped: true)
        fence.update(protectedIDs: [], unscoped: false)
        #expect(!before())
        #expect(fence.authorization(for: id)())
        let token = MeetingCloudSyncProtection.begin(meetingIDs: [])
        #expect(MeetingCaptureCoordinator.hasUnscopedCaptureForCloudSync)
        #expect(!MeetingCaptureCoordinator.captureCloudSyncAuthorization(for: UUID().uuidString)())
        #expect(!MeetingCaptureCoordinator.captureCloudSyncAuthorization()())
        MeetingCloudSyncProtection.end(token)
    }

    @Test("a suspended summary protects its source and parent until failure exits")
    @MainActor
    func suspendedProcessingReleasesCloudProtectionOnFailure() async throws {
        let (context, record) = try persistedMeeting()
        let id = record.meetingID
        let parent = UUID().uuidString
        record.parentMeetingID = parent
        try context.save()
        let original = record.persistenceSnapshot()
        let gate = SuspendedProofreadEngine()
        let dependencies = MeetingPostProcessor.Dependencies(
            snapshot: { .empty },
            refine: { _, input, _, _, _, _ in .skipped(.disabled, result: input) },
            analyze: { _, _, _, _, _, _, _, _ in
                await gate.pause()
                throw ProofreadTestError.saveFailed
            },
            save: { try $0.save() },
            learnCorrections: { _, _ in }
        )
        let processing = Task {
            try await MeetingPostProcessor.refineAndAnalyze(
                record: record, context: context, allowRefine: false, allowModelLoad: false,
                dependencies: dependencies)
        }
        await gate.waitUntilPaused()
        #expect(MeetingCaptureCoordinator.cloudSyncProtectedMeetingIDs().isSuperset(of: [id, parent]))
        #expect(!MeetingCaptureCoordinator.captureCloudSyncAuthorization(for: id)())
        await gate.resume()
        await #expect(throws: ProofreadTestError.saveFailed) { try await processing.value }
        #expect(record.persistenceSnapshot() == original)
        #expect(MeetingCaptureCoordinator.cloudSyncProtectedMeetingIDs().isDisjoint(with: [id, parent]))
    }


    @Test("바뀐 구간만 교정 목록에 포함")
    func onlyChangedSegments() {
        let raw = result([seg(0, "쿠버네이트 배포"), seg(1_000, "회의를 시작합니다")])
        let current = result([seg(0, "쿠버네티스 배포"), seg(1_000, "회의를 시작합니다")], revision: 1)
        let corrections = MeetingProofread.corrections(raw: raw, current: current)
        #expect(corrections.count == 1)
        #expect(corrections.first?.before == "쿠버네이트 배포")
        #expect(corrections.first?.after == "쿠버네티스 배포")
    }

    @Test("변경 없으면 빈 목록")
    func noChanges() {
        let raw = result([seg(0, "동일한 문장")])
        let current = result([seg(0, "동일한 문장")], revision: 1)
        #expect(MeetingProofread.corrections(raw: raw, current: current).isEmpty)
    }

    @Test("공백 정규화만 바뀌면 교정 표시를 만들지 않음")
    func whitespaceOnlyChangesAreNotCorrections() {
        let raw = result([seg(0, "같은   문장")])
        let current = result([seg(0, "같은 문장")], revision: 1)

        #expect(MeetingProofread.corrections(raw: raw, current: current).isEmpty)
        #expect(
            MeetingProofread.inlinePresentation(
                raw: raw,
                current: current,
                engineLabel: MeetingRefinementEngine.Source.appleIntelligence.rawValue,
                language: .korean
            ) == .unchanged(engineLabel: "Apple Intelligence 온디바이스")
        )
    }

    @Test("타임스탬프로 매칭 — 순서 뒤섞여도 정확")
    func matchesByTimestamp() {
        let raw = result([seg(0, "첫 구간"), seg(2_000, "둘째 구간 원본")])
        let current = result([seg(2_000, "둘째 구간 교정"), seg(0, "첫 구간")], revision: 1)
        let corrections = MeetingProofread.corrections(raw: raw, current: current)
        #expect(corrections.count == 1)
        #expect(corrections.first?.startMs == 2_000)
        #expect(corrections.first?.after == "둘째 구간 교정")
    }

    @Test("타임스탬프가 새로 생긴 구간(수동 분할)은 제외")
    func ignoresUnmatchedTimestamps() {
        let raw = result([seg(0, "원본 구간")])
        // 사용자가 분할해 500ms 지점의 새 구간 — raw에 없으므로 diff 대상 아님.
        let current = result([seg(0, "원본 구간"), seg(500, "분할된 새 구간")], revision: 1)
        #expect(MeetingProofread.corrections(raw: raw, current: current).isEmpty)
    }

    @Test("단어 단위 diff — 교체된 단어만 removed/added")
    func wordLevelDiff() {
        let tokens = MeetingProofread.diffTokens(before: "다음 쿠버네이트 배포를 논의", after: "다음 쿠버네티스 배포를 논의")
        // 같은 단어는 same, 바뀐 단어만 removed/added.
        #expect(tokens.contains(.removed("쿠버네이트")))
        #expect(tokens.contains(.added("쿠버네티스")))
        #expect(tokens.contains(.same("다음")))
        #expect(tokens.contains(.same("배포를")))
        #expect(tokens.contains(.same("논의")))
    }

    @Test("단어 삽입 diff — added만, removed 없음")
    func insertionDiff() {
        let tokens = MeetingProofread.diffTokens(before: "견적서를 보냅니다", after: "다음 주에 견적서를 보냅니다")
        #expect(tokens.contains(.added("다음")))
        #expect(tokens.contains(.added("주에")))
        #expect(!tokens.contains(where: { if case .removed = $0 { return true }; return false }))
    }
    @Test("inline presentation respects provenance and revisions")
    func inlinePresentationStates() throws {
        let raw = result([seg(0, "원문")])
        #expect(MeetingProofread.inlinePresentation(raw: nil, current: raw, engineLabel: MeetingRefinementEngine.Source.appleIntelligence.rawValue, language: .korean) == .hidden)
        #expect(MeetingProofread.inlinePresentation(raw: raw, current: raw, engineLabel: "", language: .korean) == .hidden)
        #expect(
            MeetingProofread.inlinePresentation(raw: raw, current: raw, engineLabel: MeetingRefinementEngine.Source.appleIntelligence.rawValue, language: .korean) ==
            .unchanged(engineLabel: "Apple Intelligence 온디바이스")
        )

        var correctedInput = raw.segments
        correctedInput[0].text = "교정문"
        let corrected = try MeetingRevisionEditor.editSegments(
            meetingID: "123e4567-e89b-12d3-a456-426614174000",
            in: raw,
            segments: correctedInput
        )
        let changed = MeetingProofread.inlinePresentation(
            raw: raw,
            current: corrected,
            engineLabel: MeetingRefinementEngine.Source.appleIntelligence.rawValue,
            language: .korean
        )
        guard case .changed("Apple Intelligence 온디바이스", let corrections) = changed else {
            Issue.record("Expected changed inline presentation")
            return
        }
        #expect(corrections[corrected.segments[0].id]?.before == "원문")
        #expect(corrections[corrected.segments[0].id]?.after == "교정문")

        var manuallyEdited = corrected
        manuallyEdited.transcriptRevision += 1
        #expect(
            MeetingProofread.inlinePresentation(
                raw: raw,
                current: manuallyEdited,
                engineLabel: MeetingRefinementEngine.Source.appleIntelligence.rawValue,
                language: .korean
            ) == .hidden
        )
    }

    @Test("stable lineage survives equal timing, order flips, and equal corrected text")
    func stableLineageMatching() throws {
        let raw = try result([
            MeetingSegment(id: "raw-a", startMs: 0, endMs: 1_000, text: "첫 원문"),
            MeetingSegment(id: "raw-z", startMs: 0, endMs: 1_000, text: "둘째 원문")
        ]).validated()
        var correctedInput = raw.segments
        correctedInput[0].text = "같은 교정문"
        correctedInput[1].text = "같은 교정문"
        let corrected = try MeetingRevisionEditor.editSegments(
            meetingID: "123e4567-e89b-12d3-a456-426614174000",
            in: raw,
            segments: correctedInput
        )

        #expect(Set(corrected.segments.map(\.id)).count == 2)
        #expect(Set(corrected.segments.compactMap(\.lineageID)) == ["raw-a", "raw-z"])
        guard case .changed(_, let corrections) = MeetingProofread.inlinePresentation(
            raw: raw,
            current: corrected,
            engineLabel: MeetingRefinementEngine.Source.appleIntelligence.rawValue,
            language: .korean
        ) else {
            Issue.record("Expected two lineage-backed corrections")
            return
        }
        #expect(corrections.count == 2)
        for segment in corrected.segments {
            #expect(corrections[segment.id]?.before == (segment.lineageID == "raw-a" ? "첫 원문" : "둘째 원문"))
            #expect(corrections[segment.id]?.after == "같은 교정문")
        }
    }

    @Test("legacy timing fallback hides ambiguous duplicate ranges")
    func legacyTimingFallback() {
        let uniqueRaw = result([
            MeetingSegment(id: "raw", startMs: 10, endMs: 20, text: "원문")
        ])
        let uniqueCurrent = result([
            MeetingSegment(id: "current", startMs: 10, endMs: 20, text: "교정")
        ], revision: 1)
        guard case .changed = MeetingProofread.inlinePresentation(
            raw: uniqueRaw,
            current: uniqueCurrent,
            engineLabel: MeetingRefinementEngine.Source.appleIntelligence.rawValue,
            language: .korean
        ) else {
            Issue.record("Expected safe unique-timing fallback")
            return
        }

        let ambiguousRaw = result([
            MeetingSegment(id: "raw-a", startMs: 10, endMs: 20, text: "원문 A"),
            MeetingSegment(id: "raw-b", startMs: 10, endMs: 20, text: "원문 B")
        ])
        let ambiguousCurrent = result([
            MeetingSegment(id: "current-a", startMs: 10, endMs: 20, text: "교정 A"),
            MeetingSegment(id: "current-b", startMs: 10, endMs: 20, text: "교정 B")
        ], revision: 1)
        #expect(
            MeetingProofread.inlinePresentation(
                raw: ambiguousRaw,
                current: ambiguousCurrent,
                engineLabel: MeetingRefinementEngine.Source.appleIntelligence.rawValue,
                language: .korean
            ) == .hidden
        )
    }

    @Test("record committer restores every persisted meeting field")
    @MainActor
    func recordCommitRollback() throws {
        let base = result([seg(0, "원문")])
        let record = MeetingRecord(
            meetingID: "123e4567-e89b-12d3-a456-426614174000",
            languageTag: "ko-KR",
            timezoneIdentifier: "UTC"
        )
        try record.replaceTranscriptionBase(base, status: .ready)
        record.refinementEngineLabel = MeetingRefinementEngine.Source.appleIntelligence.rawValue
        let before = record.persistenceSnapshot()

        #expect(throws: ProofreadTestError.saveFailed) {
            try MeetingRecordCommitter.persist(
                record: record,
                save: { throw ProofreadTestError.saveFailed },
                mutate: {
                    var changed = base
                    changed.summary = "저장되면 안 됨"
                    try record.update(result: changed, status: .transcriptFinalizationFailed)
                    record.refinementEngineLabel = ""
                }
            )
        }
        #expect(record.persistenceSnapshot() == before)
    }

    @Test("failed refinement commit analyzes and saves the raw base")
    @MainActor
    func failedRefinementCommitUsesRawBase() async throws {
        let meetingID = "123e4567-e89b-12d3-a456-426614174000"
        let base = result([MeetingSegment(id: "raw", startMs: 0, endMs: 1_000, text: "원문")])
        var correctedInput = base.segments
        correctedInput[0].text = "교정문"
        let corrected = try MeetingRevisionEditor.editSegments(
            meetingID: meetingID,
            in: base,
            segments: correctedInput
        )
        let configuration = ModelConfiguration(
            schema: AppDataContainer.meetingSchema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: AppDataContainer.meetingSchema, configurations: configuration)
        let context = ModelContext(container)
        let record = MeetingRecord(meetingID: meetingID, languageTag: "ko-KR", timezoneIdentifier: "UTC")
        try record.replaceTranscriptionBase(base, status: .ready)
        context.insert(record)
        try context.save()

        var saveCount = 0
        var learnedCount = 0
        var analyzedText = ""
        let dependencies = MeetingPostProcessor.Dependencies(
            snapshot: { .empty },
            refine: { _, _, _, _, _, _ in
                .applied(
                    result: corrected,
                    changed: true,
                    source: .appleIntelligence,
                    correctionPairs: [(from: "원문", to: "교정문")],
                    providerRan: true
                )
            },
            analyze: { _, input, _, _, _, _, _, _ in
                analyzedText = input.segments.first?.text ?? ""
                var analyzed = input
                analyzed.summary = "원문 요약"
                return MeetingAnalysisEngine.Outcome(
                    result: analyzed,
                    engineLabel: "테스트",
                    usedOnDeviceLLM: false
                )
            },
            save: { target in
                saveCount += 1
                if saveCount == 1 { throw ProofreadTestError.saveFailed }
                try target.save()
            },
            learnCorrections: { _, pairs in learnedCount += pairs.count }
        )
        let reporter = MeetingProcessingReporter()

        let outcome = try await MeetingPostProcessor.refineAndAnalyze(
            record: record,
            context: context,
            allowRefine: true,
            allowModelLoad: false,
            reporter: reporter,
            dependencies: dependencies
        )

        #expect(!outcome.refined)
        #expect(analyzedText == "원문")
        #expect(record.result?.segments.first?.text == "원문")
        #expect(record.result?.summary == "원문 요약")
        #expect(record.refinementEngineLabel.isEmpty)
        #expect(learnedCount == 0)
        guard case .completed(let proofread, _) = reporter.phase else {
            Issue.record("Expected completed processing state")
            return
        }
        #expect(MeetingProcessingStatusView.compactCompletionText(for: proofread, language: .korean) == "AI 검수 실패 · 원문으로 요약 완료")
    }

    @Test("successful refinement commit learns once and final-save failure rolls back")
    @MainActor
    func successfulRefinementAndFinalRollback() async throws {
        let meetingID = "123e4567-e89b-12d3-a456-426614174000"
        let base = result([MeetingSegment(id: "raw", startMs: 0, endMs: 1_000, text: "원문")])
        var correctedInput = base.segments
        correctedInput[0].text = "교정문"
        let corrected = try MeetingRevisionEditor.editSegments(
            meetingID: meetingID,
            in: base,
            segments: correctedInput
        )
        let configuration = ModelConfiguration(
            schema: AppDataContainer.meetingSchema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: AppDataContainer.meetingSchema, configurations: configuration)
        let context = ModelContext(container)
        let record = MeetingRecord(meetingID: meetingID, languageTag: "ko-KR", timezoneIdentifier: "UTC")
        try record.replaceTranscriptionBase(base, status: .ready)
        context.insert(record)
        try context.save()

        var saveCount = 0
        var learnedCount = 0
        let dependencies = MeetingPostProcessor.Dependencies(
            snapshot: { .empty },
            refine: { _, _, _, _, _, _ in
                .applied(
                    result: corrected,
                    changed: true,
                    source: .appleIntelligence,
                    correctionPairs: [(from: "원문", to: "교정문")],
                    providerRan: true
                )
            },
            analyze: { _, input, _, _, _, _, _, _ in
                var analyzed = input
                analyzed.summary = "저장 실패 요약"
                return MeetingAnalysisEngine.Outcome(
                    result: analyzed,
                    engineLabel: "테스트",
                    usedOnDeviceLLM: false
                )
            },
            save: { target in
                saveCount += 1
                if saveCount == 2 { throw ProofreadTestError.saveFailed }
                try target.save()
            },
            learnCorrections: { _, pairs in learnedCount += pairs.count }
        )

        await #expect(throws: ProofreadTestError.saveFailed) {
            _ = try await MeetingPostProcessor.refineAndAnalyze(
                record: record,
                context: context,
                allowRefine: true,
                allowModelLoad: false,
                dependencies: dependencies
            )
        }
        #expect(record.result?.segments.first?.text == "교정문")
        #expect(record.result?.summary.isEmpty == true)
        #expect(record.refinementEngineLabel == MeetingRefinementEngine.Source.appleIntelligence.rawValue)
        #expect(learnedCount == 1)
    }

    @Test("processing reporter never reports completed when the final save fails")
    @MainActor
    func reporterStaysHonestOnFinalSaveFailure() async throws {
        let meetingID = "223e4567-e89b-12d3-a456-426614174001"
        let base = MeetingResult(segments: [seg(0, "원문")])
        let configuration = ModelConfiguration(
            schema: AppDataContainer.meetingSchema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: AppDataContainer.meetingSchema, configurations: configuration)
        let context = ModelContext(container)
        let record = MeetingRecord(meetingID: meetingID, languageTag: "ko-KR", timezoneIdentifier: "UTC")
        try record.replaceTranscriptionBase(base, status: .ready)
        context.insert(record)
        try context.save()

        let dependencies = MeetingPostProcessor.Dependencies(
            snapshot: { .empty },
            refine: { _, _, _, _, _, _ in .skipped(.disabled) },
            analyze: { _, input, _, _, _, _, _, _ in
                MeetingAnalysisEngine.Outcome(result: input, engineLabel: "테스트", usedOnDeviceLLM: false)
            },
            save: { _ in throw ProofreadTestError.saveFailed },
            learnCorrections: { _, _ in }
        )
        let reporter = MeetingProcessingReporter()

        await #expect(throws: ProofreadTestError.saveFailed) {
            _ = try await MeetingPostProcessor.refineAndAnalyze(
                record: record,
                context: context,
                allowRefine: false,
                allowModelLoad: false,
                reporter: reporter,
                dependencies: dependencies
            )
        }
        #expect(reporter.phase == .idle)
    }
    @Test("non-UI source and selected summary languages reach dependencies", arguments: ["bn-BD", "ar-SA"])
    @MainActor
    func meetingLanguagePropagation(sourceLanguageTag: String) async throws {
        let selections = ["", "pt-BR"]
        for savedSummaryLanguageTag in selections {
            let meetingID = "123e4567-e89b-12d3-a456-426614174000"
            let text = sourceLanguageTag == "bn-BD" ? "আমরা প্রতিবেদন পাঠাব।" : "سنرسل التقرير."
            let base = result([MeetingSegment(id: "raw", startMs: 0, endMs: 1_000, text: text)])
            let configuration = ModelConfiguration(
                schema: AppDataContainer.meetingSchema,
                isStoredInMemoryOnly: true,
                cloudKitDatabase: .none
            )
            let container = try ModelContainer(for: AppDataContainer.meetingSchema, configurations: configuration)
            let context = ModelContext(container)
            let record = MeetingRecord(meetingID: meetingID, languageTag: sourceLanguageTag, timezoneIdentifier: "UTC")
            try record.replaceTranscriptionBase(base, status: .ready)
            record.summaryLanguageTag = savedSummaryLanguageTag
            context.insert(record)
            try context.save()

            var refinementLanguageTag: String?
            var analysisSourceTag: String?
            var analysisOutputTag: String?
            let dependencies = MeetingPostProcessor.Dependencies(
                snapshot: { .empty },
                refine: { _, input, _, sourceTag, uiLanguage, _ in
                    refinementLanguageTag = sourceTag
                    #expect(uiLanguage == .current)
                    #expect(input.segments == base.segments)
                    return .skipped(.unavailable)
                },
                analyze: { _, input, _, sourceTag, outputTag, uiLanguage, _, _ in
                    analysisSourceTag = sourceTag
                    analysisOutputTag = outputTag
                    #expect(uiLanguage == .current)
                    return MeetingAnalysisEngine.Outcome(result: input, engineLabel: "Test", usedOnDeviceLLM: false)
                },
                save: { try $0.save() },
                learnCorrections: { _, _ in }
            )

            _ = try await MeetingPostProcessor.refineAndAnalyze(
                record: record, context: context, allowRefine: true, allowModelLoad: false,
                dependencies: dependencies
            )
            #expect(refinementLanguageTag == sourceLanguageTag)
            #expect(analysisSourceTag == sourceLanguageTag)
            #expect(analysisOutputTag == (savedSummaryLanguageTag.isEmpty ? sourceLanguageTag : savedSummaryLanguageTag))
            #expect(record.summaryLanguageTag == savedSummaryLanguageTag)
            #expect(record.result?.segments == base.segments)
            #expect(record.summaryKindRaw == MeetingAnalysisEngine.SummaryKind.sourceExcerpts.rawValue)
            #expect(record.summaryResultLanguageTag == sourceLanguageTag)
            #expect(record.summaryFallbackReasonRaw == RuleFallbackReason.noProviderOptIn.rawValue)
        }
    }

    @Test("base replacement resets provenance while summary updates preserve it")
    @MainActor
    func baseAndSummaryProvenance() throws {
        let record = MeetingRecord(
            meetingID: "123e4567-e89b-12d3-a456-426614174000",
            languageTag: "ko-KR",
            timezoneIdentifier: "UTC"
        )
        let old = result([seg(0, "이전")])
        try record.replaceTranscriptionBase(old, status: .ready)
        record.refinementEngineLabel = "stale"

        let replacement = result([seg(0, "새 원문")], revision: 3)
        try record.replaceTranscriptionBase(replacement, status: .transcriptFinalizationFailed)
        #expect(record.result == replacement)
        #expect(record.rawResult == replacement)
        #expect(record.status == .transcriptFinalizationFailed)
        #expect(record.refinementEngineLabel.isEmpty)

        record.refinementEngineLabel = MeetingRefinementEngine.Source.appleIntelligence.rawValue
        var summaryOnly = replacement
        summaryOnly.summary = "새 요약"
        try MeetingRecordCommitter.persist(
            record: record,
            save: {},
            mutate: {
                try record.update(
                    result: summaryOnly,
                    status: .transcriptFinalizationFailed
                )
            }
        )
        #expect(record.result?.summary == "새 요약")
        #expect(record.refinementEngineLabel == MeetingRefinementEngine.Source.appleIntelligence.rawValue)
        #expect(record.status == .transcriptFinalizationFailed)
    }

    @Test("refinement cancellation propagates without analysis")
    @MainActor
    func refinementCancellationPropagates() async throws {
        let meetingID = "123e4567-e89b-12d3-a456-426614174000"
        let base = result([MeetingSegment(id: "raw", startMs: 0, endMs: 1_000, text: "원문")])
        let configuration = ModelConfiguration(
            schema: AppDataContainer.meetingSchema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: AppDataContainer.meetingSchema, configurations: configuration)
        let context = ModelContext(container)
        let record = MeetingRecord(meetingID: meetingID, languageTag: "ko-KR", timezoneIdentifier: "UTC")
        try record.replaceTranscriptionBase(base, status: .ready)
        context.insert(record)
        try context.save()
        var analysisCalled = false
        let dependencies = MeetingPostProcessor.Dependencies(
            snapshot: { .empty },
            refine: { _, _, _, _, _, _ in throw CancellationError() },
            analyze: { _, input, _, _, _, _, _, _ in
                analysisCalled = true
                return MeetingAnalysisEngine.Outcome(result: input, engineLabel: "test", usedOnDeviceLLM: false)
            },
            save: { try $0.save() },
            learnCorrections: { _, _ in }
        )

        await #expect(throws: CancellationError.self) {
            _ = try await MeetingPostProcessor.refineAndAnalyze(
                record: record,
                context: context,
                allowRefine: true,
                allowModelLoad: false,
                dependencies: dependencies
            )
        }
        #expect(!analysisCalled)
        #expect(record.refinementFallbackReasonRaw == nil)
    }
    @Test("an older refinement cannot replace a user-edited transcript or start analysis")
    @MainActor
    func refinementEditWins() async throws {
        let (context, record) = try persistedMeeting()
        let gate = SuspendedProofreadEngine()
        var analyzed = false
        let dependencies = MeetingPostProcessor.Dependencies(
            snapshot: { .empty },
            refine: { _, input, _, _, _, _ in
                await gate.pause()
                var corrected = input
                corrected.segments[0].text = "Automated correction"
                corrected.transcriptRevision += 1
                return .applied(result: corrected, changed: true, source: .appleIntelligence,
                                correctionPairs: [], providerRan: true)
            },
            analyze: { _, input, _, _, _, _, _, _ in
                analyzed = true
                return MeetingAnalysisEngine.Outcome(result: input, engineLabel: "test", usedOnDeviceLLM: false)
            },
            save: { try $0.save() },
            learnCorrections: { _, _ in }
        )
        let run = Task {
            try await MeetingPostProcessor.refineAndAnalyze(
                record: record, context: context, allowRefine: true, allowModelLoad: false,
                dependencies: dependencies
            )
        }
        await gate.waitUntilPaused()
        let revised = try MeetingTranscriptEditor.editText(
            result: try #require(record.result), meetingID: record.meetingID,
            segmentID: "seg-0", text: "My own correction"
        )
        try record.update(result: revised)
        try context.save()
        let edited = record.persistenceSnapshot()
        await gate.resume()
        await #expect(throws: MeetingPostProcessor.Failure.superseded) { try await run.value }
        #expect(record.persistenceSnapshot() == edited)
        #expect(!analyzed)
    }

    @Test("analysis cannot overwrite a same-revision user review")
    @MainActor
    func analysisReviewWins() async throws {
        let (context, record) = try persistedMeeting()
        let gate = SuspendedProofreadEngine()
        let dependencies = MeetingPostProcessor.Dependencies(
            snapshot: { .empty },
            refine: { _, _, _, _, _, _ in .skipped(.disabled) },
            analyze: { _, input, _, _, _, _, _, _ in
                await gate.pause()
                var analyzed = input
                analyzed.summary = "Outdated automated summary"
                return MeetingAnalysisEngine.Outcome(result: analyzed, engineLabel: "test", usedOnDeviceLLM: false)
            },
            save: { try $0.save() },
            learnCorrections: { _, _ in }
        )
        let run = Task {
            try await MeetingPostProcessor.refineAndAnalyze(
                record: record, context: context, allowRefine: false, allowModelLoad: false,
                dependencies: dependencies
            )
        }
        await gate.waitUntilPaused()
        var reviewed = try #require(record.result)
        reviewed.summary = "My reviewed summary"
        try record.update(result: reviewed)
        try context.save()
        let edited = record.persistenceSnapshot()
        await gate.resume()
        await #expect(throws: MeetingPostProcessor.Failure.superseded) { try await run.value }
        #expect(record.persistenceSnapshot() == edited)
    }

    @Test("changing output language during generation keeps the new selection and rejects stale output")
    @MainActor
    func summaryLanguageChangeWins() async throws {
        let (context, record) = try persistedMeeting()
        record.summaryLanguageTag = "pt-BR"
        try context.save()
        let gate = SuspendedProofreadEngine()
        let dependencies = MeetingPostProcessor.Dependencies(
            snapshot: { .empty },
            refine: { _, _, _, _, _, _ in .skipped(.disabled) },
            analyze: { _, input, _, _, summaryTag, _, _, _ in
                #expect(summaryTag == "pt-BR")
                await gate.pause()
                var output = input
                output.summary = "Resumo antigo"
                return MeetingAnalysisEngine.Outcome(result: output, engineLabel: "test", usedOnDeviceLLM: true,
                    engineSource: .qwen, executionPath: .beta(.onDevice))
            },
            save: { try $0.save() },
            learnCorrections: { _, _ in }
        )
        let run = Task {
            try await MeetingPostProcessor.refineAndAnalyze(
                record: record, context: context, allowRefine: false, allowModelLoad: false,
                dependencies: dependencies
            )
        }
        await gate.waitUntilPaused()
        record.summaryLanguageTag = "ar-SA"
        try context.save()
        let selected = record.persistenceSnapshot()
        await gate.resume()
        await #expect(throws: MeetingPostProcessor.Failure.superseded) { try await run.value }
        #expect(record.persistenceSnapshot() == selected)
        #expect(record.summaryLanguageTag == "ar-SA")
    }

    @Test("format and custom instruction edits supersede suspended analysis", arguments: [false, true])
    @MainActor
    func summaryFormatChangeWins(custom: Bool) async throws {
        let (context, record) = try persistedMeeting()
        record.summaryFormat = .interview
        record.summaryCustomInstructions = "Keep exact quotations"
        try context.save()
        let gate = SuspendedProofreadEngine()
        let dependencies = MeetingPostProcessor.Dependencies(
            snapshot: { .empty }, refine: { _, _, _, _, _, _ in .skipped(.disabled) },
            analyze: { _, input, _, _, _, _, format, instructions in
                #expect(format == .interview)
                #expect(instructions == "Keep exact quotations")
                await gate.pause()
                var output = input
                output.summary = "Stale generated output"
                return MeetingAnalysisEngine.Outcome(result: output, engineLabel: "test", usedOnDeviceLLM: true)
            }, save: { try $0.save() }, learnCorrections: { _, _ in })
        let run = Task {
            try await MeetingPostProcessor.refineAndAnalyze(record: record, context: context,
                allowRefine: false, allowModelLoad: false, dependencies: dependencies)
        }
        await gate.waitUntilPaused()
        if custom { record.summaryCustomInstructions = "Use topic headings" }
        else { record.summaryFormat = .clientMeeting }
        try context.save()
        let selection = record.persistenceSnapshot()
        await gate.resume()
        await #expect(throws: MeetingPostProcessor.Failure.superseded) { try await run.value }
        #expect(record.persistenceSnapshot() == selection)
    }

    @Test("explicit regeneration preserves prior notes when provider cannot generate cited minutes")
    @MainActor
    func unavailableRegenerationPreservesNotes() async throws {
        let (context, record) = try persistedMeeting()
        var prior = try #require(record.result)
        prior.summary = "Prior reviewed notes"
        try record.update(result: prior)
        try context.save()
        let snapshot = record.persistenceSnapshot()
        let dependencies = MeetingPostProcessor.Dependencies(
            snapshot: { .empty }, refine: { _, _, _, _, _, _ in .skipped(.disabled) },
            analyze: { _, input, _, _, _, _, _, _ in
                var fallback = input
                fallback.summary = "Source excerpt"
                return MeetingAnalysisEngine.Outcome(result: fallback, engineLabel: "Rules", usedOnDeviceLLM: false)
            }, save: { try $0.save() }, learnCorrections: { _, _ in })
        await #expect(throws: MeetingPostProcessor.Failure.summaryUnavailable) {
            try await MeetingPostProcessor.refineAndAnalyze(record: record, context: context,
                allowRefine: false, allowModelLoad: false, requireGeneratedSummary: true, dependencies: dependencies)
        }
        #expect(record.persistenceSnapshot() == snapshot)
    }

    @Test("automatic processing language canonicalizes evidence without changing preferences")
    @MainActor
    func processingSourceLanguageEvidence() {
        let record = MeetingRecord(languageTag: "fr-FR", automaticLanguageDetection: true, summaryLanguageTag: "ar-SA")
        let cases: [([String], String)] = [
            ([], "und"), ([""], "und"), (["not-a-language"], "und"), (["und"], "und"),
            (["mul"], "und"), (["ko", "invalid"], "und"), (["en", "ko", "invalid"], "und"),
            (["KO", "ko-KR"], "ko"), (["en-US", "en-GB"], "en"), (["jv", "jw"], "jv"),
            (["ko", "en", "ko"], "mul"), (["zh", "yue"], "mul")
        ]
        for (evidence, expected) in cases {
            record.asrDetectedLanguages = evidence
            #expect(record.processingSourceLanguageTag == expected)
            #expect(record.asrDetectedLanguages == evidence)
            #expect(record.languageTag == "fr-FR")
            #expect(record.summaryLanguageTag == "ar-SA")
        }
        record.automaticLanguageDetection = false
        #expect(record.processingSourceLanguageTag == "fr-FR")
    }

    @Test("mode and evidence changes reject suspended proofreading and summary commits",
          arguments: ["mode", "same-language-evidence", "different-language", "mixed-evidence"], [false, true])
    @MainActor
    func processingLanguageChangeWins(change: String, refining: Bool) async throws {
        let (context, record) = try persistedMeeting()
        record.languageTag = "en"
        record.automaticLanguageDetection = true
        record.asrDetectedLanguages = change == "mixed-evidence" ? ["en", "ko"] : ["en"]
        record.summaryLanguageTag = "ar-SA"
        try context.save()
        let original = try #require(record.result)
        let originalRaw = record.rawResultData
        let originalSourceTag = record.processingSourceLanguageTag
        let gate = SuspendedProofreadEngine()
        var analyzed = false
        var learned = false
        var processingSaves = 0
        let reporter = MeetingProcessingReporter()
        let dependencies = MeetingPostProcessor.Dependencies(
            snapshot: { .empty },
            refine: { _, input, _, _, _, _ in
                await gate.pause()
                var corrected = input
                corrected.segments[0].text = "Stale automated correction"
                corrected.transcriptRevision += 1
                return .applied(result: corrected, changed: true, source: .qwen,
                                correctionPairs: [(from: "Original words", to: "Stale automated correction")], providerRan: true)
            },
            analyze: { _, input, _, _, _, _, _, _ in
                analyzed = true
                await gate.pause()
                var output = input
                output.summary = "Stale generated summary"
                return MeetingAnalysisEngine.Outcome(result: output, engineLabel: "test", usedOnDeviceLLM: true,
                    engineSource: .qwen, executionPath: .beta(.onDevice))
            },
            save: { processingSaves += 1; try $0.save() },
            learnCorrections: { _, _ in learned = true }
        )
        let run = Task {
            try await MeetingPostProcessor.refineAndAnalyze(
                record: record, context: context, allowRefine: refining, allowModelLoad: false,
                reporter: reporter, dependencies: dependencies
            )
        }
        await gate.waitUntilPaused()
        switch change {
        case "mode": record.automaticLanguageDetection = false
        case "same-language-evidence": record.asrDetectedLanguages = ["en", "en"]
        case "different-language": record.asrDetectedLanguages = ["ko"]
        default: record.asrDetectedLanguages = ["ko", "en", "ko"]
        }
        if change != "different-language" {
            #expect(record.processingSourceLanguageTag == originalSourceTag)
        }
        try context.save()
        let selected = record.persistenceSnapshot()
        await gate.resume()
        await #expect(throws: MeetingPostProcessor.Failure.superseded) { try await run.value }
        #expect(record.persistenceSnapshot() == selected)
        #expect(record.result == original)
        #expect(record.rawResultData == originalRaw)
        #expect(record.summaryLanguageTag == "ar-SA")
        #expect(record.refinementEngineLabel.isEmpty)
        #expect(record.summaryKindRaw == nil)
        #expect(processingSaves == 0)
        #expect(!learned)
        #expect(analyzed == !refining)
        #expect(reporter.phase == .idle)
        let id = record.meetingID
        let persisted = try #require(ModelContext(context.container).fetch(
            FetchDescriptor<MeetingRecord>(predicate: #Predicate { $0.meetingID == id })
        ).first)
        #expect(persisted.persistenceSnapshot() == selected)
    }

    @Test("deleting a meeting during refinement or analysis never resurrects it")
    @MainActor
    func deletionWins() async throws {
        for refining in [true, false] {
            let (context, record) = try persistedMeeting()
            let id = record.meetingID
            let gate = SuspendedProofreadEngine()
            var analyzed = false
            let dependencies = MeetingPostProcessor.Dependencies(
                snapshot: { .empty },
                refine: { _, input, _, _, _, _ in
                    await gate.pause()
                    return .applied(result: input, changed: false, source: .appleIntelligence,
                                    correctionPairs: [], providerRan: true)
                },
                analyze: { _, input, _, _, _, _, _, _ in
                    analyzed = true
                    if !refining { await gate.pause() }
                    var output = input
                    output.summary = "No longer relevant"
                    return MeetingAnalysisEngine.Outcome(result: output, engineLabel: "test", usedOnDeviceLLM: false)
                },
                save: { try $0.save() },
                learnCorrections: { _, _ in }
            )
            let run = Task {
                try await MeetingPostProcessor.refineAndAnalyze(
                    record: record, context: context, allowRefine: refining, allowModelLoad: false,
                    dependencies: dependencies
                )
            }
            await gate.waitUntilPaused()
            context.delete(record)
            try context.save()
            await gate.resume()
            await #expect(throws: MeetingPostProcessor.Failure.superseded) { try await run.value }
            #expect(try context.fetch(FetchDescriptor<MeetingRecord>(predicate: #Predicate { $0.meetingID == id })).isEmpty)
            #expect(analyzed == !refining)
        }
    }

}

private enum ProofreadTestError: Error {
    case saveFailed
}

private actor SuspendedProofreadEngine {
    private var paused = false
    private var started: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    func pause() async {
        paused = true
        started?.resume()
        started = nil
        await withCheckedContinuation { release = $0 }
    }

    func waitUntilPaused() async {
        if paused { return }
        await withCheckedContinuation { started = $0 }
    }

    func resume() {
        release?.resume()
        release = nil
    }
}
