import AppKit
import Observation
import os
import SwiftUI

private struct PendingExternalAction {
    let response: AgentResponse
    let engine: SearchEngine
    let historyID: UUID?
    let session: AgentSession?
}

/// Voice Input and Voice Agent: recording, transcription, the Agent's actions, writing into the focused
/// app, and the overlay that shows them. What only the main window can do goes through the handlers,
/// which `AppState` sets.
@MainActor
@Observable
final class VoiceWorkflow {
    enum AnalyticsEvent { case voiceInput, voiceAgent }
    enum DictationPhase: Equatable {
        case idle, starting, listening, processing, success, copyReady

        /// Recording or waiting on the model. Finished states close on their own or from their card.
        var isCancellable: Bool { self == .starting || self == .listening || self == .processing }
    }

    enum AgentPhase: Equatable {
        case hidden, starting, listening, transcribing, processing, result, copyReady, answerReady

        /// Recording or waiting on the model. Finished states close on their own or from their card.
        var isCancellable: Bool { self == .starting || self == .listening || self == .transcribing || self == .processing }
    }

    private enum Activity {
        case idle
        case dictation(DictationPhase)
        case agent(AgentPhase)
    }

    private var activity: Activity = .idle { didSet { overlayController?.refresh() } }
    var dictationPhase: DictationPhase {
        if case .dictation(let phase) = activity { return phase }
        return .idle
    }
    var agentPhase: AgentPhase {
        if case .agent(let phase) = activity { return phase }
        return .hidden
    }

    var startsPaused = false
    var hasActiveWork: Bool {
        dictationPhase.isCancellable || agentPhase.isCancellable || isWriting || !historyRetries.isEmpty
    }
    var hasUnclaimedResult: Bool {
        if let answerCard { return pendingAction != nil || !answerCard.wasCopied }
        return !pendingCopyText.isEmpty && !hasCopiedPendingText
    }

    /// True while the microphone is capturing for either workflow.
    var isRecording: Bool { dictationPhase == .listening || agentPhase == .listening }
    /// Includes microphone startup so a release, second press or Esc can stop a pending start.
    var dictationIsListening: Bool { dictationPhase == .starting || dictationPhase == .listening }
    var agentIsListening: Bool { agentPhase == .starting || agentPhase == .listening }
    var canPromoteFnTap: Bool { fnTap != nil && dictationIsListening }
    private(set) var contextItems: [ContextItem] = []
    var agentCommand = ""
    private(set) var liveTranscript = ""
    private var refinementTask: Task<DictationRefinement.Outcome, Error>?
    var isRefining: Bool { refinementTask != nil }
    var inputLevel = 0.0
    private(set) var recordingInput: AudioInputSelection?
    private(set) var recordingInputNotice: RecordingInputNotice? {
        didSet {
            if recordingInputNotice != oldValue { overlayController?.refresh() }
        }
    }
    @ObservationIgnored private var inputFeedback = RecordingInputFeedback()
    @ObservationIgnored private var inputFeedbackTask: Task<Void, Never>?
    private struct AnswerCard {
        enum Content {
            case answer(TextTargetSnapshot, historyID: UUID?)
            case action(PendingExternalAction)
        }

        let id = UUID()
        let text: String
        let height: CGFloat
        let content: Content
        var wasCopied = false
        var insertionAttempted = false
        var canShare = true
        var status: String?
    }

    private(set) var pendingCopyText = ""
    private(set) var copyResultID = UUID()
    private(set) var copyNotice: String?
    private(set) var hasCopiedPendingText = false
    private var answerCard: AnswerCard?
    var answerReplacesSelection: Bool {
        guard case .answer(let snapshot, _) = answerCard?.content else { return false }
        return snapshot.hasSelection
    }
    var answerInsertionAttempted: Bool { answerCard?.insertionAttempted == true }
    var pendingAnswerText: String { answerCard?.text ?? "" }
    var answerCardHeight: CGFloat { answerCard?.height ?? OverlayLayout.answerCardHeights.lowerBound }
    var pendingAnswerStatus: String? { answerCard?.status }
    var pendingAction: AgentResponse? { externalAction?.response }
    var pendingSearchEngine: SearchEngine? { externalAction?.engine }

    private var externalAction: PendingExternalAction? {
        guard case .action(let action) = answerCard?.content else { return nil }
        return action
    }
    var resultCanUndo = false
    /// The write can still be verifying delivery or restoring the clipboard after the workflow is cancelled.
    private var writesInFlight = 0
    var isWriting: Bool { writesInFlight > 0 }
    private struct OverlayFeedback {
        let id = UUID()
        let message: String
        let symbol: String
        var buttons: [OverlayButton]
    }

    private var overlayFeedback: OverlayFeedback? { didSet { overlayController?.refresh() } }
    var overlayErrorSymbol: String { overlayFeedback?.symbol ?? "exclamationmark" }
    var overlayError: String? { overlayFeedback?.message }
    /// Buttons after the overlay message, secondary first and primary last; empty for a plain notice.
    var overlayButtons: [OverlayButton] { overlayFeedback?.buttons ?? [] }

    /// The floating overlay; set by `AppState.startSystemServices`, so tests run without one.
    @ObservationIgnored var overlayController: FloatingOverlayController?
    @ObservationIgnored var toastHandler: (@MainActor (_ text: String, _ symbol: String) -> Void)?
    @ObservationIgnored var settingsHandler: (@MainActor (SettingsSection) -> Void)?
    /// Opens the permission guide in the main window.
    @ObservationIgnored var permissionGuideHandler: (@MainActor () -> Void)?
    @ObservationIgnored var analyticsHandler: (@MainActor (AnalyticsEvent, Int) -> Void)?
    /// Runs just before a recording takes the microphone, so the microphone test can let go of it first.
    @ObservationIgnored var captureWillStartHandler: (@MainActor () -> Void)?

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let data: LocalData
    @ObservationIgnored private let isSensitiveInput: @MainActor () -> Bool
    @ObservationIgnored private let systemPermissions: SystemPermissionController
    @ObservationIgnored private let audioCapture: any AudioCapturing
    @ObservationIgnored private let realtimeClient: any RealtimeTranscribing
    @ObservationIgnored private let reasoningClient: any Reasoning
    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private let textInteraction: any TextWriting
    @ObservationIgnored private let actionExecutor: @MainActor (AgentResponse, SearchEngine) async throws -> Void
    @ObservationIgnored private let soundCues = SoundCues()
    @ObservationIgnored private let signposter = OSSignposter.performance
    /// Whether a recording holds the microphone, which the microphone test shares; only the holder cancels it.
    @ObservationIgnored private var holdsMicrophone = false
    @ObservationIgnored private var workflowTask: Task<Void, Never>?
    @ObservationIgnored private var uploadTask: Task<Void, Error>?
    @ObservationIgnored private var chunkContinuation: AsyncStream<Data>.Continuation?
    @ObservationIgnored private var targetSnapshot: TextTargetSnapshot?
    /// Frozen when the target is captured, shared by every network step of the same request.
    private struct Request {
        let apiKey: String
        let configuration: QwenConfiguration
        let recognitionLanguage: RecognitionLanguage
        let autoStop: Bool
        let matchAppTone: Bool
        let continuousConversation: Bool
        let contextSources: Set<ContextItem.Kind>
        let domains: Set<DomainPreset>
        let automaticWriteBack: Bool
        let engine: SearchEngine
        let format: EffectiveDictationFormat
        let cursorContext: DictationCursorContext?
        let transcriptionPrompt: String
        let refinementPrompt: String
    }

    @ObservationIgnored private var activeRequest: Request?
    private enum FnTap {
        case awaitingConfirmation(AsyncStream<Data>?)
        case confirmed
        case finishingOnStart(WorkflowTiming.StopReason)
    }

