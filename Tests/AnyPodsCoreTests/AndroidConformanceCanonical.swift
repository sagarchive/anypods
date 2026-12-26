import Foundation
@testable import AnyPodsCore

/// One text form for state, commands and errors, written the same way by `Canonical.kt`.
enum Canonical {
    static func hex(_ bytes: [UInt8]) -> String { bytes.isEmpty ? "-" : bytes.map { String(format: "%02x", $0) }.joined() }
    /// Names from the headset can hold anything, line breaks included.
    static func printable(_ text: String) -> String {
        text.unicodeScalars.map { (0x20...0x7E).contains($0.value) ? String($0) : "{\(String($0.value, radix: 16))}" }.joined()
    }
    static func bytes(_ hex: String) -> [UInt8] {
        stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! }
    }
    static func text<T>(_ value: T?) -> String { value.map { "\($0)" } ?? "-" }
    static func list(_ values: [String]) -> String { "[" + values.joined(separator: ",") + "]" }

    static func text(_ b: BatterySnapshot?) -> String {
        guard let b else { return "-" }
        return "L\(text(b.left))/\(text(b.isLeftCharging)) R\(text(b.right))/\(text(b.isRightCharging)) "
            + "C\(text(b.caseLevel))/\(text(b.isCaseCharging)) D\(text(b.device))/\(text(b.isCharging))"
    }

    static func text(_ s: NoiseControlState?) -> String {
        switch s {
        case nil: "-"
        case .off?: "off"
        case .anc(let level, let adaptive, let wind)?: "anc(\(text(level)),\(text(adaptive)),\(text(wind)))"
        case .transparency(let level, let voice)?: "transparency(\(text(level)),\(text(voice)))"
        }
    }

    static func text(_ e: EqualizerState?) -> String { e.map { $0.preset + list($0.bands.map(String.init)) } ?? "-" }
    static func text(_ a: ButtonAction) -> String { "\(a.id)'\(a.title)'" }
    static func text(_ b: [ButtonBinding]?) -> String { b.map { list($0.map { "\($0.id):\(text($0.action))" }) } ?? "-" }
    static func text(_ d: [MultipointDevice]) -> String { list(d.map { "\($0.id)'\($0.name)'\($0.connected)/\($0.isCurrentSource)" }) }
    static func text(_ s: [SoundEffectSlot]?) -> String { s.map { list($0.map { "\($0.id)'\($0.title)'\($0.enabled)" }) } ?? "-" }
    static func text(_ s: SafeListeningState?) -> String { s.map { "\($0.limitEnabled)/\(text($0.limitDb))" } ?? "-" }

    static func text(_ s: HeadphoneSnapshot) -> String {
        [
            "battery=\(text(s.battery))", "mode=\(text(s.noiseMode?.rawValue))", "noise=\(text(s.noiseState))", "game=\(text(s.lowLatency))",
            "eq=\(text(s.equalizer))", "ult=\(text(s.ultMode))", "ultButton=\(text(s.ultButton))", "bindings=\(text(s.buttonBindings))",
            "presets=\(s.buttonPresets.map { p in list(p.keys.sorted().map { "\($0):\(p[$0]!)" }) } ?? "-")",
            "multipoint=\(s.multipoint.map { "\($0.enabled)/\(text($0.maxConnected))\(text($0.devices))" } ?? "-")",
            "wear=\(text(s.wearStatus))", "autooff=\(text(s.autoPowerOffMinutes))", "speak=\(text(s.speakToChat))",
            "limit=\(text(s.safeListening))", "codec=\(s.codecInfo.map { "\($0.codecName)/\(text($0.prioritizeQuality))" } ?? "-")",
            "upscale=\(text(s.upscalingEnabled))", "spatial=\(text(s.spatialAudio))", "bass=\(text(s.bassBoostLevel))",
            "firmware=\(text(s.firmwareVersion))",
        ].joined(separator: "; ")
    }

    static func text(_ r: IntegerRange?) -> String { r.map { "\($0.minimum)...\($0.maximum)" } ?? "-" }

    static func text(_ c: ButtonCapability) -> String {
        let presets = c.presets.map { list($0.map { p in
            let fixed = p.fixedBindings.keys.sorted { $0.rawValue < $1.rawValue }.map { "\($0):\(text(p.fixedBindings[$0]!))" }
            let own = p.customizableGestures.map { "\($0.gesture)=\(text($0.defaultAction))\(list($0.allowedActions.map(text)))" }
            return "\(p.id)'\(p.title)'\(list(fixed))\(list(own))"
        }) } ?? "-"
        return "\(c.id) \(c.side)/\(c.input) \(list(c.gestures.map(\.rawValue))) \(list(c.allowedActions.map(text).sorted())) \(presets) \(text(c.defaultPresetID))"
    }

    static func text(_ c: HeadphoneCapabilities) -> String {
        let features = c.features.filter { $0.confidence != .experimental }.map(\.feature.rawValue).sorted()
        return [
            "features=\(list(features))", "modes=\(list(c.noiseModes.map(\.rawValue)))", "ambient=\(text(c.ambientLevelRange))",
            "anc=\(text(c.ancLevelRange))", "wind=\(c.supportsWindReduction)", "presets=\(list(c.equalizerPresets.map { "\($0.id)'\($0.title)'" }))",
            "bands=\(list(c.equalizerBandLabels))", "range=\(text(c.equalizerRange))", "buttons=\(list(c.buttonCapabilities.map(text)))",
            "hosts=\(c.supportsMultipointList)", "bass=\(text(c.bassBoostRange))", "autooff=\(list(c.autoPowerOffOptions.map(String.init)))",
        ].joined(separator: "; ")
    }

    static func text(_ e: DriverError) -> String {
        switch e {
        case .unsupportedCommand: "unsupported"
        case .notConnected: "notConnected"
        case .transportUnavailable: "transport"
        case .malformedResponse: "malformed"
        case .deviceRejected: "rejected"
        case .notWorn: "notWorn"
        case .timeout: "timeout"
        }
    }

    static func command(_ line: String) -> HeadphoneCommand? {
        let w = line.split(separator: " ").map(String.init), on = w.last == "on"
        func gesture() -> (ControlSide, ControlInput, ControlGesture) { (ControlSide(rawValue: w[1])!, ControlInput(rawValue: w[2])!, ControlGesture(rawValue: w[3])!) }
        switch w[0] {
        case "noise": return .setNoiseMode(NoiseControlMode(rawValue: w[1])!)
        case "anc": return .setNoiseState(.anc(level: Int(w[1]), adaptive: nil, windReduction: w.count > 2 ? w[2] == "wind" : nil))
        case "see": return .setNoiseState(.transparency(level: Int(w[1]), voiceFocus: w.count > 2))
        case "ambient": return .setAmbientLevel(Int(w[1])!)
        case "voice": return .setVoiceFocus(on)
        case "game": return .setLowLatency(on)
        case "quality": return .setCodecPriority(prioritizeQuality: on)
        case "upscale": return .setUpscaling(on)
        case "spatial": return .setSpatialAudio(SpatialAudioMode(rawValue: w[1])!)
        case "preset": return .setEqualizerPreset(w[1])
        case "bands": return .setEqualizerBands(w[1].split(separator: ",").map { Double($0)! })
        case "bass": return .setBassBoostLevel(Int(w[1])!)
        case "ult": return .setUltMode(["off": .off, "ult1": .ult1, "ult2": .ult2][w[1]]!)
        case "effect": return .setButtonSoundEffect(id: w[1], enabled: on)
        case "keypreset": return .setButtonPreset(keyID: w[1], presetID: w[2])
        case "bind":
            let actions: [String: ButtonAction] = ["volumeUp": .volumeUp, "voiceAssistant": .voiceAssistant, "nextTrack": .nextTrack]
            let g = gesture()
            return .setButtonBinding(ButtonBinding(side: g.0, input: g.1, gesture: g.2, action: actions[w[4]]!))
        case "unbind": let g = gesture(); return .resetButtonBinding(side: g.0, input: g.1, gesture: g.2)
        case "multipoint": return .setMultipointEnabled(on)
        case "host": return .multipointAction(MultipointAction(rawValue: w[1])!, deviceID: w[2])
        case "speak": return .setSpeakToChat(on)
        case "autooff": return .setAutomaticPowerOff(minutes: Int(w[1]))
        case "limit": return .setSafeListeningLimit(enabled: w[1] == "on", limitDb: w.count > 2 ? Int(w[2]) : nil)
        default: return nil
        }
    }
}

