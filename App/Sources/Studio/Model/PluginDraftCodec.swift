// Bidirectional lossless parser (JSON -> PluginDraft), canonical pretty serializer (PluginDraft -> JSON),
// starter templates, and legacy hand-written command migration.
import BlueBloomEngine
import Foundation

struct PluginDraftParseError: Error, Equatable {
    let message: String
    let line: Int
    let column: Int
}

// MARK: - Parser (JSON -> PluginDraft)

enum PluginDraftParser {
    static func parse(_ text: String) -> Result<PluginDraft, PluginDraftParseError> {
        let rootValue: JSONValue
        do {
            rootValue = try JSONValue.parse(text)
        } catch let err as JSONValue.ParseError {
            return .failure(PluginDraftParseError(message: err.message, line: err.line, column: err.column))
        } catch {
            return .failure(PluginDraftParseError(message: error.localizedDescription, line: 1, column: 1))
        }

        guard let entries = rootValue.objectEntries else {
            return .failure(PluginDraftParseError(message: "Plugin root must be a JSON object.", line: 1, column: 1))
        }

        do {
            let draft = try decodePlugin(entries, sourceText: text)
            return .success(draft)
        } catch let err as PluginDraftParseError {
            return .failure(err)
        } catch {
            return .failure(PluginDraftParseError(message: error.localizedDescription, line: 1, column: 1))
        }
    }

    private static func lineForKey(_ key: String, in text: String) -> Int {
        let needle = "\"\(key)\""
        for (idx, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if line.contains(needle) { return idx + 1 }
        }
        return 1
    }

    private static func fail(_ message: String, key: String? = nil, in text: String) -> PluginDraftParseError {
        let line = key.map { lineForKey($0, in: text) } ?? 1
        return PluginDraftParseError(message: message, line: line, column: 1)
    }

    private static func decodePlugin(_ entries: [(String, JSONValue)], sourceText: String) throws -> PluginDraft {
        var draft = PluginDraft()
        draft.id = ""
        draft.version = ""
        draft.name = .plain("")
        var extras: [(String, JSONValue)] = []

        for (key, value) in entries {
            switch key {
            case "format":
                guard let n = value.intValue else {
                    throw fail("\"format\" must be an integer.", key: "format", in: sourceText)
                }
                draft.format = n
            case "requires":
                guard let arr = value.arrayValue else {
                    throw fail("\"requires\" must be an array of strings.", key: "requires", in: sourceText)
                }
                var reqs: [String] = []
                for item in arr {
                    guard let s = item.stringValue else {
                        throw fail("\"requires\" entries must be strings.", key: "requires", in: sourceText)
                    }
                    reqs.append(s)
                }
                draft.requires = reqs
                draft.hadExplicitRequires = true
            case "minAppVersion":
                guard let s = value.stringValue else {
                    throw fail("\"minAppVersion\" must be a string.", key: "minAppVersion", in: sourceText)
                }
                draft.minAppVersion = s
            case "id":
                guard let s = value.stringValue else {
                    throw fail("\"id\" must be a string.", key: "id", in: sourceText)
                }
                draft.id = s
            case "version":
                guard let s = value.stringValue else {
                    throw fail("\"version\" must be a string.", key: "version", in: sourceText)
                }
                draft.version = s
            case "name":
                draft.name = try decodeLocalizedText(value, key: "name", in: sourceText)
            case "description":
                draft.description = try decodeLocalizedText(value, key: "description", in: sourceText)
            case "author":
                guard let s = value.stringValue else {
                    throw fail("\"author\" must be a string.", key: "author", in: sourceText)
                }
                draft.author = s
            case "homepage":
                guard let s = value.stringValue else {
                    throw fail("\"homepage\" must be a string.", key: "homepage", in: sourceText)
                }
                draft.homepage = s
            case "match":
                guard let arr = value.arrayValue else {
                    throw fail("\"match\" must be an array of rule objects.", key: "match", in: sourceText)
                }
                draft.matches = try arr.map { try decodeMatchRule($0, in: sourceText) }
            case "transport":
                draft.transport = try decodeTransport(value, in: sourceText)
            case "frames":
                guard let obj = value.objectEntries else {
                    throw fail("\"frames\" must be an object mapping frame names to definitions.", key: "frames", in: sourceText)
                }
                draft.frames = try obj.map { try decodeFrame(name: $0.0, value: $0.1, in: sourceText) }
            case "controls":
                guard let arr = value.arrayValue else {
                    throw fail("\"controls\" must be an array of control objects.", key: "controls", in: sourceText)
                }
                draft.controls = try arr.map { try decodeControl($0, in: sourceText) }
            case "commands":
                guard let arr = value.arrayValue else {
                    throw fail("\"commands\" must be an array of command objects.", key: "commands", in: sourceText)
                }
                draft.commands = try arr.map { try decodeCommand($0, in: sourceText) }
            default:
                extras.append((key, value))
            }
        }
        draft.extraKeys = ExtraKeyList(extras)
        return draft
    }

    private static func decodeLocalizedText(_ value: JSONValue, key: String, in text: String) throws -> LocalizedTextDraft {
        if let s = value.stringValue {
            return .plain(s)
        }
        if let pairs = value.objectEntries {
            var entries: [LocalizedTextEntry] = []
            for (lang, val) in pairs {
                guard let str = val.stringValue else {
                    throw fail("\"\(key).\(lang)\" must be a string.", key: key, in: text)
                }
                entries.append(LocalizedTextEntry(language: lang, text: str))
            }
            return .localized(entries)
        }
        throw fail("\"\(key)\" must be a string or a language dictionary.", key: key, in: text)
    }

    private static func decodeMatchRule(_ value: JSONValue, in text: String) throws -> MatchRuleDraft {
        guard let pairs = value.objectEntries else {
            throw fail("Each \"match\" rule must be an object.", key: "match", in: text)
        }
        var rule = MatchRuleDraft()
        var extras: [(String, JSONValue)] = []
        for (k, v) in pairs {
            switch k {
            case "vendorId":
                if let s = v.stringValue {
                    rule.vendorIdHex = s
                    rule.vendorIdWasNumber = false
                } else if let n = v.intValue {
                    rule.vendorIdHex = String(format: "0x%04X", n)
                    rule.vendorIdWasNumber = true
                } else {
                    throw fail("\"match.vendorId\" must be a string or integer.", key: "vendorId", in: text)
                }
            case "productId":
                if let s = v.stringValue {
                    rule.productIdHex = s
                    rule.productIdWasNumber = false
                } else if let n = v.intValue {
                    rule.productIdHex = String(format: "0x%04X", n)
                    rule.productIdWasNumber = true
                } else {
                    throw fail("\"match.productId\" must be a string or integer.", key: "productId", in: text)
                }
            case "name":
                guard let s = v.stringValue else {
                    throw fail("\"match.name\" must be a string.", key: "name", in: text)
                }
                rule.namePattern = s
            default:
                extras.append((k, v))
            }
        }
        rule.extraKeys = ExtraKeyList(extras)
        return rule
    }

    private static func decodeTransport(_ value: JSONValue, in text: String) throws -> TransportDraft {
        guard let pairs = value.objectEntries else {
            throw fail("\"transport\" must be an object.", key: "transport", in: text)
        }
        var transport = TransportDraft(type: "rfcomm", service: "", channel: nil)
        var extras: [(String, JSONValue)] = []
        for (k, v) in pairs {
            switch k {
            case "type":
                guard let s = v.stringValue else {
                    throw fail("\"transport.type\" must be a string.", key: "transport", in: text)
                }
                transport.type = s
            case "service":
                guard let s = v.stringValue else {
                    throw fail("\"transport.service\" must be a string.", key: "service", in: text)
                }
                transport.service = s
            case "channel":
                guard let n = v.intValue else {
                    throw fail("\"transport.channel\" must be an integer.", key: "channel", in: text)
                }
                transport.channel = n
            default:
                extras.append((k, v))
            }
        }
        transport.extraKeys = ExtraKeyList(extras)
        return transport
    }

