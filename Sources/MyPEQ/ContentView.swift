//  ContentView.swift
//  Concept B: Nothing Bento Tabs — modular read-only bento deck with explicit drill-in editing.

import SwiftUI
import UniformTypeIdentifiers

private enum NothingTab: String, CaseIterable, Identifiable {
    case deck = "DECK"
    case profiles = "PROFILES"
    case tuner = "TUNER"

    var id: String { rawValue }
}

private struct FilterEditorTarget: Identifiable {
    let id = UUID()
    let profileID: UUID
    let profileName: String
    let existingBand: EQBand?
    let initialBand: EQBand
}

public struct ContentView: View {
    @ObservedObject private var audioEngine = PEQAudioEngine.shared
    @ObservedObject private var profileStore = ProfileStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage("cz.lubos.mypeq.appearanceMode") private var appearanceMode: Int = 0

    @State private var activeTab: NothingTab = .deck
    @State private var selectedBandID: UUID?

    @State private var isFileImporterPresented = false
    @State private var pendingReplaceProfileID: UUID?

    @State private var isNewCustomAlertPresented = false
    @State private var newCustomNameDraft = ""

    @State private var renamingProfile: EQProfile?
    @State private var renameDraft = ""

    @State private var keywordEditingProfile: EQProfile?
    @State private var keywordDraft = ""

    @State private var deletingProfile: EQProfile?
    @State private var filterEditorTarget: FilterEditorTarget?
    @State private var errorAlertMessage: String?

    private var importContentTypes: [UTType] {
        [.plainText, .text, .item]
    }

    private var resolvedColorScheme: ColorScheme? {
        switch appearanceMode {
        case 1: return .light
        case 2: return .dark
        default: return nil
        }
    }

    private var appearanceIconName: String {
        switch appearanceMode {
        case 1: return "sun.max.fill"
        case 2: return "moon.fill"
        default: return "circle.lefthalf.filled"
        }
    }

    private var editingProfile: EQProfile? {
        if let selectedID = profileStore.selectedProfileID,
           let matched = profileStore.profiles.first(where: { $0.id == selectedID }) {
            return matched
        }
        if let firstActive = profileStore.profiles.first(where: { profileStore.isProfileActive($0.id) }) {
            return firstActive
        }
        return profileStore.profiles.first
    }

    private var selectedBand: EQBand? {
        guard let profile = editingProfile else { return nil }
        if let selectedBandID,
           let matched = profile.bands.first(where: { $0.id == selectedBandID }) {
            return matched
        }
        return profile.bands.first
    }

    private var displayedGraphProfile: EQProfile {
        if let combined = profileStore.combinedActiveProfile {
            return combined
        }
        if let editingProfile {
            return editingProfile
        }
        return EQProfile(name: "Flat", preampDB: 0, bands: [])
    }

    private var isRenameAlertPresented: Binding<Bool> {
        Binding(
            get: { renamingProfile != nil },
            set: { if !$0 { renamingProfile = nil } }
        )
    }

    private var isKeywordAlertPresented: Binding<Bool> {
        Binding(
            get: { keywordEditingProfile != nil },
            set: { if !$0 { keywordEditingProfile = nil } }
        )
    }

    private var isDeleteAlertPresented: Binding<Bool> {
        Binding(
            get: { deletingProfile != nil },
            set: { if !$0 { deletingProfile = nil } }
        )
    }

    private var isErrorAlertPresented: Binding<Bool> {
        Binding(
            get: { errorAlertMessage != nil },
            set: {
                if !$0 {
                    dismissErrorAlert()
                }
            }
        )
    }

    public init() {}

    public var body: some View {
        mainStage
            .preferredColorScheme(resolvedColorScheme)
            .tint(NothingTheme.red)
            .onAppear {
                syncSelectedBand()
            }
            .onChange(of: editingProfile?.id) { _, _ in
                syncSelectedBand()
            }
            .onChange(of: editingProfile?.bands.count) { _, _ in
                syncSelectedBand()
            }
            .onChange(of: profileStore.lastErrorMessage) { _, message in
                if let message {
                    errorAlertMessage = message
                }
            }
            .onChange(of: audioEngine.lastErrorMessage) { _, message in
                if let message {
                    errorAlertMessage = message
                }
            }
            .fileImporter(
                isPresented: $isFileImporterPresented,
                allowedContentTypes: importContentTypes,
                allowsMultipleSelection: false
            ) { result in
                handleFileImport(result)
            }
            .modifier(ProfileAlertsModifier(
                profileStore: profileStore,
                isNewCustomAlertPresented: $isNewCustomAlertPresented,
                newCustomNameDraft: $newCustomNameDraft,
                isRenameAlertPresented: isRenameAlertPresented,
                renamingProfile: $renamingProfile,
                renameDraft: $renameDraft,
                isKeywordAlertPresented: isKeywordAlertPresented,
                keywordEditingProfile: $keywordEditingProfile,
                keywordDraft: $keywordDraft,
                isDeleteAlertPresented: isDeleteAlertPresented,
                deletingProfile: $deletingProfile
            ))
            .alert("Notice", isPresented: isErrorAlertPresented) {
                Button("OK", role: .cancel) {
                    dismissErrorAlert()
                }
            } message: {
                Text(errorAlertMessage ?? "")
            }
            .sheet(item: $filterEditorTarget) { target in
                FilterEditorSheet(
                    profileName: target.profileName,
                    existingBand: target.existingBand,
                    initialBand: target.initialBand,
                    onSave: { savedBand in
                        if target.existingBand != nil {
                            profileStore.updateBand(in: target.profileID, band: savedBand, persist: true)
                        } else {
                            profileStore.addBand(to: target.profileID, band: savedBand)
                        }
                        selectedBandID = savedBand.id
                        filterEditorTarget = nil
                    },
                    onDelete: target.existingBand.map { band in
                        {
                            profileStore.deleteBand(in: target.profileID, bandID: band.id)
                            filterEditorTarget = nil
                        }
                    }
                )
            }
    }

