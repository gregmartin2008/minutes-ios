import Foundation

// MARK: - Services the pipeline depends on

public struct SeparationResult: Equatable, Sendable {
    public var turns: [SpeakerTurn]
    /// One voice embedding per speaker label.
    public var voices: [String: [Float]]
    public init(turns: [SpeakerTurn], voices: [String: [Float]]) {
        self.turns = turns
        self.voices = voices
    }
}

public protocol SpeakerSeparating: Sendable {
    /// - Parameters:
    ///   - expectedSpeakers: How many people the person says spoke, if they said.
    ///   - exactly: True when that number is to be taken as given (the person looked at the result
    ///     and corrected it); false when it is a head count of the room, which is only an upper bound.
    func separate(
        audio: URL, expectedSpeakers: Int?, exactly: Bool, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> SeparationResult

    /// Groups voices that were analyzed while the meeting was recorded. `audio` is the whole
    /// recording, for the parts of grouping that look at the sound again.
    func separate(
        analysis: SeparationAnalysis, audio: URL, expectedSpeakers: Int?, exactly: Bool
    ) async throws -> SeparationResult
}

public protocol Transcribing: Sendable {
    func transcribe(audio: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> [Word]
}

public enum MailOutcome: Equatable, Sendable {
    case sent
    /// No mail account has been set up; nothing was sent.
    case notConfigured
}

public protocol MailSending: Sendable {
    func send(_ meeting: Meeting) async throws -> MailOutcome
}

public struct PipelineServices: Sendable {
    public var separator: SpeakerSeparating
    public var transcriber: Transcribing
    /// The language model, or the reason it cannot be used right now.
    public var notesModel: @Sendable () async -> Result<NotesModel, NotesModelError>
    public var mailer: MailSending
    public var thresholds: SpeakerMatcher.Thresholds
    public var notesOptions: NotesEngine.Options
    /// Names and terms to correct in transcripts, read when a meeting is assembled.
    public var vocabulary: @Sendable () -> Vocabulary
    /// Work done while the meeting was being recorded, by meeting id, if any.
    public var liveWork: @Sendable (String) -> LiveWork?
    /// Called as each stage begins, so the app can start loading what a later stage needs.
    public var stageWillStart: (@Sendable (Stage, String) async -> Void)?
    /// Called after each stage so the app can release the models that stage loaded.
    public var stageDidFinish: (@Sendable (Stage) async -> Void)?
    /// The voice profile of the person using the app, if the app can tell (the one heard in the
    /// most meetings). It is matched a little more readily, and never given a typed name.
    public var ownProfileID: @Sendable () -> String?
    /// A large model over the network to write the notes from the whole transcript, when the
    /// person has set one up. Nil means the on-device model; a failure falls back to it too.
    public var cloudNotes: @Sendable () -> CloudNotesWriting?
    /// What the person typed in Settings about themselves and their firm, told to the cloud
    /// writer with every meeting so it knows which side is which.
    public var aboutRecorder: @Sendable () -> String?

    public init(
        separator: SpeakerSeparating, transcriber: Transcribing,
        notesModel: @escaping @Sendable () async -> Result<NotesModel, NotesModelError>,
        mailer: MailSending, thresholds: SpeakerMatcher.Thresholds = SpeakerMatcher.Thresholds(),
        notesOptions: NotesEngine.Options = NotesEngine.Options(),
        vocabulary: @escaping @Sendable () -> Vocabulary = { Vocabulary() },
        liveWork: @escaping @Sendable (String) -> LiveWork? = { _ in nil },
        ownProfileID: @escaping @Sendable () -> String? = { nil },
        cloudNotes: @escaping @Sendable () -> CloudNotesWriting? = { nil },
        aboutRecorder: @escaping @Sendable () -> String? = { nil },
        stageWillStart: (@Sendable (Stage, String) async -> Void)? = nil,
        stageDidFinish: (@Sendable (Stage) async -> Void)? = nil
    ) {
        self.separator = separator
        self.transcriber = transcriber
        self.notesModel = notesModel
        self.mailer = mailer
        self.thresholds = thresholds
        self.notesOptions = notesOptions
        self.vocabulary = vocabulary
        self.liveWork = liveWork
        self.ownProfileID = ownProfileID
        self.cloudNotes = cloudNotes
        self.aboutRecorder = aboutRecorder
        self.stageWillStart = stageWillStart
        self.stageDidFinish = stageDidFinish
    }
}

public enum PipelineError: Error, Equatable, LocalizedError, Sendable {
    case audioMissing
    case noSpeech
    /// Not a failure: the work can't continue until something changes, described for the person.
    case mustWait(String)