    private static func decodeFrame(name: String, value: JSONValue, in text: String) throws -> FrameTemplateDraft {
        guard let pairs = value.objectEntries else {
            throw fail("Frame \"\(name)\" must be an object.", key: name, in: text)
        }
        var frame = FrameTemplateDraft(name: name, layout: "")
        var extras: [(String, JSONValue)] = []
        for (k, v) in pairs {
            switch k {
            case "layout":
                if let s = v.stringValue {
                    frame.layout = s
                    frame.layoutWasArray = false
                } else if let arr = v.arrayValue {
                    var words: [String] = []
                    for item in arr {
                        guard let w = item.stringValue else {
                            throw fail("Frame \"\(name)\" layout array entries must be strings.", key: "layout", in: text)
                        }
                        words.append(w)
                    }
                    frame.layout = words.joined(separator: " ")
                    frame.layoutWasArray = true
                } else {
                    throw fail("Frame \"\(name)\" layout must be a string or string array.", key: "layout", in: text)
                }
            case "len":
                guard let lenPairs = v.objectEntries else {
                    throw fail("Frame \"\(name).len\" must be an object.", key: "len", in: text)
                }
                var lenExtras: [(String, JSONValue)] = []
                for (lk, lv) in lenPairs {
                    switch lk {
                    case "covers":
                        guard let s = lv.stringValue, let opt = LengthCoversOption(rawValue: s) else {
                            throw fail("Frame \"\(name).len.covers\" must be rest, body, or all.", key: "covers", in: text)
                        }
                        frame.lenCovers = opt
                    case "adjust":
                        guard let n = lv.intValue else {
                            throw fail("Frame \"\(name).len.adjust\" must be an integer.", key: "adjust", in: text)
                        }
                        frame.lenAdjust = n
                    default:
                        lenExtras.append((lk, lv))
                    }
                }
                frame.lenExtraKeys = ExtraKeyList(lenExtras)
            case "crc":
                guard let crcPairs = v.objectEntries else {
                    throw fail("Frame \"\(name).crc\" must be an object.", key: "crc", in: text)
                }
                var crcExtras: [(String, JSONValue)] = []
                for (ck, cv) in crcPairs {
                    switch ck {
                    case "from":
                        guard let n = cv.intValue else {
                            throw fail("Frame \"\(name).crc.from\" must be an integer.", key: "from", in: text)
                        }
                        frame.crcFrom = n
                    default:
                        crcExtras.append((ck, cv))
                    }
                }
                frame.crcExtraKeys = ExtraKeyList(crcExtras)
            default:
                extras.append((k, v))
            }
        }
        frame.extraKeys = ExtraKeyList(extras)
        return frame
    }

    private static func decodeControl(_ value: JSONValue, in text: String) throws -> ControlDraft {
        guard let pairs = value.objectEntries else {
            throw fail("Each control must be an object.", key: "controls", in: text)
        }
        var control = ControlDraft()
        control.id = ""
        control.name = .plain("")
        control.options = []
        control.usesToggleShorthand = false
        control.write = nil
        control.query = nil
        control.step = nil
        var toggleOnHex: String?
        var toggleOffHex: String?
        var hasExplicitOptions = false
        var extras: [(String, JSONValue)] = []

        for (k, v) in pairs {
            switch k {
            case "id":
                guard let s = v.stringValue else { throw fail("Control \"id\" must be a string.", key: "controls", in: text) }
                control.id = s
            case "type":
                guard let s = v.stringValue, let kind = parseControlKind(s) else {
                    throw fail("Control \"type\" must be toggle, choice, slider, stepper, or action.", key: "type", in: text)
                }
                control.kind = kind
            case "name":
                control.name = try decodeLocalizedText(v, key: "name", in: text)
            case "icon":
                guard let s = v.stringValue else { throw fail("Control \"icon\" must be a string.", key: "icon", in: text) }
                control.icon = s
            case "provides":
                guard let s = v.stringValue else { throw fail("Control \"provides\" must be a string.", key: "provides", in: text) }
                control.provides = s
            case "transport":
                control.transport = try decodeTransport(v, in: text)
            case "on":
                guard let s = v.stringValue else { throw fail("Toggle \"on\" must be a hex string.", key: "on", in: text) }
                toggleOnHex = s
            case "off":
                guard let s = v.stringValue else { throw fail("Toggle \"off\" must be a hex string.", key: "off", in: text) }
                toggleOffHex = s
            case "options":
                guard let arr = v.arrayValue else { throw fail("Control \"options\" must be an array.", key: "options", in: text) }
                hasExplicitOptions = true
                control.options = try arr.map { try decodeControlOption($0, in: text) }
            case "min":
                guard let n = v.doubleValue else { throw fail("Control \"min\" must be a number.", key: "min", in: text) }
                control.min = n
            case "max":
                guard let n = v.doubleValue else { throw fail("Control \"max\" must be a number.", key: "max", in: text) }
                control.max = n
            case "step":
                guard let n = v.doubleValue else { throw fail("Control \"step\" must be a number.", key: "step", in: text) }
                control.step = n
            case "unit":
                guard let s = v.stringValue else { throw fail("Control \"unit\" must be a string.", key: "unit", in: text) }
                control.unit = s
            case "encode":
                control.encode = try decodeValueEncoding(v, in: text)
            case "set":
                control.write = try decodeControlWrite(v, in: text)
            case "query":
                control.query = try decodeControlQuery(v, in: text)
            case "sync":
                guard let s = v.stringValue, let opt = ControlSyncOption(rawValue: s) else {
                    throw fail("Control \"sync\" must be query or writeOnly.", key: "sync", in: text)
                }
                control.sync = opt
            case "readback":
                guard let s = v.stringValue, let opt = ControlReadbackOption(rawValue: s) else {
                    throw fail("Control \"readback\" must be afterSet or none.", key: "readback", in: text)
                }
                control.readback = opt
            case "remember":
                guard let s = v.stringValue, let opt = ControlRememberOption(rawValue: s) else {
                    throw fail("Control \"remember\" must be none or device.", key: "remember", in: text)
                }
                control.remember = opt
            case "onConnect":
                guard let s = v.stringValue, let opt = ControlOnConnectOption(rawValue: s) else {
                    throw fail("Control \"onConnect\" must be query, restore, or nothing.", key: "onConnect", in: text)
                }
                control.onConnect = opt
            case "confirm":
                control.confirm = try decodeLocalizedText(v, key: "confirm", in: text)
            case "steps":
                guard let arr = v.arrayValue else { throw fail("Action \"steps\" must be an array.", key: "steps", in: text) }
                control.actionSteps = try arr.map { try decodeStep($0, in: text) }
            case "refreshControls":
                guard let arr = v.arrayValue else {
                    throw fail("Control \"refreshControls\" must be an array of control IDs.", key: "refreshControls", in: text)
                }
                var targets: [String] = []
                for item in arr {
                    guard let s = item.stringValue else {
                        throw fail("Control \"refreshControls\" entries must be strings.", key: "refreshControls", in: text)
                    }
                    targets.append(s)
                }
                control.refreshControls = targets
            default:
                extras.append((k, v))
            }
        }

        if control.kind == .toggle && !hasExplicitOptions && (toggleOnHex != nil || toggleOffHex != nil) {
            control.usesToggleShorthand = true
            control.options = [
                ControlOptionDraft(value: "off", label: nil, bytesHex: toggleOffHex ?? ""),
                ControlOptionDraft(value: "on", label: nil, bytesHex: toggleOnHex ?? ""),
            ]
        } else {
            if let onHex = toggleOnHex { extras.append(("on", .string(onHex))) }
            if let offHex = toggleOffHex { extras.append(("off", .string(offHex))) }
        }

        control.extraKeys = ExtraKeyList(extras)
        return control
    }