    private var mainStage: some View {
        ZStack(alignment: .bottom) {
            LiquidGlassBackground()

            VStack(spacing: 0) {
                nothingHeader
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 10)

                if audioEngine.isLoopbackDetected {
                    loopbackWarningBanner
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                }

                ScrollView(showsIndicators: false) {
                    Group {
                        switch activeTab {
                        case .deck:
                            deckTabView
                        case .profiles:
                            profilesTabView
                        case .tuner:
                            tunerTabView
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 92)
                }
            }

            bottomTabDock
                .padding(.horizontal, 24)
                .padding(.bottom, 10)
        }
    }

    private func dismissErrorAlert() {
        errorAlertMessage = nil
        profileStore.lastErrorMessage = nil
    }

    // MARK: - Header

    private var nothingHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                NothingDotLogo()

                Text("\(routeDisplayName.uppercased()) • \(headerRateTag)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .tracking(0.6)
                    .foregroundStyle(NothingTheme.inkMuted)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            // Tab / Lock state badge
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6, height: 6)

                Text(headerBadgeText)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .tracking(0.5)
                    .foregroundStyle(NothingTheme.inkMuted)
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .nothingBentoCard(cornerRadius: 16)

            // Theme toggle (System / Light / Dark)
            Button {
                appearanceMode = (appearanceMode + 1) % 3
            } label: {
                Image(systemName: appearanceIconName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(NothingTheme.ink)
                    .frame(width: 32, height: 32)
            }
            .nothingBentoCard(cornerRadius: 16)
            .accessibilityLabel("Cycle Appearance Mode")
        }
    }

    private var routeDisplayName: String {
        audioEngine.outputRouteName.isEmpty ? "System Output" : audioEngine.outputRouteName
    }

    private var headerRateTag: String {
        if !audioEngine.isMasterEnabled {
            return "BYPASS"
        }
        if audioEngine.isStreamingAudio {
            let khz = audioEngine.sampleRate / 1000.0
            let rate = abs(khz.rounded() - khz) < 0.05
                ? String(format: "%.0fkHz", khz)
                : String(format: "%.1fkHz", khz)
            return "LIVE \(rate)"
        }
        if audioEngine.isEcoStandby {
            return "ECO STANDBY"
        }
        return audioEngine.isHeadphoneConnected ? "LINKED" : "STANDBY"
    }

    private var statusDotColor: Color {
        if !audioEngine.isMasterEnabled {
            return NothingTheme.inkSubtle
        }
        return audioEngine.isStreamingAudio ? NothingTheme.red : NothingTheme.ink
    }

    private var headerBadgeText: String {
        switch activeTab {
        case .deck: return "LOCKED"
        case .profiles: return "PROFILES"
        case .tuner: return "TUNER"
        }
    }

    private var loopbackWarningBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(NothingTheme.red)

            Text("AirPlay loopback: select your headphones in Control Center rather than MyPEQ.")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(NothingTheme.ink)
                .lineLimit(2)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .nothingBentoCard(cornerRadius: 16, isHighlighted: true)
    }

    // MARK: - Tab 1: DECK (100% Read-Only Bento Dashboard)

    private var deckTabView: some View {
        let twoCols = [
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10)
        ]

        return VStack(spacing: 10) {
            if profileStore.profiles.isEmpty {
                emptyProfilesCard
            } else {
                // Hero Read-Only Equalizer Preview Card -> requires tap (meziklik) to jump to TUNER
                Button {
                    switchTab(to: .tuner)
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("ACTIVE CURVE • READ-ONLY")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .tracking(0.7)
                                .foregroundStyle(NothingTheme.inkMuted)

                            Spacer()

                            HStack(spacing: 4) {
                                Text("TUNE")
                                Image(systemName: "arrow.up.right")
                            }
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(NothingTheme.ink)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(NothingTheme.well))
                        }

                        FrequencyResponseGraph(
                            profile: displayedGraphProfile,
                            sampleRate: audioEngine.sampleRate,
                            editableBands: editingProfile?.bands ?? [],
                            selectedBandID: selectedBand?.id,
                            isInteractive: false,
                            compact: true
                        )
                        .frame(height: 148)

                        HStack(alignment: .firstTextBaseline) {
                            Text(displayedGraphProfile.name)
                                .font(.system(size: 16, weight: .bold, design: .monospaced))
                                .foregroundStyle(NothingTheme.ink)
                                .lineLimit(1)

                            Spacer()

                            Text(String(format: "PRE %+.1f dB • %d BANDS", displayedGraphProfile.preampDB, displayedGraphProfile.enabledBandCount))
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(NothingTheme.inkMuted)
                        }
                    }
                    .padding(14)
                    .nothingBentoCard(cornerRadius: 24)
                }
                .buttonStyle(.plain)
            }

            // 2x2 Bento Widget Grid
            LazyVGrid(columns: twoCols, spacing: 10) {
                // Tile 1: MASTER EQ
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
                        audioEngine.isMasterEnabled.toggle()
                    }
                } label: {
                    bentoSquareWidget(
                        label: "MASTER EQ",
                        value: audioEngine.isMasterEnabled ? "ACTIVE" : "BYPASS",
                        subtitle: masterSubtitle,
                        isActiveDot: audioEngine.isMasterEnabled,
                        isHighlighted: audioEngine.isMasterEnabled
                    )
                }
                .buttonStyle(.plain)

                // Tile 2: ECO POWER
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
                        audioEngine.isEcoModeEnabled.toggle()
                    }
                } label: {
                    bentoSquareWidget(
                        label: "POWER",
                        value: audioEngine.isEcoModeEnabled ? "ECO ON" : "ECO OFF",
                        subtitle: audioEngine.isEcoStandby ? "STANDBY SLEEP" : "30S AUTO SLEEP",
                        isActiveDot: audioEngine.isEcoModeEnabled,
                        isHighlighted: false
                    )
                }
                .buttonStyle(.plain)

                // Tile 3: ROUTE MATCH
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
                        profileStore.isAutoSwitchEnabled.toggle()
                    }
                } label: {
                    bentoSquareWidget(
                        label: "ROUTE MATCH",
                        value: profileStore.isAutoSwitchEnabled ? "AUTO" : "MANUAL",
                        subtitle: audioEngine.isHeadphoneConnected ? "DEVICE LINKED" : "KEYWORD RULE",
                        isActiveDot: profileStore.isAutoSwitchEnabled,
                        isHighlighted: false
                    )
                }
                .buttonStyle(.plain)

                // Tile 4: PREAMP (Read-only drill-in to TUNER)
                Button {
                    switchTab(to: .tuner)
                } label: {
                    bentoDrillWidget(
                        label: "PREAMP",
                        value: String(format: "%+.1f dB", editingProfile?.preampDB ?? 0.0),
                        subtitle: "TAP TO ADJUST"
                    )
                }
                .buttonStyle(.plain)
            }

            // Active Stack Summary Rectangle -> taps into PROFILES
            Button {
                switchTab(to: .profiles)
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("ACTIVE STACK • \(profileStore.activeProfileIDs.count) ON")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .tracking(0.6)
                            .foregroundStyle(NothingTheme.inkMuted)

                        Spacer()

                        HStack(spacing: 4) {
                            Text("PROFILES")
                            Image(systemName: "arrow.up.right")
                        }
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(NothingTheme.ink)
                    }

                    if profileStore.activeProfiles.isEmpty {
                        Text("No profiles active — tap to enable or import")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(NothingTheme.inkMuted)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(profileStore.activeProfiles) { profile in
                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(NothingTheme.red)
                                            .frame(width: 5, height: 5)
                                        Text(profile.name)
                                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(NothingTheme.ink)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(NothingTheme.well))
                                }
                            }
                        }
                    }
                }
                .padding(14)
                .nothingBentoCard(cornerRadius: 20)
            }
            .buttonStyle(.plain)
        }
    }

    private var masterSubtitle: String {
        if !audioEngine.isMasterEnabled {
            return "EQ BYPASSED"
        }
        if audioEngine.isStreamingAudio {
            return String(format: "%.0f KHZ FLOAT", audioEngine.sampleRate / 1000.0)
        }
        return audioEngine.isEcoStandby ? "ECO SLEEPING" : "LISTENING"
    }

    private func bentoSquareWidget(
        label: String,
        value: String,
        subtitle: String,
        isActiveDot: Bool,
        isHighlighted: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(label)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .tracking(0.6)
                    .foregroundStyle(NothingTheme.inkMuted)
                Spacer()
                Circle()
                    .fill(isActiveDot ? NothingTheme.red : NothingTheme.inkSubtle)
                    .frame(width: 7, height: 7)
            }

            Spacer(minLength: 18)

            Text(value)
                .font(.system(size: 19, weight: .bold, design: .monospaced))
                .foregroundStyle(NothingTheme.ink)
                .lineLimit(1)

            Text(subtitle)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(NothingTheme.inkMuted)
                .padding(.top, 2)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 110, alignment: .leading)
        .nothingBentoCard(cornerRadius: 22, isHighlighted: isHighlighted)
    }

    private func bentoDrillWidget(
        label: String,
        value: String,
        subtitle: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(label)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .tracking(0.6)
                    .foregroundStyle(NothingTheme.inkMuted)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(NothingTheme.inkMuted)
            }

            Spacer(minLength: 18)

            Text(value)
                .font(.system(size: 19, weight: .bold, design: .monospaced))
                .foregroundStyle(NothingTheme.ink)
                .lineLimit(1)

            Text(subtitle)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(NothingTheme.inkMuted)
                .padding(.top, 2)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 110, alignment: .leading)
        .nothingBentoCard(cornerRadius: 22)
    }

    private var emptyProfilesCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(NothingTheme.red)

            Text("NO EQ PROFILES")
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundStyle(NothingTheme.ink)

            Text("Import an EqualizerAPO .txt preset or create a custom profile.")
                .font(.system(size: 12))
                .foregroundStyle(NothingTheme.inkMuted)
                .multilineTextAlignment(.center)

            HStack(spacing: 8) {
                Button {
                    pendingReplaceProfileID = nil
                    isFileImporterPresented = true
                } label: {
                    Text("+ IMPORT .TXT")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(NothingTheme.invertedInk)
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .background(Capsule().fill(NothingTheme.ink))
                }

                Button {
                    newCustomNameDraft = ""
                    isNewCustomAlertPresented = true
                } label: {
                    Text("+ CUSTOM")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(NothingTheme.ink)
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .background(Capsule().fill(NothingTheme.well))
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(18)
        .nothingBentoCard(cornerRadius: 24)
    }

    // MARK: - Tab 2: PROFILES (Modular Nothing Bento Cards)

    private var profilesTabView: some View {
        VStack(spacing: 10) {
            HStack {
                Text("HEADPHONE PROFILES")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(NothingTheme.inkMuted)
                Spacer()
                Text("\(profileStore.profiles.count) TOTAL")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(NothingTheme.inkMuted)
            }
            .padding(.horizontal, 2)

            if profileStore.profiles.isEmpty {
                emptyProfilesCard
            } else {
                ForEach(profileStore.profiles) { profile in
                    profileBentoCard(for: profile)
                }
            }

            HStack(spacing: 10) {
                Button {
                    pendingReplaceProfileID = nil
                    isFileImporterPresented = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.badge.plus")
                        Text("IMPORT .TXT")
                    }
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(NothingTheme.ink)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .nothingBentoCard(cornerRadius: 18)
                }
                .buttonStyle(.plain)

                Button {
                    newCustomNameDraft = ""
                    isNewCustomAlertPresented = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                        Text("NEW CUSTOM")
                    }
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(NothingTheme.invertedInk)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(NothingTheme.ink)
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
        }
    }

    private func profileBentoCard(for profile: EQProfile) -> some View {
        let isActive = profileStore.isProfileActive(profile.id)
        let autoLabel = profileStore.effectiveAutoMatchLabel(for: profile)
        let statusLabel = isActive
            ? (profileStore.activeProfileIDs.count > 1 ? "STACKED" : "ACTIVE")
            : "OFF"

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
                        profileStore.toggleProfileActive(id: profile.id)
                        profileStore.selectProfileForEditing(id: profile.id)
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: deviceIconName(for: profile))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(isActive ? NothingTheme.red : NothingTheme.inkMuted)
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(NothingTheme.well))

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(profile.name)
                                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                                    .foregroundStyle(NothingTheme.ink)
                                    .lineLimit(1)

                                Circle()
                                    .fill(isActive ? NothingTheme.red : NothingTheme.inkSubtle)
                                    .frame(width: 6, height: 6)
                            }

                            Text(profileSubtitle(for: profile, autoLabel: autoLabel))
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(NothingTheme.inkMuted)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)
                    }
                }
                .buttonStyle(.plain)

                // Explicit drill-in button to TUNER
                Button {
                    profileStore.selectProfileForEditing(id: profile.id)
                    switchTab(to: .tuner)
                } label: {
                    HStack(spacing: 3) {
                        Text("TUNE")
                        Image(systemName: "arrow.up.right")
                    }
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(NothingTheme.ink)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(Capsule().fill(NothingTheme.well))
                }
                .buttonStyle(.plain)

                Menu {
                    slotMenuActions(for: profile)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(NothingTheme.inkMuted)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(NothingTheme.well))
                }
            }

            HStack {
                Text(statusLabel)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(isActive ? NothingTheme.red : NothingTheme.inkMuted)

                Spacer()

                Text(String(format: "PRE %+.1f dB", profile.preampDB))
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(NothingTheme.inkMuted)
            }
        }
        .padding(14)
        .nothingBentoCard(cornerRadius: 20, isHighlighted: isActive)
        .contextMenu {
            slotMenuActions(for: profile)
        }
    }

    private func profileSubtitle(for profile: EQProfile, autoLabel: String?) -> String {
        if let autoLabel {
            return "\(profile.bands.count) BANDS • AUTO: \(autoLabel.uppercased())"
        }
        return "\(profile.bands.count) BANDS"
    }

    @ViewBuilder
    private func slotMenuActions(for profile: EQProfile) -> some View {
        Button {
            profileStore.selectProfileForEditing(id: profile.id)
            switchTab(to: .tuner)
        } label: {
            Label("Open in Tuner", systemImage: "slider.horizontal.3")
        }

        Button {
            profileStore.activateOnlyProfile(id: profile.id)
            profileStore.selectProfileForEditing(id: profile.id)
        } label: {
            Label("Solo (Activate Only This)", systemImage: "scope")
        }

        if profile.bands.count < APOParser.maxHardwareBands {
            Button {
                presentNewFilterSheet(for: profile)
            } label: {
                Label("Add Filter Band", systemImage: "plus.circle")
            }
        }

        Divider()

        if audioEngine.isHeadphoneConnected, !audioEngine.outputRouteName.isEmpty {
            Button {
                profileStore.setAutoSwitchKeyword(for: profile.id, keyword: audioEngine.outputRouteName)
            } label: {
                Label("Link to \"\(audioEngine.outputRouteName)\"", systemImage: "link.badge.plus")
            }
        }

        Button {
            keywordDraft = profile.autoSwitchKeyword ?? ""
            keywordEditingProfile = profile
        } label: {
            Label("Set Auto-Switch Keyword…", systemImage: "antenna.radiowaves.left.and.right")
        }

        if profile.autoSwitchKeyword != nil {
            Button {
                profileStore.setAutoSwitchKeyword(for: profile.id, keyword: nil)
            } label: {
                Label("Clear Auto-Switch Link", systemImage: "link.badge.minus")
            }
        }

        Divider()

        Button {
            renameDraft = profile.name
            renamingProfile = profile
        } label: {
            Label("Rename", systemImage: "pencil")
        }

        Button {
            pendingReplaceProfileID = profile.id
            isFileImporterPresented = true
        } label: {
            Label("Replace .txt File", systemImage: "arrow.triangle.2.circlepath")
        }

        Button(role: .destructive) {
            deletingProfile = profile
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    // MARK: - Tab 3: TUNER (Safe Explicit Meziklik Editor)

    private var tunerTabView: some View {
        VStack(spacing: 10) {
            if let profile = editingProfile {
                // Top selector + Add Band button
                HStack(spacing: 8) {
                    Menu {
                        ForEach(profileStore.profiles) { candidate in
                            Button {
                                profileStore.selectProfileForEditing(id: candidate.id)
                            } label: {
                                if candidate.id == profile.id {
                                    Label(candidate.name, systemImage: "checkmark")
                                } else {
                                    Text(candidate.name)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(profileStore.isProfileActive(profile.id) ? NothingTheme.red : NothingTheme.inkSubtle)
                                .frame(width: 6, height: 6)
                            Text(profile.name.uppercased())
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(NothingTheme.ink)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(NothingTheme.inkMuted)
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .nothingBentoCard(cornerRadius: 18)
                    }

                    Spacer()

                    Button {
                        presentNewFilterSheet(for: profile)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus")
                            Text("ADD BAND")
                        }
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(NothingTheme.invertedInk)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(Capsule().fill(NothingTheme.ink))
                    }
                    .disabled(profile.bands.count >= APOParser.maxHardwareBands)
                    .opacity(profile.bands.count >= APOParser.maxHardwareBands ? 0.4 : 1.0)
                }

                // Read-only live curve card (prevents accidental touches while scrolling)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("CURVE PREVIEW • TAP BAND BELOW TO EDIT")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(NothingTheme.inkMuted)
                        Spacer()
                        Text("\(profile.enabledBandCount) ON")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(NothingTheme.red)
                    }

                    FrequencyResponseGraph(
                        profile: profile,
                        sampleRate: audioEngine.sampleRate,
                        editableBands: profile.bands,
                        selectedBandID: selectedBand?.id,
                        isInteractive: false,
                        compact: true
                    )
                    .frame(height: 132)
                }
                .padding(14)
                .nothingBentoCard(cornerRadius: 22)

                // Explicit discrete Preamp Stepper Rectangle
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("PROFILE PREAMP")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(NothingTheme.inkMuted)
                        Text(String(format: "%+.1f dB", profile.preampDB))
                            .font(.system(size: 18, weight: .bold, design: .monospaced))
                            .foregroundStyle(abs(profile.preampDB) > 0.05 ? NothingTheme.red : NothingTheme.ink)
                    }

                    Spacer()

                    HStack(spacing: 6) {
                        Button {
                            profileStore.stepPreamp(for: profile.id, by: -0.5)
                        } label: {
                            Text("-0.5")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(NothingTheme.ink)
                                .padding(.horizontal, 10)
                                .frame(height: 34)
                                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(NothingTheme.well))
                        }

                        Button {
                            profileStore.setPreamp(for: profile.id, db: 0.0, persist: true)
                        } label: {
                            Text("0")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(NothingTheme.inkMuted)
                                .padding(.horizontal, 10)
                                .frame(height: 34)
                                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(NothingTheme.well))
                        }

                        Button {
                            profileStore.stepPreamp(for: profile.id, by: 0.5)
                        } label: {
                            Text("+0.5")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(NothingTheme.ink)
                                .padding(.horizontal, 10)
                                .frame(height: 34)
                                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(NothingTheme.well))
                        }
                    }
                    .buttonStyle(.plain)
                }
                .padding(14)
                .nothingBentoCard(cornerRadius: 20)

                // Discrete Filter Band Rectangles (Tap -> opens FilterEditorSheet)
                HStack {
                    Text("FILTER BANDS (\(profile.bands.count)/\(APOParser.maxHardwareBands))")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .tracking(0.6)
                        .foregroundStyle(NothingTheme.inkMuted)
                    Spacer()
                    Text("TAP RECTANGLE TO EDIT")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(NothingTheme.inkSubtle)
                }
                .padding(.horizontal, 2)
                .padding(.top, 2)

                let visibleBands = Array(profile.bands.prefix(APOParser.maxHardwareBands))
                if visibleBands.isEmpty {
                    VStack(spacing: 8) {
                        Text("NO FILTER BANDS")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(NothingTheme.inkMuted)
                        Button {
                            presentNewFilterSheet(for: profile)
                        } label: {
                            Text("+ ADD FIRST BAND")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(NothingTheme.invertedInk)
                                .padding(.horizontal, 14)
                                .frame(height: 34)
                                .background(Capsule().fill(NothingTheme.ink))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(16)
                    .nothingBentoCard(cornerRadius: 20)
                } else {
                    ForEach(Array(visibleBands.enumerated()), id: \.element.id) { index, band in
                        bandRectangleRow(index: index, band: band, in: profile)
                    }
                }
            } else {
                emptyProfilesCard
            }
        }
    }

    private func bandRectangleRow(index: Int, band: EQBand, in profile: EQProfile) -> some View {
        let isSelected = band.id == selectedBand?.id

        return HStack(spacing: 10) {
            Button {
                selectedBandID = band.id
                filterEditorTarget = FilterEditorTarget(
                    profileID: profile.id,
                    profileName: profile.name,
                    existingBand: band,
                    initialBand: band
                )
            } label: {
                HStack(spacing: 10) {
                    Circle()
                        .fill(band.isEnabled ? NothingTheme.red : NothingTheme.inkSubtle)
                        .frame(width: 7, height: 7)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: "B%02d • %@ • %@", index + 1, band.type.shortLabel, formatFrequency(band.frequency).uppercased()))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(NothingTheme.inkMuted)

                        HStack(spacing: 8) {
                            Text(String(format: "%+.1f dB", band.gain))
                                .font(.system(size: 14, weight: .bold, design: .monospaced))
                                .foregroundStyle(band.isEnabled ? NothingTheme.ink : NothingTheme.inkMuted)

                            Text(String(format: "Q %.2f", band.q))
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(NothingTheme.inkMuted)
                        }
                    }

                    Spacer()

                    HStack(spacing: 3) {
                        Text("EDIT")
                        Image(systemName: "arrow.up.right")
                    }
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(NothingTheme.inkMuted)
                }
            }
            .buttonStyle(.plain)

            Button {
                profileStore.toggleBand(profileID: profile.id, bandID: band.id)
            } label: {
                Text(band.isEnabled ? "ON" : "OFF")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(band.isEnabled ? Color.white : NothingTheme.inkMuted)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(Capsule().fill(band.isEnabled ? NothingTheme.red : NothingTheme.well))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Toggle Band \(index + 1)")
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .nothingBentoCard(cornerRadius: 17, isHighlighted: isSelected && band.isEnabled)
    }

    // MARK: - Floating Bottom Nothing Tab Pill

    private var bottomTabDock: some View {
        GlassEffectContainer(spacing: 4) {
            HStack(spacing: 4) {
                ForEach(NothingTab.allCases) { tab in
                    let isSelected = activeTab == tab
                    Button {
                        switchTab(to: tab)
                    } label: {
                        HStack(spacing: 5) {
                            if isSelected {
                                Circle()
                                    .fill(NothingTheme.red)
                                    .frame(width: 5, height: 5)
                            }
                            Text(tab.rawValue)
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .tracking(0.6)
                        }
                        .foregroundStyle(isSelected ? NothingTheme.invertedInk : NothingTheme.inkMuted)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(
                            Capsule()
                                .fill(isSelected ? NothingTheme.ink : Color.clear)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(4)
            .nativeGlassCapsule(interactive: false)
        }
    }

    // MARK: - Helpers

    private func switchTab(to tab: NothingTab) {
        if reduceMotion {
            activeTab = tab
        } else {
            withAnimation(.snappy(duration: 0.22)) {
                activeTab = tab
            }
        }
    }

    private func syncSelectedBand() {
        guard let profile = editingProfile else {
            selectedBandID = nil
            return
        }
        if let current = selectedBandID, profile.bands.contains(where: { $0.id == current }) {
            return
        }
        selectedBandID = profile.bands.first?.id
    }

    private func deviceIconName(for profile: EQProfile) -> String {
        let combined = "\(profile.name) \(profileStore.effectiveAutoMatchLabel(for: profile) ?? "")".lowercased()
        if combined.contains("airpods pro") || combined.contains("app2") || combined.contains("ap3") {
            return "airpodspro"
        }
        if combined.contains("airpods max") {
            return "airpodsmax"
        }
        if combined.contains("airpod") {
            return "airpods.gen3"
        }
        if combined.contains("iem") || combined.contains("buds") || combined.contains("ear") {
            return "earbuds"
        }
        if combined.contains("sony") || combined.contains("bose") || combined.contains("senn") || combined.contains("hd") || combined.contains("headphone") || combined.contains("xm") {
            return "headphones"
        }
        return "waveform"
    }

    private func presentNewFilterSheet(for profile: EQProfile) {
        guard profile.bands.count < APOParser.maxHardwareBands else {
            errorAlertMessage = "Maximum hardware band count (\(APOParser.maxHardwareBands)) reached."
            return
        }
        let defaultBand = EQBand(
            frequency: 1000,
            gain: 0,
            q: 1.41,
            type: .pk,
            isEnabled: true
        )
        filterEditorTarget = FilterEditorTarget(
            profileID: profile.id,
            profileName: profile.name,
            existingBand: nil,
            initialBand: defaultBand
        )
    }

    private func formatFrequency(_ hz: Float) -> String {
        if hz >= 1000 {
            let khz = hz / 1000.0
            return abs(khz.rounded() - khz) < 0.05
                ? String(format: "%.0f kHz", khz)
                : String(format: "%.2f kHz", khz)
        }
        return String(format: "%.0f Hz", hz)
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        defer { pendingReplaceProfileID = nil }

        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                if let replaceID = pendingReplaceProfileID {
                    try profileStore.replaceProfile(id: replaceID, withFileURL: url)
                } else {
                    try profileStore.importFromFileURL(url)
                }
            } catch {
                errorAlertMessage = error.localizedDescription
            }
        case .failure(let error):
            errorAlertMessage = error.localizedDescription
        }
    }
}

private struct ProfileAlertsModifier: ViewModifier {
    @ObservedObject var profileStore: ProfileStore
    @Binding var isNewCustomAlertPresented: Bool
    @Binding var newCustomNameDraft: String
    let isRenameAlertPresented: Binding<Bool>
    @Binding var renamingProfile: EQProfile?
    @Binding var renameDraft: String
    let isKeywordAlertPresented: Binding<Bool>
    @Binding var keywordEditingProfile: EQProfile?
    @Binding var keywordDraft: String
    let isDeleteAlertPresented: Binding<Bool>
    @Binding var deletingProfile: EQProfile?

    func body(content: Content) -> some View {
        content
            .alert("New Custom Profile", isPresented: $isNewCustomAlertPresented) {
                TextField("Profile name", text: $newCustomNameDraft)
                Button("Cancel", role: .cancel) {
                    newCustomNameDraft = ""
                }
                Button("Create") {
                    let name = newCustomNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    profileStore.createBlankProfile(name: name.isEmpty ? "Custom EQ" : name, initialBand: nil)
                    newCustomNameDraft = ""
                }
            } message: {
                Text("Create a blank parametric EQ profile that you can tune in the Tuner tab.")
            }
            .alert("Rename Profile", isPresented: isRenameAlertPresented, presenting: renamingProfile) { profile in
                TextField("Profile name", text: $renameDraft)
                Button("Cancel", role: .cancel) {
                    renamingProfile = nil
                }
                Button("Save") {
                    profileStore.renameProfile(id: profile.id, newName: renameDraft)
                    renamingProfile = nil
                }
            } message: { profile in
                Text("Enter a new name for \"\(profile.name)\".")
            }
            .alert("Auto-Switch Keyword", isPresented: isKeywordAlertPresented, presenting: keywordEditingProfile) { profile in
                TextField("e.g. AirPods Pro, WH-1000XM5", text: $keywordDraft)
                Button("Cancel", role: .cancel) {
                    keywordEditingProfile = nil
                }
                Button("Save") {
                    let trimmed = keywordDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    profileStore.setAutoSwitchKeyword(for: profile.id, keyword: trimmed.isEmpty ? nil : trimmed)
                    keywordEditingProfile = nil
                }
            } message: { profile in
                Text("Automatically activate \"\(profile.name)\" when an audio output device name contains this text.")
            }
            .alert("Delete Profile", isPresented: isDeleteAlertPresented, presenting: deletingProfile) { profile in
                Button("Cancel", role: .cancel) {
                    deletingProfile = nil
                }
                Button("Delete", role: .destructive) {
                    profileStore.deleteProfile(id: profile.id)
                    deletingProfile = nil
                }
            } message: { profile in
                Text("Delete \"\(profile.name)\"? This cannot be undone.")
            }
    }
}

// MARK: - Precision Filter Band Editor Sheet

private struct FilterEditorSheet: View {
    let profileName: String
    let existingBand: EQBand?
    let onSave: (EQBand) -> Void
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    @State private var frequency: Double
    @State private var gain: Double
    @State private var q: Double
    @State private var filterType: EQFilterType
    @State private var isEnabled: Bool

    init(
        profileName: String,
        existingBand: EQBand?,
        initialBand: EQBand,
        onSave: @escaping (EQBand) -> Void,
        onDelete: (() -> Void)?
    ) {
        self.profileName = profileName
        self.existingBand = existingBand
        self.onSave = onSave
        self.onDelete = onDelete
        _frequency = State(initialValue: Double(initialBand.frequency))
        _gain = State(initialValue: Double(initialBand.gain))
        _q = State(initialValue: Double(initialBand.q))
        switch initialBand.type {
        case .ls:
            _filterType = State(initialValue: .lsc)
        case .hs:
            _filterType = State(initialValue: .hsc)
        default:
            _filterType = State(initialValue: initialBand.type)
        }
        _isEnabled = State(initialValue: initialBand.isEnabled)
    }

    private var logFreqBinding: Binding<Double> {
        Binding(
            get: { log10(min(max(frequency, 20.0), 20000.0)) },
            set: { frequency = Double(EQBand.clampFrequency(Float(pow(10.0, $0)))) }
        )
    }

    var body: some View {
        NavigationStack {
            ZStack {
                NothingTheme.canvas.ignoresSafeArea()

                Form {
                    Section {
                        Toggle("Band Active", isOn: $isEnabled)
                            .tint(NothingTheme.red)

                        Picker("Filter Type", selection: $filterType) {
                            Text("Peaking (PK)").tag(EQFilterType.pk)
                            Text("Low Shelf (LSC)").tag(EQFilterType.lsc)
                            Text("High Shelf (HSC)").tag(EQFilterType.hsc)
                        }
                        .pickerStyle(.segmented)
                    } header: {
                        Text("Filter")
                    }
                    .listRowBackground(NothingTheme.card)

                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Frequency")
                                Spacer()
                                Text(frequency >= 1000 ? String(format: "%.2f kHz", frequency / 1000.0) : String(format: "%.0f Hz", frequency))
                                    .font(.system(.body, design: .monospaced).weight(.bold))
                                    .foregroundStyle(NothingTheme.red)
                            }
                            Slider(value: logFreqBinding, in: log10(20.0)...log10(20000.0))
                                .tint(NothingTheme.red)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Gain")
                                Spacer()
                                Text(String(format: "%+.1f dB", gain))
                                    .font(.system(.body, design: .monospaced).weight(.bold))
                                    .foregroundStyle(NothingTheme.red)
                            }
                            Slider(value: $gain, in: -18.0...18.0, step: 0.1)
                                .tint(NothingTheme.red)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Quality (Q)")
                                Spacer()
                                Text(String(format: "%.2f", q))
                                    .font(.system(.body, design: .monospaced).weight(.bold))
                                    .foregroundStyle(NothingTheme.ink)
                            }
                            Slider(value: $q, in: 0.1...10.0, step: 0.05)
                                .tint(NothingTheme.red)
                        }
                    } header: {
                        Text("Parameters")
                    }
                    .listRowBackground(NothingTheme.card)

                    if let onDelete {
                        Section {
                            Button("Delete Filter Band", role: .destructive) {
                                onDelete()
                                dismiss()
                            }
                        }
                        .listRowBackground(NothingTheme.card)
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle(existingBand == nil ? "New Band • \(profileName)" : "Edit Band • \(profileName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let band = EQBand(
                            id: existingBand?.id ?? UUID(),
                            frequency: EQBand.clampFrequency(Float(frequency)),
                            gain: EQBand.clampGain(Float((gain * 10.0).rounded() / 10.0)),
                            q: EQBand.clampQ(Float((q * 100.0).rounded() / 100.0)),
                            type: filterType,
                            isEnabled: isEnabled
                        )
                        onSave(band)
                        dismiss()
                    }
                    .fontWeight(.bold)
                }
            }
        }
        .tint(NothingTheme.red)
    }
}
