// Standalone lossless round-trip tests for PluginDraft (JSON <-> Draft <-> Engine HeadsetPluginDryRun).
// Covers: huawei-freebuds-sound-quality.bbplugin, extraKeys preservation, LocalizedTextDraft non-flattening,
// toggle shorthand preservation, layout array preservation, broken JSON rejection with line/col,
// all 4 starter templates, and legacy command migration.
import BlueBloomEngine
import Foundation
import XCTest

final class PluginDraftTests: XCTestCase {
    func testHuaweiFreeBudsRoundTrip() {
        let huaweiJSON = """
        {
          "format": 3,
          "requires": ["controls", "frames", "choice", "importance", "backoff", "checksum.crc16-xmodem"],
          "minAppVersion": "1.2.0",
          "id": "app.bluebloom.huawei-freebuds-sound-quality",
          "version": "2.0.0",
          "name": {
            "en": "HUAWEI FreeBuds: prioritise sound quality",
            "zh-Hans": "华为 FreeBuds：音质优先"
          },
          "description": {
            "en": "Asks the earbuds to prioritise sound quality over connection stability, the setting their phone app has, so that they offer LDAC, and puts the setting in the menu. Not yet confirmed on a Mac.",
            "zh-Hans": "让耳机切换到“音质优先”（手机 App 里的那个开关），这样耳机才会提供 LDAC，并在菜单里提供这个设置。尚未在 Mac 上验证。"
          },
          "author": "Blue Bloom",
          "match": [
            { "name": "*FreeBuds*" }
          ],
          "transport": { "type": "rfcomm", "service": "spp" },
          "frames": {
            "huawei": {
              "layout": "5A {len:u16be} 00 {body} {crc:crc16-xmodem}",
              "len": { "covers": "rest" },
              "crc": { "from": 0 }
            }
          },
          "controls": [
            {
              "id": "sound-mode",
              "type": "choice",
              "provides": "huawei.sound-mode",
              "name": { "en": "Audio priority", "zh-Hans": "音频优先" },
              "options": [
                { "value": "quality", "label": { "en": "Sound quality", "zh-Hans": "音质优先" }, "bytes": "01" },
                { "value": "connection", "label": { "en": "Connection", "zh-Hans": "连接优先" }, "bytes": "00" }
              ],
              "set": { "frame": "huawei", "body": "2B A2 01 01 {bytes}" },
              "sync": "writeOnly",
              "remember": "none"
            }
          ],
          "commands": [
            {
              "name": { "en": "Prioritise sound quality", "zh-Hans": "音质优先" },
              "trigger": "beforeCodecSelection",
              "when": { "codecNotOffered": "LDAC" },
              "set": { "control": "sound-mode", "value": "quality", "wait": 0.5 },
              "then": "rereadCodecs",
              "success": { "codecOffered": "LDAC" },
              "importance": "critical",
              "retry": { "times": 1, "interval": 1, "backoff": 2 }
            }
          ]
        }
        """

        guard case .success(let draft) = PluginDraftParser.parse(huaweiJSON) else {
            XCTFail("Failed to parse huawei-freebuds-sound-quality.bbplugin")
            return
        }
        XCTAssertEqual(draft.format, 3)
        XCTAssertEqual(draft.id, "app.bluebloom.huawei-freebuds-sound-quality")
        XCTAssertEqual(draft.frames.count, 1)
        XCTAssertEqual(draft.frames[0].name, "huawei")
        XCTAssertEqual(draft.controls.count, 1)
        XCTAssertEqual(draft.controls[0].id, "sound-mode")
        XCTAssertEqual(draft.commands.count, 1)
        XCTAssertEqual(draft.commands[0].importance, .critical)
        XCTAssertTrue(draft.name.isLocalizedDictionary)
        XCTAssertEqual(draft.name.languageCount, 2)

        let serialized = PluginDraftSerializer.serialize(draft)
        let origInspect = HeadsetPluginDryRun.inspect(Data(huaweiJSON.utf8), languages: ["en"], appVersion: nil)
        let roundInspect = HeadsetPluginDryRun.inspect(Data(serialized.utf8), languages: ["en"], appVersion: nil)

        XCTAssertTrue(origInspect.valid)
        XCTAssertTrue(roundInspect.valid, "Round-tripped plugin invalid: \(roundInspect.diagnostics.map(\.message))")
        XCTAssertTrue(roundInspect.missingRequires.isEmpty)

        if let p1 = origInspect.plugin, let p2 = roundInspect.plugin {
            XCTAssertEqual(p1.identifier, p2.identifier)
            XCTAssertEqual(p1.version, p2.version)
            XCTAssertEqual(p1.controls.count, p2.controls.count)
            XCTAssertEqual(p1.commands.count, p2.commands.count)
            let c1 = HeadsetPluginDryRun.compile(p1, sequence: 0, simulatedMTU: 330, sampleNumericValues: nil)
            let c2 = HeadsetPluginDryRun.compile(p2, sequence: 0, simulatedMTU: 330, sampleNumericValues: nil)
            XCTAssertEqual(c1.commands.first?.steps.first?.hex, c2.commands.first?.steps.first?.hex)
            XCTAssertEqual(
                c1.controls.first?.samples.map { $0.steps.first?.hex },
                c2.controls.first?.samples.map { $0.steps.first?.hex }
            )
        }

        let zhInspect = HeadsetPluginDryRun.inspect(Data(serialized.utf8), languages: ["zh-Hans"], appVersion: nil)
        XCTAssertEqual(zhInspect.plugin?.name, "华为 FreeBuds：音质优先")
        XCTAssertEqual(zhInspect.plugin?.controls.first?.name, "音频优先")
    }

