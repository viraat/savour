import Foundation

struct SpokenFood: Equatable {
    /// The user's own spelling when the food is known, otherwise the words heard.
    let name: String
    let isKnown: Bool
}

/// Turns a dictated sentence into food items, preferring foods already in the
/// journal. Matching compares how words sound, because speech recognition spells
/// "tawa paratha" as "Tava Paratha". Anything that isn't clearly a known food
/// stays as a new item in the words that were heard.
struct FoodSpeechMatcher {
    private struct KnownFood {
        let name: String
        let count: Int?
        let words: [String]
        let sounds: [String]
        var joined: String { sounds.joined() }
    }

    private struct Token {
        let text: String
        let word: String
        let sound: String
        /// Punctuation after a word separates new foods, but the recognizer also
        /// writes "Masala, dosa", so a known food may span it.
        let endsClause: Bool
    }

    private struct Span {
        let name: String
        let score: Double
        let words: Int
    }

    /// What was read just before a position, which decides what may follow.
    private enum Preceding: Int, CaseIterable {
        case separator, oneWordFood, longerFood
    }

    private struct Step {
        var score: Double
        var items: [SpokenFood]
        /// Known foods with a clear start and end.
        var certain: [SpokenFood]
        var preceding: Preceding
    }

    private let known: [KnownFood]
    private let vocabulary: Set<String>
    private let longestKnown: Int

    /// `knownFoods` is ordered by relevance; earlier foods win ties.
    init(knownFoods: [String]) {
        known = knownFoods.compactMap { name in
            let tokens = Self.tokens(in: name)
            guard !tokens.isEmpty else { return nil }
            let quantity = Self.leadingCount(tokens[...])
            let base = quantity.map { Array(tokens.dropFirst($0.length)) } ?? tokens
            return KnownFood(name: name, count: quantity?.count,
                             words: base.map(\.word), sounds: base.map(\.sound))
        }
        vocabulary = Set(known.flatMap(\.words))
        longestKnown = known.map(\.words.count).max() ?? 0
    }

    // MARK: - Transcript to items

    func items(in transcript: String) -> [SpokenFood] { reading(of: transcript).items }

    /// Whether a language model could improve on `items(in:)`: something is new, or
    /// foods ran together without a pause.
    func isUncertain(_ transcript: String) -> Bool {
        let reading = reading(of: transcript)
        return reading.certain.count < reading.items.count
    }

    private func reading(of transcript: String) -> (items: [SpokenFood], certain: [SpokenFood]) {
        let tokens = Self.withoutChatter(Self.tokens(in: transcript))
        guard !tokens.isEmpty else { return ([], []) }

        // The best reading of the first i tokens, for each kind of last thing read.
        var best = [[Step?]](repeating: Preceding.allCases.map { _ in nil }, count: tokens.count + 1)
        best[0][0] = Step(score: 0, items: [], certain: [], preceding: .separator)

        func offer(_ step: Step, at index: Int) {
            let slot = step.preceding.rawValue
            if let current = best[index][slot], current.score >= step.score { return }
            best[index][slot] = step
        }

        for start in tokens.indices {
            let afterPause = start > 0 && tokens[start - 1].endsClause
            for state in best[start].compactMap({ $0 }) {
                if Self.separators.contains(tokens[start].word) {
                    offer(Step(score: state.score, items: state.items, certain: state.certain,
                               preceding: .separator), at: start + 1)
                }
                // "Dal makhani tawa paratha" is two foods said without a pause, but in
                // "mushroom fried rice" the single word describes what follows.
                if state.preceding != .oneWordFood || afterPause {
                    // Leaves room for an amount such as "three bowls of".
                    for end in (start + 1) ... max(start + 1, min(tokens.count, start + longestKnown + 4)) {
                        guard let span = knownSpan(tokens[start ..< end]) else { continue }
                        let item = SpokenFood(name: span.name, isKnown: true)
                        let runsOn = state.preceding != .separator && !afterPause
                        offer(Step(score: state.score + span.score, items: state.items + [item],
                                   certain: runsOn ? state.certain.filter { $0 != state.items.last }
                                       : state.certain + [item],
                                   preceding: span.words == 1 ? .oneWordFood : .longerFood), at: end)
                    }
                }
                // New foods run from one separator to the next, so "jeera rice" is
                // never cut down to a known "rice".
                if state.preceding == .separator || afterPause, !Self.separators.contains(tokens[start].word) {
                    let end = endOfNewFood(from: start, in: tokens)
                    let name = Self.newFoodName(tokens[start ..< end])
                    offer(Step(score: state.score + (name == nil ? 0 : 0.4 * Double(end - start) - 0.2),
                               items: state.items + (name.map { [SpokenFood(name: $0, isKnown: false)] } ?? []),
                               certain: state.certain, preceding: .separator), at: end)
                }
            }
        }

        let reading = best[tokens.count].compactMap { $0 }.max { $0.score < $1.score }
        return (Self.unique(reading?.items ?? []), Self.unique(reading?.certain ?? []))
    }