    public var errorDescription: String? {
        switch self {
        case .audioMissing: return "The audio for this meeting is no longer on this iPhone."
        case .noSpeech: return "No speech was detected in this recording."
        case .mustWait(let why): return why
        }
    }
}

// MARK: - Pipeline

/// Turns a finished recording into emailed notes, one stage at a time. Every stage saves its
/// result before the next begins, so the work can stop at any point (the app is closed, the
/// phone restarts, the network drops) and pick up from the same stage later.
public final class MeetingPipeline: @unchecked Sendable {
    public let store: MeetingStore
    public let services: PipelineServices
    private let log: Log

    public init(store: MeetingStore, services: PipelineServices, log: Log = .shared) {
        self.store = store
        self.services = services
        self.log = log
    }

    /// Share of the total work each stage represents, for one overall progress figure.
    static let weights: [(Stage, Double)] = [
        (.separateSpeakers, 0.30), (.transcribe, 0.25), (.assemble, 0.02), (.writeNotes, 0.38), (.email, 0.05),
    ]

    public static func overallProgress(stage: Stage, fraction: Double) -> Double {
        var done = 0.0
        for (s, w) in weights {
            if s == stage { return min(1, done + w * max(0, min(1, fraction))) }
            done += w
        }
        return 1
    }

    /// Runs every remaining stage. Returns the meeting in its final state for this run:
    /// `.done`, `.waiting` (will resume by itself), or `.failed` (needs the person).
    @discardableResult
    /// Runs the meeting from the stage it is at. The meeting comes in and goes out without its
    /// timed words: they are read from the store for the run and saved back by it.
    public func run(
        _ input: Meeting, update: @escaping @Sendable (Meeting, Double) -> Void
    ) async -> Meeting {
        var prepared = input
        if prepared.words == nil { prepared.words = store.loadWords(id: input.id) }
        var out = await runWithWords(prepared) { meeting, fraction in
            var light = meeting
            light.words = nil
            update(light, fraction)
        }
        out.words = nil
        return out
    }

    private func runWithWords(
        _ input: Meeting, update: @escaping @Sendable (Meeting, Double) -> Void
    ) async -> Meeting {
        var m = input
        m.status = .processing
        m.error = nil
        m.waitingReason = nil
        persist(m)
        update(m, Self.overallProgress(stage: m.stage, fraction: 0))

        while m.stage != .finished {
            if Task.isCancelled {
                m.status = .waiting
                m.waitingReason = "Paused. Minutes continues when it is opened again."
                persist(m)
                update(m, Self.overallProgress(stage: m.stage, fraction: 0))
                return m
            }
            let stage = m.stage
            let started = Date()
            log.info("meeting \(m.id): starting \(stage.rawValue)")
            await services.stageWillStart?(stage, m.id)
            do {
                let snapshot = m
                let report: @Sendable (Double) -> Void = { fraction in
                    update(snapshot, Self.overallProgress(stage: stage, fraction: fraction))
                }
                try await perform(stage, on: &m, progress: report)
                m.timings[stage.rawValue] = Date().timeIntervalSince(started)
                m.stage = stage.next
                persist(m)
                log.info(String(format: "meeting %@: finished %@ in %.1fs", m.id, stage.rawValue, Date().timeIntervalSince(started)))
                update(m, Self.overallProgress(stage: m.stage, fraction: 0))
                await services.stageDidFinish?(stage)
            } catch let wait as PipelineError where wait.isWait {
                m.status = .waiting
                m.waitingReason = wait.errorDescription
                persist(m)
                log.warn("meeting \(m.id): waiting at \(stage.rawValue): \(wait.errorDescription ?? "")")
                update(m, Self.overallProgress(stage: stage, fraction: 0))
                await services.stageDidFinish?(stage)
                return m
            } catch is CancellationError {
                m.status = .waiting
                m.waitingReason = "Paused. Minutes continues when it is opened again."
                persist(m)
                update(m, Self.overallProgress(stage: stage, fraction: 0))
                await services.stageDidFinish?(stage)
                return m
            } catch {
                m.status = .failed
                m.error = Self.describe(error)
                persist(m)
                log.error("meeting \(m.id): \(stage.rawValue) failed: \(m.error ?? "")")
                update(m, Self.overallProgress(stage: stage, fraction: 0))
                await services.stageDidFinish?(stage)
                return m
            }
        }

        m.status = .done
        m.error = nil
        m.waitingReason = nil
        persist(m)
        update(m, 1)
        return m
    }