    private static func decodeControlOption(_ value: JSONValue, in text: String) throws -> ControlOptionDraft {
        guard let pairs = value.objectEntries else {
            throw fail("Each control option must be an object.", key: "options", in: text)
        }
        var opt = ControlOptionDraft()
        var extras: [(String, JSONValue)] = []
        for (k, v) in pairs {
            switch k {
            case "value":
                guard let s = v.stringValue else { throw fail("Option \"value\" must be a string.", key: "options", in: text) }
                opt.value = s
            case "label":
                opt.label = try decodeLocalizedText(v, key: "label", in: text)
            case "bytes":
                guard let s = v.stringValue else { throw fail("Option \"bytes\" must be a hex string.", key: "options", in: text) }
                opt.bytesHex = s
            default:
                extras.append((k, v))
            }
        }
        opt.extraKeys = ExtraKeyList(extras)
        return opt
    }

    private static func decodeValueEncoding(_ value: JSONValue, in text: String) throws -> ValueEncodingDraft {
        guard let pairs = value.objectEntries else {
            throw fail("\"encode\" must be an object.", key: "encode", in: text)
        }
        var enc = ValueEncodingDraft()
        var extras: [(String, JSONValue)] = []
        for (k, v) in pairs {
            switch k {
            case "type":
                guard let s = v.stringValue, let t = IntegerTypeOption(rawValue: s) else {
                    throw fail("\"encode.type\" must be a supported integer type (u8..u32be).", key: "encode", in: text)
                }
                enc.type = t
            case "scale":
                guard let n = v.doubleValue else { throw fail("\"encode.scale\" must be a number.", key: "encode", in: text) }
                enc.scale = n
            case "offset":
                guard let n = v.doubleValue else { throw fail("\"encode.offset\" must be a number.", key: "encode", in: text) }
                enc.offset = n
            case "map":
                guard let mapPairs = v.objectEntries else {
                    throw fail("\"encode.map\" must be an object.", key: "encode", in: text)
                }
                var entries: [EncodeMapEntryDraft] = []
                for (mk, mv) in mapPairs {
                    guard let s = mv.stringValue else {
                        throw fail("\"encode.map\" values must be hex strings.", key: "encode", in: text)
                    }
                    entries.append(EncodeMapEntryDraft(key: mk, hex: s))
                }
                enc.map = entries
            default:
                extras.append((k, v))
            }
        }
        enc.extraKeys = ExtraKeyList(extras)
        return enc
    }

    private static func decodeControlWrite(_ value: JSONValue, in text: String) throws -> ControlWriteDraft {
        guard let pairs = value.objectEntries else {
            throw fail("Control \"set\" must be an object.", key: "set", in: text)
        }
        var write = ControlWriteDraft()
        var extras: [(String, JSONValue)] = []
        for (k, v) in pairs {
            switch k {
            case "frame":
                guard let s = v.stringValue else { throw fail("\"set.frame\" must be a string.", key: "set", in: text) }
                write.frameName = s
            case "body":
                guard let s = v.stringValue else { throw fail("\"set.body\" must be a string.", key: "set", in: text) }
                write.body = s
            case "ack":
                write.ack = try decodeAck(v, in: text)
            default:
                extras.append((k, v))
            }
        }
        write.extraKeys = ExtraKeyList(extras)
        return write
    }

    private static func decodeAck(_ value: JSONValue, in text: String) throws -> AckDraft {
        guard let pairs = value.objectEntries else {
            throw fail("\"ack\" must be an object.", key: "ack", in: text)
        }
        var ack = AckDraft()
        var extras: [(String, JSONValue)] = []
        for (k, v) in pairs {
            switch k {
            case "match":
                guard let s = v.stringValue else { throw fail("\"ack.match\" must be a string.", key: "ack", in: text) }
                ack.match = s
            case "nack":
                guard let s = v.stringValue else { throw fail("\"ack.nack\" must be a string.", key: "ack", in: text) }
                ack.nack = s
            case "timeout":
                guard let n = v.doubleValue else { throw fail("\"ack.timeout\" must be a number.", key: "ack", in: text) }
                ack.timeout = n
            default:
                extras.append((k, v))
            }
        }
        ack.extraKeys = ExtraKeyList(extras)
        return ack
    }

    private static func decodeControlQuery(_ value: JSONValue, in text: String) throws -> ControlQueryDraft {
        guard let pairs = value.objectEntries else {
            throw fail("Control \"query\" must be an object.", key: "query", in: text)
        }
        var query = ControlQueryDraft()
        var extras: [(String, JSONValue)] = []
        for (k, v) in pairs {
            switch k {
            case "frame":
                guard let s = v.stringValue else { throw fail("\"query.frame\" must be a string.", key: "query", in: text) }
                query.frameName = s
            case "body":
                guard let s = v.stringValue else { throw fail("\"query.body\" must be a string.", key: "query", in: text) }
                query.body = s
            case "reply":
                query.reply = try decodeReply(v, in: text)
            default:
                extras.append((k, v))
            }
        }
        query.extraKeys = ExtraKeyList(extras)
        return query
    }

    private static func decodeReply(_ value: JSONValue, in text: String) throws -> ReplyDraft {
        guard let pairs = value.objectEntries else {
            throw fail("\"reply\" must be an object.", key: "reply", in: text)
        }
        var reply = ReplyDraft()
        var extras: [(String, JSONValue)] = []
        for (k, v) in pairs {
            switch k {
            case "match":
                guard let s = v.stringValue else { throw fail("\"reply.match\" must be a string.", key: "reply", in: text) }
                reply.match = s
            case "nack":
                guard let s = v.stringValue else { throw fail("\"reply.nack\" must be a string.", key: "reply", in: text) }
                reply.nack = s
            case "timeout":
                guard let n = v.doubleValue else { throw fail("\"reply.timeout\" must be a number.", key: "reply", in: text) }
                reply.timeout = n
            case "field":
                reply.field = try decodeValueField(v, in: text)
            default:
                extras.append((k, v))
            }
        }
        reply.extraKeys = ExtraKeyList(extras)
        return reply
    }

    private static func decodeValueField(_ value: JSONValue, in text: String) throws -> ValueFieldDraft {
        guard let pairs = value.objectEntries else {
            throw fail("\"reply.field\" must be an object.", key: "field", in: text)
        }
        var field = ValueFieldDraft()
        var extras: [(String, JSONValue)] = []
        for (k, v) in pairs {
            switch k {
            case "offset":
                guard let n = v.intValue else { throw fail("\"field.offset\" must be an integer.", key: "field", in: text) }
                field.offset = n
            case "type":
                guard let s = v.stringValue, let t = IntegerTypeOption(rawValue: s) else {
                    throw fail("\"field.type\" must be a supported integer type.", key: "field", in: text)
                }
                field.type = t
            case "mask":
                if let n = v.int64Value {
                    field.maskHex = String(format: "0x%X", n)
                    field.maskWasNumber = true
                } else {
                    throw fail("\"field.mask\" must be an integer.", key: "field", in: text)
                }
            case "shift":
                guard let n = v.intValue else { throw fail("\"field.shift\" must be an integer.", key: "field", in: text) }
                field.shift = n
            case "scale":
                guard let n = v.doubleValue else { throw fail("\"field.scale\" must be a number.", key: "field", in: text) }
                field.scale = n
            case "valueOffset":
                guard let n = v.doubleValue else { throw fail("\"field.valueOffset\" must be a number.", key: "field", in: text) }
                field.valueOffset = n
            case "map":
                guard let mapPairs = v.objectEntries else {
                    throw fail("\"field.map\" must be an object.", key: "field", in: text)
                }
                var entries: [FieldMapEntryDraft] = []
                for (mk, mv) in mapPairs {
                    if let s = mv.stringValue {
                        entries.append(FieldMapEntryDraft(rawKey: mk, valueText: s, valueIsNumber: false))
                    } else if let n = mv.doubleValue {
                        entries.append(FieldMapEntryDraft(rawKey: mk, valueText: JSONValue.formatNumber(n), valueIsNumber: true))
                    } else {
                        throw fail("\"field.map\" values must be strings or numbers.", key: "field", in: text)
                    }
                }
                field.map = entries
            default:
                extras.append((k, v))
            }
        }
        field.extraKeys = ExtraKeyList(extras)
        return field
    }

