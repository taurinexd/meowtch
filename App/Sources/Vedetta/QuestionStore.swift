import AppKit
import Combine
import Foundation
import VedettaKit

/// Live AskUserQuestion prompts shown in the notch. Like a plan approval,
/// the request BLOCKS the bridge: Vedetta holds the PermissionRequest hook
/// open, mirrors the question in the notch, and when the user answers there
/// it hands the answer back to Claude Code as DATA through the hook's
/// `decision.updatedInput.answers` — no terminal picker, no keystroke
/// injection, no focus. Claude Code then resolves the tool with those
/// answers exactly as if the native picker had been used. This is the same
/// channel the original uses (askUserQuestion routeNative).
@MainActor
final class QuestionStore: ObservableObject {
    static let shared = QuestionStore()

    /// The notch controller uses these to take the panel over when a question
    /// arrives and to let it collapse once every question is answered.
    var onArrival: (() -> Void)?
    var onResolve: (() -> Void)?

    struct Choice: Identifiable {
        let id = UUID()
        let label: String
        let detail: String?
    }

    struct Question: Identifiable {
        let id = UUID()
        let header: String?
        let prompt: String
        let multiSelect: Bool
        let choices: [Choice]
    }

    struct Live: Identifiable {
        let id: String        // one live prompt per session
        let sessionId: String
        let questions: [Question]
    }

    @Published private(set) var live: [Live] = [] {
        didSet { updateEnterMonitor() }
    }

    /// Called when the user picks an option in the card. The controller
    /// makes the notch panel key (without activating the app), so the Return
    /// that follows lands in the card and never in the terminal behind it.
    var onSelect: (() -> Void)?

    // MARK: - Enter-to-submit

    private var enterMonitor: Any?