    /// A tap starts one capture immediately; the second tap can reuse it for Voice Agent.
    @ObservationIgnored private var fnTap: FnTap?
    private var historyRetries: [UUID: Task<Void, Never>] = [:]
    /// Recent Voice Agent turns for continuous conversation. Memory only, so quitting clears them.
    private var sessions: [AgentSession] = []
    @ObservationIgnored private var activeAgentSessions: [AgentSession] = []
    private var lastVerifiedWrite: VerifiedWrite?
    /// Keep the original dictation through Agent revisions, and separately track what Undo reverses.
    @ObservationIgnored private var lastWriteUsage = WriteUsage()
    @ObservationIgnored private var executingActionHistoryID: UUID?
    @ObservationIgnored private var workflowGeneration = 0
    @ObservationIgnored private var realtimeSessionID = UUID()
    @ObservationIgnored private var receivingRealtimeText = false
    @ObservationIgnored private var recordingLimitTask: Task<Void, Never>?
    /// Shortcut to a running microphone for the current recording, for its trace.
    @ObservationIgnored private var micStartDuration: Duration?
    /// How long the current realtime connection took to get ready; nil until it is.
    @ObservationIgnored private var realtimeConnectDuration: Duration?
    /// The trace of the dictation being processed, which late realtime text reports to.
    @ObservationIgnored private var processingTrace: WorkflowTrace?

    /// Keeps every recording under `QwenReasoningClient.maximumAudioBytes`, so streamed dictation
    /// can still fall back to batch recognition and be retried from History.
    private static let recordingLimit: Duration = .seconds(210)
    private static let recordingLimitWarning: Duration = .seconds(15)
    private static let successDisplayDuration: Duration = .seconds(2)

    private struct WriteUsage {
        var origin: DictationUsageReceipt?
        var undo: (receipt: DictationUsageReceipt, wasRemoval: Bool)?
    }

    init(settings: AppSettings, data: LocalData, dependencies: AppState.Dependencies) {
        self.settings = settings
        self.data = data
        audioCapture = dependencies.audioCapture
        realtimeClient = dependencies.realtimeClient
        reasoningClient = dependencies.reasoningClient
        pasteboard = dependencies.pasteboard
        textInteraction = dependencies.textInteraction ?? TextInteraction(pasteboard: dependencies.pasteboard)
        actionExecutor = dependencies.actionExecutor
        systemPermissions = dependencies.systemPermissions
        isSensitiveInput = dependencies.isSensitiveInput
    }

    var hasRecentConversation: Bool {
        if sessions.contains(where: { $0.expiresAt > .now }) { return true }
        guard let lastVerifiedWrite else { return false }
        return lastVerifiedWrite.canShare && lastVerifiedWrite.isRecent && !lastVerifiedWrite.text.isEmpty
    }

    func clearRecentConversation() {
        privacyChanged(.agent)
    }

    /// Undo keeps its local target. A closed privacy scope must never feed a later request.
    func privacyChanged(_ change: AppSettings.VoicePrivacyChange) {
        if change == .account {
            for task in historyRetries.values { task.cancel() }
        }
        if change != .cursor {
            sessions = []
            activeAgentSessions = []
            contextItems = []
            lastVerifiedWrite?.canShare = false
            answerCard?.canShare = false
        }
        let stopAgent = change != .cursor && (agentPhase.isCancellable || pendingAction != nil)
        let stopDictation = change != .agent && dictationPhase.isCancellable
        guard stopAgent || stopDictation else { return }
        cancelWorkflow()
        playStopCueIfRecording()
        activity = .idle
        showOverlayFeedback(localized("Settings changed. Start again."), symbol: "hand.raised")
    }

    func prepareMicrophone() {
        audioCapture.prepare()
    }

    func startDictation() {
        beginVoiceWorkflow(mode: .dictation)
    }

    func startFnTapDictation() {
        beginVoiceWorkflow(mode: .dictation, pendingFnTap: true)
    }

    func confirmFnTapDictation() {
        guard case .awaitingConfirmation(let chunks) = fnTap else { return }
        fnTap = .confirmed
        guard targetSnapshot?.hasDictationTarget == true else {
            cancelWorkflow()
            handleWorkflowError(TextInteractionError.noFocusedElement, agent: false)
            return
        }
        if dictationPhase == .listening, let chunks {
            connectRealtime(streaming: chunks, generation: workflowGeneration)
        }
    }

    /// Switches the still-running capture to Agent without stopping or restarting the microphone.
    @discardableResult
    func promoteFnTapToAgent() -> Bool {
        guard canPromoteFnTap, let snapshot = targetSnapshot else { return false }
        fnTap = nil
        chunkContinuation?.finish()
        chunkContinuation = nil
        if let uploadTask {
            uploadTask.cancel()
            self.uploadTask = nil
            let session = realtimeSessionID
            Task { [realtimeClient] in await realtimeClient.cancel(session: session) }
        }
        if dictationPhase == .starting {
            activity = .agent(.starting)
            prepareWorkflow(mode: .agent, snapshot: snapshot)
        } else {
            prepareWorkflow(mode: .agent, snapshot: snapshot)
            recordingLimitTask?.cancel()
            activity = .agent(.listening)
            scheduleRecordingLimit(for: .agent)
        }
        return true
    }

    func toggleDictation() {
        if dictationIsListening { finishDictation() }
        else { startDictation() }
    }

    /// Cancel only the optional second pass. Esc still cancels the entire workflow.
    func useFirstDraft() {
        guard dictationPhase == .processing else { return }
        refinementTask?.cancel()
        refinementTask = nil
    }

    func cancelDictation() {
        guard dictationPhase != .idle else { return }
        cancelWorkflow()
        playStopCueIfRecording()
        withAnimation(Motion.snappy) { activity = .idle }
    }

    func finishDictation(reason: WorkflowTiming.StopReason = .manual) {
        guard dictationPhase == .listening else {
            guard dictationPhase == .starting else { return }
            if fnTap != nil {
                // The engine may already be recording while its start task is waiting to resume.
                confirmFnTapDictation()
                if dictationPhase == .starting { fnTap = .finishingOnStart(reason) }
            } else {
                cancelDictation()
            }
            return
        }
        if case .awaitingConfirmation = fnTap {
            confirmFnTapDictation()
            guard dictationPhase == .listening else { return }
        }
        guard let request = activeRequest else { cancelDictation(); return }
        let recording = stopRecording()
        let trace = WorkflowTrace(
            mode: .dictation, stopReason: reason, micStart: micStartDuration, connect: realtimeConnectDuration
        )
        processingTrace = trace
        fnTap = nil
        playSoundCue(.stop)
        let historyID = data.beginHistoryEntry(mode: .dictation, recording: recording, snapshot: targetSnapshot)
        let snapshot = targetSnapshot
        activeRequest = nil
        let upload = uploadTask
        let realtimeSession = realtimeSessionID
        targetSnapshot = nil
        let generation = workflowGeneration
        withAnimation(Motion.snappy) { activity = .dictation(.processing) }
        workflowTask = Task { [weak self] in
            await self?.completeDictation(
                recording, historyID: historyID, snapshot: snapshot,
                upload: upload, realtimeSession: realtimeSession, request: request,
                trace: trace, generation: generation
            )
        }
    }

    func startAgent() {
        if agentIsListening {
            finishAgentListening()
            return
        }
        beginVoiceWorkflow(mode: .agent)
    }

    func removeContextItem(_ item: ContextItem) {
        guard contextItems.contains(where: { $0.id == item.id }) else { return }
        contextItems.removeAll { $0.id == item.id }
        if item.kind == .selectedText, let targetSnapshot,
           lastVerifiedWrite?.overlapsSelection(in: targetSnapshot) == true {
            contextItems.removeAll { $0.kind == .previousOutput }
        }
    }

    func finishAgentListening(reason: WorkflowTiming.StopReason = .manual) {
        guard agentPhase == .listening else {
            // Stopped before the microphone opened, so nothing was recorded.
            if agentPhase == .starting { dismissAgent() }
            return
        }
        guard let request = activeRequest else { dismissAgent(); return }
        let recording = stopRecording()
        let trace = WorkflowTrace(mode: .agent, stopReason: reason, micStart: micStartDuration, connect: nil)
        playSoundCue(.stop)
        let historyID = data.beginHistoryEntry(mode: .agent, recording: recording, snapshot: targetSnapshot)
        let snapshot = targetSnapshot
        let context = contextItems
        let conversation = activeAgentSessions
        contextItems = []
        activeRequest = nil
        targetSnapshot = nil
        activeAgentSessions = []
        let generation = workflowGeneration
        withAnimation(Motion.snappy) { activity = .agent(.transcribing) }
        workflowTask = Task { [weak self] in
            await self?.processAgentRecording(
                recording, historyID: historyID, snapshot: snapshot,
                context: context, conversation: conversation,
                request: request, trace: trace, generation: generation
            )
        }
    }

