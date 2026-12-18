import CoreGraphics
import XCTest
@testable import FreefallCore

@MainActor
final class AgentControllerTests: XCTestCase {

    private var session: MockSession!
    private var perception: MockPerception!
    private var executor: MockExecutor!
    private var ui: MockUI!
    private var settings = AgentSettings(screenshotPolicy: .auto, settleDelayMs: 0, sparseElementThreshold: 5, instantCommands: false)
    private var controller: AgentController!
    private var phaseChanges: [AgentPhase] = []

    override func setUp() async throws {
        session = MockSession()
        perception = MockPerception()
        executor = MockExecutor()
        ui = MockUI()
        phaseChanges = []
        controller = AgentController(session: session, perception: perception, executor: executor, ui: ui,
                                     settings: { [unowned self] in self.settings })
        controller.onPhaseChange = { [unowned self] in self.phaseChanges.append($0) }
    }

    override func tearDown() async throws {
        controller = nil
    }

    private func click(_ id: Int) -> Action { .click(.element(id), button: .left, count: 1, modifiers: []) }

    /// Submits a task and waits for its first message.
    private func startTask(_ text: String = "open safari") async {
        controller.submit(text, source: .typed)
        await waitUntil("first message") { session.sent.count == 1 }
    }

    // MARK: The loop

    func testTaskSendsObservationAndInstruction() async {
        XCTAssertFalse(session.isRunning)
        controller.submit("  open safari \n", source: .typed)
        XCTAssertEqual(controller.phase, .starting)
        XCTAssertEqual(ui.tasks, ["open safari"])
        await waitUntil { session.sent.count == 1 }
        let first = session.sentTexts[0]
        XCTAssertTrue(first.contains("<screen"))
        XCTAssertTrue(first.hasSuffix("<user>open safari</user>"))
        XCTAssertNil(session.sent[0].image)
        XCTAssertEqual(perception.calls, [false])
        XCTAssertEqual(controller.phase, .thinking)
        XCTAssertTrue(executor.delegate === controller)
        XCTAssertEqual(ui.phases, [.starting, .thinking])
        XCTAssertEqual(phaseChanges, ui.phases)
    }

    func testUnchangedScreenIsReportedAndRepeatingLoopsStop() async {
        perception.fixedWindowTitle = "Same"
        await startTask()
        session.reply("click #3\n")
        await waitUntil("second message") { session.sent.count == 2 }
        XCTAssertTrue(session.sentTexts[1].contains("the screen looks the same as before your last commands"))
        XCTAssertFalse(session.sentTexts[1].contains("you repeated the same commands"))

        session.reply("click #3\n")
        await waitUntil("third message") { session.sent.count == 3 }
        XCTAssertTrue(session.sentTexts[2].contains("you repeated the same commands and nothing changed"))

        session.reply("click #3\n")
        await waitUntil("stopped") { controller.phase == .idle }
        XCTAssertEqual(session.sent.count, 3, "a third identical batch with no effect ends the task")
        XCTAssertEqual(ui.said.last, "I stopped: the same steps kept repeating without changing anything.")
    }

    func testAChangingScreenGetsNoProgressNote() async {
        await startTask()
        session.reply("click #3\n")
        await waitUntil("second message") { session.sent.count == 2 }
        XCTAssertFalse(session.sentTexts[1].contains("looks the same"))
    }

    func testInstantCommandRunsWithoutTheModel() async {
        settings.instantCommands = true
        controller.submit("open Safari", source: .voice)
        await waitUntil("done") { controller.phase == .idle && executor.performed == [.open("Safari")] }
        XCTAssertTrue(session.sent.isEmpty, "no model turn")
        XCTAssertEqual(ui.tasks, ["open Safari"])
    }

    func testFailedInstantCommandFallsBackToTheModel() async {
        settings.instantCommands = true
        executor.failNext = "no app named Safarri"
        controller.submit("open Safarri", source: .voice)
        await waitUntil("model asked") { session.sent.count == 1 }
        XCTAssertTrue(session.sentTexts[0].contains("no app named Safarri"), "the model hears what failed")
        XCTAssertTrue(session.sentTexts[0].hasSuffix("<user>open Safarri</user>"))
    }

    func testOpenCodeToolCallPlaceholderGetsAFormatReminder() async {
        await startTask()
        session.reply(OpenCodeSession.toolCallPlaceholder("read"))
        await waitUntil("format reminder") { session.sent.count == 2 }
        XCTAssertTrue(session.sentTexts[1].contains("could not run '#tool-call read"))
        XCTAssertTrue(ui.said.isEmpty, "the placeholder is never shown to the user")
    }

    func testEmptyInstructionIsIgnored() async {
        controller.submit("   ", source: .voice)
        await settle()
        XCTAssertTrue(session.sent.isEmpty)
        XCTAssertEqual(controller.phase, .idle)
    }

