//  PEQAudioEngine.swift
//  Low-overhead audio engine driving the 64-bit C DSP + CoreAudio RemoteIO unit directly,
//  hosting the ETLinkReceiver loopback socket, adaptive I/O buffers, and A2DP/wired routing.

import AVFoundation
import Combine
import Foundation
import Network
import os

private func myPEQDSPHibernationTrampoline(_ hibernating: Bool) {
    Task { @MainActor in
        PEQAudioEngine.shared.handleRenderHibernationChange(hibernating)
    }
}

@MainActor
public final class PEQAudioEngine: ObservableObject {
    public static let shared = PEQAudioEngine()

    @Published public private(set) var isEngineRunning: Bool = false
    @Published public private(set) var isReceiverListening: Bool = false
    @Published public private(set) var isStreamingAudio: Bool = false
    @Published public private(set) var isIdleHibernating: Bool = false
    @Published public private(set) var isEcoStandby: Bool = false
    @Published public private(set) var sampleRate: Double = 48000.0
    @Published public private(set) var outputRouteName: String = "System Output"
    @Published public private(set) var isHeadphoneConnected: Bool = false
    @Published public private(set) var isLoopbackDetected: Bool = false
    @Published public private(set) var bufferedFrames: UInt32 = 0
    @Published public private(set) var receivedFrames: UInt64 = 0
    @Published public private(set) var lastErrorMessage: String?

    @Published public var isMasterEnabled: Bool = true {
        didSet {
            guard isInitialized else { return }
            UserDefaults.standard.set(isMasterEnabled, forKey: Self.masterEnabledDefaultsKey)
            applyCurrentParameters()
        }
    }

    @Published public var isEcoModeEnabled: Bool = true {
        didSet {
            guard isInitialized else { return }
            UserDefaults.standard.set(isEcoModeEnabled, forKey: Self.ecoModeDefaultsKey)
            if !isEcoModeEnabled {
                ecoStandbyWorkItem?.cancel()
                ecoStandbyWorkItem = nil
                if isEcoStandby && !isInterrupted {
                    isEcoStandby = false
                    start()
                }
            } else if isInBackground {
                scheduleEcoStandbyCheck()
            }
        }
    }

    @Published public var isLowLatencyEnabled: Bool = false {
        didSet {
            guard isInitialized else { return }
            UserDefaults.standard.set(isLowLatencyEnabled, forKey: Self.lowLatencyDefaultsKey)
            updateIOBufferDuration(activeStream: isStreamingAudio, force: true)
        }
    }

    @Published public var isLimiterEnabled: Bool = true {
        didSet {
            guard isInitialized else { return }
            UserDefaults.standard.set(isLimiterEnabled, forKey: Self.limiterEnabledDefaultsKey)
            MyPEQDSPSetLimiterEnabled(isLimiterEnabled)
        }
    }

    public let advertisedServiceName: String

    private static let linkFixedSampleRate: Double = 48000.0
    private static let musicEcoIOBufferDuration: TimeInterval = 0.040
    private static let lowLatencyIOBufferDuration: TimeInterval = 0.010
    private static let idleIOBufferDuration: TimeInterval = 0.093
    private static let ecoStandbyGraceSeconds: TimeInterval = 30.0
    private static let masterEnabledDefaultsKey = "cz.lubos.mypeq.masterEnabled"
    private static let ecoModeDefaultsKey = "cz.lubos.mypeq.ecoModeEnabled"
    private static let lowLatencyDefaultsKey = "cz.lubos.mypeq.lowLatencyEnabled"
    private static let limiterEnabledDefaultsKey = "cz.lubos.mypeq.limiterEnabled"
    private let logger = Logger(subsystem: "cz.lubos.mypeq", category: "audio-engine")

    private var activeProfile: EQProfile?
    private var isInitialized = false
    private var isSpeakerOverrideActive = false
    private var routeEscapeAttempts = 0
    private var lastRouteEscapeTime: TimeInterval = 0
    private var lastStartAttempt: TimeInterval = 0
    private var isInterrupted = false
    private var lastObservedReceivedFrames: UInt64 = 0
    private var appliedBufferDuration: TimeInterval = -1.0
    private var isInBackground = false