/// Every parser the Android copy has, with healthy payloads to start damaging from.
enum ParserVectors {
    typealias Vector = (name: String, seeds: [[UInt8]], parse: ([UInt8]) -> String)

    private static let mac = Array("11:22:33:44:55:01".utf8)
    private static let sampleKeys = SonyStage1Tests.sampleF103Fixture

    static var all: [Vector] { [
        ("fastpair", [[0xF7, 0x86, 0x24], [0x00, 0x60, 0xc6, 0x08, 0xa6, 0x65, 0x4f, 0x80, 0x11, 0x00, 0x33, 0x64, 0x64, 0x64],
                      [0x00, 0x42, 1, 2, 3, 4, 0x11, 9, 0x34, 0xFF, 0x64, 0xE4], [0x00, 0x00]], { p in
            switch FastPairAdvert.parse(p) {
            case .pairingMode(let id)?: "pairing \(id)"
            case .accountData(let ui, let battery)?: "account \(ui) \(Canonical.text(battery))"
            case nil: "-"
            }
        }),
        ("realme.stream", [[UInt8](RealmeTLCodec.encode(.init(command: 0x8106, transferID: 7, data: [0, 3, 1, 88, 2, 0xDB, 3, 70]))),
                           [UInt8](RealmeTLCodec.encode(.init(command: 0x010D, transferID: 200, data: Array(repeating: 0xAA, count: 140)))), [0xAA, 0xAA, 0x01, 0x00]], { p in
            var r = RealmeTLReassembler()
            return Canonical.list(r.feed(Data(p)).map { "\($0.command)/\($0.transferID)/\(Canonical.hex($0.data))" })
        }),
        ("realme.battery", [[0, 3, 1, 88, 2, 0xDB, 3, 70], [0, 3, 1, 0x7F, 2, 100, 3, 0], [0, 1, 3, 0x80]], { Canonical.text(RealmeTLReassembler.parseBattery($0)) }),
        ("realme.batteryEvent", [[1, 2, 1, 50, 2, 0xB2]], { Canonical.text(RealmeTLReassembler.parseBatteryEvent($0)) }),
        ("realme.noise", [[0, 1, 1, 1], [0, 1, 1, 2], [0, 1, 1, 4], [0, 1, 1, 8], [0, 1, 1, 0x10], [0, 1, 1, 0x20], [0, 1, 1, 0x40]],
         { Canonical.text(RealmeTLReassembler.parseNoiseState($0)) + " " + Canonical.text(RealmeTLReassembler.parseNoiseMode($0)?.rawValue) }),
        ("realme.noiseEvent", [[3, 1, 1, 8]], { Canonical.text(RealmeTLReassembler.noiseEventAsReply($0).map(Canonical.hex)) }),
        ("realme.preset", [[0, 0], [0, 3], [0, 4], [1, 0]], { Canonical.text(RealmeTLProtocol.parseEqPreset($0)) }),
        ("realme.customEq", [[0, 1] + eq, [0, 2] + eq + eq], { p in
            Canonical.text(RealmeTLProtocol.parseCustomEq(p).map { Canonical.list($0.map {
                "\($0.isSelected)/\($0.minDb)/\($0.maxDb)/\($0.eqID)/\(Canonical.hex(Array($0.name.utf8)))/\($0.frequenciesHz)/\($0.gainsDb)"
                    + "/" + Canonical.hex(RealmeTLProtocol.encodeSetCustomEq(profile: $0))
            }) })
        }),
        ("realme.bass", [[0, 0xFB, 5, 2]], { Canonical.text(RealmeTLProtocol.parseDynamicBass($0).map { "\($0.minValue)/\($0.maxValue)/\($0.currentValue)/\(Canonical.hex(RealmeTLProtocol.encodeDynamicBass($0)))" }) }),
        ("realme.gestures", [[0, 3, 1, 1, 2, 1, 2, 1, 2, 6, 1, 1, 4, 8], [0, 2, 4, 4, 5, 0x55, 2, 4, 6, 0x0D]], { p in
            guard let raw = RealmeTLProtocol.parseGestures(p) else { return "-" }
            let bindings = raw.compactMap(RealmeTLProtocol.toButtonBinding)
            return Canonical.text(bindings) + Canonical.list(bindings.map { b in Canonical.text(RealmeTLProtocol.toRawKeyFunction(b).map { Canonical.hex(RealmeTLProtocol.encodeSetGesture($0)) }) })
        }),
        ("realme.switches", [[0, 3, 8, 1, 0x11, 0, 0x1D, 1]], { p in
            Canonical.text(RealmeTLProtocol.parseSwitches(p).map { s in Canonical.list(RealmeTLProtocol.FeatureSwitch.allCases.compactMap { k in s[k].map { "\(k)=\($0)" } }) })
        }),
        ("realme.hosts", [[0, 2, 0x33, 0x22, 0x11, 0xCC, 0xBB, 0xAA, 10, 2, 1, 3, 0x4D, 0x61, 0x63, 6, 5, 4, 3, 2, 1, 7, 0, 0, 2, 0xC3, 0xA9]],
         { Canonical.text(RealmeTLProtocol.parseMultipointList($0).map { Canonical.text($0) }) }),
        ("sony.frame", [[UInt8](SonyFrameCodec.encode(SonyFrame(type: 0x0C, sequence: 1, payload: Data([0x23, 0, 0x3E, 0x3C, 0x3D])))), [0x3E, 1, 0, 0, 0, 0, 0, 1, 0x3C]], { p in
            var r = SonyFrameReassembler()
            return Canonical.list(r.feed(Data(p)).map { "\($0.type)/\($0.sequence)/\(Canonical.hex([UInt8]($0.payload)))/\(Canonical.hex([UInt8](SonyFrameCodec.encode($0))))" })
        }),
        ("sony.noise", [[0x67, 0x17, 1, 1, 0, 0, 0], [0x67, 0x17, 1, 1, 1, 1, 12], [0x69, 0x17, 1, 0, 0, 0, 0]], { p in
            // The driver turns an announcement (69) into a reply (67) first.
            let reply = p.first == 0x69 ? [0x67] + p.dropFirst() : p
            return Canonical.text(SonyV2.parseNoise(reply).map { "\($0.mode)/\($0.level)/\($0.voiceFocus)" })
        }),
        ("sony.capability", [[0x51, 3, 6, 21, 3, 3, 0, 0, 0x16, 4, 0x42, 0x61, 0x73, 0x73, 0xA0, 0], [0x51, 0, 10, 13, 2, 0x99, 2, 0x48, 0x69, 0xA1, 0]], { p in
            Canonical.text(SonyEqualizer.parseCapability(p).map { "\($0.inquiredType)/\($0.bandCount)/\($0.levelSteps)/\($0.ultLevelCount)/\(Canonical.text($0.customPresetByte))"
                + Canonical.list($0.presets.map { "\(SonyEqualizer.presetIdentifier(for: $0.byte))'\(SonyEqualizer.presetTitle(for: $0))'" }) })
        }),
        ("sony.labels", [[0x5B, 3, 4, 0x10, 0, 1, 1, 1, 0x90, 1, 9, 0xC4, 2, 0, 16]], { Canonical.text(SonyEqualizer.parseBandLabels($0).map(Canonical.list)) }),
        ("sony.plain", [[0x57, 0, 0xA0, 6, 10, 11, 12, 9, 8, 7], [0x59, 0, 0x16, 1, 6, 10, 11, 12, 9, 8, 7]], { Canonical.text(SonyEqualizer.parsePlainParam($0)) }),
        ("sony.ult", [[0x57, 3, 0xA0, 1, 6, 10, 11, 12, 9, 8, 7], [0x59, 3, 0x16, 2, 0]], { p in Canonical.text(SonyEqualizer.parseUltParam(p).map { "\($0.ultMode)/" + Canonical.text(SonyEqualizer.equalizerState(from: $0, levelSteps: 21)) }) }),
        ("sony.ultButton", [[0x57, 0x40, 3, 0, 0, 2, 0, 3, 1]], { p in Canonical.text(SonyEqualizer.parseUltButtonAssign(p)) + Canonical.text(SonyEqualizer.parseUltButtonAssign(p).map { Canonical.hex(SonyEqualizer.setUltButtonAssign($0).payload) }) }),
        ("sony.battery", [[0x23, 0, 78, 0], [0x25, 1, 50, 1, 60, 0], [0x23, 2, 90, 1], [0x23, 1, 0xFF, 0, 40, 0]],
         { Canonical.text(SonySystemAndAudio.parseBattery($0, merging: BatterySnapshot(left: 1, right: 2, caseLevel: 3, device: 4, isCharging: true, isCaseCharging: false))) }),
        ("sony.functions", [[7, 0, 3, 0x20, 0, 0x53, 1, 0x61, 2]], { p in Canonical.text(SonyDiscovery.parseSupportFunctions(p).map { "\($0.sorted())" }) }),
        ("sony.info", [[5, 1, 6, 0x20, 0x58, 0x4D, 0x36, 0x0A, 0x00]], { p in Canonical.text(SonyDiscovery.parseDeviceInfoString(p, expectedType: 1).map { Canonical.hex(Array($0.utf8)) }) }),
        ("sony.wearing", (0...5).map { [0xF5, 0, UInt8($0)] }, { Canonical.text(SonySystemAndAudio.parseWearingStatus($0)) }),
        ("sony.settings", [[0xF7, 2, 0], [0xF9, 0x0C, 1], [0xE7, 0, 0], [0xE9, 1, 1], [0x53, 5, 0], [0x57, 5, 3], [0xD7, 0xD1, 0, 0], [0x31, 2, 8, 2, 0], [0x67, 0x30, 2]], { p in
            [Canonical.text(SonySystemAndAudio.parseSpeakToChat(p)), Canonical.text(SonySystemAndAudio.parseConnectionPriority(p)), Canonical.text(SonySystemAndAudio.parseUpscaling(p)),
             Canonical.text(SonySystemAndAudio.parseMaxVolumeLimitEnabled(p)), Canonical.text(SonySystemAndAudio.parseMaxVolumeLimitLevel(p)),
             Canonical.text(SonyMultipoint.parseGeneralSettingBool(p).map { "\($0.slot)/\($0.enabled)" }), Canonical.text(SonyMultipoint.parseCapability(p)?.maxConnected),
             Canonical.text(SonyButtons.parseNcAmbToggle(p))].joined(separator: " ")
        }),
        ("sony.autooff", [[0x27, 4, 1, 1], [0x29, 5, 0x11, 3], [0x27, 4, 4, 4]], { p in Canonical.text(SonySystemAndAudio.parseAutoPowerOff(p).map { "\(Canonical.text($0.minutes))/\($0.lastSelectedByte)" }) }),
        ("sony.title", [[0xD1, 0xD1, 1, 2] + Array("Connect to 2 devices".utf8), [0xD1, 0xD2] + Array("Touch panel".utf8)], { "\(SonyMultipoint.parseGeneralSettingTitle($0)?.isMultipoint ?? false)" }),
        ("sony.devices", [[0x37, 2, 2] + mac + [1, 0x24, 4, 4, 3, 0x4D, 0x61, 0x63] + mac + [0, 0, 0, 0, 0, 0], [0x39, 0, 1] + mac + [2, 2, 0x54, 0x56, 0xFF]],
         { Canonical.text(SonyMultipoint.parseDeviceList($0).map { Canonical.text($0.devices) }) }),
        ("sony.keys", [sampleKeys], { p in Canonical.text(SonyButtons.parseCapability(p).map { Canonical.list(SonyButtons.toButtonCapabilities($0).map(Canonical.text)) }) }),
        ("sony.assigned", [[0xF7, 3, 2, 0x71, 0x20]], { p in Canonical.text(SonyButtons.parseAssignedPresets(p).map { "\($0)" }) }),
        ("sony.overrides", [[0xFB, 3, 2, 0x71, 2, 0, 0x20, 0x10, 1, 0x20, 0]], { p in Canonical.text(SonyButtons.parseCustomActions(p).map { Canonical.hex(SonyButtons.setCustomActions($0).payload) }) }),
    ] }