    func testCommandsRunWhileStreamingThenContinuationThenDone() async {
        await startTask()
        session.push(.messageStart, .textDelta("click #3\nlo"))
        XCTAssertEqual(executor.enqueued, [click(3)], "the click runs before the turn ends")
        XCTAssertEqual(controller.phase, .acting)
        session.push(.textDelta("ok\n"))
        XCTAssertEqual(executor.enqueued, [click(3)], "look is handled by the loop, not the executor")
        session.push(.messageStop, .assistant(text: "click #3\nlook\n", synthetic: false))
        XCTAssertEqual(executor.enqueued, [click(3)], "the assistant copy never runs again")
        executor.pendingFeedback = ["clicked #3 \"Safari\""]
        session.push(.result(.ok))

        await waitUntil("continuation") { session.sent.count == 2 }
        let continuation = session.sentTexts[1]
        XCTAssertTrue(continuation.contains("<screen"))
        XCTAssertTrue(continuation.contains("Window 2"), "a fresh observation")
        XCTAssertTrue(continuation.contains("- clicked #3 'Safari'"))
        XCTAssertTrue(continuation.hasSuffix("Continue the task. Reply with commands only."))
        XCTAssertEqual(controller.phase, .thinking)
        XCTAssertEqual(executor.performed, [click(3)])
        XCTAssertEqual(ui.metrics.count, 1)
        XCTAssertNotNil(controller.lastMetrics?.firstTokenMs)
        XCTAssertNotNil(controller.lastMetrics?.firstActionMs)
        XCTAssertNotNil(controller.lastMetrics?.turnMs)
        XCTAssertNotNil(controller.lastMetrics?.perceptionMs)

        session.reply("done")
        await waitUntil("idle") { controller.phase == .idle }
        XCTAssertEqual(session.sent.count, 2)
        XCTAssertEqual(ui.activities.last, .some(nil))
        XCTAssertTrue(ui.errors.isEmpty)
    }

    func testFallbackToAssistantMessageWithoutPartialMessages() async {
        await startTask()
        session.push(.assistant(text: "click #1\ndone", synthetic: false))
        XCTAssertEqual(executor.enqueued, [click(1)])
        session.push(.result(.ok))
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(executor.enqueued, [click(1)])
        XCTAssertEqual(session.sent.count, 1)
    }

    func testFinalLineWithoutNewlineIsFlushedAtMessageStop() async {
        await startTask()
        session.push(.messageStart, .textDelta("click #1\nclick #2"))
        XCTAssertEqual(executor.enqueued, [click(1)])
        session.push(.messageStop)
        XCTAssertEqual(executor.enqueued, [click(1), click(2)])
        session.push(.result(.ok))
        await waitUntil { session.sent.count == 2 }
    }

    func testLineCutOffByTheOutputLimitDoesNotRun() async {
        await startTask()
        // An API model stopped at max_tokens mid-line: no messageStop, a result saying so.
        session.push(.messageStart, .textDelta("click #1\nclick #1"))
        XCTAssertEqual(executor.enqueued, [click(1)])
        session.push(.assistant(text: "click #1\nclick #1", synthetic: false),
                     .result(TurnResult(isError: false, subtype: "success", text: "click #1\nclick #1",
                                        terminalReason: TurnResult.outputLimitReason)))
        XCTAssertEqual(executor.enqueued, [click(1)], "the cut-off 'click #1' (of 'click #12') never runs")
        await waitUntil("continuation") { session.sent.count == 2 }
        XCTAssertTrue(session.sentTexts[1].contains("cut off at the output limit"), session.sentTexts[1])
        XCTAssertTrue(session.sentTexts[1].contains("'click #1' was not run"), session.sentTexts[1])
    }

    func testPartialLineOfAFailedTurnDoesNotRun() async {
        await startTask()
        session.push(.messageStart, .textDelta("type \"hello wor"))
        session.push(.result(TurnResult(isError: true, subtype: "error", text: "The connection to MiniMax was lost. Try again.",
                                        terminalReason: TurnResult.modelAPIErrorReason)))
        XCTAssertTrue(executor.enqueued.isEmpty, "a half-received line never runs")
        XCTAssertEqual(ui.errors, ["The connection to MiniMax was lost. Try again."])
    }

    func testAPIModelErrorsAreShownAsIsNotAsAClaudeSignInProblem() async {
        await startTask()
        let message = "Groq rejected the request (400). Details: Please reduce the length of the messages: requested 140123 tokens; authorization header ok"
        session.push(.assistant(text: message, synthetic: true),
                     .result(TurnResult(isError: true, subtype: "error", text: message,
                                        terminalReason: TurnResult.modelAPIErrorReason)))
        XCTAssertEqual(ui.errors, [message])
    }

