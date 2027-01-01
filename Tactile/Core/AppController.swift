//
//  AppController.swift
//  Tactile
//

import AppKit
import Combine
import os
import QuartzCore

/// Owns the app's state and the feedback pipeline. The pipeline is torn down
/// completely whenever it shouldn't run (disabled, paused, or missing
/// permission) so an inactive Tactile costs nothing.
@MainActor
final class AppController: ObservableObject {
    static let shared = AppController()

    let settings: SettingsStore
    let localization: LocalizationController
    let permission = PermissionManager()

    private let cursorMonitor = CursorMonitor()
    private let keyboardMonitor = KeyboardMonitor()
    private let resolver = ElementResolver()
    private let feedback: FeedbackController
    private let bridge = BrowserBridgeServer()
    private let indicator = HoverIndicator()
    /// Who plays and records audio: feeds sound alerts and music haptics.
    private let audioClients = AudioProcessMonitor()
    /// Feel the music. Exposed for the Music pane's live readout.
    let music = MusicHaptics()
    private let soundAlerts = SoundAlertCenter()
    private let notifications = NotificationBannerWatcher()
    private let charger = PowerSourceWatcher()
    private let playCommand = PlayCommandServer()

    @Published private(set) var isActive = false
    @Published private(set) var pausedUntil: Date?
    @Published private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    /// True while Low Power Mode is what keeps Tactile quiet.
    var isPausedForLowPower: Bool { settings.pauseInLowPowerMode && lowPowerMode }

    private var resumeTimer: Timer?
    private var cancellables: Set<AnyCancellable> = []
    private let log = Logger(subsystem: "com.masonchen.Tactile", category: "app")

    /// Bundle IDs whose web content the browser bridge owns. Chrome only for now.
    private static let bridgedBrowserIDs: Set<String> = ["com.google.Chrome"]

    /// Bridge state. The extension is a *supplement*, never an exclusive
    /// owner: the accessibility path always runs, and the two are deduped
    /// against each other by the shared fire region in FeedbackController
    /// (the extension reports each element's screen rect for exactly this).
    /// Exclusive ownership was tried and abandoned - the extension sees less
    /// than the accessibility tree in places (oversized rows, uninstrumented
    /// chrome:// pages) and its service worker adds wake-up latency, so
    /// gating the AX path on it caused dead spots and lag.
    private var bridgeConnected = false
    private var frontmostIsBridgedBrowser = false
    private var frontmostIsExcluded = false

    private init() {
        let settings = SettingsStore()
        let localization = LocalizationController(settings: settings)
        self.settings = settings
        self.localization = localization
        self.feedback = FeedbackController(
            config: settings.makeConfig(languageIdentifier: localization.resolvedPack.identifier),
            languagePacks: localization.registry
        )
    }

