import Foundation

final class Composition {
    private let session = YahRimeSession()
    private var literal = ""

    private let offersEnglishMix: Bool

    init(offersEnglishMix: Bool = true) {
        self.offersEnglishMix = offersEnglishMix
        if offersEnglishMix { EnglishMix.prewarm() }
    }

    // Valid only for the current first page. This contains native candidates,
    // not text from the host document.
    private var promotion: (index: Int, choices: [String])?
    private var isCommunityInput = false
    private var schema = "rime_ice"
    private var outputForm = RimeOutputForm.simplified
    private var segmentSession: YahRimeSession?
    private var mixedSearch: (input: String, word: String?, index: Int)?
    private var chineseSegments: [String: String] = [:]
    private var stateRevision: UInt64 = 0
    private var cachedPage: (revision: UInt64, generation: UInt64, checkedCompletion: Bool, page: YahRimeSession.CandidatePage?)?

    var spelling: String { session?.input ?? literal }
    var displaySpelling: String { session?.selectedPreedit ?? spelling }
    var hasSelectedSegment: Bool { session?.selectedPreedit != nil }
    var hasNativeCandidates: Bool { session?.hasCandidates == true }
    private var doublePinyin: Bool { schema == "yah_xiaohe" || schema == "yah_ziranma" }
    private var isFullPinyin: Bool { schema == "rime_ice" || schema == "yah_pinyin_correction" }

    struct Presentation {
        let spelling: String
        let candidates: [String]
        let following: [(index: Int, word: String)]
    }

    private struct CandidateState {
        let page: YahRimeSession.CandidatePage?
        let raw: String
        let mixed: (word: String, index: Int)?

        var choices: [String] { page?.choices ?? [] }
        var spelling: String { page?.selectedPreedit ?? raw }
        var mixedIndex: Int? { mixed.map { min($0.index, max(choices.count, 1)) } }
        var displayedCount: Int {
            let nativeCount = choices.isEmpty && !raw.isEmpty ? 1 : choices.count
            return nativeCount + (mixed == nil ? 0 : 1)
        }
    }

    private func currentPage(checkingCompletion: Bool) -> YahRimeSession.CandidatePage? {
        let generation = YahRimeSession.generation
        if let cached = cachedPage,
           cached.revision == stateRevision,
           cached.generation == generation,
           cached.checkedCompletion || !checkingCompletion {
            return cached.page
        }
        let page = session?.candidatePage(checkingCompletion: checkingCompletion)
        cachedPage = (stateRevision, generation, checkingCompletion, page)
        return page
    }

    private func candidateState() -> CandidateState {
        let input = spelling
        let canMix = offersEnglishMix && !isCommunityInput && (isFullPinyin || doublePinyin) &&
            (5...48).contains(input.utf8.count)
        let page = currentPage(checkingCompletion: canMix && mixedSearch?.input != input)
        let mixed = canMix ? mixedCandidate(for: input, page: page) : nil
        return CandidateState(page: page, raw: input, mixed: mixed)
    }

    var candidates: [String] { presentation().candidates }

    func presentation(followingLimit: Int = 0) -> Presentation {
        let state = candidateState()
        var output = state.choices.isEmpty && !state.raw.isEmpty ? [state.spelling] : state.choices
        if let promotion, promotion.choices == state.choices {
            output.insert(output.remove(at: promotion.index), at: 0)
        }
        if let mixed = state.mixed, let index = state.mixedIndex {
            output.insert(mixed.word, at: index)
        }
        var following: [(index: Int, word: String)] = []
        if followingLimit > 0, let start = state.page?.followingStart {
            following = nativeChoices(startingAt: start, limit: followingLimit).enumerated().map {
                (start + $0.offset, $0.element)
            }
        }
        return Presentation(spelling: state.spelling, candidates: output, following: following)
    }

    func useSchema(_ name: String) -> Bool {
        guard session?.useSchema(name) == true else { return false }
        isCommunityInput = false
        schema = name
        segmentSession = nil
        invalidateMixed()
        return true
    }

    func setOutputForm(_ form: RimeOutputForm) {
        session?.setOutputForm(form)
        segmentSession?.setOutputForm(form)
        if form != outputForm { invalidateMixed() }
        outputForm = form
    }

