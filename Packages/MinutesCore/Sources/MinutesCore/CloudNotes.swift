import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Writes the notes from the whole transcript at once with a large model reached over the
/// network: Google's Gemini, with the person's own API key. Used when a key is saved; the
/// on-device model remains the fallback. Only the transcript text is sent, never the audio.
public protocol CloudNotesWriting: Sendable {
    /// A short name for the foot of the notes: "Gemini 3.5 Flash Lite".
    var name: String { get }
    func write(transcript: String, title: String?, spellings: [String], brief: NotesBrief) async throws -> MeetingNotes
}

extension CloudNotesWriting {
    public func write(transcript: String, title: String?, spellings: [String]) async throws -> MeetingNotes {
        try await write(transcript: transcript, title: title, spellings: spellings, brief: NotesBrief())
    }
}

/// What the writer is told about the meeting beyond the transcript, so it knows which side is
/// which: who recorded it, who they are, and who was invited. Participants are described by
/// name and firm or email domain, never by full address.
public struct NotesBrief: Equatable, Sendable {
    /// The person recording, as named in the transcript: "Greg Martin".
    public var recorder: String?
    /// The line typed in Settings about the person and their firm, sent with every meeting:
    /// "Dana Lee is a partner at Larkfield Capital (larkfield.example), a private equity firm that buys
    /// founder-led companies."
    public var about: String?
    /// The people invited or met, with company or email where known.
    public var people: [Person]

    /// True when every voice in the meeting was recognized from earlier meetings.
    public var everyVoiceKnown: Bool

    public init(recorder: String? = nil, about: String? = nil, people: [Person] = [], everyVoiceKnown: Bool = false) {
        self.recorder = recorder
        self.about = about
        self.people = people
        self.everyVoiceKnown = everyVoiceKnown
    }

    /// True when every invited person's address is at the recorder's own firm: the invitations
    /// share one domain, and the line about the recorder names that domain or the firm it stands
    /// for ("larkfield.example", or "Larkfield Capital" for larkfieldcap.example).
    public var isInternal: Bool {
        // No invitation to go by (an unscheduled debrief): a meeting where every voice is one the
        // app already knows is the firm's own people talking among themselves.
        if everyVoiceKnown, !people.contains(where: { !($0.email ?? "").isEmpty || !($0.company ?? "").isEmpty }) { return true }
        let domains = Set(people.compactMap { p -> String? in
            guard let email = p.email, let at = email.lastIndex(of: "@") else { return nil }
            return email[email.index(after: at)...].lowercased()
        })
        guard domains.count == 1, let domain = domains.first, let about, !about.isEmpty else { return false }
        let label = domain.split(separator: ".").first.map(String.init) ?? domain
        let squeezed = about.lowercased().filter(\.isLetter)
        // "meridyancap" stands for a firm its people call Meridyan: the ending is dropped too.
        var short = label.filter(\.isLetter)
        for ending in ["capital", "cap", "partners", "group", "advisors", "llc", "inc"] where short.hasSuffix(ending) && short.count - ending.count >= 5 {
            short.removeLast(ending.count)
            break
        }
        guard about.lowercased().contains(domain) || (label.count >= 5 && squeezed.contains(label.filter(\.isLetter)))
            || (short.count >= 5 && squeezed.contains(short)) else {
            Log.shared.info("notes: everyone invited is at \(domain), but the line about you in Settings does not name that firm, so the meeting is not treated as internal")
            return false
        }
        // Someone known by name and company but with no address (a voice the app recognized) is an
        // outsider unless the company is the firm itself or the name is one of the invited addresses.
        let addresses = people.compactMap(\.email)
        return !people.contains { p in
            guard (p.email ?? "").isEmpty, let company = p.company, !company.isEmpty else { return false }
            let firm = company.lowercased().filter(\.isLetter)
            if firm.count >= 5, squeezed.contains(firm) || firm.contains(label.filter(\.isLetter)) { return false }
            return !addresses.contains { Person.name(p.name, fits: $0) }
        }
    }

    /// "Jordan Carver (meridyancap.example), Steve (veltrona.example), Lee Park" — one entry per person,
    /// with the company when known, else the domain of their address.
    public var peopleLine: String {
        people.compactMap { p -> String? in
            let name = p.name.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains("@") else { return nil }
            if let company = p.company, !company.isEmpty { return "\(name) (\(company))" }
            if let email = p.email, let at = email.firstIndex(of: "@") {
                let domain = email[email.index(after: at)...].lowercased()
                if !domain.isEmpty, !Self.personalDomains.contains(String(domain)) { return "\(name) (\(domain))" }
            }
            return name
        }.joined(separator: ", ")
    }

    static let personalDomains: Set<String> = [
        "gmail.com", "yahoo.com", "hotmail.com", "outlook.com", "icloud.com", "me.com", "aol.com", "live.com", "msn.com",
    ]
}

public struct CloudNotesError: LocalizedError, Equatable {
    public var status: Int
    public var message: String
    public init(status: Int, message: String) {
        self.status = status
        self.message = message
    }
    /// Overloaded, rate-limited or unreachable: worth trying again later. A bad key or a
    /// declined transcript is not.
    public var isTransient: Bool { status == 503 || status == 429 || status == 500 || status == 502 || status == 504 || (status == 0 && message.hasPrefix("No connection")) }
    public var errorDescription: String? {
        switch status {
        case 400 where message.lowercased().contains("api key"), 401, 403:
            return "Gemini did not accept the API key. Check it in Settings."
        case 429: return "Gemini's free allowance for the moment is used up: \(message)"
        case 503: return "Gemini is overloaded right now (\(message)). Try again in a minute."
        case 404: return message
        case 0: return message
        default: return "Gemini answered \(status): \(message)"
        }
    }
}