    func testProseOnlyReplyEndsTheTask() async {
        await startTask("where is the wifi menu?")
        session.reply("The Wi-Fi menu is at the top right of the screen.")
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(executor.enqueued, [.say("The Wi-Fi menu is at the top right of the screen.")])
        XCTAssertEqual(ui.said, ["The Wi-Fi menu is at the top right of the screen."])
        XCTAssertEqual(session.sent.count, 1)
    }

    func testSayAndAnnotationsOnlyEndTheTask() async {
        await startTask("where is send?")
        session.reply("circle #4 \"Send\"\nsay \"It's here.\"\n")
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(executor.enqueued.count, 2)
        XCTAssertEqual(session.sent.count, 1)
    }

    func testInvalidOnlyReplyTriggersExactlyOneFormatReminder() async {
        await startTask()
        session.reply("click nowhere\n")
        await waitUntil("format reminder") { session.sent.count == 2 }
        let reminder = session.sentTexts[1]
        XCTAssertTrue(reminder.contains("Your last reply could not be run"))
        XCTAssertTrue(reminder.contains("could not run 'click nowhere'"))
        XCTAssertTrue(reminder.contains("<screen"))

        session.reply("click nowhere\n")
        await waitUntil { controller.phase == .idle }
        await settle()
        XCTAssertEqual(session.sent.count, 2)
        XCTAssertEqual(ui.said.last, "I couldn't turn the model's reply into commands, so I stopped "
                       + "(could not run 'click nowhere': click needs a target like #12 or 640,400).")
    }

    func testAValidReplyAllowsAnotherFormatReminder() async {
        await startTask()
        session.reply("click nowhere\n")
        await waitUntil("first reminder") { session.sent.count == 2 }
        session.reply("click #2\nlook\n")
        await waitUntil("continuation") { session.sent.count == 3 }
        session.reply("click nowhere\n")
        await waitUntil("second reminder") { session.sent.count == 4 }
        XCTAssertTrue(session.sentTexts[3].contains("Your last reply could not be run"))
    }

    func testInvalidLinesAlongsideActionsGoToFeedback() async {
        await startTask()
        session.reply("click #2\nkey cmd+bogus\n")
        await waitUntil { session.sent.count == 2 }
        XCTAssertTrue(session.sentTexts[1].contains("could not run 'key cmd+bogus'"))
        XCTAssertTrue(session.sentTexts[1].contains("Continue the task"))
    }

    func testMaxStepsPausesTheTask() async {
        settings.maxStepsPerTask = 2
        await startTask()
        session.reply("click #1\n")
        await waitUntil { session.sent.count == 2 }
        session.reply("click #1\n")
        await waitUntil { session.sent.count == 3 }
        session.reply("click #1\n")
        await waitUntil { controller.phase == .idle }
        await settle()
        XCTAssertEqual(session.sent.count, 3)
        XCTAssertEqual(ui.said.last, "I paused after 2 steps. Say \"keep going\" to continue.")

        // "keep going" is a new task in the same conversation.
        controller.submit("keep going", source: .voice)
        await waitUntil { session.sent.count == 4 }
        XCTAssertTrue(session.sentTexts[3].hasSuffix("<user>keep going</user>"))
        XCTAssertEqual(session.restarts, 0)
    }

    func testSettleDelayAfterUIActions() async {
        settings.settleDelayMs = 150
        await startTask()
        session.reply("click #1\n")
        await settle(40)
        XCTAssertEqual(session.sent.count, 1, "still settling")
        await waitUntil { session.sent.count == 2 }
    }

    // MARK: Steering and stopping

    func testSteeringMidTurn() async {
        await startTask("open safari")
        session.push(.messageStart, .textDelta("click #1\n"))
        XCTAssertEqual(executor.enqueued, [click(1)])
        let cancelsBefore = executor.cancelCount

        controller.submit("actually open notes", source: .voice)
        XCTAssertEqual(session.interrupts, 1)
        XCTAssertGreaterThan(executor.cancelCount, cancelsBefore)
        XCTAssertEqual(controller.phase, .thinking)
        XCTAssertEqual(ui.tasks, ["open safari"], "a steer is not a new task")

        // Stale output of the interrupted turn is ignored.
        session.push(.textDelta("click #2\n"), .messageStop)
        XCTAssertEqual(executor.enqueued, [click(1)])
        await settle()
        XCTAssertEqual(session.sent.count, 1, "the steer waits for the interrupted turn's result")

        session.push(.result(.interrupted))
        await waitUntil("steer message") { session.sent.count == 2 }
        XCTAssertTrue(session.sentTexts[1].contains("New instruction while you were working"))
        XCTAssertTrue(session.sentTexts[1].hasSuffix("<user>actually open notes</user>"))
        XCTAssertTrue(session.sentTexts[1].contains("<screen"))
        XCTAssertTrue(ui.errors.isEmpty, "the interrupted result is not an error")

        session.reply("click #5\ndone")
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(executor.enqueued, [click(1), click(5)])
    }