    func testExtraKeysAndLocalizedTextPreservation() {
        let jsonWithExtras = """
        {
          "format": 3,
          "requires": ["controls", "frames", "toggle", "linkReady", "checksum.crc16-xmodem"],
          "id": "com.example.extra-keys",
          "version": "1.0.0",
          "name": { "en": "English Title", "zh-Hans": "中文标题", "ja": "日本語タイトル" },
          "xFutureTop": { "nested": [1, 2, true] },
          "match": [{ "name": "*Test*", "xMatchMeta": "keep-me" }],
          "transport": { "type": "rfcomm", "service": "spp", "xTransportHint": 42 },
          "frames": {
            "f1": {
              "layout": ["5A", "{len:u16be}", "00", "{body}", "{crc:crc16-xmodem}"],
              "len": { "covers": "rest", "xLenNote": "ok" },
              "crc": { "from": 0, "xCrcNote": "ok" },
              "xFrameTag": "v2"
            }
          },
          "controls": [
            {
              "id": "sw",
              "type": "toggle",
              "name": { "en": "Switch", "zh-Hans": "开关" },
              "on": "01",
              "off": "00",
              "set": { "frame": "f1", "body": "2B 6C 01 01 {bytes}", "xSetExtra": true },
              "xControlExtra": "preserve"
            }
          ],
          "commands": [
            {
              "name": "Boot",
              "trigger": "linkReady",
              "steps": [{ "send": "5A 00 06", "xStepExtra": 9 }],
              "xCmdExtra": "yes"
            }
          ]
        }
        """

        guard case .success(var draft) = PluginDraftParser.parse(jsonWithExtras) else {
            XCTFail("Failed to parse jsonWithExtras")
            return
        }

        XCTAssertEqual(draft.totalExtraKeyCount, 10)
        XCTAssertTrue(draft.frames[0].layoutWasArray)
        XCTAssertTrue(draft.controls[0].usesToggleShorthand)

        // Edit primary English text and version: must NOT flatten other languages or drop extraKeys
        draft.version = "1.1.0"
        draft.name.setPrimaryText("Updated English", preferredLanguages: ["en"])
        draft.controls[0].name.setPrimaryText("Updated Switch", preferredLanguages: ["en"])

        let reserialized = PluginDraftSerializer.serialize(draft)
        for key in ["xFutureTop", "xMatchMeta", "xTransportHint", "xFrameTag", "xLenNote", "xCrcNote", "xControlExtra", "xSetExtra", "xCmdExtra", "xStepExtra"] {
            XCTAssertTrue(reserialized.contains("\"\(key)\""), "Missing preserved extra key \(key)")
        }
        XCTAssertTrue(reserialized.contains("\"zh-Hans\": \"中文标题\""))
        XCTAssertTrue(reserialized.contains("\"ja\": \"日本語タイトル\""))
        XCTAssertTrue(reserialized.contains("\"on\": \"01\""))
        XCTAssertTrue(reserialized.contains("\"off\": \"00\""))
        XCTAssertTrue(reserialized.contains("[\"5A\", \"{len:u16be}\", \"00\", \"{body}\", \"{crc:crc16-xmodem}\"]"))

        // Switching toggle from shorthand to custom labels emits options array and stays Engine-valid
        draft.controls[0].usesToggleShorthand = false
        draft.controls[0].options[1].label = .plain("Enabled")
        let withOptions = PluginDraftSerializer.serialize(draft)
        XCTAssertTrue(withOptions.contains("\"options\""))
        let inspect = HeadsetPluginDryRun.inspect(Data(withOptions.utf8), languages: ["en"], appVersion: nil)
        XCTAssertTrue(inspect.valid, "Custom toggle options invalid: \(inspect.diagnostics.map(\.message))")
    }