    func dismissAgent() {
        guard agentPhase != .hidden, !(agentPhase == .answerReady && isWriting) else { return }
        cancelWorkflow()
        playStopCueIfRecording()
        withAnimation(Motion.snappy) { activity = .idle }
    }

    func cancelActiveVoiceWorkflow() {
        guard dictationPhase.isCancellable || agentPhase.isCancellable else { return }
        cancelWorkflow()
        playStopCueIfRecording()
        withAnimation(Motion.snappy) { activity = .idle }
    }

    func copyPendingText() {
        guard !pendingCopyText.isEmpty else { return }
        hasCopiedPendingText = copyToPasteboard(pendingCopyText)
    }

    private func copyToPasteboard(_ text: String) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    private func write(_ text: String, to target: TextTargetSnapshot) async throws -> TextWriteOutcome {
        writesInFlight += 1
        defer { writesInFlight -= 1 }
        return try await textInteraction.write(text, to: target)
    }

    var canUndoLastWrite: Bool { lastVerifiedWrite != nil }

    func undoLastWrite() async {
        guard !startsPaused else { return }
        guard !isWriting, let lastVerifiedWrite else { return }
        let generation = workflowGeneration
        let usageAdjustment = lastWriteUsage.undo
        do {
            let replacement = try textInteraction.replacementSnapshot(for: lastVerifiedWrite, matching: nil)
            let outcome = try await write(lastVerifiedWrite.target.selectedText, to: replacement)
            if outcome == .verified, let adjustment = usageAdjustment {
                data.adjustDictationUsage(adjustment.receipt, subtract: !adjustment.wasRemoval)
            }
            guard self.lastVerifiedWrite?.id == lastVerifiedWrite.id else { return }
            lastWriteUsage = WriteUsage()
            self.lastVerifiedWrite = nil
            guard generation == workflowGeneration else { return }
            if dictationPhase == .success || agentPhase == .result { activity = .idle }
            showOverlayFeedback(
                outcome == .verified
                    ? localized("Undone")
                    : localized("Tried to undo. Check the text."),
                symbol: "arrow.uturn.backward"
            )
        } catch {
            if generation == workflowGeneration, self.lastVerifiedWrite?.id == lastVerifiedWrite.id {
                showOverlayFeedback(
                    localized("Can’t undo. The text changed, or this app doesn’t support it."),
                    symbol: "exclamationmark.triangle"
                )
            }
        }
    }

    func dismissAnswer() {
        guard agentPhase == .answerReady, !isWriting else { return }
        if let externalAction { data.updateHistory(externalAction.historyID, status: .cancelled) }
        answerCard = nil
        activity = .idle
    }

    func copyAnswer() {
        guard !isWriting, var card = answerCard, !card.text.isEmpty, copyToPasteboard(card.text) else { return }
        card.wasCopied = true
        card.status = pendingAction == nil ? localized("Answer copied") : localized("Copied")
        answerCard = card
    }

    func confirmPendingAction() {
        guard !startsPaused, let pendingExternalAction = externalAction else { return }
        let action = pendingExternalAction.response
        let historyID = pendingExternalAction.historyID
        let session = pendingExternalAction.session
        answerCard = nil
        data.updateHistory(historyID, status: .processing)
        executingActionHistoryID = historyID
        let generation = workflowGeneration
        let engine = pendingExternalAction.engine
        agentCommand = action.intent ?? action.action.title
        withAnimation(Motion.panel) { activity = .agent(.processing) }
        // Stored as the workflow so the pill's cancel button stops a running shortcut.
        workflowTask = Task { [weak self] in
            guard let self else { return }
            do {
                try Task.checkCancellation()
                try await self.actionExecutor(action, engine)
                guard generation == self.workflowGeneration else { return }
                self.data.updateHistory(historyID, status: .completed)
                self.data.recordAgentUsage(action)
                self.analyticsHandler?(.voiceAgent, 0)
                if let session { self.sessions = AgentSession.appending(session, to: self.sessions) }
                self.executingActionHistoryID = nil
                await self.showAgentResult(generation: generation)
            } catch {
                // A cancel bumps the generation first, so only real failures get past this guard.
                guard generation == self.workflowGeneration else { return }
                self.executingActionHistoryID = nil
                self.finishFailedWorkflow(error, historyID: historyID, agent: true, generation: generation)
            }
        }
    }

    func insertAnswer() async {
        guard !startsPaused else { return }
        guard !isWriting, let card = answerCard, !card.insertionAttempted,
              case .answer(let snapshot, let historyID) = card.content else { return }
        let answer = card.text
        do {
            let outcome = try await write(answer, to: snapshot)
            data.recordAnswerInsertion(outcome, historyID: historyID)
            guard answerCard?.id == card.id else { return }
            lastWriteUsage = WriteUsage()
            guard outcome == .verified else {
                lastVerifiedWrite = nil
                answerCard?.insertionAttempted = true
                answerCard?.status = localized("Tried to insert. Check the text.")
                return
            }
            lastVerifiedWrite = VerifiedWrite(target: snapshot, text: answer, canShare: answerCard?.canShare == true)
            dismissAnswer()
            showOverlayFeedback(localized("Inserted"), symbol: "checkmark")
        } catch {
            if answerCard?.id == card.id {
                answerCard?.insertionAttempted = true
                answerCard?.status = (error as? TextInteractionError) == .pasteboardChanged
                    ? TextInteractionError.pasteboardChanged.localizedDescription
                    : localized("The text field changed. Copy the answer instead.")
            }
        }
    }

    func dismissCopiedResult(id: UUID) {
        guard hasCopiedPendingText, copyResultID == id else { return }
        dismissCopyFallback()
    }

    func dismissCopyFallback() {
        guard dictationPhase == .copyReady || agentPhase == .copyReady else { return }
        cancelWorkflow()
        activity = .idle
    }

    func retryDictation(_ id: UUID) async {
        guard !startsPaused, !Task.isCancelled, historyRetries[id] == nil else { return }
        guard let index = data.historyEntries.firstIndex(where: { $0.id == id }),
              data.historyEntries[index].canRetryTranscription else { return }
        let entry = data.historyEntries[index]
        guard !settings.apiKey.isEmpty else {
            showToast(QwenError.missingConfiguration.localizedDescription, symbol: "key.fill")
            return
        }
        let request = makeRequest(for: nil, mode: .dictation)
        data.historyEntries[index].status = .processing
        data.historyEntries[index].errorMessage = nil
        let retry = Task { await self.retry(entry, request: request) }
        historyRetries[id] = retry
        defer { historyRetries[id] = nil }
        await withTaskCancellationHandler { await retry.value } onCancel: { retry.cancel() }
    }

    private func retry(_ entry: HistoryEntry, request: Request) async {
        let id = entry.id
        let format = request.format
        do {
            let wav = try await data.audio(for: entry)
            try Task.checkCancellation()
            let result = try await reasoningClient.transcribeAudio(
                apiKey: request.apiKey,
                configuration: request.configuration,
                wav: wav,
                recognitionLanguage: request.recognitionLanguage,
                numberFormat: format.numberFormat,
                cleanup: format.cleanup,
                structure: format.structure,
                // A retry lands in History, not in an app, so there is no tone to match
                // and no cursor whose text could help.
                targetApp: nil,
                keepEndingPunctuation: format.keepEndingPunctuation,
                expressionPreference: "",
                cursorContext: nil,
                memoryPrompt: request.transcriptionPrompt
            )
            try Task.checkCancellation()
            // Refined like the dictation it replays, with the same History-only settings as above:
            // no app, so no tone and no expression preference.
            let cleaned = try await refined(
                SpeechDisfluencyCleaner.dictation(result, mode: format.cleanup),
                request: request, targetApp: nil
            )
            try Task.checkCancellation()
            let output = format.keepEndingPunctuation
                ? cleaned : SpeechDisfluencyCleaner.withoutEndingPunctuation(cleaned)
            data.updateHistory(id, input: cleaned, output: output, status: .completed)
            showToast(localized("Transcribed again"), symbol: "checkmark")
        } catch is CancellationError {
            data.updateHistory(id, status: .cancelled)
        } catch {
            if Task.isCancelled { data.updateHistory(id, status: .cancelled) }
            else { data.updateHistory(id, status: .failed, errorMessage: localizedError(error)) }
        }
    }