    private func endOfNewFood(from start: Int, in tokens: [Token]) -> Int {
        var end = start + 1
        while end < tokens.count, !tokens[end - 1].endsClause, !Self.itemSeparators.contains(tokens[end].word) { end += 1 }
        return end
    }

    private func knownSpan(_ tokens: ArraySlice<Token>) -> Span? {
        guard let first = tokens.first, let last = tokens.last,
              !Self.separators.contains(first.word), !Self.separators.contains(last.word) else { return nil }
        // Names such as "Five Guys fries" keep their number.
        if let food = bestMatch(for: tokens) {
            return Span(name: Self.name(of: food, count: nil), score: score(tokens, food), words: tokens.count)
        }
        let stripped = Self.strippingAmount(tokens)
        guard stripped.tokens.count < tokens.count, !stripped.tokens.isEmpty,
              let food = bestMatch(for: stripped.tokens, count: stripped.count) else { return nil }
        return Span(name: Self.name(of: food, count: stripped.count), score: score(tokens, food),
                    words: stripped.tokens.count)
    }

    /// Longer foods beat the shorter foods inside them, and exact words beat
    /// similar-sounding ones.
    private func score(_ tokens: ArraySlice<Token>, _ food: KnownFood) -> Double {
        let exact = tokens.map(\.word).suffix(food.words.count) == food.words[...]
        return Double(tokens.count) * (exact ? 1 : 0.9) - 0.2
    }

    private func bestMatch(for tokens: ArraySlice<Token>, count: Int? = nil) -> KnownFood? {
        let words = tokens.map(\.word), sounds = tokens.map(\.sound), joined = sounds.joined()
        var found: (food: KnownFood, rank: Int)?
        for food in known {
            var rank: Int
            if food.words == words { rank = 6 }
            else if food.joined == joined { rank = 4 }
            else if soundsLike(words: words, sounds: sounds, joined: joined, food: food) { rank = 2 }
            else { continue }
            if food.count == count { rank += 1 }
            if rank > found?.rank ?? 0 { found = (food, rank) }
        }
        return found?.food
    }

    private static func name(of food: KnownFood, count: Int?) -> String {
        guard food.count != count else { return food.name }
        // "3x Dosa" without its amount is "Dosa".
        let base = food.count == nil ? food.name
            : food.name.split(separator: " ").dropFirst().joined(separator: " ")
        return count.map { "\($0)x \(base)" } ?? base
    }

    // MARK: - Checking a language model's reading

    /// Known foods that sound most like some part of the transcript.
    func candidates(for transcript: String, limit: Int) -> [String] {
        let sounds = Self.withoutChatter(Self.tokens(in: transcript)).map(\.sound)
        let scored = known.enumerated().map { order, food -> (name: String, score: Double, order: Int) in
            var score = 0.0
            for length in max(1, food.sounds.count - 1) ... food.sounds.count + 1 where length <= sounds.count {
                for start in 0 ... sounds.count - length {
                    score = max(score, Self.similarity(sounds[start ..< start + length].joined(), food.joined))
                }
            }
            return (food.name, score, order)
        }
        return scored.sorted { ($1.score, $0.order) < ($0.score, $1.order) }.prefix(limit).map(\.name)
    }

    /// Accepts a model's reading only when it is made of words that were actually
    /// heard, in order, and keeps every food already recognized. A suggested known
    /// food is used only if it sounds like what was said. Returns nil to reject the
    /// reading; `leftOut` lists words the model treated as not being food.
    func checked(_ proposal: [(heard: String, knownFood: String)],
                 transcript: String) -> (items: [SpokenFood], leftOut: [String])? {
        let tokens = Self.withoutChatter(Self.tokens(in: transcript))
        var position = 0
        var items: [SpokenFood] = [], skipped: [Token] = []
        for food in proposal {
            let words = Self.tokens(in: food.heard).map(\.word)
            guard !words.isEmpty, let start = tokens.indices.first(where: { start in
                start >= position && start + words.count <= tokens.count
                    && tokens[start ..< start + words.count].map(\.word) == words
            }) else { return nil }
            skipped += tokens[position ..< start]
            position = start + words.count
            let heard = tokens[start ..< position]
            if let name = plausibleName(food.knownFood, for: heard) {
                items.append(SpokenFood(name: name, isKnown: true))
            } else if let span = knownSpan(heard) {
                items.append(SpokenFood(name: span.name, isKnown: true))
            } else if let name = Self.newFoodName(heard) {
                items.append(SpokenFood(name: name, isKnown: false))
            }
        }
        skipped += tokens[position...]
        items = Self.unique(items)
        guard !items.isEmpty, reading(of: transcript).certain.allSatisfy({ items.contains($0) }) else { return nil }
        let leftOut = skipped.filter { !Self.separators.contains($0.word) && !Self.articles.contains($0.word) }
        return (items, leftOut.map(\.text))
    }