    private static let eq = RealmeTLProtocol.encodeSetCustomEq(action: 1, profile: .init(
        isSelected: true, minDb: -6, maxDb: 6, eqID: 1, name: "Été", frequenciesHz: [62, 250, 1000, 16000], gainsDb: [2, -1, 0, 6]))

    /// Names and sounds, where the input is not a payload.
    static func other() -> [String] {
        let names = ["WH-ULT900N", "realme Buds Air 5 Pro", "Buds Air5 Pro", "AirPods Max", "CMF Buds", "CMF Buds Pro", "Nothing Ear (2)", "Ear (2)", "Ear (a)", "JBL Flip 5",
                     "Beats Fit Pro", "Galaxy Buds3", "MOMENTUM True Wireless 4", "Bose QC45", "Pro", "Élan", "Living Room Speaker", "OpenRun", "soundcore Liberty 4", "X"]
        var lines = names.map { "name '\($0)' \(HeadphoneBrand.infer(fromName: $0)) \(DeviceFormFactor.infer(name: $0))" }
        for a in names { lines.append("same '\(a)' \(Canonical.list(names.filter { ModelProfileLoader.isSameModel(a, $0) }))") }
        let bands: [[Double]] = [[62, 250, 1000, 4000, 8000, 16000], [100, 400, 1000, 2500, 6300, 16000]]
        for profile in SoundProfile.all { for f in bands { for limit in [3, 6, 10] {
            let gains = profile.gains(at: f, range: Double(-limit)...Double(limit), step: 1).map { Int($0) }
            lines.append("sound \(profile.id) \(f.map { Int($0) }) \(limit) \(gains)")
        } } }
        for rssi in stride(from: -80, through: 0, by: 4) {
            lines.append("close \(rssi) " + [nil, -13, 4].flatMap { tx in [6, -3].map { "\(FastPairAdvert.isClose(rssi: rssi, txPower: tx, margin: $0))" } }.joined(separator: " "))
        }
        return lines
    }
}