    private func bumpRevision() {
        stateRevision &+= 1
        cachedPage = nil
    }

    private func invalidateMixed() {
        promotion = nil
        mixedSearch = nil
        chineseSegments.removeAll(keepingCapacity: true)
        bumpRevision()
    }

    private func mixedCandidate(for raw: String, page: YahRimeSession.CandidatePage?) -> (word: String, index: Int)? {
        guard page?.canPageBackward != true, page?.selectedPreedit == nil else { return nil }
        let choices = page?.choices ?? []
        if mixedSearch?.input != raw {
            let whole = page?.firstCandidateIsComplete == true ? choices.first : nil
            let canMix = whole.map { word in
                // Preserve complete English and correctly spelled native Chinese candidates.
                !word.utf8.allSatisfy { $0 < 128 } && !(isFullPinyin && EnglishMix.isPinyin(raw, characters: word.count))
            } ?? true
            if canMix {
                guard let lookup = EnglishMix.shared.suggestion(raw, doublePinyin: doublePinyin, translate: chinese) else {
                    // Dictionary is still loading asynchronously; avoid caching a miss yet.
                    return nil
                }
                // Preserve a complete native interpretation (e.g. abbreviated pinyin) as the default.
                let index = whole == nil && lookup?.isCompletion == false ? 0 : 1
                mixedSearch = (raw, lookup?.text, index)
            } else {
                mixedSearch = (raw, nil, 1)
            }
        }
        guard let mixedSearch, let word = mixedSearch.word, !choices.contains(word) else { return nil }
        return (word, mixedSearch.index)
    }

    private func probeSession() -> YahRimeSession? {
        if let segmentSession { return segmentSession }
        guard let probe = YahRimeSession(), probe.useSchema(schema) else { return nil }
        probe.setOutputForm(outputForm)
        segmentSession = probe
        return probe
    }

    // The query contains only transliterated keystrokes. Reset it immediately
    // without selecting or committing anything in the disposable probe state.
    func firstContextMatch(_ code: String) -> String? {
        guard let probe = probeSession(), probe.replaceInput(code) else { return nil }
        defer { probe.reset() }
        return probe.firstCandidate
    }

    func updateContextualOrder(_ rank: ((String, [String]) -> Int?)?) {
        promotion = nil
        guard let rank, isFullPinyin, outputForm == .simplified, !isCommunityInput else { return }
        let raw = spelling
        guard (2...12).contains(raw.utf8.count),
              raw.utf8.allSatisfy({ (97...122).contains($0) }),
              EnglishMix.isPinyin(raw, characters: 2),
              let page = currentPage(checkingCompletion: true),
              !page.canPageBackward, page.selectedPreedit == nil, page.firstCandidateIsComplete else { return }
        let choices = page.choices
        guard let first = choices.first, first.count == 2,
              first.unicodeScalars.allSatisfy({ $0.properties.isIdeographic }),
              choices.dropFirst().contains(where: { $0.count == 2 }),
              let index = rank(raw, Array(choices.prefix(4))), index > 0, choices.indices.contains(index)
        else { return }
        promotion = (index, choices)
    }

    private func chinese(_ code: String) -> String? {
        if code.isEmpty { return "" }
        if let cached = chineseSegments[code] { return cached.isEmpty ? nil : cached }
        guard let probe = probeSession(), probe.replaceInput(code) else { return nil }
        let translated = probe.firstCompleteCandidate.flatMap { text -> String? in
            guard text.unicodeScalars.allSatisfy({ $0.properties.isIdeographic }) else { return nil }
            let spelled = doublePinyin ? code.utf8.count == text.count * 2 : EnglishMix.isPinyin(code, characters: text.count)
            return spelled ? text : nil
        }
        if chineseSegments.count >= 64 { chineseSegments.removeAll(keepingCapacity: true) }
        chineseSegments[code] = translated ?? ""
        return translated
    }

    func appendCommunity(_ letter: Character) -> String? {
        promotion = nil
        bumpRevision()
        isCommunityInput = true
        guard let key = letter.asciiValue, let session else { return String(letter) }
        let handled = session.processKey(Int32(key))
        let commit = session.takeCommit() ?? ""
        let result = handled ? commit : commit + String(letter)
        return result.isEmpty ? nil : result
    }