    private func plausibleName(_ suggestion: String, for heard: ArraySlice<Token>) -> String? {
        guard let food = known.first(where: { $0.name.caseInsensitiveCompare(suggestion) == .orderedSame })
        else { return nil }
        let stripped = Self.strippingAmount(heard)
        let words = stripped.tokens.map(\.word)
        guard !changesKnownWord(words, food: food),
              stripped.tokens.first?.sound.first == food.joined.first else { return nil }
        let similarity = max(
            Self.similarity(stripped.tokens.map(\.sound).joined(), food.joined),
            Self.similarity(words.map { Self.sound(of: $0, singular: false) }.joined(),
                            food.words.map { Self.sound(of: $0, singular: false) }.joined()))
        guard similarity >= 0.55 else { return nil }
        return Self.name(of: food, count: stripped.count)
    }

    // MARK: - Similar sounds

    private func soundsLike(words: [String], sounds: [String], joined: String, food: KnownFood) -> Bool {
        guard sounds.count == food.sounds.count else {
            // Words can be split differently: "Ponga Nalu", "Yulipayakaram".
            return min(joined.count, food.joined.count) >= 8
                && Self.distance(joined, food.joined, limit: 1) != nil
                && !changesKnownWord(words, food: food)
        }
        var exactWords = 0
        var similarWords: [(heard: String, known: String)] = []
        for index in sounds.indices {
            if sounds[index] == food.sounds[index] { exactWords += 1; continue }
            // A word the journal already uses was heard correctly: "peanut curry"
            // must not become "peanut curd".
            guard !vocabulary.contains(words[index]) else { return false }
            similarWords.append((sounds[index], food.sounds[index]))
        }
        return similarWords.allSatisfy { heard, known in
            // "Bendakaya" and "dondakaya" are different vegetables.
            guard heard.first == known.first else { return false }
            let length = min(heard.count, known.count)
            if length >= 6 { return Self.distance(heard, known, limit: length >= 9 ? 2 : 1) != nil }
            // Short words are too easy to confuse ("coke", "cake") on their own.
            return exactWords > 0 && length >= 4
                && Self.consonants(heard) == Self.consonants(known)
                && Self.distance(heard, known, limit: 1) != nil
        }
    }

    private func changesKnownWord(_ words: [String], food: KnownFood) -> Bool {
        words.contains { word in
            vocabulary.contains(word) && !Self.separators.contains(word) && !food.words.contains { $0.hasPrefix(word) || word.hasPrefix($0) }
        }
    }

    private static func consonants(_ sound: String) -> String { sound.filter { !"aeiou".contains($0) } }

    private static func similarity(_ left: String, _ right: String) -> Double {
        let length = max(left.count, right.count)
        guard length > 0, let distance = distance(left, right, limit: length / 2) else { return 0 }
        return 1 - Double(distance) / Double(length)
    }

    /// Edit distance, or nil when it is above the limit.
    private static func distance(_ left: String, _ right: String, limit: Int) -> Int? {
        let a = Array(left), b = Array(right)
        guard abs(a.count - b.count) <= limit else { return nil }
        var previous = Array(0 ... b.count)
        for (i, x) in a.enumerated() {
            var current = [i + 1]
            for (j, y) in b.enumerated() {
                current.append(min(previous[j + 1] + 1, current[j] + 1, previous[j] + (x == y ? 0 : 1)))
            }
            if current.min()! > limit { return nil }
            previous = current
        }
        return previous[b.count] <= limit ? previous[b.count] : nil
    }

    /// A rough sound key covering common transliteration differences:
    /// w/v, doubled letters, aa/a, th/t, y/i endings and plurals.
    private static func sound(of word: String, singular: Bool = true) -> String {
        var text = word
        if singular, text.count > 3, text.hasSuffix("s"), !text.hasSuffix("ss"), !text.hasSuffix("us") { text.removeLast() }
        for (from, to) in [("sh", "X"), ("ch", "C"), ("ck", "k"), ("ph", "f"), ("th", "t"), ("dh", "d"),
                           ("bh", "b"), ("kh", "k"), ("gh", "g"), ("jh", "j"), ("aa", "a"), ("ee", "i"),
                           ("ea", "i"), ("oo", "u"), ("au", "o"), ("ey", "i"), ("ce", "se"), ("ci", "si"),
                           ("cy", "si"), ("c", "k"), ("q", "k"), ("w", "v"), ("z", "s"), ("x", "ks")] {
            text = text.replacingOccurrences(of: from, with: to)
        }
        if text.hasSuffix("y") { text = text.dropLast() + "i" }
        if text.count > 3, text.hasSuffix("e") { text.removeLast() }
        return text.reduce(into: "") { if $0.last != $1 { $0.append($1) } }
    }