    // MARK: Stages

    private func perform(_ stage: Stage, on m: inout Meeting, progress: @escaping @Sendable (Double) -> Void) async throws {
        switch stage {
        case .separateSpeakers:
            let audio = try audioURL(for: m)
            do {
                let result: SeparationResult
                if let analysis = services.liveWork(m.id)?.separation {
                    log.info("meeting \(m.id): grouping voices analyzed during the recording")
                    result = try await services.separator.separate(
                        analysis: analysis, audio: audio, expectedSpeakers: m.expectedSpeakers,
                        exactly: m.expectedSpeakersIsExact == true)
                } else {
                    result = try await services.separator.separate(
                        audio: audio, expectedSpeakers: m.expectedSpeakers,
                        exactly: m.expectedSpeakersIsExact == true, progress: progress)
                }
                m.turns = result.turns
                m.voiceEmbeddings = result.voices.mapValues { SpeakerMatcher.normalized($0) }
            } catch let e as PipelineError where e == .noSpeech {
                // Let transcription have the final say on whether anything was said.
                m.turns = []
                m.voiceEmbeddings = [:]
            }

        case .transcribe:
            // Already transcribed (the speakers are being separated again): keep the words.
            if let existing = m.words, !existing.isEmpty { break }
            if let live = services.liveWork(m.id), !live.words.isEmpty {
                log.info("meeting \(m.id): using the \(live.words.count) words transcribed during the recording")
                m.words = live.words
                if m.duration < 1, let last = live.words.last { m.duration = last.end }
                break
            }
            let audio = try audioURL(for: m)
            let words = try await services.transcriber.transcribe(audio: audio, progress: progress)
            guard !words.isEmpty else { throw PipelineError.noSpeech }
            m.words = words
            if m.duration < 1, let last = words.last { m.duration = last.end }

        case .assemble:
            var utterances = TranscriptAssembler.assemble(words: m.words ?? [], turns: m.turns ?? [])
            guard !utterances.isEmpty else { throw PipelineError.noSpeech }
            let corrector = VocabularyCorrector(services.vocabulary())
            for i in utterances.indices { utterances[i].text = corrector.correct(utterances[i].text) }
            m.utterances = utterances
            applyVoiceMatches(to: &m)
            applyTypedNames(to: &m)
            logSpeakerLevels(m, audio: try? audioURL(for: m))

        case .writeNotes:
            // A large model over the network, when set up, writes from the whole transcript at
            // once; the on-device path below is the fallback (offline, quota, a bad key).
            if let cloud = services.cloudNotes() {
                let started = Date()
                do {
                    let own = services.ownProfileID().flatMap { id in store.loadProfiles().first { $0.id == id }?.name }
                    var notes = try await cloud.write(
                        transcript: Render.cloudTranscript(m), title: m.titleIsAuto ? nil : m.title,
                        spellings: services.vocabulary().spellings,
                        brief: NotesBrief(recorder: own, about: services.aboutRecorder(), people: m.people(excluding: own), everyVoiceKnown: m.everyVoiceRecognized))
                    notes.writer = notes.writer ?? cloud.name
                    let writer = notes.writer ?? cloud.name
                    m.notes = notes
                    m.takeNameHints()
                    m.notesError = nil
                    m.notesCheckpoint = nil
                    m.notesPending = nil
                    m.notesRetries = nil
                    m.cloudPending = nil
                    m.remarks.removeAll(where: Self.isCloudFallbackRemark)
                    if m.titleIsAuto, !notes.title.isEmpty {
                        m.title = notes.title
                        m.titleIsAuto = false
                    }
                    log.info(String(format: "meeting %@: notes written by %@ in %.1fs (%d parts, %d next steps)",
                                    m.id, writer, Date().timeIntervalSince(started), notes.details?.count ?? 0, notes.actionItems.count))
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    let transient = (error as? CloudNotesError)?.isTransient ?? false
                    // Nothing was drafted on the phone during the meeting (it is not, when the
                    // large model writes the notes): rather than run the small model over the
                    // whole meeting now, send the transcript and let the notes follow.
                    let drafted = !(services.liveWork(m.id)?.noteSections.isEmpty ?? true) || m.notesCheckpoint != nil
                    // Once the later tries are used up, the phone writes them after all.
                    let follow = transient && !drafted && m.notes == nil && (m.cloudRetries ?? 0) < Self.cloudRetryLimit
                    log.warn("meeting \(m.id): \(cloud.name) could not write the notes (\(error.localizedDescription)); \(follow ? "sending the transcript, the notes follow" : "using the on-device model")\(transient ? "; will try again later" : "")")
                    // Writing the notes again says this once, with the latest reason.
                    m.remarks.removeAll(where: Self.isCloudFallbackRemark)
                    m.cloudPending = transient ? true : nil
                    if follow {
                        m.notesError = "\(cloud.name) could not write the notes yet (\(Self.describe(error))). Minutes keeps trying and sends them in a second email."
                        m.notesPending = true
                        break
                    }
                    m.remarks.append(Self.cloudFallbackRemark(cloud.name, error: error, willRetry: transient))
                }
            }
            // Sections extracted during the recording cover the meeting up to their last `end`;
            // only what came after is extracted now.
            var lines = Render.modelLines(m)
            var starts = (m.utterances ?? []).map { $0.start }
            var leading: [NotesFragment] = []
            var liveOverview: NotesOverview?
            var coveredThrough: Double?
            if let live = services.liveWork(m.id), !live.noteSections.isEmpty, let last = live.noteSections.last {
                coveredThrough = last.end
                let snapshot = m
                leading = LiveWork.resolveNames(in: live.noteSections, finalTurns: m.turns ?? []) { snapshot.displayName(for: $0) }
                if let o = live.overview {
                    liveOverview = LiveWork.resolveNames(in: o, sections: live.noteSections, finalTurns: m.turns ?? []) { snapshot.displayName(for: $0) }
                }
                // A term added to the vocabulary during the meeting reaches the sections drafted before it.
                let corrector = VocabularyCorrector(services.vocabulary())
                leading = leading.map { $0.corrected(by: corrector) }
                // Paragraph boundaries differ between the live and the final assembly, so a
                // paragraph straddling the seam is taken whole rather than lost.
                let rest = (m.utterances ?? []).filter { $0.end > last.end }
                lines = rest.map { "\(m.displayName(for: $0.speaker)): \($0.text)" }
                starts = rest.map { $0.start }
                log.info("meeting \(m.id): \(leading.count) note sections from the recording, \(lines.count) lines left to extract")
            }
            switch await services.notesModel() {
            case .failure(let reason):
                m.notes = nil
                m.notesError = Self.describe(reason)
                m.notesCheckpoint = nil
            case .success(let model):
                // Each finished section is saved as it completes, so an interruption costs one section at most.
                let saved = CheckpointBox(m.notesCheckpoint)
                let snapshot = m
                let store = self.store
                do {
                    let engine = NotesEngine(options: services.notesOptions)
                    let notes = try await engine.write(
                        lines: lines, titleHint: m.titleIsAuto ? nil : m.title, model: model,
                        spellings: services.vocabulary().spellings,
                        leading: leading,
                        starts: starts,
                        fallbackOverview: liveOverview,
                        resume: m.notesCheckpoint,
                        checkpoint: { checkpoint in
                            saved.set(checkpoint)
                            var copy = snapshot
                            copy.notesCheckpoint = checkpoint
                            try? store.save(copy)
                        },
                        progress: progress)
                    // When the pass was cut short, say how much of the end of the meeting is
                    // missing in minutes rather than in "parts": the parts are small.
                    var finished = notes
                    if finished.throttled == true, finished.skippedSections > 0,
                       finished.skippedSections == finished.totalSections - leading.count, let through = coveredThrough {
                        finished.missingTailSeconds = max(0, m.duration - through)
                    }
                    m.notes = finished
                    m.notesError = nil
                    m.notesCheckpoint = nil
                    m.notesPending = nil
                    m.notesRetries = nil
                    if m.titleIsAuto, !notes.title.isEmpty {
                        m.title = notes.title
                        m.titleIsAuto = false
                    }
                } catch let e as NotesModelError where e == .rateLimited {
                    // iOS kept the language model from running (it does this to apps in the background)
                    // for as long as we were willing to wait. Don't hold the email: send the transcript
                    // now, keep the sections already done, and finish the notes when the app is next open.
                    m.notesCheckpoint = saved.value
                    m.notes = nil
                    m.notesError = Self.notesDelayedMessage
                    m.notesPending = true
                } catch is CancellationError {
                    m.notesCheckpoint = saved.value
                    throw CancellationError()
                } catch {
                    m.notes = nil
                    m.notesError = Self.describe(error)
                    m.notesCheckpoint = nil
                }
            }

        case .email:
            // The transcript already went out and the notes still aren't written: nothing new to send.
            if m.notesPending == true, m.notes == nil, m.emailCount > 0 { break }
            do {
                switch try await services.mailer.send(m) {
                case .sent:
                    m.emailedAt = Date()
                    m.emailCount += 1
                case .notConfigured:
                    break
                }
            } catch let e as SMTPError where e.isTemporary {
                throw PipelineError.mustWait(
                    "The email couldn't be sent yet (\(e.errorDescription ?? "no connection")). Minutes sends it when the connection is back.")
            }

        case .finished:
            break
        }
    }