    func append(_ letter: Character) {
        promotion = nil
        bumpRevision()
        guard let key = letter.asciiValue else { return }
        if spelling.isEmpty { isCommunityInput = false }
        if let session { session.processKey(Int32(key)) }
        else { literal.append(letter) }
    }

    func page(backward: Bool) {
        promotion = nil
        bumpRevision()
        session?.pageBackward(backward)
    }

    func backspace() {
        promotion = nil
        bumpRevision()
        if let session { session.processKey(0xff08) }
        else { _ = literal.popLast() }
    }

    func clear() {
        isCommunityInput = false
        invalidateMixed()
        session?.reset()
        literal = ""
    }

    func nativeChoices(startingAt start: Int, limit: Int) -> [String] {
        session?.candidateTexts(startingAt: start, limit: limit) ?? []
    }

    private func engineIndex(for displayed: Int) -> Int {
        guard let promotion, displayed >= 0, displayed <= promotion.index else { return displayed }
        return displayed == 0 ? promotion.index : displayed - 1
    }

    func expandedChoices(startingAt start: Int, limit: Int) -> [String] {
        guard start >= 0, limit > 0 else { return [] }
        let state = candidateState()
        let insertion = state.mixedIndex
        let includesMixed = insertion.map { $0 >= start && $0 - start < limit } ?? false
        let nativeStart = start - ((insertion.map { start > $0 } ?? false) ? 1 : 0)
        let nativeLimit = limit - (includesMixed ? 1 : 0)
        let native: [String]
        if state.choices.isEmpty, state.mixed != nil {
            native = nativeStart == 0 && nativeLimit > 0 ? [state.spelling] : []
        } else {
            native = nativeChoices(startingAt: nativeStart, limit: nativeLimit)
        }
        var result = native.enumerated().map { offset, text in
            let displayed = nativeStart + offset
            guard let promotion, displayed <= promotion.index else { return text }
            return promotion.choices[engineIndex(for: displayed)]
        }
        if includesMixed, let mixed = state.mixed, let insertion, insertion - start <= result.count {
            result.insert(mixed.word, at: insertion - start)
        }
        return result
    }

    func selectExpanded(at index: Int) -> String? {
        let state = candidateState()
        var native = index
        if let mixed = state.mixed, let insertion = state.mixedIndex {
            if state.choices.isEmpty { return selectCandidate(index, state: state).commit }
            if index == insertion {
                clear()
                return mixed.word
            }
            if index > insertion { native -= 1 }
        }
        return selectNative(at: engineIndex(for: native))
    }

    func selectNative(at index: Int) -> String? {
        invalidateMixed()
        return session?.chooseAbsolute(index)
    }

    func select(_ index: Int) -> String? {
        selectCandidate(index).commit
    }

    func selectCandidate(_ index: Int) -> (handled: Bool, commit: String?) {
        selectCandidate(index, state: candidateState())
    }

    private func selectCandidate(_ index: Int, state: CandidateState) -> (handled: Bool, commit: String?) {
        guard (0..<state.displayedCount).contains(index) else { return (false, nil) }
        var native = index
        if let mixed = state.mixed, let inserted = state.mixedIndex {
            if index == inserted {
                clear()
                return (true, mixed.word)
            }
            if index > inserted { native -= 1 }
        }
        native = engineIndex(for: native)
        invalidateMixed()
        if let session, !state.choices.isEmpty {
            return (true, session.choose(native))
        }
        clear()
        return (true, state.spelling)
    }
}

// Look up English spellings from the bundled Melt English dictionaries. The Chinese
// spans still come from the user's active Rime schema (including traditionalization).
private final class EnglishMix: @unchecked Sendable {
    static let shared = EnglishMix()

    static func prewarm() {
        _ = shared
    }

    private struct Dictionary {
        let words: [String: String]
        let technical: [String]
    }

    private let lock = NSLock()
    private var loaded: Dictionary?

