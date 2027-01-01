//
//  PlayCommand.swift
//  Tactile
//
//  `Tactile play "Double Tap"`: plays a preset or a saved haptic from a
//  script. The command is this same binary; main.swift branches here before
//  AppKit starts. It hands the name to the running app over a local message
//  port, which answers with nothing on success or a sentence on failure.
//  Play is all the port can do.
//

import CoreFoundation
import Darwin
import Foundation

/// The terminal side.
enum PlayCommand {
    static let portName = "com.masonchen.Tactile.play"

    private static let usage = "Usage: Tactile play <haptic name>"

    /// True when the first argument is a word rather than a flag. Xcode and
    /// Launch Services only ever pass flags, and a mistyped command should
    /// explain itself, not start a second Tactile.
    static func isCommandLaunch(_ arguments: [String]) -> Bool {
        arguments.count > 1 && !arguments[1].hasPrefix("-")
    }

    /// Sends the name to the app and returns the exit status.
    static func run(_ arguments: [String]) -> Int32 {
        let name = arguments.dropFirst(2).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard arguments[1] == "play", !name.isEmpty else {
            return fail(usage, status: EX_USAGE)
        }
        guard let port = CFMessagePortCreateRemote(nil, portName as CFString) else {
            return fail("Tactile is not running.", status: EX_UNAVAILABLE)
        }
        var reply: Unmanaged<CFData>?
        let sent = CFMessagePortSendRequest(
            port, 0, Data(name.utf8) as CFData, 2, 2, CFRunLoopMode.defaultMode.rawValue, &reply
        )
        guard sent == kCFMessagePortSuccess, let answer = reply?.takeRetainedValue() as Data? else {
            return fail("Tactile did not answer.", status: EX_UNAVAILABLE)
        }
        guard answer.isEmpty else {
            return fail(String(decoding: answer, as: UTF8.self), status: EXIT_FAILURE)
        }
        return EXIT_SUCCESS
    }

    private static func fail(_ message: String, status: Int32) -> Int32 {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        return status
    }

    /// The haptic a name stands for. Saved haptics win over presets. Case,
    /// spaces, and punctuation don't matter, so `double-tap` works, and a
    /// preset answers to its English name in every language.
    static func waveform(named name: String, saved: [CustomHaptic], localizer: Localizer) -> HapticWaveform? {
        if let exact = saved.first(where: { $0.name == name }) { return exact.waveform }
        let wanted = simplified(name)
        guard !wanted.isEmpty else { return nil }
        if let match = saved.first(where: { simplified($0.name) == wanted }) { return match.waveform }
        return WaveformPreset.allCases.first {
            simplified($0.rawValue) == wanted || simplified($0.localizedName(using: localizer)) == wanted
        }?.waveform
    }

    private static func simplified(_ name: String) -> String {
        String(String.UnicodeScalarView(name.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
    }
}

/// The app side: a message port on the main run loop. Costs nothing between
/// requests.
@MainActor
final class PlayCommandServer {
    /// Plays the named haptic. Returns what went wrong, or nil.
    var onPlay: ((String) -> String?)?

    private var port: CFMessagePort?

    /// Retries for a while: the instance this one replaces may still hold
    /// the name.
    func start(attempts: Int = 10) {
        guard port == nil else { return }
        var context = CFMessagePortContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        let callback: CFMessagePortCallBack = { _, _, data, info in
            guard let info else { return nil }
            let server = Unmanaged<PlayCommandServer>.fromOpaque(info).takeUnretainedValue()
            let name = String(decoding: (data as Data?) ?? Data(), as: UTF8.self)
            let problem = MainActor.assumeIsolated { server.onPlay?(name) }
            return Unmanaged.passRetained(Data((problem ?? "").utf8) as CFData)
        }
        guard let created = CFMessagePortCreateLocal(nil, PlayCommand.portName as CFString, callback, &context, nil),
              let source = CFMessagePortCreateRunLoopSource(nil, created, 0)
        else {
            guard attempts > 1 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.start(attempts: attempts - 1)
            }
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        port = created
    }
}
