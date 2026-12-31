import SwiftUI

/// Window 2: status, controls and results.
struct StatisticsView: View {
    @Bindable var model: GeneratorModel

    private var frames: FrameRecorder.Snapshot? { model.snapshot?.frames }

    var body: some View {
        VStack(spacing: 0) {
            StatusBox(status: model.status)
                .padding([.horizontal, .top], 20)
            LatencyBox(camera: model.camera)
                .padding([.horizontal, .top], 20)
            // Not inside the form: a form does not let a table in it scroll.
            if !model.isRunning, !model.camera.report.isEmpty {
                ReportList(camera: model.camera)
                    .padding([.horizontal, .top], 20)
            }
            Form {
                controls
                camera
                cpu
                display
                generator
                buffer
                counts
                delay
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
        // A plain background: macOS redraws it cheaper than a translucent one.
        .background(Color(nsColor: .windowBackgroundColor))
        .transaction { $0.animation = nil }
        .monospacedDigit()
        .frame(minWidth: 520, minHeight: 480)
    }

    private var controls: some View {
        @Bindable var source = model.camera
        return Section("Controls") {
            HStack {
                Button(model.isRunning ? "Stop" : "Start") {
                    if model.isRunning {
                        model.stop()
                    } else {
                        model.start()
                    }
                }
                .buttonStyle(.borderedProminent)
                Spacer()
                Button("Save CSV…") { model.saveCSV() }
                    .disabled(!model.canSave)
            }
            Group {
                TextField("RTSP URL", text: $source.url, prompt: Text("rtsp://user:password@host/path"))
                Picker("Video over", selection: $source.transport) {
                    ForEach(RTSPTransport.allCases) { Text($0.rawValue).tag($0) }
                }
            }
            .disabled(model.isRunning)
            Picker("Buffer", selection: $model.bufferSize) {
                ForEach(BufferSize.allCases) { Text($0.rawValue).tag($0) }
            }
            if model.isFullScreen {
                LabeledContent("Picture size", value: "Full screen")
            } else {
                Picker("Picture size", selection: Binding { model.pictureSize } set: { model.window?.setSize($0) }) {
                    ForEach(PictureSize.allCases.filter { $0 != .custom || model.pictureSize == .custom }) {
                        Text($0.rawValue).tag($0)
                    }
                }
            }
            Picker("Code row", selection: $model.codeRow) {
                ForEach(CodeRow.allCases) { Text($0.rawValue).tag($0) }
            }
        }
    }

    private var camera: some View {
        Section("Camera") {
            LabeledContent("Frames received", value: rate(model.camera.framesPerSecond, "fps"))
            LabeledContent("Damaged frames", value: "\(model.camera.summary.damaged)")
            LabeledContent("Lost packets", value: "\(model.camera.lostPackets)")
        }
    }

    private var cpu: some View {
        Section {
            LabeledContent("Whole Mac", value: percent(model.cpu.host))
            LabeledContent("Generator thread(s)", value: percent(model.cpu.generator))
            LabeledContent("Display thread", value: percent(model.cpu.display))
        } header: {
            Text("CPU load")
        } footer: {
            Text("Whole Mac: 100% is all cores. Threads: 100% is one core.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var display: some View {
        Section("Display with the generator window") {
            LabeledContent("Name", value: model.display?.name ?? "–")
            LabeledContent("Refresh rate, measured", value: rate(frames?.refreshRate, "Hz"))
            LabeledContent("Refresh rate, reported by macOS", value: rate(model.display?.reportedRate, "Hz"))
            LabeledContent("New frames displayed", value: rate(frames?.displayedRate, "fps"))
            LabeledContent("Picture on the display",
                           value: "\(Int(model.pictureSizeInPixels.width)) × \(Int(model.pictureSizeInPixels.height)) pixels")
        }
    }

    private var generator: some View {
        Section("Generator") {
            LabeledContent("Frames generated", value: "\(model.snapshot?.generated ?? 0)")
            LabeledContent("Generated in the last second", value: "\(Int(model.snapshot?.generatedRate ?? 0))")
            LabeledContent("Time to generate a frame", value: milliseconds(model.snapshot?.timePerFrame))
            LabeledContent("Generator threads", value: "\(model.snapshot?.threads ?? 0)")
        }
    }

    private var buffer: some View {
        let buffered = model.snapshot?.buffered ?? 0
        let capacity = model.snapshot?.capacity ?? 0
        return Section("Buffer") {
            LabeledContent("Frames waiting") {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(width: 140 * Double(buffered) / Double(max(capacity, 1)))
                    }
                    .frame(width: 140, height: 6)
                Text("\(buffered) of \(capacity)")
            }
            LabeledContent("Memory", value: "\((model.snapshot?.bytes ?? 0) / 1_000_000) MB")
        }
    }

    private var counts: some View {
        Section("Frames") {
            LabeledContent("Displayed", value: "\(frames?.displayed ?? 0)")
            LabeledContent("Without a display time from macOS", value: "\(frames?.withoutTime ?? 0)")
            if let last = frames?.lastWithoutTime, !last.isEmpty {
                LabeledContent("Last of them", value: last.map(String.init).joined(separator: ", "))
            }
            LabeledContent("Refreshes without a new frame", value: "\(frames?.missedRefreshes ?? 0)")
        }
    }

    private var delay: some View {
        Section {
            LabeledContent("Generated to displayed, mean of the last second", value: milliseconds(frames?.delay))
        } header: {
            Text("Delay")
        } footer: {
            Text("From the time on the frame to the time macOS displayed it. The monitor's own delay is not "
                 + "included: software cannot measure it.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func percent(_ value: Double?) -> String {
        value.map { String(format: "%.1f%%", $0 * 100) } ?? "–"
    }

    private func rate(_ value: Double?, _ unit: String) -> String {
        value.map { String(format: "%.2f ", $0) + unit } ?? "–"
    }

    private func milliseconds(_ value: Double?) -> String {
        value.map { String(format: "%.2f ms", $0 * 1000) } ?? "–"
    }
}

/// The result of the whole measurement.
private struct LatencyBox: View {
    let camera: CameraModel

    var body: some View {
        HStack {
            Text("Latency avg:")
            Text(camera.summary.average.map { String(format: "%.1f ms", $0 * 1000) } ?? "–")
            Spacer(minLength: 0)
        }
        .font(.title.bold())
    }
}

/// Every frame of the camera. Only shown after the measurement, so that it costs nothing during it.
private struct ReportList: View {
    let camera: CameraModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Report: \(camera.summary.measured) of \(camera.summary.frames) frames measured").font(.headline)
            Table(camera.report) {
                TableColumn("Camera frame") { Text(verbatim: "\($0.id)") }.width(85)
                TableColumn("Screen frame") { Text(verbatim: $0.number.map(String.init) ?? "–") }.width(85)
                TableColumn("Latency, ms") { Text($0.latency.map { String(format: "%.2f", $0 * 1000) } ?? "–") }.width(75)
                TableColumn("Note") { Text($0.result.rawValue) }
            }
            .frame(height: 320)
            Button("Save Report") { camera.saveReport() }
        }
    }
}

/// Green, yellow or red: how the app is doing, and why.
private struct StatusBox: View {
    let status: AppStatus

    private var color: Color {
        switch status.level {
        case .normal: .green
        case .warning: .yellow
        case .error: .red
        }
    }

    private var symbol: String {
        switch status.level {
        case .normal: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.title)
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 4) {
                Text(status.title).font(.headline)
                ForEach(status.messages, id: \.self) { Text($0) }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(color.opacity(0.18), in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).stroke(color, lineWidth: 1) }
    }
}