    private var statusTimer: Timer?
    private var ecoStandbyWorkItem: DispatchWorkItem?
    private var notificationTokens: [NSObjectProtocol] = []
    private var hasTriggeredLocalNetworkPrompt = false
    private var localNetworkBrowser: NWBrowser?

    private init() {
        self.advertisedServiceName = String(cString: MyPEQReceiverGetServiceName())
        if UserDefaults.standard.object(forKey: Self.masterEnabledDefaultsKey) != nil {
            self.isMasterEnabled = UserDefaults.standard.bool(forKey: Self.masterEnabledDefaultsKey)
        }
        if UserDefaults.standard.object(forKey: Self.ecoModeDefaultsKey) != nil {
            self.isEcoModeEnabled = UserDefaults.standard.bool(forKey: Self.ecoModeDefaultsKey)
        }
        if UserDefaults.standard.object(forKey: Self.lowLatencyDefaultsKey) != nil {
            self.isLowLatencyEnabled = UserDefaults.standard.bool(forKey: Self.lowLatencyDefaultsKey)
        }
        if UserDefaults.standard.object(forKey: Self.limiterEnabledDefaultsKey) != nil {
            self.isLimiterEnabled = UserDefaults.standard.bool(forKey: Self.limiterEnabledDefaultsKey)
        }
        MyPEQDSPSetMasterEnabled(self.isMasterEnabled)
        MyPEQDSPSetLimiterEnabled(self.isLimiterEnabled)
        self.isInitialized = true
        // Keep 127.0.0.1:47102 (ET_LINK_PORT) open immediately so MediaDeviceExtension can connect at any time.
        self.isReceiverListening = MyPEQReceiverStart()
        installSessionObservers()
    }

    public func start() {
        ecoStandbyWorkItem?.cancel()
        ecoStandbyWorkItem = nil
        isEcoStandby = false

        if isEngineRunning && MyPEQDSPIsRunning() {
            if !isInBackground && statusTimer == nil {
                startStatusTimer()
            }
            refreshStatusSnapshot()
            return
        }

        isInterrupted = false
        lastStartAttempt = ProcessInfo.processInfo.systemUptime
        lastErrorMessage = nil

        if !MyPEQReceiverIsRunning() {
            isReceiverListening = MyPEQReceiverStart()
        } else {
            isReceiverListening = true
        }
        if !isReceiverListening {
            lastErrorMessage = "Loopback socket bind failed on port \(ET_LINK_PORT)."
        }

        configureAudioSession()
        triggerLocalNetworkPermissionIfNeeded()

        let sessionRate = AVAudioSession.sharedInstance().sampleRate
        sampleRate = sessionRate > 0 ? sessionRate : Self.linkFixedSampleRate
        MyPEQReceiverSetSampleRate(Self.linkFixedSampleRate)

        let started = MyPEQDSPStart(Self.linkFixedSampleRate, myPEQDSPHibernationTrampoline)
        isEngineRunning = started
        isIdleHibernating = false

        if started {
            if isReceiverListening {
                lastErrorMessage = nil
            }
        } else {
            lastErrorMessage = "Failed to start CoreAudio RemoteIO 64-bit DSP unit."
        }

        applyCurrentParameters()
        if !isInBackground {
            startStatusTimer()
        }
        refreshRouteState()
        refreshStatusSnapshot()
        logger.notice("PEQAudioEngine started (RemoteIO 64-bit): running=\(self.isEngineRunning) listening=\(self.isReceiverListening) route=\(self.outputRouteName, privacy: .public) sr=\(Int(self.sampleRate))")
    }