    private static func decodeStep(_ value: JSONValue, in text: String) throws -> CommandStepDraft {
        guard let pairs = value.objectEntries else {
            throw fail("Each step must be an object.", key: "steps", in: text)
        }
        var sendVal: JSONValue?
        var waitVal: Double?
        var expectVal: String?
        var timeoutVal: Double?
        var onFailVal: StepOnFailOption?
        var nackVal = ""
        var extras: [(String, JSONValue)] = []

        for (k, v) in pairs {
            switch k {
            case "send":
                sendVal = v
            case "wait":
                guard let n = v.doubleValue else { throw fail("Step \"wait\" must be a number.", key: "wait", in: text) }
                waitVal = n
            case "expect":
                guard let s = v.stringValue else { throw fail("Step \"expect\" must be a pattern string.", key: "expect", in: text) }
                expectVal = s
            case "timeout":
                guard let n = v.doubleValue else { throw fail("Step \"timeout\" must be a number.", key: "timeout", in: text) }
                timeoutVal = n
            case "onFail":
                guard let s = v.stringValue, let opt = StepOnFailOption(rawValue: s) else {
                    throw fail("Step \"onFail\" must be stop or continue.", key: "onFail", in: text)
                }
                onFailVal = opt
            case "nack":
                guard let s = v.stringValue else { throw fail("Step \"nack\" must be a pattern string.", key: "nack", in: text) }
                nackVal = s
            default:
                extras.append((k, v))
            }
        }

        if let sendVal {
            if let hex = sendVal.stringValue {
                return CommandStepDraft(kind: .sendHex(hex), extraKeys: ExtraKeyList(extras))
            }
            if let sendPairs = sendVal.objectEntries {
                var frameName = ""
                var body = ""
                var sendExtras: [(String, JSONValue)] = []
                for (sk, sv) in sendPairs {
                    switch sk {
                    case "frame":
                        guard let s = sv.stringValue else { throw fail("Step \"send.frame\" must be a string.", key: "send", in: text) }
                        frameName = s
                    case "body":
                        guard let s = sv.stringValue else { throw fail("Step \"send.body\" must be a string.", key: "send", in: text) }
                        body = s
                    default:
                        sendExtras.append((sk, sv))
                    }
                }
                return CommandStepDraft(kind: .sendFrame(frameName: frameName, body: body, extraKeys: ExtraKeyList(sendExtras)),
                                        extraKeys: ExtraKeyList(extras))
            }
            throw fail("Step \"send\" must be a hex string or a {frame, body} object.", key: "send", in: text)
        }
        if let waitVal {
            return CommandStepDraft(kind: .wait(waitVal), extraKeys: ExtraKeyList(extras))
        }
        if let expectVal {
            return CommandStepDraft(kind: .expect(pattern: expectVal, timeout: timeoutVal, onFail: onFailVal, nack: nackVal),
                                    extraKeys: ExtraKeyList(extras))
        }
        throw fail("Step must contain one of \"send\", \"wait\", or \"expect\".", key: "steps", in: text)
    }

    private static func decodeCommand(_ value: JSONValue, in text: String) throws -> CommandDraft {
        guard let pairs = value.objectEntries else {
            throw fail("Each command must be an object.", key: "commands", in: text)
        }
        var cmd = CommandDraft()
        cmd.body = .steps([])
        var hasSteps = false
        var hasSet = false
        var extras: [(String, JSONValue)] = []

        for (k, v) in pairs {
            switch k {
            case "name":
                cmd.name = try decodeLocalizedText(v, key: "name", in: text)
            case "trigger":
                guard let s = v.stringValue else { throw fail("Command \"trigger\" must be a string.", key: "trigger", in: text) }
                var trigger = HeadsetCommandTrigger.button
                guard HeadsetCommand.getTrigger(&trigger, named: s) else {
                    throw fail("Unknown command trigger \"\(s)\".", key: "trigger", in: text)
                }
                cmd.trigger = trigger
            case "icon":
                guard let s = v.stringValue else { throw fail("Command \"icon\" must be a string.", key: "icon", in: text) }
                cmd.icon = s
            case "group":
                guard let s = v.stringValue else { throw fail("Command \"group\" must be a string.", key: "group", in: text) }
                cmd.group = s
            case "provides":
                guard let s = v.stringValue else { throw fail("Command \"provides\" must be a string.", key: "provides", in: text) }
                cmd.provides = s
            case "transport":
                cmd.transport = try decodeTransport(v, in: text)
            case "steps":
                guard let arr = v.arrayValue else { throw fail("Command \"steps\" must be an array.", key: "steps", in: text) }
                hasSteps = true
                cmd.body = .steps(try arr.map { try decodeStep($0, in: text) })
            case "set":
                guard let setPairs = v.objectEntries else { throw fail("Command \"set\" must be an object.", key: "set", in: text) }
                hasSet = true
                var controlId = ""
                var controlValue: ControlValueDraft = .string("")
                var waitSeconds: Double?
                var setExtras: [(String, JSONValue)] = []
                for (sk, sv) in setPairs {
                    switch sk {
                    case "control":
                        guard let s = sv.stringValue else { throw fail("\"set.control\" must be a string.", key: "set", in: text) }
                        controlId = s
                    case "value":
                        if let s = sv.stringValue {
                            controlValue = .string(s)
                        } else if let n = sv.doubleValue {
                            controlValue = .number(n)
                        } else {
                            throw fail("\"set.value\" must be a string or number.", key: "set", in: text)
                        }
                    case "wait":
                        guard let n = sv.doubleValue else { throw fail("\"set.wait\" must be a number.", key: "set", in: text) }
                        waitSeconds = n
                    default:
                        setExtras.append((sk, sv))
                    }
                }
                cmd.body = .setControl(controlId: controlId, value: controlValue, waitSeconds: waitSeconds, extraKeys: ExtraKeyList(setExtras))
            case "when":
                cmd.whenCondition = try decodeCondition(v, key: "when", in: text)
            case "success":
                cmd.successCondition = try decodeCondition(v, key: "success", in: text)
            case "then":
                guard let s = v.stringValue else { throw fail("Command \"then\" must be a string.", key: "then", in: text) }
                switch s {
                case "rereadCodecs": cmd.afterwards = .rereadCodecs
                case "reconnect": cmd.afterwards = .reconnect
                case "none": cmd.afterwards = .nothing
                default: throw fail("Command \"then\" must be rereadCodecs, reconnect, or none.", key: "then", in: text)
                }
            case "retry":
                cmd.retry = try decodeRetry(v, in: text)
            case "importance":
                guard let s = v.stringValue else { throw fail("Command \"importance\" must be a string.", key: "importance", in: text) }
                switch s {
                case "critical": cmd.importance = .critical
                case "optional": cmd.importance = .optional
                default: throw fail("Command \"importance\" must be critical or optional.", key: "importance", in: text)
                }
            case "order":
                guard let n = v.intValue else { throw fail("Command \"order\" must be an integer.", key: "order", in: text) }
                cmd.order = n
            case "delay":
                guard let n = v.doubleValue else { throw fail("Command \"delay\" must be a number.", key: "delay", in: text) }
                cmd.delay = n
            default:
                extras.append((k, v))
            }
        }

        if hasSteps && hasSet {
            throw fail("Command cannot have both \"steps\" and \"set\".", key: "commands", in: text)
        }
        cmd.extraKeys = ExtraKeyList(extras)
        return cmd
    }

