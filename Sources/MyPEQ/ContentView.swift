//  ContentView.swift
//  Crimson Canvas OLED black UI with native iOS 27 Liquid Glass floating controls.

import SwiftUI
import UniformTypeIdentifiers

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
            .preferredColorScheme(.dark)
            .tint(CrimsonTheme.crimson)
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
        ZStack {
            LiquidGlassBackground()

            VStack(spacing: 10) {
                topStatusBar
                    .padding(.horizontal, 14)
                    .padding(.top, 6)

                warningBannerIfNeeded
                    .padding(.horizontal, 14)

                graphStage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 6)

                profileIconStrip

                if let editingProfile {
                    hardwareConsole(for: editingProfile)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                }
            }
        }
    }

    private func dismissErrorAlert() {
        errorAlertMessage = nil
        profileStore.lastErrorMessage = nil
    }

    // MARK: - Top Floating Native Liquid Glass Bar

    private var topStatusBar: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                statusCapsule

                Spacer(minLength: 4)

                // Eco mode circle
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                        audioEngine.isEcoModeEnabled.toggle()
                    }
                } label: {
                    Image(systemName: audioEngine.isEcoModeEnabled ? "leaf.fill" : "leaf")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(audioEngine.isEcoModeEnabled ? CrimsonTheme.textPrimary : CrimsonTheme.textSecondary)
                        .frame(width: 38, height: 38)
                }
                .nativeGlassCircle(tint: audioEngine.isEcoModeEnabled ? Color.white.opacity(0.22) : nil, interactive: true)
                .accessibilityLabel("Eco Mode")
                .accessibilityValue(audioEngine.isEcoModeEnabled ? "On" : "Off")

                // Auto-switch circle
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                        profileStore.isAutoSwitchEnabled.toggle()
                    }
                } label: {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(profileStore.isAutoSwitchEnabled ? CrimsonTheme.textPrimary : CrimsonTheme.textSecondary)
                        .frame(width: 38, height: 38)
                }
                .nativeGlassCircle(tint: profileStore.isAutoSwitchEnabled ? Color.white.opacity(0.22) : nil, interactive: true)
                .accessibilityLabel("Auto Switch Profiles")
                .accessibilityValue(profileStore.isAutoSwitchEnabled ? "On" : "Off")

                // Master Power circle
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                        audioEngine.isMasterEnabled.toggle()
                    }
                } label: {
                    Image(systemName: "power")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(audioEngine.isMasterEnabled ? Color.white : CrimsonTheme.textSecondary)
                        .frame(width: 38, height: 38)
                }
                .nativeGlassCircle(tint: audioEngine.isMasterEnabled ? CrimsonTheme.crimson : nil, interactive: true)
                .accessibilityLabel("Master EQ Power")
                .accessibilityValue(audioEngine.isMasterEnabled ? "On" : "Off")
            }
        }
    }

    private var statusCapsule: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(statusHeadline)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(CrimsonTheme.textPrimary)

                    if !profileStore.activeProfileIDs.isEmpty {
                        Text("• \(profileStore.activeProfileIDs.count) ON")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(CrimsonTheme.crimson)
                    }
                }

                Text(audioEngine.outputRouteName.isEmpty ? "No Output Route" : audioEngine.outputRouteName)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(CrimsonTheme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .nativeGlassCapsule(interactive: false)
    }

    private var statusDotColor: Color {
        if !audioEngine.isMasterEnabled {
            return CrimsonTheme.textTertiary
        }
        if audioEngine.isStreamingAudio {
            return CrimsonTheme.crimson
        }
        if audioEngine.isEcoStandby || audioEngine.isIdleHibernating {
            return Color.white.opacity(0.45)
        }
        return Color.white
    }

    private var statusHeadline: String {
        if !audioEngine.isMasterEnabled {
            return "BYPASS"
        }
        if audioEngine.isStreamingAudio {
            let khz = audioEngine.sampleRate / 1000.0
            let rateLabel = abs(khz.rounded() - khz) < 0.05 ? String(format: "%.0fk", khz) : String(format: "%.1fk", khz)
            return "LIVE \(rateLabel)"
        }
        if audioEngine.isEcoStandby {
            return "ECO STANDBY"
        }
        if audioEngine.isIdleHibernating {
            return "IDLE"
        }
        if audioEngine.isReceiverListening || audioEngine.isEngineRunning {
            return "READY"
        }
        return "OFFLINE"
    }

    // MARK: - Loopback Warning Banner

    @ViewBuilder
    private var warningBannerIfNeeded: some View {
        if audioEngine.isLoopbackDetected {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(CrimsonTheme.crimson)

                Text("AirPlay loopback: select headphones in Control Center rather than MyPEQ.")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(CrimsonTheme.textPrimary)
                    .lineLimit(2)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(CrimsonTheme.crimsonSoft)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(CrimsonTheme.crimson.opacity(0.55), lineWidth: 0.8)
            )
        }
    }

    // MARK: - Center Graph Stage

    private var graphStage: some View {
        ZStack {
            FrequencyResponseGraph(
                profile: displayedGraphProfile,
                sampleRate: audioEngine.sampleRate,
                editableBands: editingProfile?.bands ?? [],
                selectedBandID: selectedBand?.id,
                onSelectBand: { bandID in
                    selectedBandID = bandID
                },
                onDragBand: { bandID, freq, gain, isFinal in
                    guard let profile = editingProfile,
                          let existing = profile.bands.first(where: { $0.id == bandID }) else {
                        return
                    }
                    let updated = EQBand(
                        id: existing.id,
                        frequency: freq,
                        gain: gain,
                        q: existing.q,
                        type: existing.type,
                        isEnabled: existing.isEnabled
                    )
                    profileStore.updateBand(in: profile.id, band: updated, persist: isFinal)
                }
            )

            if profileStore.profiles.isEmpty {
                emptyProfilesOverlay
            }
        }
    }

    private var emptyProfilesOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(CrimsonTheme.crimson)

            VStack(spacing: 4) {
                Text("NO EQ PROFILES")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .tracking(1.0)
                    .foregroundStyle(CrimsonTheme.textPrimary)

                Text("Import an EqualizerAPO .txt preset or build a custom curve.")
                    .font(.system(size: 12))
                    .foregroundStyle(CrimsonTheme.textSecondary)
                    .multilineTextAlignment(.center)
            }

            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        pendingReplaceProfileID = nil
                        isFileImporterPresented = true
                    } label: {
                        Label("Import .txt", systemImage: "doc.badge.plus")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                    }
                    .nativeGlassCapsule(tint: CrimsonTheme.crimson, interactive: true)

                    Button {
                        newCustomNameDraft = ""
                        isNewCustomAlertPresented = true
                    } label: {
                        Label("Custom", systemImage: "slider.horizontal.3")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(CrimsonTheme.textPrimary)
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                    }
                    .nativeGlassCapsule(interactive: true)
                }
            }
        }
        .padding(20)
        .nativeGlassPanel(cornerRadius: 22, interactive: false)
        .padding(.horizontal, 28)
    }

    // MARK: - Horizontal Native Liquid Glass Profile Strip

    private var profileIconStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(profileStore.profiles) { profile in
                        profileChip(for: profile)
                    }

                    Menu {
                        Button {
                            pendingReplaceProfileID = nil
                            isFileImporterPresented = true
                        } label: {
                            Label("Import .txt File", systemImage: "doc.badge.plus")
                        }

                        Button {
                            newCustomNameDraft = ""
                            isNewCustomAlertPresented = true
                        } label: {
                            Label("New Custom Slot", systemImage: "slider.horizontal.3")
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(CrimsonTheme.textPrimary)
                            .frame(width: 36, height: 36)
                    }
                    .nativeGlassCircle(interactive: true)
                    .accessibilityLabel("Add EQ Profile")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 2)
            }
        }
    }

    private func profileChip(for profile: EQProfile) -> some View {
        let isActive = profileStore.isProfileActive(profile.id)
        let isEditing = editingProfile?.id == profile.id
        let isAutoLinked = profileStore.effectiveAutoMatchLabel(for: profile) != nil

        let tint: Color? = {
            if isActive && isEditing {
                return CrimsonTheme.crimson
            }
            if isActive {
                return Color.white.opacity(0.24)
            }
            if isEditing {
                return Color.white.opacity(0.12)
            }
            return nil
        }()

        return Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                profileStore.toggleProfileActive(id: profile.id)
                profileStore.selectProfileForEditing(id: profile.id)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: deviceIconName(for: profile))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isActive ? Color.white : CrimsonTheme.textSecondary)

                Text(profile.name)
                    .font(.system(size: 12, weight: isActive || isEditing ? .bold : .medium))
                    .foregroundStyle(isActive || isEditing ? CrimsonTheme.textPrimary : CrimsonTheme.textSecondary)
                    .lineLimit(1)

                if isAutoLinked {
                    Circle()
                        .fill(isActive ? Color.white : CrimsonTheme.crimson)
                        .frame(width: 5, height: 5)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .overlay(alignment: .bottom) {
                if isEditing && !isActive {
                    Capsule()
                        .fill(CrimsonTheme.crimson)
                        .frame(width: 16, height: 2)
                        .padding(.bottom, 3)
                }
            }
        }
        .nativeGlassCapsule(tint: tint, interactive: true)
        .contextMenu {
            slotMenuActions(for: profile)
        }
        .accessibilityLabel("\(profile.name), \(isActive ? "active" : "inactive")")
    }

    @ViewBuilder
    private func slotMenuActions(for profile: EQProfile) -> some View {
        Button {
            profileStore.selectProfileForEditing(id: profile.id)
        } label: {
            Label("Inspect / Edit Curve", systemImage: "waveform")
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

    // MARK: - Bottom Native Liquid Glass Hardware Console

    private func hardwareConsole(for profile: EQProfile) -> some View {
        let visibleBands = Array(profile.bands.prefix(APOParser.maxHardwareBands))
        let activeBand = selectedBand

        return VStack(spacing: 10) {
            // Band selector row + Add / Inspector
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(visibleBands.enumerated()), id: \.element.id) { index, band in
                                let isSelected = band.id == activeBand?.id
                                Button {
                                    selectedBandID = band.id
                                } label: {
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(band.isEnabled ? (isSelected ? Color.white : CrimsonTheme.crimson) : CrimsonTheme.textTertiary)
                                            .frame(width: 5, height: 5)

                                        Text("\(index + 1)")
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundStyle(isSelected ? Color.white : (band.isEnabled ? CrimsonTheme.textPrimary : CrimsonTheme.textTertiary))
                                    }
                                    .padding(.horizontal, 10)
                                    .frame(height: 30)
                                }
                                .nativeGlassCapsule(tint: isSelected ? CrimsonTheme.crimson : nil, interactive: true)
                            }
                        }
                    }

                    Button {
                        presentNewFilterSheet(for: profile)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(profile.bands.count < APOParser.maxHardwareBands ? CrimsonTheme.textPrimary : CrimsonTheme.textTertiary)
                            .frame(width: 30, height: 30)
                    }
                    .disabled(profile.bands.count >= APOParser.maxHardwareBands)
                    .nativeGlassCircle(interactive: true)
                    .accessibilityLabel("Add Filter Band")

                    if let activeBand {
                        Button {
                            filterEditorTarget = FilterEditorTarget(
                                profileID: profile.id,
                                profileName: profile.name,
                                existingBand: activeBand,
                                initialBand: activeBand
                            )
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(CrimsonTheme.textPrimary)
                                .frame(width: 30, height: 30)
                        }
                        .nativeGlassCircle(interactive: true)
                        .accessibilityLabel("Open Full Band Editor")
                    }
                }
            }

            // Main recessed hardware deck
            HStack(spacing: 12) {
                PreampDialView(preampDB: profile.preampDB) { newDB, isFinal in
                    profileStore.setPreamp(for: profile.id, db: newDB, persist: isFinal)
                }

                if let activeBand {
                    selectedBandControls(band: activeBand, in: profile)
                } else {
                    VStack(spacing: 8) {
                        Text("NO FILTER BANDS")
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .tracking(0.8)
                            .foregroundStyle(CrimsonTheme.textTertiary)

                        Button {
                            presentNewFilterSheet(for: profile)
                        } label: {
                            Label("Add Filter", systemImage: "plus")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 14)
                                .frame(height: 34)
                        }
                        .nativeGlassCapsule(tint: CrimsonTheme.crimson, interactive: true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 82)
                }
            }
        }
        .padding(12)
        .nativeGlassPanel(cornerRadius: 24, interactive: false)
    }

    private func selectedBandControls(band: EQBand, in profile: EQProfile) -> some View {
        VStack(spacing: 8) {
            // Shape selector icons + bypass + delete
            HStack(spacing: 6) {
                filterShapeButton(kind: .lowShelf, isSelected: band.type == .lsc || band.type == .ls) {
                    updateBandType(band: band, in: profile, to: .lsc)
                }

                filterShapeButton(kind: .peaking, isSelected: band.type == .pk) {
                    updateBandType(band: band, in: profile, to: .pk)
                }

                filterShapeButton(kind: .highShelf, isSelected: band.type == .hsc || band.type == .hs) {
                    updateBandType(band: band, in: profile, to: .hsc)
                }

                Spacer(minLength: 4)

                Button {
                    profileStore.toggleBand(profileID: profile.id, bandID: band.id)
                } label: {
                    Text(band.isEnabled ? "ON" : "OFF")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(band.isEnabled ? Color.white : CrimsonTheme.textTertiary)
                        .padding(.horizontal, 9)
                        .frame(height: 28)
                        .background(
                            Capsule()
                                .fill(band.isEnabled ? CrimsonTheme.crimson : CrimsonTheme.recessedWell)
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(band.isEnabled ? Color.clear : CrimsonTheme.hairline, lineWidth: 0.8)
                        )
                }
                .accessibilityLabel("Toggle Band Power")

                Button(role: .destructive) {
                    profileStore.deleteBand(in: profile.id, bandID: band.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(CrimsonTheme.textSecondary)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(CrimsonTheme.recessedWell))
                        .overlay(Circle().strokeBorder(CrimsonTheme.hairline, lineWidth: 0.8))
                }
                .accessibilityLabel("Delete Selected Band")
            }

            // Two stark recessed hardware readout tiles
            HStack(spacing: 8) {
                // GAIN +/- 0.5 dB tile
                HStack(spacing: 4) {
                    Button {
                        nudgeGain(band: band, in: profile, delta: -0.5)
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(CrimsonTheme.textPrimary)
                            .frame(width: 26, height: 42)
                    }

                    Button {
                        filterEditorTarget = FilterEditorTarget(
                            profileID: profile.id,
                            profileName: profile.name,
                            existingBand: band,
                            initialBand: band
                        )
                    } label: {
                        VStack(spacing: 1) {
                            Text("GAIN")
                                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(CrimsonTheme.textTertiary)

                            Text(String(format: "%+.1f", band.gain))
                                .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(band.isEnabled ? CrimsonTheme.crimson : CrimsonTheme.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                    }

                    Button {
                        nudgeGain(band: band, in: profile, delta: 0.5)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(CrimsonTheme.textPrimary)
                            .frame(width: 26, height: 42)
                    }
                }
                .frame(height: 44)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(CrimsonTheme.recessedWell)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(CrimsonTheme.hairline, lineWidth: 0.8)
                )

                // FREQ / Q tile
                Button {
                    filterEditorTarget = FilterEditorTarget(
                        profileID: profile.id,
                        profileName: profile.name,
                        existingBand: band,
                        initialBand: band
                    )
                } label: {
                    VStack(spacing: 1) {
                        Text(formatFrequency(band.frequency))
                            .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(CrimsonTheme.textPrimary)
                            .lineLimit(1)

                        Text(String(format: "Q %.2f", band.q))
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(CrimsonTheme.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(CrimsonTheme.recessedWell)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(CrimsonTheme.hairline, lineWidth: 0.8)
                    )
                }
            }
        }
    }

    private enum FilterShapeGlyphKind {
        case lowShelf
        case peaking
        case highShelf
    }

    private func filterShapeButton(
        kind: FilterShapeGlyphKind,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            FilterShapeGlyph(kind: kind)
                .stroke(
                    isSelected ? CrimsonTheme.crimson : CrimsonTheme.textSecondary,
                    style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round)
                )
                .frame(width: 22, height: 14)
                .frame(width: 34, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? CrimsonTheme.crimsonSoft : CrimsonTheme.recessedWell)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isSelected ? CrimsonTheme.crimson.opacity(0.65) : CrimsonTheme.hairline, lineWidth: 0.8)
                )
        }
    }

    // MARK: - Helpers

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

    private func updateBandType(band: EQBand, in profile: EQProfile, to newType: EQFilterType) {
        let updated = EQBand(
            id: band.id,
            frequency: band.frequency,
            gain: band.gain,
            q: band.q,
            type: newType,
            isEnabled: band.isEnabled
        )
        profileStore.updateBand(in: profile.id, band: updated, persist: true)
    }

    private func nudgeGain(band: EQBand, in profile: EQProfile, delta: Float) {
        let next = EQBand.clampGain(((band.gain + delta) * 10.0).rounded() / 10.0)
        let updated = EQBand(
            id: band.id,
            frequency: band.frequency,
            gain: next,
            q: band.q,
            type: band.type,
            isEnabled: band.isEnabled
        )
        profileStore.updateBand(in: profile.id, band: updated, persist: true)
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

    // MARK: - Filter Vector Glyph Shape

    private struct FilterShapeGlyph: Shape {
        let kind: FilterShapeGlyphKind

        func path(in rect: CGRect) -> Path {
            var path = Path()
            let w = rect.width
            let h = rect.height
            let midY = rect.midY

            switch kind {
            case .lowShelf:
                path.move(to: CGPoint(x: rect.minX, y: rect.minY + h * 0.22))
                path.addLine(to: CGPoint(x: rect.minX + w * 0.35, y: rect.minY + h * 0.22))
                path.addCurve(
                    to: CGPoint(x: rect.minX + w * 0.65, y: rect.minY + h * 0.78),
                    control1: CGPoint(x: rect.minX + w * 0.48, y: rect.minY + h * 0.22),
                    control2: CGPoint(x: rect.minX + w * 0.52, y: rect.minY + h * 0.78)
                )
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + h * 0.78))

            case .peaking:
                path.move(to: CGPoint(x: rect.minX, y: rect.minY + h * 0.78))
                path.addCurve(
                    to: CGPoint(x: rect.midX, y: rect.minY + h * 0.16),
                    control1: CGPoint(x: rect.minX + w * 0.28, y: rect.minY + h * 0.78),
                    control2: CGPoint(x: rect.minX + w * 0.34, y: rect.minY + h * 0.16)
                )
                path.addCurve(
                    to: CGPoint(x: rect.maxX, y: rect.minY + h * 0.78),
                    control1: CGPoint(x: rect.minX + w * 0.66, y: rect.minY + h * 0.16),
                    control2: CGPoint(x: rect.minX + w * 0.72, y: rect.minY + h * 0.78)
                )

            case .highShelf:
                path.move(to: CGPoint(x: rect.minX, y: rect.minY + h * 0.78))
                path.addLine(to: CGPoint(x: rect.minX + w * 0.35, y: rect.minY + h * 0.78))
                path.addCurve(
                    to: CGPoint(x: rect.minX + w * 0.65, y: rect.minY + h * 0.22),
                    control1: CGPoint(x: rect.minX + w * 0.48, y: rect.minY + h * 0.78),
                    control2: CGPoint(x: rect.minX + w * 0.52, y: rect.minY + h * 0.22)
                )
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + h * 0.22))
            }

            _ = midY
            return path
        }
    }
}