    func bootstrap() {
        cursorMonitor.onSample = { [weak self] point in
            self?.resolver.resolve(at: point)
        }
        cursorMonitor.onScreenEdge = { [weak self] in
            self?.feedback.screenEdgeBump()
        }
        cursorMonitor.onScroll = { [weak self] lines in
            self?.feedback.handleScrollDelta(lines)
        }
        resolver.onResolve = { [weak self] point, resolved in
            self?.feedback.handle(point: point, resolved: resolved)
        }
        feedback.onSkipRegionUpdate = { [weak self] region in
            self?.cursorMonitor.skipRegion = region
        }
        feedback.onHoverState = { [weak self] kind, frame, caption in
            self?.indicator.setState(kind: kind, frame: frame, caption: caption)
        }
        feedback.onFire = { [weak self] in
            self?.indicator.flashFire()
            // Music pulses never land on top of an interface tick.
            self?.music.interfaceTapped()
        }
        cursorMonitor.onClick = { [weak self] point in
            // Clicks change the UI under the cursor (menus open, pages
            // navigate) - cached frames stop meaning anything.
            self?.feedback.invalidateAfterClick(at: point)
        }

        // Keyboard haptics. A recorded combo wins and plays its own waveform;
        // otherwise the shortcut / every-key / modifier settings decide.
        // Events are compared and discarded; nothing is stored (see monitor docs).
        keyboardMonitor.onKeyDown = { [weak self] keyCode, modifiers in
            guard let self else { return }
            if let combo = self.settings.keyCombos.first(where: { $0.matches(keyCode: keyCode, modifiers: modifiers) }) {
                self.feedback.keyboardFire(combo.waveform)
                return
            }
            let isShortcut = !modifiers.intersection([.command, .option, .control]).isEmpty
            if self.settings.keyboardAllKeys || (self.settings.keyboardShortcuts && isShortcut) {
                self.feedback.keyboardFire()
            }
        }
        keyboardMonitor.onModifierDown = { [weak self] in
            guard let self, self.settings.keyboardModifierKeys else { return }
            self.feedback.keyboardFire()
        }

        bridge.onEvent = { [weak self] message in
            self?.handleBridgeEvent(message)
        }
        bridge.onConnectionChange = { [weak self] connected in
            guard let self else { return }
            self.bridgeConnected = connected
            if !connected {
                // A hard drop (extension crash/reload) can't send a "leave", so
                // end any in-progress feel - otherwise a hover buzz would run on.
                self.feedback.reset()
            }
        }

        // Sounds you might not hear, felt instead: an app starting to play,
        // a notification banner, the charger connecting.
        audioClients.onChange = { [weak self] in
            guard let self else { return }
            self.soundAlerts.update(playing: self.audioClients.playing)
            self.music.clientsChanged(playing: self.audioClients.playing, recording: self.audioClients.recording)
        }
        soundAlerts.fire = { [weak self] waveform in
            self?.feedback.alertFire(waveform)
        }
        notifications.onBanner = { [weak self] in
            guard let self else { return }
            self.feedback.alertFire(self.settings.notificationWaveform)
        }
        charger.onChargerConnected = { [weak self] in
            guard let self else { return }
            self.feedback.alertFire(self.settings.chargerWaveform)
        }
        // `Tactile play` from a script.
        playCommand.onPlay = { [weak self] name in self?.playHaptic(named: name) }
        playCommand.start()
        // A Coast phone arriving or leaving moves where the music is felt.
        PhoneHapticEngine.shared.$phoneName
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateMusic() }
            .store(in: &cancellables)
        // A haptic mouse connecting, leaving, or going quiet moves both the
        // ticks and the music.
        MouseHapticEngine.shared.$isConnected
            .combineLatest(MouseHapticEngine.shared.$isAvailable)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.feedback.applyDeviceRouting()
                self?.updateMusic()
            }
            .store(in: &cancellables)
        // A trackpad reconnecting gets a new actuator; the music still
        // holds the old one.
        ActuatorHapticEngine.shared?.onActuatorsChanged = { [weak self] in self?.updateMusic() }
        // Back from System Settings, the audio permission may have changed.
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.music.refreshPermission() }
            .store(in: &cancellables)

        settings.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.settingsDidChange() }
            .store(in: &cancellables)

        localization.$resolvedPack
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.pushConfig()
                // Only a running pipeline has a caption on screen to translate.
                if self.isActive { self.feedback.refreshLocalizedPresentation() }
            }
            .store(in: &cancellables)

        permission.$isTrusted
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshPipelineState() }
            .store(in: &cancellables)

        // Posted on a background thread whenever Low Power Mode flips.
        NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
                self?.refreshPipelineState()
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.frontmostDidChange() }
            .store(in: &cancellables)

        // If the app quit while a per-app profile was active, put the
        // user's own settings back before anything else runs.
        settings.restoreStrandedOverride()

        frontmostDidChange()
        refreshPipelineState()
    }

    func pause(for interval: TimeInterval) {
        pausedUntil = Date().addingTimeInterval(interval)
        resumeTimer?.invalidate()
        resumeTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.resume() }
        }
        refreshPipelineState()
    }

    func resume() {
        pausedUntil = nil
        resumeTimer?.invalidate()
        resumeTimer = nil
        refreshPipelineState()
    }

    /// Plays a preset or a saved haptic for a script. Returns what went
    /// wrong, or nil. Terminal output, so English like every other command.
    private func playHaptic(named name: String) -> String? {
        guard isActive else { return "Tactile is off or paused." }
        guard let waveform = PlayCommand.waveform(
            named: name, saved: settings.customHaptics, localizer: localization.localizer
        ) else { return "No haptic named \"\(name)\"." }
        feedback.alertFire(waveform, reason: "command")
        return nil
    }

    private func settingsDidChange() {
        pushConfig()
        refreshPipelineState()
    }

    private func refreshPipelineState() {
        let shouldRun = settings.isEnabled && permission.isTrusted && pausedUntil == nil && !isPausedForLowPower
        guard shouldRun != isActive else { return }
        isActive = shouldRun
        if shouldRun {
            pushConfig()
            startPipeline()
        } else {
            stopPipeline()
        }
    }

    // MARK: - Pipeline

    private func pushConfig() {
        feedback.config = settings.makeConfig(languageIdentifier: localization.resolvedPack.identifier)
        // Tell Coast whether Tactile owns the phone's hover feedback, so
        // Coast's own hover ticks stand down while we target the phone.
        PhoneHapticEngine.shared.setClaim(settings.hapticDevice == .iphone)
        cursorMonitor.sampleInterval = 1.0 / max(settings.pollingHz, 1)
        cursorMonitor.unthrottled = settings.noLagMode
        cursorMonitor.screenEdgesEnabled = settings.screenEdgesEnabled
        resolver.wantsWindow = settings.windowBoundsEnabled
        resolver.wantsFocusedWindow = settings.focusedWindowButtonsOnly
        // The exclusion list may have just changed - re-evaluate the app
        // that's already frontmost, not only the next one to activate.
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        frontmostIsExcluded = bundleID.map { settings.excludedBundleIDs.contains($0) } ?? false
        updateBridge()
        updateIndicator()
        updateKeyboardMonitor()
        updateAlerts()
        updateMusic()
    }

    /// Runs each alert source only while it's on and the pipeline runs.
    /// None of them costs anything between events.
    private func updateAlerts() {
        soundAlerts.configuration = SoundAlertCenter.Configuration(
            enabled: settings.soundAlertsEnabled,
            rules: settings.soundAlertRules,
            otherApps: settings.soundAlertOtherApps,
            otherAppsWaveform: settings.soundAlertOtherAppsWaveform,
            skipFrontmost: settings.soundAlertSkipFrontmost
        )
        // The client monitor feeds both sound alerts and music haptics.
        let wantsClients = isActive && (settings.soundAlertsEnabled || settings.musicHapticsEnabled)
        if wantsClients, !audioClients.isRunning {
            soundAlerts.reset()
            audioClients.start()
        } else if !wantsClients, audioClients.isRunning {
            audioClients.stop()
            soundAlerts.reset()
            music.clientsChanged(playing: [], recording: [])
        }
        let wantsNotifications = isActive && settings.notificationHapticsEnabled
        if wantsNotifications, !notifications.isRunning {
            notifications.start()
        } else if !wantsNotifications, notifications.isRunning {
            notifications.stop()
        }
        let wantsCharger = isActive && settings.chargerHapticsEnabled
        if wantsCharger, !charger.isRunning {
            charger.start()
        } else if !wantsCharger, charger.isRunning {
            charger.stop()
        }
    }

    /// Music haptics follows the settings, the pipeline state, and the
    /// device choice (a trackpad, all of them, the Coast phone, or a
    /// haptic mouse).
    private func updateMusic() {
        music.update(
            MusicHaptics.Configuration(
                enabled: settings.musicHapticsEnabled,
                intensity: settings.musicIntensity,
                texture: settings.musicTexture,
                pauseWhileNavigating: settings.musicPauseWhileNavigating,
                pauseDuringCalls: settings.musicPauseDuringCalls,
                syncOffsetMs: settings.musicSyncOffsetMs
            ),
            pulser: .current(device: settings.hapticDevice, enhanced: settings.useEnhancedHaptics),
            pipelineActive: isActive
        )
        // Cursor activity rests the music; no hook at all when it's off.
        cursorMonitor.onActivity = isActive && settings.musicHapticsEnabled
            ? { [weak self] in self?.music.cursorMoved() }
            : nil
    }

    /// Runs the key monitor only while the pipeline is active and the feature
    /// is on. No key observation exists when keyboard haptics are off.
    private func updateKeyboardMonitor() {
        let shouldRun = isActive && settings.keyboardHapticsEnabled
        if shouldRun, !keyboardMonitor.isRunning {
            keyboardMonitor.start()
        } else if !shouldRun, keyboardMonitor.isRunning {
            keyboardMonitor.stop()
        }
    }

    /// Quiets the key monitor while a shortcut recorder is capturing, so
    /// recording a combo doesn't fire haptics mid-press.
    func setKeyboardCaptureSuspended(_ suspended: Bool) {
        keyboardMonitor.suspended = suspended
    }

    private func updateIndicator() {
        indicator.circleEnabled = settings.hoverCircleEnabled
        indicator.outlineEnabled = settings.elementHighlightEnabled
        indicator.crosshairEnabled = settings.crosshairEnabled
        indicator.captionEnabled = settings.hoverCaptionEnabled
        indicator.fireFlashEnabled = settings.fireFlashEnabled
        indicator.circleDiameter = settings.hoverCircleDiameter
        indicator.circleFilled = settings.hoverCircleFilled
        indicator.circleStrokeWidth = settings.hoverCircleStrokeWidth
        indicator.outlineWidth = settings.elementHighlightWidth
        indicator.crosshairWidth = settings.crosshairWidth
        indicator.clickableColor = NSColor(hexString: settings.clickableColorHex) ?? .systemGreen
        indicator.dangerColor = NSColor(hexString: settings.dangerColorHex) ?? .systemRed
        // Raw moves feed every cursor-tracking aid; nil when none is on so an
        // aid-free setup costs nothing per mouse event.
        cursorMonitor.onRawMove = indicator.wantsRawMoves
            ? { [weak self] point in self?.indicator.moveCircle(to: point) }
            : nil
        if !indicator.wantsRawMoves, !settings.elementHighlightEnabled, !settings.fireFlashEnabled {
            indicator.hideAll()
        }
    }

    private func startPipeline() {
        cursorMonitor.start()
        // Coast link: lets a connected iPhone appear in the device chooser
        // and carry the ticks. Local socket client, does nothing when Coast
        // isn't around.
        PhoneHapticEngine.shared.start()
        // A mouse with a haptic motor, found over its own HID channel.
        // Waits on the system to report one; nothing polls.
        MouseHapticEngine.shared.hold(.pipeline)
    }

    private func stopPipeline() {
        cursorMonitor.stop()
        keyboardMonitor.stop()
        feedback.reset()
        bridge.stop()
        PhoneHapticEngine.shared.stop()
        MouseHapticEngine.shared.release(.pipeline)
        indicator.hideAll()
        // isActive is already false: these tear down.
        updateAlerts()
        updateMusic()
    }

    // MARK: - Browser bridge

    /// Starts or stops the local socket server to match the setting and pipeline
    /// state, installing the native-messaging manifest the first time it's
    /// enabled so Chrome can find the host.
    private func updateBridge() {
        let shouldRun = isActive && settings.browserIntegrationEnabled
        log.debug("updateBridge shouldRun=\(shouldRun, privacy: .public) isActive=\(self.isActive, privacy: .public) setting=\(self.settings.browserIntegrationEnabled, privacy: .public) running=\(self.bridge.isRunning, privacy: .public)")
        if shouldRun, !bridge.isRunning {
            NativeMessagingManifest.install()
            bridge.start()
        } else if !shouldRun, bridge.isRunning {
            bridge.stop()
        }
    }

    /// Re-writes the native-messaging manifest (e.g. after moving the app) and
    /// ensures the socket server is up. Surfaced by the Settings "set up" action.
    func reinstallBrowserBridge() {
        NativeMessagingManifest.install()
        updateBridge()
    }

    var browserBridgeInstalled: Bool { NativeMessagingManifest.isInstalled }

    private func handleBridgeEvent(_ message: BridgeMessage) {
        guard settings.browserIntegrationEnabled, frontmostIsBridgedBrowser, !frontmostIsExcluded else { return }
        // Hovers without a rect come from an outdated extension build. They
        // can't be deduped against the accessibility path, so rather than
        // risk doubled feedback they're dropped - the AX path covers Chrome
        // fully on its own until the extension is reloaded.
        if message.type == "hover", message.cgRect == nil { return }
        guard message.type != "ping" else { return }
        feedback.handleBridge(message)
    }

    private func frontmostDidChange() {
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        frontmostIsBridgedBrowser = bundleID.map(Self.bridgedBrowserIDs.contains) ?? false
        frontmostIsExcluded = bundleID.map { settings.excludedBundleIDs.contains($0) } ?? false
        if !frontmostIsBridgedBrowser {
            // Left the browser: forget any half-entered web element.
            feedback.reset()
        }
        soundAlerts.frontmostChanged(to: bundleID)
        applyPerAppProfile(for: bundleID)
    }

    /// Per-app profiles: entering an app with an assigned profile applies it
    /// (saving the current settings first); entering an unassigned app puts
    /// them back. Tactile itself is neutral, so opening Settings to tweak
    /// while testing another app never flips the profile underfoot.
    private func applyPerAppProfile(for bundleID: String?) {
        guard bundleID != Bundle.main.bundleIdentifier else { return }
        if let bundleID,
           let profileID = settings.appProfiles[bundleID],
           let profile = settings.profiles.first(where: { $0.id == profileID }) {
            settings.beginPerAppOverride(applying: profile)
        } else {
            settings.endPerAppOverride()
        }
    }
}
