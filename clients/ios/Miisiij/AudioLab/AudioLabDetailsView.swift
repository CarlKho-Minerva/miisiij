import SwiftUI

/// Everything technical: pipeline health, the actual route, available microphones, the session as
/// iOS reports it, the setups, recovery controls, the event history and the export.
struct AudioLabDetailsView: View {
    @Environment(AudioRouteManager.self) private var audio
    @State private var includeDeviceNames = false
    @State private var exportPreview: ExportPreview?
    @State private var confirmClear = false

    var body: some View {
        let snapshot = audio.snapshot
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                healthCard(snapshot)
                routeCard(snapshot.session)
                inputsCard(snapshot.session)
                sessionCard(snapshot.session)
                setupsCard(snapshot)
                recoveryCard(snapshot)
                exportCard
                historyCard
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .miiPage()
        .navigationTitle("Details")
        .navigationBarTitleDisplayMode(.inline)
        // Starting is idempotent; this covers arriving here without passing through the lab screen.
        .task { await audio.start() }
        .sheet(item: $exportPreview) { preview in
            DiagnosticsExportView(preview: preview)
        }
        .confirmationDialog("Clear the audio history?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear history", role: .destructive) { audio.clearHistory() }
        } message: {
            Text("This removes the saved list of audio events from this phone.")
        }
    }

    // MARK: Health

    private func healthCard(_ snapshot: AudioRouteSnapshot) -> some View {
        let pipeline = snapshot.pipeline
        return MiiCard {
            SectionHeading(text: "Pipeline health")
            Text(snapshot.summary.headline)
                .font(Theme.Font.secondary)
                .foregroundStyle(Theme.Ink.primary)
            DetailRow(label: "Engine", value: pipeline.engineRunning ? "running" : "stopped")
            DetailRow(label: "Microphone tap", value: tapDescription(pipeline))
            DetailRow(label: "Buffers per second", value: String(format: "%.1f", pipeline.buffersPerSecond))
            DetailRow(label: "Last buffer", value: pipeline.lastBufferAge.map { String(format: "%.2f s ago", $0) } ?? "none yet")
            DetailRow(label: "Session active", value: snapshot.session.isActive ? "yes" : "no")
            DetailRow(label: "Hardware sample rate", value: hz(pipeline.hardwareSampleRate))
            DetailRow(label: "Engine input format", value: "\(hz(pipeline.engineInputSampleRate)), \(pipeline.engineInputChannels) ch")
            DetailRow(label: "Engine output format", value: hz(pipeline.engineOutputSampleRate))
            DetailRow(label: "Engine rebuilds", value: "\(pipeline.rebuildCount)")
            DetailRow(label: "Signal", value: pipeline.tapInstalled ? signalWord(snapshot.signal) : "not listening (no input)")
            ForEach(pipeline.sampleRateMismatches, id: \.self) { mismatch in
                Text(mismatch).font(Theme.Font.caption).foregroundStyle(Theme.Signal.warn)
            }
            Toggle(isOn: Binding(get: { pipeline.voiceProcessingEnabled },
                                 set: { audio.setVoiceProcessing($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Call-style voice processing").font(Theme.Font.secondary)
                    Text("Apple's echo cancellation and level control, as a call would use. Changes the input format and can change what iOS reports.")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(Theme.Ink.primary)
            .disabled(!snapshot.isRunning)
        }
    }

    private func tapDescription(_ pipeline: PipelineHealth) -> String {
        if !pipeline.tapInstalled { return "not installed (no input)" }
        return pipeline.tapDelivering ? "delivering buffers" : "installed, not delivering"
    }

    private func signalWord(_ signal: SignalState) -> String {
        switch signal {
        case .waitingForFirstBuffer: return "waiting for first buffer"
        case .noBuffers(let s): return "no buffers for \(s) s"
        case .digitalZero(let s): return "all-zero buffers for \(s) s"
        case .quiet(let s): return "quiet (live noise floor) for \(s) s"
        case .signal: return "signal present"
        }
    }

    // MARK: Route

    private func routeCard(_ state: AudioSessionState) -> some View {
        MiiCard {
            SectionHeading(text: "Route in use (currentRoute)")
            Text("Inputs").font(Theme.Font.caption).foregroundStyle(Theme.Ink.secondary)
            if state.route.inputs.isEmpty { Text("None").font(Theme.Font.secondary) }
            ForEach(Array(state.route.inputs.enumerated()), id: \.offset) { _, port in portBlock(port) }
            Hairline()
            Text("Outputs").font(Theme.Font.caption).foregroundStyle(Theme.Ink.secondary)
            if state.route.outputs.isEmpty { Text("None").font(Theme.Font.secondary) }
            ForEach(Array(state.route.outputs.enumerated()), id: \.offset) { _, port in portBlock(port) }
        }
    }

    private func portBlock(_ port: PortSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(port.name).font(Theme.Font.secondary).foregroundStyle(Theme.Ink.primary)
            DetailRow(label: "Type", value: "\(port.kind.plainName) (\(port.rawType))")
            if let source = port.selectedDataSourceName {
                DetailRow(label: "Selected data source", value: source)
            }
            DetailRow(label: "Channels", value: port.channels.isEmpty ? "not reported"
                      : "\(port.channels.count): " + port.channels.map(\.name).joined(separator: ", "))
            if port.hasHardwareVoiceCallProcessing {
                DetailRow(label: "Hardware voice processing", value: "yes")
            }
            if let hq = port.bluetoothHighQualityRecording {
                DetailRow(label: "Bluetooth high-quality recording",
                          value: "\(hq.supported ? "supported" : "not supported"), \(hq.enabled ? "on" : "off")")
            }
            if let farField = port.bluetoothFarFieldCapture {
                DetailRow(label: "Far-field capture",
                          value: "\(farField.supported ? "supported" : "not supported"), \(farField.enabled ? "on" : "off")")
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: Inputs

    private func inputsCard(_ state: AudioSessionState) -> some View {
        MiiCard {
            SectionHeading(text: "Microphones available (availableInputs)")
            Text("Every microphone listed here can be selected; iOS only lists inputs that fit the current setup. Bluetooth headsets appear only when the setup allows Bluetooth hands-free.")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
            DetailRow(label: "Preferred input", value: state.preferredInput?.displayName ?? "none (iOS chooses)")
            if state.availableInputs.isEmpty { Text("None").font(Theme.Font.secondary) }
            ForEach(state.availableInputs) { port in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(port.name).font(Theme.Font.secondary)
                        Spacer()
                        if port.uid == state.route.primaryInput?.uid {
                            Text("in use").font(Theme.Font.caption).foregroundStyle(Theme.Signal.good)
                        }
                    }
                    DetailRow(label: "Type", value: "\(port.kind.plainName) (\(port.rawType))")
                    ForEach(port.dataSources) { source in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.name + (source.name == port.selectedDataSourceName ? " (selected)" : ""))
                                    .font(Theme.Font.caption)
                                Text(dataSourceLine(source))
                                    .font(Theme.Font.micro)
                                    .foregroundStyle(Theme.Ink.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            if let uid = port.uid {
                                Button("Use") { audio.selectDataSource(portUID: uid, dataSourceID: source.id) }
                                    .font(Theme.Font.caption)
                            }
                        }
                    }
                    if port.uid != state.route.primaryInput?.uid {
                        Button("Use this microphone") { audio.selectInput(uid: port.uid) }
                            .buttonStyle(.pill)
                    }
                }
                Hairline()
            }
        }
    }

    private func dataSourceLine(_ source: DataSourceSnapshot) -> String {
        var parts: [String] = []
        if let location = source.location { parts.append("location \(location)") }
        if let orientation = source.orientation { parts.append("faces \(orientation)") }
        if !source.supportedPolarPatterns.isEmpty {
            parts.append("patterns " + source.supportedPolarPatterns.joined(separator: ", "))
        }
        if let selected = source.selectedPolarPattern { parts.append("using \(selected)") }
        return parts.isEmpty ? "no further detail" : parts.joined(separator: "; ")
    }

    // MARK: Session

    private func sessionCard(_ state: AudioSessionState) -> some View {
        MiiCard {
            SectionHeading(text: "Session as iOS reports it")
            DetailRow(label: "Category", value: state.category)
            DetailRow(label: "Mode", value: state.mode)
            DetailRow(label: "Options in effect", value: state.options.isEmpty ? "none" : state.options.joined(separator: ", "))
            DetailRow(label: "Sample rate", value: hz(state.sampleRate))
            DetailRow(label: "Preferred sample rate", value: state.preferredSampleRate > 0 ? hz(state.preferredSampleRate) : "none")
            DetailRow(label: "IO buffer", value: ms(state.ioBufferDuration))
            DetailRow(label: "Input latency", value: ms(state.inputLatency))
            DetailRow(label: "Output latency", value: ms(state.outputLatency))
            DetailRow(label: "Channels in / out", value: "\(state.inputNumberOfChannels) / \(state.outputNumberOfChannels)")
            DetailRow(label: "Input gain", value: state.inputGain.map { String(format: "%.2f (settable)", $0) } ?? "not settable")
            DetailRow(label: "Output volume", value: String(format: "%.2f", state.outputVolume))
            DetailRow(label: "Input available", value: state.isInputAvailable ? "yes" : "no")
            DetailRow(label: "Other audio playing", value: state.isOtherAudioPlaying ? "yes" : "no")
            DetailRow(label: "Secondary audio should be silenced", value: state.secondaryAudioShouldBeSilenced ? "yes" : "no")
            DetailRow(label: "Record permission", value: state.recordPermission.rawValue)
            DetailRow(label: "App input muted", value: state.isInputMuted ? "yes" : "no")
            if let available = state.echoCancelledInputAvailable {
                DetailRow(label: "Echo-cancelled input", value: "\(available ? "available" : "not available"), \(state.echoCancelledInputEnabled == true ? "on" : "off")")
            }
            if let muted = state.isOutputMuted {
                DetailRow(label: "Output muted by iOS", value: muted ? "yes" : "no")
            }
        }
    }

    // MARK: Setups

    private func setupsCard(_ snapshot: AudioRouteSnapshot) -> some View {
        MiiCard {
            SectionHeading(text: "Setups")
            DetailRow(label: "Active", value: AudioProfile.profile(snapshot.activeProfile).title)
            if let decision = snapshot.automaticDecision {
                DetailRow(label: "Automatic chose", value: decision.profile.map { AudioProfile.profile($0).title } ?? "iOS routing")
                Text(decision.reason).font(Theme.Font.caption).foregroundStyle(Theme.Ink.secondary)
            }
            Text("Requested: " + snapshot.appliedRequest.plainDescription)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.primary)
                .fixedSize(horizontal: false, vertical: true)
            if let verification = snapshot.verification {
                Text(verification.sentence)
                    .font(Theme.Font.caption)
                    .foregroundStyle(verification.isGranted ? Theme.Signal.good : Theme.Signal.warn)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(verification.problems, id: \.self) { problem in
                    Text(problem).font(Theme.Font.caption).foregroundStyle(Theme.Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Hairline()
            ForEach(AudioProfile.all) { profile in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(profile.title).font(Theme.Font.secondary)
                        Spacer()
                        if profile.id == snapshot.activeProfile {
                            Text("active").font(Theme.Font.caption).foregroundStyle(Theme.Signal.good)
                        } else {
                            Button("Apply") { audio.apply(profile.id) }.font(Theme.Font.caption)
                        }
                    }
                    Text(profile.request.plainDescription)
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: Recovery

    private func recoveryCard(_ snapshot: AudioRouteSnapshot) -> some View {
        MiiCard {
            SectionHeading(text: "Recovery")
            Text("The lab already recovers on its own after route changes, interruptions and media-service resets. Use these when it did not.")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Reactivate the audio session") { audio.reactivateSession() }
                .buttonStyle(PillButtonStyle(fillsWidth: true))
            Button("Rebuild the audio engine") { audio.rebuildEngine() }
                .buttonStyle(PillButtonStyle(fillsWidth: true))
            Button("Apply the setup again") { audio.reapplyProfile() }
                .buttonStyle(PillButtonStyle(fillsWidth: true))
            Button("Reset to Automatic") { audio.resetToAutomatic() }
                .buttonStyle(PillButtonStyle(fillsWidth: true))
            Hairline().padding(.vertical, 4)
            Button("Check for Bluetooth earbuds") { audio.checkForBluetoothEarbuds() }
                .buttonStyle(PillButtonStyle(fillsWidth: true))
            Text(bluetoothProbeText(snapshot.probedBluetooth))
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .disabled(!snapshot.isRunning)
    }

    private func bluetoothProbeText(_ found: [PortRef]?) -> String {
        let how = "This briefly allows Bluetooth so iOS lists every connected headset, then puts your setup back. Sound may jump to the headset for a moment."
        guard let found else { return how }
        if found.isEmpty { return "Last check: no Bluetooth headset is connected. " + how }
        return "Last check found: " + found.map(\.displayName).joined(separator: ", ") + ". " + how
    }

    // MARK: Export

    private var exportCard: some View {
        MiiCard {
            SectionHeading(text: "Diagnostics export")
            Text("A JSON document with the state above and the event history. It never contains audio or device identifiers. You see the whole document before you share it.")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(isOn: $includeDeviceNames) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Include device names").font(Theme.Font.secondary)
                    Text("Names like \"Alex's AirPods\" are personal. When this is off they become generic names such as \"Bluetooth headset 1\".")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(Theme.Ink.primary)
            Button("Preview the export") {
                exportPreview = ExportPreview.make(audio.diagnosticsReport(includeDeviceNames: includeDeviceNames))
            }
            .buttonStyle(PillButtonStyle(kind: .primary, fillsWidth: true))
        }
    }

    // MARK: History

    private var historyCard: some View {
        MiiCard {
            HStack {
                SectionHeading(text: "History")
                Spacer()
                Text("\(audio.events.count) of \(AudioEventLog.defaultCapacity)")
                    .font(Theme.Font.diagnostics)
                    .foregroundStyle(Theme.Ink.secondary)
            }
            if audio.events.isEmpty {
                Text("Nothing has happened yet.").font(Theme.Font.secondary).foregroundStyle(Theme.Ink.secondary)
            }
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(audio.events.reversed()) { event in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(event.date, format: .dateTime.hour().minute().second())
                            .font(Theme.Font.micro.monospacedDigit())
                            .foregroundStyle(Theme.Ink.secondary)
                        Text(event.title)
                            .font(Theme.Font.caption)
                            .foregroundStyle(event.kind == .error ? Theme.Signal.bad : Theme.Ink.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let detail = event.detail {
                            Text(detail)
                                .font(Theme.Font.micro)
                                .foregroundStyle(Theme.Ink.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            if !audio.events.isEmpty {
                Button("Clear history") { confirmClear = true }
                    .buttonStyle(PillButtonStyle(kind: .destructive, fillsWidth: true))
            }
        }
    }

    // MARK: Formatting

    private func hz(_ value: Double) -> String {
        value > 0 ? String(format: "%.0f Hz", value) : "none"
    }

    private func ms(_ seconds: Double) -> String {
        String(format: "%.1f ms", seconds * 1000)
    }
}