    public func stop(keepListening: Bool = false) {
        statusTimer?.invalidate()
        statusTimer = nil
        ecoStandbyWorkItem?.cancel()
        ecoStandbyWorkItem = nil

        MyPEQDSPSetMuted(false)
        MyPEQDSPStop()

        if isSpeakerOverrideActive {
            try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
        }
        isSpeakerOverrideActive = false
        routeEscapeAttempts = 0
        lastRouteEscapeTime = 0
        appliedBufferDuration = -1.0

        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])

        if !keepListening {
            MyPEQReceiverStop()
            isReceiverListening = false
        }
        isEngineRunning = false
        isStreamingAudio = false
        isIdleHibernating = false
        bufferedFrames = 0
    }

    public func setScenePhase(isBackground: Bool) {
        guard self.isInBackground != isBackground else { return }
        self.isInBackground = isBackground

        if isBackground {
            statusTimer?.invalidate()
            statusTimer = nil
            scheduleEcoStandbyCheck()
        } else {
            ecoStandbyWorkItem?.cancel()
            ecoStandbyWorkItem = nil
            if isEcoStandby || (!MyPEQDSPIsRunning() && !isInterrupted) {
                isEcoStandby = false
                start()
            } else {
                startStatusTimer()
                refreshRouteState()
                refreshStatusSnapshot()
            }
        }
    }

    public func apply(profile: EQProfile?) {
        activeProfile = profile
        applyCurrentParameters()
    }

    public static func bandwidthInOctaves(fromQ qValue: Float) -> Float {
        APOParser.bandwidthInOctaves(fromQ: qValue)
    }

    // MARK: - Private Setup & DSP Parameters

    private func triggerLocalNetworkPermissionIfNeeded() {
        guard !hasTriggeredLocalNetworkPrompt else { return }
        hasTriggeredLocalNetworkPrompt = true

        let descriptor = NWBrowser.Descriptor.bonjour(type: "_mypeq-link._tcp", domain: nil)
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        let browser = NWBrowser(for: descriptor, using: params)
        let log = self.logger
        browser.stateUpdateHandler = { state in
            switch state {
            case .ready:
                log.notice("LocalNetwork probe browser ready")
            case .waiting(let error):
                log.notice("LocalNetwork probe browser waiting: \(String(describing: error), privacy: .public)")
            case .failed(let error):
                log.error("LocalNetwork probe browser failed: \(String(describing: error), privacy: .public)")
            default:
                break
            }
        }
        localNetworkBrowser = browser
        browser.start(queue: DispatchQueue.global(qos: .utility))

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.localNetworkBrowser?.cancel()
            self?.localNetworkBrowser = nil
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            let activeStreamNow = MyPEQReceiverIsStreaming()
            let initialDuration = targetBufferDuration(activeStream: activeStreamNow)
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .mixWithOthers, .allowBluetoothA2DP]
            )
            try? session.setPreferredSampleRate(Self.linkFixedSampleRate)
            try? session.setPreferredIOBufferDuration(initialDuration)
            appliedBufferDuration = initialDuration
            try session.setActive(true)
            pinInputToBuiltInMic(session)

            let nameStem = String(cString: MyPEQReceiverGetServiceName())
            let onVirtualNow = session.currentRoute.outputs.contains {
                $0.portName.localizedCaseInsensitiveContains(nameStem)
                    || $0.portName.localizedCaseInsensitiveContains("EffectDeck")
            }
            if !onVirtualNow {
                try? session.overrideOutputAudioPort(.none)
                isSpeakerOverrideActive = false
                routeEscapeAttempts = 0
                lastRouteEscapeTime = 0
            }
            if isReceiverListening {
                lastErrorMessage = nil
            }
        } catch {
            let ns = error as NSError
            logger.error("AVAudioSession configuration failed: \(ns.domain, privacy: .public) \(ns.code) \(ns.localizedDescription, privacy: .public)")
            lastErrorMessage = "AudioSession \(ns.domain) (\(ns.code)): \(ns.localizedDescription)"
        }
    }

    /// Pinning input to the built-in mic prevents iOS from dropping Bluetooth A2DP stereo
    /// down into mono HFP call profile when .playAndRecord is active.
    private func pinInputToBuiltInMic(_ session: AVAudioSession, route: AVAudioSessionRouteDescription? = nil) {
        if let route, route.inputs.contains(where: { $0.portType == .builtInMic }) {
            return
        }
        guard let builtInMic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else {
            return
        }
        try? session.setPreferredInput(builtInMic)
    }

    private func applyCurrentParameters() {
        MyPEQDSPSetMasterEnabled(isMasterEnabled)
        MyPEQDSPSetLimiterEnabled(isLimiterEnabled)

        guard isMasterEnabled, let profile = activeProfile else {
            MyPEQDSPUpdateBands(0.0, nil, 0)
            return
        }

        let activeSlice = Array(profile.bands.prefix(Int(MYPEQ_DSP_MAX_BANDS)))
        let specs: [MyPEQBandSpec] = activeSlice.map { band in
            let kind: MyPEQFilterKind
            switch band.type {
            case .pk:
                kind = MYPEQ_FILTER_PK
            case .lsc, .ls:
                kind = MYPEQ_FILTER_LS
            case .hsc, .hs:
                kind = MYPEQ_FILTER_HS
            }
            return MyPEQBandSpec(
                frequency: Double(EQBand.clampFrequency(band.frequency)),
                gainDB: Double(EQBand.clampGain(band.gain)),
                q: Double(EQBand.clampQ(band.q)),
                kind: kind,
                enabled: band.isEnabled
            )
        }

        let preamp = Double(EQProfile.clampPreamp(profile.preampDB))
        specs.withUnsafeBufferPointer { ptr in
            MyPEQDSPUpdateBands(preamp, ptr.baseAddress, UInt32(specs.count))
        }
    }

    private func targetBufferDuration(activeStream: Bool) -> TimeInterval {
        guard activeStream else {
            return Self.idleIOBufferDuration
        }
        return isLowLatencyEnabled ? Self.lowLatencyIOBufferDuration : Self.musicEcoIOBufferDuration
    }

    private func updateIOBufferDuration(activeStream: Bool, force: Bool = false) {
        guard isEngineRunning else { return }
        let target = targetBufferDuration(activeStream: activeStream)
        if !force, abs(appliedBufferDuration - target) < 0.001 {
            return
        }
        appliedBufferDuration = target
        try? AVAudioSession.sharedInstance().setPreferredIOBufferDuration(target)
        logger.notice("PEQAudioEngine IO buffer=\(Int(target * 1000))ms active=\(activeStream)")
    }

    private func scheduleEcoStandbyCheck() {
        ecoStandbyWorkItem?.cancel()
        ecoStandbyWorkItem = nil

        guard isEcoModeEnabled,
              isInBackground,
              !isEcoStandby,
              !isHeadphoneConnected,
              !MyPEQReceiverHasPeer(),
              !MyPEQReceiverIsStreaming() else {
            return
        }

        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.enterEcoStandby()
            }
        }
        ecoStandbyWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.ecoStandbyGraceSeconds, execute: work)
    }

    private func enterEcoStandby() {
        ecoStandbyWorkItem = nil
        guard isEcoModeEnabled,
              isInBackground,
              !isHeadphoneConnected,
              !MyPEQReceiverHasPeer(),
              !MyPEQReceiverIsStreaming() else {
            return
        }
        isEcoStandby = true
        stop(keepListening: true)
        logger.notice("PEQAudioEngine entered Eco Standby (no headphones & no active stream)")
    }

    func handleRenderHibernationChange(_ hibernating: Bool) {
        if isIdleHibernating != hibernating {
            isIdleHibernating = hibernating
        }
        if hibernating {
            let frames = MyPEQReceiverGetBufferedFrames()
            let totalRecv = MyPEQReceiverGetReceivedFrames()
            let streaming = MyPEQReceiverIsStreaming() && !isLoopbackDetected
            if bufferedFrames != frames {
                bufferedFrames = frames
            }
            if receivedFrames != totalRecv {
                receivedFrames = totalRecv
            }
            if isStreamingAudio != streaming {
                isStreamingAudio = streaming
                logger.notice("PEQAudioEngine streaming=\(streaming) recvFrames=\(totalRecv) bufFrames=\(frames) (hibernated)")
            }
            updateIOBufferDuration(activeStream: streaming)
            if isInBackground {
                scheduleEcoStandbyCheck()
            }
        } else {
            ecoStandbyWorkItem?.cancel()
            ecoStandbyWorkItem = nil
            if !isLoopbackDetected && !isStreamingAudio {
                isStreamingAudio = true
                logger.notice("PEQAudioEngine streaming=true (render resumed)")
            }
            updateIOBufferDuration(activeStream: true)
        }
    }

    private func handleReceiverStateChange() {
        let hasPeer = MyPEQReceiverHasPeer()
        let streaming = MyPEQReceiverIsStreaming() && !isLoopbackDetected

        if hasPeer || streaming {
            ecoStandbyWorkItem?.cancel()
            ecoStandbyWorkItem = nil
            if isEcoStandby && !isInterrupted {
                isEcoStandby = false
                start()
                return
            }
        }

        if !MyPEQDSPIsRunning() && !isInterrupted && !isEcoStandby {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastStartAttempt >= 1.0 {
                stop(keepListening: true)
                start()
                return
            }
        }

        if isStreamingAudio != streaming {
            isStreamingAudio = streaming
            logger.notice("PEQAudioEngine streaming=\(streaming) hasPeer=\(hasPeer) route=\(self.outputRouteName, privacy: .public)")
        }

        updateIOBufferDuration(activeStream: streaming)

        if isInBackground && !hasPeer && !streaming && !isHeadphoneConnected {
            scheduleEcoStandbyCheck()
        }
    }

    // MARK: - Session & Route Observation

    private func installSessionObservers() {
        let center = NotificationCenter.default

        notificationTokens.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleRouteChange()
                }
            }
        )

        notificationTokens.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                Task { @MainActor [weak self] in
                    self?.handleInterruption(typeValue: typeValue)
                }
            }
        )

        notificationTokens.append(
            center.addObserver(
                forName: Notification.Name("ETLinkReceiverStateDidChangeNotification"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleReceiverStateChange()
                }
            }
        )

        notificationTokens.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isInterrupted = false
                    self?.isEcoStandby = false
                    self?.stop(keepListening: true)
                    self?.start()
                }
            }
        )
    }

    private func handleRouteChange() {
        refreshRouteState()

        if isHeadphoneConnected {
            ecoStandbyWorkItem?.cancel()
            ecoStandbyWorkItem = nil
            if (isEcoStandby || !MyPEQDSPIsRunning()) && !isInterrupted {
                let now = ProcessInfo.processInfo.systemUptime
                if isEcoStandby || now - lastStartAttempt >= 1.0 {
                    isEcoStandby = false
                    stop(keepListening: true)
                    start()
                }
                return
            }
        } else if isInBackground && isEcoModeEnabled {
            scheduleEcoStandbyCheck()
        }

        if !MyPEQDSPIsRunning() && !isInterrupted && !isEcoStandby {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastStartAttempt >= 1.0 {
                stop(keepListening: true)
                start()
            }
        }
    }

    private func handleInterruption(typeValue: UInt?) {
        guard let raw = typeValue,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else {
            return
        }

        switch type {
        case .began:
            stop(keepListening: true)
            isInterrupted = true
        case .ended:
            isInterrupted = false
            if !isEcoStandby {
                start()
                if isInBackground {
                    scheduleEcoStandbyCheck()
                }
            }
        @unknown default:
            break
        }
    }

    private func refreshRouteState() {
        let session = AVAudioSession.sharedInstance()
        let cur = session.currentRoute
        pinInputToBuiltInMic(session, route: cur)

        let hardwareRate = session.sampleRate
        if hardwareRate > 0, abs(sampleRate - hardwareRate) > 1.0 {
            sampleRate = hardwareRate
        }

        let outputs = cur.outputs
        guard let primary = outputs.first else {
            outputRouteName = "No Output"
            isHeadphoneConnected = false
            isLoopbackDetected = false
            MyPEQDSPSetMuted(false)
            return
        }

        let nameStem = String(cString: MyPEQReceiverGetServiceName())
        let loopback = outputs.contains {
            $0.portName.localizedCaseInsensitiveContains(nameStem)
                || $0.portName.localizedCaseInsensitiveContains("EffectDeck")
        }
        let onSpeaker = outputs.contains {
            $0.portType == .builtInSpeaker
        }

        MyPEQDSPSetMuted(loopback)

        let now = ProcessInfo.processInfo.systemUptime
        if loopback {
            if (!isSpeakerOverrideActive || (now - lastRouteEscapeTime >= 3.0)) && routeEscapeAttempts < 3 {
                isSpeakerOverrideActive = true
                lastRouteEscapeTime = now
                routeEscapeAttempts += 1
                try? session.overrideOutputAudioPort(.speaker)
            }
        } else if isSpeakerOverrideActive && !onSpeaker {
            isSpeakerOverrideActive = false
            lastRouteEscapeTime = now
            routeEscapeAttempts = 0
            try? session.overrideOutputAudioPort(.none)
        }

        let headphonePorts: Set<AVAudioSession.Port> = [
            .headphones,
            .bluetoothA2DP,
            .bluetoothLE,
            .usbAudio
        ]

        let headphones = outputs.contains { headphonePorts.contains($0.portType) }
        let routeChanged = (outputRouteName != primary.portName) || (isLoopbackDetected != loopback)
        outputRouteName = primary.portName
        isHeadphoneConnected = headphones
        isLoopbackDetected = loopback
        if routeChanged {
            logger.notice("PEQAudioEngine route=\(primary.portName, privacy: .public) headphones=\(headphones) loopback=\(loopback)")
        }

        if !loopback {
            ProfileStore.shared.handleOutputRouteChanged(
                routeName: primary.portName,
                isHeadphoneRoute: headphones
            )
        }
    }

    private func startStatusTimer() {
        statusTimer?.invalidate()
        guard !isInBackground else {
            statusTimer = nil
            return
        }
        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshStatusSnapshot()
            }
        }
    }

    private func refreshStatusSnapshot() {
        if !MyPEQReceiverIsRunning() {
            _ = MyPEQReceiverStart()
        }

        let listening = MyPEQReceiverIsRunning()
        if isReceiverListening != listening {
            isReceiverListening = listening
        }

        if !MyPEQDSPIsRunning() && !isInterrupted && !isEcoStandby {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastStartAttempt >= 1.0 {
                stop(keepListening: true)
                start()
                return
            }
        }

        let running = MyPEQDSPIsRunning()
        if isEngineRunning != running {
            isEngineRunning = running
        }

        if isLoopbackDetected {
            refreshRouteState()
        }

        let frames = MyPEQReceiverGetBufferedFrames()
        if bufferedFrames != frames {
            bufferedFrames = frames
        }

        let totalRecv = MyPEQReceiverGetReceivedFrames()
        let advancing = totalRecv > lastObservedReceivedFrames
        lastObservedReceivedFrames = totalRecv
        if receivedFrames != totalRecv {
            receivedFrames = totalRecv
        }

        let hibernating = MyPEQDSPIsHibernating()
        if isIdleHibernating != hibernating {
            isIdleHibernating = hibernating
        }

        let streaming = (MyPEQReceiverIsStreaming() || frames > 0 || advancing) && !isLoopbackDetected
        if isStreamingAudio != streaming {
            isStreamingAudio = streaming
            logger.notice("PEQAudioEngine streaming=\(streaming) recvFrames=\(totalRecv) bufFrames=\(frames) route=\(self.outputRouteName, privacy: .public)")
        }

        updateIOBufferDuration(activeStream: streaming)
    }
}
