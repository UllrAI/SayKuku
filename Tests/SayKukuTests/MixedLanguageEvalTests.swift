import Foundation
import Testing
@testable import SayKuku

@Suite("Mixed-language fixture and rule checks")
struct MixedLanguageRuleTests {
    @Test("the fixture has 40 distinct samples, each written by the rules it measures")
    func fixtureFormat() throws {
        let data = try Data(contentsOf: MixedLanguageSample.fixtureURL)
        let objects = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(objects.count == 40)
        for object in objects {
            #expect(Set(object.keys).isSubset(of: ["spoken", "expected", "facts", "exclude"]), "\(object)")
        }

        let samples = try MixedLanguageSample.loadFixture()
        #expect(Set(samples.map(\.spoken)).count == samples.count)
        for sample in samples {
            for text in [sample.spoken, sample.expected] {
                #expect(!text.isEmpty && text == text.trimmingCharacters(in: .whitespacesAndNewlines), "\(text)")
            }
            #expect(sample.factFailures(in: sample.expected).isEmpty)
            #expect(MixedLanguageRule.violations(actual: sample.expected, expected: sample.expected).isEmpty, "\(sample.expected)")
        }
    }

    @Test("well-formatted speech can still lose a name, date, condition, unit or negation")
    func facts() throws {
        let samples = try MixedLanguageSample.loadFixture()
        for (index, phrase, error) in [
            (8, "没问题", "有问题"), (14, "她", "他"), (14, "周四", "周五"), (17, "200 MB", "1200 MB"),
            (18, "15%", "15 元"), (19, "5 楼", "十五楼"), (21, "没修", "维修"),
            (26, "可以合了", "可以喝了"), (26, "可以合了", "不可以合了"), (31, "404", "404.5")
        ] {
            let sample = samples[index - 1]
            let changed = sample.expected.replacingOccurrences(of: phrase, with: error)
            #expect(MixedLanguageRule.violations(actual: changed, expected: sample.expected).isEmpty)
            #expect(!sample.factFailures(in: changed).isEmpty)
        }
        #expect(samples[20].factFailures(in: "还有三个 bug 没有修，星期五之前搞定。").isEmpty)
        #expect(!samples[39].factFailures(in: "周三，不对，周四跟设计团队 sync 一下。").isEmpty)
        let payment = MixedLanguageSample(spoken: "给小李付五百元", expected: "给小李付 500 元。",
                                          facts: [["小李"], ["500 元", "五百元"]], exclude: nil)
        #expect(payment.factFailures(in: "付给小李五百元。").isEmpty)
        #expect(!payment.factFailures(in: "给小王付 500 元。").isEmpty)
        #expect(!payment.factFailures(in: "给小李付 1500 元。").isEmpty)
    }

    @Test("Chinese needs a space before and after English words and digits")
    func spacing() {
        #expect(MixedLanguageRule.lacksSpace("把这个PR merge 一下"))
        #expect(MixedLanguageRule.lacksSpace("下午3点"))
        #expect(MixedLanguageRule.lacksSpace("用 ChatGPT查一下"))
        #expect(!MixedLanguageRule.lacksSpace("把这个 PR merge 一下，iOS 那边"))
        #expect(!MixedLanguageRule.lacksSpace("转化率涨了 15%。"))
        #expect(!MixedLanguageRule.lacksSpace("Let's push the release to next Monday."))
    }

    @Test("English words keep the expected case and are neither dropped nor added")
    func casingAndTranslation() {
        let expected = "我用 ChatGPT 查了一下，这个 bug 在 GitHub 上已经有人提了。"
        #expect(MixedLanguageRule.hasMiscasedWord(actual: "我用 ChatGPT 查了一下，这个 bug 在 Github 上已经有人提了。", expected: expected))
        #expect(!MixedLanguageRule.hasTranslatedWord(actual: "我用 chatgpt 查了一下，这个 BUG 在 github 上已经有人提了。", expected: expected))
        #expect(MixedLanguageRule.hasTranslatedWord(actual: "我用 ChatGPT 查了一下，这个问题在 GitHub 上已经有人提了。", expected: expected))
        #expect(MixedLanguageRule.hasTranslatedWord(actual: "今天的 meeting 改到下午了。", expected: "今天的会改到下午了。"))
        #expect(!MixedLanguageRule.hasMiscasedWord(actual: "I’ll update the README.", expected: "I'll update the README."))
        #expect(!MixedLanguageRule.hasTranslatedWord(actual: "I’ll update the README.", expected: "I'll update the README."))
    }