    func testTwoSteersBeforeTheResultAreCombined() async {
        await startTask("a")
        session.push(.messageStart, .textDelta("click #1\n"))
        controller.submit("b", source: .typed)
        controller.submit("c", source: .typed)
        XCTAssertEqual(session.interrupts, 1)
        session.push(.result(.interrupted))
        await waitUntil { session.sent.count == 2 }
        XCTAssertTrue(session.sentTexts[1].hasSuffix("<user>b; c</user>"))
    }

    func testSteerTimeoutSendsWithoutResult() async {
        controller.steerResultTimeout = .milliseconds(80)
        await startTask("a")
        session.push(.messageStart)
        controller.submit("b", source: .typed)
        await settle(20)
        XCTAssertEqual(session.sent.count, 1)
        await waitUntil("steer after timeout") { session.sent.count == 2 }
        XCTAssertTrue(session.sentTexts[1].hasSuffix("<user>b</user>"))
        // The late result of the interrupted turn is still consumed, then the steer turn is live.
        session.push(.textDelta("click #9\n"), .result(.interrupted))
        XCTAssertTrue(executor.enqueued.isEmpty)
        session.reply("click #4\ndone")
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(executor.enqueued, [click(4)])
    }

    func testSteerBetweenTurnsAbandonsContinuationAndSendsNow() async {
        await startTask("a")
        perception.holdNext = true
        session.reply("click #1\n")
        await waitUntil("continuation observing") { perception.isHolding }

        controller.submit("b", source: .typed)
        XCTAssertEqual(session.interrupts, 0, "no turn is running")
        await waitUntil { session.sent.count == 2 }
        perception.release()
        await settle()
        XCTAssertEqual(session.sent.count, 2, "the abandoned continuation is never sent")
        XCTAssertTrue(session.sentTexts[1].contains("New instruction while you were working"))
        XCTAssertTrue(session.sentTexts[1].hasSuffix("<user>b</user>"))
    }

    func testSteerBeforeFirstMessageFoldsIntoTask() async {
        perception.holdNext = true
        controller.submit("open safari", source: .typed)
        await waitUntil { perception.isHolding }
        controller.submit("no, chrome", source: .typed)
        await waitUntil { session.sent.count == 1 }
        perception.release()
        await settle()
        XCTAssertEqual(session.sent.count, 1)
        XCTAssertTrue(session.sentTexts[0].hasSuffix("<user>open safari; no, chrome</user>"))
    }

    func testStopIgnoresTheRestOfTheTurn() async {
        await startTask()
        session.push(.messageStart, .textDelta("click #1\n"))
        controller.stop()
        XCTAssertEqual(session.interrupts, 1)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertEqual(ui.activities.last, .some(nil))
        session.push(.textDelta("click #2\n"), .messageStop, .result(.interrupted))
        await settle()
        XCTAssertEqual(executor.enqueued, [click(1)])
        XCTAssertEqual(session.sent.count, 1)
        XCTAssertTrue(ui.errors.isEmpty)

        controller.submit("next", source: .typed)
        await waitUntil { session.sent.count == 2 }
        session.reply("click #3\ndone")
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(executor.enqueued, [click(1), click(3)])
    }

    func testNewTaskBeforeInterruptedResultArrives() async {
        await startTask("a")
        session.push(.messageStart, .textDelta("click #1\n"))
        controller.stop()
        controller.submit("b", source: .typed)
        await waitUntil { session.sent.count == 2 }
        // The old turn is still finishing: its output must not leak into task b.
        session.push(.textDelta("click #9\n"), .result(.interrupted))
        XCTAssertEqual(executor.enqueued, [click(1)])
        session.reply("click #4\ndone")
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(executor.enqueued, [click(1), click(4)])
    }

    func testStopWhileIdleDoesNotInterrupt() {
        controller.stop()
        XCTAssertEqual(session.interrupts, 0)
        XCTAssertEqual(controller.phase, .idle)
    }

    // MARK: Confirmation

    func testConfirmDeclinedStopsTheTask() async {
        ui.confirmAnswer = false
        await startTask("email sam")
        session.reply("confirm \"Send the email to Sam?\"\nclick #9\n")
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(ui.questions, ["Send the email to Sam?"])
        XCTAssertEqual(ui.said.last, "Okay, I stopped there.")
        XCTAssertFalse(executor.performed.contains(click(9)))
        await settle()
        XCTAssertEqual(session.sent.count, 1)
        XCTAssertTrue(ui.phases.contains(.confirming))
    }

