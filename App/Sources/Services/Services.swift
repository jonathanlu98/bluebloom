// Miscellaneous services: log file, virtual device driver installation, headphone buttons to media commands, login item, cleanup after earlier versions.
import AppKit
import ApplicationServices
import BlueBloomEngine
import BlueBloomSupport
import Foundation
import Security
import ServiceManagement

// MARK: - Log

enum LogFile {
    static let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/BlueBloom.log")
    // The previous log, kept when the current one is rotated, so a bug report still has the history before the last rotation
    static let previousURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/BlueBloom.1.log")
    // Rotated at launch when larger than this, so the logs don't grow without bound
    private static let maxBytes: UInt64 = 5 * 1024 * 1024

    static func start() {
        let manager = FileManager.default
        let size = (try? manager.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? nil
        if let size, size > maxBytes {
            try? manager.removeItem(at: previousURL)
            try? manager.moveItem(at: url, to: previousURL)
        }
        if !manager.fileExists(atPath: url.path) { manager.createFile(atPath: url.path, contents: nil) }
        guard var handle = try? FileHandle(forWritingTo: url) else { return }
        handle.seekToEndOfFile()
        let queue = DispatchQueue(label: "bluebloom.log")
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        BBLogSetSink { line in
            let stamped = "\(formatter.string(from: Date())) \(line)\n"
            queue.async {
                // A cleanup tool may delete the log while the app runs (observed: ~/Library/Logs emptied); the lines would then go
                // to the deleted file and be missing from the diagnostics, so start a new file
                var status = stat()
                if fstat(handle.fileDescriptor, &status) == 0, status.st_nlink == 0,
                   FileManager.default.createFile(atPath: url.path, contents: nil), let reopened = try? FileHandle(forWritingTo: url) {
                    try? handle.close()
                    handle = reopened
                }
                handle.write(Data(stamped.utf8))
            }
        }
    }
}

// MARK: - Virtual device driver

enum DriverState: Equatable {
    case missing
    case outdated
    case current
}

enum DriverManager {
    static let installDirectory = "/Library/Audio/Plug-Ins/HAL"
    static let driverName = "BlueBloom.driver"
    static let clientRequirementPath = installDirectory + "/.app.bluebloom.client-requirement"

    static var bundledPath: String { (Bundle.main.resourcePath ?? "") + "/" + driverName }
    static var installedPath: String { installDirectory + "/" + driverName }

    static func version(at path: String) -> String? {
        NSDictionary(contentsOfFile: path + "/Contents/Info.plist")?["CFBundleVersion"] as? String
    }

    static func currentAppDesignatedRequirement() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement else { return nil }
        var text: CFString?
        guard SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else { return nil }
        let trimmed = (text as String).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func codeTeamIdentifier(at path: String) -> String? {
        let url = URL(fileURLWithPath: path) as CFURL
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let teamID = dict[kSecCodeInfoTeamIdentifier as String] as? String,
              !teamID.isEmpty
        else { return nil }
        return teamID
    }

    static func clientRequirementMatchesCurrentApp(at reqPath: String, targetBinaryPath: String) -> Bool {
        if let targetTeam = codeTeamIdentifier(at: targetBinaryPath),
           let appTeam = codeTeamIdentifier(at: Bundle.main.bundlePath),
           targetTeam == appTeam {
            return true
        }
        guard let expected = currentAppDesignatedRequirement(),
              let raw = try? String(contentsOfFile: reqPath, encoding: .utf8)
        else { return false }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines) == expected
    }

    // Decided by the driver's CFBundleVersion (bump it in Driver/Info.plist whenever the driver changes)
    // and whether the pinned client requirement matches the running app
    static var state: DriverState {
        let manager = FileManager.default
        if manager.fileExists(atPath: installedPath) {
            let versionOK = version(at: installedPath) == version(at: bundledPath)
            let clientOK = clientRequirementMatchesCurrentApp(at: clientRequirementPath, targetBinaryPath: installedPath)
            return (versionOK && clientOK) ? .current : .outdated
        }
        return .missing
    }

