import AppKit
import Testing
@testable import SayKuku

@Suite("Voice request boundaries")
@MainActor
struct VoiceSafetyTests {
    private let answer = AgentResponse(transcript: "Explain", action: .answer, output: "Answer")
    private let draft = AgentResponse(transcript: "Write", action: .writeText, target: .current, output: "Draft")

    @Test("conflicting action fields are rejected, including responses bypassing the decoder")
    func invalidPayloads() {
        for json in [
            #"{"transcript":"run","action":"runShortcut","url":"https://example.com","shortcutName":"Demo"}"#,
            #"{"transcript":"find","action":"webSearch","query":"search","shortcutName":"Demo"}"#,
            #"{"transcript":"run","action":"runShortcut","shortcutName":"  "}"#,
            #"{"transcript":"run","action":"runShortcut","shortcutName":"Demo\u0000Other"}"#,
            #"{"transcript":"open","action":"openURL","url":"https://example.com/\u202Eabc"}"#,
            #"{"transcript":"open","action":"openURL","url":"","query":"search"}"#,
            #"{"transcript":"delete","action":"writeText","target":"previous","output":"","url":"https://example.org"}"#
        ] {
            #expect(QwenReasoningClient.decodeAgentResponse(json) == nil)
        }
        for url in ["https:///path", "http:", "https://example.org@fake.org", "file:///tmp"] {
            let link = AgentResponse(action: .openURL, url: url)
            #expect(throws: QwenError.invalidResponse) { try AgentActionExecutor.validate(link, engine: .bing) }
        }
        let conflict = AgentResponse(action: .runShortcut, url: "https://example.com", shortcutName: "Demo")
        #expect(throws: QwenError.invalidResponse) { try AgentActionExecutor.validate(conflict, engine: .google) }
    }

