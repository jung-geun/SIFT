import SwiftUI
import SwiftData

struct MeetingView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.userVocabulary) private var userVocabulary
    @Environment(\.openURL) private var openURL
    @Query(filter: #Predicate<MeetingRecord> { $0.parentMeetingID == nil }, sort: \MeetingRecord.updatedAt, order: .reverse) private var meetings: [MeetingRecord]
    @StateObject private var coordinator = MeetingCaptureCoordinator()
    @ObservedObject private var languagePreferences = MeetingLanguagePreferences.shared
    private let recordingActivity = MeetingRecordingActivityCenter.shared
    @State private var appleLanguages: [MeetingLanguageOption] = []
    @State private var recordingLanguageOptions: [MeetingLanguageOption] = []
    @State private var summaryLanguageOptions: [MeetingLanguageOption] = []
    @State private var recordingLanguages: (source: String, summary: String, automatic: Bool)?
    @ObservedObject private var whisperModel = MeetingWhisperModelController.shared
    @ObservedObject private var localModel = OnDeviceLLMService.shared
    @State private var consentAccepted = false
    @State private var microphoneRequested = true
    @State private var appAudioRequested = false
    @State private var outputAudioRequested: Bool = {
        #if targetEnvironment(macCatalyst)
        true
        #else
        false
        #endif
    }()
    @State private var detectedProcessID: Int32?
    @State private var detectedProcessName: String?
    @State private var sourceChangeInProgress = false
    @State private var showingDisclosure = false
    @State private var currentMeetingID: String?
    @State private var pendingStartID: String?
    @State private var pendingStartTask: Task<Void, Never>?
    @State private var finalizingCaptureID: String?
    @State private var stopTasks: [String: Task<Void, Never>] = [:]
    @State private var showingConsentWithdrawal = false
    @State private var helpTopic: MeetingHelpTopic?
    @StateObject private var processingReporter = MeetingProcessingReporter()
    @State private var processingOfflineTranscription = false
    @State private var diagnosticErrorSnapshot: MeetingDiagnosticErrorSnapshot?
    @State private var showingAudioImport = false
    @State private var importingMeetingID: String?
    @State private var diarizingMeetingID: String?
    @State private var interruptedSpeakerMeetingID: String?
    @State private var speakerPassTask: Task<MeetingDiarizationPostProcessor.Outcome, Error>?
    @State private var isCancellingSpeakers = false
    @ObservedObject private var diarizationActivity = MeetingDiarizationActivity.shared
    @ObservedObject private var speakerPrewarmer = MeetingLiveSpeakerPrewarmer.shared
    @ObservedObject private var speakerModel = MeetingDiarizationModelController.shared
    @ObservedObject private var settings = SettingsStore.shared
    @State private var meetingScreenVisible = false
    @State private var navigationPath: [String] = []
    @State private var pendingDeleteMeetingIDs: [String] = []
    @State private var showingDeleteConfirmation = false
    @State private var isDeletingMeetings = false
    @State private var isExporting = false
    @State private var audioDownload: MeetingAudioDownload?
    @State private var audioDownloadError: String?
    @State private var audioDownloadTask: Task<Void, Never>?
    @State private var audioDownloadRequestID: UUID?


    private var showsSourceControlsBeforeRecording: Bool {
        switch coordinator.status {
        case .recording, .paused, .stopping, .finalizingTranscript, .extractingActions: false
        default: true
        }
    }
    private var automaticDetectionAvailable: Bool {
        settings.meetingAdvancedTranscriptionEnabled && whisperModel.isInstalled
    }
    private var languageTag: String {
        languagePreferences.sourceSelection(options: recordingLanguageOptions)
    }

    private var summaryLanguageTag: String {
        languagePreferences.summarySelection(options: summaryLanguageOptions)
    }

    private var automaticLanguageDetection: Bool { languagePreferences.automaticLanguageDetection }

    private func refreshRecordingLanguageOptions() {
        recordingLanguageOptions = MeetingTranscriptionLanguages.options(apple: appleLanguages,
            whisperAvailable: automaticDetectionAvailable)
    }

    private func refreshSummaryLanguageOptions() {
        summaryLanguageOptions = MeetingSummaryLanguages.available
    }


    var body: some View {
        ScrollViewReader { scrollProxy in
        NavigationStack(path: $navigationPath) {
            List {
                Section {
                    MeetingLanguagePicker(title: MeetingLanguageCopy.sourceTitle,
                        selection: Binding(get: { languageTag }, set: { languagePreferences.selectSource($0) }),
                        options: recordingLanguageOptions, identifier: "meeting.languages.source",
                        automaticLanguageDetection: Binding(get: { automaticLanguageDetection },
                            set: { languagePreferences.selectAutomaticDetection($0) }),
                        automaticDetectionAvailable: automaticDetectionAvailable)
                        .disabled(!showsSourceControlsBeforeRecording || sourceChangeInProgress || finalizingCaptureID != nil)
                    if !summaryLanguageOptions.isEmpty {
                        MeetingLanguagePicker(title: MeetingLanguageCopy.summaryTitle,
                            selection: Binding(get: { summaryLanguageTag }, set: { languagePreferences.selectSummary($0) }),
                            options: summaryLanguageOptions, identifier: "meeting.languages.summary")
                            .disabled(!showsSourceControlsBeforeRecording || sourceChangeInProgress || finalizingCaptureID != nil)
                    }
                } header: {
                    Label(copy("meeting.section.languages", fallback: "언어"), systemImage: "character.bubble")
                        .foregroundStyle(AppTheme.accent)
                        .textCase(nil)
                }
                .listRowBackground(AppTheme.surface)

                Section {

                    settingToggle(
                        title: "녹음 고지 및 동의 확인",
                        isOn: Binding(
                            get: { consentAccepted },
                            set: { accepted in
                                consentAccepted = accepted
                                if !accepted { cancelPendingStart() }
                            }
                        ),
                        helpTopic: .recordingConsent
                    )


                    if showsSourceControlsBeforeRecording {
                        captureSourceControls
                    }
                } header: {
                    Label(copy("meeting.section.sources", fallback: "녹음 소스 및 동의"), systemImage: "mic.badge.plus")
                        .foregroundStyle(AppTheme.accent)
                        .textCase(nil)
                }
                .listRowBackground(AppTheme.surface)

                Section {
                    if showsSourceControlsBeforeRecording {
                        liveTranscriptionChoice
                    }
                    captureControls
                    if coordinator.status == .recording || coordinator.status == .paused {
                        MeetingLiveFeedReader(feed: coordinator.liveFeed) { tracks in
                            ForEach(tracks) { track in
                                if let warning = track.liveTranscriptionWarning {
                                    Label {
                                        VStack(alignment: .leading, spacing: AppTheme.Spacing.compact) {
                                            Text(track.conversationSourceLabel).font(.caption.weight(.semibold))
                                            Text(warning).font(.callout)
                                        }
                                    } icon: {
                                        Image(systemName: "exclamationmark.triangle")
                                    }
                                    .foregroundStyle(AppTheme.warning)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityElement(children: .combine)
                                    .accessibilityIdentifier("meeting.capture.transcriptionWarning.\(track.meetingID)")
                                }
                            }
                        }
                    }
                    if coordinator.status != .recording && coordinator.status != .paused {
                        if speakerPrewarmer.phase == .preparing {
                            Text(copy("meeting.diarization.prewarming", fallback: AppLanguage.current == .english
                                ? "Preparing speaker model before recording"
                                : "녹음 전 화자 모델 준비 중"))
                                .font(.caption)
                                .accessibilityIdentifier("meeting.diarization.prewarm.state")
                        } else if speakerPrewarmer.phase == .ready {
                            Text(copy("meeting.diarization.prewarmReady", fallback: AppLanguage.current == .english
                                ? "Speaker model ready for live detection"
                                : "실시간 화자 분석 모델 준비됨"))
                                .font(.caption)
                                .accessibilityIdentifier("meeting.diarization.prewarm.state")
                        }
                    }
                } header: {
                    Label(copy("meeting.section.new", fallback: "새 회의"), systemImage: "waveform")
                        .foregroundStyle(AppTheme.accent)
                        .textCase(nil)
                } footer: {
                    VStack(alignment: .leading, spacing: AppTheme.Spacing.compact) {
                        MeetingAIAccuracyNotice()
                        Text(MeetingLanguageCopy.text("meeting.languages.engineNotice", "Apple provides live transcription for supported languages. Optional Whisper runs only after Stop; enable and install it in Settings → Meeting."))
                        if automaticLanguageDetection {
                            MeetingAutomaticLanguageNotice()
                            if !automaticDetectionAvailable {
                                Text(MeetingLanguageCopy.automaticRequiresWhisper)
                            }
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(AppTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .id("meeting.captureControls")
                .listRowBackground(AppTheme.surface)

                if processingReporter.phase != .idle {
                    Section(copy("meeting.section.processing", fallback: "회의 정리")) {
                        MeetingProcessingStatusView(
                            phase: processingReporter.phase,
                            showsTranscription: processingReporter.includesTranscription,
                            offlineTranscription: processingOfflineTranscription,
                            transcriptionProgress: processingReporter.transcriptionProgress
                        )
                    }
                }
                if let diarizingMeetingID {
                    Section(copy("meeting.diarization.section", fallback: AppLanguage.current == .english ? "Speaker detection" : "화자 분석")) {
                        ProgressView(
                            copy(
                                "meeting.diarization.progress",
                                fallback: AppLanguage.current == .english
                                    ? "Detecting speakers from saved audio"
                                    : "저장된 음성에서 화자를 확인하는 중"
                            ),
                            value: diarizationActivity.progress[diarizingMeetingID] ?? 0
                        )
                        .accessibilityIdentifier("meeting.diarization.state")
                        Button(copy(
                            "meeting.diarization.cancel",
                            fallback: AppLanguage.current == .english ? "Stop speaker detection" : "화자 분석 중지",
                            comment: "Stop only the saved-audio speaker analysis; recording and transcript remain saved."
                        )) {
                            isCancellingSpeakers = true
                            speakerPassTask?.cancel()
                            Task { await MeetingDiarizationPostProcessor.cancel(meetingID: diarizingMeetingID) }
                        }
                        .accessibilityIdentifier("meeting.diarization.cancel")
                        .disabled(isCancellingSpeakers)
                    }
                }
                if let interruptedMeeting {
                    Section(copy("meeting.diarization.section", fallback: AppLanguage.current == .english ? "Speaker detection" : "화자 분석")) {
                        Text(copy(
                            "meeting.diarization.interruptedState",
                            fallback: AppLanguage.current == .english
                                ? "Speaker detection was interrupted. Run it again from the menu."
                                : "화자 분석이 중단되었습니다. 메뉴에서 다시 분석하세요."
                        ))
                        .accessibilityIdentifier("meeting.diarization.state")
                        NavigationLink(copy(
                            "meeting.diarization.openToRetry",
                            fallback: AppLanguage.current == .english ? "Open meeting to retry" : "다시 분석할 회의 열기"
                        ), value: interruptedMeeting.meetingID)
                    }
                }

                if coordinator.status == .recording || coordinator.status == .paused || coordinator.status == .stopping || coordinator.status == .finalizingTranscript {
                    Section(copy("meeting.section.recording", fallback: "녹음 중")) {
                        HStack {
                            Circle().fill(AppTheme.destructive).frame(width: 10, height: 10)
                            Text(copy("meeting.transcript.temporary", fallback: "임시 전사"))
                            Spacer()
                            MeetingRecordingElapsedText(meter: coordinator.meter)
                        }
                        MeetingRecordingMeterPanel(meter: coordinator.meter)
                        Text(copy("meeting.audioTrack.independentCapture", fallback: AppLanguage.current == .english
                            ? "Sources are saved and processed separately. App or screen audio can still contain several participants; speaker IDs belong only to their track."
                            : "소스별로 원음과 전사·화자를 따로 저장합니다. 앱·화면 오디오 안에는 여러 참가자의 소리가 섞일 수 있으며 화자 ID는 해당 트랙 안에서만 사용합니다."))
                            .font(.caption).foregroundStyle(.secondary)
                        MeetingLiveFeedReader(feed: coordinator.liveFeed) { tracks in
                            ForEach(tracks) { track in
                                liveTrackStatus(track)
                            }
                        }
                        MeetingLiveConversationTranscript(feed: coordinator.liveFeed)
                    }
                }
                if coordinator.status == .recording || coordinator.status == .paused {
                    Section {
                        captureSourceControls
                    }
                }

                if !meetings.isEmpty {
                    Section {
                        ForEach(meetings) { meeting in
                            meetingRow(meeting)
                        }
                        .onDelete(perform: deleteMeetings)
                    } header: {
                        HStack {
                            Label(copy("meeting.section.deviceMeetings", fallback: "이 기기의 회의"), systemImage: "folder")
                            Spacer()
                            Text("\(meetings.count)").monospacedDigit()
                        }
                        .foregroundStyle(AppTheme.accent)
                        .textCase(nil)
                    }
                    .listRowBackground(AppTheme.surface)
                }
            }
            .appListStyle()
            .navigationTitle(copy("meeting.navigationTitle", fallback: "회의"))
            .navigationDestination(for: String.self) { meetingID in
                if let meeting = navigationRecord(for: meetingID) {
                    MeetingDetailView(meeting: meeting)
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingAudioImport = true
                    } label: {
                        Label(copy("meeting.audioImport.title", fallback: "오디오 가져오기"), systemImage: "square.and.arrow.down")
                    }
                    .accessibilityIdentifier("meeting.audioImport.open")
                    .disabled(!showsSourceControlsBeforeRecording || pendingStartID != nil
                              || finalizingCaptureID != nil || importingMeetingID != nil
                              || processingReporter.isBusy || diarizingMeetingID != nil)
                }
            }
            .onChange(of: consentAccepted) { _, accepted in
                guard !accepted, pendingStartTask == nil,
                      coordinator.status == .recording || coordinator.status == .paused
                else { return }
                showingConsentWithdrawal = true
            }
            .alert(copy("meeting.alert.recordingNotice.title", fallback: "녹음 안내"), isPresented: $showingDisclosure) {
                Button(copy("취소", fallback: "취소"), role: .cancel) {}
                Button(copy("녹음 시작", fallback: "녹음 시작")) {
                    consentAccepted = true
                    startRecording()
                }
            } message: {
                Text(copy(
                    "meeting.alert.recordingNotice.message",
                    fallback: "다른 사람의 음성이 녹음됩니다. 시작 전에 필요한 고지와 동의를 확인하세요. 이 회의는 기기 내 처리로 시작합니다."
                ))
            }
            .alert(item: $helpTopic) { topic in
                Alert(
                    title: Text(topic.title),
                    message: Text(topic.message),
                    dismissButton: .default(Text(copy("확인", fallback: "확인")))
                )
            }
            .alert(copy("meeting.alert.consentWithdrawal.title", fallback: "동의 철회"), isPresented: $showingConsentWithdrawal) {
                Button(copy("meeting.action.continueRecording", fallback: "계속 녹음"), role: .cancel) {
                    consentAccepted = true
                }
                Button(copy("meeting.action.stopRecording", fallback: "녹음 중지")) {
                    beginStopping()
                }
            } message: {
                Text(copy(
                    "meeting.alert.consentWithdrawal.message",
                    fallback: "동의를 철회하면 녹음과 실시간 전사가 중지됩니다. 지금까지 기록된 회의는 보존됩니다."
                ))
            }
            .alert(
                copy("meeting.alert.processingError.title", fallback: "회의 처리 오류"),
                isPresented: Binding(
                    get: { coordinator.failure != nil },
                    set: { isPresented in
                        guard !isPresented else { return }
                        Task { @MainActor in
                            await Task.yield()
                            coordinator.dismissFailure()
                        }
                    }
                )
            ) {
                #if targetEnvironment(macCatalyst)
                if (coordinator.reportableError as? MeetingAppAudioFailure)?.authorizationDenied == true {
                    Button(copy("meeting.appAudio.openPrivacySettings", fallback: AppLanguage.current == .korean
                        ? "시스템 설정 열기" : "Open System Settings")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                            openURL(url)
                        }
                    }
                }
                #endif
                if coordinator.reportableError != nil {
                    Button(copy("meeting.action.reportDiagnostic", fallback: "오류 보고")) {
                        guard let error = coordinator.reportableError else { return }
                        diagnosticErrorSnapshot = MeetingDiagnosticErrorSnapshot(
                            error: error,
                            needsCollection: !DiagnosticReportService.shared.collectionEnabled
                        )
                    }
                }
                Button(copy("확인", fallback: "확인"), role: .cancel) {}
            } message: {
                Text(coordinator.failure ?? copy("meeting.error.unknown", fallback: "알 수 없는 오류"))
            }
        }
        .confirmationDialog(
            copy("meeting.manage.deleteConfirm", fallback: AppLanguage.current == .english
                ? "Delete this meeting record?" : "회의 기록을 삭제할까요?"),
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button(copy("meeting.manage.delete", fallback: AppLanguage.current == .english
                ? "Delete meeting record" : "회의 기록 삭제"), role: .destructive) {
                let selectedIDs = pendingDeleteMeetingIDs
                pendingDeleteMeetingIDs = []
                deleteConfirmedMeetings(ids: selectedIDs)
            }
            .disabled(meetingManagementUnavailable)
            Button(copy("action.cancel", fallback: AppLanguage.current == .english ? "Cancel" : "취소"), role: .cancel) {
                pendingDeleteMeetingIDs = []
            }
        } message: {
            Text(copy("meeting.manage.deleteMessage", fallback: AppLanguage.current == .english
                ? "All audio sources, transcripts and summaries in this meeting will be deleted. Previously added tasks are kept."
                : "회의에 포함된 모든 음성 소스, 전사와 요약이 삭제됩니다. 이미 등록한 할 일은 유지됩니다."))
        }
        .meetingAudioDownload($audioDownload) { error in
            audioDownloadError = error.localizedDescription
        }
        .alert(copy("meeting.manage.downloadFailed", fallback: AppLanguage.current == .english
            ? "Audio download failed" : "음성 다운로드 실패"),
               isPresented: Binding(get: { audioDownloadError != nil },
                                    set: { if !$0 { audioDownloadError = nil } })) {
            Button(copy("확인", fallback: "확인"), role: .cancel) { audioDownloadError = nil }
        } message: {
            Text(audioDownloadError ?? "")
        }
        .sheet(item: $diagnosticErrorSnapshot) { snapshot in
            NavigationStack {
                DiagnosticReportView(
                    pendingError: snapshot.error,
                    showsCloseButton: true,
                    recordsPendingError: snapshot.needsCollection
                )
                .id(snapshot.id)
            }
        }
        .sheet(isPresented: $showingAudioImport) {
            MeetingAudioImportSheet { record in
                importingMeetingID = record.meetingID
                Task { @MainActor in
                    defer { importingMeetingID = nil }
                    do {
                        let outcome = try await MeetingOfflineTranscriptionOrchestrator().run(
                            record: record, context: modelContext,
                            reporter: processingReporter)
                        processingReporter.set(.idle)
                        guard outcome == .committed else { return }
                        await processCapturedTrack(record, captureEnabledAtStart: settings.effectiveMeetingDiarizationEnabled)
                    } catch {
                        processingReporter.reset()
                        if !(error is CancellationError) {
                            coordinator.reportFailure(error, message: offlineFailureMessage(for: record))
                        }
                    }
                }
            }
        }
        #if targetEnvironment(macCatalyst)
        .background(MeetingRecordingMacSceneAnchor(sessionID: coordinator.recordingSessionID))
        .modifier(MeetingDetectionIntentHandler { intent in
            guard showsSourceControlsBeforeRecording, pendingStartTask == nil else { return }
            microphoneRequested = true
            outputAudioRequested = true
            appAudioRequested = false
            detectedProcessID = intent.processID
            detectedProcessName = intent.displayName
            navigationPath.removeAll()
            coordinator.refreshOutputRoutes()
            if consentAccepted { startRecording() }
            else { showingDisclosure = true }
        })
        #endif
        .onReceive(recordingActivity.$navigationRequestID) { requestID in
            guard requestID != nil else { return }
            if let sessionID = recordingActivity.current?.sessionID {
                guard sessionID == coordinator.recordingActivity?.sessionID else { return }
            }
            navigationPath.removeAll()
            Task { @MainActor in
                await Task.yield()
                guard recordingActivity.navigationRequestID == requestID else { return }
                scrollProxy.scrollTo("meeting.captureControls", anchor: .top)
            }
        }
        .onAppear { meetingScreenVisible = true }
        .task {
            refreshSummaryLanguageOptions()
            coordinator.refreshOutputRoutes()
            appleLanguages = await MeetingTranscriptionLanguages.apple()
            await whisperModel.refresh()
            refreshRecordingLanguageOptions()
        }
        .onReceive(NotificationCenter.default.publisher(for: UserCloudSyncPolicy.didRestoreNotification)) { _ in
            guard !MeetingCaptureCoordinator.hasActiveCaptureForCloudSync else { return }
            Task { await persistPendingCaptureRecoveries() }
        }
        .onChange(of: settings.meetingAdvancedTranscriptionEnabled) { _, _ in refreshRecordingLanguageOptions() }
        .onChange(of: whisperModel.isInstalled) { _, _ in refreshRecordingLanguageOptions() }
        .onChange(of: localModel.loadedModelIdentifier) { _, _ in refreshSummaryLanguageOptions() }
        .onChange(of: localModel.modelID) { _, _ in refreshSummaryLanguageOptions() }
        .onChange(of: SettingsStore.betaSelectedProvider()) { _, _ in refreshSummaryLanguageOptions() }
        .onDisappear {
            cancelPendingStart()
            audioDownloadTask?.cancel()
            pendingDeleteMeetingIDs = []
            showingDeleteConfirmation = false
            meetingScreenVisible = false
            Task { await speakerPrewarmer.releaseUnused() }
        }
        .onChange(of: settings.meetingDiarizationEnabled) { _, enabled in
            guard meetingScreenVisible else { return }
            Task {
                guard meetingScreenVisible else { return }
                if enabled { await speakerPrewarmer.prepareIfAvailable() }
                else { await speakerPrewarmer.releaseUnused() }
            }
        }
        .onChange(of: speakerModel.isInstalled) { _, installed in
            guard installed, meetingScreenVisible else { return }
            Task {
                guard meetingScreenVisible else { return }
                await speakerPrewarmer.prepareIfAvailable()
            }
        }
        .task {
            await coordinator.refreshMicrophoneRoutes()
            await persistPendingCaptureRecoveries()
            // Keep the saved-audio pass alive across tab switches; it owns the
            // execution gate until it finishes before prewarming can begin.
            let resumed = Task { await MeetingDiarizationPostProcessor.resumeInterrupted(in: modelContext) }
            await resumed.value
            guard !Task.isCancelled, meetingScreenVisible else { return }
            await speakerModel.refresh()
            guard !Task.isCancelled, meetingScreenVisible else { return }
            await speakerPrewarmer.prepareIfAvailable()
        }
        }
    }

    private var meetingManagementUnavailable: Bool {
        isExporting || audioDownload != nil || isDeletingMeetings
    }

    private var meetingDownloadUnavailable: Bool {
        meetingManagementUnavailable || showingDeleteConfirmation
    }

    private func meetingRow(_ meeting: MeetingRecord) -> some View {
        HStack(spacing: AppTheme.Spacing.item) {
            NavigationLink(value: meeting.meetingID) {
                HStack(alignment: .top, spacing: AppTheme.Spacing.item) {
                    Image(systemName: "waveform")
                        .foregroundStyle(AppTheme.accent)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                    MeetingHistoryRowLabel(meeting: meeting)
                }
            }
            .accessibilityIdentifier("meeting.row.\(meeting.meetingID)")
            Menu {
                meetingActions(meeting)
            } label: {
                Label(copy("meeting.manage.actions", fallback: AppLanguage.current == .english
                    ? "Meeting actions" : "회의 작업"), systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("meeting.manage.\(meeting.meetingID)")
            .disabled(meetingManagementUnavailable)
        }
        .contextMenu { meetingActions(meeting) }
    }

    @ViewBuilder private func meetingActions(_ meeting: MeetingRecord) -> some View {
        if meeting.isAudioTrackGroup {
            Button(copy("meeting.manage.downloadAll", fallback: AppLanguage.current == .english
                ? "Download all original sources (ZIP)" : "모든 소스 원본 다운로드 (ZIP)")) {
                prepareAudioDownload(meeting)
            }
            .accessibilityIdentifier("meeting.download.all.\(meeting.meetingID)")
            .disabled(meetingDownloadUnavailable)
            // Snapshot validated membership; preparation reports malformed groups
            // instead of silently exporting whichever sources remain readable.
            let sources = (try? MeetingAudioTrackStore.tracks(for: meeting, in: modelContext)) ?? []
            ForEach(sources) { source in
                Menu(source.audioTrackDisplayName) {
                    sourceDownloadActions(meeting, sourceID: source.meetingID)
                }
                .accessibilityIdentifier("meeting.download.source.\(source.meetingID).menu")
            }
        } else {
            sourceDownloadActions(meeting)
        }
        Divider()
        Button(role: .destructive) {
            requestMeetingDeletion(ids: [meeting.meetingID])
        } label: {
            Label(copy("meeting.manage.delete", fallback: AppLanguage.current == .english
                ? "Delete meeting record" : "회의 기록 삭제"), systemImage: "trash")
        }
        .accessibilityIdentifier("meeting.delete.\(meeting.meetingID)")
        .disabled(meetingManagementUnavailable)
    }

    @ViewBuilder private func sourceDownloadActions(_ meeting: MeetingRecord, sourceID: String? = nil) -> some View {
        Button(copy("meeting.manage.downloadOriginal", fallback: AppLanguage.current == .english
            ? "Download original recording (ZIP)" : "원본 음성 다운로드 (ZIP)")) {
            prepareAudioDownload(meeting, sourceID: sourceID)
        }
        .accessibilityIdentifier("meeting.download.source.\(sourceID ?? meeting.meetingID).original")
        .disabled(meetingDownloadUnavailable)
        Button(copy("meeting.manage.downloadWAV", fallback: AppLanguage.current == .english
            ? "Download audio (WAV)" : "음성 다운로드 (WAV)")) {
            prepareAudioDownload(meeting, sourceID: sourceID, format: .wav)
        }
        .accessibilityIdentifier("meeting.download.source.\(sourceID ?? meeting.meetingID).wav")
        .disabled(meetingDownloadUnavailable)
    }

    private func prepareAudioDownload(_ meeting: MeetingRecord, sourceID: String? = nil,
                                      format: MeetingAudioDownloadFormat = .original) {
        guard !meetingDownloadUnavailable else { return }
        let requestID = UUID()
        audioDownloadRequestID = requestID
        isExporting = true
        audioDownloadError = nil
        audioDownloadTask = Task { @MainActor in
            defer {
                if audioDownloadRequestID == requestID {
                    isExporting = false
                    audioDownloadTask = nil
                    audioDownloadRequestID = nil
                }
            }
            do {
                guard isCurrent(meeting), meeting.parentMeetingID == nil else {
                    throw MeetingCaptureRecoveryStore.RecoveryError.invalidManifest
                }
                let download = try await MeetingAudioDownload.prepare(record: meeting, in: modelContext,
                    sourceID: sourceID, format: format)
                try Task.checkCancellation()
                guard audioDownloadRequestID == requestID else { return }
                guard isCurrent(meeting) else { throw MeetingCaptureRecoveryStore.RecoveryError.invalidManifest }
                audioDownload = download
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, audioDownloadRequestID == requestID else { return }
                audioDownloadError = error.localizedDescription
            }
        }
    }

    private func navigationRecord(for meetingID: String) -> MeetingRecord? {
        if let meeting = meetings.first(where: { $0.meetingID == meetingID }) { return meeting }
        // Source children are excluded by the root query. Resolve their identity
        // independently of transient diarization status throughout a retry.
        var descriptor = FetchDescriptor<MeetingRecord>(predicate: #Predicate { $0.meetingID == meetingID })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }
    private func copy(_ key: String, fallback: String, comment: String = "Meeting user-facing copy.") -> String {
        AppLanguage.localized(key, defaultValue: fallback, language: .current, comment: comment)
    }
    private var interruptedMeeting: MeetingRecord? {
        guard let id = interruptedSpeakerMeetingID,
              let record = try? modelContext.fetch(FetchDescriptor<MeetingRecord>(predicate: #Predicate { $0.meetingID == id })).first,
              record.diarization?.status == .interrupted else { return nil }
        return record
    }

    @ViewBuilder private func liveTrackStatus(_ track: MeetingLiveCaptureTrack) -> some View {
        let profiles = MeetingSpeakerLabelFormatter.liveProfiles(track.liveSpeakerOrdinals)
        VStack(alignment: .leading, spacing: AppTheme.Spacing.compact) {
            HStack {
                Text(track.conversationSourceLabel).font(.headline)
                Spacer()
                Text(Self.duration(track.recordedAudioSamples * 1_000 / MeetingMediaTimeline.sampleRate))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("meeting.audioTrack.live.\(track.meetingID)")
            if let warning = track.liveDiarizationWarning {
                Text(warning).font(.caption).foregroundStyle(AppTheme.warning)
            }
            switch track.liveSpeakerPhase {
            case .preparing:
                Text(copy("meeting.diarization.prewarming", fallback: AppLanguage.current == .english
                    ? "Preparing speaker model before recording" : "녹음 전 화자 모델 준비 중"))
                    .font(.caption).foregroundStyle(.secondary)
            case .waitingForInference:
                Text(copy("meeting.audioTrack.waitingForSpeakers", fallback: AppLanguage.current == .english
                    ? "Waiting for this track's first speaker analysis" : "이 트랙의 첫 화자 분석 대기 중"))
                    .font(.caption).foregroundStyle(.secondary)
            case .analyzing:
                Text(String(format: copy("meeting.diarization.live", fallback: AppLanguage.current == .english
                    ? "Provisional speakers on this device · %lld detected" : "기기 내 임시 화자 표시 · %lld명 감지"),
                            locale: AppLanguage.current.locale, Int64(profiles.count)))
                    .font(.caption).foregroundStyle(.secondary)
            case .inactive, .stopped: EmptyView()
            }
            if track.liveTranscriptRows.isEmpty && !coordinator.recordingDefersTranscription {
                Text(copy("meeting.audioTrack.waitingForTranscript", fallback: AppLanguage.current == .english
                    ? "Waiting for speech from this source" : "이 소스의 음성 전사 대기 중"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }


    private func settingToggle(
        title: String,
        isOn: Binding<Bool>,
        helpTopic: MeetingHelpTopic,
        isDisabled: Bool = false
    ) -> some View {
        let localizedTitle: String = {
            let key: String
            switch helpTopic {
            case .recordingConsent: key = "meeting.setting.recordingConsent"
            case .voiceProcessing: key = "meeting.setting.voiceProcessing"
            case .autoRefine: key = "meeting.setting.autoRefine"
            }
            return AppLanguage.localized(key, defaultValue: title, language: .current, comment: "Meeting setting label.")
        }()
        return HStack(spacing: 8) {
            Text(localizedTitle)
            Button {
                self.helpTopic = helpTopic
            } label: {
                Image(systemName: "info.circle")
                    .foregroundStyle(AppTheme.accent)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(
                String(
                    format: AppLanguage.localized(
                        "meeting.setting.explanation",
                        defaultValue: "%@ 설명",
                        language: .current,
                        comment: "Meeting setting explanation button."
                    ),
                    localizedTitle
                )
            )
            Spacer(minLength: 12)
            Toggle(localizedTitle, isOn: isOn)
                .labelsHidden()
                .disabled(isDisabled)
        }
    }

    /// Chosen per recording on the start card; the last choice is remembered as
    /// the default for the next meeting. Automatic detection and languages Apple
    /// cannot transcribe live always defer to saved-audio transcription.
    @ViewBuilder private var liveTranscriptionChoice: some View {
        let available = !automaticLanguageDetection
            && appleLanguages.contains { $0.isEquivalent(to: languageTag) }
        VStack(alignment: .leading, spacing: AppTheme.Spacing.compact) {
            Toggle(copy("meeting.liveTranscription.toggle",
                        fallback: AppLanguage.current == .english ? "Live transcription" : "실시간 전사"),
                   isOn: Binding(
                    get: { settings.meetingLiveTranscriptionEnabled && available },
                    set: { settings.meetingLiveTranscriptionEnabled = $0 }
                   ))
                .disabled(!available || sourceChangeInProgress || finalizingCaptureID != nil)
                .accessibilityIdentifier("meeting.liveTranscription.toggle")
            Text(copy("meeting.liveTranscription.description",
                      fallback: AppLanguage.current == .english
                        ? "When off, recording skips live transcription and automatically transcribes and processes saved audio after Stop."
                        : "끄면 녹음 중 실시간 전사를 건너뛰고, 녹음 종료 후 저장된 음성을 자동 전사·정리합니다."))
                .font(.caption)
                .foregroundStyle(AppTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var captureSourceControls: some View {
        let active = coordinator.status == .recording || coordinator.status == .paused
        let enabled = !sourceChangeInProgress && (active || coordinator.status == .ready || coordinator.status == .failed || coordinator.status == .cancelled)
        Toggle(copy("meeting.source.microphone", fallback: AppLanguage.current == .english ? "Record microphone" : "마이크 녹음"),
               isOn: Binding(
                get: { active ? coordinator.microphoneEnabled : microphoneRequested },
                set: { requested in
                    if active {
                        sourceChangeInProgress = true
                        Task {
                            defer { sourceChangeInProgress = false }
                            do { try await coordinator.setMicrophoneEnabled(requested, consentConfirmed: consentAccepted) }
                            catch { coordinator.reportFailure(error) }
                        }
                    } else {
                        microphoneRequested = requested
                    }
                }
               ))
            .disabled(!enabled)
            .accessibilityIdentifier("meeting.source.microphone.toggle")

        if let warning = coordinator.microphoneWarning {
            Text(warning).font(.caption).foregroundStyle(AppTheme.warning)
                .accessibilityIdentifier("meeting.source.microphone.warning")
        }
        if !coordinator.usesSystemPickerMicrophone && !coordinator.microphoneRoutes.isEmpty && (active || microphoneRequested) {
            Picker(copy("meeting.source.microphone.route", fallback: AppLanguage.current == .english ? "Microphone input" : "마이크 입력 장치"),
                   selection: Binding<String?>(
                    get: { coordinator.selectedMicrophoneRouteID },
                    set: { route in
                        sourceChangeInProgress = true
                        Task {
                            defer { sourceChangeInProgress = false }
                            do { try await coordinator.selectMicrophoneRoute(id: route) }
                            catch { coordinator.reportFailure(error) }
                        }
                    }
                   )) {
                Text(copy("meeting.source.microphone.default", fallback: AppLanguage.current == .english ? "System default" : "시스템 기본 입력")).tag(nil as String?)
                ForEach(coordinator.microphoneRoutes) { route in
                    Text(route.name).tag(Optional(route.id))
                }
            }
            .disabled(!enabled)
            .accessibilityIdentifier("meeting.source.microphone.route")
        } else if !coordinator.usesSystemPickerMicrophone && !active && microphoneRequested {
            Text(copy("meeting.source.microphone.routeBeforeStart", fallback: AppLanguage.current == .english
                ? "System default; selectable inputs appear after the recording session starts."
                : "시스템 기본 입력 · 선택 가능한 장치는 녹음 세션 시작 후 표시됩니다."))
                .font(.caption).foregroundStyle(.secondary)
        }

        #if targetEnvironment(macCatalyst)
        Toggle(copy("meeting.output.record", fallback: AppLanguage.current == .english ? "Record output device" : "출력 장치 녹음"), isOn: Binding(
            get: { active ? coordinator.outputAudioState == .receivingAudio : outputAudioRequested },
            set: { requested in
                if active {
                    sourceChangeInProgress = true
                    Task {
                        defer { sourceChangeInProgress = false }
                        do { try await coordinator.setOutputAudioEnabled(requested, consentConfirmed: consentAccepted) }
                        catch { coordinator.reportFailure(error) }
                    }
                } else { outputAudioRequested = requested }
            }))
            .disabled(!enabled || !consentAccepted)
            .accessibilityIdentifier("meeting.source.output.toggle")
        if (outputAudioRequested && consentAccepted) || active {
            Picker(copy("meeting.output.device", fallback: AppLanguage.current == .english ? "Output device" : "출력 장치"), selection: Binding<String?>(
                get: { coordinator.selectedOutputRouteID },
                set: { route in
                    do { try coordinator.selectOutputRoute(id: route) }
                    catch { coordinator.reportFailure(error) }
                })) {
                Text(copy("meeting.output.default", fallback: AppLanguage.current == .english ? "System default output" : "시스템 기본 출력")).tag(nil as String?)
                ForEach(coordinator.outputAudioRoutes) { route in Text(route.name).tag(Optional(route.id)) }
                if let selected = coordinator.selectedOutputRouteID, !coordinator.outputAudioRoutes.contains(where: { $0.id == selected }) {
                    Text(copy("meeting.output.selectedUnavailable", fallback: AppLanguage.current == .english ? "Selected output unavailable" : "선택한 출력 사용 불가")).tag(Optional(selected))
                }
            }
            .disabled(!enabled || active)
            .accessibilityIdentifier("meeting.source.output.route")
            if let warning = coordinator.outputRouteWarning { Text(warning).font(.caption).foregroundStyle(AppTheme.warning) }
            if active {
                Text(outputAudioStatus).font(.caption).foregroundStyle(.secondary)
            } else {
                Button(copy("meeting.output.refresh", fallback: AppLanguage.current == .english ? "Refresh output devices" : "출력 장치 새로고침")) { coordinator.refreshOutputRoutes() }
                    .font(.caption)
                Text(copy("meeting.output.explanation", fallback: AppLanguage.current == .english
                    ? "Records the selected output stream without changing playback. A disconnected device or changed default stops this source."
                    : "재생 장치를 변경하지 않고 선택한 출력 스트림을 녹음합니다. 장치 연결이 끊기거나 기본 출력이 변경되면 이 소스는 중지됩니다."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let name = detectedProcessName {
                HStack {
                    Text(name).font(.caption)
                    Button(copy("meeting.output.allApps", fallback: AppLanguage.current == .english ? "Record all apps instead" : "대신 모든 앱 녹음")) {
                        detectedProcessID = nil
                        detectedProcessName = nil
                    }.font(.caption).disabled(active)
                }
            }
        }
        #endif
        if appAudioAvailable {
        Toggle(copy(
            {
                #if targetEnvironment(macCatalyst)
                return "meeting.source.app"
                #else
                return "meeting.source.app.ios"
                #endif
            }(),
            fallback: {
                #if targetEnvironment(macCatalyst)
                AppLanguage.current == .english ? "Record app content (system picker)" : "앱 콘텐츠 녹음 (시스템 선택기)"
                #else
                AppLanguage.current == .english ? "Record other apps' full-screen audio" : "전체 화면의 다른 앱 소리 녹음"
                #endif
            }()
        ),
               isOn: Binding(
                get: {
                    if !active { return appAudioRequested }
                    return coordinator.appAudioSources.contains {
                        switch $0.state {
                        case .selecting, .waitingForAudio, .receivingAudio: true
                        case .disabled, .unavailable: false
                        }
                    }
                },
                set: { requested in
                    if active {
                        sourceChangeInProgress = true
                        Task {
                            defer { sourceChangeInProgress = false }
                            do { try await coordinator.setAppAudioEnabled(requested, consentConfirmed: consentAccepted) }
                            catch { coordinator.reportFailure(error) }
                        }
                    } else { appAudioRequested = requested }
                }
               ))
            .disabled(!enabled || !consentAccepted)
            .accessibilityIdentifier("meeting.source.app.toggle")
        }

        if appAudioAvailable && active {
            #if targetEnvironment(macCatalyst)
            ForEach(coordinator.appAudioSources) { source in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(source.sourceLabel ?? source.sourceKind.displayName()).font(.subheadline)
                        Text(appAudioStatus(for: source.state)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(copy("meeting.audioTrack.stopSource", fallback: AppLanguage.current == .english ? "Stop source" : "소스 중지")) {
                        sourceChangeInProgress = true
                        Task {
                            defer { sourceChangeInProgress = false }
                            await coordinator.stopAppAudioSource(id: source.id)
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(!enabled)
                    .accessibilityIdentifier("meeting.audioTrack.stopSource.\(source.id)")
                }
            }
            Button(copy("meeting.audioTrack.addSource", fallback: AppLanguage.current == .english ? "Add another audio source" : "다른 오디오 소스 추가")) {
                sourceChangeInProgress = true
                Task {
                    defer { sourceChangeInProgress = false }
                    do { try await coordinator.addAppAudioSource(consentConfirmed: consentAccepted) }
                    catch is CancellationError { }
                    catch { coordinator.reportFailure(error) }
                }
            }
            .disabled(!enabled || !consentAccepted || coordinator.appAudioSources.count >= (coordinator.outputAudioState == .receivingAudio ? 3 : 4))
            .accessibilityIdentifier("meeting.audioTrack.addSource")
            #else
            Text(appAudioStatus(for: coordinator.appAudioState))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("meeting.source.app.state")
            #endif
        } else if appAudioAvailable {
            #if targetEnvironment(macCatalyst)
            Text(copy("meeting.source.app.selectionOnStart", fallback: AppLanguage.current == .english
                ? "The system picker requests a source when recording starts; no screen video is saved. Use headphones to limit microphone bleed."
                : "녹음 시작 시 시스템 선택창에서 오디오 소스를 지정합니다. 화면 영상은 저장하지 않습니다. 마이크 유입을 줄이려면 헤드폰을 사용하세요."))
                .font(.caption).foregroundStyle(.secondary)
            #else
            Text(copy("meeting.source.app.selectionOnStart.ios", fallback: AppLanguage.current == .english
                ? "SIFT is the recording destination, not the audio source. Tap Share Entire Screen; iPhone cannot select another app here. Only audio is saved. Use headphones to limit microphone bleed."
                : "선택창의 SIFT는 녹음 결과를 받는 앱입니다. 'Share Entire Screen'을 누르세요. iPhone에서는 이곳에서 다른 앱을 선택할 수 없습니다. 화면 영상은 저장하지 않습니다. 마이크 유입을 줄이려면 헤드폰을 사용하세요."))
                .font(.caption).foregroundStyle(.secondary)
            #endif
        }
        if active {
            HStack {
                Text(copy("meeting.source.microphone.level", fallback: AppLanguage.current == .english ? "Microphone level" : "마이크 입력 레벨"))
                    .font(.caption)
                MeetingRecordingLevelBar(meter: coordinator.meter, source: .microphone)
                    .accessibilityIdentifier("meeting.source.microphone.level")
            }
            if appAudioAvailable {
                HStack {
                    Text(copy("meeting.source.app.level", fallback: AppLanguage.current == .english ? "App audio level" : "앱 오디오 입력 레벨"))
                        .font(.caption)
                    MeetingRecordingLevelBar(meter: coordinator.meter, source: .appAudio)
                        .accessibilityIdentifier("meeting.source.app.level")
                }
            }
        }
    }

    private var appAudioAvailable: Bool {
        if case .available = coordinator.appAudioAvailability { return true }
        return false
    }

    private var outputAudioStatus: String {
        switch coordinator.outputAudioState {
        case .disabled: return copy("meeting.output.off", fallback: AppLanguage.current == .english ? "Output recording off" : "출력 녹음 꺼짐")
        case .selecting, .waitingForAudio: return copy("meeting.output.waiting", fallback: AppLanguage.current == .english ? "Authorizing output audio" : "출력 오디오 권한 확인 중")
        case .receivingAudio: return copy("meeting.output.receiving", fallback: AppLanguage.current == .english ? "Recording selected output" : "선택한 출력 녹음 중")
        case .unavailable(let reason): return reason
        }
    }

    private func appAudioStatus(for state: MeetingAppAudioCapture.State) -> String {
        switch state {
        case .disabled:
            return copy("meeting.source.app.off", fallback: AppLanguage.current == .english ? "App audio off" : "앱 오디오 꺼짐")
        case .selecting:
            return copy("meeting.source.app.selecting", fallback: AppLanguage.current == .english ? "Waiting for system audio selection" : "시스템 오디오 선택 대기 중")
        case .waitingForAudio:
            return copy("meeting.source.app.waiting", fallback: AppLanguage.current == .english ? "Waiting for audio buffers" : "오디오 수신 대기 중")
        case .receivingAudio:
            return copy("meeting.source.app.receiving", fallback: AppLanguage.current == .english ? "Receiving audio buffers" : "오디오 버퍼 수신 중")
        case .unavailable(let reason):
            return reason
        }
    }

    @ViewBuilder private var captureControls: some View {
        switch coordinator.status {
        case .recording:
            Button(copy("meeting.action.pauseRecording", fallback: "일시 정지"), action: coordinator.pause)
                .accessibilityIdentifier("meeting.action.pauseRecording")
            Button(copy("meeting.action.stopRecording", fallback: "녹음 종료")) { beginStopping() }
                .tint(AppTheme.destructive)
                .accessibilityIdentifier("meeting.action.stopRecording")
        case .paused:
            Button(copy("meeting.action.continueRecording", fallback: "계속 녹음")) {
                do {
                    try coordinator.resume()
                } catch {
                    coordinator.reportFailure(error)
                }
            }
            .accessibilityIdentifier("meeting.action.continueRecording")
            Button(copy("meeting.action.stopRecording", fallback: "녹음 종료")) { beginStopping() }
                .tint(AppTheme.destructive)
                .accessibilityIdentifier("meeting.action.stopRecording")
        case .stopping, .finalizingTranscript, .extractingActions:
            VStack(alignment: .leading, spacing: 6) {
                ProgressView()
                Text(coordinator.finalizationDetail.isEmpty
                     ? copy("meeting.processing.finalizing", fallback: "회의를 정리하는 중")
                     : coordinator.finalizationDetail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        default:
            Button { showingDisclosure = true } label: {
                Label(copy("녹음 시작", fallback: "녹음 시작"), systemImage: "mic.fill")
                    .fontWeight(.semibold)
                    .frame(minHeight: 32)
            }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.primaryActionFill)
                .foregroundStyle(AppTheme.onAccent)
                .accessibilityIdentifier("meeting.action.startRecording")
                .disabled(sourceChangeInProgress || finalizingCaptureID != nil || importingMeetingID != nil
                          || processingReporter.isBusy || diarizingMeetingID != nil || !consentAccepted
                          || (automaticLanguageDetection ? !automaticDetectionAvailable : languageTag.isEmpty)
                          || (!microphoneRequested && !appAudioRequested && !outputAudioRequested))
        }
    }

    private func startRecording() {
        guard meetingScreenVisible, consentAccepted, pendingStartTask == nil,
              finalizingCaptureID == nil, !sourceChangeInProgress, microphoneRequested || appAudioRequested || outputAudioRequested,
              automaticLanguageDetection ? automaticDetectionAvailable : !languageTag.isEmpty else { return }
        sourceChangeInProgress = true
        let chosenLanguages = (source: automaticLanguageDetection ? "" : languageTag,
                               summary: summaryLanguageTag, automatic: automaticLanguageDetection)
        recordingLanguages = chosenLanguages
        let id = UUID().uuidString.lowercased()
        interruptedSpeakerMeetingID = nil
        currentMeetingID = id
        pendingStartID = id
        processingReporter.reset()
        if let service = userVocabulary?.service {
            coordinator.setVocabularySnapshotProvider { await service.snapshot() }
        }
        pendingStartTask = Task {
            do {
                let appleSupported = chosenLanguages.automatic ? false
                    : await MeetingTranscriptionLanguages.supportsApple(chosenLanguages.source)
                let offlineInstalled = await MeetingWhisperModelStore.shared.isInstalled()
                let offlineEnabled = settings.meetingAdvancedTranscriptionEnabled && offlineInstalled
                let deferred = chosenLanguages.automatic || !settings.meetingLiveTranscriptionEnabled
                    || (!appleSupported && offlineEnabled)
                if chosenLanguages.automatic {
                    guard offlineEnabled else {
                        coordinator.reportFailure(MeetingLanguageCopy.automaticRequiresWhisper)
                        throw CancellationError()
                    }
                } else {
                    guard appleSupported || offlineEnabled else {
                        throw MeetingTranscriptionError.unsupportedLocale(chosenLanguages.source)
                    }
                }
                try Task.checkCancellation()
                try await coordinator.start(
                    meetingID: id, languageTag: chosenLanguages.source,
                    microphoneEnabled: microphoneRequested,
                    appAudioEnabled: appAudioRequested,
                    consentConfirmed: consentAccepted, summaryLanguageTag: chosenLanguages.summary,
                    deferTranscription: deferred,
                    automaticLanguageDetection: chosenLanguages.automatic,
                    outputAudioEnabled: outputAudioRequested, outputProcessID: detectedProcessID,
                    outputProcessName: detectedProcessName
                )
                if Task.isCancelled || !consentAccepted || !meetingScreenVisible {
                    await coordinator.cancel()
                    throw CancellationError()
                }
            } catch is CancellationError {
                // Consent withdrawal and dismissal are normal startup exits.
            } catch {
                if !Task.isCancelled, currentMeetingID == id { coordinator.reportFailure(error) }
            }
            guard pendingStartID == id else { return }
            if Task.isCancelled || !consentAccepted || !meetingScreenVisible || coordinator.status != .recording {
                if currentMeetingID == id, finalizingCaptureID != id { currentMeetingID = nil }
            }
            pendingStartTask = nil
            pendingStartID = nil
            sourceChangeInProgress = false
        }
    }

    private func cancelPendingStart() {
        guard let pendingStartTask else { return }
        // Startup may have opened the source router before its final hardware/route await.
        // Pause closes the capture gate synchronously while cancellation unwinds it.
        if coordinator.status == .recording { coordinator.pause() }
        pendingStartTask.cancel()
        if currentMeetingID == pendingStartID { currentMeetingID = nil }
        // Hold the start slot until the coordinator finishes cleaning up.
    }

    private func beginStopping() {
        guard let id = currentMeetingID, finalizingCaptureID == nil else { return }
        finalizingCaptureID = id
        stopTasks[id] = Task {
            await stopRecording(meetingID: id)
            stopTasks[id] = nil
        }
    }

    private func releaseCapture(_ id: String) {
        if finalizingCaptureID == id { finalizingCaptureID = nil }
        if currentMeetingID == id {
            currentMeetingID = nil
            consentAccepted = false
        }
    }


    private func stopRecording(meetingID id: String) async {
        let captureEnabledAtStart = coordinator.recordingDiarizationEnabled
        let deferred = coordinator.recordingDefersTranscription
        let automatic = recordingLanguages?.automatic == true
        defer { releaseCapture(id) }
        let parent: MeetingRecord
        let records: [MeetingRecord]
        do {
            let artifact = try await coordinator.stopCapture()
            guard currentMeetingID == id, artifact.meetingID == id else { return }
            parent = try MeetingInitialCapturePersister.persist(
                artifact: artifact, languageTag: recordingLanguages?.source ?? languageTag,
                timezoneIdentifier: TimeZone.current.identifier,
                summaryLanguageTag: recordingLanguages?.summary ?? summaryLanguageTag,
                deferredTranscription: deferred || automatic, automaticLanguageDetection: automatic, in: modelContext
            )
            records = try MeetingAudioTrackStore.tracks(for: parent, in: modelContext)
        } catch {
            await coordinator.failFinalization(error)
            return
        }
        // Keep the parent and ALL source namespaces protected across queued
        // post-capture passes, including the gap after capture finalization.
        let cloudProtection = MeetingCloudSyncProtection.begin(
            meetingIDs: Set([parent.meetingID] + records.map(\.meetingID)))
        defer { MeetingCloudSyncProtection.end(cloudProtection) }
        // Capture the persisted provisional bases before any suspended analyzer
        // can race a manual edit. A changed child is superseded independently.
        let bases = Dictionary(uniqueKeysWithValues: records.map { ($0.meetingID, $0.resultData) })
        if Task.isCancelled {
            await coordinator.failFinalization(CancellationError())
            return
        }
        var finalizationFailure: Error?
        do { try await coordinator.finalizeTranscript() }
        catch {
            finalizationFailure = error
            await coordinator.failFinalization(error)
        }
        if Task.isCancelled {
            await coordinator.failFinalization(CancellationError())
            return
        }

        var processable = [MeetingRecord]()
        for record in records {
            guard isCurrent(record), let expectedData = bases[record.meetingID] else { continue }
            if deferred || automatic {
                guard record.resultData == expectedData else { continue }
                processable.append(record)
                continue
            }
            do {
                let baseline = try coordinator.transcriptionResult(for: record.meetingID)
                let failure = coordinator.transcriptionFailure(for: record.meetingID) ?? finalizationFailure
                if let error = coordinator.transcriptionFinalizationFailure(for: record.meetingID) ?? finalizationFailure {
                    coordinator.reportFailure(error)
                }
                let committed = try MeetingCaptureTranscriptPersister.persist(
                    record: record, baseline: baseline, failed: failure != nil,
                    expectedResultData: expectedData, in: modelContext)
                clearCaptureRecovery(meetingID: record.meetingID)
                if committed { processable.append(record) }
            } catch {
                // Keep this child's recovery marker. Siblings still commit.
                coordinator.reportFailure(copy("meeting.error.saveRecord", fallback: "회의 기록 저장에 실패했습니다. 저장 재시도"))
            }
        }
        refreshTrackGroup(parent)
        coordinator.completeFinalization()

        let queuedBases = Dictionary(uniqueKeysWithValues: processable.map { ($0.meetingID, $0.persistenceSnapshot()) })
        let offlineRequested: Bool
        if automatic {
            offlineRequested = true
        } else {
            offlineRequested = settings.meetingAdvancedTranscriptionEnabled
                ? await MeetingWhisperModelStore.shared.isInstalled() : false
        }
        processingOfflineTranscription = offlineRequested
        // Run one saved-audio pass at a time after capture releases its resources.
        for record in processable {
            guard !Task.isCancelled else { break }
            guard let queuedSource = queuedBases[record.meetingID],
                  isCurrent(record), record.persistenceSnapshot() == queuedSource else { continue }
            var expectedSource = queuedSource
            let hadSavedAudioBase = record.asrSource == .savedAudio
            if offlineRequested {
                do {
                    let outcome = try await MeetingOfflineTranscriptionOrchestrator().run(
                        record: record, context: modelContext, expectedSource: expectedSource,
                        reporter: processingReporter)
                    processingReporter.set(.idle)
                    guard outcome == .committed else { continue }
                    if hadSavedAudioBase { clearCaptureRecovery(meetingID: record.meetingID) }
                } catch {
                    processingReporter.reset()
                    if Task.isCancelled || error is CancellationError { break }
                    coordinator.reportFailure(error, message: offlineFailureMessage(for: record))
                    if !hadSavedAudioBase || automatic {
                        clearCaptureRecovery(meetingID: record.meetingID)
                    }
                    if hadSavedAudioBase, record.status == .transcriptFinalizationFailed {
                        let latestSource = record.persistenceSnapshot()
                        if latestSource.resultData == expectedSource.resultData,
                           latestSource.manifestData == expectedSource.manifestData {
                            expectedSource = latestSource
                        }
                    }
                }
            }
            if !automatic, record.asrSource == .savedAudio,
               record.status == .transcriptFinalizationFailed {
                do {
                    guard try await retranscribeSavedAudioWithApple(record, expectedSource: expectedSource) else {
                        refreshTrackGroup(parent)
                        continue
                    }
                    clearCaptureRecovery(meetingID: record.meetingID)
                } catch {
                    processingReporter.reset()
                    if Task.isCancelled || error is CancellationError { break }
                    coordinator.reportFailure(error)
                    clearCaptureRecovery(meetingID: record.meetingID)
                    refreshTrackGroup(parent)
                    continue
                }
            }
            guard !Task.isCancelled, isCurrent(record), record.status == .ready else {
                refreshTrackGroup(parent)
                continue
            }
            await processCapturedTrack(record, captureEnabledAtStart: captureEnabledAtStart)
            refreshTrackGroup(parent)
        }
        processingReporter.reset()
        refreshTrackGroup(parent)
        guard !Task.isCancelled, isCurrent(parent) else { return }
        guard case .providers(let providers) = BetaFeaturePolicy().routingDecision(for: .meetingAnalysis),
              providers.contains(where: { provider in
                  switch provider {
                  case .foundationModels: FoundationModelsService.isAvailable
                  case .onDevice: OnDeviceLLMService.shared.isModelLoaded
                  default: false
                  }
              }) else { return }
        do {
            if try MeetingGroupSummaryService.canGenerate(parent: parent, in: modelContext),
               try !MeetingGroupSummaryService.isSummaryCurrent(parent: parent, in: modelContext) {
                _ = try await MeetingGroupSummaryService.generate(parent: parent, in: modelContext)
            }
        } catch is CancellationError { return }
        catch { coordinator.reportFailure(error) }
    }

    private func offlineFailureMessage(for record: MeetingRecord) -> String {
        if record.status == .ready, record.result?.segments.isEmpty == false {
            return copy("meeting.error.offlineRetained", fallback: AppLanguage.current == .english
                ? "Saved-audio transcription failed. The recording and earlier transcript are safe. Enabled follow-up processing will use that transcript. You can retry offline transcription from the meeting menu."
                : "저장 음성의 오프라인 전사에 실패했습니다. 녹음과 기존 전사는 보존되어 있으며, 활성화된 후속 처리는 기존 전사를 사용합니다. 회의 메뉴에서 오프라인 전사를 다시 시도할 수 있습니다.")
        }
        return copy("meeting.error.offlineAudioSaved", fallback: AppLanguage.current == .english
            ? "Offline transcription failed. The audio is saved, but a complete transcript is not available yet. Retry from the meeting menu."
            : "오프라인 전사에 실패했습니다. 음성은 저장되어 있지만 완성된 전사는 아직 없습니다. 회의 메뉴에서 전사를 다시 시도하세요.")
    }
    private func retranscribeSavedAudioWithApple(
        _ record: MeetingRecord,
        expectedSource: MeetingRecord.PersistenceSnapshot
    ) async throws -> Bool {
        processingOfflineTranscription = false
        return try await MeetingTranscriptRetryService().retranscribeAndCommit(
            record: record, context: modelContext, expectedSource: expectedSource,
            reporter: processingReporter
        )
    }


    private func clearCaptureRecovery(meetingID: String) {
        do {
            try MeetingCaptureRecoveryStore.remove(meetingID: meetingID)
            coordinator.acknowledgeRecoveredCapture(meetingID: meetingID)
        } catch {
            coordinator.reportFailure(copy("meeting.error.cleanupRecovery", fallback: "회의 복구 표시를 정리하지 못했습니다. 다음 실행에서 다시 확인합니다."))
        }
    }

    private func isCurrent(_ record: MeetingRecord) -> Bool {
        let id = record.meetingID
        return (try? modelContext.fetch(FetchDescriptor<MeetingRecord>(predicate: #Predicate { $0.meetingID == id })).first)?
            .persistentModelID == record.persistentModelID
    }

    private func refreshTrackGroup(_ parent: MeetingRecord) {
        guard isCurrent(parent) else { return }
        do { try MeetingAudioTrackStore.refresh(parent: parent, in: modelContext) }
        catch { coordinator.reportFailure(copy("meeting.error.saveRecord", fallback: "회의 기록 저장에 실패했습니다. 저장 재시도")) }
    }

    private func processCapturedTrack(_ record: MeetingRecord, captureEnabledAtStart: Bool) async {
        // Stable speaker labels before AI proofreading and summary: the live model
        // is already released, so only the final-pass model is resident here.
        if captureEnabledAtStart {
            diarizingMeetingID = record.meetingID
            isCancellingSpeakers = false
            let speakerTask = Task {
                try await MeetingDiarizationPostProcessor.run(
                    record: record,
                    context: modelContext,
                    liveTimeline: coordinator.liveTimeline(for: record.meetingID),
                    captureEnabledAtStart: captureEnabledAtStart
                )
            }
            speakerPassTask = speakerTask
            let outcome: MeetingDiarizationPostProcessor.Outcome
            do {
                outcome = try await speakerTask.value
            } catch {
                outcome = .failed(.inferenceFailed)
            }
            speakerPassTask = nil
            diarizingMeetingID = nil
            isCancellingSpeakers = false
            interruptedSpeakerMeetingID = outcome == .interrupted ? record.meetingID : nil
            if let message = outcome.userMessage { coordinator.reportFailure(message) }
        }

        guard !Task.isCancelled, isCurrent(record) else { return }
        do {
            _ = try await MeetingPostProcessor.refineAndAnalyze(
                record: record,
                context: modelContext,
                allowRefine: SettingsStore.shared.meetingAutoRefineEnabled,
                allowModelLoad: false,
                reporter: processingReporter,
                dependencies: makeVocabularyMeetingDependencies(userVocabulary?.service)
            )
        } catch MeetingPostProcessor.Failure.superseded {
            processingReporter.reset()
        } catch is CancellationError {
            processingReporter.reset()
        } catch {
            coordinator.reportFailure(
                copy(
                    "meeting.error.processingSave",
                    fallback: "AI 검수 또는 요약을 저장하지 못했습니다. 회의 상단의 다시 정리 메뉴에서 다시 시도할 수 있습니다."
                )
            )
        }
    }

    private func persistPendingCaptureRecoveries() async {
        let scan = MeetingCaptureRecoveryStore.scan()
        var recoveredIDs = [String]()
        // Establish every readable child before any model await exposes the
        // group to navigation/export or lets deletion invalidate cached journals.
        for recovery in scan.recoveries {
            if let currentMeetingID,
               recovery.parentMeetingID == currentMeetingID || recovery.meetingID == currentMeetingID { continue }
            do {
                try MeetingCaptureRecoveryPersister.persist(recovery, in: modelContext)
                coordinator.acknowledgeRecoveredCapture(meetingID: recovery.meetingID)
                recoveredIDs.append(recovery.meetingID)
            } catch {
                coordinator.reportFailure(copy("meeting.error.recoverySave", fallback: "복구한 회의 저장에 실패했습니다. 저장 재시도"))
            }
        }
        let queuedRecoveryBases = recoveredIDs.reduce(into: [String: MeetingRecord.PersistenceSnapshot]()) { snapshots, id in
            if let record = try? modelContext.fetch(FetchDescriptor<MeetingRecord>(predicate: #Predicate { $0.meetingID == id })).first {
                snapshots[id] = record.persistenceSnapshot()
            }
        }
        let offlineRequested = settings.meetingAdvancedTranscriptionEnabled
            ? await MeetingWhisperModelStore.shared.isInstalled() : false
        for id in recoveredIDs {
            guard !Task.isCancelled else { break }
            do {
                let descriptor = FetchDescriptor<MeetingRecord>(predicate: #Predicate { $0.meetingID == id })
                guard let record = try modelContext.fetch(descriptor).first,
                      record.status == .transcriptFinalizationFailed,
                      let expectedSource = queuedRecoveryBases[id],
                      record.persistenceSnapshot() == expectedSource else { continue }
                let useOffline = offlineRequested || record.automaticLanguageDetection
                processingOfflineTranscription = useOffline
                let committed: Bool
                if useOffline {
                    let outcome = try await MeetingOfflineTranscriptionOrchestrator().run(
                        record: record, context: modelContext, expectedSource: expectedSource,
                        reporter: processingReporter)
                    committed = outcome == .committed
                } else if record.asrSource == .savedAudio {
                    committed = try await retranscribeSavedAudioWithApple(record, expectedSource: expectedSource)
                } else {
                    continue
                }
                processingReporter.set(.idle)
                guard committed else { continue }
                clearCaptureRecovery(meetingID: record.meetingID)
                try MeetingAudioTrackStore.refreshParent(of: record, in: modelContext)
                await processCapturedTrack(record, captureEnabledAtStart: settings.effectiveMeetingDiarizationEnabled)
                try MeetingAudioTrackStore.refreshParent(of: record, in: modelContext)
            } catch {
                processingReporter.reset()
                if Task.isCancelled || error is CancellationError { break }
                coordinator.reportFailure(copy("meeting.error.recoverySave", fallback: "복구한 회의 저장에 실패했습니다. 저장 재시도"))
                clearCaptureRecovery(meetingID: id)
            }
        }
        if !scan.unreadableMarkerNames.isEmpty {
            coordinator.reportFailure(copy("meeting.error.unreadableRecovery", fallback: "복구할 수 없는 회의 녹음이 있어 원본 파일을 보존했습니다."))
        }
    }

    private func deleteMeetings(at offsets: IndexSet) {
        requestMeetingDeletion(ids: offsets.compactMap { meetings.indices.contains($0) ? meetings[$0].meetingID : nil })
    }

    private func requestMeetingDeletion(ids: [String]) {
        guard !meetingManagementUnavailable, !showingDeleteConfirmation, !ids.isEmpty else { return }
        pendingDeleteMeetingIDs = ids
        showingDeleteConfirmation = true
    }

    private func deleteConfirmedMeetings(ids: [String]) {
        guard !meetingManagementUnavailable, !ids.isEmpty else { return }
        isDeletingMeetings = true
        Task { @MainActor in
            defer { isDeletingMeetings = false }
            for id in ids {
                let meeting: MeetingRecord
                do {
                    var descriptor = FetchDescriptor<MeetingRecord>(predicate: #Predicate {
                        $0.meetingID == id && $0.parentMeetingID == nil
                    })
                    descriptor.fetchLimit = 1
                    guard let current = try modelContext.fetch(descriptor).first else { continue }
                    meeting = current
                } catch {
                    coordinator.reportFailure(copy("meeting.audioTrack.deleteFailed", fallback: AppLanguage.current == .english
                        ? "The meeting tracks could not be deleted. Try again." : "회의 트랙을 삭제하지 못했습니다. 다시 시도하세요."))
                    continue
                }
                stopTasks[meeting.meetingID]?.cancel()
                do {
                    let tracks = meeting.isAudioTrackGroup ? try MeetingAudioTrackStore.tracks(for: meeting, in: modelContext) : []
                    for record in tracks + [meeting] {
                        if diarizingMeetingID == record.meetingID { speakerPassTask?.cancel() }
                        await MeetingOfflineTranscriptionOrchestrator.cancel(meetingID: record.meetingID)
                        await MeetingDiarizationPostProcessor.cancel(meetingID: record.meetingID)
                    }
                    // Drain every in-flight child before removing its namespace.
                    if let stopTask = stopTasks[meeting.meetingID] { await stopTask.value }
                } catch {
                    coordinator.reportFailure(copy("meeting.audioTrack.deleteFailed", fallback: AppLanguage.current == .english
                        ? "The meeting tracks could not be deleted. Try again." : "회의 트랙을 삭제하지 못했습니다. 다시 시도하세요."))
                    continue
                }
                if currentMeetingID == meeting.meetingID {
                    if finalizingCaptureID == meeting.meetingID { coordinator.completeFinalization() }
                    await coordinator.cancel()
                    releaseCapture(meeting.meetingID)
                }
                guard isCurrent(meeting) else { continue }
                do { try MeetingAudioTrackDeletion.delete(parent: meeting, in: modelContext) }
                catch {
                    coordinator.reportFailure(copy("meeting.audioTrack.deleteFailed", fallback: AppLanguage.current == .english
                        ? "The meeting tracks could not be deleted. Try again." : "회의 트랙을 삭제하지 못했습니다. 다시 시도하세요."))
                }
            }
        }
    }

    fileprivate static func duration(_ milliseconds: Int64) -> String {
        String(format: "%02lld:%02lld", milliseconds / 60_000, (milliseconds / 1_000) % 60)
    }
}

private struct MeetingLiveTranscriptTurnRow: View, Equatable {
    let turn: MeetingLiveTranscriptTurnDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let source = turn.sourceLabel {
                Text(source).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
            }
            Text(turn.speakerLabel)
                .font(.caption).foregroundStyle(AppTheme.secondaryText)
            HStack(alignment: .firstTextBaseline, spacing: AppTheme.Spacing.compact) {
                Text(turn.text).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let time = turn.time {
                    Text(time)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(.top, turn.isFirst ? 2 : AppTheme.Spacing.item)
        .padding(.bottom, 2)
        .id(turn.id)
        .accessibilityElement(children: .combine)
        .accessibilityValue(turn.accessibilityValue)
        .accessibilityIdentifier("meeting.liveTranscript.\(turn.id.trackID).\(turn.id.localID)")
    }
}

/// Re-renders only its own content when live tracks change, so the parent
/// meeting screen (settings, history rows and their actions) is not rebuilt
/// for every transcription result or progress tick.
private struct MeetingLiveFeedReader<Content: View>: View {
    @ObservedObject var feed: MeetingLiveTracksFeed
    @ViewBuilder let content: ([MeetingLiveCaptureTrack]) -> Content

    var body: some View { content(feed.tracks) }
}

/// Owns the live conversation projection and scroll-follow state. Updating it
/// invalidates this view only, never the parent meeting screen.
private struct MeetingLiveConversationTranscript: View {
    @ObservedObject var feed: MeetingLiveTracksFeed
    /// Owned for the view's lifetime; keeps merged rows between updates.
    @State private var projector = MeetingLiveConversationProjector()
    @State private var turns = [MeetingLiveTranscriptTurnDisplay]()
    @State private var refreshTask: Task<Void, Never>?
    @State private var followsLiveTranscript = true
    @State private var isUserScrolling = false
    @ScaledMetric(relativeTo: .body) private var viewportHeight = 220

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    // Stable turn identity plus equatable value inputs: a new result
                    // re-renders only the turn it changed, not every turn on screen.
                    ForEach(turns) { turn in
                        MeetingLiveTranscriptTurnRow(turn: turn).equatable()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: viewportHeight)
            .clipped()
            .accessibilityIdentifier("meeting.conversation.live")
            .onScrollPhaseChange { _, phase in
                isUserScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY <= 40
            } action: { _, isAtBottom in
                if isUserScrolling { followsLiveTranscript = isAtBottom }
            }
            .onChange(of: turns.last) { _, turn in
                guard followsLiveTranscript, let turn else { return }
                proxy.scrollTo(turn.id, anchor: .bottom)
            }
        }
        .onAppear { scheduleProjection() }
        .onReceive(feed.$tracks) { _ in scheduleProjection() }
        .onDisappear {
            refreshTask?.cancel()
            refreshTask = nil
        }
    }

    private func scheduleProjection() {
        guard refreshTask == nil else { return }
        refreshTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch {
                refreshTask = nil
                return
            }
            if projector.update(feed.tracks) { turns = projector.displays }
            refreshTask = nil
        }
    }
}

private enum MeetingHelpTopic: Identifiable {
    case recordingConsent
    case voiceProcessing
    case autoRefine

    var id: Self { self }

    var title: String {
        let key: String
        let fallback: String
        switch self {
        case .recordingConsent:
            key = "meeting.help.recordingConsent.title"; fallback = "녹음 고지 및 동의"
        case .voiceProcessing:
            key = "meeting.help.voiceProcessing.title"; fallback = "음성 노이즈 감소"
        case .autoRefine:
            key = "meeting.help.autoRefine.title"; fallback = "전사 자동 교정"
        }
        return AppLanguage.localized(key, defaultValue: fallback, language: .current, comment: "Meeting setting help title.")
    }

    var message: String {
        let key: String
        let fallback: String
        switch self {
        case .recordingConsent:
            key = "meeting.help.recordingConsent.message"; fallback = "기본값은 기기 내 처리입니다. 녹음은 이 기기에만 저장되며, 선택한 항목만 할 일 검토함으로 추가됩니다."
        case .voiceProcessing:
            key = "meeting.help.voiceProcessing.message"; fallback = "베타 기능입니다. Apple 음성 처리(에코 제거·잡음 억제)를 적용합니다. 끄면 가공하지 않은 원본 입력으로 녹음합니다."
        case .autoRefine:
            key = "meeting.help.autoRefine.message"; fallback = "녹음 완료·재전사 후 온디바이스 AI(Apple Intelligence)로 전사의 오인식·오탈자를 자동 교정해 요약 품질을 높입니다. 끄면 원문을 그대로 요약합니다."
        }
        return AppLanguage.localized(key, defaultValue: fallback, language: .current, comment: "Meeting setting help message.")
    }
}

/// Re-renders only when the meeting's own stored values change, so the parent screen's
/// recording updates do not re-decode every visible transcript just to read its title.
private struct MeetingHistoryRowLabel: View {
    let meeting: MeetingRecord

    var body: some View {
        let title = meeting.result?.title ?? ""
        VStack(alignment: .leading, spacing: 4) {
            Text(!title.isEmpty ? title : (meeting.importedAudioFileName ?? AppLanguage.localized(
                "meeting.title.untitled", defaultValue: "회의", language: .current, comment: "Meeting user-facing copy.")))
                .font(.body.weight(.medium))
            Text(meeting.updatedAt, format: .dateTime.year().month().day().hour().minute())
                .font(.caption)
                .foregroundStyle(AppTheme.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Observes the 10 Hz recording meter so only these leaves re-render on each tick.
private struct MeetingRecordingElapsedText: View {
    @ObservedObject var meter: MeetingRecordingMeter

    var body: some View {
        Text(MeetingView.duration(meter.elapsedMediaMs))
            .monospacedDigit()
    }
}

private struct MeetingRecordingMeterPanel: View {
    @ObservedObject var meter: MeetingRecordingMeter

    var body: some View {
        if let activity = meter.activity {
            MeetingRecordingWaveformPanel(snapshot: activity)
        }
    }
}

private struct MeetingRecordingLevelBar: View {
    enum Source { case microphone, appAudio }
    @ObservedObject var meter: MeetingRecordingMeter
    let source: Source

    var body: some View {
        ProgressView(value: min(1, sqrt(source == .microphone ? meter.microphoneRMS : meter.appAudioRMS)))
    }
}