    private static func decodeCondition(_ value: JSONValue, key: String, in text: String) throws -> ConditionDraft {
        guard let pairs = value.objectEntries else {
            throw fail("\"\(key)\" must be an object.", key: key, in: text)
        }
        var cond = ConditionDraft()
        var extras: [(String, JSONValue)] = []
        for (k, v) in pairs {
            switch k {
            case "codecOffered":
                guard let s = v.stringValue else { throw fail("\"\(key).codecOffered\" must be a string.", key: key, in: text) }
                cond.codecOffered = s
            case "codecNotOffered":
                guard let s = v.stringValue else { throw fail("\"\(key).codecNotOffered\" must be a string.", key: key, in: text) }
                cond.codecNotOffered = s
            case "codecInUse":
                guard let s = v.stringValue else { throw fail("\"\(key).codecInUse\" must be a string.", key: key, in: text) }
                cond.codecInUse = s
            case "codecNotInUse":
                guard let s = v.stringValue else { throw fail("\"\(key).codecNotInUse\" must be a string.", key: key, in: text) }
                cond.codecNotInUse = s
            case "connection":
                guard let s = v.stringValue else { throw fail("\"\(key).connection\" must be a string.", key: key, in: text) }
                cond.connection = s
            default:
                extras.append((k, v))
            }
        }
        cond.extraKeys = ExtraKeyList(extras)
        return cond
    }

    private static func decodeRetry(_ value: JSONValue, in text: String) throws -> RetryDraft {
        guard let pairs = value.objectEntries else {
            throw fail("\"retry\" must be an object.", key: "retry", in: text)
        }
        var retry = RetryDraft(times: 1, interval: nil, backoff: nil)
        var extras: [(String, JSONValue)] = []
        for (k, v) in pairs {
            switch k {
            case "times":
                guard let n = v.intValue else { throw fail("\"retry.times\" must be an integer.", key: "retry", in: text) }
                retry.times = n
            case "interval":
                guard let n = v.doubleValue else { throw fail("\"retry.interval\" must be a number.", key: "retry", in: text) }
                retry.interval = n
            case "backoff":
                guard let n = v.doubleValue else { throw fail("\"retry.backoff\" must be a number.", key: "retry", in: text) }
                retry.backoff = n
            default:
                extras.append((k, v))
            }
        }
        retry.extraKeys = ExtraKeyList(extras)
        return retry
    }

    private static func parseControlKind(_ name: String) -> HeadsetControlKind? {
        switch name {
        case "toggle": return .toggle
        case "choice": return .choice
        case "slider": return .slider
        case "stepper": return .stepper
        case "action": return .action
        default: return nil
        }
    }
}

// MARK: - Serializer (PluginDraft -> Canonical Pretty JSON)

enum PluginDraftSerializer {
    static func serialize(_ draft: PluginDraft) -> String {
        toJSONValue(draft).prettyPrinted(indentStep: 2) + "\n"
    }

    static func serializeData(_ draft: PluginDraft) -> Data {
        Data(serialize(draft).utf8)
    }

    static func toJSONValue(_ draft: PluginDraft) -> JSONValue {
        var pairs: [(String, JSONValue)] = []
        pairs.append(("format", .int(Int64(draft.format))))
        if draft.format >= 3 && (!draft.requires.isEmpty || draft.hadExplicitRequires) {
            pairs.append(("requires", .array(draft.requires.map { .string($0) })))
        }
        if !draft.minAppVersion.isEmpty {
            pairs.append(("minAppVersion", .string(draft.minAppVersion)))
        }
        pairs.append(("id", .string(draft.id)))
        pairs.append(("version", .string(draft.version)))
        pairs.append(("name", encodeLocalizedText(draft.name)))
        if let desc = draft.description, !desc.isEmpty {
            pairs.append(("description", encodeLocalizedText(desc)))
        }
        if !draft.author.isEmpty {
            pairs.append(("author", .string(draft.author)))
        }
        if !draft.homepage.isEmpty {
            pairs.append(("homepage", .string(draft.homepage)))
        }
        if !draft.matches.isEmpty {
            pairs.append(("match", .array(draft.matches.map(encodeMatchRule))))
        }
        if let transport = draft.transport {
            pairs.append(("transport", encodeTransport(transport)))
        }
        if draft.format >= 3 && !draft.frames.isEmpty {
            let framePairs = draft.frames.map { ($0.name, encodeFrame($0)) }
            pairs.append(("frames", .object(framePairs)))
        }
        if draft.format >= 3 && !draft.controls.isEmpty {
            pairs.append(("controls", .array(draft.controls.map(encodeControl))))
        }
        if !draft.commands.isEmpty || (draft.format < 3) {
            pairs.append(("commands", .array(draft.commands.map(encodeCommand))))
        }
        pairs.append(contentsOf: draft.extraKeys.items)
        return .object(pairs)
    }

    private static func encodeLocalizedText(_ text: LocalizedTextDraft) -> JSONValue {
        switch text {
        case .plain(let s):
            return .string(s)
        case .localized(let entries):
            return .object(entries.map { ($0.language, .string($0.text)) })
        }
    }

    private static func parseUInt16(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("0x") {
            return Int64(trimmed.dropFirst(2), radix: 16)
        }
        return Int64(trimmed, radix: 10)
    }

    private static func parseUInt32(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("0x") {
            return Int64(trimmed.dropFirst(2), radix: 16)
        }
        return Int64(trimmed, radix: 10)
    }

    private static func encodeMatchRule(_ rule: MatchRuleDraft) -> JSONValue {
        var pairs: [(String, JSONValue)] = []
        let vid = rule.vendorIdHex.trimmingCharacters(in: .whitespacesAndNewlines)
        if !vid.isEmpty {
            if rule.vendorIdWasNumber, let n = parseUInt16(vid) {
                pairs.append(("vendorId", .int(n)))
            } else {
                pairs.append(("vendorId", .string(vid)))
            }
        }
        let pid = rule.productIdHex.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pid.isEmpty {
            if rule.productIdWasNumber, let n = parseUInt16(pid) {
                pairs.append(("productId", .int(n)))
            } else {
                pairs.append(("productId", .string(pid)))
            }
        }
        if !rule.namePattern.isEmpty {
            pairs.append(("name", .string(rule.namePattern)))
        }
        pairs.append(contentsOf: rule.extraKeys.items)
        return .object(pairs)
    }

    private static func encodeTransport(_ transport: TransportDraft) -> JSONValue {
        var pairs: [(String, JSONValue)] = []
        if !transport.type.isEmpty {
            pairs.append(("type", .string(transport.type)))
        }
        let service = transport.service.trimmingCharacters(in: .whitespacesAndNewlines)
        if !service.isEmpty {
            pairs.append(("service", .string(service)))
        }
        // Only emit channel when a service is present (enforces no bare channel)
        if let channel = transport.channel, !service.isEmpty {
            pairs.append(("channel", .int(Int64(channel))))
        }
        pairs.append(contentsOf: transport.extraKeys.items)
        return .object(pairs)
    }