    @Test("card, clipboard, history, executor and follow-up agree on one parameter")
    func actionPayloads() async throws {
        for (json, expected) in [
            (#"{"transcript":"run","action":"runShortcut","url":"","shortcutName":" Demo "}"#, "Demo"),
            (#"{"transcript":"find","action":"webSearch","url":" ","query":"C++ & Swift"}"#, "C++ & Swift"),
            (#"{"transcript":"open","action":"openURL","url":"https://example.org","query":""}"#, "https://example.org")
        ] {
            let env = AppStateTestEnvironment()
            defer { env.clean() }
            let response = try #require(QwenReasoningClient.decodeAgentResponse(json))
            var dependencies = AppState.Dependencies.fake(
                reasoning: FakeReasoning(agentReply: .success(response)),
                text: FakeTextWriting(snapshot: .fake(selectedText: "context"))
            )
            var executed: String?
            dependencies.actionExecutor = { action, engine in
                #expect(engine == .bing)
                executed = action.actionPayload
            }
            let state = try makeState(env, dependencies)
            state.settings.searchEngine = .bing
            try await startAgentListening(state)
            state.workflow.finishAgentListening()
            try #require(await eventually { state.workflow.agentPhase == .answerReady })
            state.settings.searchEngine = .google
            #expect(state.workflow.pendingSearchEngine == .bing)
            #expect(executed == nil)
            #expect(state.workflow.pendingAnswerText == expected)
            #expect(state.data.historyEntries.first?.output == expected)
            state.workflow.copyAnswer()
            #expect(env.pasteboard.string(forType: .string) == expected)
            state.workflow.confirmPendingAction()
            try #require(await eventually { executed == expected })
            try await startAgentListening(state)
            #expect(state.workflow.contextItems.contains { $0.kind == .session && $0.value.contains(expected) })
            state.workflow.dismissAgent()
        }
    }

    @Test("revoking context, changing account or clearing turns prevents replay after re-enabling")
    func contextRevocation() async throws {
        for change in ["selection", "conversation", "clipboard", "clear", "region", "key"] {
            let env = AppStateTestEnvironment()
            defer { env.clean() }
            let text = FakeTextWriting(snapshot: .fake(selectedText: "previous selection"))
            let client = FakeReasoning(agentReply: .success(answer))
            let state = try makeState(env, .fake(reasoning: client, text: text))
            state.settings.clipboardAllowed = true
            env.pasteboard.setString("private copy", forType: .string)
            try await startAgentListening(state)
            #expect(state.workflow.contextItems.contains { $0.kind == .clipboard && $0.value == "private copy" })
            state.workflow.finishAgentListening()
            try #require(await eventually { state.workflow.agentPhase == .answerReady })
            state.workflow.dismissAnswer()
            #expect(state.workflow.hasRecentConversation)
            switch change {
            case "selection": state.settings.selectedTextAllowed = false
            case "conversation": state.settings.continuousConversation = false
            case "clipboard": state.settings.clipboardAllowed = false
            case "region": state.settings.qwenRegion = .singapore
            case "key": try state.settings.saveAPIKey("replacement")
            default: state.workflow.clearRecentConversation()
            }
            #expect(!state.workflow.hasRecentConversation)
            state.settings.continuousConversation = true
            state.settings.clipboardAllowed = true
            text.snapshot = .fake()
            try await startAgentListening(state)
            state.workflow.finishAgentListening()
            try #require(await eventually { client.agentContexts.count == 2 })
            #expect(client.agentSessions[1].isEmpty)
            #expect(!client.agentContexts[1].contains { $0.kind == .selectedText || $0.kind == .session })
            #expect(state.data.historyEntries.count == 2)
        }
    }

    @Test("revoking access cancels captured context and prevents stale confirmation")
    func inFlightRevocation() async throws {
        let env = AppStateTestEnvironment()
        defer { env.clean() }
        let action = AgentResponse(transcript: "run", action: .runShortcut, shortcutName: "Demo")
        let client = FakeReasoning(agentReply: .success(action))
        var dependencies = AppState.Dependencies.fake(
            reasoning: client, text: FakeTextWriting(snapshot: .fake(selectedText: "sensitive"))
        )
        dependencies.actionExecutor = { _, _ in Issue.record("Stale action ran") }
        let state = try makeState(env, dependencies)
        try await startAgentListening(state)
        state.settings.selectedTextAllowed = false
        state.workflow.finishAgentListening()
        #expect(state.workflow.agentPhase == .hidden)
        #expect(state.workflow.contextItems.isEmpty)
        #expect(client.agentContexts.isEmpty)
        try await startAgentListening(state)
        state.workflow.finishAgentListening()
        try #require(await eventually { state.workflow.pendingAction != nil })
        state.settings.continuousConversation = false
        state.settings.continuousConversation = true
        state.workflow.confirmPendingAction()
        #expect(state.data.historyEntries.first?.status == .cancelled)
        #expect(!state.workflow.hasRecentConversation)
    }

    @Test("account and cursor changes invalidate the recording before any fallback can upload it")
    func routeRevocation() async throws {
        for change in ["region", "workspace", "key", "cursor"] {
            let env = AppStateTestEnvironment()
            defer { env.clean() }
            let realtime = FakeRealtime(commitError: .timeout)
            let batch = FakeReasoning()
            let text = FakeTextWriting(snapshot: .fake(valueBefore: "secret", selectedRange: CFRange(location: 6, length: 0)))
            let state = try makeState(env, .fake(realtime: realtime, reasoning: batch, text: text))
            state.settings.qwenWorkspaceID = "workspace-a"
            let original = state.settings.configuration
            try await startListening(state)
            for _ in 0..<100 {
                if await realtime.configurations.count == 1 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(await realtime.configurations == [original])
            switch change {
            case "region": state.settings.qwenRegion = .singapore
            case "workspace": state.settings.qwenWorkspaceID = "workspace-b"
            case "key": try state.settings.saveAPIKey("")
            default: state.settings.cursorContextAllowed = false
            }
            #expect(state.workflow.dictationPhase == .idle)
            state.workflow.finishDictation()
            #expect(await realtime.commitCount == 0)
            #expect(batch.transcribeCount == 0)
            #expect(text.writes.isEmpty)
        }
    }

    @Test("realtime, batch and refinement share the same model, language and memory snapshot")
    func requestSnapshot() async throws {
        let env = AppStateTestEnvironment()
        defer { env.clean() }
        let realtime = FakeRealtime(commitError: .timeout)
        let client = FakeReasoning(agentReply: .success(answer))
        let state = try makeState(env, .fake(realtime: realtime, reasoning: client))
        state.settings.qwenWorkspaceID = "workspace-a"
        state.settings.recognitionLanguage = .english
        state.settings.refineDictation = true
        state.settings.selectedDomains = [.aiVibeCoding]
        let original = state.settings.configuration
        state.workflow.startFnTapDictation()
        try #require(await eventually { state.workflow.dictationIsListening })
        state.settings.recognitionLanguage = .chinese
        state.settings.selectedDomains = []
        state.settings.reasoningModel = "next-model"
        state.settings.realtimeModel = "next-realtime"
        state.workflow.confirmFnTapDictation()
        try #require(await eventually { state.workflow.dictationPhase == .listening })
        state.workflow.finishDictation()
        try #require(await eventually { state.workflow.dictationPhase == .success })
        #expect(await realtime.configurations == [original])
        #expect(await realtime.languages == [.english])
        #expect(client.configurations == [original, original])
        #expect(client.languages == [.english])
        #expect(await realtime.memoryPrompts == client.memoryPrompts)
        #expect(client.memoryPrompts.first?.isEmpty == false)
        let next = state.settings.configuration
        try await startAgentListening(state)
        state.settings.reasoningModel = "third-model"
        state.settings.matchAppTone = false
        state.workflow.finishAgentListening()
        try #require(await eventually { state.workflow.agentPhase == .answerReady })
        #expect(client.configurations.last == next)
        #expect(client.agentTones == [true])
    }

    @Test("promoting a Fn tap cannot add newly enabled sources or keep revoked ones")
    func promotedContext() async throws {
        let env = AppStateTestEnvironment()
        defer { env.clean() }
        let text = FakeTextWriting(snapshot: .fake(selectedText: "private selection"))
        text.screenText = "private screen"
        env.pasteboard.setString("private clipboard", forType: .string)
        let client = FakeReasoning(agentReply: .success(answer))
        let state = try makeState(env, .fake(reasoning: client, text: text))
        state.settings.selectedTextAllowed = false
        state.settings.screenTextAllowed = false
        state.workflow.startFnTapDictation()
        state.settings.selectedTextAllowed = true
        state.settings.screenTextAllowed = true
        state.settings.clipboardAllowed = true
        state.settings.currentAppAllowed = false
        state.settings.selectedDomains = [.aiVibeCoding]
        try #require(state.workflow.promoteFnTapToAgent())
        try #require(await eventually { state.workflow.agentPhase == .listening })
        #expect(text.visibleTextReads == 0)
        #expect(state.workflow.contextItems.isEmpty)
        state.workflow.finishAgentListening()
        try #require(await eventually { state.workflow.agentPhase == .answerReady })
        #expect(client.agentContexts == [[]])
        state.workflow.dismissAnswer()
        try await startAgentListening(state)
        #expect(text.visibleTextReads == 1)
        #expect(state.workflow.contextItems.contains { $0.kind == .clipboard })
        state.workflow.dismissAgent()
    }

    @Test("an account change cancels a history retry and a late first pass cannot start refinement")
    func cancelRetry() async throws {
        let env = AppStateTestEnvironment()
        defer { env.clean() }
        let audio = FakeAudioCapturing(recording: .init(wav: Data(count: 64), duration: 1, hasNonzeroSamples: true))
        let client = FakeReasoning(transcriptions: [.failure(.invalidResponse), .lateText("Late reply")])
        let state = try makeState(env, .fake(audio: audio, reasoning: client))
        state.settings.refineDictation = true
        let original = state.settings.configuration
        try await startListening(state)
        state.workflow.finishDictation()
        try #require(await eventually { state.data.historyEntries.first?.status == .failed })
        let id = try #require(state.data.historyEntries.first?.id)
        let retry = Task { await state.workflow.retryDictation(id) }
        defer { retry.cancel() }
        try #require(await eventually { client.transcribeCount == 2 })
        state.settings.qwenRegion = .singapore
        await retry.value
        #expect(state.data.historyEntries.first?.status == .cancelled)
        #expect(client.configurations == [original, original])
        #expect(client.refineCount == 0)
    }

    @Test("only a caret or a fully shared selection is an automatic write target")
    func selectionScope() async throws {
        for scenario in ["clipped", "removed", "disabled", "missing", "whole", "caret"] {
            let env = AppStateTestEnvironment()
            defer { env.clean() }
            let selection = ["clipped", "removed"].contains(scenario)
                ? String(repeating: "文", count: ContextCollector.textLimit + 1)
                : scenario == "caret" ? "" : "原文"
            let text = FakeTextWriting(snapshot: .fake(
                selectedText: scenario == "missing" ? "" : selection,
                valueBefore: selection, selectedRange: CFRange(location: 0, length: selection.utf16.count)
            ))
            let client = FakeReasoning(agentReply: .success(draft))
            let state = try makeState(env, .fake(reasoning: client, text: text))
            state.settings.selectedTextAllowed = scenario != "disabled"
            try await startAgentListening(state)
            if scenario == "removed" {
                let item = try #require(state.workflow.contextItems.first { $0.kind == .selectedText && $0.isClipped })
                state.workflow.removeContextItem(item)
            }
            state.workflow.finishAgentListening()
            if scenario == "whole" || scenario == "caret" {
                try #require(await eventually { state.workflow.agentPhase == .result })
            } else {
                try #require(await eventually { state.workflow.agentPhase == .answerReady })
                #expect(state.workflow.answerReplacesSelection)
                #expect(text.writes.isEmpty)
                #expect(env.pasteboard.string(forType: .string) == nil)
                #expect(!state.workflow.canUndoLastWrite)
                await state.workflow.insertAnswer()
            }
            #expect(text.writes == ["Draft"])
        }
    }

    @Test("the previous write cannot expose a withheld selection or delete a new one")
    func previousOutputSelection() async throws {
        for scenario in ["disabled", "removed", "changed"] {
            let env = AppStateTestEnvironment()
            defer { env.clean() }
            let text = FakeTextWriting(snapshot: .fake(valueBefore: "", selectedRange: CFRange(location: 0, length: 0)))
            let deletion = AgentResponse(transcript: "Delete", action: .writeText, target: .previous, output: "")
            let client = FakeReasoning(agentReply: .success(deletion))
            let state = try makeState(env, .fake(reasoning: client, text: text))
            state.settings.selectedTextAllowed = scenario != "disabled"
            try await startListening(state)
            state.workflow.finishDictation()
            try #require(await eventually { state.workflow.dictationPhase == .success })
            text.fieldValue = "Hello world."
            let selection = TextTargetSnapshot.fake(
                selectedText: "world", valueBefore: text.fieldValue, selectedRange: CFRange(location: 6, length: 5)
            )
            text.snapshot = scenario == "changed"
                ? .fake(valueBefore: text.fieldValue, selectedRange: CFRange(location: 12, length: 0)) : selection
            try await startAgentListening(state)
            if scenario != "disabled" {
                #expect(state.workflow.contextItems.contains { $0.kind == .previousOutput })
            }
            if scenario == "removed" {
                let selected = try #require(state.workflow.contextItems.first { $0.kind == .selectedText })
                state.workflow.removeContextItem(selected)
            }
            text.snapshot = selection
            state.workflow.finishAgentListening()
            try #require(await eventually { state.data.historyEntries.first?.status == .failed })
            if scenario != "changed" {
                let sent = try #require(client.agentContexts.first)
                #expect(!sent.contains { $0.kind == .selectedText || $0.kind == .previousOutput })
            }
            #expect(text.writes == ["Hello world."])
        }
    }

    @Test("an unclaimed draft survives timeout and new recordings even when history is off")
    func unclaimedDraft() async throws {
        let env = AppStateTestEnvironment()
        defer { env.clean() }
        let state = try makeState(env, .fake(reasoning: FakeReasoning(agentReply: .success(draft))))
        state.settings.historyRetention = .off
        state.settings.automaticAgentWriteBack = false
        try await startAgentListening(state)
        state.workflow.finishAgentListening()
        try #require(await eventually { state.workflow.agentPhase == .copyReady })
        let id = state.workflow.copyResultID
        state.workflow.dismissCopiedResult(id: id)
        state.workflow.startDictation()
        #expect(state.workflow.hasUnclaimedResult)
        #expect(state.workflow.pendingCopyText == "Draft")
        #expect(state.workflow.agentPhase == .copyReady)
        #expect(state.data.historyEntries.isEmpty)
        state.workflow.copyPendingText()
        #expect(env.pasteboard.string(forType: .string) == "Draft")
        #expect(!state.workflow.hasUnclaimedResult)
        try await startAgentListening(state)
        state.workflow.finishAgentListening()
        try #require(await eventually { state.workflow.agentPhase == .copyReady })
        state.workflow.copyPendingText()
        state.workflow.dismissCopiedResult(id: id)
        #expect(state.workflow.pendingCopyText == "Draft")
        state.workflow.dismissCopiedResult(id: state.workflow.copyResultID)
        #expect(state.workflow.pendingCopyText.isEmpty)
    }

    @Test("unverified Agent writes and answers allow manual copy without a second paste")
    func unverifiedAgent() async throws {
        for response in [answer, draft] {
            let env = AppStateTestEnvironment()
            defer { env.clean() }
            let text = FakeTextWriting()
            text.writeOutcome = .deliveredUnverified
            let state = try makeState(env, .fake(reasoning: FakeReasoning(agentReply: .success(response)), text: text))
            try await startAgentListening(state)
            state.workflow.finishAgentListening()
            if response.action == .answer {
                try #require(await eventually { state.workflow.agentPhase == .answerReady })
                await state.workflow.insertAnswer()
                await state.workflow.insertAnswer()
                state.workflow.startDictation()
                #expect(state.workflow.pendingAnswerStatus == localized("Tried to insert. Check the text."))
                state.workflow.copyAnswer()
            } else {
                try #require(await eventually { state.workflow.agentPhase == .copyReady })
                #expect(state.workflow.hasUnclaimedResult)
                state.workflow.copyPendingText()
            }
            #expect(state.data.historyEntries.first?.status == .unverified)
            #expect(state.data.historyEntries.first?.timing?.insertion == "deliveredUnverified")
            #expect(env.pasteboard.string(forType: .string) == response.output)
            #expect(!state.workflow.canUndoLastWrite)
            #expect(text.writes.count == 1)
        }
    }

    @Test("copying an answer before inserting cannot let a new recording interrupt the write")
    func answerInsertionInFlight() async throws {
        let env = AppStateTestEnvironment()
        defer { env.clean() }
        let text = FakeTextWriting()
        let state = try makeState(env, .fake(reasoning: FakeReasoning(agentReply: .success(answer)), text: text))
        try await startAgentListening(state)
        state.workflow.finishAgentListening()
        try #require(await eventually { state.workflow.agentPhase == .answerReady })
        state.workflow.copyAnswer()
        text.beforeWriteFinishes = {
            state.workflow.dismissAnswer()
            state.workflow.startDictation()
            #expect(state.workflow.agentPhase == .answerReady)
            #expect(!state.workflow.dictationIsListening)
        }
        await state.workflow.insertAnswer()
        text.beforeWriteFinishes = nil
        #expect(state.workflow.agentPhase == .hidden)
        #expect(state.workflow.canUndoLastWrite)
        #expect(state.data.historyEntries.first?.timing?.insertion == "verified")
        try await startListening(state)
        state.workflow.cancelDictation()
    }

    @Test("an interrupted paste cannot auto-copy over a new clipboard")
    func clipboardChanged() async throws {
        for agent in [true, false] {
            let env = AppStateTestEnvironment()
            defer { env.clean() }
            env.pasteboard.setString("new copy", forType: .string)
            let text = FakeTextWriting()
            text.writeError = .pasteboardChanged
            let state = try makeState(env, .fake(reasoning: FakeReasoning(agentReply: .success(draft)), text: text))
            if agent {
                try await startAgentListening(state)
                state.workflow.finishAgentListening()
            } else {
                try await startListening(state)
                state.workflow.finishDictation()
            }
            try #require(await eventually { state.workflow.hasUnclaimedResult })
            #expect(state.workflow.copyNotice == TextInteractionError.pasteboardChanged.localizedDescription)
            #expect(env.pasteboard.string(forType: .string) == "new copy")
            #expect(!state.workflow.hasCopiedPendingText)
        }
    }

    @Test("a failed, cancelled or unverified deletion retains its recording and never claims deletion in the next turn")
    func deletionHistory() async throws {
        for scenario in ["changed", "disabled", "cancelled", "unverified"] {
            let env = AppStateTestEnvironment()
            defer { env.clean() }
            let audio = FakeAudioCapturing(recording: .init(wav: Data(count: 64), duration: 1, hasNonzeroSamples: true))
            let deletion = AgentResponse(transcript: "Delete", action: .writeText, target: .previous, output: "")
            let text = FakeTextWriting(snapshot: .fake(valueBefore: "", selectedRange: CFRange(location: 0, length: 0)))
            let state = try makeState(env, .fake(audio: audio, reasoning: FakeReasoning(agentReply: .success(deletion)), text: text))
            try await startListening(state)
            state.workflow.finishDictation()
            try #require(await eventually { state.workflow.dictationPhase == .success })
            text.snapshot = .fake(valueBefore: "Hello world.", selectedRange: CFRange(location: 12, length: 0))
            text.fieldValue = "Hello world."
            let expected: HistoryStatus
            switch scenario {
            case "changed":
                text.replacementError = .targetChanged
                expected = .failed
            case "disabled":
                state.settings.automaticAgentWriteBack = false
                expected = .failed
            case "cancelled":
                text.beforeWriteFinishes = { state.workflow.dismissAgent() }
                expected = .cancelled
            default:
                text.writeOutcome = .deliveredUnverified
                expected = .unverified
            }
            try await startAgentListening(state)
            state.workflow.finishAgentListening()
            try #require(await eventually { state.data.historyEntries.first?.status == expected })
            text.beforeWriteFinishes = nil
            let entry = try #require(state.data.historyEntries.first)
            #expect(entry.mode == .agent && entry.input == "Delete")
            #expect(try await state.data.audio(for: entry) == Data(count: 64))
            if expected == .failed { #expect(entry.errorMessage != nil) }
            if expected == .unverified { #expect(!state.workflow.canUndoLastWrite) }
            try await startAgentListening(state)
            #expect(!state.workflow.contextItems.contains { $0.kind == .session })
            state.workflow.dismissAgent()
        }
    }

    @Test("using the first draft cancels refinement only, discards a late result and inserts exactly once")
    func useFirstDraft() async throws {
        let env = AppStateTestEnvironment()
        defer { env.clean() }
        let client = FakeReasoning(transcriptions: [.text("First draft.")], refinements: [.lateText("Too late.")])
        let text = FakeTextWriting()
        let state = try makeState(env, .fake(reasoning: client, text: text))
        state.settings.refineDictation = true
        try await startListening(state)
        state.workflow.finishDictation()
        try #require(await eventually { state.workflow.isRefining && client.refineCount == 1 })
        #expect(state.workflow.liveTranscript == "First draft.")
        #expect(state.workflow.dictationPhase.status(state.workflow) == localized("Refining…"))
        state.workflow.useFirstDraft()
        state.workflow.useFirstDraft()
        try #require(await eventually { state.workflow.dictationPhase == .success })
        #expect(client.refineCancelled)
        #expect(!state.workflow.isRefining)
        #expect(text.writes == ["First draft."])
        #expect(state.data.historyEntries.first?.timing?.refinement == "userSkipped")
        #expect(state.data.historyEntries.first?.output == "First draft.")
    }

    @Test("clearing context keeps a local Undo without attaching an old answer to a new account")
    func clearedPreviousOutput() async throws {
        let env = AppStateTestEnvironment()
        defer { env.clean() }
        let text = FakeTextWriting(snapshot: .fake(valueBefore: "", selectedRange: CFRange(location: 0, length: 0)))
        let state = try makeState(env, .fake(reasoning: FakeReasoning(agentReply: .success(answer)), text: text))
        try await startAgentListening(state)
        state.workflow.finishAgentListening()
        try #require(await eventually { state.workflow.agentPhase == .answerReady })
        state.settings.qwenRegion = .singapore
        #expect(state.workflow.hasUnclaimedResult)
        await state.workflow.insertAnswer()
        text.fieldValue = "Answer"
        text.snapshot = .fake(valueBefore: "Answer", selectedRange: CFRange(location: 6, length: 0))
        #expect(state.workflow.canUndoLastWrite)
        try await startAgentListening(state)
        #expect(!state.workflow.contextItems.contains { $0.kind == .session || $0.kind == .previousOutput })
        state.workflow.dismissAgent()
        await state.workflow.undoLastWrite()
        #expect(text.writes == ["Answer", ""])
    }

    @Test("a committed realtime preview is visible while processing and cannot leak into the next recording")
    func committedPreview() async throws {
        let env = AppStateTestEnvironment()
        defer { env.clean() }
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let realtime = FakeRealtime(transcript: "First pass", commitGate: gate)
        let state = try makeState(env, .fake(realtime: realtime))
        state.settings.qwenWorkspaceID = "workspace-a"
        try await startListening(state)
        state.workflow.finishDictation()
        try #require(await eventually { state.workflow.liveTranscript == "First pass" })
        #expect(state.workflow.dictationPhase == .processing)
        state.workflow.cancelDictation()
        state.settings.qwenWorkspaceID = ""
        try await startListening(state)
        await realtime.reportDelta("Stale text")
        release.finish()
        await Task.yield()
        #expect(state.workflow.liveTranscript.isEmpty)
        state.workflow.cancelDictation()
    }
}