    func testBrokenJSONRejectionWithLineAndColumn() {
        let brokenSyntax = """
        {
          "format": 3,
          "id": "com.example.broken",
          "name": "Broken"
          "version": "1.0.0"
        }
        """
        switch PluginDraftParser.parse(brokenSyntax) {
        case .success:
            XCTFail("Broken JSON syntax must be rejected")
        case .failure(let err):
            XCTAssertEqual(err.line, 5)
            XCTAssertGreaterThan(err.column, 0)
        }

        let typeConflict = """
        {
          "format": 3,
          "id": "com.example.conflict",
          "version": "1.0.0",
          "name": "Conflict",
          "controls": 12345
        }
        """
        switch PluginDraftParser.parse(typeConflict) {
        case .success:
            XCTFail("Type conflict must be rejected")
        case .failure(let err):
            XCTAssertEqual(err.line, 6)
        }
    }

    func testStarterTemplatesAndLegacyMigration() {
        for template in PluginStudioTemplate.allCases {
            let draft = PluginDraftTemplates.make(template, idSuffix: "test01")
            let json = PluginDraftSerializer.serialize(draft)
            let inspect = HeadsetPluginDryRun.inspect(Data(json.utf8), languages: ["en"], appVersion: nil)
            XCTAssertTrue(inspect.valid, "Template \(template.rawValue) invalid: \(inspect.diagnostics.map(\.message))")
            XCTAssertTrue(inspect.missingRequires.isEmpty, "Template \(template.rawValue) missing requires: \(inspect.missingRequires)")
            guard case .success(let reparsed) = PluginDraftParser.parse(json) else {
                XCTFail("Template \(template.rawValue) failed reparse")
                continue
            }
            XCTAssertEqual(reparsed, draft, "Template \(template.rawValue) round-trip mismatch")
            XCTAssertEqual(PluginDraftSerializer.serialize(reparsed), json, "Template \(template.rawValue) serializer not idempotent")
        }

        let migrated = PluginDraftTemplates.fromLegacyCommands(
            deviceName: "Sony WH-1000XM5",
            commands: [
                (name: "Sound quality", trigger: .beforeCodecSelection, channel: 16, hex: "5A 00 06 00 2B A2 01 01 01 B5 EF", wait: 0.5, enabled: true),
                (name: "Bass boost", trigger: .button, channel: 0, hex: "5A 00 07 00 2B 49 01 01 02 FF 3C 91", wait: 0.5, enabled: true),
                (name: "Disabled", trigger: .streamStart, channel: 0, hex: "INVALID", wait: 0.5, enabled: false),
            ],
            reconnectAfterConnect: true
        )
        let migratedJSON = PluginDraftSerializer.serialize(migrated)
        let inspect = HeadsetPluginDryRun.inspect(Data(migratedJSON.utf8), languages: ["en"], appVersion: nil)
        XCTAssertTrue(inspect.valid, "Migrated legacy commands invalid: \(inspect.diagnostics.map(\.message))")
        XCTAssertEqual(inspect.plugin?.commands.count, 2)
        XCTAssertEqual(inspect.plugin?.commands.first?.afterwards, .reconnect)
        XCTAssertEqual(inspect.plugin?.commands.first?.channel, 16)

        // Bare channel guard: transport without service never emits bare channel
        var bareChannelDraft = PluginDraftTemplates.make(.quickCommand, idSuffix: "bare01")
        bareChannelDraft.transport = TransportDraft(type: "rfcomm", service: "", channel: 7)
        let bareJSON = PluginDraftSerializer.serialize(bareChannelDraft)
        XCTAssertFalse(bareJSON.contains("\"channel\""))
    }