// MARK: - Stark Recessed Preamp Rotary Dial

private struct PreampDialView: View {
    let preampDB: Float
    let onChange: (Float, Bool) -> Void

    @State private var dragStartPreamp: Float?

    private var arcProgress: CGFloat {
        let clamped = min(max(Double(preampDB), -18.0), 18.0)
        return CGFloat((clamped + 18.0) / 36.0 * 0.75)
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(CrimsonTheme.recessedWell)

            // 270 deg track rotated so 0.0 = bottom-left, 0.375 = top center (0 dB), 0.75 = bottom-right
            Circle()
                .inset(by: 6)
                .trim(from: 0.0, to: 0.75)
                .stroke(CrimsonTheme.hairlineStrong, style: StrokeStyle(lineWidth: 3.0, lineCap: .round))
                .rotationEffect(.degrees(135))

            if abs(preampDB) > 0.05 {
                let startTrim = min(CGFloat(0.375), arcProgress)
                let endTrim = max(CGFloat(0.375), arcProgress)
                Circle()
                    .inset(by: 6)
                    .trim(from: startTrim, to: endTrim)
                    .stroke(CrimsonTheme.crimson, style: StrokeStyle(lineWidth: 3.0, lineCap: .round))
                    .rotationEffect(.degrees(135))
            }

            // 0 dB top-center tick
            Rectangle()
                .fill(Color.white.opacity(0.45))
                .frame(width: 1.2, height: 5)
                .offset(y: -35)

            VStack(spacing: 1) {
                Text(String(format: "%+.1f", preampDB))
                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(abs(preampDB) > 0.05 ? CrimsonTheme.crimson : CrimsonTheme.textPrimary)

                Text("PRE dB")
                    .font(.system(size: 8, weight: .semibold, design: .monospaced))
                    .foregroundStyle(CrimsonTheme.textTertiary)
            }

            Circle()
                .strokeBorder(CrimsonTheme.hairline, lineWidth: 0.8)
        }
        .frame(width: 82, height: 82)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if dragStartPreamp == nil {
                        dragStartPreamp = preampDB
                    }
                    let start = dragStartPreamp ?? preampDB
                    let delta = Float(-value.translation.height / 5.0)
                    let next = EQProfile.clampPreamp(((start + delta) * 10.0).rounded() / 10.0)
                    onChange(next, false)
                }
                .onEnded { value in
                    let start = dragStartPreamp ?? preampDB
                    let delta = Float(-value.translation.height / 5.0)
                    let next = EQProfile.clampPreamp(((start + delta) * 10.0).rounded() / 10.0)
                    dragStartPreamp = nil
                    onChange(next, true)
                }
        )
        .onTapGesture(count: 2) {
            onChange(0.0, true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Preamp Gain")
        .accessibilityValue(String(format: "%+.1f dB", preampDB))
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
                CrimsonTheme.canvas.ignoresSafeArea()

                Form {
                    Section {
                        Toggle("Band Active", isOn: $isEnabled)
                            .tint(CrimsonTheme.crimson)

                        Picker("Filter Type", selection: $filterType) {
                            Text("Peaking (PK)").tag(EQFilterType.pk)
                            Text("Low Shelf (LSC)").tag(EQFilterType.lsc)
                            Text("High Shelf (HSC)").tag(EQFilterType.hsc)
                        }
                        .pickerStyle(.segmented)
                    } header: {
                        Text("Filter")
                    }
                    .listRowBackground(CrimsonTheme.surface)

                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Frequency")
                                Spacer()
                                Text(frequency >= 1000 ? String(format: "%.2f kHz", frequency / 1000.0) : String(format: "%.0f Hz", frequency))
                                    .font(.system(.body, design: .monospaced).weight(.bold))
                                    .foregroundStyle(CrimsonTheme.crimson)
                            }
                            Slider(value: logFreqBinding, in: log10(20.0)...log10(20000.0))
                                .tint(CrimsonTheme.crimson)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Gain")
                                Spacer()
                                Text(String(format: "%+.1f dB", gain))
                                    .font(.system(.body, design: .monospaced).weight(.bold))
                                    .foregroundStyle(CrimsonTheme.crimson)
                            }
                            Slider(value: $gain, in: -18.0...18.0, step: 0.1)
                                .tint(CrimsonTheme.crimson)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Quality (Q)")
                                Spacer()
                                Text(String(format: "%.2f", q))
                                    .font(.system(.body, design: .monospaced).weight(.bold))
                                    .foregroundStyle(CrimsonTheme.textPrimary)
                            }
                            Slider(value: $q, in: 0.1...10.0, step: 0.05)
                                .tint(CrimsonTheme.crimson)
                        }
                    } header: {
                        Text("Parameters")
                    }
                    .listRowBackground(CrimsonTheme.surface)

                    if let onDelete {
                        Section {
                            Button("Delete Filter Band", role: .destructive) {
                                onDelete()
                                dismiss()
                            }
                        }
                        .listRowBackground(CrimsonTheme.surface)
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
        .preferredColorScheme(.dark)
        .tint(CrimsonTheme.crimson)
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
                Text("Create a blank parametric EQ profile that you can edit interactively.")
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