    @Test("punctuation follows the sentence's language with no space around Chinese marks")
    func punctuation() {
        #expect(MixedLanguageRule.misplacesPunctuation("iOS 那边的 API 明天上线 。"))
        #expect(MixedLanguageRule.misplacesPunctuation("先 review ， 没问题就 approve"))
        #expect(MixedLanguageRule.misplacesPunctuation("会议室的 Wi-Fi 又断了, 你那边能连上吗?"))
        #expect(MixedLanguageRule.misplacesPunctuation("Thanks，I'll take a look."))
        #expect(!MixedLanguageRule.misplacesPunctuation("会议室的 Wi-Fi 又断了，你那边能连上吗？"))
        #expect(!MixedLanguageRule.misplacesPunctuation("把报告.pdf 发给我。"))
        #expect(!MixedLanguageRule.misplacesPunctuation("Thanks, I'll take a look this afternoon."))
    }

    @Test("violations list every broken rule in declaration order")
    func violations() {
        #expect(MixedLanguageRule.violations(actual: "把这个pr merge 一下 。", expected: "把这个 PR merge 一下。")
            == [.spacing, .casing, .punctuation])
        #expect(MixedLanguageRule.violations(actual: "把这个 PR 合并一下。", expected: "把这个 PR merge 一下。") == [.translation])
    }
}

@Suite("Mixed-language eval")
struct MixedLanguageEvalTests {
    /// Measures the prompts rather than gating on them: mismatches are reported, and only errors fail the test.
    /// The refinement pass runs as in the app; `SAYKUKU_EVAL_TWO_PASS=0` leaves it out.
    @Test("live batch dictation of the mixed-language fixture")
    func liveEval() async throws {
        guard let live = try LiveDictationEval(suite: "mixed-language", audioFolder: "eval-audio") else { return }
        let client = QwenReasoningClient()
        let samples = try MixedLanguageSample.loadFixture()
        var passed = 0
        var errors = 0
        var factMismatches = 0
        var ruleFailures: [MixedLanguageRule: Int] = [:]
        var runs: [LiveDictationEval.Dictation] = []

        for (index, sample) in samples.enumerated() {
            let (name, wav) = try live.recording(at: index, spoken: sample.spoken)

            var actual = ""
            var firstPass = ""
            var failure: String?
            do {
                // Default dictation settings, finished as the app does before writing a reply.
                let run = try await live.dictate(wav, targetApp: nil, client: client)
                runs.append(run)
                actual = run.text
                firstPass = run.firstPass + (run.fallback.map { "  (kept: \($0.rawValue))" } ?? "")
            } catch {
                failure = error.localizedDescription
            }

            let verdict: String
            if let failure {
                errors += 1
                verdict = "ERROR (\(failure))"
            } else if actual == sample.expected {
                passed += 1
                verdict = "PASS"
            } else {
                let broken = MixedLanguageRule.violations(actual: actual, expected: sample.expected)
                for rule in broken { ruleFailures[rule, default: 0] += 1 }
                let facts = sample.factFailures(in: actual)
                if !facts.isEmpty { factMismatches += 1 }
                let details = broken.map(\.rawValue) + facts
                verdict = "FAIL" + (details.isEmpty ? "" : " (\(details.joined(separator: ", ")))")
            }
            print("""
            [\(name)] \(verdict)
              spoken:   \(sample.spoken)
              expected: \(sample.expected)
              pass 1:   \(firstPass)
              actual:   \(actual)
            """)
        }

        let rate = String(format: "%.1f", Double(passed) * 100 / Double(samples.count))
        let rules = MixedLanguageRule.allCases.map { "\($0.rawValue) \(ruleFailures[$0, default: 0])" }
        print("""

        Mixed-language eval: \(passed)/\(samples.count) passed (\(rate)%), \(errors) errors
        Samples with fact mismatches: \(factMismatches)
        Rule failures: \(rules.joined(separator: ", "))
        \(LiveDictationEval.refinementSummary(runs))
        """)
        #expect(errors == 0, "Requests failed, so this run can't be compared with another")
    }
}