    func testConfirmDeclinedWhileStreamingIgnoresLaterCommands() async {
        ui.confirmAnswer = false
        await startTask("email sam")
        session.push(.messageStart, .textDelta("confirm \"Send?\"\n"))
        // Drive the executor as a real one would while the model is still writing.
        await executor.drain()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertEqual(session.interrupts, 1)
        session.push(.textDelta("click #9\n"), .result(.interrupted))
        XCTAssertFalse(executor.enqueued.contains(click(9)))
        XCTAssertTrue(ui.errors.isEmpty)
    }

    func testConfirmApprovedContinues() async {
        ui.confirmAnswer = true
        await startTask("email sam")
        session.reply("confirm \"Send?\"\nclick #9\n")
        await waitUntil { session.sent.count == 2 }
        XCTAssertTrue(executor.performed.contains(click(9)))
        XCTAssertEqual(controller.phase, .thinking)
    }

    func testRiskyClickWithoutConfirmAsksFirst() async {
        perception.labels = [9: "Send"]
        ui.confirmAnswer = false
        await startTask("email sam")
        session.reply("click #9\n")
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(executor.enqueued, [.confirm("Click “Send” in TestApp?"), click(9)])
        XCTAssertEqual(ui.questions, ["Click “Send” in TestApp?"])
        XCTAssertFalse(executor.performed.contains(click(9)))
        XCTAssertEqual(ui.said.last, "Okay, I stopped there.")
    }

    func testModelsOwnConfirmIsNotAskedTwice() async {
        perception.labels = [9: "Send"]
        await startTask("email sam")
        session.reply("confirm \"Send the email to Sam?\"\nsay \"Sending\"\nclick #9\nclick #9\n")
        await waitUntil { session.sent.count == 2 }
        XCTAssertEqual(ui.questions, ["Send the email to Sam?", "Click “Send” in TestApp?"],
                       "a confirm covers the next risky command only")
        XCTAssertEqual(executor.performed.filter { $0 == click(9) }.count, 2)
    }

    // MARK: Errors

    func testAuthErrorFromRealCLIOutput() async throws {
        await startTask()
        for line in [ClaudeStreamDecoderTests.syntheticLine, ClaudeStreamDecoderTests.authErrorResultLine] {
            session.push(try XCTUnwrap(ClaudeStreamDecoder.decode(line: line)))
        }
        XCTAssertEqual(ui.errors, ["Claude Code rejected its sign-in. Open Terminal, run claude, and sign in again."])
        guard case let .error(message) = controller.phase else { return XCTFail("expected .error") }
        XCTAssertTrue(message.contains("sign in again"))
        XCTAssertTrue(executor.enqueued.isEmpty, "synthetic messages are never executed")
    }

    func testGenericErrorResult() async {
        await startTask()
        session.push(.result(TurnResult(isError: true, subtype: "error_during_execution", text: "Overloaded")))
        XCTAssertEqual(ui.errors, ["Overloaded"])
        XCTAssertEqual(controller.phase, .error("Overloaded"))

        // The next submit is a fresh task.
        controller.submit("again", source: .typed)
        await waitUntil { session.sent.count == 2 }
        XCTAssertEqual(ui.tasks, ["open safari", "again"])
    }

    func testCLINoticeWithoutModelOutputIsAnError() async {
        await startTask()
        session.push(.assistant(text: "API Error: 529 overloaded", synthetic: true), .result(.ok))
        XCTAssertEqual(ui.errors, ["API Error: 529 overloaded"])
        XCTAssertEqual(controller.phase, .error("API Error: 529 overloaded"))
    }

    func testExecutorFailureShowsActivity() {
        controller.executorDidFail(click(4), error: "element not found")
        XCTAssertEqual(ui.activities.last, "Couldn't click #4: element not found")
        controller.executorWillPerform(click(4), description: "Click #4")
        XCTAssertEqual(ui.activities.last, "Click #4")
    }

    func testLongConversationRestartsBeforeTheNextTask() async {
        for i in 0...AgentController.maxConversationTurns {
            controller.submit("question \(i)", source: .typed)
            await waitUntil { session.sent.count == i + 1 }
            session.reply("say \"answer\"")
            await waitUntil { controller.phase == .idle }
        }
        XCTAssertEqual(session.restarts, 0)
        controller.submit("one more", source: .typed)
        XCTAssertEqual(session.restarts, 1)
        await waitUntil { session.sent.count == AgentController.maxConversationTurns + 2 }
    }

    func testLargeConversationStartsFreshBeforeTheNextTask() async {
        await startTask()
        let usage = TurnResult(isError: false, subtype: "success", inputTokens: 40, outputTokens: 200,
                               cacheReadTokens: 45_000, cacheCreationTokens: 6_000)
        session.reply("say \"hi\"", result: usage)
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(session.restarts, 0)
        controller.submit("next", source: .typed)
        XCTAssertEqual(session.restarts, 1, "over the token budget after a single turn")
        await waitUntil { session.sent.count == 2 }
    }

