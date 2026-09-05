import Foundation
import Testing
@testable import RobotVoice

@Suite struct MediaCommandTests {

    @Test("the English shapes all yield the query")
    func englishShapes() {
        #expect(MediaCommand.parse("play Gangnam Style in YouTube")?.query == "Gangnam Style")
        #expect(MediaCommand.parse("play gangam style on youtube")?.query == "gangam style")
        #expect(MediaCommand.parse("Put on some lo-fi beats on YouTube")?.query == "some lo-fi beats")
        #expect(MediaCommand.parse("play thunderstruck from youtube")?.query == "thunderstruck")
    }

    @Test("no youtube, no media command — it stays an ordinary goal")
    func requiresYouTube() {
        #expect(MediaCommand.parse("play some music") == nil)
        #expect(MediaCommand.parse("open postman and execute the top api") == nil)
    }

    @Test("youtube without a verb is not a play request")
    func requiresAVerb() {
        #expect(MediaCommand.parse("open youtube") == nil)
        #expect(MediaCommand.parse("what is youtube") == nil)
    }

    @Test("the Malayalam shape yields the query")
    func malayalam() {
        #expect(MediaCommand.parse("യൂട്യൂബിൽ ഗംഗ്നം സ്റ്റൈൽ പ്ലേ ചെയ്യൂ")?.query == "ഗംഗ്നം സ്റ്റൈൽ")
        #expect(MediaCommand.parse("യൂട്യൂബിൽ ഒരു പാട്ട് വെക്കൂ")?.query == "ഒരു പാട്ട്")
    }

    @Test("an empty query is not a command")
    func emptyQuery() {
        #expect(MediaCommand.parse("play on youtube") == nil)
        #expect(MediaCommand.parse("play  youtube") == nil)
    }
}

@Suite struct AliyaPhrasesTests {

    @Test("both languages carry the full phrase set")
    func phraseSets() {
        let english = AliyaPhrases.phrases(for: .indianEnglish)
        #expect(english.yes == "Yes?")
        #expect(english.okay("open Postman") == "Okay — open Postman.")
        #expect(english.done("it's playing") == "Done — it's playing.")

        let malayalam = AliyaPhrases.phrases(for: .malayalam)
        #expect(malayalam.yes == "എന്താണ്?")
        #expect(malayalam.okay("x").contains("ശരി"))
        #expect(malayalam.done("x").contains("കഴിഞ്ഞു"))
    }
}

@Suite struct MalayalamWakeTests {

    @Test("his name in Malayalam script wakes him")
    func malayalamScript() {
        let wake = WakeWord()
        let detection = wake.detect(in: "അലിയ യൂട്യൂബിൽ ഒരു പാട്ട് വെക്കൂ")
        #expect(detection != nil)
        #expect(detection?.command == "യൂട്യൂബിൽ ഒരു പാട്ട് വെക്കൂ")
    }

    @Test("a bare Malayalam wake waits for the command")
    func bareMalayalam() {
        #expect(WakeWord().detect(in: "അലിയ")?.isBareWake == true)
    }
}