    private static func encodeFrame(_ frame: FrameTemplateDraft) -> JSONValue {
        var pairs: [(String, JSONValue)] = []
        if frame.layoutWasArray {
            let words = frame.layout.split(whereSeparator: \.isWhitespace).map { JSONValue.string(String($0)) }
            pairs.append(("layout", .array(words)))
        } else {
            pairs.append(("layout", .string(frame.layout)))
        }
        if frame.lenCovers != nil || frame.lenAdjust != nil || !frame.lenExtraKeys.isEmpty {
            var lenPairs: [(String, JSONValue)] = []
            if let covers = frame.lenCovers { lenPairs.append(("covers", .string(covers.rawValue))) }
            if let adjust = frame.lenAdjust { lenPairs.append(("adjust", .int(Int64(adjust)))) }
            lenPairs.append(contentsOf: frame.lenExtraKeys.items)
            pairs.append(("len", .object(lenPairs)))
        }
        if frame.crcFrom != nil || !frame.crcExtraKeys.isEmpty {
            var crcPairs: [(String, JSONValue)] = []
            if let from = frame.crcFrom { crcPairs.append(("from", .int(Int64(from)))) }
            crcPairs.append(contentsOf: frame.crcExtraKeys.items)
            pairs.append(("crc", .object(crcPairs)))
        }
        pairs.append(contentsOf: frame.extraKeys.items)
        return .object(pairs)
    }

    private static func encodeControl(_ control: ControlDraft) -> JSONValue {
        var pairs: [(String, JSONValue)] = []
        pairs.append(("id", .string(control.id)))
        pairs.append(("type", .string(HeadsetControl.name(of: control.kind))))
        if !control.provides.isEmpty {
            pairs.append(("provides", .string(control.provides)))
        }
        pairs.append(("name", encodeLocalizedText(control.name)))
        if !control.icon.isEmpty {
            pairs.append(("icon", .string(control.icon)))
        }
        if let transport = control.transport {
            pairs.append(("transport", encodeTransport(transport)))
        }

        switch control.kind {
        case .toggle:
            let offOpt = control.options.first { $0.value == "off" }
            let onOpt = control.options.first { $0.value == "on" }
            let canUseShorthand = control.usesToggleShorthand
                && control.options.count == 2
                && offOpt != nil && onOpt != nil
                && offOpt?.label == nil && onOpt?.label == nil
                && (offOpt?.extraKeys.isEmpty ?? true) && (onOpt?.extraKeys.isEmpty ?? true)
            if canUseShorthand, let onOpt, let offOpt {
                pairs.append(("on", .string(onOpt.bytesHex)))
                pairs.append(("off", .string(offOpt.bytesHex)))
            } else {
                pairs.append(("options", .array(control.options.map(encodeControlOption))))
            }
        case .choice:
            pairs.append(("options", .array(control.options.map(encodeControlOption))))
        case .slider, .stepper:
            pairs.append(("min", .number(control.min)))
            pairs.append(("max", .number(control.max)))
            if let step = control.step {
                pairs.append(("step", .number(step)))
            }
            if !control.unit.isEmpty {
                pairs.append(("unit", .string(control.unit)))
            }
            pairs.append(("encode", encodeValueEncoding(control.encode)))
        case .action:
            if let confirm = control.confirm, !confirm.isEmpty {
                pairs.append(("confirm", encodeLocalizedText(confirm)))
            }
            pairs.append(("steps", .array(control.actionSteps.map(encodeStep))))
        @unknown default:
            break
        }

        if control.kind != .action {
            if let write = control.write {
                pairs.append(("set", encodeControlWrite(write)))
            }
            if let query = control.query {
                pairs.append(("query", encodeControlQuery(query)))
            }
            if let sync = control.sync {
                pairs.append(("sync", .string(sync.rawValue)))
            }
            if let readback = control.readback {
                pairs.append(("readback", .string(readback.rawValue)))
            }
            if let remember = control.remember {
                pairs.append(("remember", .string(remember.rawValue)))
            }
            if let onConnect = control.onConnect {
                pairs.append(("onConnect", .string(onConnect.rawValue)))
            }
        }

        if !control.refreshControls.isEmpty {
            pairs.append(("refreshControls", .array(control.refreshControls.map { .string($0) })))
        }

        pairs.append(contentsOf: control.extraKeys.items)
        return .object(pairs)
    }

    private static func encodeControlOption(_ opt: ControlOptionDraft) -> JSONValue {
        var pairs: [(String, JSONValue)] = []
        pairs.append(("value", .string(opt.value)))
        if let label = opt.label, !label.isEmpty {
            pairs.append(("label", encodeLocalizedText(label)))
        }
        pairs.append(("bytes", .string(opt.bytesHex)))
        pairs.append(contentsOf: opt.extraKeys.items)
        return .object(pairs)
    }

    private static func encodeValueEncoding(_ enc: ValueEncodingDraft) -> JSONValue {
        var pairs: [(String, JSONValue)] = [("type", .string(enc.type.rawValue))]
        if let scale = enc.scale { pairs.append(("scale", .number(scale))) }
        if let offset = enc.offset { pairs.append(("offset", .number(offset))) }
        if !enc.map.isEmpty {
            pairs.append(("map", .object(enc.map.map { ($0.key, .string($0.hex)) })))
        }
        pairs.append(contentsOf: enc.extraKeys.items)
        return .object(pairs)
    }

    private static func encodeControlWrite(_ write: ControlWriteDraft) -> JSONValue {
        var pairs: [(String, JSONValue)] = []
        if !write.frameName.isEmpty { pairs.append(("frame", .string(write.frameName))) }
        pairs.append(("body", .string(write.body)))
        if let ack = write.ack {
            var ackPairs: [(String, JSONValue)] = [("match", .string(ack.match))]
            if !ack.nack.isEmpty { ackPairs.append(("nack", .string(ack.nack))) }
            if let timeout = ack.timeout { ackPairs.append(("timeout", .number(timeout))) }
            ackPairs.append(contentsOf: ack.extraKeys.items)
            pairs.append(("ack", .object(ackPairs)))
        }
        pairs.append(contentsOf: write.extraKeys.items)
        return .object(pairs)
    }

    private static func encodeControlQuery(_ query: ControlQueryDraft) -> JSONValue {
        var pairs: [(String, JSONValue)] = []
        if !query.frameName.isEmpty { pairs.append(("frame", .string(query.frameName))) }
        pairs.append(("body", .string(query.body)))
        var replyPairs: [(String, JSONValue)] = [("match", .string(query.reply.match))]
        if !query.reply.nack.isEmpty { replyPairs.append(("nack", .string(query.reply.nack))) }
        if let timeout = query.reply.timeout { replyPairs.append(("timeout", .number(timeout))) }
        replyPairs.append(("field", encodeValueField(query.reply.field)))
        replyPairs.append(contentsOf: query.reply.extraKeys.items)
        pairs.append(("reply", .object(replyPairs)))
        pairs.append(contentsOf: query.extraKeys.items)
        return .object(pairs)
    }

    private static func encodeValueField(_ field: ValueFieldDraft) -> JSONValue {
        var pairs: [(String, JSONValue)] = [("offset", .int(Int64(field.offset)))]
        if let type = field.type { pairs.append(("type", .string(type.rawValue))) }
        if !field.maskHex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let maskVal = parseUInt32(field.maskHex) {
            pairs.append(("mask", .int(maskVal)))
        }
        if let shift = field.shift { pairs.append(("shift", .int(Int64(shift)))) }
        if let scale = field.scale { pairs.append(("scale", .number(scale))) }
        if let valueOffset = field.valueOffset { pairs.append(("valueOffset", .number(valueOffset))) }
        if !field.map.isEmpty {
            let mapPairs: [(String, JSONValue)] = field.map.map { entry in
                if entry.valueIsNumber, let n = Double(entry.valueText) {
                    return (entry.rawKey, .number(n))
                }
                return (entry.rawKey, .string(entry.valueText))
            }
            pairs.append(("map", .object(mapPairs)))
        }
        pairs.append(contentsOf: field.extraKeys.items)
        return .object(pairs)
    }