    func testKeepGoingAfterTheStepLimitKeepsTheConversation() async {
        settings.maxStepsPerTask = 0
        let big = TurnResult(isError: false, subtype: "success", cacheReadTokens: 80_000)
        await startTask()
        session.reply("click #1\n", result: big)
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(ui.said.last, "I paused after 0 steps. Say \"keep going\" to continue.")
        controller.submit("keep going", source: .typed)
        XCTAssertEqual(session.restarts, 0, "keep going needs the history")
        await waitUntil { session.sent.count == 2 }
        session.reply("say \"ok\"", result: big)
        await waitUntil { controller.phase == .idle }
        controller.submit("something else", source: .typed)
        XCTAssertEqual(session.restarts, 1)
    }

    func testCLINotFound() async {
        session.startError = ClaudeSessionError.cliNotFound
        var lookups = 0
        controller.locateCLI = { _ in lookups += 1; return false }
        controller.submit("open safari", source: .typed)
        XCTAssertEqual(controller.phase, .starting, "a login-shell lookup runs off the main thread first")
        XCTAssertTrue(ui.errors.isEmpty)
        let expected = "Claude Code CLI not found. Install Claude Code, then run claude auth login in Terminal."
        await waitUntil { !ui.errors.isEmpty }
        XCTAssertEqual(ui.errors, [expected])
        XCTAssertEqual(controller.phase, .error(expected))
        XCTAssertEqual(lookups, 1)
        await settle()
        XCTAssertTrue(session.sent.isEmpty)
    }

    func testCLIFoundByTheBackgroundLookupStartsTheTask() async {
        session.startError = ClaudeSessionError.cliNotFound
        controller.locateCLI = { [unowned self] _ in
            try? await Task.sleep(for: .milliseconds(30))
            self.session.startError = nil // The lookup filled the cache: the next launch works.
            return true
        }
        controller.submit("open safari", source: .typed)
        controller.submit("in a private window", source: .typed) // Folds into the waiting first message.
        XCTAssertEqual(controller.phase, .starting)
        await waitUntil { session.sent.count == 1 }
        XCTAssertTrue(session.sentTexts[0].hasSuffix("<user>open safari; in a private window</user>"))
        XCTAssertEqual(session.starts, 1)
        await settle()
        XCTAssertEqual(session.sent.count, 1)
        XCTAssertTrue(ui.errors.isEmpty)
    }

    func testPrewarmLooksForTheCLIInTheBackground() async {
        session.startError = ClaudeSessionError.cliNotFound
        var lookups = 0
        controller.locateCLI = { [unowned self] _ in
            lookups += 1
            self.session.startError = nil
            return true
        }
        controller.prewarm()
        controller.prewarm() // One lookup at a time.
        XCTAssertFalse(session.isRunning)
        await waitUntil { session.isRunning }
        XCTAssertEqual(lookups, 1)
        XCTAssertEqual(session.starts, 1)
        XCTAssertEqual(controller.phase, .idle)
    }

    func testSessionTerminationWhileBusy() async {
        await startTask()
        session.isRunning = false
        session.terminationHandler?("Error: boom")
        guard case let .error(message) = controller.phase else { return XCTFail("expected .error") }
        XCTAssertTrue(message.hasPrefix("Claude Code stopped unexpectedly."))
        XCTAssertTrue(message.contains("Error: boom"))
        XCTAssertEqual(ui.errors.count, 1)

        controller.submit("retry", source: .typed)
        await waitUntil { session.sent.count == 2 }
        XCTAssertEqual(session.starts, 2, "the next submit relaunches the CLI")
    }

    func testSessionTerminationWhileIdleIsSilent() {
        session.terminationHandler?("bye")
        XCTAssertTrue(ui.errors.isEmpty)
        XCTAssertEqual(controller.phase, .idle)
    }

    // MARK: Takeover

    func testUserTakeOverDropsStaleCommandsAndResumesFromAFreshLook() async {
        await startTask()
        session.push(.messageStart, .textDelta("click #1\n"))
        XCTAssertEqual(controller.phase, .acting)
        let cancelsBefore = executor.cancelCount
        controller.userTookOver()
        XCTAssertTrue(executor.isPaused)
        XCTAssertEqual(controller.phase, .paused)
        XCTAssertGreaterThan(executor.cancelCount, cancelsBefore, "queued commands were planned for the old screen")
        XCTAssertEqual(session.interrupts, 1)
        // The rest of the interrupted turn is ignored.
        session.push(.textDelta("type \"Hi Sam\\n\"\n"), .messageStop, .result(.interrupted))
        XCTAssertEqual(executor.enqueued, [click(1)])
        XCTAssertEqual(controller.phase, .paused)
        await settle()
        XCTAssertEqual(session.sent.count, 1, "nothing is sent while the user is in control")

        controller.userResumed()
        XCTAssertFalse(executor.isPaused)
        XCTAssertEqual(controller.phase, .thinking)
        await waitUntil("continuation after resume") { session.sent.count == 2 }
        let resumed = session.sentTexts[1]
        XCTAssertTrue(resumed.contains("Window 2"), "a fresh observation")
        XCTAssertTrue(resumed.contains("The user took over the mouse and keyboard"))
        XCTAssertTrue(resumed.hasSuffix("Continue the task. Reply with commands only."))
        session.reply("click #3\ndone")
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(executor.enqueued, [click(1), click(3)])
    }

