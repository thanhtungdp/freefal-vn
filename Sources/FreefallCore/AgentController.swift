import Foundation
import os

private let agentLog = Logger(subsystem: "app.freefall", category: "agent")

/// The agent loop: observe the screen → send it to Claude → run each streamed command the moment its
/// line arrives → observe again, until the model writes `done` (or answers, or the user stops it).
///
/// Everything runs on the main actor. Asynchronous steps (observing, draining the executor, waiting
/// for a confirmation, settling) are tagged with a task *generation*; `stop`, steering and errors bump
/// it, so work belonging to an older task can never act on a newer one.
@MainActor
public final class AgentController: ActionExecutorDelegate {

    /// Every change is reported to `ui.agentPhaseChanged` and `onPhaseChange`.
    public private(set) var phase: AgentPhase = .idle {
        didSet {
            guard phase != oldValue else { return }
            ui.agentPhaseChanged(phase)
            onPhaseChange?(phase)
        }
    }

    public var onPhaseChange: ((AgentPhase) -> Void)?
    public private(set) var lastMetrics: TurnMetrics?

    private let session: ClaudeSessioning
    private let perception: Perceiving
    private let executor: ActionExecuting
    private let ui: AgentUI
    private let settings: @MainActor () -> AgentSettings

    // MARK: Task state

    private var generation = 0
    private var stepCount = 0
    private var formatRetries = 0
    /// Progress tracking within a task: the screen the last commands acted on, those commands, and how many
    /// batches in a row repeated the previous one without changing the screen.
    private var lastScreenFingerprint: Int?
    private var lastBatch: [Action] = []
    private var pendingBatch: [Action] = []
    private var repeatStreak = 0
    /// The task's first message, until it has been sent (a steer before then folds into it).
    private var unsentTaskInstruction: String?
    private var pendingSteer: String?
    /// A steer is waiting for the interrupted turn's `result` before it is sent.
    private var steerAwaitsInterruptedResult = false
    private var steerTimeoutTask: Task<Void, Never>?
    private var phaseBeforeConfirm: AgentPhase?
    /// An off-main lookup for the CLI (login shell) is running.
    private var resolvingCLI = false
    /// The task's first message waits for that lookup.
    private var taskAwaitsCLI = false
    /// The screen the live turn's commands refer to (for the risk gate; no screenshot kept).
    private var screenForGate: ScreenObservation?

    // MARK: CLI turn bookkeeping
    //
    // The CLI handles messages strictly in order, so stream events always belong to the oldest turn
    // that has no `result` yet. Interrupted turns stay counted until their result arrives; while the
    // oldest outstanding turn is an ignored one, every stream event is dropped.

    private var outstandingTurns = 0
    private var ignoredTurns = 0
    /// A turn whose output we act on is running.
    private var turnInFlight: Bool { outstandingTurns > ignoredTurns }
    /// Stream events currently belong to the live turn.
    private var acceptingStream: Bool { outstandingTurns > 0 && ignoredTurns == 0 }

    private var parser = StreamingActionParser()
    private var turn = TurnState()

    // MARK: Conversation state

    private var conversationTurns = 0
    /// Size of the conversation after the latest turn, from the CLI's usage report (0 if unknown).
    private var contextTokens = 0
    /// The last task stopped at the step limit, so the next one is probably "keep going".
    private var lastTaskHitStepLimit = false
    private var lastActivity: Date?
    /// Launch-relevant settings changed while busy; restart before the next task.
    private var needsRestart = false
    /// The settings the current CLI process was launched with (nil if unknown).
    private var launchSettings: AgentSettings?

    static let staleConversationInterval: TimeInterval = 15 * 60
    /// Every turn re-reads the whole conversation (a full <screen> per turn), so a long one slows
    /// down the first token. A new task starts a fresh conversation past these limits.
    static let maxConversationTurns = 20
    static let maxConversationTokens = 50_000
    /// Even "keep going" after the step limit starts afresh past this, well before the context
    /// window fills up and the CLI has to compact it.
    static let hardConversationTokens = 150_000
    /// How long a steer waits for the interrupted turn's `result` before it is sent anyway.
    var steerResultTimeout: Duration = .milliseconds(1500)
    /// Finds the CLI off the main thread, login shell included, so the session's next launch finds
    /// it in the cache (`ClaudeCLI.makeLaunchConfig` never asks a login shell on the main thread).
    /// Returns whether it was found. Tests replace it.
    var locateCLI: @MainActor (AgentSettings) async -> Bool = { await ClaudeCLI.resolve(override: $0.claudePath) != nil }