    private static func encodeStep(_ step: CommandStepDraft) -> JSONValue {
        var pairs: [(String, JSONValue)] = []
        switch step.kind {
        case .sendHex(let hex):
            pairs.append(("send", .string(hex)))
        case .sendFrame(let frameName, let body, let sendExtras):
            var sendPairs: [(String, JSONValue)] = []
            if !frameName.isEmpty { sendPairs.append(("frame", .string(frameName))) }
            sendPairs.append(("body", .string(body)))
            sendPairs.append(contentsOf: sendExtras.items)
            pairs.append(("send", .object(sendPairs)))
        case .wait(let seconds):
            pairs.append(("wait", .number(seconds)))
        case .expect(let pattern, let timeout, let onFail, let nack):
            pairs.append(("expect", .string(pattern)))
            if let timeout { pairs.append(("timeout", .number(timeout))) }
            if let onFail { pairs.append(("onFail", .string(onFail.rawValue))) }
            if !nack.isEmpty { pairs.append(("nack", .string(nack))) }
        }
        pairs.append(contentsOf: step.extraKeys.items)
        return .object(pairs)
    }

    private static func encodeCommand(_ cmd: CommandDraft) -> JSONValue {
        var pairs: [(String, JSONValue)] = []
        if let name = cmd.name, !name.isEmpty {
            pairs.append(("name", encodeLocalizedText(name)))
        }
        pairs.append(("trigger", .string(HeadsetCommand.name(of: cmd.trigger))))
        if !cmd.icon.isEmpty { pairs.append(("icon", .string(cmd.icon))) }
        if !cmd.group.isEmpty { pairs.append(("group", .string(cmd.group))) }
        if !cmd.provides.isEmpty { pairs.append(("provides", .string(cmd.provides))) }
        if case .steps = cmd.body, let transport = cmd.transport {
            pairs.append(("transport", encodeTransport(transport)))
        }
        if let when = cmd.whenCondition, !when.isEmpty {
            pairs.append(("when", encodeCondition(when)))
        }
        switch cmd.body {
        case .steps(let steps):
            pairs.append(("steps", .array(steps.map(encodeStep))))
        case .setControl(let controlId, let value, let waitSeconds, let setExtras):
            var setPairs: [(String, JSONValue)] = [("control", .string(controlId))]
            switch value {
            case .string(let s): setPairs.append(("value", .string(s)))
            case .number(let n): setPairs.append(("value", .number(n)))
            }
            if let waitSeconds { setPairs.append(("wait", .number(waitSeconds))) }
            setPairs.append(contentsOf: setExtras.items)
            pairs.append(("set", .object(setPairs)))
        }
        if let afterwards = cmd.afterwards, cmd.trigger == .beforeCodecSelection {
            let word: String
            switch afterwards {
            case .rereadCodecs: word = "rereadCodecs"
            case .reconnect: word = "reconnect"
            case .nothing: word = "none"
            @unknown default: word = "rereadCodecs"
            }
            pairs.append(("then", .string(word)))
        }
        if let success = cmd.successCondition, !success.isEmpty {
            pairs.append(("success", encodeCondition(success)))
        }
        if let importance = cmd.importance {
            pairs.append(("importance", .string(importance == .critical ? "critical" : "optional")))
        }
        if let order = cmd.order {
            pairs.append(("order", .int(Int64(order))))
        }
        if let delay = cmd.delay {
            pairs.append(("delay", .number(delay)))
        }
        if let retry = cmd.retry {
            var retryPairs: [(String, JSONValue)] = [("times", .int(Int64(retry.times)))]
            if let interval = retry.interval { retryPairs.append(("interval", .number(interval))) }
            if let backoff = retry.backoff { retryPairs.append(("backoff", .number(backoff))) }
            retryPairs.append(contentsOf: retry.extraKeys.items)
            pairs.append(("retry", .object(retryPairs)))
        }
        pairs.append(contentsOf: cmd.extraKeys.items)
        return .object(pairs)
    }

    private static func encodeCondition(_ cond: ConditionDraft) -> JSONValue {
        var pairs: [(String, JSONValue)] = []
        if !cond.codecOffered.isEmpty { pairs.append(("codecOffered", .string(cond.codecOffered))) }
        if !cond.codecNotOffered.isEmpty { pairs.append(("codecNotOffered", .string(cond.codecNotOffered))) }
        if !cond.codecInUse.isEmpty { pairs.append(("codecInUse", .string(cond.codecInUse))) }
        if !cond.codecNotInUse.isEmpty { pairs.append(("codecNotInUse", .string(cond.codecNotInUse))) }
        if !cond.connection.isEmpty { pairs.append(("connection", .string(cond.connection))) }
        pairs.append(contentsOf: cond.extraKeys.items)
        return .object(pairs)
    }
}

// MARK: - Templates & Legacy Migration

enum PluginStudioTemplate: String, CaseIterable, Identifiable {
    case quickCommand
    case blank
    case toggleAndLevels
    case sliderAndFrame

    var id: String { rawValue }
}