    func testTakeoverBetweenTurnsAbandonsTheContinuation() async {
        await startTask()
        perception.holdNext = true
        session.reply("click #1\n")
        await waitUntil("continuation observing") { perception.isHolding }
        controller.userTookOver()
        perception.release()
        await settle()
        XCTAssertEqual(session.sent.count, 1, "the continuation planned before the takeover is dropped")
        controller.userResumed()
        await waitUntil { session.sent.count == 2 }
        XCTAssertTrue(session.sentTexts[1].contains("The user took over the mouse and keyboard"))
    }

    func testTakeoverBeforeTheFirstMessageSendsTheTaskOnResume() async {
        perception.holdNext = true
        controller.submit("open safari", source: .typed)
        await waitUntil { perception.isHolding }
        controller.userTookOver()
        perception.release()
        await settle()
        XCTAssertTrue(session.sent.isEmpty)
        controller.userResumed()
        await waitUntil { session.sent.count == 1 }
        XCTAssertTrue(session.sentTexts[0].hasSuffix("<user>open safari</user>"))
    }

    func testSteerWhilePausedEndsThePause() async {
        await startTask("a")
        session.push(.messageStart, .textDelta("click #1\n"))
        controller.userTookOver()
        session.push(.result(.interrupted))
        controller.submit("b", source: .typed)
        XCTAssertFalse(executor.isPaused)
        await waitUntil { session.sent.count == 2 }
        XCTAssertTrue(session.sentTexts[1].hasSuffix("<user>b</user>"))
        controller.userResumed() // Late idle notification: nothing more to do.
        await settle()
        XCTAssertEqual(session.sent.count, 2)
    }

    func testTakeoverIgnoredWhenIdle() {
        controller.userTookOver()
        XCTAssertFalse(executor.isPaused)
        XCTAssertEqual(controller.phase, .idle)
        controller.userResumed()
        XCTAssertEqual(controller.phase, .idle)
    }

    // MARK: Screenshots

    func testScreenshotPolicyAlways() async {
        settings.screenshotPolicy = .always
        await startTask()
        XCTAssertEqual(perception.calls, [true])
        XCTAssertNotNil(session.sent[0].image)
    }

    func testScreenshotPolicyNever() async {
        settings.screenshotPolicy = .never
        perception.elementCount = 0
        await startTask()
        XCTAssertEqual(perception.calls, [false])
        XCTAssertNil(session.sent[0].image)
        session.reply("look screenshot\n")
        await waitUntil { session.sent.count == 2 }
        XCTAssertEqual(perception.calls, [false, false])
        XCTAssertNil(session.sent[1].image)
    }

    func testAutoAddsScreenshotForSparseElementLists() async {
        perception.elementCount = 2
        perception.menuItems = 8 // Menu bar items don't count.
        await startTask()
        XCTAssertEqual(perception.calls, [false, true])
        XCTAssertNotNil(session.sent[0].image)
        XCTAssertTrue(session.sentTexts[0].contains("screenshot: attached"))
    }

    func testAutoAddsScreenshotWithoutAccessibility() async {
        perception.accessibilityAvailable = false
        await startTask()
        XCTAssertEqual(perception.calls, [false, true])
        XCTAssertNotNil(session.sent[0].image)
    }

    func testAutoSkipsScreenshotWithoutScreenRecording() async {
        perception.elementCount = 0
        perception.screenRecordingAvailable = false
        await startTask()
        XCTAssertEqual(perception.calls, [false], "no point asking for a screenshot that can't be taken")
    }

    func testAutoTakesScreenshotWhenTheModelAsks() async {
        await startTask()
        XCTAssertEqual(perception.calls, [false])
        XCTAssertNil(session.sent[0].image)
        session.reply("look screenshot\n")
        await waitUntil { session.sent.count == 2 }
        XCTAssertEqual(perception.calls, [false, true], "asked up front, no second observation")
        XCTAssertNotNil(session.sent[1].image)
        session.reply("look\n")
        await waitUntil { session.sent.count == 3 }
        XCTAssertNil(session.sent[2].image)
    }