    static let takeoverFeedback = "The user took over the mouse and keyboard: your commands that hadn't run yet were dropped, "
        + "and the screen may have changed. Check it before you continue."

    public init(session: ClaudeSessioning, perception: Perceiving, executor: ActionExecuting, ui: AgentUI,
                settings: @escaping @MainActor () -> AgentSettings) {
        self.session = session
        self.perception = perception
        self.executor = executor
        self.ui = ui
        self.settings = settings
        executor.delegate = self
        session.eventHandler = { [weak self] event in self?.handle(event) }
        session.terminationHandler = { [weak self] stderrTail in self?.sessionTerminated(stderrTail) }
    }

    // MARK: Public API

    /// Spawns the CLI ahead of the first task (costs no tokens).
    public func prewarm() {
        guard !session.isRunning else { return }
        do {
            try startPrewarmed()
        } catch ClaudeSessionError.cliNotFound {
            // Not at a usual install location. A login shell may know it, but never on the main thread.
            resolveCLIInBackground()
        } catch {
            agentLog.info("Prewarm failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func startPrewarmed() throws {
        try session.start()
        resetConversation()
        launchSettings = settings()
        needsRestart = false
    }

    /// A new task when idle; otherwise steers the running task toward the new instruction.
    public func submit(_ instruction: String, source: InputSource) {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if phase.isBusy {
            steer(text)
        } else {
            startTask(text)
        }
    }

    public func stop() {
        generation += 1
        executor.cancelAll()
        executor.isPaused = false
        clearSteer()
        unsentTaskInstruction = nil
        taskAwaitsCLI = false
        phaseBeforeConfirm = nil
        if turnInFlight {
            ignoredTurns += 1
            session.interrupt()
        }
        phase = .idle
        ui.agentActivity(nil)
    }

    /// Stops and continues with a fresh CLI process (pre-warmed when possible).
    public func newConversation() {
        stop()
        do {
            try session.restart(config: nil)
            launchSettings = settings()
        } catch {
            // Never keep the old conversation alive by accident; the next task launches anew.
            session.shutdown()
            launchSettings = nil
            agentLog.info("Restart failed: \(error.localizedDescription, privacy: .public)")
        }
        resetConversation()
        needsRestart = false
    }

    /// The user grabbed the mouse/keyboard. Everything queued or still streaming was planned for the
    /// screen as it was, so (as with a steer) it is dropped, the live turn is interrupted, and the task
    /// carries on from a fresh look at the screen in `userResumed()`.
    /// Ignored while confirming (the user is answering the prompt) or when not busy.
    public func userTookOver() {
        guard phase.isBusy, phase != .paused, phase != .confirming else { return }
        generation += 1
        executor.cancelAll()
        executor.isPaused = true
        if turnInFlight {
            ignoredTurns += 1
            session.interrupt()
        }
        // A steer waiting for its interrupted turn goes out on resume instead, with a fresh look.
        steerAwaitsInterruptedResult = false
        steerTimeoutTask?.cancel()
        steerTimeoutTask = nil
        phase = .paused
    }

    /// The user let go: look at the screen again and continue from there.
    public func userResumed() {
        guard phase == .paused else { return }
        executor.isPaused = false
        guard !taskAwaitsCLI else {
            phase = .starting // The first message goes out once the CLI is found.
            return
        }
        let gen = generation
        let outgoing: Outgoing
        if unsentTaskInstruction != nil {
            outgoing = .task
        } else if pendingSteer != nil {
            outgoing = .steer
        } else {
            outgoing = .continuation(extraFeedback: [Self.takeoverFeedback])
        }
        phase = session.isRunning ? .thinking : .starting
        Task { [weak self] in await self?.observeAndSend(outgoing, wantScreenshot: false, generation: gen) }
    }

    /// Applies new settings: restarts the CLI right away when idle, or before the next task when busy.
    /// Settings that don't affect the CLI process (steps, screenshots…) take effect on the next turn
    /// without dropping the conversation.
    public func settingsChanged() {
        let current = settings()
        if let launched = launchSettings, Self.sameLaunchSettings(launched, current) {
            needsRestart = false
            return
        }
        if phase.isBusy {
            needsRestart = true
            return
        }
        needsRestart = false
        guard session.isRunning else { return } // The next start() reads the new configuration.
        do {
            try session.restart(config: nil)
            launchSettings = current
        } catch {
            session.shutdown()
            launchSettings = nil
            agentLog.info("Restart after settings change failed: \(error.localizedDescription, privacy: .public)")
        }
        resetConversation()
    }

    // MARK: ActionExecutorDelegate

    public func executorWillPerform(_ action: Action, description: String) {
        ui.agentActivity(description)
    }

    public func executorDidFail(_ action: Action, error: String) {
        instantRunFailed = true
        // The model hears about it through `executor.takeFeedback()` in the next <screen>.
        let what = action.shortDescription
        ui.agentActivity("Couldn't \(what.prefix(1).lowercased() + what.dropFirst()): \(error)")
    }

    public func executorNeedsConfirmation(_ message: String) async -> Bool {
        let gen = generation
        if phase != .confirming { phaseBeforeConfirm = phase }
        phase = .confirming
        let approved = await ui.agentConfirm(message)
        guard gen == generation else { return false }
        let restored = phaseBeforeConfirm ?? .acting
        phaseBeforeConfirm = nil
        guard approved else {
            // Ends the task now, even if the model is still streaming more commands.
            stop()
            ui.agentSaid("Okay, I stopped there.")
            return false
        }
        phase = restored
        return true
    }

    public func executorDidSay(_ text: String) {
        ui.agentSaid(text)
    }

    // MARK: Starting and steering

    /// Set when an action fails during an instant command, so the task falls back to the model.
    private var instantRunFailed = false

    /// Runs a request the instant-command grammar understood, without a model turn. If any command fails
    /// (an app name that isn't installed, say), the request goes to the model with that feedback.
    private func runInstant(_ actions: [Action], instruction: String) {
        generation += 1
        let gen = generation
        resetProgressTracking()
        clearSteer()
        phaseBeforeConfirm = nil
        executor.isPaused = false
        instantRunFailed = false
        ui.agentTaskStarted(instruction)
        phase = .acting
        for action in actions {
            if let question = RiskGate.question(for: action, screen: screenForGate, openedApp: nil) {
                executor.enqueue(.confirm(question))
            }
            executor.enqueue(action)
        }
        Task { [weak self, executor] in
            await executor.drain()
            guard let self, gen == self.generation else { return }
            if self.instantRunFailed {
                agentLog.info("Instant command failed; asking the model")
                self.startTask(instruction, allowInstant: false) // The failure reaches the model as feedback.
            } else {
                _ = executor.takeFeedback()
                self.finishTask()
            }
        }
    }

    private func startTask(_ instruction: String, allowInstant: Bool = true) {
        if allowInstant, settings().instantCommands, let actions = InstantCommands.actions(for: instruction) {
            runInstant(actions, instruction: instruction)
            return
        }
        generation += 1
        let gen = generation
        stepCount = 0
        formatRetries = 0
        resetProgressTracking()
        clearSteer()
        phaseBeforeConfirm = nil
        taskAwaitsCLI = false
        executor.isPaused = false
        unsentTaskInstruction = instruction
        ui.agentTaskStarted(instruction)

        phase = session.isRunning ? .thinking : .starting
        do {
            try launchForTask(settings())
        } catch ClaudeSessionError.cliNotFound {
            // Not at any of the usual install locations. A login shell may know where it is, but that
            // lookup never runs on the main thread: the first message goes out once it's done.
            taskAwaitsCLI = true
            resolveCLIInBackground()
            return
        } catch {
            fail(with: error)
            return
        }
        if turnInFlight {
            // Not expected (a live turn means we were busy), but never mix two turns' output.
            ignoredTurns = outstandingTurns
            session.interrupt()
        }
        Task { [weak self] in await self?.observeAndSend(.task, wantScreenshot: false, generation: gen) }
    }

    /// Launches the CLI for a new task, or restarts it for a fresh conversation when the current one
    /// is stale, too long, or runs with other launch settings than `current` (e.g. a model picked just
    /// before submitting, before the debounced `settingsChanged()` arrived).
    private func launchForTask(_ current: AgentSettings) throws {
        let wasRunning = session.isRunning
        let stale = lastActivity.map { Date().timeIntervalSince($0) > Self.staleConversationInterval } ?? false
        let launchedDifferently = launchSettings.map { !Self.sameLaunchSettings($0, current) } ?? false
        if wasRunning && (needsRestart || stale || launchedDifferently || conversationIsTooLong) {
            try session.restart(config: nil)
            resetConversation()
        } else {
            if !wasRunning { resetConversation() }
            try session.start()
        }
        needsRestart = false
        launchSettings = current
        lastTaskHitStepLimit = false
    }

    /// Checked between tasks, where switching to a fresh (pre-warmed) process costs nothing.
    private var conversationIsTooLong: Bool {
        if lastTaskHitStepLimit {
            // "keep going" needs the history: start over only before the context would overflow.
            return contextTokens > Self.hardConversationTokens
        }
        return conversationTurns > Self.maxConversationTurns || contextTokens > Self.maxConversationTokens
    }

    /// Looks for the CLI off the main thread (the login-shell lookup can take seconds), then launches
    /// it for the waiting task, or as a prewarm.
    private func resolveCLIInBackground() {
        guard !resolvingCLI else { return }
        resolvingCLI = true
        let current = settings()
        Task { [weak self] in
            guard let self else { return }
            let found = await self.locateCLI(current)
            self.resolvingCLI = false
            self.cliResolved(found: found)
        }
    }

    private func cliResolved(found: Bool) {
        guard taskAwaitsCLI else {
            // A prewarm: launch now unless something else already did.
            guard found, !phase.isBusy, !session.isRunning else { return }
            do {
                try startPrewarmed()
            } catch {
                agentLog.info("Prewarm failed: \(error.localizedDescription, privacy: .public)")
            }
            return
        }
        taskAwaitsCLI = false
        guard phase.isBusy, unsentTaskInstruction != nil else { return }
        do {
            guard found else { throw ClaudeSessionError.cliNotFound }
            try launchForTask(settings())
        } catch {
            fail(with: error)
            return
        }
        guard phase != .paused else { return } // userResumed() sends it.
        let gen = generation
        Task { [weak self] in await self?.observeAndSend(.task, wantScreenshot: false, generation: gen) }
    }

    private func resetProgressTracking() {
        lastScreenFingerprint = nil
        lastBatch = []
        pendingBatch = []
        repeatStreak = 0
    }

    /// Feedback about progress for the next message, and whether to stop: compares the new screen with the
    /// one the last commands acted on. Only for screens with an element list (a screenshot-only screen
    /// can change without its elements changing).
    func progressNotes(for observation: ScreenObservation, afterBatch batch: [Action]) -> (notes: [String], stop: Bool) {
        let fingerprint = ScreenFingerprint.of(observation)
        defer {
            lastScreenFingerprint = fingerprint
            if !batch.isEmpty { lastBatch = batch }
        }
        guard let fingerprint, let previous = lastScreenFingerprint, !batch.isEmpty, fingerprint == previous else {
            repeatStreak = 0
            return ([], false)
        }
        repeatStreak = batch == lastBatch ? repeatStreak + 1 : 0
        if repeatStreak >= 2 { return ([], true) }
        var notes = ["the screen looks the same as before your last commands: they may not have worked"]
        if repeatStreak == 1 {
            notes.append("you repeated the same commands and nothing changed: don't repeat them; try another way or say what is blocking you")
        }
        return (notes, false)
    }

    private func steer(_ instruction: String) {
        executor.cancelAll()
        if phase == .paused { executor.isPaused = false }
        phaseBeforeConfirm = nil
        generation += 1
        let gen = generation
        stepCount = 0
        formatRetries = 0
        resetProgressTracking()

        if let unsent = unsentTaskInstruction {
            // The task's first message hasn't gone out yet (still observing): fold the new words into it.
            unsentTaskInstruction = "\(unsent); \(instruction)"
            if taskAwaitsCLI {
                phase = .starting // It goes out once the CLI is found.
            } else {
                phase = .thinking
                Task { [weak self] in await self?.observeAndSend(.task, wantScreenshot: false, generation: gen) }
            }
            return
        }
        phase = .thinking

        pendingSteer = pendingSteer.map { "\($0); \(instruction)" } ?? instruction
        if turnInFlight {
            ignoredTurns += 1
            session.interrupt()
            steerAwaitsInterruptedResult = true
            scheduleSteerTimeout()
        } else if !steerAwaitsInterruptedResult {
            Task { [weak self] in await self?.observeAndSend(.steer, wantScreenshot: false, generation: gen) }
        }
        // Otherwise the combined steer goes out when the interrupted turn's result arrives.
    }

    /// Safety net in case the interrupted turn's `result` never shows up.
    private func scheduleSteerTimeout() {
        guard steerTimeoutTask == nil else { return }
        let timeout = steerResultTimeout
        steerTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self else { return }
            self.steerTimeoutTask = nil
            if self.steerAwaitsInterruptedResult {
                agentLog.info("No result after interrupt; sending the new instruction anyway")
                self.sendPendingSteer()
            }
        }
    }

    private func sendPendingSteer() {
        steerAwaitsInterruptedResult = false
        steerTimeoutTask?.cancel()
        steerTimeoutTask = nil
        guard pendingSteer != nil else { return }
        let gen = generation
        Task { [weak self] in await self?.observeAndSend(.steer, wantScreenshot: false, generation: gen) }
    }

    private func clearSteer() {
        pendingSteer = nil
        steerAwaitsInterruptedResult = false
        steerTimeoutTask?.cancel()
        steerTimeoutTask = nil
    }

    // MARK: Observing and sending

    private enum Outgoing {
        case task
        case steer
        case continuation(extraFeedback: [String])
        case formatReminder(problems: [String])
    }

    private func observeAndSend(_ outgoing: Outgoing, wantScreenshot: Bool, generation gen: Int) async {
        let current = settings()
        let clock = ContinuousClock()
        let started = clock.now
        let upFront = Self.screenshotUpFront(policy: current.screenshotPolicy, modelAsked: wantScreenshot)
        var observation: ScreenObservation
        if upFront || current.screenshotPolicy == .never {
            observation = await perception.observe(includeScreenshot: upFront)
        } else {
            // `.auto`: only pay for a screenshot once the element list turns out not to be enough. The
            // perception layer decides that in the same pass, right after reading the tree.
            let policy = current.screenshotPolicy
            let threshold = current.sparseElementThreshold
            observation = await perception.observe(screenshotIf: { candidate in
                AgentController.needsScreenshot(policy: policy, modelAsked: false, observation: candidate,
                                                sparseThreshold: threshold)
            })
        }
        guard gen == generation else { return }
        if current.screenshotPolicy == .never { observation.screenshotJPEG = nil }
        let perceptionMs = Self.milliseconds(started.duration(to: clock.now))
        send(outgoing, observation: observation, perceptionMs: perceptionMs)
    }

    private func send(_ outgoing: Outgoing, observation: ScreenObservation, perceptionMs: Int) {
        let text: String
        switch outgoing {
        case .task:
            guard let instruction = unsentTaskInstruction else { return }
            lastScreenFingerprint = ScreenFingerprint.of(observation)
            let screen = ObservationFormatter.format(observation, feedback: executor.takeFeedback())
            text = TurnMessage.task(instruction, observation: screen)
        case .steer:
            guard let instruction = pendingSteer else { return }
            lastScreenFingerprint = ScreenFingerprint.of(observation)
            let screen = ObservationFormatter.format(observation, feedback: executor.takeFeedback())
            text = TurnMessage.steer(instruction, observation: screen)
        case let .continuation(extraFeedback):
            let progress = progressNotes(for: observation, afterBatch: pendingBatch)
            pendingBatch = []
            if progress.stop {
                ui.agentSaid("I stopped: the same steps kept repeating without changing anything.")
                finishTask()
                return
            }
            let screen = ObservationFormatter.format(observation, feedback: executor.takeFeedback() + extraFeedback + progress.notes)
            text = TurnMessage.continuation(observation: screen)
        case let .formatReminder(problems):
            let screen = ObservationFormatter.format(observation, feedback: executor.takeFeedback())
            text = TurnMessage.formatReminder(observation: screen, problems: problems)
        }

        do {
            try session.send(text: text, imageJPEG: observation.screenshotJPEG, priority: nil)
        } catch {
            fail(with: error)
            return
        }
        var gateScreen = observation
        gateScreen.screenshotJPEG = nil
        screenForGate = gateScreen

        switch outgoing {
        case .task: unsentTaskInstruction = nil
        case .steer: pendingSteer = nil
        case .continuation, .formatReminder: break
        }
        parser.reset()
        turn = TurnState(sentAt: ContinuousClock.now, perceptionMs: perceptionMs)
        outstandingTurns += 1
        conversationTurns += 1
        lastActivity = Date()
        setWorkingPhase(.thinking)
    }

    /// In `.auto` mode a screenshot is taken up front only when the model asked for one.
    nonisolated static func screenshotUpFront(policy: ScreenshotPolicy, modelAsked: Bool) -> Bool {
        switch policy {
        case .always: return true
        case .never: return false
        case .auto: return modelAsked
        }
    }

    /// Whether the message for `observation` should carry a screenshot.
    /// `.auto`: when the model asked, Accessibility is unavailable, or the element list (menu bar
    /// excluded) is sparser than `sparseThreshold` — typical of games, canvases and some web apps.
    nonisolated static func needsScreenshot(policy: ScreenshotPolicy, modelAsked: Bool, observation: ScreenObservation,
                                            sparseThreshold: Int) -> Bool {
        switch policy {
        case .always: return true
        case .never: return false
        case .auto:
            if modelAsked || !observation.accessibilityAvailable { return true }
            let count = observation.elements.reduce(0) { $1.isMenuBarItem ? $0 : $0 + 1 }
            return count < sparseThreshold
        }
    }

    // MARK: Stream events

    private struct TurnState {
        var sentAt: ContinuousClock.Instant?
        var perceptionMs: Int?
        var firstTokenMs: Int?
        var firstActionMs: Int?
        /// Text deltas arrived for the current message (so its full `assistant` copy must not run again).
        var deltasInMessage = false
        var sawDone = false
        var sawLook = false
        var wantScreenshot = false
        var sawUIAction = false
        /// Any command or prose (anything but invalid lines).
        var hadValidOutput = false
        var invalid: [String] = []
        /// Text of a CLI-generated (`<synthetic>`) message, usually an error notice.
        var syntheticText: String?
        /// The latest command that touches the UI is a `confirm`, which covers the next risky one.
        var confirmCoversNext = false
        /// The target of an `open` in this batch: later commands probably go to that app.
        var openedApp: String?
        /// The commands of this turn that touch the UI (for spotting a batch that repeats without effect).
        var uiActions: [Action] = []
    }

    private func handle(_ event: ClaudeEvent) {
        switch event {
        case .messageStart:
            guard acceptingStream else { return }
            parser.reset()
            turn.deltasInMessage = false
        case let .textDelta(text):
            guard acceptingStream else { return }
            turn.deltasInMessage = true
            noteFirstToken()
            process(parser.feed(text))
        case .messageStop:
            guard acceptingStream else { return }
            process(parser.finish())
        case let .assistant(text, synthetic):
            guard acceptingStream else { return }
            if synthetic {
                turn.syntheticText = text
            } else if !turn.deltasInMessage, !text.isEmpty {
                // Partial messages are missing: run the complete message instead.
                noteFirstToken()
                process(parser.feed(text))
                process(parser.finish())
            }
        case let .result(result):
            handleResult(result)
        case .initialized, .blockStart, .controlResponse, .controlRequest, .other:
            break
        }
    }

    private func noteFirstToken() {
        if turn.firstTokenMs == nil { turn.firstTokenMs = Self.elapsedMilliseconds(since: turn.sentAt) }
    }

    private func process(_ results: [ParseResult]) {
        for result in results {
            guard acceptingStream else { return } // A callback may have stopped or steered us.
            switch result {
            case .action(.done):
                turn.hadValidOutput = true
                turn.sawDone = true
            case let .action(.look(screenshot)):
                turn.hadValidOutput = true
                turn.sawLook = true
                turn.wantScreenshot = turn.wantScreenshot || screenshot
            case let .action(action):
                enqueue(action)
            case let .prose(text):
                enqueue(.say(text))
            case let .invalid(line, reason):
                turn.invalid.append("could not run '\(line)': \(reason)")
            }
        }
    }

    private func enqueue(_ action: Action) {
        turn.hadValidOutput = true
        if action.touchesUI {
            turn.sawUIAction = true
            turn.uiActions.append(action)
        }
        if turn.firstActionMs == nil { turn.firstActionMs = Self.elapsedMilliseconds(since: turn.sentAt) }
        // The prompt asks for `confirm` right before anything outward-facing or destructive; when the
        // model left it out, ask the user anyway.
        if !turn.confirmCoversNext,
           let question = RiskGate.question(for: action, screen: screenForGate, openedApp: turn.openedApp) {
            executor.enqueue(.confirm(question))
        }
        switch action {
        case .confirm:
            turn.confirmCoversNext = true
        case let .open(target):
            turn.openedApp = target
            turn.confirmCoversNext = false
        default:
            if action.touchesUI { turn.confirmCoversNext = false }
        }
        executor.enqueue(action)
        setWorkingPhase(.acting)
    }

    private func handleResult(_ result: TurnResult) {
        guard outstandingTurns > 0 else { return }
        lastActivity = Date()
        if let tokens = result.conversationTokens, tokens > 0 { contextTokens = tokens }
        if ignoredTurns > 0 {
            // The result of a turn we interrupted.
            outstandingTurns -= 1
            ignoredTurns -= 1
            if ignoredTurns == 0, steerAwaitsInterruptedResult { sendPendingSteer() }
            return
        }
        if result.terminalReason == TurnResult.outputLimitReason {
            // The reply stopped at the output limit mid-line: running that line would run a cut-off command
            // (`click #1` of `click #12`, `type "hello wor`).
            let cutOff = parser.pending.trimmingCharacters(in: .whitespacesAndNewlines)
            parser.reset()
            if !cutOff.isEmpty {
                turn.invalid.append("your reply was cut off at the output limit, so its last line '\(cutOff)' was not run; keep replies short")
            }
        } else if result.isError {
            // The task ends: a half-received last line must not run.
            parser.reset()
        } else {
            process(parser.finish())
        }
        outstandingTurns -= 1
        let finished = turn
        let gen = generation

        // A CLI notice (e.g. "API Error: …") instead of any model output is a failure even if the
        // result isn't flagged as one.
        let onlyCLINotice = !(finished.syntheticText ?? "").isEmpty && !finished.hadValidOutput && finished.invalid.isEmpty
        if result.isError || onlyCLINotice {
            failTurn(result, syntheticText: finished.syntheticText)
            return
        }

        let metrics = TurnMetrics(firstTokenMs: finished.firstTokenMs, firstActionMs: finished.firstActionMs,
                                  turnMs: Self.elapsedMilliseconds(since: finished.sentAt),
                                  perceptionMs: finished.perceptionMs)
        lastMetrics = metrics
        ui.agentMetrics(metrics)

        Task { [weak self, executor] in
            await executor.drain()
            self?.turnDrained(finished, generation: gen)
        }
    }

    /// Every command of the finished turn ran: decide whether to finish, pause or continue.
    private func turnDrained(_ finished: TurnState, generation gen: Int) {
        guard gen == generation else { return }
        if finished.sawDone {
            finishTask()
            return
        }
        let onlyInvalid = !finished.invalid.isEmpty && !finished.hadValidOutput
        guard finished.sawUIAction || finished.sawLook || (onlyInvalid && formatRetries < 1) else {
            if onlyInvalid {
                // Name the line that failed: without it nobody can tell what the model got wrong.
                let problem = (finished.invalid.first ?? "").truncatedForDisplay(160)
                ui.agentSaid("I couldn't turn the model's reply into commands, so I stopped (\(problem)).")
            }
            // Only say/annotations/prose: the model answered.
            finishTask()
            return
        }
        let current = settings()
        guard stepCount < current.maxStepsPerTask else {
            ui.agentSaid("I paused after \(stepCount) steps. Say \"keep going\" to continue.")
            lastTaskHitStepLimit = true
            finishTask()
            return
        }
        stepCount += 1
        let outgoing: Outgoing
        if onlyInvalid {
            formatRetries += 1
            outgoing = .formatReminder(problems: finished.invalid)
        } else {
            formatRetries = 0 // Only consecutive unusable replies stop the task.
            outgoing = .continuation(extraFeedback: finished.invalid)
        }
        pendingBatch = finished.uiActions
        let settleMs = finished.sawUIAction ? max(0, current.settleDelayMs) : 0
        Task { [weak self] in
            if settleMs > 0 {
                // Let the UI catch up before looking; a stop or steer abandons this via the generation.
                try? await Task.sleep(for: .milliseconds(settleMs))
            }
            guard let self, gen == self.generation else { return }
            await self.observeAndSend(outgoing, wantScreenshot: finished.wantScreenshot, generation: gen)
        }
    }

    private func finishTask() {
        executor.isPaused = false
        phase = .idle
        ui.agentActivity(nil)
    }

    // MARK: Failures

    private func failTurn(_ result: TurnResult, syntheticText: String?) {
        let synthetic = syntheticText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // An API model (HTTPModelSession): its message names the provider and what to fix. Provider details
        // in it ("requested 140123 tokens", "authorization") must not turn it into a Claude Code sign-in error.
        if result.terminalReason == TurnResult.modelAPIErrorReason {
            let text = (result.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            endTaskWithError(text.isEmpty ? (synthetic.isEmpty ? "The model returned an error" : synthetic) : text)
            return
        }
        let lowered = synthetic.lowercased()
        let isAuth = result.looksLikeAuthError || lowered.contains("login") || lowered.contains("log in")
            || lowered.contains("auth")
        let message: String
        let apiKeyText = [result.text ?? "", synthetic].first { $0.localizedCaseInsensitiveContains("api key") }
        if isAuth, let apiKeyText, !apiKeyText.isEmpty {
            // An API model (MiniMax, …): its own message names the provider and where to fix the key.
            message = apiKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if isAuth {
            message = "Claude Code rejected its sign-in. Open Terminal, run claude, and sign in again."
        } else if let text = result.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            message = text
        } else if !synthetic.isEmpty {
            message = synthetic
        } else {
            message = "Claude returned an error"
        }
        endTaskWithError(message)
    }

    private func fail(with error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        endTaskWithError(message)
    }

    private func endTaskWithError(_ message: String) {
        generation += 1
        executor.cancelAll()
        executor.isPaused = false
        clearSteer()
        unsentTaskInstruction = nil
        taskAwaitsCLI = false
        phaseBeforeConfirm = nil
        ui.agentError(message)
        phase = .error(message)
        ui.agentActivity(nil)
    }

    private func sessionTerminated(_ stderrTail: String?) {
        resetConversation()
        launchSettings = nil
        guard phase.isBusy else { return }
        var message = "Claude Code stopped unexpectedly."
        if let tail = stderrTail?.trimmingCharacters(in: .whitespacesAndNewlines), !tail.isEmpty {
            message += " " + String(tail.suffix(400))
        }
        endTaskWithError(message)
    }

    // MARK: Helpers

    /// Forget the turn counters of the previous CLI process (after a restart or exit). Callers only
    /// do this while no task is mid-flight (it is ending, or a new one is starting).
    private func resetConversation() {
        conversationTurns = 0
        contextTokens = 0
        lastTaskHitStepLimit = false
        lastActivity = nil
        outstandingTurns = 0
        ignoredTurns = 0
    }

    /// Sets a working phase, or records it to restore after a confirmation. A pause stays until
    /// `userResumed()` (or a steer) moves on.
    private func setWorkingPhase(_ newPhase: AgentPhase) {
        switch phase {
        case .paused: break
        case .confirming: phaseBeforeConfirm = newPhase
        default: phase = newPhase
        }
    }

    static func sameLaunchSettings(_ a: AgentSettings, _ b: AgentSettings) -> Bool {
        a.model == b.model && a.effort == b.effort && a.customInstructions == b.customInstructions
            && a.claudePath == b.claudePath
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant?) -> Int? {
        start.map { milliseconds($0.duration(to: ContinuousClock.now)) }
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }
}