    public static let notesDelayedMessage =
        "iOS limited the language model, so the transcript was sent without notes. Minutes writes the notes and emails them the next time it is open."

    private func audioURL(for m: Meeting) throws -> URL {
        guard store.hasAudio(id: m.id) else { throw PipelineError.audioMissing }
        return store.audioURL(for: m.id)
    }

    /// Names the voices this app has heard before, without overriding names the person typed.
    /// A match that is close but not confident is kept as a suggestion for the person to confirm.
    private func applyVoiceMatches(to m: inout Meeting) {
        guard let voices = m.voiceEmbeddings, !voices.isEmpty else { return }
        let present = Set(m.speakerLabels)
        let candidates = voices.filter { present.contains($0.key) && m.speakerNames[$0.key] == nil }
        let thresholds = services.thresholds
        let own = services.ownProfileID()
        var profiles = store.loadProfiles()
        let matches = SpeakerMatcher.match(voices: candidates, profiles: profiles, thresholds: thresholds)
        var suggestions = m.suggestedNames ?? [:]
        var learned = m.learnedProfiles ?? []
        for (label, match) in matches.sorted(by: { $0.key < $1.key }) {
            m.matchScores[label] = match.score
            // The person's own voice has the best-trained profile; it may be taken a little sooner.
            let ownAndClose = match.profileID == own && match.score >= thresholds.accept - 0.08
            let apply = match.confident || ownAndClose
            log.info(String(
                format: "meeting %@: %@ sounds like %@ (%.2f) — %@", m.id, Meeting.genericName(for: label, among: m.speakerLabels),
                match.name, match.score, apply ? "named" : "suggested only" + (match.rival.map { ", too close to \($0)" } ?? "")))
            if apply {
                m.speakerNames[label] = match.name
                m.speakerProfiles[label] = match.profileID
                if !m.autoNamed.contains(label) { m.autoNamed.append(label) }
                suggestions.removeValue(forKey: label)
                // A sure match teaches the profile how the person sounded today.
                if match.confident, match.score >= thresholds.learn, !learned.contains(match.profileID),
                   let voice = candidates[label], let i = profiles.firstIndex(where: { $0.id == match.profileID }) {
                    profiles[i] = SpeakerMatcher.update(profiles[i], with: voice)
                    learned.append(match.profileID)
                }
            } else {
                suggestions[label] = match.name
            }
        }
        if learned != (m.learnedProfiles ?? []) {
            try? store.saveProfiles(profiles)
            m.learnedProfiles = learned
            log.info("meeting \(m.id): \(learned.count) voice profile(s) updated from sure matches")
        }
        m.autoNamed.sort()
        m.suggestedNames = suggestions.isEmpty ? nil : suggestions
    }