    private enum VoiceWorkflowMode: Sendable { case dictation, agent }

    private func beginVoiceWorkflow(mode: VoiceWorkflowMode, pendingFnTap: Bool = false) {
        guard !startsPaused, !isWriting else { return }
        guard !hasUnclaimedResult else {
            overlayController?.resetAnchor()
            overlayController?.refresh()
            let reminder = localized("Finish or close the current result first.")
            if let card = answerCard {
                if !card.insertionAttempted { answerCard?.status = reminder }
            } else { showOverlayFeedback(reminder, symbol: "hand.raised") }
            return
        }
        cancelWorkflow()
        activity = .idle
        // Shortcuts usually fire from another app, so explain on the overlay and open the fix.
        guard systemPermissions.microphoneStatus == .authorized else {
            showOverlayFeedback(localized("Allow microphone access first"), symbol: "mic.slash", duration: .seconds(4))
            showPermissionGuide()
            return
        }
        guard !settings.apiKey.isEmpty else {
            let message = QwenError.missingConfiguration.localizedDescription
            showOverlayFeedback(message, symbol: "key.fill", duration: .seconds(4))
            showSettings(section: .qwen)
            showToast(message, symbol: "key.fill")
            return
        }
        // A hard block: the microphone must not even turn on in a password field or manager.
        // `captureTarget` still checks the focused element for a secure text field.
        guard !isSensitiveInput() else {
            handleWorkflowError(TextInteractionError.sensitiveTarget, agent: mode == .agent)
            return
        }
        overlayController?.resetAnchor()
        let generation = workflowGeneration
        let pressed = ContinuousClock.now
        micStartDuration = nil
        realtimeConnectDuration = nil
        let pillInterval = signposter.beginInterval("Fn to Pill", id: signposter.makeSignpostID())
        // Buffer realtime audio while the connection is established after the microphone opens.
        let chunks: AsyncStream<Data>?
        let onChunk: @Sendable (Data) -> Void
        if mode == .dictation && settings.configuration.realtimeURL != nil {
            let (stream, continuation) = AsyncStream<Data>.makeStream()
            chunks = stream
            chunkContinuation = continuation
            onChunk = { continuation.yield($0) }
        } else {
            chunks = nil
            onChunk = { _ in }
        }
        fnTap = pendingFnTap ? .awaitingConfirmation(chunks) : nil
        var engineStart: Task<Void, Error>?
        do {
            let snapshot = try signposter.withIntervalSignpost("captureTarget") {
                try textInteraction.captureTarget(
                    requiringWindow: mode == .dictation && !pendingFnTap,
                    includingCaretFrame: settings.overlayPlacement == .caret,
                    onSafeTarget: {
                        // The secure-field and target checks have passed. Start the engine on its
                        // queue while Accessibility reads the remaining target details.
                        captureWillStartHandler?()
                        engineStart = startAudioCapture(for: mode, onChunk: onChunk)
                        // The pill can appear before optional Accessibility reads finish.
                        activity = mode == .agent ? .agent(.starting) : .dictation(.starting)
                    }
                )
            }
            guard generation == workflowGeneration else {
                signposter.endInterval("Fn to Pill", pillInterval)
                return
            }
            guard !snapshot.isSensitive else { throw TextInteractionError.sensitiveTarget }
            overlayController?.anchor(to: snapshot)
            prepareWorkflow(mode: mode, snapshot: snapshot)
            Log.workflow.notice(
                "\(String(describing: mode), privacy: .public) started: bundle=\(snapshot.bundleID, privacy: .public) realtime=\(chunks != nil, privacy: .public) tap=\(pendingFnTap, privacy: .public)"
            )
        } catch {
            signposter.endInterval("Fn to Pill", pillInterval)
            handleWorkflowError(error, agent: mode == .agent)
            return
        }
        guard let engineStart else {
            signposter.endInterval("Fn to Pill", pillInterval)
            handleWorkflowError(AudioCaptureError.microphoneUnavailable, agent: mode == .agent)
            return
        }
        Task { [weak self] in
            let started = await engineStart.result
            // Whatever bumped the generation also cancelled the capture, which stopped this engine.
            guard let self else { return }
            guard generation == self.workflowGeneration else {
                self.signposter.endInterval("Fn to Pill", pillInterval)
                return
            }
            let activeMode: VoiceWorkflowMode = self.agentPhase == .starting ? .agent : .dictation
            do {
                try started.get()
            } catch {
                self.signposter.endInterval("Fn to Pill", pillInterval)
                self.handleWorkflowError(error, agent: activeMode == .agent)
                return
            }
            self.signposter.endInterval("Fn to Pill", pillInterval)
            self.micStartDuration = pressed.duration(to: .now)
            let stopReason: WorkflowTiming.StopReason?
            if case .finishingOnStart(let reason) = self.fnTap { stopReason = reason }
            else { stopReason = nil }
            self.startListening(
                mode: activeMode, chunks: chunks, generation: generation,
                playStartCue: stopReason == nil
            )
            if let stopReason { self.finishDictation(reason: stopReason) }
        }
    }

    private var allowedContextSources: Set<ContextItem.Kind> {
        var sources: Set<ContextItem.Kind> = []
        if settings.selectedTextAllowed { sources.insert(.selectedText) }
        if settings.currentAppAllowed { sources.insert(.app) }
        if settings.windowTitleAllowed { sources.insert(.window) }
        if settings.clipboardAllowed { sources.insert(.clipboard) }
        if settings.browserPageAllowed { sources.insert(.browser) }
        if settings.screenTextAllowed { sources.insert(.screen) }
        return sources
    }

    private func makeRequest(for snapshot: TextTargetSnapshot?, mode: VoiceWorkflowMode) -> Request {
        let format = settings.dictationFormat(for: snapshot?.bundleID)
        return Request(
            apiKey: settings.apiKey, configuration: settings.configuration,
            recognitionLanguage: settings.recognitionLanguage, autoStop: settings.autoStop,
            matchAppTone: settings.matchAppTone, continuousConversation: settings.continuousConversation,
            contextSources: allowedContextSources, domains: settings.selectedDomains,
            automaticWriteBack: settings.automaticAgentWriteBack, engine: settings.searchEngine,
            format: format,
            cursorContext: mode == .dictation && settings.cursorContextAllowed
                ? snapshot.flatMap { DictationCursorContext(snapshot: $0) } : nil,
            transcriptionPrompt: mode == .dictation ? renderMemoryPrompt(.transcription) : "",
            refinementPrompt: mode == .dictation && format.refine ? renderMemoryPrompt(.refinement) : ""
        )
    }

    private func prepareWorkflow(mode: VoiceWorkflowMode, snapshot: TextTargetSnapshot) {
        targetSnapshot = snapshot
        // A second Fn tap promotes the same capture without changing its destination.
        let request = activeRequest ?? makeRequest(for: snapshot, mode: mode)
        activeRequest = request
        liveTranscript = ""
        inputLevel = 0
        pendingCopyText = ""
        activeAgentSessions = []
        guard mode == .agent else { return }
        let conversation = request.continuousConversation && settings.continuousConversation
            ? AgentSession.conversation(in: sessions, app: snapshot.bundleID)
            : []
        activeAgentSessions = conversation
        // Permission changes between Fn taps may narrow the original capture, never expand it.
        let sources = request.contextSources.intersection(allowedContextSources)
        contextItems = ContextCollector.collect(
            snapshot: snapshot,
            selectedTextAllowed: sources.contains(.selectedText),
            currentAppAllowed: sources.contains(.app),
            windowTitleAllowed: sources.contains(.window),
            clipboardAllowed: sources.contains(.clipboard),
            pasteboard: pasteboard,
            browserPage: sources.contains(.browser) ? textInteraction.browserPageAddress(in: snapshot) : nil,
            screenText: sources.contains(.screen) ? textInteraction.visibleText(in: snapshot) : "",
            sessions: conversation,
            domains: request.domains.intersection(settings.selectedDomains),
            memory: data.memoryEntities
        )
        // After a deletion the last write is kept only for undo; there is nothing left to revise.
        if let lastVerifiedWrite, lastVerifiedWrite.canShare, lastVerifiedWrite.isRecent, !lastVerifiedWrite.text.isEmpty,
           lastVerifiedWrite.target.sameField(as: snapshot),
           let expected = lastVerifiedWrite.expectedValue,
           snapshot.valueBefore == expected,
           snapshot.selectionWasShared(in: contextItems) || !lastVerifiedWrite.overlapsSelection(in: snapshot),
           textInteraction.currentValue(of: lastVerifiedWrite.target) == expected {
            contextItems.append(ContextCollector.previousOutputItem(lastVerifiedWrite.text))
        }
        agentCommand = localized("Listening…")
    }

