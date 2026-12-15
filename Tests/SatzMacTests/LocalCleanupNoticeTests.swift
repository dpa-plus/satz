import SatzKit
import Testing
@testable import SatzMac

@Suite(.serialized) @MainActor
struct LocalCleanupNoticeTests {
    @Test func switchingToLocalPreviewsTheActualFallbackWithoutChangingPreferences() {
        let p = Preferences(defaults: nil)
        p.provider = .groq
        p.cleansText = true
        #expect(p.cleanupProvider == .groq)
        let preview = LocalModelCards.cleanupDestination(p)
        #expect(preview.contains("OpenRouter"))
        #expect(p.provider == .groq)
        #expect(p.cleanupProviderChoice == nil)
        p.provider = .local
        #expect(LocalModelCards.cleanupDestination(p) == preview)
        #expect(p.cleanupProvider == .openRouter)
    }

    @Test func explicitCleanupChoiceSurvivesSwitchingAndTurningItOff() {
        let p = Preferences(defaults: nil)
        p.cleanupProvider = .anthropic
        p.cleansText = true
        let saved = Language.current
        defer { Language.current = saved }
        for language in Language.allCases {
            Language.current = language
            let notice = LocalModelCards.cleanupDestination(p)
            #expect(notice.contains("Anthropic"))
            #expect(notice.contains(language == .english ? "text and vocabulary" : "Text und Wortschatz"))
        }
        p.provider = .local
        p.cleansText = false
        #expect(!LocalModelCards.cleanupDestination(p).contains("Anthropic"))
        #expect(p.cleanupProvider == .anthropic)
    }

    @Test func localServersCanBeOnOtherComputers() {
        let p = Preferences(defaults: nil)
        p.cleansText = true
        p.cleanupProvider = .apple
        #expect(LocalModelCards.cleanupDestination(p).contains("Apple"))
        for provider in [CleanupProvider.ollama, .lmStudio, .custom] {
            p.cleanupProvider = provider
            p.setCleanupAddress("http://localhost:9000/v1", for: provider)
            #expect(LocalModelCards.cleanupDestination(p).contains("Mac"))
            p.setCleanupAddress("https://speech.example.org/private-path", for: provider)
            let notice = LocalModelCards.cleanupDestination(p)
            #expect(notice.contains("speech.example.org"))
            #expect(!notice.contains("private-path"))
        }
    }
}