    /// A LOCAL Return monitor, live only while a question is pending: Return
    /// pressed in the notch panel submits like clicking Invia, and the event
    /// is consumed. It used to be a global monitor, but a global monitor only
    /// observes: the same Return also reached the app in front, and when that
    /// was the session's terminal its native picker answered first with its
    /// own highlighted option, so the notch choice was dropped.
    private func updateEnterMonitor() {
        if live.isEmpty {
            if let monitor = enterMonitor { NSEvent.removeMonitor(monitor); enterMonitor = nil }
        } else if enterMonitor == nil {
            enterMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.keyCode == 36 || event.keyCode == 76,  // Return / keypad Enter
                      event.window is NotchPanel else { return event }
                let submitted = MainActor.assumeIsolated { () -> Bool in
                    let store = QuestionStore.shared
                    guard let ready = store.live.first(where: { store.canSubmit(sessionId: $0.sessionId) })
                    else { return false }
                    store.submit(sessionId: ready.sessionId)
                    return true
                }
                // Not ready yet: let the free-text field see it (it advances
                // a multi-question wizard).
                return submitted ? nil : event
            }
        }
    }

    /// Abandons the prompt: replies "allow" with empty answers, so Claude Code
    /// records "the user did not answer" and moves on.
    func skip(sessionId: String) {
        QuestionLog.note("skip", session: sessionId)
        resolve(sessionId: sessionId, answers: [:])
    }

    /// A suspended AskUserQuestion hook, keyed by session. It resumes with the
    /// answers record (question text → chosen label(s)) once the user answers
    /// from the notch, or nil when the question is abandoned — that nil lets
    /// the caller fall through to Claude Code's own picker. Holding this
    /// continuation is what keeps the bridge blocked meanwhile.
    private var continuations: [String: CheckedContinuation<[String: [String]]?, Never>] = [:]

    /// Which prompt a session's continuation belongs to, so a late
    /// cancellation of a superseded prompt never drops its successor.
    private var generations: [String: UUID] = [:]

    /// Presents the question in the notch and SUSPENDS until the user answers
    /// from there. Returns the answers record for `updatedInput.answers`
    /// (`{ question text: [chosen labels] }` — Claude Code joins the array
    /// comma-separated, so a single-select is just a one-element array), or
    /// nil if the question was abandoned before an answer.
    func awaitAnswer(sessionId: String, questions: [Question]) async -> [String: [String]]? {
        // A second prompt for the same session supersedes the first.
        if let previous = continuations.removeValue(forKey: sessionId) {
            QuestionLog.note("superseded", session: sessionId)
            previous.resume(returning: nil)
        }
        live.removeAll { $0.sessionId == sessionId }
        live.append(Live(id: sessionId, sessionId: sessionId, questions: questions))
        questionIndex[sessionId] = 0
        let generation = UUID()
        generations[sessionId] = generation
        QuestionLog.note("arrive", session: sessionId, "questions=\(questions.count)")
        onArrival?()
        // The hook can die while we wait (Claude Code killed the bridge):
        // the event server cancels this task, and the card goes with it,
        // so a click on Invia never answers into a closed connection.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                continuations[sessionId] = continuation
            }
        } onCancel: {
            Task { @MainActor in
                let store = QuestionStore.shared
                guard store.generations[sessionId] == generation else { return }
                store.dismiss(sessionId: sessionId, reason: "hook-closed")
            }
        }
    }

    /// Drops the session's card and unblocks its hook with nil. `reason`
    /// (the hook event that triggered it) goes to the question log.
    func dismiss(sessionId: String, reason: String) {
        // dismiss fires on every PostToolUse/Stop for ANY session, so only
        // signal a resolve when a question was actually live here — otherwise
        // routine background activity would keep collapsing the panel.
        let hadQuestion = live.contains { $0.sessionId == sessionId }
        if hadQuestion { QuestionLog.note("dismiss", session: sessionId, reason) }
        generations[sessionId] = nil
        live.removeAll { $0.sessionId == sessionId }
        selections[sessionId] = nil
        freeText[sessionId] = nil
        questionIndex[sessionId] = nil
        // Unblock a still-suspended hook (abandoned, e.g. the session ended):
        // resuming with nil lets the caller fall back to the native picker.
        continuations.removeValue(forKey: sessionId)?.resume(returning: nil)
        if hadQuestion { onResolve?() }
    }

    func first(for sessionId: String) -> Live? {
        live.first { $0.sessionId == sessionId }
    }

    // MARK: - Accumulated selections (multiSelect / multi-question)

    /// Chosen option indices, keyed by session then question index. A
    /// single-select question keeps one index; a multiSelect one keeps many.
    @Published private(set) var selections: [String: [Int: Set<Int>]] = [:]

    /// The question the wizard is showing, per session. Multi-question prompts
    /// are stepped through one at a time (like the original's WizardQuestionView
    /// and the terminal's tabbed picker), not stacked.
    @Published private(set) var questionIndex: [String: Int] = [:]

    func currentIndex(sessionId: String) -> Int {
        let count = first(for: sessionId)?.questions.count ?? 1
        return min(max(0, questionIndex[sessionId] ?? 0), max(0, count - 1))
    }

    func setCurrentIndex(sessionId: String, _ index: Int) {
        questionIndex[sessionId] = index
    }

    func isAnswered(sessionId: String, questionIndex index: Int) -> Bool {
        QuestionAnswer.isAnswered(
            selected: selections[sessionId]?[index] ?? [],
            freeText: freeText[sessionId]?[index]
        )
    }

    /// The user's own answer per question ("Type something" in the
    /// terminal picker), keyed by session then question index.
    @Published private(set) var freeText: [String: [Int: String]] = [:]

    func freeText(sessionId: String, questionIndex: Int) -> String {
        freeText[sessionId]?[questionIndex] ?? ""
    }

    /// Typing replaces a single-select choice, like picking "Type
    /// something" in the terminal; a multiSelect keeps its ticks.
    func setFreeText(sessionId: String, questionIndex: Int, multiSelect: Bool, _ text: String) {
        var forSession = freeText[sessionId] ?? [:]
        forSession[questionIndex] = text
        freeText[sessionId] = forSession
        if !multiSelect, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           selections[sessionId]?[questionIndex]?.isEmpty == false {
            selections[sessionId]?[questionIndex] = []
        }
    }

    /// Jumps to the next still-unanswered question after the current one
    /// (wrapping once), so answering a single-select advances the wizard.
    func advanceToNextUnanswered(sessionId: String) {
        guard let live = first(for: sessionId), live.questions.count > 1 else { return }
        let current = currentIndex(sessionId: sessionId)
        let order = (1...live.questions.count).map { (current + $0) % live.questions.count }
        if let next = order.first(where: { isAnswered(sessionId: sessionId, questionIndex: $0) == false }) {
            questionIndex[sessionId] = next
        }
    }

    func isSelected(sessionId: String, questionIndex: Int, optionIndex: Int) -> Bool {
        selections[sessionId]?[questionIndex]?.contains(optionIndex) ?? false
    }

    func toggle(sessionId: String, questionIndex: Int, optionIndex: Int, multiSelect: Bool) {
        var forSession = selections[sessionId] ?? [:]
        var chosen = forSession[questionIndex] ?? []
        if multiSelect {
            if chosen.contains(optionIndex) { chosen.remove(optionIndex) } else { chosen.insert(optionIndex) }
        } else {
            chosen = [optionIndex]  // single-select replaces, typed text too
            freeText[sessionId]?[questionIndex] = nil
        }
        forSession[questionIndex] = chosen
        selections[sessionId] = forSession
        QuestionLog.note("select", session: sessionId, "q=\(questionIndex) option=\(optionIndex)")
        onSelect?()
    }

    /// True once every question has an option chosen or a typed answer.
    func canSubmit(sessionId: String) -> Bool {
        guard let live = first(for: sessionId) else { return false }
        return live.questions.indices.allSatisfy { isAnswered(sessionId: sessionId, questionIndex: $0) }
    }

    /// A single-select single question answers immediately on click; the
    /// rest accumulate and answer on an explicit submit.
    func isImmediate(sessionId: String) -> Bool {
        guard let live = first(for: sessionId) else { return false }
        return live.questions.count == 1 && !(live.questions.first?.multiSelect ?? false)
    }

    /// Parses the AskUserQuestion tool input into the display model.
    static func parse(_ input: [String: Any]?) -> [Question]? {
        guard let raw = input?["questions"] as? [[String: Any]], !raw.isEmpty else { return nil }
        let questions = raw.compactMap { entry -> Question? in
            guard let prompt = entry["question"] as? String else { return nil }
            let choices = (entry["options"] as? [[String: Any]])?.compactMap { option -> Choice? in
                guard let label = option["label"] as? String else { return nil }
                return Choice(label: label, detail: option["description"] as? String)
            } ?? []
            return Question(
                header: entry["header"] as? String,
                prompt: prompt,
                multiSelect: entry["multiSelect"] as? Bool ?? false,
                choices: choices
            )
        }
        return questions.isEmpty ? nil : questions
    }

    /// Resolves the suspended hook with the chosen answers. The record is
    /// keyed by question TEXT (what Claude Code expects) with the chosen
    /// option LABELS as an array — Claude Code joins the array comma-
    /// separated, so a single-select is a one-element array.
    func submit(sessionId: String) {
        guard let live = first(for: sessionId), canSubmit(sessionId: sessionId) else {
            QuestionLog.note("submit-ignored", session: sessionId, "live=\(first(for: sessionId) != nil)")
            return
        }
        let chosen = selections[sessionId] ?? [:]
        let typed = freeText[sessionId] ?? [:]

        var answers: [String: [String]] = [:]
        for (index, question) in live.questions.enumerated() {
            answers[question.prompt] = QuestionAnswer.values(
                labels: question.choices.map(\.label),
                selected: chosen[index] ?? [],
                freeText: typed[index]
            )
        }
        resolve(sessionId: sessionId, answers: answers)
    }

    /// Hands the answers to the suspended hook and clears the card. The
    /// notch state resets to running as the reducer's PostToolUse would.
    private func resolve(sessionId: String, answers: [String: [String]]?) {
        let continuation = continuations.removeValue(forKey: sessionId)
        generations[sessionId] = nil
        QuestionLog.note(
            "resolve", session: sessionId,
            "answers=\(answers?.count ?? -1) hookWaiting=\(continuation != nil)"
        )
        live.removeAll { $0.sessionId == sessionId }
        selections[sessionId] = nil
        freeText[sessionId] = nil
        questionIndex[sessionId] = nil
        continuation?.resume(returning: answers)
        onResolve?()
    }
}