    func testHighPrecisionFloatScaleRoundTrip() {
        // Focal Bathys EQ uses scale = 1/60 = 0.016666666666666666; %.12g or %g truncation causes 360 * scale > 6.0 + 1e-9.
        let bathysScale = 0.016666666666666666
        let json = """
        {
          "format": 3,
          "requires": ["controls", "slider"],
          "id": "com.example.bathys-eq",
          "version": "1.0.0",
          "name": "Bathys EQ",
          "controls": [
            {
              "id": "eq-62",
              "type": "slider",
              "name": "62 Hz",
              "min": -6,
              "max": 6,
              "step": 0.5,
              "unit": "dB",
              "encode": { "type": "i16le", "scale": 60 },
              "set": { "body": "01 {value}" },
              "query": {
                "body": "02",
                "reply": {
                  "match": "02 ?? ??",
                  "field": {
                    "offset": 1,
                    "type": "i16le",
                    "scale": 0.016666666666666666
                  }
                }
              }
            }
          ]
        }
        """

        guard let parsedValue = try? JSONValue.parse(json) else {
            XCTFail("JSONValue failed to parse Bathys EQ sample")
            return
        }
        let printedValue = parsedValue.prettyPrinted()
        XCTAssertTrue(printedValue.contains("0.016666666666666666"), "JSONValue truncated precision: \(printedValue)")

        guard case .success(let draft) = PluginDraftParser.parse(json) else {
            XCTFail("PluginDraftParser failed to parse Bathys EQ sample")
            return
        }
        guard let scale = draft.controls.first?.query?.reply.field.scale else {
            XCTFail("Missing decoded field.scale")
            return
        }
        XCTAssertEqual(scale, bathysScale)
        XCTAssertLessThanOrEqual(abs(360.0 * scale - 6.0), 1e-9)

        let roundTripped = PluginDraftSerializer.serialize(draft)
        guard case .success(let reparsed) = PluginDraftParser.parse(roundTripped),
              let reparsedScale = reparsed.controls.first?.query?.reply.field.scale else {
            XCTFail("Failed to reparse Bathys EQ sample")
            return
        }
        XCTAssertLessThanOrEqual(abs(360.0 * reparsedScale - 6.0), 1e-9)
        let inspect = HeadsetPluginDryRun.inspect(Data(roundTripped.utf8), languages: ["en"], appVersion: nil)
        XCTAssertTrue(inspect.valid, "Round-tripped Bathys EQ rejected by Engine: \(inspect.diagnostics.map(\.message))")
    }

