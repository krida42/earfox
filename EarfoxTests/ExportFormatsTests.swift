import Foundation
import Testing
@testable import Earfox

/// Sorties exactes de l'export pour la transcription d'exemple, dans les 5 formats et les 3 versions.
@Suite("Export : sorties exactes")
struct ExportFormatsTests {
    typealias F = ExportFixtures

    private func text(_ format: ExportFormat, _ version: ExportVersion, options: ExportOptions = F.options()) throws -> String {
        let file = try F.export(format, version, source: F.source, options: options)
        #expect(file.version == version)
        #expect(file.fileName == "Point produit avec Julie.\(format.fileExtension)")
        return file.text
    }

    // MARK: - Texte

    @Test("Texte : brut, relu, propre")
    func plainText() throws {
        #expect(try text(.plainText, .raw) == """
            Julie (0:00) : Bonjour à tous, on commence.

            Speaker 2 (0:02) : Euh, oui. (rires) On a signé avec élevant labs hier.

            Julie (0:07) : [passage non transcrit 0:07–0:09] D'accord, euh parfait.

            """)
        #expect(try text(.plainText, .reviewed) == """
            Julie (0:00) : Bonjour à tous, on commence.

            Speaker 2 (0:02) : Euh, oui. (rires) On a signé avec ElevenLabs hier.

            Julie (0:07) : [passage non transcrit 0:07–0:09] D'accord, euh parfait.

            """)
        #expect(try text(.plainText, .clean) == """
            Julie (0:00) : Bonjour à tous, on commence.

            Speaker 2 (0:02) : Oui. (rires)
            On a signé avec ElevenLabs hier.

            Julie (0:07) : [passage non transcrit 0:07–0:09] D'accord… parfait.

            """)
    }

    @Test("Texte sans horodatages")
    func plainTextWithoutTimestamps() throws {
        #expect(try text(.plainText, .clean, options: F.options(timestamps: false)) == """
            Julie : Bonjour à tous, on commence.

            Speaker 2 : Oui. (rires)
            On a signé avec ElevenLabs hier.

            Julie : [passage non transcrit 0:07–0:09] D'accord… parfait.

            """)
    }

    // MARK: - Markdown

    @Test("Markdown : brut, relu, propre")
    func markdown() throws {
        #expect(try text(.markdown, .raw) == #"""
            # Point produit avec Julie

            11 décembre 2026 à 14:30 · 12\#u{202F}s · français · ElevenLabs Scribe v3

            **Julie** · 0:00

            Bonjour à tous, on commence.

            **Speaker 2** · 0:02

            Euh, oui. (rires) On a signé avec élevant labs hier.

            **Julie** · 0:07

            \[passage non transcrit 0:07–0:09\] D'accord, euh parfait.

            """#)
        #expect(try text(.markdown, .reviewed) == #"""
            # Point produit avec Julie

            11 décembre 2026 à 14:30 · 12\#u{202F}s · français · ElevenLabs Scribe v3 · relu par Claude Opus 5.5

            **Julie** · 0:00

            Bonjour à tous, on commence.

            **Speaker 2** · 0:02

            Euh, oui. (rires) On a signé avec ElevenLabs hier.

            **Julie** · 0:07

            \[passage non transcrit 0:07–0:09\] D'accord, euh parfait.

            """#)
        #expect(try text(.markdown, .clean) == #"""
            # Point produit avec Julie

            11 décembre 2026 à 14:30 · 12\#u{202F}s · français · ElevenLabs Scribe v3 · relu par Claude Opus 5.5

            **Julie** · 0:00

            Bonjour à tous, on commence.

            **Speaker 2** · 0:02

            Oui. (rires)

            On a signé avec ElevenLabs hier.

            **Julie** · 0:07

            \[passage non transcrit 0:07–0:09\] D'accord… parfait.

            """#)
    }

    @Test("Markdown sans horodatages")
    func markdownWithoutTimestamps() throws {
        let markdown = try text(.markdown, .raw, options: F.options(timestamps: false))
        #expect(markdown.contains("\n**Julie**\n\nBonjour à tous, on commence.\n"))
        #expect(markdown.contains("\n**Speaker 2**\n\nEuh, oui."))
        #expect(!markdown.contains("· 0:"))
    }

    // MARK: - SRT

    @Test("SRT : brut, relu, propre")
    func srt() throws {
        #expect(try text(.srt, .raw) == """
            1
            00:00:00,000 --> 00:00:01,900
            Julie : Bonjour à tous, on commence.

            2
            00:00:02,500 --> 00:00:06,800
            Speaker 2 : Euh, oui. (rires)
            On a signé avec élevant labs hier.

            3
            00:00:07,500 --> 00:00:09,000
            Julie : [passage non transcrit]

            4
            00:00:09,200 --> 00:00:11,500
            Julie : D'accord, euh parfait.

            """)
        #expect(try text(.srt, .reviewed) == """
            1
            00:00:00,000 --> 00:00:01,900
            Julie : Bonjour à tous, on commence.

            2
            00:00:02,500 --> 00:00:06,800
            Speaker 2 : Euh, oui. (rires)
            On a signé avec ElevenLabs hier.

            3
            00:00:07,500 --> 00:00:09,000
            Julie : [passage non transcrit]

            4
            00:00:09,200 --> 00:00:11,500
            Julie : D'accord, euh parfait.

            """)
        // Propre : le sous-titre de Speaker 2 commence au premier mot gardé, après le « Euh, » retiré.
        #expect(try text(.srt, .clean) == """
            1
            00:00:00,000 --> 00:00:01,900
            Julie : Bonjour à tous, on commence.

            2
            00:00:02,900 --> 00:00:06,800
            Speaker 2 : Oui. (rires)
            On a signé avec ElevenLabs hier.

            3
            00:00:07,500 --> 00:00:09,000
            Julie : [passage non transcrit]

            4
            00:00:09,200 --> 00:00:11,500
            Julie : D'accord… parfait.

            """)
    }

    @Test("SRT sans noms des speakers")
    func srtWithoutNames() throws {
        #expect(try text(.srt, .clean, options: F.options(speakerNames: false)) == """
            1
            00:00:00,000 --> 00:00:01,900
            Bonjour à tous, on commence.

            2
            00:00:02,900 --> 00:00:06,800
            Oui. (rires)
            On a signé avec ElevenLabs hier.

            3
            00:00:07,500 --> 00:00:09,000
            [passage non transcrit]

            4
            00:00:09,200 --> 00:00:11,500
            D'accord… parfait.

            """)
    }

    // MARK: - VTT

    @Test("VTT : brut, relu, propre")
    func vtt() throws {
        #expect(try text(.vtt, .raw) == """
            WEBVTT

            00:00:00.000 --> 00:00:01.900
            <v Julie>Bonjour à tous, on commence.

            00:00:02.500 --> 00:00:06.800
            <v Speaker 2>Euh, oui. (rires)
            On a signé avec élevant labs hier.

            00:00:07.500 --> 00:00:09.000
            <v Julie>[passage non transcrit]

            00:00:09.200 --> 00:00:11.500
            <v Julie>D'accord, euh parfait.

            """)
        #expect(try text(.vtt, .reviewed) == """
            WEBVTT

            00:00:00.000 --> 00:00:01.900
            <v Julie>Bonjour à tous, on commence.

            00:00:02.500 --> 00:00:06.800
            <v Speaker 2>Euh, oui. (rires)
            On a signé avec ElevenLabs hier.

            00:00:07.500 --> 00:00:09.000
            <v Julie>[passage non transcrit]

            00:00:09.200 --> 00:00:11.500
            <v Julie>D'accord, euh parfait.

            """)
        #expect(try text(.vtt, .clean) == """
            WEBVTT

            00:00:00.000 --> 00:00:01.900
            <v Julie>Bonjour à tous, on commence.

            00:00:02.900 --> 00:00:06.800
            <v Speaker 2>Oui. (rires)
            On a signé avec ElevenLabs hier.

            00:00:07.500 --> 00:00:09.000
            <v Julie>[passage non transcrit]

            00:00:09.200 --> 00:00:11.500
            <v Julie>D'accord… parfait.

            """)
    }

    @Test("VTT sans noms des speakers")
    func vttWithoutNames() throws {
        let vtt = try text(.vtt, .raw, options: F.options(speakerNames: false))
        #expect(vtt.hasPrefix("WEBVTT\n\n00:00:00.000 --> 00:00:01.900\nBonjour à tous, on commence.\n"))
        #expect(!vtt.contains("<v"))
    }

    // MARK: - JSON

    @Test("JSON : version propre, texte exact")
    func jsonClean() throws {
        #expect(try text(.json, .clean) == Self.cleanJSON)
    }

    @Test("JSON : versions brute et relue, tours exacts")
    func jsonRawAndReviewed() throws {
        let raw = try document(.raw)
        #expect(raw.version == .raw)
        #expect(try compact(raw.turns) == [
            #"{"end":1.9,"id":"00000000-0000-0000-0000-00000000000A","speakerID":"S1","start":0,"text":"Bonjour à tous, on commence.","words":[{"confidence":0.98,"end":0.4,"kind":"word","start":0,"text":"Bonjour"},{"end":0.6,"kind":"word","start":0.5,"text":"à"},{"end":1,"kind":"word","start":0.7,"text":"tous,"},{"end":1.3,"kind":"word","start":1.2,"text":"on"},{"end":1.9,"kind":"word","start":1.4,"text":"commence."}]}"#,
            #"{"end":6.8,"id":"00000000-0000-0000-0000-00000000000B","speakerID":"S2","start":2.5,"text":"Euh, oui. (rires) On a signé avec élevant labs hier.","words":[{"end":2.8,"kind":"word","start":2.5,"text":"Euh,"},{"end":3.2,"kind":"word","start":2.9,"text":"oui."},{"end":4,"kind":"audioEvent","start":3.3,"text":"(rires)"},{"end":4.3,"kind":"word","start":4.2,"text":"On"},{"end":4.5,"kind":"word","start":4.4,"text":"a"},{"end":5,"kind":"word","start":4.6,"text":"signé"},{"end":5.4,"kind":"word","start":5.1,"text":"avec"},{"end":5.9,"kind":"word","start":5.5,"text":"élevant"},{"end":6.3,"kind":"word","start":6,"text":"labs"},{"end":6.8,"kind":"word","start":6.4,"text":"hier."}]}"#,
            #"{"end":11.5,"id":"00000000-0000-0000-0000-00000000000C","speakerID":"S1","start":7.5,"text":"[passage non transcrit 0:07–0:09] D'accord, euh parfait.","words":[{"end":9,"kind":"untranscribed","start":7.5,"text":""},{"end":9.6,"kind":"word","start":9.2,"text":"D'accord,"},{"end":9.9,"kind":"word","start":9.7,"text":"euh"},{"end":11.5,"kind":"word","start":11,"text":"parfait."}]}"#,
        ])

        let reviewed = try document(.reviewed)
        #expect(reviewed.version == .reviewed)
        #expect(try compact(reviewed.turns)[1] ==
            #"{"end":6.8,"id":"00000000-0000-0000-0000-00000000000B","speakerID":"S2","start":2.5,"text":"Euh, oui. (rires) On a signé avec ElevenLabs hier.","words":[{"end":2.8,"kind":"word","start":2.5,"text":"Euh,"},{"end":3.2,"kind":"word","start":2.9,"text":"oui."},{"end":4,"kind":"audioEvent","start":3.3,"text":"(rires)"},{"end":4.3,"kind":"word","start":4.2,"text":"On"},{"end":4.5,"kind":"word","start":4.4,"text":"a"},{"end":5,"kind":"word","start":4.6,"text":"signé"},{"end":5.4,"kind":"word","start":5.1,"text":"avec"},{"end":6.3,"kind":"word","reviewItemID":"00000000-0000-0000-0000-0000000000C1","start":5.5,"text":"ElevenLabs"},{"end":6.8,"kind":"word","start":6.4,"text":"hier."}]}"#
        )
        #expect(reviewed.turns[0] == raw.turns[0])
        #expect(reviewed.turns[2] == raw.turns[2])

        // Recording, speakers et propositions : identiques dans les trois versions.
        let clean = try document(.clean)
        for other in [raw, reviewed] {
            #expect(other.recording == clean.recording)
            #expect(other.speakers == clean.speakers)
            #expect(other.review == clean.review)
            #expect(other.earfoxExportVersion == 1)
        }
    }

    private func document(_ version: ExportVersion) throws -> EarfoxExportDocument {
        try ExportJSON.decoder.decode(EarfoxExportDocument.self, from: try F.export(.json, version, source: F.source).data)
    }

    private func compact(_ turns: [EarfoxExportDocument.TurnInfo]) throws -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try turns.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
    }

    static let cleanJSON = """
        {
          "earfoxExportVersion" : 1,
          "recording" : {
            "createdAt" : "2026-12-11T13:30:00Z",
            "duration" : 12.4,
            "engineID" : "elevenlabs.scribe_v3",
            "engineName" : "ElevenLabs Scribe v3",
            "id" : "00000000-0000-0000-0000-0000000000AA",
            "languageCode" : "fr",
            "title" : "Point produit avec Julie"
          },
          "review" : {
            "createdAt" : "2026-12-11T13:50:00Z",
            "items" : [
              {
                "alternatives" : [

                ],
                "decision" : "pending",
                "end" : 6.3,
                "id" : "00000000-0000-0000-0000-0000000000C1",
                "inEffect" : true,
                "level" : "correction",
                "original" : "élevant labs",
                "reason" : "Nom d'entreprise.",
                "replacement" : "ElevenLabs",
                "start" : 5.5,
                "turnID" : "00000000-0000-0000-0000-00000000000B"
              },
              {
                "alternatives" : [

                ],
                "decision" : "pending",
                "end" : 6.8,
                "id" : "00000000-0000-0000-0000-0000000000C2",
                "inEffect" : false,
                "level" : "suggestion",
                "original" : "hier.",
                "reason" : "La date de signature est avant-hier.",
                "replacement" : "avant-hier.",
                "start" : 6.4,
                "turnID" : "00000000-0000-0000-0000-00000000000B"
              }
            ],
            "modelID" : "anthropic/claude-opus-5-5",
            "modelName" : "Claude Opus 5.5",
            "partial" : false
          },
          "speakers" : [
            {
              "id" : "S1",
              "isNamed" : true,
              "name" : "Julie"
            },
            {
              "id" : "S2",
              "isNamed" : false,
              "name" : "Speaker 2"
            }
          ],
          "turns" : [
            {
              "end" : 1.9,
              "id" : "00000000-0000-0000-0000-00000000000A",
              "speakerID" : "S1",
              "start" : 0,
              "text" : "Bonjour à tous, on commence.",
              "words" : [
                {
                  "confidence" : 0.98,
                  "end" : 0.4,
                  "kind" : "word",
                  "start" : 0,
                  "text" : "Bonjour"
                },
                {
                  "end" : 0.6,
                  "kind" : "word",
                  "start" : 0.5,
                  "text" : "à"
                },
                {
                  "end" : 1,
                  "kind" : "word",
                  "start" : 0.7,
                  "text" : "tous,"
                },
                {
                  "end" : 1.3,
                  "kind" : "word",
                  "start" : 1.2,
                  "text" : "on"
                },
                {
                  "end" : 1.9,
                  "kind" : "word",
                  "start" : 1.4,
                  "text" : "commence."
                }
              ]
            },
            {
              "end" : 6.8,
              "id" : "00000000-0000-0000-0000-00000000000B",
              "speakerID" : "S2",
              "start" : 2.5,
              "text" : "Oui. (rires)\\n\\nOn a signé avec ElevenLabs hier.",
              "words" : [
                {
                  "end" : 3.2,
                  "kind" : "word",
                  "start" : 2.9,
                  "text" : "Oui."
                },
                {
                  "end" : 4,
                  "kind" : "audioEvent",
                  "start" : 3.3,
                  "text" : "(rires)"
                },
                {
                  "end" : 4.3,
                  "kind" : "word",
                  "start" : 4.2,
                  "startsParagraph" : true,
                  "text" : "On"
                },
                {
                  "end" : 4.5,
                  "kind" : "word",
                  "start" : 4.4,
                  "text" : "a"
                },
                {
                  "end" : 5,
                  "kind" : "word",
                  "start" : 4.6,
                  "text" : "signé"
                },
                {
                  "end" : 5.4,
                  "kind" : "word",
                  "start" : 5.1,
                  "text" : "avec"
                },
                {
                  "end" : 6.3,
                  "kind" : "word",
                  "reviewItemID" : "00000000-0000-0000-0000-0000000000C1",
                  "start" : 5.5,
                  "text" : "ElevenLabs"
                },
                {
                  "end" : 6.8,
                  "kind" : "word",
                  "start" : 6.4,
                  "text" : "hier."
                }
              ]
            },
            {
              "end" : 11.5,
              "id" : "00000000-0000-0000-0000-00000000000C",
              "speakerID" : "S1",
              "start" : 7.5,
              "text" : "[passage non transcrit 0:07–0:09] D'accord… parfait.",
              "words" : [
                {
                  "end" : 9,
                  "kind" : "untranscribed",
                  "start" : 7.5,
                  "text" : ""
                },
                {
                  "end" : 9.9,
                  "kind" : "word",
                  "start" : 9.2,
                  "text" : "D'accord…"
                },
                {
                  "end" : 11.5,
                  "kind" : "word",
                  "start" : 11,
                  "text" : "parfait."
                }
              ]
            }
          ],
          "version" : "clean"
        }

        """
}