    // MARK: - Words

    private static let itemSeparators: Set<String> = ["and", "plus", "also", "then", "&"]
    /// "with" separates known foods but stays inside a new one: "toast with jam".
    private static let separators = itemSeparators.union(["with"])
    private static let articles: Set<String> = ["a", "an", "the", "some", "my", "one"]
    private static let measures: Set<String> = [
        "bowl", "bowls", "cup", "cups", "glass", "glasses", "plate", "plates", "piece", "pieces",
        "slice", "slices", "serving", "servings", "bit", "lot", "couple", "handful"
    ]
    private static let numbers: [String: Int] = [
        "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
        "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12
    ]
    private static let fillers: Set<String> = ["um", "uh", "umm", "uhh", "hmm", "er", "erm"]
    private static let openings: Set<String> = [
        "i", "we", "had", "ate", "drank", "have", "having", "just", "so", "okay", "ok", "today", "ive"
    ]
    private static let meals: Set<String> = ["breakfast", "lunch", "dinner", "snack", "snacks"]

    private static func tokens(in text: String) -> [Token] {
        text.split(whereSeparator: \.isWhitespace).flatMap { raw -> [Token] in
            let pieces = raw.split(whereSeparator: { ",.;!?".contains($0) })
            let endsClause = raw.last.map { ",.;!?".contains($0) } ?? false
            return pieces.enumerated().compactMap { index, piece in
                let word = piece.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                    .lowercased().filter { $0.isLetter || $0.isNumber || $0 == "&" }
                guard !word.isEmpty else { return nil }
                return Token(text: String(piece), word: word, sound: sound(of: word),
                             endsClause: index < pieces.count - 1 || endsClause)
            }
        }
    }

    /// Drops "um", an opening such as "for lunch I had" and a closing "for lunch".
    private static func withoutChatter(_ tokens: [Token]) -> [Token] {
        var result = tokens.filter { !fillers.contains($0.word) }[...]
        while let first = result.first {
            if first.word == "for", let next = result.dropFirst().first, meals.contains(next.word) {
                result = result.dropFirst(2)
            } else if openings.contains(first.word) {
                result = result.dropFirst()
            } else { break }
        }
        if result.count > 2, let last = result.last, meals.contains(last.word), result.dropLast().last?.word == "for" {
            result = result.dropLast(2)
        }
        return Array(result)
    }

    /// "2", "two" or the journal's own "2x" at the start of a food.
    private static func leadingCount(_ tokens: ArraySlice<Token>) -> (count: Int, length: Int)? {
        guard let first = tokens.first, tokens.count > 1 else { return nil }
        let word = first.word
        let digits = word.hasSuffix("x") ? String(word.dropLast()) : word
        guard let count = numbers[word] ?? Int(digits), (2 ... 20).contains(count),
              let next = tokens.dropFirst().first, !["percent", "up"].contains(next.word) else { return nil }
        return (count, 1)
    }

    /// Removes "three", "a", "some" or "a bowl of", returning any count above one.
    private static func strippingAmount(_ tokens: ArraySlice<Token>) -> (tokens: ArraySlice<Token>, count: Int?) {
        var rest = tokens
        var count: Int?
        while let first = rest.first, rest.count > 1 {
            if articles.contains(first.word) {
                rest = rest.dropFirst()
            } else if count == nil, let quantity = leadingCount(rest) {
                count = quantity.count
                rest = rest.dropFirst(quantity.length)
            } else if measures.contains(first.word), rest.dropFirst().first?.word == "of", rest.count > 2 {
                rest = rest.dropFirst(2)
            } else { break }
        }
        return (rest, count)
    }

    private static func newFoodName(_ tokens: ArraySlice<Token>) -> String? {
        var stripped = strippingAmount(tokens)
        while let last = stripped.tokens.last, separators.contains(last.word) { stripped.tokens.removeLast() }
        guard let first = stripped.tokens.first,
              !(stripped.tokens.count == 1 && articles.contains(first.word)) else { return nil }
        let text = stripped.tokens.map(\.text).joined(separator: " ")
        return stripped.count.map { "\($0)x \(text)" } ?? text.prefix(1).uppercased() + text.dropFirst()
    }

    private static func unique(_ items: [SpokenFood]) -> [SpokenFood] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.name.lowercased()).inserted }
    }
}