    func testLargeUnsignedIntegerDoesNotTrap() {
        // 9223372036854775808 == 2^63 == Double(Int.max); converting Double(Int.max) via Int(v) traps on 64-bit Swift.
        let raw = "{\"big\": 9223372036854775808, \"huge\": 18446744073709551615}"
        guard let value = try? JSONValue.parse(raw), let entries = value.objectEntries else {
            XCTFail("JSONValue failed to parse large integers")
            return
        }
        XCTAssertNil(entries[0].1.intValue)
        XCTAssertNil(entries[0].1.int64Value)
        XCTAssertNotNil(entries[0].1.doubleValue)
        XCTAssertNil(entries[1].1.intValue)
        XCTAssertNil(entries[1].1.int64Value)
        XCTAssertNotNil(entries[1].1.doubleValue)

        // When placed in an integer-typed plugin field, must fail cleanly without trapping.
        let invalidOrderJSON = """
        {
          "format": 3,
          "id": "com.example.bigint",
          "version": "1.0.0",
          "name": "BigInt",
          "commands": [
            { "trigger": "linkReady", "order": 9223372036854775808, "steps": [{ "send": "01" }] }
          ]
        }
        """
        if case .success = PluginDraftParser.parse(invalidOrderJSON) {
            XCTFail("Overflowing integer order should be rejected cleanly")
        }

        // When placed in an extra key, must parse and re-serialize cleanly without trapping.
        let extraBigIntJSON = """
        {
          "format": 3,
          "id": "com.example.bigint-extra",
          "version": "1.0.0",
          "name": "BigInt Extra",
          "xUnsigned": 9223372036854775808,
          "commands": [
            { "trigger": "linkReady", "steps": [{ "send": "01" }] }
          ]
        }
        """
        guard case .success(let draft) = PluginDraftParser.parse(extraBigIntJSON) else {
            XCTFail("Extra key with large integer should parse cleanly")
            return
        }
        let serialized = PluginDraftSerializer.serialize(draft)
        XCTAssertTrue(serialized.contains("\"xUnsigned\""))
    }

    func testRequiresOrderEquivalenceAvoidsSpuriousRewrite() {
        let reorderedJSON = """
        {
          "format": 3,
          "requires": ["checksum.crc16-xmodem", "backoff", "importance", "choice", "frames", "controls"],
          "id": "com.example.reordered-requires",
          "version": "1.0.0",
          "name": "Reordered Requires",
          "frames": {
            "f": {
              "layout": "5A {len:u16be} 00 {body} {crc:crc16-xmodem}",
              "len": { "covers": "rest" },
              "crc": { "from": 0 }
            }
          },
          "controls": [
            {
              "id": "mode",
              "type": "choice",
              "name": "Mode",
              "options": [
                { "value": "a", "label": "A", "bytes": "01" },
                { "value": "b", "label": "B", "bytes": "02" }
              ],
              "set": { "frame": "f", "body": "01 {bytes}" }
            }
          ],
          "commands": [
            {
              "trigger": "beforeCodecSelection",
              "set": { "control": "mode", "value": "a" },
              "importance": "critical",
              "retry": { "times": 1, "interval": 1, "backoff": 2 }
            }
          ]
        }
        """
        guard case .success(let draft) = PluginDraftParser.parse(reorderedJSON) else {
            XCTFail("Failed to parse reordered requires JSON")
            return
        }
        let inspect = HeadsetPluginDryRun.inspect(Data(reorderedJSON.utf8), languages: ["en"], appVersion: nil)
        guard let plugin = inspect.plugin else {
            XCTFail("Engine failed to inspect reordered requires JSON")
            return
        }
        XCTAssertNotEqual(draft.requires, plugin.usedCapabilities, "Test fixture must have different array order")
        XCTAssertFalse(
            PluginDraft.needsRequiresSync(declared: draft.requires, hadExplicitRequires: draft.hadExplicitRequires, used: plugin.usedCapabilities),
            "Set-equivalent requires in a different order must not trigger auto-rewrite"
        )
        // Missing capability must still trigger sync
        XCTAssertTrue(
            PluginDraft.needsRequiresSync(declared: Array(draft.requires.dropFirst()), hadExplicitRequires: true, used: plugin.usedCapabilities)
        )
        // Missing explicit requires key when capabilities are used must still trigger sync
        XCTAssertTrue(
            PluginDraft.needsRequiresSync(declared: [], hadExplicitRequires: false, used: plugin.usedCapabilities)
        )
    }