    /// Gives the names typed before the meeting ("With: Dana, Lee") to the voices still unnamed,
    /// in order of first speaking, when the counts line up. The person's own voice, if
    /// recognized, is left out of the count. Otherwise the names are left for the person to place.
    private func applyTypedNames(to m: inout Meeting) {
        // Separating the voices again starts this over; an earlier run's remark no longer applies.
        m.remarks.removeAll(where: Self.isTypedNamesRemark)
        let own = services.ownProfileID()
        // A typed name that a voice already carries (the person's own, usually, or someone
        // recognized by voice) is not looking for another voice.
        var taken = Array(m.speakerNames.values)
        if let own, let ownName = store.loadProfiles().first(where: { $0.id == own })?.name { taken.append(ownName) }
        var given = (m.attendees ?? []).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // Nothing typed and no calendar: a meeting named "Firm - First Last" says who the other person is.
        if given.isEmpty, let fromTitle = Meeting.personFromTitle(m.title) { given = [fromTitle.name] }
        var typed = given.filter { name in !taken.contains { Person.sameName($0, name) } }
        guard !typed.isEmpty else { return }
        var named: [String] = m.typedNamed ?? []
        // A voice that sounds like someone who was invited is that person: the resemblance and
        // the invitation are two separate reasons. The name is spelled as it was typed.
        for label in m.speakerLabels where m.speakerNames[label] == nil {
            guard let sounds = m.suggestedNames?[label],
                  let i = typed.firstIndex(where: { Person.sameOrNearlySame($0, sounds) }) else { continue }
            let name = typed.remove(at: i)
            m.speakerNames[label] = name
            m.suggestedNames?.removeValue(forKey: label)
            named.append(label)
            log.info("meeting \(m.id): \(Meeting.genericName(for: label, among: m.speakerLabels)) sounds like \(sounds), who was invited; named \(name)")
        }
        if m.suggestedNames?.isEmpty == true { m.suggestedNames = nil }
        m.typedNamed = named.isEmpty ? m.typedNamed : named.sorted()
        guard !typed.isEmpty else { return }
        // A voice heard for a few seconds (someone walking past, talk after the call ended) is
        // not one of the people the names are for.
        let stats = TranscriptAssembler.stats(m.utterances ?? [])
        let total = stats.values.reduce(0) { $0 + $1.seconds }
        let unnamed = m.speakerLabels.filter { label in
            guard m.speakerNames[label] == nil else { return false }
            let seconds = stats[label]?.seconds ?? 0
            return seconds >= 20 || seconds >= 0.03 * total
        }
        // Every voice already has a name: a leftover invitee did not speak (or did not join).
        guard !unnamed.isEmpty else {
            log.info("meeting \(m.id): every voice is named; \(typed.joined(separator: ", ")) not heard")
            return
        }
        // More names than voices: someone invited did not speak. A person whose voice is well known
        // from earlier meetings would have been recognized, so the voice left over is not theirs.
        if typed.count > unnamed.count {
            let heard = Set(m.speakerProfiles.values)
            let absent = store.loadProfiles().filter { $0.samples >= 3 && !heard.contains($0.id) }
            let before = typed
            typed.removeAll { name in absent.contains { Person.sameName($0.name, name) } }
            let dropped = before.filter { !typed.contains($0) }
            if !dropped.isEmpty {
                log.info("meeting \(m.id): \(dropped.joined(separator: ", ")) would have been recognized by voice and was not heard")
            }
            guard !typed.isEmpty else { return }
        }
        let ownRecognized = m.speakerProfiles.values.contains { $0 == own }
        // Without the person's own voice recognized, one more voice than names is expected: theirs.
        var spare = ownRecognized ? 0 : 1
        // A voice profile heard in several meetings would have recognized its owner: when the
        // voices and the names line up one for one, the owner simply said little or nothing.
        let ownIsWellKnown = own.flatMap { id in store.loadProfiles().first { $0.id == id } }.map { $0.samples >= 3 } ?? false
        if spare == 1, ownIsWellKnown, unnamed.count == typed.count { spare = 0 }
        guard unnamed.count == typed.count + spare else {
            log.info("meeting \(m.id): \(typed.count) typed names not applied to \(unnamed.count) unnamed voices")
            m.remarks.append("The names typed for this meeting (\(typed.joined(separator: ", "))) were not applied: \(unnamed.count) voices were not recognized for \(typed.count) names. Name them in the Speakers tab.")
            return
        }
        var candidates = unnamed
        if spare == 1 {
            // The person's own voice is the one that talks the most, in a meeting they recorded.
            if let mine = candidates.max(by: { (stats[$0]?.seconds ?? 0) < (stats[$1]?.seconds ?? 0) }) {
                candidates.removeAll { $0 == mine }
            }
        }
        for (label, name) in zip(candidates, typed) {
            m.speakerNames[label] = name
            named.append(label)
            log.info("meeting \(m.id): \(Meeting.genericName(for: label, among: m.speakerLabels)) named \(name) from the typed names")
        }
        m.typedNamed = named.sorted()
    }