    /// Changes the pill to listening only once the engine runs.
    private func startListening(
        mode: VoiceWorkflowMode, chunks: AsyncStream<Data>?, generation: Int,
        playStartCue: Bool = true
    ) {
        if mode == .agent {
            activity = .agent(.listening)
        } else {
            withAnimation(Motion.spring) { activity = .dictation(.listening) }
        }
        beginInputFeedback()
        if mode == .dictation, let chunks {
            switch fnTap {
            case .awaitingConfirmation: break
            default: connectRealtime(streaming: chunks, generation: generation)
            }
        }
        if playStartCue {
            playSoundCue(.start)
            scheduleRecordingLimit(for: mode)
        }
    }

    /// Chunks recorded before the connection is ready wait in the stream.
    private func connectRealtime(streaming chunks: AsyncStream<Data>, generation: Int) {
        guard let request = activeRequest else { return }
        let format = request.format
        let targetApp = format.targetAppName(for: targetSnapshot)
        let realtimeSession = UUID()
        realtimeSessionID = realtimeSession
        receivingRealtimeText = true
        realtimeConnectDuration = nil
        let connectStarted = ContinuousClock.now
        let connectInterval = signposter.beginInterval("realtime connect", id: signposter.makeSignpostID())
        uploadTask = Task { [weak self, realtimeClient] in
            try Task.checkCancellation()
            try await realtimeClient.connect(
                session: realtimeSession,
                apiKey: request.apiKey,
                configuration: request.configuration,
                autoStop: request.autoStop,
                onSpeechStopped: {
                    Task { @MainActor in
                        guard let self, self.workflowGeneration == generation,
                              self.realtimeSessionID == realtimeSession, self.dictationIsListening else { return }
                        self.finishDictation(reason: .autoStop)
                    }
                },
                onDelta: { transcript in
                    // Read here: the main actor may get to it only after the final text.
                    let receivedAt = ContinuousClock.now
                    Task { @MainActor in
                        guard let self, self.workflowGeneration == generation,
                              self.realtimeSessionID == realtimeSession,
                              self.dictationIsListening || self.dictationPhase == .processing else { return }
                        self.processingTrace?.noteRealtimeText(at: receivedAt)
                        if self.receivingRealtimeText && !transcript.isEmpty { self.liveTranscript = transcript }
                    }
                },
                recognitionLanguage: request.recognitionLanguage,
                numberFormat: format.numberFormat,
                cleanup: format.cleanup,
                structure: format.structure,
                targetApp: targetApp,
                keepEndingPunctuation: format.keepEndingPunctuation,
                expressionPreference: format.expressionPreference,
                cursorContext: request.cursorContext,
                memoryPrompt: request.transcriptionPrompt
            )
            self?.signposter.endInterval("realtime connect", connectInterval)
            if self?.realtimeSessionID == realtimeSession {
                self?.realtimeConnectDuration = connectStarted.duration(to: .now)
            }
            for await chunk in chunks { try await realtimeClient.append(chunk, session: realtimeSession) }
        }
    }