    // Needs the administrator password; restarts coreaudiod (playing audio drops out for a second or two).
    // The app bundle usually sits in a user-writable location, so the driver inside could be swapped before the password is entered: after copying as root, verify the installed copy
    // against the signing requirement recorded at build time (driverDesignatedRequirement, see App/BUILD.bazel); on mismatch delete it and don't restart coreaudiod
    static func install() -> String? {
        guard FileManager.default.fileExists(atPath: bundledPath) else { return "Driver not found in app bundle" }
        let arguments = [bundledPath, installDirectory, installedPath, driverDesignatedRequirement, Bundle.main.bundlePath, clientRequirementPath]
        if let error = callAppleScriptHandler("installdriver", in: installScript, arguments: arguments) {
            let message = error[NSAppleScript.errorMessage] as? String ?? "\(error)"
            BBLogMessage("Virtual device install did not complete: \(message)")
            return message
        }
        BBLogMessage("Virtual device installed, waiting for the system audio service to reload")
        return nil
    }

    // The script source is constant: paths and the signing requirement are passed as handler parameters, not spliced into the source, and escaped with quoted form of before reaching the shell.
    // As root, in order: reject symlinks in the source tree (so cp -R doesn't copy links into HAL and verification doesn't follow them) → copy to a temp folder in the same directory →
    // verify against the signing requirement recorded at build time → write root-owned client requirement for the app → atomic replace (any failure removes the temp folder and keeps the old driver). killall failing (coreaudiod not running) doesn't count as a failure.
    private static let installScript = #"""
        on installdriver(sourcePath, installDirectory, installedPath, requirement, appPath, clientReqPath)
            set cmd to "set -e" & linefeed & ¬
                "src=" & (quoted form of sourcePath) & linefeed & ¬
                "dir=" & (quoted form of installDirectory) & linefeed & ¬
                "dst=" & (quoted form of installedPath) & linefeed & ¬
                "app=" & (quoted form of appPath) & linefeed & ¬
                "reqPath=" & (quoted form of clientReqPath) & linefeed & ¬
                "tmp=\"$dir/.bluebloom-install.$$\"" & linefeed & ¬
                "cleanup() { /bin/rm -rf \"$tmp\"; }" & linefeed & ¬
                "trap cleanup EXIT" & linefeed & ¬
                "[ -d \"$src\" ] && [ ! -L \"$src\" ]" & linefeed & ¬
                "[ -d \"$app\" ] && [ ! -L \"$app\" ]" & linefeed & ¬
                "if /usr/bin/find \"$src\" -type l | /usr/bin/grep -q .; then echo 'driver bundle contains symlinks' >&2; exit 9; fi" & linefeed & ¬
                "/bin/mkdir -p \"$dir\"" & linefeed & ¬
                "/bin/rm -rf \"$tmp\"" & linefeed & ¬
                "/bin/mkdir \"$tmp\"" & linefeed & ¬
                "/bin/cp -R -X \"$src\" \"$tmp/\"" & linefeed & ¬
                "target=\"$tmp/$(/usr/bin/basename \"$dst\")\"" & linefeed & ¬
                "[ ! -L \"$target\" ]" & linefeed & ¬
                "/usr/bin/codesign --verify --strict -R " & (quoted form of ("=" & requirement)) & " \"$target\"" & linefeed & ¬
                "/usr/sbin/chown -R root:wheel \"$target\"" & linefeed & ¬
                "/bin/chmod -R go-w \"$target\"" & linefeed & ¬
                "/usr/bin/codesign --verify --strict \"$app\"" & linefeed & ¬
                "clientReq=$(/usr/bin/codesign -d -r- \"$app\" 2>&1 | /usr/bin/sed -n 's/^# designated => //p')" & linefeed & ¬
                "test -n \"$clientReq\"" & linefeed & ¬
                "printf '%s\\n' \"$clientReq\" > \"$tmp/client-req\"" & linefeed & ¬
                "/usr/sbin/chown root:wheel \"$tmp/client-req\"" & linefeed & ¬
                "/bin/chmod 644 \"$tmp/client-req\"" & linefeed & ¬
                "/bin/mv -f \"$tmp/client-req\" \"$reqPath\"" & linefeed & ¬
                "/bin/rm -rf \"$dst\"" & linefeed & ¬
                "/bin/mv \"$target\" \"$dst\"" & linefeed & ¬
                "{ /usr/bin/killall coreaudiod 2>/dev/null || true; }"
            do shell script cmd with administrator privileges
        end installdriver
        """#

    // For uninstall: delete the installed driver (restarting coreaudiod) and, if present, stop and remove the AWDL helper in one admin prompt
    static func uninstall() -> String? {
        let fm = FileManager.default
        let hasDriver = fm.fileExists(atPath: installedPath) || fm.fileExists(atPath: clientRequirementPath)
        let hasHelper = AwdlHelperManager.isInstalledOnDisk || fm.fileExists(atPath: AwdlHelperManager.socketPath) || fm.fileExists(atPath: AwdlHelperManager.clientRequirementPath)
        guard hasDriver || hasHelper else { return nil }
        let args = [
            hasDriver ? installedPath : "",
            hasDriver ? clientRequirementPath : "",
            hasHelper ? AwdlHelperManager.label : "",
            hasHelper ? AwdlHelperManager.plistPath : "",
            hasHelper ? AwdlHelperManager.installedPath : "",
            hasHelper ? AwdlHelperManager.socketPath : "",
            hasHelper ? AwdlHelperManager.clientRequirementPath : "",
        ]
        if let error = callAppleScriptHandler("uninstallall", in: uninstallScript, arguments: args) {
            let message = error[NSAppleScript.errorMessage] as? String ?? "\(error)"
            BBLogMessage("System component removal did not complete: \(message)")
            return message
        }
        if hasDriver { BBLogMessage("Virtual device removed") }
        if hasHelper { BBLogMessage("AWDL helper removed") }
        return nil
    }

    private static let uninstallScript = #"""
        on uninstallall(driverPath, driverReqPath, daemonLabel, plistPath, helperPath, socketPath, helperReqPath)
            set cmd to "set -e" & linefeed
            if daemonLabel is not "" then
                set cmd to cmd & "{ /bin/launchctl bootout system/" & (quoted form of daemonLabel) & " 2>/dev/null || true; }" & linefeed
                set cmd to cmd & "{ /sbin/ifconfig awdl0 up 2>/dev/null || true; }" & linefeed
                set cmd to cmd & "/bin/rm -f " & (quoted form of plistPath) & " " & (quoted form of helperPath) & " " & (quoted form of socketPath) & " " & (quoted form of helperReqPath) & linefeed
            end if
            if driverPath is not "" then
                set cmd to cmd & "/bin/rm -rf " & (quoted form of driverPath) & " " & (quoted form of driverReqPath) & linefeed
                set cmd to cmd & "{ /usr/bin/killall coreaudiod 2>/dev/null || true; }"
            end if
            do shell script cmd with administrator privileges
        end uninstallall
        """#

    // Calls an AppleScript handler, passing the arguments in an Apple event. Four-char codes from OpenScripting's ASRegistry.h:
    // kASAppleScriptSuite = 'ascr', kASSubroutineEvent = 'psbr', keyASSubroutineName = 'snam'; the handler name must be all lowercase
    static func callAppleScriptHandler(_ name: String, in source: String, arguments: [String]) -> NSDictionary? {
        guard let script = NSAppleScript(source: source) else { return [NSAppleScript.errorMessage: "Invalid AppleScript"] as NSDictionary }
        let event = NSAppleEventDescriptor(eventClass: fourCharCode("ascr"), eventID: fourCharCode("psbr"), targetDescriptor: nil,
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setDescriptor(NSAppleEventDescriptor(string: name), forKeyword: fourCharCode("snam"))
        let parameters = NSAppleEventDescriptor.list()
        for (index, argument) in arguments.enumerated() {
            parameters.insert(NSAppleEventDescriptor(string: argument), at: index + 1)
        }
        event.setParam(parameters, forKeyword: fourCharCode("----"))  // keyDirectObject
        var error: NSDictionary?
        script.executeAppleEvent(event, error: &error)
        return error
    }

    private static func fourCharCode(_ code: String) -> FourCharCode {
        code.utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
    }
}

// MARK: - Headphone buttons → the system's "Now Playing" app

// By default the buttons become MRMediaRemoteSendCommand calls, a private framework call (prototype and command numbers
// kMRPlay=0 … kMRPreviousTrack=5 from community reverse engineering) that recent macOS versions may ignore for some players.
// With the "Headphone buttons as media keys" setting (off by default, as asked in the review of PR #13, 2026-12-10) they
// become the same system-defined media key events a keyboard's play/next/previous keys send, which macOS routes to whatever
// app currently plays. The setting picks one path, with no fallback between them (approved 2026-12-10): on, the buttons only
// become media keys; off, only MediaRemote. Posting events needs the Accessibility permission, checked at every press: with
// the setting on and the permission missing (never given, or revoked while the app runs) the press sends nothing and the
// system prompt asks for it, once until it is granted again; granted, the next press works without a relaunch.
// Play and pause both become the play/pause key, a toggle, so a PLAY that arrives while sound plays and a PAUSE / STOP while
// it does not are dropped: the headphones send them from the status Blue Bloom reported, which can lag by up to the 200 ms
// idle tick, and the toggle would invert the state. MediaRemote commands are not toggles and are never dropped
@MainActor
enum MediaKeys {
    private typealias SendCommand = @convention(c) (UInt32, CFDictionary?) -> Bool
    private static let send: SendCommand? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY),
              let symbol = dlsym(handle, "MRMediaRemoteSendCommand") else { return nil }
        return unsafeBitCast(symbol, to: SendCommand.self)
    }()

    // NX_KEYTYPE_* from IOKit/hidsystem/ev_keymap.h
    private static let keyPlay: Int32 = 16, keyNext: Int32 = 17, keyPrevious: Int32 = 18

    // Whether events can be posted right now, asked at every press. AXIsProcessTrusted follows the permission while the app
    // runs, both ways (tested 2026-12-10, macOS 27.2: granting and revoking took effect at the next press);
    // CGPreflightPostEventAccess keeps the answer it had at launch, so it is not used here
    static var canPostKeys: Bool { AXIsProcessTrusted() }

    // A press found the permission missing and showed the prompt; cleared once a press finds it granted
    private static var askedSinceTrusted = false

    // Called when the setting is turned on, and by the first press that finds the permission missing.
    // Not trusted: show the system prompt. Only when this is a new build (after a reinstall), first clear this app's own
    // Accessibility entry (approved 2026-12-10: "only at a new reinstall, not at every launch"). An entry left by an earlier
    // build with another code signature stays listed and switched on in System Settings, but no longer applies to this one,
    // and while it is there macOS shows no prompt: the permission would look given and the buttons would do nothing. The
    // build is told apart by its code directory hash; the last build that was trusted or cleared the entry is remembered, so
    // the same build never clears it again: not at a relaunch, not when the setting is turned on again, and not after the
    // user switched the entry off. tccutil only resets the entry of the given bundle identifier and needs no administrator rights
    private static let buildKey = "AccessibilityBuild"

    // This build's code directory hash (hex), nil if it cannot be read
    private static let buildID: String? = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let unique = (info as NSDictionary?)?[kSecCodeInfoUnique] as? Data else { return nil }
        return unique.map { String(format: "%02x", $0) }.joined()
    }()

    // The permission works for this build: remember it, so a later missing permission is the user's choice, not a stale entry
    private static func rememberTrustedBuild() {
        guard let buildID, UserDefaults.standard.string(forKey: buildKey) != buildID else { return }
        UserDefaults.standard.set(buildID, forKey: buildKey)
    }

    // At launch: a build that already has the permission is remembered, before the user might switch it off
    static func noteLaunch() {
        if canPostKeys { rememberTrustedBuild() }
    }

    // A tccutil reset is running; the prompt comes when it ends, so a press meanwhile does not start a second one
    private static var resetRunning = false

    // Called by the Settings toggle and by a button press. Marks the prompt as shown, so a press that comes before the
    // permission is granted does not bring up a second one right after the first. stillWanted: whether the setting is on,
    // asked again when tccutil ended: turned off, or the permission granted, in the meantime, no prompt comes up
    static func requestAccess(stillWanted: @escaping @MainActor () -> Bool) {
        guard !canPostKeys else {
            askedSinceTrusted = false
            rememberTrustedBuild()
            return
        }
        askedSinceTrusted = true
        guard !resetRunning else { return }
        guard let buildID, UserDefaults.standard.string(forKey: buildKey) != buildID, let bundleID = Bundle.main.bundleIdentifier else {
            BBLogMessage("Accessibility: no permission, asking for it")
            showPrompt()
            return
        }
        // tccutil runs off the main thread (waiting for it there blocks for tens of milliseconds and lets timers and main-queue
        // work run in the middle of the caller); the prompt comes back on the main queue when it ends. The build is remembered
        // only when the reset succeeded, so a failed one is tried again at the next request instead of being skipped for this build
        resetRunning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let reset = Process()
            reset.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            reset.arguments = ["reset", "Accessibility", bundleID]
            reset.standardOutput = FileHandle.nullDevice
            reset.standardError = FileHandle.nullDevice
            reset.terminationHandler = { process in
                let status = process.terminationStatus
                DispatchQueue.main.async {
                    resetRunning = false
                    if status == 0 { UserDefaults.standard.set(buildID, forKey: buildKey) }
                    BBLogMessage(status == 0
                        ? "Accessibility: no permission on a new build, cleared this app's old entry and asking again"
                        : "Accessibility: no permission on a new build, clearing this app's old entry failed (tccutil exit \(status)); asking again")
                    promptAfterReset(stillWanted: stillWanted)
                }
            }
            do {
                try reset.run()
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    resetRunning = false
                    BBLogMessage("Accessibility: no permission on a new build, could not run tccutil (\(message)); asking again")
                    promptAfterReset(stillWanted: stillWanted)
                }
            }
        }
    }

    private static func promptAfterReset(stillWanted: @MainActor () -> Bool) {
        if canPostKeys {
            askedSinceTrusted = false
            rememberTrustedBuild()
        } else if stillWanted() {
            showPrompt()
        } else {
            askedSinceTrusted = false
            BBLogMessage("Accessibility: media keys were turned off meanwhile, not asking")
        }
    }

    private static func showPrompt() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    // asKeys: the "Headphone buttons as media keys" setting
    static func handle(_ operation: UInt8, soundPlaying: Bool, asKeys: @escaping @MainActor () -> Bool, volume: VolumeSync?) {
        let key: Int32, command: UInt32
        switch Int(operation) {
        case Int(AvrcpOperation.play.rawValue): key = keyPlay; command = 0
        case Int(AvrcpOperation.pause.rawValue): key = keyPlay; command = 1
        case Int(AvrcpOperation.stop.rawValue): key = keyPlay; command = 3
        case Int(AvrcpOperation.forward.rawValue): key = keyNext; command = 4
        case Int(AvrcpOperation.backward.rawValue): key = keyPrevious; command = 5
        case Int(AvrcpOperation.volumeUp.rawValue): volume?.stepVolume(1); return
        case Int(AvrcpOperation.volumeDown.rawValue): volume?.stepVolume(-1); return
        default:
            BBLogMessage(String(format: "Headphone button 0x%02X not handled", operation))
            return
        }
        if asKeys() {
            guard canPostKeys else {
                let ask = !askedSinceTrusted
                BBLogMessage(String(format: "Headphone button 0x%02X not sent: media keys are on but Blue Bloom has no Accessibility permission%@",
                                    operation, ask ? " (asking for it)" : ""))
                if ask { requestAccess(stillWanted: asKeys) }
                return
            }
            askedSinceTrusted = false
            rememberTrustedBuild()
            if key == keyPlay && (command == 0) == soundPlaying {
                BBLogMessage(String(format: "Headphone button 0x%02X ignored: sound is %@", operation, soundPlaying ? "already playing" : "not playing"))
                return
            }
            let posted = postMediaKey(key)
            BBLogMessage(String(format: "Headphone button 0x%02X → media key %d: %@", operation, key, posted ? "posted" : "could not create the key event"))
            return
        }
        let ok = send?(command, nil) ?? false
        BBLogMessage(String(format: "Headphone button 0x%02X → media command %u: %@", operation, command, ok ? "sent" : "send failed"))
    }

    // Posts the key down and up; false if an event could not be created. Both are created before either is posted, so a
    // failure never leaves a key down without its key up
    private static func postMediaKey(_ key: Int32) -> Bool {
        let events = [true, false].compactMap { down -> CGEvent? in
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
            let data1 = Int((key << 16) | ((down ? 0xA : 0xB) << 8))
            return NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0,
                                      windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1)?.cgEvent
        }
        guard events.count == 2 else { return false }
        events.forEach { $0.post(tap: .cghidEventTap) }
        return true
    }

    // Calls: resume the Now Playing app after a call (a MediaRemote play, not a toggle)
    static func resumeAfterCall() {
        let ok = send?(0, nil) ?? false
        BBLogMessage("Call: asked the Now Playing app to play again: \(ok ? "sent" : "send failed")")
    }
}

// MARK: - Login item

enum LoginItem {
    static var enabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            BBLogMessage("Failed to \(enabled ? "add" : "remove") login item: \(error.localizedDescription)")
        }
    }
}

// MARK: - macOS version

// The private XPC protocol for talking to bluetoothd directly (message numbers, key names, call order) was observed on these major macOS versions; a system update may change it.
// On untested versions the headphones aren't taken over by default (left to macOS) until the user confirms in the setup checklist; the confirmation is stored per major version and asked again on a new one
enum Compatibility {
    static let testedMajorVersions: Set<Int> = [26, 27]

    static var majorVersion: Int { ProcessInfo.processInfo.operatingSystemVersion.majorVersion }
    static var isTested: Bool { testedMajorVersions.contains(majorVersion) }

    static var versionText: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion)"
    }
}

// MARK: - Leftovers of earlier versions

// Up to 0.1.4, a setting paused AirDrop and AirPlay discovery while streaming, through a separate helper that kept the Wi-Fi
// peer-to-peer interface (AWDL) down while a flag file existed (GitHub issue #5). It was removed in 0.1.5: measured on 2026-11-04,
// AWDL activity did not affect the stream, and the dropouts came from Bluetooth LE scans that macOS runs on the same radio.
// 0.1.2 created the flag file even without the helper; remove one that is left over, and the setting
enum LegacyCleanup {
    static func run() {
        let flagPath = "/Users/Shared/.aptx-awdl-suppress"
        if FileManager.default.fileExists(atPath: flagPath) {
            try? FileManager.default.removeItem(atPath: flagPath)
            BBLogMessage("Removed the AirDrop/AirPlay pause flag file left by an earlier version")
        }
        UserDefaults.standard.removeObject(forKey: "AwdlSuppress")
    }
}