    private init() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let dictionary = Self.loadDictionary()
            guard let self else { return }
            self.lock.lock()
            self.loaded = dictionary
            self.lock.unlock()
        }
    }

    private func currentDictionary() -> Dictionary? {
        lock.lock()
        let current = loaded
        lock.unlock()
        return current
    }

    private static func loadDictionary() -> Dictionary {
        guard let data = Bundle.main.url(forResource: "RimeData", withExtension: nil) else {
            return Dictionary(words: [:], technical: [])
        }
        var words: [String: String] = [:]
        words.reserveCapacity(40_000)
        for name in ["en.dict.yaml", "en_ext.dict.yaml"] {
            let url = data.appendingPathComponent("en_dicts").appendingPathComponent(name)
            guard let content = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            var lineStart = content.startIndex
            let endIndex = content.endIndex
            while lineStart < endIndex {
                let lineEnd = content[lineStart..<endIndex].firstIndex(of: 10) ?? endIndex
                let row = content[lineStart..<lineEnd]
                lineStart = lineEnd < endIndex ? content.index(after: lineEnd) : endIndex
                guard !row.isEmpty, row.first != 35 else { continue }
                guard let tab = row.firstIndex(of: 9) else { continue }
                let token = row[..<tab]
                guard (3...20).contains(token.count), token.allSatisfy({
                    (65...90).contains($0) || (97...122).contains($0) || $0 == 45
                }) else { continue }
                let aliasStart = row.index(after: tab)
                let alias = row[aliasStart...].prefix(while: { $0 != 9 && $0 != 13 })
                let word = String(decoding: token, as: UTF8.self)
                let normalized = Self.key(word)
                guard normalized.utf8.count >= 3 else { continue }
                if !alias.elementsEqual(token), Self.key(String(decoding: alias, as: UTF8.self)) != normalized { continue }
                words[normalized] = word
            }
        }
        let technical = words.keys.filter { key in
            guard let word = words[key] else { return false }
            return word.dropFirst().contains(where: { $0.isUppercase }) || word.contains("-")
        }.sorted()
        return Dictionary(words: words, technical: technical)
    }

    private static func key(_ text: String) -> String {
        let lower = text.lowercased()
        return lower.utf8.contains(45) ? lower.filter { $0 != "-" } : lower
    }

    // Only one English insertion is offered per composition. Typing more letters
    // refines the existing suggestion without pushing native candidates off the page.
    // Returns nil when the dictionary is still loading asynchronously, or `.some(hit)`
    // once loaded (where `hit` may itself be nil if no English suggestion applies).
    func suggestion(_ raw: String, doublePinyin: Bool, translate: (String) -> String?) -> (text: String, isCompletion: Bool)?? {
        guard let dict = currentDictionary() else { return nil }
        guard !dict.words.isEmpty else { return .some(nil) }
        return .some(raw.utf8.withContiguousStorageIfAvailable { buffer -> (text: String, isCompletion: Bool)? in
            Self.findSuggestion(in: buffer, dict: dict, doublePinyin: doublePinyin, translate: translate)
        } ?? Array(raw.utf8).withUnsafeBufferPointer { buffer in
            Self.findSuggestion(in: buffer, dict: dict, doublePinyin: doublePinyin, translate: translate)
        })
    }

    private static func findSuggestion(in letters: UnsafeBufferPointer<UInt8>,
                                       dict: Dictionary,
                                       doublePinyin: Bool,
                                       translate: (String) -> String?) -> (text: String, isCompletion: Bool)? {
        guard letters.allSatisfy({ (97...122).contains($0) }) else { return nil }
        for length in stride(from: min(20, letters.count - 1), through: 3, by: -1) {
            for start in 0...(letters.count - length) {
                let end = start + length
                if doublePinyin && (start % 2 != 0 || (letters.count - end) % 2 != 0) { continue }
                let english = String(decoding: letters[start..<end], as: UTF8.self)
                let exact = dict.words[english]
                let word: String
                if let exact { word = exact }
                else if end == letters.count, length >= 4, let completion = completion(english, in: dict) { word = completion }
                else { continue }
                // Common syllables and their concatenations are poor evidence of an English switch.
                guard !isPinyin(letters[start..<end]) else { continue }
                if !doublePinyin && (!isPinyin(letters[..<start]) || !isPinyin(letters[end...])) { continue }
                let prefix = String(decoding: letters[..<start], as: UTF8.self)
                let suffix = String(decoding: letters[end...], as: UTF8.self)
                guard let before = translate(prefix), let after = translate(suffix) else { continue }
                return (before + word + after, exact == nil)
            }
        }
        return nil
    }

    private static func completion(_ prefix: String, in dict: Dictionary) -> String? {
        var low = 0, high = dict.technical.count
        while low < high {
            let middle = (low + high) / 2
            if dict.technical[middle] < prefix { low = middle + 1 } else { high = middle }
        }
        guard low < dict.technical.count, dict.technical[low].hasPrefix(prefix) else { return nil }
        return dict.words[dict.technical[low]]
    }

    private static func pack(_ bytes: some Sequence<UInt8>) -> UInt64 {
        var code: UInt64 = 0
        for byte in bytes { code = (code << 8) | UInt64(byte) }
        return code
    }

    // Readings from the bundled 8105 character table. Testing syllable count as
    // well as spelling excludes suggestive-but-incomplete Rime abbreviations.
    private static let packedSyllables: Set<UInt64> = Set("""
a ai an ang ao ba bai ban bang bao bei ben beng bi bian biang biao bie bin bing bo bu ca cai can cang cao ce cei cen ceng cha chai chan chang chao che chen cheng chi chong chou chu chua chuai chuan chuang chui chun chuo ci cong cou cu cuan cui cun cuo da dai dan dang dao de dei den deng di dia dian diao die ding diu dong dou du duan dui dun duo e ei en eng er fa fan fang fei fen feng fiao fo fou fu ga gai gan gang gao ge gei gen geng gong gou gu gua guai guan guang gui gun guo ha hai han hang hao he hei hen heng hong hou hu hua huai huan huang hui hun huo ji jia jian jiang jiao jie jin jing jiong jiu ju juan jue jun ka kai kan kang kao ke kei ken keng kong kou ku kua kuai kuan kuang kui kun kuo la lai lan lang lao le lei leng li lia lian liang liao lie lin ling liu lo long lou lu luan lun luo lv lve ma mai man mang mao me mei men meng mi mian miao mie min ming miu mo mou mu na nai nan nang nao ne nei nen neng ni nian niang niao nie nin ning niu nong nou nu nuan nuo nv nve o ou pa pai pan pang pao pei pen peng pi pian piao pie pin ping po pou pu qi qia qian qiang qiao qie qin qing qiong qiu qu quan que qun ran rang rao re ren reng ri rong rou ru rua ruan rui run ruo sa sai san sang sao se sen seng sha shai shan shang shao she shei shen sheng shi shou shu shua shuai shuan shuang shui shun shuo si song sou su suan sui sun suo ta tai tan tang tao te tei teng ti tian tiao tie ting tong tou tu tuan tui tun tuo wa wai wan wang wei wen weng wo wu xi xia xian xiang xiao xie xin xing xiong xiu xu xuan xue xun ya yan yang yao ye yi yin ying yo yong you yu yuan yue yun za zai zan zang zao ze zei zen zeng zha zhai zhan zhang zhao zhe zhei zhen zheng zhi zhong zhou zhu zhua zhuai zhuan zhuang zhui zhun zhuo zi zong zou zu zuan zui zun zuo
""".split(separator: " ").map { pack($0.utf8) })

    static func isPinyin(_ input: String, characters: Int? = nil) -> Bool {
        input.utf8.withContiguousStorageIfAvailable { buffer in
            isPinyin(buffer[...], characters: characters)
        } ?? Array(input.utf8).withUnsafeBufferPointer { buffer in
            isPinyin(buffer[...], characters: characters)
        }
    }

    private static func isPinyin(_ bytes: UnsafeBufferPointer<UInt8>.SubSequence, characters: Int? = nil) -> Bool {
        let count = bytes.count
        guard count < 63 else { return false }
        let base = bytes.startIndex
        // Bit n denotes a full segmentation into n syllables ending at this position.
        return withUnsafeTemporaryAllocation(of: UInt64.self, capacity: count + 1) { counts in
            counts.initialize(repeating: 0)
            counts[0] = 1
            for start in 0..<count where counts[start] != 0 {
                var code: UInt64 = 0
                let limit = min(start + 6, count)
                for end in (start + 1)...limit {
                    let b = bytes[base + end - 1]
                    guard (97...122).contains(b) else { break }
                    code = (code << 8) | UInt64(b)
                    if packedSyllables.contains(code) { counts[end] |= counts[start] << 1 }
                }
            }
            if let characters { return counts[count] & (1 << characters) != 0 }
            return counts[count] != 0
        }
    }
}