enum PluginDraftTemplates {
    static func make(_ template: PluginStudioTemplate, idSuffix: String = shortSlug()) -> PluginDraft {
        switch template {
        case .quickCommand:
            return PluginDraft(
                format: 3,
                requires: [],
                hadExplicitRequires: false,
                minAppVersion: "",
                id: "local.quick-command-\(idSuffix)",
                version: "1.0.0",
                name: .plain("Quick Command"),
                description: .plain("Sends raw hexadecimal bytes to your headphones."),
                author: "",
                homepage: "",
                matches: [],
                transport: TransportDraft(type: "rfcomm", service: "spp", channel: nil),
                frames: [],
                controls: [],
                commands: [
                    CommandDraft(
                        name: .plain("Send Command"),
                        trigger: .beforeCodecSelection,
                        body: .steps([
                            CommandStepDraft(kind: .sendHex("5A 00 06 00 2B A2 01 01 01 B5 EF")),
                            CommandStepDraft(kind: .wait(0.5)),
                        ]),
                        afterwards: .rereadCodecs
                    )
                ]
            )

        case .blank:
            return PluginDraft(
                format: 3,
                requires: ["controls", "toggle"],
                hadExplicitRequires: true,
                minAppVersion: "",
                id: "local.plugin-\(idSuffix)",
                version: "1.0.0",
                name: .plain("New Plugin"),
                description: nil,
                author: "",
                homepage: "",
                matches: [MatchRuleDraft(namePattern: "*Headphones*")],
                transport: TransportDraft(type: "rfcomm", service: "spp", channel: nil),
                frames: [],
                controls: [
                    ControlDraft(
                        id: "mode",
                        kind: .toggle,
                        name: .plain("Feature"),
                        options: [
                            ControlOptionDraft(value: "off", label: nil, bytesHex: "00"),
                            ControlOptionDraft(value: "on", label: nil, bytesHex: "01"),
                        ],
                        usesToggleShorthand: true,
                        write: ControlWriteDraft(frameName: "", body: "01 {bytes}", ack: nil),
                        query: nil,
                        sync: .writeOnly
                    )
                ],
                commands: []
            )

        case .toggleAndLevels:
            return PluginDraft(
                format: 3,
                requires: ["controls", "frames", "choice", "toggle", "stepper", "query", "nack", "checksum.crc16-xmodem"],
                hadExplicitRequires: true,
                minAppVersion: "1.2.0",
                id: "local.controls-\(idSuffix)",
                version: "1.0.0",
                name: .plain("Noise Control & Levels"),
                description: .plain("Noise control choice with query, low latency toggle, and ambient level stepper."),
                author: "",
                homepage: "",
                matches: [MatchRuleDraft(namePattern: "*Headphones*")],
                transport: TransportDraft(type: "rfcomm", service: "spp", channel: nil),
                frames: [
                    FrameTemplateDraft(
                        name: "hw",
                        layout: "5A {len:u16be} 00 {body} {crc:crc16-xmodem}",
                        lenCovers: .rest,
                        crcFrom: 0
                    )
                ],
                controls: [
                    ControlDraft(
                        id: "anc",
                        kind: .choice,
                        name: .plain("Noise control"),
                        provides: "vendor.anc",
                        options: [
                            ControlOptionDraft(value: "anc", label: .plain("Noise cancelling"), bytesHex: "01"),
                            ControlOptionDraft(value: "aware", label: .plain("Ambient"), bytesHex: "02"),
                            ControlOptionDraft(value: "off", label: .plain("Off"), bytesHex: "00"),
                        ],
                        usesToggleShorthand: false,
                        write: ControlWriteDraft(
                            frameName: "hw",
                            body: "2B 04 01 01 {bytes}",
                            ack: AckDraft(match: "5A ?? ?? 00 2B 04 *", nack: "5A ?? ?? 00 2B 04 7F *", timeout: 1)
                        ),
                        query: ControlQueryDraft(
                            frameName: "hw",
                            body: "2B 2A 01 00",
                            reply: ReplyDraft(
                                match: "5A ?? ?? 00 2B 2A *",
                                nack: "",
                                timeout: 1,
                                field: ValueFieldDraft(offset: 8, type: .u8)
                            )
                        ),
                        sync: .query,
                        readback: .afterSet,
                        onConnect: .query
                    ),
                    ControlDraft(
                        id: "low-latency",
                        kind: .toggle,
                        name: .plain("Low latency"),
                        options: [
                            ControlOptionDraft(value: "off", label: nil, bytesHex: "00"),
                            ControlOptionDraft(value: "on", label: nil, bytesHex: "01"),
                        ],
                        usesToggleShorthand: true,
                        write: ControlWriteDraft(frameName: "hw", body: "2B 6C 01 01 {bytes}", ack: nil),
                        query: nil,
                        sync: .writeOnly
                    ),
                    ControlDraft(
                        id: "ambient-level",
                        kind: .stepper,
                        name: .plain("Ambient level"),
                        min: 0,
                        max: 10,
                        step: 1,
                        unit: "",
                        encode: ValueEncodingDraft(type: .u8),
                        write: ControlWriteDraft(frameName: "hw", body: "2B 06 01 01 {value}", ack: nil),
                        query: nil,
                        sync: .writeOnly,
                        remember: .device
                    ),
                ],
                commands: []
            )

        case .sliderAndFrame:
            return PluginDraft(
                format: 3,
                requires: ["controls", "frames", "slider", "action", "query", "importance", "backoff", "checksum.crc16-xmodem"],
                hadExplicitRequires: true,
                minAppVersion: "1.2.0",
                id: "local.eq-frame-\(idSuffix)",
                version: "1.0.0",
                name: .plain("EQ Slider & Frame Template"),
                description: .plain("Signed EQ slider with CRC-16 frame template and confirmable action."),
                author: "",
                homepage: "",
                matches: [MatchRuleDraft(namePattern: "*Headphones*")],
                transport: TransportDraft(type: "rfcomm", service: "spp", channel: nil),
                frames: [
                    FrameTemplateDraft(
                        name: "packet",
                        layout: "5A {len:u16be} 00 {body} {crc:crc16-xmodem}",
                        lenCovers: .rest,
                        crcFrom: 0
                    )
                ],
                controls: [
                    ControlDraft(
                        id: "bass",
                        kind: .slider,
                        name: .plain("Bass"),
                        min: -6,
                        max: 6,
                        step: 1,
                        unit: "dB",
                        encode: ValueEncodingDraft(type: .i8),
                        write: ControlWriteDraft(
                            frameName: "packet",
                            body: "2B 49 01 01 {value}",
                            ack: AckDraft(match: "5A ?? ?? 00 2B 49 *", nack: "", timeout: 1)
                        ),
                        query: ControlQueryDraft(
                            frameName: "packet",
                            body: "2B 4A 01 00",
                            reply: ReplyDraft(
                                match: "5A ?? ?? 00 2B 4A *",
                                nack: "",
                                timeout: 1,
                                field: ValueFieldDraft(offset: 8, type: .i8)
                            )
                        ),
                        sync: .query,
                        onConnect: .query
                    ),
                    ControlDraft(
                        id: "find",
                        kind: .action,
                        name: .plain("Play a sound"),
                        icon: "speaker.wave.2",
                        confirm: .plain("The headphones will play a loud tone."),
                        actionSteps: [
                            CommandStepDraft(kind: .sendFrame(frameName: "packet", body: "01 0D 01 00", extraKeys: ExtraKeyList())),
                            CommandStepDraft(kind: .wait(0.5)),
                        ]
                    ),
                ],
                commands: [
                    CommandDraft(
                        name: .plain("Reset Bass on Connect"),
                        trigger: .beforeCodecSelection,
                        body: .setControl(controlId: "bass", value: .number(0), waitSeconds: 0.3, extraKeys: ExtraKeyList()),
                        afterwards: .nothing,
                        retry: RetryDraft(times: 1, interval: 1, backoff: 2),
                        importance: .optional
                    )
                ]
            )
        }
    }

    // Converts legacy per-device hand-written commands into a valid Format 3 PluginDraft.
    // Preserves non-zero RFCOMM channel with explicit "spp" service so it obeys the Format 3 no-bare-channel rule.
    static func fromLegacyCommands(
        deviceName: String,
        commands: [(name: String, trigger: HeadsetCommandTrigger, channel: Int, hex: String, wait: Double, enabled: Bool)],
        reconnectAfterConnect: Bool
    ) -> PluginDraft {
        let slug = sanitizeIdentifier(deviceName)
        let converted: [CommandDraft] = commands.compactMap { entry in
            guard entry.enabled else { return nil }
            let hex = entry.hex.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hex.isEmpty else { return nil }
            var steps: [CommandStepDraft] = [CommandStepDraft(kind: .sendHex(hex))]
            if entry.wait > 0 {
                steps.append(CommandStepDraft(kind: .wait(entry.wait)))
            }
            let transport: TransportDraft? = entry.channel > 0
                ? TransportDraft(type: "rfcomm", service: "spp", channel: entry.channel)
                : nil
            let title = entry.name.isEmpty ? (entry.trigger == .button ? String(hex.prefix(11)) : "") : entry.name
            return CommandDraft(
                name: title.isEmpty ? nil : .plain(title),
                trigger: entry.trigger,
                transport: transport,
                body: .steps(steps),
                afterwards: entry.trigger == .beforeCodecSelection ? (reconnectAfterConnect ? .reconnect : .rereadCodecs) : nil
            )
        }
        let fallbackCommands = converted.isEmpty
            ? [CommandDraft(name: .plain("Custom Command"), trigger: .beforeCodecSelection,
                            body: .steps([CommandStepDraft(kind: .sendHex("5A 00 06"))]))]
            : converted

        return PluginDraft(
            format: 3,
            requires: [],
            hadExplicitRequires: false,
            minAppVersion: "",
            id: "local.\(slug)-\(shortSlug())",
            version: "1.0.0",
            name: .plain("\(deviceName) Commands"),
            description: .plain("Migrated from legacy custom commands."),
            author: "",
            homepage: "",
            matches: deviceName.isEmpty ? [] : [MatchRuleDraft(namePattern: "*\(deviceName)*")],
            transport: TransportDraft(type: "rfcomm", service: "spp", channel: nil),
            frames: [],
            controls: [],
            commands: fallbackCommands
        )
    }

    static func sanitizeIdentifier(_ text: String) -> String {
        let lowered = text.lowercased()
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-_")
        var out = ""
        var lastDash = false
        for ch in lowered {
            if allowed.contains(ch) {
                out.append(ch)
                lastDash = false
            } else if !lastDash && !out.isEmpty {
                out.append("-")
                lastDash = true
            }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-_."))
        return trimmed.isEmpty ? "headset" : String(trimmed.prefix(32))
    }

    private static func shortSlug() -> String {
        String(UUID().uuidString.prefix(6)).lowercased()
    }
}