    func testDuplicateIDCollisionDeduplication() {
        XCTAssertEqual(PluginDraft.makeDuplicateID(from: "com.acme.buds", existingIDs: []), "com.acme.buds-copy")
        XCTAssertEqual(
            PluginDraft.makeDuplicateID(from: "com.acme.buds", existingIDs: ["com.acme.buds", "com.acme.buds-copy"]),
            "com.acme.buds-copy-2"
        )
        XCTAssertEqual(
            PluginDraft.makeDuplicateID(
                from: "com.acme.buds",
                existingIDs: ["com.acme.buds", "com.acme.buds-copy", "com.acme.buds-copy-2"]
            ),
            "com.acme.buds-copy-3"
        )
        let longID = String(repeating: "a", count: 100)
        let dup1 = PluginDraft.makeDuplicateID(from: longID, existingIDs: [longID])
        XCTAssertEqual(dup1.count, 100)
        XCTAssertTrue(dup1.hasSuffix("-copy"))
        let dup2 = PluginDraft.makeDuplicateID(from: longID, existingIDs: [longID, dup1])
        XCTAssertEqual(dup2.count, 100)
        XCTAssertTrue(dup2.hasSuffix("-copy-2"))
        XCTAssertNotEqual(dup1, dup2)
    }

    func testRefreshControlsLosslessRoundTrip() {
        let json = """
        {
          "format": 3,
          "requires": ["controls", "choice", "slider", "action", "query"],
          "id": "com.example.refresh-controls",
          "version": "1.0.0",
          "name": "Refresh Controls",
          "controls": [
            {
              "id": "anc-mode",
              "type": "choice",
              "name": "Noise Control",
              "options": [
                { "value": "anc", "label": "ANC", "bytes": "01" },
                { "value": "transparency", "label": "Transparency", "bytes": "00" }
              ],
              "set": { "body": "10 {bytes}" },
              "query": {
                "body": "11",
                "reply": { "match": "91 ??", "field": { "offset": 1, "type": "u8" } }
              },
              "onConnect": "query"
            },
            {
              "id": "anc-level",
              "type": "choice",
              "name": "ANC Strength",
              "options": [
                { "value": "silent", "label": "Silent", "bytes": "01" },
                { "value": "soft", "label": "Soft", "bytes": "02" }
              ],
              "set": { "body": "12 {bytes}" },
              "query": {
                "body": "13",
                "reply": { "match": "93 ??", "field": { "offset": 1, "type": "u8" } }
              },
              "onConnect": "query",
              "refreshControls": ["anc-mode"]
            },
            {
              "id": "eq-1",
              "type": "slider",
              "name": "EQ 1",
              "min": -6,
              "max": 6,
              "step": 1,
              "encode": { "type": "i8" },
              "set": { "body": "20 {value}" },
              "query": {
                "body": "21",
                "reply": { "match": "A1 ??", "field": { "offset": 1, "type": "i8" } }
              }
            },
            {
              "id": "eq-reset",
              "type": "action",
              "name": "Reset EQ",
              "steps": [{ "send": "30" }],
              "refreshControls": ["eq-1", "anc-mode"]
            }
          ]
        }
        """

        guard case .success(let draft) = PluginDraftParser.parse(json) else {
            XCTFail("Failed to parse plugin with refreshControls")
            return
        }
        XCTAssertEqual(draft.controls.count, 4)
        XCTAssertEqual(draft.controls[0].refreshControls, [])
        XCTAssertEqual(draft.controls[1].refreshControls, ["anc-mode"])
        XCTAssertEqual(draft.controls[3].refreshControls, ["eq-1", "anc-mode"])
        XCTAssertGreaterThan(draft.controls[3].advancedConfiguredCount, 0)

        let serialized = PluginDraftSerializer.serialize(draft)
        XCTAssertTrue(serialized.contains("\"refreshControls\""))

        guard case .success(let reparsed) = PluginDraftParser.parse(serialized) else {
            XCTFail("Failed to reparse serialized refreshControls plugin")
            return
        }
        XCTAssertEqual(reparsed, draft)
        XCTAssertEqual(PluginDraftSerializer.serialize(reparsed), serialized)

        let inspect = HeadsetPluginDryRun.inspect(Data(serialized.utf8), languages: ["en"], appVersion: nil)
        XCTAssertTrue(inspect.valid, "Round-tripped refreshControls invalid: \(inspect.diagnostics.map(\.message))")
        XCTAssertTrue(inspect.diagnostics.isEmpty, "Unexpected diagnostics: \(inspect.diagnostics.map(\.message))")
        XCTAssertEqual(inspect.plugin?.control(withIdentifier: "anc-level")?.refreshControls, ["anc-mode"])
        XCTAssertEqual(inspect.plugin?.control(withIdentifier: "eq-reset")?.refreshControls, ["eq-1", "anc-mode"])
    }