public struct GeminiNotesWriter: CloudNotesWriting {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)

    public var apiKey: String
    public var model: String
    public var base = URL(string: "https://generativelanguage.googleapis.com")!
    public var transport: Transport
    /// Waits before trying again when the service is overloaded (503) or rate-limited (429).
    public var retryWaits: [Double] = [5, 15, 30]
    public static let defaultModel = "gemini-3.5-flash-lite"
    /// The larger model, which writes better notes on long meetings and is more often busy. It
    /// is tried once before `model` when the model was left at its default.
    public static let largerModel = "gemini-3.8-flash"
    /// A model to try once, briefly, before `model`; nil for `model` alone.
    public var first: String?
    public var firstTimeout: TimeInterval = 45
    /// How long to wait before the larger model's second try.
    public var firstRetryWait: TimeInterval = 4

    public var name: String { Self.displayName(model) }

    /// "gemini-3.5-flash-lite" as "Gemini 3.5 Flash Lite".
    public static func displayName(_ model: String) -> String {
        var parts = model.split(separator: "-").map(String.init)
        if parts.first == "gemini" { parts[0] = "Gemini" }
        return parts.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// `model` empty or the default: the larger model first, the default as the fallback. Any
    /// other model the person typed is used alone.
    public init(apiKey: String, model: String = GeminiNotesWriter.defaultModel, transport: Transport? = nil) {
        self.apiKey = apiKey
        self.model = model.isEmpty ? Self.defaultModel : model
        self.first = self.model == Self.defaultModel ? Self.largerModel : nil
        self.transport = transport ?? { request in
            try await withCheckedThrowingContinuation { continuation in
                URLSession.shared.dataTask(with: request) { data, response, error in
                    if let error { continuation.resume(throwing: error); return }
                    continuation.resume(returning: (data ?? Data(), (response as? HTTPURLResponse)?.statusCode ?? 0))
                }.resume()
            }
        }
    }

    /// Checks the key by listing the models it can use, and returns the names of those that can
    /// write notes ("gemini-3.8-flash", …), newest first as Google lists them. Throws if the key is
    /// refused. This call is not subject to the overload a busy model answers with.
    public func availableModels() async throws -> [String] {
        guard let url = URL(string: "/v1beta/models?pageSize=100", relativeTo: base)?.absoluteURL else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        let (data, status): (Data, Int)
        do {
            (data, status) = try await transport(request)
        } catch {
            throw CloudNotesError(status: 0, message: "No connection to Gemini: \(error.localizedDescription)")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else {
            let message = ((json["error"] as? [String: Any])?["message"] as? String) ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw CloudNotesError(status: status, message: message)
        }
        let models = json["models"] as? [[String: Any]] ?? []
        return models.compactMap { m -> String? in
            guard let name = m["name"] as? String else { return nil }
            let methods = m["supportedGenerationMethods"] as? [String] ?? []
            guard methods.contains("generateContent") else { return nil }
            let short = name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name
            return short.hasPrefix("gemini") ? short : nil
        }
    }

    /// Checks the key and that the chosen model is among those it can use. Returns a sentence for
    /// the settings screen.
    public func check() async throws -> String {
        let models = try await availableModels()
        let flash = models.filter { $0.contains("flash") }
        if models.contains(model) {
            if let first, models.contains(first) {
                return "Key accepted. The next meeting's notes come from \(Self.displayName(first)), or from \(name) when it is busy."
            }
            return "Key accepted; \(name) is available. The next meeting's notes come from it."
        }
        let suggestion = flash.first.map { " Try \"\($0)\"." } ?? ""
        let shown = (flash.isEmpty ? models : flash).prefix(6).joined(separator: ", ")
        throw CloudNotesError(status: 404, message: "The key works, but \"\(model)\" is not a model it can use.\(suggestion) Available: \(shown).")
    }

    public func write(transcript: String, title: String?, spellings: [String], brief: NotesBrief) async throws -> MeetingNotes {
        let prompt = Self.prompt(transcript: transcript, title: title, spellings: spellings, brief: brief)
        if let first, first != model {
            // The larger model gets two tries a few seconds apart: when it is busy it says so at
            // once, and a second try often gets through.
            for attempt in 1...2 {
                do {
                    let json = try await generateOnce(prompt: prompt, schema: Self.schema, model: first, timeout: firstTimeout)
                    var notes = try Self.notes(
                        from: json, transcript: transcript, names: Self.names(title: title, spellings: spellings, brief: brief),
                        internalMeeting: brief.isInternal)
                    notes.writer = Self.displayName(first)
                    return await withCommitments(notes, transcript: transcript, model: first)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Only when it said at once that it is busy: after a timeout a second try
                    // would cost the best part of another minute.
                    let status = (error as? CloudNotesError)?.status
                    let again = attempt == 1 && (status == 503 || status == 429)
                    Log.shared.warn("gemini: \(first) did not write the notes (\(error.localizedDescription)); \(again ? "trying it once more" : "using \(model)")")
                    guard again else { break }
                    try await Task.sleep(nanoseconds: UInt64(firstRetryWait * 1_000_000_000))
                }
            }
        }
        let json = try await generate(prompt: prompt, schema: Self.schema)
        var notes = try Self.notes(
                        from: json, transcript: transcript, names: Self.names(title: title, spellings: spellings, brief: brief),
                        internalMeeting: brief.isInternal)
        notes.writer = name
        return await withCommitments(notes, transcript: transcript, model: model)
    }

    /// A long meeting whose notes came back with no next steps and no decisions is asked about
    /// those alone, once: with the whole set of notes to write, the lighter model tends to leave
    /// them out. A failure leaves the notes as they are.
    func withCommitments(_ notes: MeetingNotes, transcript: String, model: String) async -> MeetingNotes {
        guard notes.actionItems.isEmpty, notes.decisions.isEmpty, transcript.split(separator: " ").count >= 1_200 else { return notes }
        let prompt = """
        Below is a meeting transcript. Each line is "Name [m:ss]: what they said". Read it for two things only.
        - nextSteps: what someone said they will do after this meeting, or was asked to do and accepted, \
        with that person's name as written in the transcript as the owner ("The group" when everyone) \
        and the deadline if one was said: an offer or message to send, a call to make, something to test, check or prepare, a time to talk again.
        - decisions: what the people settled by the end, including to try something, to hold off, or not to proceed.
        Use only what the transcript says, with the figures as spoken. Empty lists if there truly are none.

        TRANSCRIPT
        \(transcript)
        """
        let whole = Self.schema["properties"] as? [String: Any] ?? [:]
        let schema: [String: Any] = [
            "type": "OBJECT",
            "properties": ["nextSteps": whole["nextSteps"] ?? [:], "decisions": whole["decisions"] ?? [:]],
            "required": ["nextSteps", "decisions"],
        ]
        do {
            let json = try await generateOnce(prompt: prompt, schema: schema, model: model, timeout: 60)
            let found = try Self.notes(from: json.merging(["summary": notes.summary]) { a, _ in a }, transcript: transcript)
            var out = notes
            out.actionItems = found.actionItems
            out.decisions = found.decisions
            Log.shared.info("gemini: asked again for next steps and decisions: \(found.actionItems.count) and \(found.decisions.count)")
            return out
        } catch {
            Log.shared.warn("gemini: the second look for next steps did not work (\(error.localizedDescription))")
            return notes
        }
    }

    /// The names the notes may write that the transcript may not hold as said: the meeting's
    /// title, the people invited with their firms and email domains, and the spellings to keep.
    static func names(title: String?, spellings: [String], brief: NotesBrief) -> [String] {
        var out = spellings
        if let title { out.append(title) }
        for p in brief.people {
            out.append(p.name)
            if let company = p.company { out.append(company) }
            if let email = p.email, let at = email.firstIndex(of: "@") { out.append(String(email[email.index(after: at)...])) }
        }
        if let about = brief.about { out.append(about) }
        return out
    }

    // MARK: A long meeting in parts

    /// One stretch of a long meeting, written up on its own.
    struct NotesPart: Equatable {
        var index: Int
        var count: Int
        var fromMinute: Int
        var toMinute: Int
        var transcript: String
        /// When this part's first line was said, in seconds.
        var startSeconds: Double = 0
        /// The last lines of the part before, so a discussion cut by the split keeps its subject.
        var before: String = ""

        /// What the writer is given: this part, opened by the lines before it when there are any.
        var transcriptWithContext: String {
            before.isEmpty ? transcript : "(earlier, for context only)\n\(before)\n(this part starts here)\n\(transcript)"
        }
    }

    /// A long transcript cut at line breaks into stretches of about fifteen minutes; nothing for a
    /// meeting under half an hour. A model small enough for a desktop graphics card writes the
    /// first forty minutes of an hour well and skims the rest; given a quarter hour at a time it
    /// covers all of it.
    static func parts(of transcript: String) -> [NotesPart] {
        guard let minutes = Self.minutes(of: transcript), minutes >= 30 else { return [] }
        let lines = transcript.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let count = min(8, max(2, Int((Double(minutes) / 15).rounded())))
        guard lines.count >= count * 2 else { return [] }
        let words = lines.map { $0.split(separator: " ").count }
        let total = words.reduce(0, +)
        var out: [[String]] = [[]]
        var running = 0
        for (line, n) in zip(lines, words) {
            if out.count < count, running >= total * out.count / count, !out[out.count - 1].isEmpty { out.append([]) }
            out[out.count - 1].append(line)
            running += n
        }
        func minute(_ line: String) -> Int? {
            guard let open = line.firstIndex(of: "["), let close = line[open...].firstIndex(of: "]") else { return nil }
            return Self.seconds(String(line[line.index(after: open)..<close])).map { Int($0 / 60) }
        }
        return out.enumerated().map { i, chunk in
            // About 300 words from the end of the part before.
            var before: [String] = []
            if i > 0 {
                var count = 0
                for line in out[i - 1].reversed() {
                    before.insert(line, at: 0)
                    count += line.split(separator: " ").count
                    if count >= 300 { break }
                }
            }
            let first = chunk.lazy.compactMap { line -> Double? in
                guard let open = line.firstIndex(of: "["), let close = line[open...].firstIndex(of: "]") else { return nil }
                return Self.seconds(String(line[line.index(after: open)..<close]))
            }.first ?? 0
            return NotesPart(
                index: i + 1, count: out.count,
                fromMinute: chunk.lazy.compactMap(minute).first ?? 0,
                toMinute: chunk.reversed().lazy.compactMap(minute).first.map { $0 + 1 } ?? minutes,
                transcript: chunk.joined(separator: "\n"), startSeconds: first, before: before.joined(separator: "\n"))
        }
    }

    /// The words that mark a request as the second reading, for follow-ups only.
    static let stepsMarker = "second reading"

    /// A second reading of a stretch of the meeting that looks for one thing: who owes what
    /// next. Asked for everything at once, a desktop model gives the summary and the details
    /// its attention and comes back with one next step where a careful reader finds five.
    /// The answer uses the notes' own shape with only `nextSteps` filled.
    static func stepsPrompt(transcript: String, brief: NotesBrief = NotesBrief(), stretch: (index: Int, count: Int)? = nil) -> String {
        var p = """
        This is a \(Self.stepsMarker) of a meeting transcript for a private equity firm, to find the \
        follow-ups and nothing else. Each transcript line is "Name [m:ss]: what they said".

        List every commitment and follow-up as nextSteps: who will do what, and by when if a time was said. \
        Include all of these, from either side of the meeting:
        - anything a person said they will send, share, show, check, find out, schedule, review, draft or \
        decide after the meeting;
        - an offer to send or show something ("happy to show you the reports");
        - an answer someone still owes ("I have to get that from the owner");
        - an introduction, call or meeting someone offered to arrange;
        - what the group agreed to do next.
        Leave out what was already done during the meeting, opinions, and intentions with no action.

        The owner is the person who will do it, by the name the transcript gives them; when the \
        transcript labels a voice "Speaker 2" and shows that person's name, use the name. "The group" \
        when it is everyone. Never a company. Write each action as a short phrase that says what and \
        for whom. Leave "when" empty unless a time was said. Use only what the transcript says.

        Fill only nextSteps. Set title and summary to the single word "steps", otherSide to "other", \
        and leave every other list empty.
        """
        if let stretch { p += "\nThis is stretch \(stretch.index) of \(stretch.count) of the meeting." }
        if let recorder = brief.recorder, !recorder.isEmpty { p += "\nThe meeting was recorded by \(recorder)." }
        let people = brief.peopleLine
        if !people.isEmpty { p += "\nInvited: \(people)." }
        p += "\n\nTranscript:\n\(transcript)"
        return p
    }

    /// Where the desktop program puts the parts' notes in the closing request.
    static let partsMarker = "{{PARTS}}"

    /// The closing request for a meeting written in parts: its title, its summary, and what an
    /// outside party left unsaid.
    static func closingPrompt(title: String?, brief: NotesBrief) -> String {
        var p = """
        You are finishing the notes of one meeting for a private equity firm. Below are the notes \
        already written for each part of the meeting, in order, as JSON. Use only what they say. An entry \
        whose summary is the single word "steps" comes from a second reading of the same parts and holds \
        follow-ups only: use its nextSteps and nothing else from it. Write:
        - title: 3 to 8 words naming the meeting's subject, no date.
        - summary: 2 to 4 sentences. Who met about what, the most important things said across the whole \
        meeting, and where it ended up. Specific, no filler like "met to discuss".
        - keyFacts: the final list of terms and numbers, from the parts' keyFacts. Give each fact once. \
        Where two labels plainly mean the same company under different names, use one name for both. \
        Otherwise copy each label and value exactly as written: never change what a number measures \
        (EBITDA stays EBITDA, it does not become a valuation). When people from outside the reader's firm are in the \
        meeting, keep everything about that other side. When everyone is from the reader's own firm, \
        keep only figures about the firm's own deals, portfolio companies and pipeline, and drop public \
        companies in the news, stock prices, travel, hotels, game and event dates, who will attend \
        something, meeting scheduling, and when something will be run or discussed. When the meeting covered \
        more than one company or deal, every label names the one its figure belongs to; when it was \
        about a single company, labels do not repeat its name. A value is a \
        figure, not a sentence of background.
        - nextSteps: the final list, from the parts' nextSteps. Keep every real step, each once; two \
        entries for the same task become one, however differently they are worded and wherever in the \
        meeting they came up: "send the list to the ten buyers" and "email the ten people on the list" \
        are one step, and so are a step given to two people in one entry and the same step given to each \
        of them. Keep the clearest wording and any deadline. The owner is a person who was in the meeting, from \
        either side, or "The group"; drop a step owned by a company or by someone who was not there. Leave "when" empty unless a \
        deadline was said.
        - decisions: the final list, from the parts' decisions, each once. Only what was settled, not \
        views or observations. Where a later part's decision replaces an earlier one on the same \
        point (a different amount, a different structure), keep only the later one. A new or revised offer the group agreed to make is a decision.
        - otherSide: "investor" for an investor, capital partner, family office or lender; "seller" for a \
        business owner, a company for sale or the banker or broker representing one; "internal" when \
        everyone is from the reader's firm; "other" for anyone else.
        - notCovered: only when the other side in the meeting is an investor, a capital partner, a family \
        office, a lender, a seller or a company. For an investor or lender, name which of these nobody \
        stated: the size of company they invest in; check size; control or minority; board seat and \
        governance; industries pursued and avoided; valuation multiples and their limit; debt comfort \
        and limit; hold period; number of such deals done; fees and carry; how early they want to see a \
        deal and how fast they decide. For a seller or company: revenue, EBITDA and margins, growth, \
        price or multiple, customer concentration, employees, ownership, debt, timing. Use the one list \
        that fits the other side, never both. An item the notes answer in any form, with or without a \
        number, is covered and is left out. Check each item against the notes one by one. An empty string when all were covered, and always an empty string \
        when everyone in the meeting is from the reader's own firm.
        """
        if let recorder = brief.recorder, !recorder.isEmpty {
            p += "\nThe notes are for \(recorder), who recorded the meeting."
            if let about = brief.about?.trimmingCharacters(in: .whitespacesAndNewlines), !about.isEmpty { p += " \(about)" }
        }
        if let title, !title.isEmpty { p += "\nThe calendar calls the meeting: \(title)" }
        p += "\n\nNotes of the parts:\n\(Self.partsMarker)"
        return p
    }

    static let closingSchema: [String: Any] = [
        "type": "OBJECT",
        "properties": [
            "title": ["type": "STRING"], "summary": ["type": "STRING"], "notCovered": ["type": "STRING"],
            "otherSide": ["type": "STRING", "enum": Self.otherSides],
            "keyFacts": ["type": "ARRAY", "items": [
                "type": "OBJECT",
                "properties": ["label": ["type": "STRING"], "value": ["type": "STRING"]],
                "required": ["label", "value"],
            ]],
            "nextSteps": ["type": "ARRAY", "items": [
                "type": "OBJECT",
                "properties": ["owner": ["type": "STRING"], "action": ["type": "STRING"], "when": ["type": "STRING"]],
                "required": ["owner", "action"],
            ]],
            "decisions": ["type": "ARRAY", "items": ["type": "STRING"]],
        ],
        "required": ["title", "summary", "keyFacts", "nextSteps", "decisions", "notCovered"],
    ]

    /// Key facts without the words nearly every label opens with ("Project Meridyan owners",
    /// "Project Meridyan lease", …): in a meeting about one company its name on every line only
    /// gets in the way.
    static func withoutSharedPrefix(_ facts: [[String: Any]]) -> [[String: Any]] {
        let labels = facts.map { ($0["label"] as? String ?? "").split(separator: " ").map(String.init) }
        guard labels.count >= 5 else { return facts }
        var prefix: [String] = []
        while prefix.count < 4 {
            let next = labels.compactMap { words -> String? in
                guard words.count > prefix.count + 1, words.prefix(prefix.count).map({ $0.lowercased() }) == prefix else { return nil }
                return words[prefix.count].lowercased()
            }
            guard let word = Dictionary(grouping: next, by: { $0 }).max(by: { $0.value.count < $1.value.count }),
                  Double(word.value.count) >= 0.8 * Double(labels.count) else { break }
            prefix.append(word.key)
        }
        guard !prefix.isEmpty else { return facts }
        return zip(facts, labels).map { fact, words in
            guard words.count > prefix.count, words.prefix(prefix.count).map({ $0.lowercased() }) == prefix else { return fact }
            var out = fact
            let rest = words.dropFirst(prefix.count).joined(separator: " ")
            out["label"] = rest.prefix(1).uppercased() + rest.dropFirst()
            return out
        }
    }

    static let otherSides = ["investor", "seller", "internal", "other"]

    /// Words that mark a "Not covered" item as a question for an investor or lender, and for a seller.
    static let investorItems = ["check size", "control", "minority", "majority", "board", "governance", "industr", "hold period",
                                "deals done", "number of such deals", "fees", "carry", "how early", "how fast", "size of compan"]
    static let sellerItems = ["revenue", "ebitda", "margin", "growth", "customer", "employee", "headcount", "ownership", "asking price"]

    /// The "Not covered" value with the other list's items taken out: a seller is not asked about
    /// board seats and carry, an investor not about customer concentration. Nil when nothing is left
    /// or when everyone is from the reader's own firm.
    static func notCovered(_ value: String, otherSide: String?) -> String? {
        let side = otherSide?.lowercased() ?? "other"
        if side == "internal" { return nil }
        let wrong = side == "seller" ? investorItems : side == "investor" ? sellerItems : []
        // Items are separated by commas or semicolons; "fees and carry" stays one item.
        let items = value.split(whereSeparator: { $0 == "," || $0 == ";" }).map { $0.trimmingCharacters(in: .whitespaces) }
        let kept = items.filter { item in
            let low = item.lowercased()
            return !wrong.contains { low.contains($0) }
        }.map { item -> String in
            // "and employee count" left at the front of a trimmed list reads better without the "and".
            item.lowercased().hasPrefix("and ") ? String(item.dropFirst(4)) : item
        }
        guard !kept.isEmpty else { return nil }
        // Nearly the whole list missing means the meeting was not that kind of conversation (a
        // follow-up on terms, or a first call where the numbers are in a document already sent):
        // the line would only be noise. This holds whoever the other side is said to be.
        if kept.count >= 7 { return nil }
        if wrong.isEmpty { return value }
        let joined = kept.joined(separator: ", ")
        return joined.prefix(1).uppercased() + joined.dropFirst()
    }

    /// What a figure can be a measure of. The closing request may rename a company in a label;
    /// it may not turn an EBITDA into a valuation.
    static let measures = ["ebitda", "revenue", "margin", "valuation", "multiple", "price", "bid", "offer", "debt", "check", "backlog", "capex"]

    /// A fact from the closing answer, with the label a part gave it put back when the closing
    /// answer kept the value but changed what it measures.
    static func keepingItsMeasure(_ fact: [String: Any], written: [[String: Any]]) -> [String: Any] {
        func tidy(_ value: Any?) -> String { (value as? String ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
        let label = tidy(fact["label"])
        guard let original = written.first(where: { tidy($0["value"]) == tidy(fact["value"]) && !tidy($0["value"]).isEmpty }) else { return fact }
        let was = tidy(original["label"])
        let changed = Self.measures.contains { was.contains($0) != label.contains($0) }
        return changed ? original : fact
    }

    /// Key facts with a repeat removed: the same numbers under nearly the same label, which is
    /// what two parts make of one stretch of the meeting.
    static func withoutRepeatedFacts(_ facts: [[String: Any]]) -> [[String: Any]] {
        func parts(_ fact: [String: Any]) -> (words: Set<String>, numbers: Set<String>) {
            let text = "\(fact["label"] as? String ?? "") \(fact["value"] as? String ?? "")".lowercased()
            let words = text.split(whereSeparator: { !$0.isLetter }).filter { $0.count >= 4 }.map { String($0.prefix(4)) }
            return (Set(words), Set(NotesEngine.numbers(text)))
        }
        var kept: [(fact: [String: Any], words: Set<String>, numbers: Set<String>)] = []
        for fact in facts {
            let p = parts(fact)
            let repeated = kept.contains { k in
                let smaller = min(k.words.count, p.words.count)
                guard smaller >= 2, !p.numbers.isEmpty, !k.numbers.isEmpty else { return false }
                guard p.numbers.isSubset(of: k.numbers) || k.numbers.isSubset(of: p.numbers) else { return false }
                return Double(k.words.intersection(p.words).count) / Double(smaller) >= 0.7
            }
            if !repeated { kept.append((fact, p.words, p.numbers)) }
        }
        return kept.map(\.fact)
    }

    /// The parts' notes and the closing answer as one set of notes, in the shape `notes(from:)` reads.
    static func merged(parts: [[String: Any]], closing: [String: Any], starts: [Double] = []) -> [String: Any] {
        func all(_ key: String) -> [Any] { parts.flatMap { $0[key] as? [Any] ?? [] } }
        /// The closing answer's list when it gave one; the parts' own otherwise.
        func final(_ key: String) -> [Any]? {
            guard let list = closing[key] as? [Any], !list.isEmpty else { return nil }
            return list
        }
        let written = all("keyFacts").compactMap { $0 as? [String: Any] }
        // The closing answer does not say whose a fact is; the part that wrote it did.
        func tidy(_ value: Any?) -> String { (value as? String ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
        let ours = written.filter { tidy($0["about"]) == Self.factSides[0] }
        var facts = ((final("keyFacts") ?? written).compactMap { $0 as? [String: Any] })
            .filter { ($0["label"] as? String ?? "").lowercased() != "not covered" }
            .map { fact in Self.keepingItsMeasure(fact, written: written) }
            .map { fact -> [String: Any] in
                guard fact["about"] == nil, ours.contains(where: { tidy($0["value"]) == tidy(fact["value"]) || tidy($0["label"]) == tidy(fact["label"]) })
                else { return fact }
                var marked = fact
                marked["about"] = Self.factSides[0]
                return marked
            }
        facts = Self.withoutSharedPrefix(Self.withoutRepeatedFacts(facts))
        let missing = (closing["notCovered"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !missing.isEmpty { facts.append(["label": "Not covered", "value": missing]) }
        let summary = (closing["summary"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? parts.compactMap { $0["summary"] as? String }.joined(separator: " ")
        // A part is shown the last lines of the part before and sometimes writes them up again:
        // an entry that starts before its own part began is that repeat.
        var details: [Any] = []
        for (i, part) in parts.enumerated() {
            for entry in part["details"] as? [[String: Any]] ?? [] {
                if i > 0, i < starts.count, let start = (entry["start"] as? String).flatMap(Self.seconds), start < starts[i] - 20 { continue }
                // A subject cut by the split comes back from both parts under one heading: one entry.
                func heading(_ e: Any?) -> String { ((e as? [String: Any])?["topic"] as? String ?? "").lowercased().trimmingCharacters(in: .whitespaces) }
                if var last = details.last as? [String: Any], !heading(last).isEmpty, heading(last) == heading(entry) {
                    last["text"] = [last["text"] as? String ?? "", entry["text"] as? String ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
                    details[details.count - 1] = last
                    continue
                }
                details.append(entry)
            }
        }
        Log.shared.info(
            "notes in parts: key terms \(written.count) from the parts, \(final("keyFacts")?.count ?? -1) from the closing; "
                + "next steps \(all("nextSteps").count) and \(final("nextSteps")?.count ?? -1); "
                + "decisions \(all("decisions").count) and \(final("decisions")?.count ?? -1) (-1: the closing gave none)")
        var out: [String: Any] = [
            "summary": summary,
            "keyFacts": facts,
            "nextSteps": final("nextSteps") ?? all("nextSteps"),
            "decisions": Self.withoutRepeatedSteps((final("decisions") ?? all("decisions")).compactMap { $0 as? String }),
            "openQuestions": all("openQuestions"),
            "details": details,
            "speakerNames": all("speakerNames"),
        ]
        if let title = (closing["title"] as? String) ?? (parts.first?["title"] as? String) { out["title"] = title }
        if let side = (closing["otherSide"] as? String) ?? parts.compactMap({ $0["otherSide"] as? String }).first { out["otherSide"] = side }
        return out
    }

    /// How long the meeting ran, from the last time stamp in the transcript.
    static func minutes(of transcript: String) -> Int? {
        for line in transcript.split(separator: "\n").reversed() {
            guard let open = line.firstIndex(of: "["), let close = line[open...].firstIndex(of: "]") else { continue }
            let seconds = Self.seconds(String(line[line.index(after: open)..<close]))
            if let seconds { return Int((seconds / 60).rounded()) }
        }
        return nil
    }

    // MARK: Prompt and schema

    static func prompt(
        transcript: String, title: String?, spellings: [String], brief: NotesBrief = NotesBrief(), part: NotesPart? = nil
    ) -> String {
        var p = """
        You write meeting notes for a private equity firm from a transcript. Each transcript line is \
        "Name [m:ss]: what they said"; the names are the people in the meeting (a "Speaker N" is a \
        person who could not be identified). Write the notes an experienced analyst would want after \
        the meeting, in American English, third person, past tense where natural.

        Rules:
        - Use only what the transcript says. Never add a number, name or fact that is not in it, and \
        keep every number, date and name exactly as said. Never change a unit: "a dollar" stays a \
        dollar, not a million dollars. Keep the words that bound a number: "20 million plus" is \
        "$20 million or more", not a range the speaker did not give. When someone spells a name out \
        letter by letter, use that spelling for it everywhere. Write money as "$4.2 million", with the dollar sign and the word. \
        Call something a deal, a company or a project only if the transcript does; a book the group is \
        reading is a book.
        - Keep companies apart. When the talk moves to another deal or company, what is said next belongs \
        to that one, not to the one before. Call a company by the name the transcript uses for it. Only when the transcript never gives it a \
        usable name, call it by what it does ("the fastener distributor"); do not borrow a name \
        mentioned nearby.
        - summary: 2 to 4 sentences. Who met about what, the one or two most important things each side \
        said, and where it ended up. Specific, no filler like "met to discuss".
        - keyFacts: the terms and numbers the reader will look up later, one per entry, as a short \
        label and its value ("Control equity check", "$20 million to $60 million per deal"). This is \
        the most important list: go through the whole transcript for it and leave out nothing that was stated. \
        When people from outside the reader's own firm are in the meeting, the list is about that other \
        side only: what they said about themselves, their firm, their money and their company. The reader \
        already knows their own firm, so nothing the reader's side said to introduce itself (its history, \
        team, deal count, what it looks for) goes in this list. \
        When the other side is an investor, a capital partner, a family office or a lender, give every \
        one of these that was said, each as its own entry: who they are and whose money it is; the size \
        of company they invest in (revenue or EBITDA); check size, for each kind of deal they do; control \
        or minority, and whether they need a majority; the board seat and governance they require; \
        industries they pursue, and industries they avoid; the valuation multiples they pay and their \
        limit; the debt they are comfortable with and their limit; hold period; how many such deals they \
        have done; fees, carry and how a sponsor is paid; how early they want to see a deal and how fast \
        they decide. When the other side is a seller or a company: revenue, EBITDA and margins, growth, \
        the price or multiple asked or offered, customer concentration, employees, ownership, debt and \
        timing. When everyone in the meeting is from the reader's own firm, it is an internal meeting: \
        give the figures, dates and terms discussed about each deal, portfolio company and plan, with the \
        company's name in the label. Only what bears on the firm's own deals and companies: nothing about \
        public companies in the news, stock prices, who will attend what, or small talk. Write each amount with \
        the unit the speaker meant ("20 to 60" said about check sizes is "$20 million to $60 million"); \
        when the unit is not clear, keep the words as said. Only when the other side is an investor, \
        lender, seller or company, finish with one entry labeled "Not covered" whose value names the \
        items nobody stated, so the reader knows what to ask next. An item that was asked about and got an \
        answer without a number is covered: give that answer as its own entry ("Asking price: none \
        named; the sellers want offers first"). A figure the reader's side states about the other \
        side's company and nobody corrects ("so this is a $4 million EBITDA business") is a key fact \
        too. Take the uncovered items from the one list above that \
        fits the other side, the investor and lender list or the seller and company list, never from both; check every item above one \
        by one for it, and leave that entry out when all were covered. Give a condition with the term it \
        belongs to ("Board seat: wanted when they hold more than a quarter of the equity"). An internal meeting never has a "Not covered" entry.
        - otherSide: who the people from outside the reader's own firm are. "investor" for an investor, \
        capital partner, family office or lender; "seller" for a business owner, a company for sale or \
        the banker or broker representing one; "internal" when everyone is from the reader's firm; \
        "other" for anyone else.
        - nextSteps: only concrete things a named person committed to do after the meeting (send, \
        schedule, introduce, review, revise, submit, call). Owner is the person's name as in the \
        transcript; "The group" when everyone. Include the deadline if one was said. An agreement to \
        talk again, reconnect or follow up by some date is a next step, and so is something a person \
        offered to send. Not opinions, not things done during the meeting, not "continue to". That includes \
        what a person from the other side said they would send, find out or show ("happy to show you \
        the pipeline reports" is a step for that person), and an introduction or meeting someone \
        offered to set up. The owner is a person who was in the meeting, by name, never a company. \
        Leave "when" empty if no deadline was said. Go through \
        the whole transcript for these, to the last line; a long meeting can have a dozen or more.
        - decisions: only what the people settled between them: a price, a plan, an option chosen, or \
        to hold off for now and revisit later. \
        One short sentence each. Not one person's view, and not one person's promise to do something \
        after the meeting, which belongs in nextSteps. When the group moved from one position to \
        another, only where it ended up is a decision. Usually 0 to 5.
        - openQuestions: what someone asked or raised that was left without an answer by the end, and \
        matters for what happens next. One short sentence each, naming who needs to answer when that \
        was clear. Not questions that were answered in the meeting. Usually 0 to 5.
        - details: the meeting part by part, in order, one entry per topic: about one for every four \
        or five minutes of meeting, so an hour has 12 to 16. Cover the whole meeting through its last \
        minutes with the same care as the start; the last entry begins near the end of the transcript. \
        Every deal, company or project discussed gets its own entry, however briefly it came up. \
        Each has a heading of 3 to 8 words, the start time of that part copied from the transcript \
        ("12:43"), and a paragraph of 2 to 6 sentences stating the substance: what each person said as \
        fact, with the numbers. No quotes, no bullet points, no "X asked and Y responded" play-by-play. \
        Small talk, jokes and news of the day get one sentence at most, or nothing. Give the most room to what the other side said \
        about itself, with every number it gave; the reader's own firm describing itself gets two or \
        three sentences in all, since the reader knows it.
        - speakerNames: only for voices the transcript calls "Speaker 1", "Speaker 2" and so on, and only \
        when the transcript itself shows who that voice is: they say their own name, or someone \
        addresses them by name and that voice answers next. Give the label, the name as spoken, and \
        the one transcript line that shows it, copied exactly. Leave a voice out unless you are sure; \
        most meetings have none.
        - title: 3 to 8 words naming the meeting's subject, no date.
        """
        if let part {
            let length = max(1, part.toMinute - part.fromMinute)
            p += "\nThis transcript is part \(part.index) of \(part.count) of one meeting, from about minute \(part.fromMinute) to minute \(part.toMinute). "
                + "Write notes for this part only, through its last line. details has about \(max(2, length / 5)) to \(max(3, length / 3)) entries. "
                + "summary is two sentences on what this part covered. keyFacts has at most 8 entries, the figures that matter most, "
                + "and no \"Not covered\" entry; that is added later."
            if !part.before.isEmpty {
                p += "\nThe transcript below opens with the last lines of the part before, between the marks "
                    + "\"(earlier, for context only)\" and \"(this part starts here)\". They are already written up: use them only to know "
                    + "which company or subject is being discussed when this part begins, call it by the same name, and write nothing about them."
            }
        } else if let minutes = Self.minutes(of: transcript), minutes >= 20 {
            p += "\nThis meeting runs about \(minutes) minutes, so details has about \(max(5, minutes / 5)) to \(max(7, minutes / 4)) entries, the last one starting in its final minutes."
        }
        if let recorder = brief.recorder, !recorder.isEmpty {
            p += "\nThe notes are for \(recorder), who recorded the meeting."
            if let about = brief.about?.trimmingCharacters(in: .whitespacesAndNewlines), !about.isEmpty { p += " \(about)" }
            let people = brief.peopleLine
            if !people.isEmpty { p += "\nInvited: \(people)." }
            p += "\nPeople at \(recorder)'s firm (the same company, or an email domain that is its name) are colleagues on \(recorder)'s side. "
                + "The other participants are the other side: a seller, a lender, an investor or an advisor. "
                + "Get the sides right: \(recorder)'s firm is the one making the offer, lending or investing unless the transcript plainly says otherwise, "
                + "and is never called the seller when it is buying. A firm named in the meeting's title is not necessarily the firm the other participants are from."
            p += "\nThe reader is \(recorder), so \"the reader's own firm\" is \(recorder)'s firm and \"the other side\" is everyone else. "
                + "When the other side is in the meeting, keyFacts holds nothing \(recorder)'s firm said to introduce itself."
            p += "\nEvery keyFacts entry says in \"about\" whose fact it is: \"reader's firm\" when it describes \(recorder)'s own firm "
                + "(its history, team, deal count, holdings, how long it holds, what kind of buyer it is, what it would do with a company), "
                + "\"other side\" when it describes the other participants or their companies, \"neither\" for anything else."
        }
        if let title, !title.isEmpty { p += "\nThe meeting was named \"\(title)\"; keep that as the title unless it is only a date." }
        if !spellings.isEmpty { p += "\nSpell these exactly as written: " + spellings.prefix(60).joined(separator: ", ") + "." }
        p += "\n\nTranscript:\n" + transcript
        return p
    }

    static let schema: [String: Any] = [
        "type": "OBJECT",
        "properties": [
            "title": ["type": "STRING"],
            "summary": ["type": "STRING"],
            "nextSteps": ["type": "ARRAY", "items": [
                "type": "OBJECT",
                "properties": ["owner": ["type": "STRING"], "action": ["type": "STRING"], "when": ["type": "STRING"]],
                "required": ["owner", "action"],
            ]],
            "keyFacts": ["type": "ARRAY", "items": [
                "type": "OBJECT",
                "properties": ["label": ["type": "STRING"], "value": ["type": "STRING"], "about": ["type": "STRING", "enum": Self.factSides]],
                "required": ["label", "value", "about"],
            ]],
            "otherSide": ["type": "STRING", "enum": Self.otherSides],
            "decisions": ["type": "ARRAY", "items": ["type": "STRING"]],
            "openQuestions": ["type": "ARRAY", "items": ["type": "STRING"]],
            "speakerNames": ["type": "ARRAY", "items": [
                "type": "OBJECT",
                "properties": ["speaker": ["type": "STRING"], "name": ["type": "STRING"], "evidence": ["type": "STRING"]],
                "required": ["speaker", "name", "evidence"],
            ]],
            "details": ["type": "ARRAY", "items": [
                "type": "OBJECT",
                "properties": ["topic": ["type": "STRING"], "start": ["type": "STRING"], "text": ["type": "STRING"]],
                "required": ["topic", "text"],
            ]],
        ],
        "required": ["title", "summary", "keyFacts", "nextSteps", "decisions", "details"],
    ]

    /// A "decision" that is really one speaker promising to do something ("Jordan Carver will add
    /// R. Gordon to the list", "Dana Lee agreed to send the model"), rewritten in the next-step
    /// form "Name: do something"; nil for a real decision. Only the speakers' own names count, so
    /// "Sable Capital will…" stays a decision.
    static func nextStep(fromDecision item: String, speakers: Set<String>) -> String? {
        let words = item.split(separator: " ").map(String.init)
        guard words.count >= 3 else { return nil }
        for at in 1...min(3, words.count - 2) {
            guard speakers.contains(words[..<at].joined(separator: " ")) else { continue }
            let verb = words[at].lowercased()
            var rest: ArraySlice<String>
            if verb == "will" || verb == "to" {
                rest = words[(at + 1)...]
            } else if ["is", "agreed", "agrees", "plans", "committed", "offered", "promised"].contains(verb), at + 2 < words.count, words[at + 1].lowercased() == "to" {
                rest = words[(at + 2)...]
            } else {
                return nil
            }
            var action = rest.joined(separator: " ")
            if action.hasSuffix(".") { action.removeLast() }
            return action.isEmpty ? nil : "\(words[..<at].joined(separator: " ")): \(action)"
        }
        return nil
    }

    /// Decisions without those that only restate a next step ("The group decided to ask the
    /// seller who runs the plant day to day" beside the step "Ask the seller who runs the plant
    /// day to day"). Only a step spelled out at some length counts: "Submit the offer" beside
    /// "The group decided to submit the offer as structured" is a decision and its follow-up,
    /// and both stay.
    static func withoutRestatedSteps(_ decisions: [String], steps: [String]) -> [String] {
        func words(_ text: String) -> Set<String> {
            Set(text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).filter { $0.count >= 4 }.map { String($0.prefix(4)) })
        }
        let stepWords = steps.map { step in words(step.range(of: ": ").map { String(step[$0.upperBound...]) } ?? step) }.filter { $0.count >= 5 }
        return decisions.filter { decision in
            let d = words(decision)
            return !stepWords.contains { s in Double(s.intersection(d).count) / Double(s.count) >= 0.8 }
        }
    }

    /// What the writer puts for a deadline when none was said.
    static let noDeadline: Set<String> = [
        "not specified", "unspecified", "none", "n/a", "na", "tbd", "pending", "unknown", "no deadline",
        "not stated", "not mentioned", "not given", "not said",
    ]

    /// Next steps with one person's repeated step removed. The writer sometimes gives the same
    /// step twice in different words ("Send Dana the signed letter" and "sending the
    /// signed letter to Dana"); the first, which carries any deadline, stays.
    static func withoutRepeatedSteps(_ steps: [String]) -> [String] {
        func parts(_ step: String) -> (owner: String, words: Set<String>) {
            let owner = step.range(of: ": ").map { String(step[..<$0.lowerBound]).lowercased() } ?? ""
            var action = step.range(of: ": ").map { String(step[$0.upperBound...]) } ?? step
            if action.hasSuffix(")"), let open = action.range(of: " (", options: .backwards) { action = String(action[..<open.lowerBound]) }
            // Words that say a step is a step, not what it is about: "talk to", "discuss with",
            // "coordinate", "report back". Two wordings of one task differ mostly in these.
            let plain: Set<String> = ["talk", "disc", "coor", "prov", "repo", "figu", "with", "abou", "that", "thei", "them",
                                      "from", "into", "time", "find", "back", "what", "when", "will", "have", "need", "make", "sure"]
            let words = action.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .filter { $0.count >= 4 }.map { String($0.prefix(4)) }.filter { !plain.contains($0) }
            return (owner, Set(words))
        }
        var kept: [(text: String, owner: String, words: Set<String>)] = []
        for step in steps {
            let p = parts(step)
            let repeated = kept.contains { k in
                let smaller = min(k.words.count, p.words.count)
                // Two words are enough for one person's steps: "Submit the Larkfield offer" and
                // "Submit the Larkfield Tooling offer as it is" are one step.
                guard smaller >= (k.owner == p.owner ? 2 : 3) else { return false }
                let shared = Double(k.words.intersection(p.words).count) / Double(smaller)
                // One person's step in two wordings, or the very same task given to two people
                // by two parts of the meeting (the first is kept).
                return k.owner == p.owner ? shared >= (smaller == 2 ? 1.0 : 0.65) : (smaller >= 5 && shared >= 0.85)
            }
            if !repeated { kept.append((step, p.owner, p.words)) }
        }
        return kept.map(\.text)
    }

    /// The speaker names in a transcript as `Render.cloudTranscript` writes them.
    static func speakers(in lines: [String]) -> Set<String> {
        Set(lines.compactMap { line in
            guard let bracket = line.range(of: " [") else { return nil }
            let name = String(line[..<bracket.lowerBound])
            return name.isEmpty || name.hasPrefix("[") ? nil : name
        })
    }

    /// The model's JSON as notes. Numbers in the details are checked against the transcript as
    /// with the on-device model: a sentence citing a figure that was never said is dropped.
    ///
    /// `names` are the meeting's title, the invited people and firms, and the spellings to keep.
    /// A number inside one of them ("1847 Partners", "Route 9 Partners") is part of a name and not
    /// a figure, so a sentence naming that firm is not thrown out because nobody said the number.
    ///
    /// `internalMeeting`: everyone is from the recorder's own firm. The key terms of such a
    /// meeting keep only entries with a figure in them; an outside party's criteria in words
    /// ("Control: minority or majority") matter, a colleague's view of the news does not.
    static func notes(
        from json: [String: Any], transcript: String, names: [String] = [], internalMeeting: Bool = false
    ) throws -> MeetingNotes {
        guard let summary = json["summary"] as? String else { throw CloudNotesError(status: 0, message: "Gemini returned no summary.") }
        let lines = transcript.split(separator: "\n").map(String.init)
        var said = NotesEngine.saidNumbers(in: lines)
        said.formUnion(names.flatMap { NotesEngine.numbers($0) })
        let speakers = Self.speakers(in: lines)
        var next: [String] = []
        for item in json["nextSteps"] as? [[String: Any]] ?? [] {
            guard let owner = item["owner"] as? String, let action = item["action"] as? String else { continue }
            let actionText = action.trimmingCharacters(in: .whitespaces)
            var line = "\(owner.trimmingCharacters(in: .whitespaces)): \(actionText)"
            if let when = (item["when"] as? String)?.trimmingCharacters(in: .whitespaces), !when.isEmpty,
               !Self.noDeadline.contains(when.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".()"))),
               !actionText.lowercased().contains(when.lowercased()) {
                line += " (\(when))"
            }
            next.append(line)
        }
        var decisions: [String] = []
        for item in (json["decisions"] as? [String] ?? []).map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !item.isEmpty {
            // "Jordan Carver will add R. Gordon to the list" is one person's next step, not a decision.
            if let step = Self.nextStep(fromDecision: item, speakers: speakers) { next.append(step) } else { decisions.append(item) }
        }
        // An open question citing a number that was never said is left out, like any other sentence.
        let open = (json["openQuestions"] as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { q in !q.isEmpty && NotesEngine.numbersWereSaid(in: q, said: said, speakers: speakers) }
        var dropped = 0
        // The key terms and numbers, each "Label: value". One citing a number nobody said is left out.
        var facts: [String] = []
        var ownFacts = 0
        for item in json["keyFacts"] as? [[String: Any]] ?? [] {
            let label = (item["label"] as? String ?? "").trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":")))
            var value = (item["value"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, !value.isEmpty else { continue }
            if label.lowercased() == "not covered" {
                guard !internalMeeting, let rest = Self.notCovered(value, otherSide: json["otherSide"] as? String) else { continue }
                value = rest
                facts.append("\(label): \(value)")
                continue
            }
            let line = "\(label): \(value)"
            if internalMeeting, !value.contains(where: \.isNumber) { continue }
            // With the other side in the meeting, the reader's own firm is not what the list is for.
            if !internalMeeting, (item["about"] as? String ?? "").lowercased() == Self.factSides[0] { ownFacts += 1; continue }
            if NotesEngine.numbersWereSaid(in: line, said: said, speakers: speakers) { facts.append(line) } else { dropped += 1 }
        }
        var details: [NotesDetail] = []
        let length = Self.lastTime(in: transcript)
        for item in json["details"] as? [[String: Any]] ?? [] {
            guard let topic = item["topic"] as? String, let text = item["text"] as? String else { continue }
            let all = NotesEngine.sentences(text)
            let kept = all.filter { s in NotesEngine.numbersWereSaid(in: s, said: said, speakers: speakers) }
            dropped += all.count - kept.count
            guard !kept.isEmpty else { continue }
            details.append(NotesDetail(topic: NotesEngine.tidyTopic(topic), text: kept.joined(separator: " "), startSeconds: Self.seconds(item["start"] as? String, within: length)))
        }
        // In the order things were said: a writer now and then goes back for something it skipped.
        if details.allSatisfy({ $0.startSeconds != nil }) {
            details = details.enumerated().sorted { a, b in
                a.element.startSeconds! == b.element.startSeconds! ? a.offset < b.offset : a.element.startSeconds! < b.element.startSeconds!
            }.map(\.element)
        }
        if ownFacts > 0 { Log.shared.info("notes: \(ownFacts) key fact(s) about the reader's own firm left out") }
        if dropped > 0 { Log.shared.info("notes: \(dropped) sentence(s) or key fact(s) left out for citing a number the transcript does not have") }
        let steps = Self.withoutRepeatedSteps(NotesEngine.dedupe(next))
        return MeetingNotes(
            title: NotesEngine.tidyTitle(json["title"] as? String ?? ""),
            summary: summary.trimmingCharacters(in: .whitespacesAndNewlines),
            decisions: Self.withoutRestatedSteps(NotesEngine.dedupe(decisions), steps: steps),
            actionItems: steps,
            openQuestions: NotesEngine.dedupe(open), figures: NotesEngine.dedupe(facts),
            skippedSections: 0, totalSections: 1,
            details: details, speakerHints: Self.hints(from: json, lines: lines, speakers: speakers))
    }

    /// The names the model found for unnamed voices, kept only when they hold up: the voice is
    /// one the transcript calls "Speaker N", the name is not one a voice already has, and the
    /// line given as evidence is really in the transcript and really contains the name.
    static func hints(from json: [String: Any], lines: [String], speakers: Set<String>) -> [SpeakerHint]? {
        func words(_ s: String) -> [String] {
            s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        }
        let taken = Set(speakers.map { $0.lowercased() })
        let spoken = lines.map { (line: $0, text: " " + words(NotesEngine.spokenPart(of: $0) ?? "").joined(separator: " ") + " ") }
        var out: [SpeakerHint] = []
        for item in json["speakerNames"] as? [[String: Any]] ?? [] {
            guard let speaker = (item["speaker"] as? String)?.trimmingCharacters(in: .whitespaces),
                  let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let evidence = item["evidence"] as? String else { continue }
            let nameWords = words(name)
            guard speaker.hasPrefix("Speaker "), speakers.contains(speaker), let first = nameWords.first, first.count >= 2,
                  nameWords.count <= 4, first != "speaker", !taken.contains(name.lowercased()),
                  !out.contains(where: { $0.speaker == speaker || $0.name.lowercased() == name.lowercased() }) else { continue }
            // The evidence may come back with or without its "Name [time]:" prefix.
            let quoted = words(evidence.contains("]: ") ? (NotesEngine.spokenPart(of: evidence) ?? evidence) : evidence)
            guard quoted.count >= 3, quoted.contains(first) else { continue }
            let needle = " " + quoted.joined(separator: " ") + " "
            guard let found = spoken.first(where: { $0.text.contains(needle) }) else { continue }
            out.append(SpeakerHint(speaker: speaker, name: name, evidence: found.line))
        }
        if !out.isEmpty { Log.shared.info("notes: \(out.count) name(s) suggested for unnamed voices") }
        return out.isEmpty ? nil : out
    }

    /// Whose a key fact is. The first is left out of the list when the other side is in the meeting.
    static let factSides = ["reader's firm", "other side", "neither"]

    /// "1:02:15" or "12:43" as seconds.
    static func seconds(_ clock: String?) -> Double? {
        guard let clock else { return nil }
        let parts = clock.trimmingCharacters(in: .whitespaces).split(separator: ":").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    /// A section's time, checked against the meeting's length. A writer now and then drops the first
    /// colon of "1:10:05" and gives "110:05", which read plainly is a time after the meeting ended.
    /// Such a time is read the way it was meant; one that still falls after the end is left out.
    static func seconds(_ clock: String?, within length: Double?) -> Double? {
        guard let value = seconds(clock) else { return nil }
        guard let length, value > length + 60 else { return value }
        let parts = (clock ?? "").split(separator: ":").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        if parts.count == 2, parts[0] >= 100 {
            let hours = (parts[0] / 100).rounded(.down), minutes = parts[0] - hours * 100
            let meant = hours * 3600 + minutes * 60 + parts[1]
            if minutes < 60, meant <= length + 60 { return meant }
        }
        return nil
    }

    /// The last time marked in a transcript, in seconds.
    static func lastTime(in transcript: String) -> Double? {
        for line in transcript.split(separator: "\n").reversed() {
            guard let open = line.firstIndex(of: "["), let close = line[open...].firstIndex(of: "]") else { continue }
            if let seconds = Self.seconds(String(line[line.index(after: open)..<close])) { return seconds }
        }
        return nil
    }

    // MARK: Plumbing

    private func generate(prompt: String, schema: [String: Any]?) async throws -> [String: Any] {
        var attempt = 0
        while true {
            do {
                return try await generateOnce(prompt: prompt, schema: schema, model: model, timeout: 180)
            } catch let e as CloudNotesError where (e.status == 503 || e.status == 429) && attempt < retryWaits.count {
                Log.shared.warn("gemini: \(e.status), trying again in \(Int(retryWaits[attempt]))s")
                try await Task.sleep(nanoseconds: UInt64(retryWaits[attempt] * 1_000_000_000))
                attempt += 1
            }
        }
    }

    private func generateOnce(prompt: String, schema: [String: Any]?, model: String, timeout: TimeInterval) async throws -> [String: Any] {
        var config: [String: Any] = ["temperature": 0.2]
        if let schema {
            config["responseMimeType"] = "application/json"
            config["responseSchema"] = schema
        }
        let body: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": prompt]]]],
            "generationConfig": config,
        ]
        let path = "/v1beta/models/\(model):generateContent"
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL else { throw CloudNotesError(status: 0, message: "Bad model name.") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, status): (Data, Int)
        do {
            (data, status) = try await transport(request)
        } catch {
            throw CloudNotesError(status: 0, message: "No connection to Gemini: \(error.localizedDescription)")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else {
            let message = ((json["error"] as? [String: Any])?["message"] as? String) ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw CloudNotesError(status: status, message: message)
        }
        // candidates[0].content.parts[0].text holds the JSON the schema asked for.
        guard let candidates = json["candidates"] as? [[String: Any]], let first = candidates.first,
              let content = first["content"] as? [String: Any], let parts = content["parts"] as? [[String: Any]],
              let text = parts.compactMap({ $0["text"] as? String }).first
        else {
            if let reason = ((json["candidates"] as? [[String: Any]])?.first?["finishReason"] as? String) {
                throw CloudNotesError(status: 0, message: "Gemini stopped: \(reason).")
            }
            if let block = (json["promptFeedback"] as? [String: Any])?["blockReason"] as? String {
                throw CloudNotesError(status: 0, message: "Gemini declined the transcript: \(block).")
            }
            throw CloudNotesError(status: 0, message: "Gemini returned nothing usable.")
        }
        guard schema != nil else { return ["text": text] }
        guard let parsed = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            throw CloudNotesError(status: 0, message: "Gemini's answer was not the expected JSON.")
        }
        return parsed
    }
}