    func testPerceptionCanDecideOnTheScreenshotInOnePass() async {
        let onePass = OnePassPerception()
        let session = MockSession()
        let controller = AgentController(session: session, perception: onePass, executor: MockExecutor(), ui: MockUI(),
                                         settings: { [unowned self] in self.settings })
        controller.submit("play", source: .typed)
        await waitUntil { session.sent.count == 1 }
        XCTAssertEqual(onePass.onePassCalls, 1)
        XCTAssertEqual(onePass.plainCalls, 0, "no second observation")
        XCTAssertNotNil(session.sent[0].image)
        withExtendedLifetime(controller) {}
    }

    func testScreenshotDecisionTable() {
        let rich = ScreenObservation(appName: "A", canvas: .unknown, elements: (0..<10).map {
            UIElementInfo(id: $0, role: "AXButton", label: "", frame: .zero)
        })
        let sparse = ScreenObservation(appName: "A", canvas: .unknown)
        let noAX = ScreenObservation(appName: "A", canvas: .unknown, elements: rich.elements, accessibilityAvailable: false)
        func decide(_ policy: ScreenshotPolicy, _ asked: Bool, _ obs: ScreenObservation) -> Bool {
            AgentController.needsScreenshot(policy: policy, modelAsked: asked, observation: obs, sparseThreshold: 5)
        }
        XCTAssertTrue(decide(.always, false, rich))
        XCTAssertFalse(decide(.never, true, sparse))
        XCTAssertFalse(decide(.auto, false, rich))
        XCTAssertTrue(decide(.auto, true, rich))
        XCTAssertTrue(decide(.auto, false, sparse))
        XCTAssertTrue(decide(.auto, false, noAX))
        XCTAssertTrue(AgentController.screenshotUpFront(policy: .auto, modelAsked: true))
        XCTAssertFalse(AgentController.screenshotUpFront(policy: .auto, modelAsked: false))
    }

    // MARK: Session lifecycle

    func testPrewarmStartsTheSession() {
        controller.prewarm()
        XCTAssertTrue(session.isRunning)
        XCTAssertEqual(session.starts, 1)
        controller.prewarm()
        XCTAssertEqual(session.starts, 1)
    }

    func testNewConversationRestarts() async {
        await startTask()
        controller.newConversation()
        XCTAssertEqual(session.restarts, 1)
        XCTAssertEqual(session.interrupts, 1)
        XCTAssertEqual(controller.phase, .idle)
        // Counters were reset: the next turn's output is accepted right away.
        controller.submit("next", source: .typed)
        await waitUntil { session.sent.count == 2 }
        session.reply("click #2\ndone")
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(executor.enqueued, [click(2)])
    }

    func testSettingsChangedRestartsOnlyForLaunchSettings() async {
        controller.prewarm()
        settings.screenshotPolicy = .always
        controller.settingsChanged()
        XCTAssertEqual(session.restarts, 0, "screenshot policy doesn't need a new process")
        settings.model = "sonnet"
        controller.settingsChanged()
        XCTAssertEqual(session.restarts, 1)
    }

    func testModelPickedJustBeforeSubmittingIsUsed() async {
        controller.prewarm()
        settings.model = "opus" // The debounced settingsChanged() hasn't arrived yet.
        controller.submit("open safari", source: .typed)
        XCTAssertEqual(session.restarts, 1, "the prewarmed process runs the old model")
        await waitUntil { session.sent.count == 1 }
        controller.settingsChanged() // The late notification has nothing left to do.
        XCTAssertEqual(session.restarts, 1)
    }

    func testSettingsChangedWhileBusyRestartsBeforeNextTask() async {
        await startTask()
        settings.model = "opus"
        controller.settingsChanged()
        XCTAssertEqual(session.restarts, 0)
        session.reply("done")
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(session.restarts, 0)
        controller.submit("next", source: .typed)
        XCTAssertEqual(session.restarts, 1)
        await waitUntil { session.sent.count == 2 }
    }
}

/// A perception layer that decides on the screenshot within one observation.
@MainActor
private final class OnePassPerception: Perceiving {
    private(set) var onePassCalls = 0
    private(set) var plainCalls = 0

    func observe(includeScreenshot: Bool) async -> ScreenObservation {
        plainCalls += 1
        return ScreenObservation(appName: "Game", canvas: .unknown, screenshotJPEG: includeScreenshot ? Data([0xFF]) : nil)
    }

    func observe(screenshotIf needsScreenshot: @escaping @Sendable (ScreenObservation) -> Bool) async -> ScreenObservation {
        onePassCalls += 1
        var observation = ScreenObservation(appName: "Game", canvas: .unknown)
        if needsScreenshot(observation) { observation.screenshotJPEG = Data([0xFF, 0xD8]) }
        return observation
    }
}