    func testChoiceOptionLocalizedLabelsRoundTrip() {
        let json = """
        {
          "format": 3,
          "requires": ["controls", "choice"],
          "id": "com.example.localized-choice-options",
          "version": "1.0.0",
          "name": "Localized Choice Options",
          "controls": [
            {
              "id": "anc-mode",
              "type": "choice",
              "name": "Noise Control",
              "options": [
                {
                  "value": "anc",
                  "label": {
                    "en": "Noise Cancelling",
                    "zh-Hans": "主动降噪",
                    "zh-Hant": "主動降噪",
                    "ja": "ノイズキャンセリング",
                    "ko": "노이즈 캔슬링",
                    "de": "Geräuschunterdrückung",
                    "fr": "Réduction du bruit",
                    "es": "Cancelación de ruido"
                  },
                  "bytes": "01"
                },
                {
                  "value": "transparency",
                  "label": "Transparency",
                  "bytes": "00"
                }
              ],
              "set": { "body": "50 06 {bytes}" }
            }
          ]
        }
        """

        guard case .success(var draft) = PluginDraftParser.parse(json) else {
            XCTFail("Failed to parse choice control with localized option labels")
            return
        }
        XCTAssertEqual(draft.controls.count, 1)
        XCTAssertEqual(draft.controls[0].options.count, 2)
        XCTAssertEqual(draft.controls[0].options[0].label?.isLocalizedDictionary, true)
        XCTAssertEqual(draft.controls[0].options[0].label?.languageCount, 8)
        XCTAssertEqual(draft.controls[0].options[1].label?.isLocalizedDictionary, false)

        // Updating primary text on a localized option label must not flatten other languages
        draft.controls[0].options[0].label?.setPrimaryText("Active Noise Cancelling", preferredLanguages: ["en"])
        XCTAssertEqual(draft.controls[0].options[0].label?.languageCount, 8)

        // Upgrading a plain option label to a dictionary and adding a custom BCP-47 tag
        draft.controls[0].options[1].label?.upgradeToLocalized()
        if case .localized(var entries) = draft.controls[0].options[1].label {
            entries.append(LocalizedTextEntry(language: "zh-Hans", text: "通透模式"))
            entries.append(LocalizedTextEntry(language: "pt-BR", text: "Transparência"))
            draft.controls[0].options[1].label = .localized(entries)
        } else {
            XCTFail("Expected localized dictionary after upgradeToLocalized()")
        }

        let serialized = PluginDraftSerializer.serialize(draft)
        guard case .success(let reparsed) = PluginDraftParser.parse(serialized) else {
            XCTFail("Failed to reparse localized choice options")
            return
        }
        XCTAssertEqual(reparsed, draft)
        XCTAssertEqual(PluginDraftSerializer.serialize(reparsed), serialized)

        let jaInspect = HeadsetPluginDryRun.inspect(Data(serialized.utf8), languages: ["ja"], appVersion: nil)
        XCTAssertTrue(jaInspect.valid, "Japanese inspect invalid: \(jaInspect.diagnostics.map(\.message))")
        XCTAssertEqual(jaInspect.plugin?.controls.first?.options.first?.label, "ノイズキャンセリング")

        let ptInspect = HeadsetPluginDryRun.inspect(Data(serialized.utf8), languages: ["pt-BR"], appVersion: nil)
        XCTAssertTrue(ptInspect.valid)
        XCTAssertEqual(ptInspect.plugin?.controls.first?.options.last?.label, "Transparência")

        let enInspect = HeadsetPluginDryRun.inspect(Data(serialized.utf8), languages: ["en"], appVersion: nil)
        XCTAssertEqual(enInspect.plugin?.controls.first?.options.first?.label, "Active Noise Cancelling")
    }
}