    /// How loud each voice was and how loud the room was, for judging a rough transcript. The
    /// recording is read a few seconds at a time; the levels of a two-hour meeting are 72,000 numbers.
    private func logSpeakerLevels(_ m: Meeting, audio: URL?) {
        guard let audio, let frameRMS = try? WAVWriter.levels(url: audio, perSecond: 10), !frameRMS.isEmpty else { return }
        func dB(_ x: Float) -> String { x > 0 ? String(format: "%.0f dBFS", 20 * log10(x)) : "silent" }
        let sorted = frameRMS.sorted()
        let floor = sorted[sorted.count / 10]
        var parts: [String] = []
        for label in m.speakerLabels {
            var sum: Float = 0, n = 0
            for t in (m.turns ?? []) where t.speaker == label {
                let a = max(0, Int(t.start * 10)), b = min(frameRMS.count, Int(t.end * 10))
                if b > a { for k in a..<b { sum += frameRMS[k]; n += 1 } }
            }
            if n > 0 { parts.append("\(m.displayName(for: label)) \(dB(sum / Float(n)))") }
        }
        log.info("meeting \(m.id): voice levels \(parts.joined(separator: ", ")); room floor \(dB(floor))")
    }

    private func persist(_ m: Meeting) {
        do { try store.save(m) } catch { log.error("could not save meeting \(m.id): \(error)") }
    }