    /// Warns shortly before the recording cap, then finishes the recording as if the user had stopped it.
    private func scheduleRecordingLimit(for mode: VoiceWorkflowMode) {
        let generation = workflowGeneration
        let warning = Self.recordingLimitWarning
        recordingLimitTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.recordingLimit - warning)
                if let self, self.workflowGeneration == generation {
                    let seconds = warning.components.seconds
                    self.showOverlayFeedback(
                        localized("Recording stops in \(seconds) seconds"),
                        symbol: "timer"
                    )
                }
                try await Task.sleep(for: warning)
            } catch {
                return
            }
            guard let self, self.workflowGeneration == generation else { return }
            self.finishListening(for: mode, reason: .limit)
        }
    }

    private func finishListening(for mode: VoiceWorkflowMode, reason: WorkflowTiming.StopReason) {
        if mode == .agent { finishAgentListening(reason: reason) } else { finishDictation(reason: reason) }
    }

    /// Errors stay silent; the overlay already reports them.
    private func playSoundCue(_ cue: SoundCues.Cue) {
        guard settings.soundCuesEnabled else { return }
        soundCues.play(cue)
    }

    /// For cancel paths: `cancelWorkflow` leaves the phases alone, so they still show whether a recording just ended.
    private func playStopCueIfRecording() {
        if isRecording { playSoundCue(.stop) }
    }

    private func releaseMicrophone() {
        endInputFeedback()
        guard holdsMicrophone else { return }
        holdsMicrophone = false
        audioCapture.cancel()
    }

    private func stopRecording() -> AudioCapture.Recording {
        endInputFeedback()
        recordingLimitTask?.cancel()
        recordingLimitTask = nil
        holdsMicrophone = false
        let recording = audioCapture.stop()
        inputLevel = 0
        chunkContinuation?.finish()
        chunkContinuation = nil
        return recording
    }

    private func beginInputFeedback() {
        guard let input = audioCapture.activeInput else { return }
        recordingInput = input
        inputFeedback.begin(input, at: .now)
        updateInputNotice()
        inputFeedbackTask?.cancel()
        inputFeedbackTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
                guard let self, self.isRecording else { return }
                self.updateInputNotice()
            }
        }
    }

    private func updateInputNotice() {
        let notice = inputFeedback.notice(at: .now)
        if recordingInputNotice != notice { recordingInputNotice = notice }
    }

    private func endInputFeedback() {
        inputFeedbackTask?.cancel()
        inputFeedbackTask = nil
        inputFeedback.end()
        recordingInput = nil
        recordingInputNotice = nil
    }

    /// Queues the engine start off the main thread at once; the returned task finishes once it runs.
    private func startAudioCapture(
        for mode: VoiceWorkflowMode, onChunk: @escaping @Sendable (Data) -> Void
    ) -> Task<Void, Error> {
        let generation = workflowGeneration
        holdsMicrophone = true
        return audioCapture.start(
            onLevel: { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.workflowGeneration == generation, self.holdsMicrophone, self.isRecording else { return }
                    self.inputLevel = AudioLevel.smoothed(previous: self.inputLevel, next: level)
                    self.inputFeedback.recordLevel(level, at: .now)
                    self.updateInputNotice()
                }
            },
            onChunk: onChunk,
            onInterruption: { [weak self] in
                // Keep what was heard so far, as if the user had stopped the recording.
                Task { @MainActor [weak self] in
                    guard let self, self.workflowGeneration == generation,
                          self.dictationIsListening || self.agentIsListening else { return }
                    self.finishListening(for: self.agentIsListening ? .agent : mode, reason: .deviceChange)
                    self.showOverlayFeedback(
                        localized("Audio device changed. Recording stopped."),
                        symbol: "mic.slash"
                    )
                }
            }
        )
    }

    private func completeDictation(
        _ recording: AudioCapture.Recording, historyID: UUID?,
        snapshot: TextTargetSnapshot?, upload: Task<Void, Error>?,
        realtimeSession: UUID, request: Request, trace: WorkflowTrace, generation: Int
    ) async {
        let format = request.format
        await trace.measure(.saveRecording) {
            await persistHistoryAudio(recording, historyID: historyID, generation: generation)
        }
        do {
            try Task.checkCancellation()
            let targetApp = format.targetAppName(for: snapshot)
            let firstPass = try await transcribe(
                recording, upload: upload, realtimeSession: realtimeSession,
                targetApp: targetApp, request: request, trace: trace, generation: generation
            )
            trace.mark(.recognitionReady)
            try Task.checkCancellation()
            guard generation == workflowGeneration else { throw CancellationError() }
            // Realtime, its batch fallback, and batch-only dictation all arrive here; the pill stays on processing.
            receivingRealtimeText = false
            liveTranscript = firstPass
            let transcript = try await refined(firstPass, request: request, targetApp: targetApp, trace: trace)
            trace.mark(.textReady)
            try Task.checkCancellation()
            guard generation == workflowGeneration else { throw CancellationError() }
            liveTranscript = transcript
            guard !transcript.isEmpty else { throw QwenError.invalidResponse }
            guard let snapshot else { throw TextInteractionError.targetChanged }
            let output = format.keepEndingPunctuation
                ? transcript : SpeechDisfluencyCleaner.withoutEndingPunctuation(transcript)
            let raw = DictationTextJoiner.join(output, to: snapshot)
            data.updateHistory(historyID, input: transcript, output: raw)
            do {
                let outcome = try await trace.measure(.insert) {
                    trace.mark(.writeStarted)
                    return try await write(raw, to: snapshot)
                }
                trace.mark(.writeFinished)
                trace.setInsertion(outcome)
                endTrace(trace, outcome == .verified ? .completed : .shown, historyID: historyID)
                data.updateHistory(historyID, status: outcome == .verified ? .completed : .unverified)
                let receipt = outcome == .verified
                    ? data.recordDictationUsage(text: raw, duration: recording.duration, snapshot: snapshot) : nil
                try Task.checkCancellation()
                guard generation == workflowGeneration else { throw CancellationError() }
                let verifiedWrite = outcome == .verified ? VerifiedWrite(target: snapshot, text: raw) : nil
                lastVerifiedWrite = verifiedWrite
                lastWriteUsage = WriteUsage(origin: receipt, undo: receipt.map { (receipt: $0, wasRemoval: false) })
                guard let verifiedWrite else {
                    presentCopyFallback(raw, agent: false, copyImmediately: false, notice: localized("Tried to insert. Check the text."))
                    analyticsHandler?(.voiceInput, raw.count)
                    await realtimeClient.cancel(session: realtimeSession)
                    return
                }
                observeCorrection(writtenText: raw, snapshot: snapshot, writeID: verifiedWrite.id)
            } catch let error as TextInteractionError {
                // A write can still fail after a cancel; the copy fallback must not replace the user's
                // clipboard or cover a newer recording.
                try Task.checkCancellation()
                guard generation == workflowGeneration else { throw CancellationError() }
                data.updateHistory(historyID, status: .completed)
                presentCopyFallback(
                    raw, agent: false, copyImmediately: error != .pasteboardChanged,
                    notice: error == .pasteboardChanged ? error.localizedDescription : nil
                )
                endTrace(trace, hasCopiedPendingText ? .copied : .shown, historyID: historyID)
                analyticsHandler?(.voiceInput, raw.count)
                await realtimeClient.cancel(session: realtimeSession)
                return
            }
            withAnimation(Motion.spring) { activity = .dictation(.success) }
            trace.mark(.successStateSet)
            analyticsHandler?(.voiceInput, raw.count)
            try? await Task.sleep(for: Self.successDisplayDuration)
            if generation == workflowGeneration, dictationPhase == .success {
                withAnimation(Motion.snappy) { activity = .idle }
            }
        } catch is CancellationError {
            endTrace(trace, .cancelled, historyID: historyID)
            data.updateHistory(historyID, status: .cancelled)
            if generation == workflowGeneration, dictationPhase == .processing { activity = .idle }
        } catch {
            finishFailedWorkflow(error, historyID: historyID, agent: false, trace: trace, generation: generation)
        }
        await realtimeClient.cancel(session: realtimeSession)
    }

    private func processAgentRecording(
        _ recording: AudioCapture.Recording, historyID: UUID?,
        snapshot: TextTargetSnapshot?, context: [ContextItem],
        conversation: [AgentSession], request: Request, trace: WorkflowTrace, generation: Int
    ) async {
        await trace.measure(.saveRecording) {
            await persistHistoryAudio(recording, historyID: historyID, generation: generation)
        }
        do {
            try Task.checkCancellation()
            guard generation == workflowGeneration else { throw CancellationError() }
            guard recording.hasNonzeroSamples else { throw QwenError.noSpeech }
            let memoryPrompt = context
                .filter { $0.kind == .memory || $0.kind == .domain }
                .map(\.value)
                .joined(separator: "\n")
            let response = try await trace.measure(.agent) {
                try await reasoningClient.respondToAudio(
                    apiKey: request.apiKey,
                    configuration: request.configuration,
                    wav: recording.wav,
                    context: context,
                    sessions: context.contains(where: { $0.kind == .session }) ? conversation : [],
                    textField: snapshot?.agentTextField ?? .absent,
                    matchAppTone: request.matchAppTone,
                    memoryPrompt: memoryPrompt
                )
            }
            trace.setAction(response.action)
            try Task.checkCancellation()
            guard generation == workflowGeneration else { throw CancellationError() }
            guard let transcript = response.transcript?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !transcript.isEmpty else { throw QwenError.invalidResponse }
            let command = SpeechDisfluencyCleaner.clean(transcript, mode: .light)
            guard let snapshot else { throw TextInteractionError.targetChanged }
            data.updateHistory(historyID, input: command)
            agentCommand = response.intent ?? response.action.title
            withAnimation(Motion.panel) { activity = .agent(.processing) }
            await executeAgent(
                response, snapshot: snapshot, context: context, request: request,
                command: command, historyID: historyID, trace: trace, generation: generation
            )
        } catch is CancellationError {
            endTrace(trace, .cancelled, historyID: historyID)
            data.updateHistory(historyID, status: .cancelled)
            if generation == workflowGeneration, agentPhase == .transcribing || agentPhase == .processing {
                activity = .idle
            }
        } catch {
            finishFailedWorkflow(error, historyID: historyID, agent: true, trace: trace, generation: generation)
        }
    }

    /// `upload` is nil when dictation skipped realtime, so the recording goes straight to batch recognition.
    private func transcribe(
        _ recording: AudioCapture.Recording, upload: Task<Void, Error>?,
        realtimeSession: UUID, targetApp: String?, request: Request, trace: WorkflowTrace, generation: Int
    ) async throws -> String {
        let format = request.format
        guard recording.hasNonzeroSamples else {
            throw QwenError.noSpeech
        }
        if let upload {
            trace.setRoute(.realtime)
            do {
                try await trace.measure(.upload) { try await upload.value }
                try Task.checkCancellation()
                guard generation == workflowGeneration else { throw CancellationError() }
                trace.noteCommit()
                // The final text of a longer recording takes longer to arrive.
                let result = try await trace.measure(.finalText) {
                    try await realtimeClient.commit(
                        session: realtimeSession,
                        timeout: .seconds(15 + recording.duration / 4)
                    )
                }
                return try SpeechDisfluencyCleaner.dictation(result, mode: format.cleanup)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                guard generation == workflowGeneration else { throw CancellationError() }
                // Batch recognition only helps with transport problems; configuration errors would fail twice.
                guard QwenError.allowsBatchFallback(after: error) else { throw error }
                Log.qwen.notice("Realtime failed with \(Log.describe(error), privacy: .public); falling back to batch")
                trace.setRoute(.fallback)
                receivingRealtimeText = false
                liveTranscript = ""
                await realtimeClient.cancel(session: realtimeSession)
                try Task.checkCancellation()
            }
        } else {
            trace.setRoute(.batch)
        }
        let started = ContinuousClock.now
        defer { trace.record(.batch, since: started) }
        let result = try await reasoningClient.transcribeAudio(
            apiKey: request.apiKey,
            configuration: request.configuration,
            wav: recording.wav,
            recognitionLanguage: request.recognitionLanguage,
            numberFormat: format.numberFormat,
            cleanup: format.cleanup,
            structure: format.structure,
            targetApp: targetApp,
            keepEndingPunctuation: format.keepEndingPunctuation,
            expressionPreference: format.expressionPreference,
            cursorContext: request.cursorContext,
            memoryPrompt: request.transcriptionPrompt
        )
        return try SpeechDisfluencyCleaner.dictation(result, mode: format.cleanup)
    }

    /// The second pass, only for two-pass cleanup with some text to refine. Never throws for a
    /// failed refinement, which keeps `text`; throws `CancellationError` when the workflow is cancelled,
    /// which cancels the request.
    private func refined(
        _ text: String, request: Request, targetApp: String?, trace: WorkflowTrace? = nil
    ) async throws -> String {
        let format = request.format
        guard format.cleanup == .light, format.refine,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        let refinement = DictationRefinement.Settings(
            numberFormat: format.numberFormat,
            structure: format.structure,
            targetApp: targetApp,
            keepEndingPunctuation: format.keepEndingPunctuation,
            expressionPreference: format.expressionPreference,
            memoryPrompt: request.refinementPrompt
        )
        let started = ContinuousClock.now
        let task = Task { [reasoningClient] in
            try Task.checkCancellation()
            return try await DictationRefinement.refine(
                text, settings: refinement, apiKey: request.apiKey,
                configuration: request.configuration, client: reasoningClient
            )
        }
        // A History retry has no foreground trace and must not own the pill's button.
        if let trace, processingTrace === trace { refinementTask = task }
        defer {
            trace?.record(.refine, since: started)
            if let trace, processingTrace === trace { refinementTask = nil }
        }
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        try Task.checkCancellation()
        if task.isCancelled {
            trace?.setRefinement("userSkipped")
            return text
        }
        let outcome = try result.get()
        trace?.setRefinement(outcome.fallback?.rawValue ?? (outcome.text == text ? "unchanged" : "changed"))
        return outcome.text
    }

    /// Saved memory and domain presets for dictation.
    private func renderMemoryPrompt(_ purpose: MemoryPrompt.Purpose) -> String {
        MemoryPrompt.render(
            entities: data.memoryEntities,
            domains: settings.selectedDomains,
            purpose: purpose
        )
    }

    private enum AgentDelivery: Equatable {
        case completed, answer, confirmAction, unverified
        case copy(automatically: Bool, notice: String?)

        var historyStatus: HistoryStatus {
            switch self {
            case .confirmAction: .awaitingConfirmation
            case .unverified: .unverified
            default: .completed
            }
        }
    }

    private func deliverAgentText(
        _ text: String, response: AgentResponse, snapshot: TextTargetSnapshot, context: [ContextItem],
        automatic: Bool, trace: WorkflowTrace, generation: Int
    ) async throws -> AgentDelivery {
        guard automatic else {
            guard !response.deletesPrevious else { throw AgentActionError.deleteNeedsInsert }
            return .copy(automatically: false, notice: nil)
        }
        if response.target != .previous, !snapshot.selectionWasShared(in: context) { return .answer }
        if AgentActionExecutor.replacesClippedText(response, context: context) {
            return .copy(automatically: false, notice: nil)
        }
        do {
            let target: TextTargetSnapshot
            if response.target == .previous {
                guard context.contains(where: { $0.kind == .previousOutput }),
                      let lastVerifiedWrite, lastVerifiedWrite.canShare else { throw TextInteractionError.targetChanged }
                target = try textInteraction.replacementSnapshot(for: lastVerifiedWrite, matching: snapshot)
            } else {
                target = snapshot
            }
            let priorOrigin = response.target == .previous ? lastWriteUsage.origin : nil
            let outcome = try await trace.measure(.insert) { try await write(text, to: target) }
            trace.setInsertion(outcome)
            try Task.checkCancellation()
            guard generation == workflowGeneration else { throw CancellationError() }
            guard outcome == .verified else {
                lastVerifiedWrite = nil
                lastWriteUsage = WriteUsage()
                return .unverified
            }
            let removedReceipt = response.deletesPrevious ? priorOrigin : nil
            if let removedReceipt { data.adjustDictationUsage(removedReceipt, subtract: true) }
            lastVerifiedWrite = VerifiedWrite(target: target, text: text)
            lastWriteUsage = WriteUsage(
                origin: response.deletesPrevious ? nil : priorOrigin,
                undo: removedReceipt.map { (receipt: $0, wasRemoval: true) }
            )
            resultCanUndo = true
            return .completed
        } catch let error as TextInteractionError {
            guard !response.deletesPrevious else { throw error }
            if error == .pasteboardChanged { return .copy(automatically: false, notice: error.localizedDescription) }
            return .copy(automatically: true, notice: nil)
        }
    }

    private func executeAgent(
        _ response: AgentResponse, snapshot: TextTargetSnapshot,
        context: [ContextItem], request: Request, command: String, historyID: UUID?, trace: WorkflowTrace, generation: Int
    ) async {
        do {
            try Task.checkCancellation()
            guard generation == workflowGeneration else { throw CancellationError() }
            guard let output = response.actionPayload else { throw QwenError.invalidResponse }
            let delivery: AgentDelivery
            switch response.action {
            case .writeText:
                delivery = try await deliverAgentText(
                    output, response: response, snapshot: snapshot, context: context,
                    automatic: request.automaticWriteBack && settings.automaticAgentWriteBack,
                    trace: trace, generation: generation
                )
            case .answer:
                delivery = .answer
            case .openURL, .webSearch, .runShortcut:
                try AgentActionExecutor.validate(response, engine: request.engine)
                if AgentActionExecutor.needsConfirmation(response, context: context) {
                    delivery = .confirmAction
                } else {
                    try await actionExecutor(response, request.engine)
                    delivery = .completed
                }
            }
            try Task.checkCancellation()
            guard generation == workflowGeneration else { throw CancellationError() }
            if response.deletesPrevious {
                // Only a verified deletion has no result worth keeping in History.
                guard delivery == .completed else {
                    endTrace(trace, .shown, historyID: historyID)
                    data.updateHistory(historyID, status: .unverified)
                    activity = .idle
                    showOverlayFeedback(localized("Tried to delete. Check the text."), symbol: "exclamationmark.triangle")
                    return
                }
                if let historyID { data.deleteHistoryEntry(historyID) }
            } else {
                data.updateHistory(historyID, output: output, status: delivery.historyStatus)
            }
            let session: AgentSession? = request.continuousConversation && settings.continuousConversation
                ? AgentSession(
                    app: snapshot.bundleID,
                    contextSummary: QwenReasoningClient.sessionContextSummary(context: context, response: response),
                    userCommand: command,
                    response: output,
                    expiresAt: .now.addingTimeInterval(AgentSession.ttl)
                ) : nil
            if delivery != .confirmAction {
                data.recordAgentUsage(response)
                analyticsHandler?(.voiceAgent, response.action == .writeText || response.action == .answer ? output.count : 0)
                if let session { sessions = AgentSession.appending(session, to: sessions) }
            }
            switch delivery {
            case .copy(let automatically, let notice):
                presentCopyFallback(output, agent: true, copyImmediately: automatically, notice: notice)
                endTrace(trace, hasCopiedPendingText ? .copied : .shown, historyID: historyID)
            case .unverified:
                endTrace(trace, .shown, historyID: historyID)
                presentCopyFallback(output, agent: true, copyImmediately: false, notice: localized("Tried to insert. Check the text."))
            case .answer, .confirmAction:
                endTrace(trace, .shown, historyID: historyID)
                let content: AnswerCard.Content = delivery == .confirmAction
                    ? .action(PendingExternalAction(response: response, engine: request.engine, historyID: historyID, session: session))
                    : .answer(snapshot, historyID: historyID)
                answerCard = AnswerCard(text: output, height: OverlayLayout.answerCardHeight(for: output), content: content)
                withAnimation(Motion.panel) { activity = .agent(.answerReady) }
            case .completed:
                endTrace(trace, .completed, historyID: historyID)
                await showAgentResult(generation: generation)
            }
        } catch is CancellationError {
            endTrace(trace, .cancelled, historyID: historyID)
            data.updateHistory(historyID, status: .cancelled)
            if generation == workflowGeneration { activity = .idle }
        } catch {
            finishFailedWorkflow(error, historyID: historyID, agent: true, trace: trace, generation: generation)
        }
    }

    private func showAgentResult(generation: Int) async {
        withAnimation(Motion.panel) { activity = .agent(.result) }
        try? await Task.sleep(for: Self.successDisplayDuration)
        if generation == workflowGeneration, agentPhase == .result {
            withAnimation(Motion.snappy) { activity = .idle }
        }
    }

    /// A workflow superseded by a cancel or a new recording is recorded as cancelled, not failed.
    private func finishFailedWorkflow(
        _ error: Error, historyID: UUID?, agent: Bool, trace: WorkflowTrace? = nil, generation: Int
    ) {
        guard generation == workflowGeneration else {
            if let trace { endTrace(trace, .cancelled, historyID: historyID) }
            data.updateHistory(historyID, status: .cancelled)
            return
        }
        if let trace { endTrace(trace, .failed, error: error, historyID: historyID) }
        data.updateHistory(historyID, status: .failed, errorMessage: localizedError(error))
        handleWorkflowError(error, agent: agent)
    }

    /// Logs the trace once and keeps its timing with the History entry, if there is one.
    private func endTrace(
        _ trace: WorkflowTrace, _ result: WorkflowTiming.Result, error: Error? = nil, historyID: UUID?
    ) {
        data.updateHistory(historyID, timing: trace.finish(result, error: error))
        if processingTrace === trace { processingTrace = nil }
    }

    private func persistHistoryAudio(_ recording: AudioCapture.Recording, historyID: UUID?, generation: Int) async {
        let saved = await data.persistHistoryAudio(recording, historyID: historyID)
        // The user is usually in another app, where only the overlay is visible.
        if !saved, generation == workflowGeneration {
            showOverlayFeedback(
                localized("Couldn’t save this to History. Transcription will continue."),
                symbol: "exclamationmark.triangle"
            )
        }
    }

    private func cancelWorkflow() {
        if dictationIsListening || agentIsListening {
            let mode = agentIsListening ? "Agent" : "Dictation"
            Log.workflow.notice("\(mode, privacy: .public) cancelled before the recording finished")
        }
        workflowGeneration += 1
        if let externalAction { data.updateHistory(externalAction.historyID, status: .cancelled) }
        data.updateHistory(executingActionHistoryID, status: .cancelled)
        executingActionHistoryID = nil
        fnTap = nil
        workflowTask?.cancel()
        workflowTask = nil
        uploadTask?.cancel()
        uploadTask = nil
        recordingLimitTask?.cancel()
        recordingLimitTask = nil
        chunkContinuation?.finish()
        chunkContinuation = nil
        releaseMicrophone()
        inputLevel = 0
        // Scoped to the old session, so it cannot close a session started after this call.
        let realtimeSession = realtimeSessionID
        Task { [realtimeClient] in await realtimeClient.cancel(session: realtimeSession) }
        targetSnapshot = nil
        activeAgentSessions = []
        activeRequest = nil
        contextItems = []
        receivingRealtimeText = false
        liveTranscript = ""
        refinementTask = nil
        processingTrace = nil
        pendingCopyText = ""
        copyNotice = nil
        hasCopiedPendingText = false
        answerCard = nil
        resultCanUndo = false
        overlayFeedback = nil
    }

    private func presentCopyFallback(_ text: String, agent: Bool, copyImmediately: Bool, notice: String?) {
        copyResultID = UUID()
        pendingCopyText = text
        copyNotice = notice
        if copyImmediately { copyPendingText() }
        withAnimation(Motion.panel) {
            if agent { activity = .agent(.copyReady) }
            else { activity = .dictation(.copyReady) }
        }
    }

    private func handleWorkflowError(_ error: Error, agent: Bool) {
        // Logged before the phase resets; `idle` or `hidden` means the pill never showed.
        let stage = agent ? "agent \(agentPhase)" : "dictation \(dictationPhase)"
        let level: OSLogType = (error as? QwenError) == .noSpeech ? .info : .error
        Log.workflow.log(level: level, "Workflow failed in \(stage, privacy: .public): \(Log.describe(error), privacy: .public)")
        recordingLimitTask?.cancel()
        recordingLimitTask = nil
        fnTap = nil
        releaseMicrophone()
        inputLevel = 0
        chunkContinuation?.finish()
        chunkContinuation = nil
        uploadTask?.cancel()
        activity = .idle
        targetSnapshot = nil
        activeRequest = nil
        activeAgentSessions = []
        contextItems = []
        receivingRealtimeText = false
        liveTranscript = ""
        refinementTask = nil
        let message = localizedError(error)
        let symbol = (error as? QwenError)?.symbol ?? "exclamationmark"
        if (error as? QwenError) == .noSpeech {
            showOverlayFeedback(message, symbol: symbol)
            return
        }
        // The overlay is the only surface visible from other apps; the toast only helps inside SayKuku.
        showOverlayFeedback(message, symbol: symbol, duration: .seconds(4))
        if Self.needsSettings(error) {
            showSettings(section: .qwen)
            // The overlay already says what went wrong; the toast explains why Settings opened.
            showToast(localized("Opened Settings › Qwen Connection"), symbol: "gearshape")
        } else if NSApplication.shared.isActive {
            showToast(message, symbol: "exclamationmark.triangle.fill")
        }
    }

    private static func needsSettings(_ error: Error) -> Bool {
        guard let qwenError = error as? QwenError else { return false }
        switch qwenError {
        case .missingConfiguration, .invalidEndpoint: return true
        // 400 also covers content inspection and bad audio, which Settings cannot fix.
        case .server(let status, _): return [401, 403].contains(status)
        default: return false
        }
    }

    private func showOverlayFeedback(
        _ message: String, symbol: String, duration: Duration = .seconds(2.4), buttons: [OverlayButton] = []
    ) {
        let feedback = OverlayFeedback(message: message, symbol: symbol, buttons: buttons)
        overlayFeedback = feedback
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, self.overlayFeedback?.id == feedback.id else { return }
            withAnimation(Motion.snappy) { self.overlayFeedback = nil }
        }
    }

    /// Runs an overlay button, then closes the message unless the button showed another one.
    func pressOverlayButton(at index: Int) {
        guard var feedback = overlayFeedback, feedback.buttons.indices.contains(index) else { return }
        let action = feedback.buttons[index].action
        feedback.buttons = []
        overlayFeedback = feedback
        action()
        guard overlayFeedback?.id == feedback.id else { return }
        withAnimation(Motion.snappy) { overlayFeedback = nil }
    }

    /// Counts a correction the user just made and, until it has been asked about twice, offers to
    /// remember it on the overlay, where the user can see it from any app.
    func noteCorrection(_ change: CorrectionCandidate, app: String, windowTitle: String) {
        // The message would cover a recording that started since the write; the suggestion waits in Memory.
        let isBusy = dictationPhase != .idle || agentPhase != .hidden
        guard let record = data.recordCorrection(change, app: app, windowTitle: windowTitle, canPrompt: !isBusy) else {
            return
        }
        showOverlayFeedback(
            localized("Remember “\(record.raw)” as “\(record.corrected)”?"),
            symbol: "brain",
            duration: .seconds(8),
            buttons: [
                OverlayButton(title: localized("Not Now")),
                OverlayButton(title: localized("Remember")) { [weak self] in
                    self?.data.acceptCorrection(record.id)
                    self?.showOverlayFeedback(localized("Remembered"), symbol: "checkmark")
                }
            ]
        )
    }

    private func observeCorrection(writtenText: String, snapshot: TextTargetSnapshot, writeID: UUID) {
        guard settings.learnFromCorrections, let before = snapshot.valueBefore, let range = snapshot.fieldRange else { return }
        let source = before as NSString
        let expected = source.replacingCharacters(in: NSRange(location: range.location, length: range.length), with: writtenText)
        let writtenRange = range.location..<(range.location + (writtenText as NSString).length)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, self.settings.learnFromCorrections, self.lastVerifiedWrite?.id == writeID,
                  let actual = self.textInteraction.currentValue(of: snapshot),
                  let change = CorrectionExtractor.extract(expected: expected, actual: actual, writtenRange: writtenRange) else { return }
            self.noteCorrection(change, app: snapshot.appName, windowTitle: snapshot.windowTitle)
        }
    }

    private func showToast(_ text: String, symbol: String) {
        toastHandler?(text, symbol)
    }

    private func showSettings(section: SettingsSection) {
        settingsHandler?(section)
    }

    private func showPermissionGuide() {
        permissionGuideHandler?()
    }
}