    /// The line the notes carry when the large model could not write them.
    /// How many later tries the large model gets at a meeting's notes before the phone writes them.
    public static let cloudRetryLimit = 8

    public static func cloudFallbackRemark(_ name: String, error: Error, willRetry: Bool) -> String {
        return "\(name) could not write these notes (\(describe(error))); they were written on the iPhone instead."
            + (willRetry ? " Minutes tries \(name) again for a while and sends its notes if it gets through." : "")
    }

    /// Whether a remark is the one `applyTypedNames` leaves when the typed names could not be
    /// placed; it is dropped once the person names a voice themselves.
    public static func isTypedNamesRemark(_ remark: String) -> Bool {
        remark.hasPrefix("The names typed for this meeting (")
    }

    /// Whether a remark is the one `cloudFallbackRemark` wrote.
    public static func isCloudFallbackRemark(_ remark: String) -> Bool {
        remark.contains(" could not write these notes (")
    }

    public static func describe(_ error: Error) -> String {
        if let e = error as? NotesModelError {
            switch e {
            case .contextExceeded: return "The transcript didn't fit in the language model."
            case .rateLimited: return "iOS is limiting the language model right now."
            case .unavailable(let why): return why
            case .refused(let why): return "The language model declined this content. \(why)"
            case .other(let why): return why
            }
        }
        if let e = error as? LocalizedError, let d = e.errorDescription { return d }
        return String(describing: error)
    }
}

/// Holds the latest notes checkpoint reported from the engine's callback.
final class CheckpointBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: NotesCheckpoint?

    init(_ initial: NotesCheckpoint?) { stored = initial }

    func set(_ checkpoint: NotesCheckpoint) {
        lock.lock()
        stored = checkpoint
        lock.unlock()
    }

    var value: NotesCheckpoint? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

extension PipelineError {
    var isWait: Bool {
        if case .mustWait = self { return true }
        return false
    }
}

public extension Meeting {
    /// True when two or more voices spoke and each was recognized by voice from earlier meetings.
    /// A voice heard for a few seconds (someone walking past) does not count either way.
    var everyVoiceRecognized: Bool {
        let stats = TranscriptAssembler.stats(utterances ?? [])
        let total = stats.values.reduce(0) { $0 + $1.seconds }
        let voices = speakerLabels.filter { label in
            let seconds = stats[label]?.seconds ?? 0
            return seconds >= 20 || seconds >= 0.03 * total
        }
        return voices.count >= 2 && voices.allSatisfy { speakerProfiles[$0] != nil }
    }
}
