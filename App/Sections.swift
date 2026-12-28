import SwiftUI

struct QueueView: View {
  @EnvironmentObject var model: Model
  @State private var confirmClear = false

  var body: some View {
    List {
      Section {
        AddFoldersButton()
        if model.library.queued.isEmpty {
          Text("Your queue is empty.").foregroundStyle(.secondary)
        }
      }

      let pending = model.library.queued.filter { $0.state == .pending }
      if model.running || !pending.isEmpty {
        Section {
          if pending.contains(where: { model.canStart($0) }) {
            Button {
              model.start()
              model.section = 0
            } label: {
              Label("Start queue", systemImage: "play.fill")
            }
          }
        } footer: {
          Text("Each worker starts its next job when its current folder finishes successfully.")
        }
      }
      if !pending.isEmpty {
        Section("Pending (drag to reorder)") {
          ForEach(pending) { job in
            jobRow(job)
              .contextMenu {
                Button("Start this worker") { model.start(job.id, together: false) }
                  .disabled(!model.canStart(job))
              }
          }
          .onMove { source, destination in
            model.movePendingJobs(from: source, to: destination)
          }
        }
      }

      let others = model.library.queued.filter { $0.state != .pending }
      ForEach(others) { job in
        Section(job.state.rawValue.capitalized) {
          jobRow(job)
          if job.state != .completed && job.state != .active {
            Button(job.state == .failed ? "Retry" : "Resume") {
              model.start(job.id, together: false)
              model.section = 0
            }.disabled(!model.canStart(job))
          }
        }
      }

      if !model.library.clearedTasks.isEmpty {
        Section {
          NavigationLink {
            List(model.library.clearedTasks.reversed()) { job in
              VStack(alignment: .leading, spacing: 6) {
                Text(job.ane == true ? "ANE" : "GPU").font(.caption.bold()).foregroundStyle(.teal)
                Text(job.location.source).font(.headline)
                Text("\(job.state.rawValue.capitalized) · \(job.count) upscaled")
                  .foregroundStyle(.secondary)
                Button("Restore to Queue") { model.restoreTask(job.id) }
                  .buttonStyle(.bordered)
              }
            }
            .navigationTitle("Cleared Tasks")
          } label: {
            Label("Cleared Tasks (\(model.library.clearedTasks.count))", systemImage: "archivebox")
          }
        }
      }
    }
    .toolbar {
      ToolbarItemGroup(placement: .primaryAction) {
#if os(iOS)
        if model.library.queued.filter({ $0.state == .pending }).count > 1 {
          EditButton()
        }
#endif
        Button("Clear All") { confirmClear = true }
          .disabled(!model.library.queued.contains { $0.state != .active })
          .confirmationDialog(
            "Clear all inactive tasks?", isPresented: $confirmClear, titleVisibility: .visible
          ) {
            Button("Clear All") { model.clearTasks() }
            Button("Cancel", role: .cancel) {}
          } message: {
            Text(
              "Active work continues. Recovery journals are preserved and you can restore jobs from Cleared Tasks."
            )
          }
      }
    }
  }

  @ViewBuilder
  private func jobRow(_ job: Job) -> some View {
    HStack {
      NavigationLink {
        Results(job: job)
      } label: {
        VStack(alignment: .leading, spacing: 5) {
          Text(job.ane == true ? "ANE" : "GPU").font(.caption.bold()).foregroundStyle(.teal)
          Text(job.location.source).font(.headline)
          Text(
            job.location.title
              + " · \(model.slots.first(where: { $0.id == job.id })?.control.snapshot.completed ?? job.count) upscaled"
          ).foregroundStyle(.secondary)
          if let adoption = job.adoption { Text("Recovery · " + Worker.claimLabel(adoption)).font(.caption) }
          if let issue = job.issue {
            Text(issue).font(.caption).foregroundStyle(.red).textSelection(.enabled)
          }
        }
        #if os(macOS)
        .padding(.vertical, 6)
        #endif
      }
      JobAction(job: job)
    }
    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
      if job.state != .active {
        Button { model.clearTasks(job.id) } label: {
          Label("Clear", systemImage: "archivebox")
        }.tint(.orange)
        Button(role: .destructive) { model.removeJob(job.id) } label: {
          Label("Remove", systemImage: "trash")
        }
      }
    }
  }
}

/// Inactive jobs are archived locally. Active jobs use the worker's safe stop path.
struct JobAction: View {
  @EnvironmentObject private var model: Model
  let job: Job
  var onClear: () -> Void = {}
  @State private var confirming = false

  var body: some View {
    if job.state == .active {
      Button("Cancel", role: .destructive) { confirming = true }
        .buttonStyle(.bordered)
        .disabled(model.slots.first(where: { $0.id == job.id })?.control.request == .stop)
        .confirmationDialog("Stop this job?", isPresented: $confirming, titleVisibility: .visible) {
          Button("Stop job", role: .destructive) {
            model.stopWorker(job.id, .stop)
          }
          Button("Keep running", role: .cancel) {}
        } message: {
          Text("The worker will stop at a safe checkpoint. You can resume the job from Queue.")
        }
    } else {
      Button {
        model.clearTasks(job.id)
        onClear()
      } label: {
        Label("Clear", systemImage: "archivebox").labelStyle(.titleAndIcon)
      }
      .buttonStyle(.bordered)
      .help("Move to Cleared Tasks without deleting files")
    }
  }
}

struct Results: View {
  @EnvironmentObject private var model: Model
  @Environment(\.dismiss) private var dismiss
  let job: Job
  @State private var files = [FrameResultRecord]()
  @State private var claimFolder = ""

  var body: some View {
    List {
      if let current = model.library.queued.first(where: { $0.id == job.id }) {
        HStack {
          Text(current.state.rawValue.capitalized)
          Spacer()
          JobAction(job: current) { dismiss() }
        }
      }
      if !claimFolder.isEmpty { LabeledContent("Active claim", value: claimFolder) }
      if files.isEmpty { Text("No completed frames recorded yet.").foregroundStyle(.secondary) }
      ForEach(files) { r in
        VStack(alignment: .leading, spacing: 4) {
          Text(r.outputName).font(.subheadline)
          Text(
            "\(bytes(r.inputSize)) → \(bytes(r.outputSize)) · \(String(format: "%.2f s", r.elapsedSeconds))"
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        #if os(macOS)
        .padding(.vertical, 4)
        #endif
      }
    }
    .navigationTitle("Frame results")
    .task {
      claimFolder = Model.activeClaim(job) ?? ""
      let url = job.folder.appendingPathComponent("results.json")
      files = await Task.detached {
        ((try? JSONDecoder().decode([FrameResultRecord].self, from: Data(contentsOf: url))) ?? [])
          .reversed()
      }.value
    }
  }
}

struct SettingsView: View {
  @State private var confirmHistory = false
  @EnvironmentObject var model: Model
  @State private var tempBytes = 0
  @State private var tempClearedMessage = ""

  var body: some View {
    let o = $model.library.options
    Form {
      Section("History") {
        Button("Clear All History", role: .destructive) { confirmHistory = true }
          .confirmationDialog("Clear all history?", isPresented: $confirmHistory, titleVisibility: .visible) {
            Button("Clear All History", role: .destructive) { model.clearHistory() }
            Button("Cancel", role: .cancel) {}
          } message: {
            Text("Removes recent folders, Continue suggestions, logs and inactive tasks. Active and pending jobs, unfinished recovery work, saved servers and images are kept.")
          }
      }
      Section {
        Picker("New folder jobs", selection: Binding(
          get: { model.library.options.newJobMode },
          set: { model.library.options.workerMode = $0; model.save() })) {
          ForEach(["GPU", "ANE", "Both"], id: \.self) { Text($0) }
        }
        let batch = model.library.options.aneBatchSize ?? model.library.options.blobSize
        Stepper("ANE batch size · \(batch)", value: Binding(
          get: { model.library.options.aneBatchSize ?? model.library.options.blobSize },
          set: { model.library.options.aneBatchSize = $0 }), in: 1...500)
        Toggle("Use Core ML on GPU", isOn: Binding(
          get: { model.library.options.usesCoreMLGPU },
          set: { model.library.options.gpuCoreML = $0; model.save() }))
        Picker("Core ML model", selection: Binding(
          get: { model.library.options.coreMLModel },
          set: { model.library.options.aneModel = $0; model.save() })) {
          ForEach(CoreMLInferenceBackend.names, id: \.self) { Text($0) }
        }
      } header: {
        Text("Workers")
      } footer: {
        Text("ANE requires macOS 15 or iOS 18 and a compatible device. Both creates two independent jobs per folder. Workers claim different batches. Models can produce visibly different frames. Use one worker for consistent video.")
      }
      Section("Worker") {
        TextField("Name", text: o.worker)
        Text(model.library.options.identifier.uuidString)
          .font(.caption.monospaced())
          .textSelection(.enabled)
      }

      Section {
        OutputSizeSettings(options: o)

        if model.library.options.usesCoreMLGPU {
          Text("GPU and ANE use the selected Core ML model with 512 px tiles.")
        } else {
          Picker("Model", selection: o.modelName) {
            ForEach(InferenceConfiguration.availableModels, id: \.self) { name in
              Text(name.dropLast(3).replacingOccurrences(of: "-", with: " ").capitalized
                .replacingOccurrences(of: "Ultrasharp", with: "UltraSharp")).tag(name)
            }
            if !InferenceConfiguration.availableModels.contains(o.modelName.wrappedValue) {
              Text("Unavailable").tag(o.modelName.wrappedValue)
            }
          }
          .pickerStyle(.menu)
          .onChange(of: o.modelName.wrappedValue) { _ in model.save() }

          Picker("Tile size", selection: o.tileSize) {
            Text("Auto").tag(0)
            Text("64").tag(64)
            Text("128").tag(128)
            Text("256").tag(256)
            Text("512").tag(512)
          }

          Picker("Device", selection: o.device) {
            Text("Automatic").tag(InferenceDevice.automatic)
            if model.metrics.supportsGPU {
              Text("GPU").tag(InferenceDevice.gpu)
            }
            if model.metrics.supportsCPU {
              Text("CPU").tag(InferenceDevice.cpu)
            }
          }
          if !model.metrics.supportsGPU {
            Text("GPU inference is unavailable on the active backend.").font(.caption).foregroundStyle(.secondary)
          }
          if !model.metrics.supportsCPU {
            Text("CPU inference is unavailable on the active backend.").font(.caption).foregroundStyle(.secondary)
          }
        }
      } header: {
        Text("GPU worker")
      } footer: {
        Text("Changes apply when a job starts or resumes.")
      }

      Section {
        Stepper("Batch size · \(o.blobSize.wrappedValue)", value: o.blobSize, in: 1...500)
        Toggle("Prefetch next Core ML tile", isOn: o.prefetchOneFrame)
        Toggle("Read back and verify uploads", isOn: o.verifyTransfers)
      } header: {
        Text("Workload & Batches")
      } footer: {
        Text("Each batch reserves loose images. Prefetch starts one tile of the next frame during CPU processing on devices with at least 4 GB of memory.")
      }

      Section("Network & Retries") {
        Stepper("Max retries · \(o.maxRetries.wrappedValue)", value: o.maxRetries, in: 0...10)
        Stepper(
          "Network timeout · \(o.networkTimeoutSeconds.wrappedValue)s",
          value: o.networkTimeoutSeconds, in: 10...120, step: 5)
      }

      Section("Power") {
        Toggle("Keep screen awake while processing", isOn: o.awake)
        Toggle("Charging-only processing", isOn: o.power)
        if model.library.options.power {
          Toggle("Resume when power returns", isOn: o.autoResume)
        }
      }

      Section("Temporary Storage") {
        LabeledContent("Cached temporary files", value: bytes(tempBytes))
        Button("Clear temporary files") {
          let count = model.clearTemporaryStorage()
          tempBytes = model.temporaryStorageBytes()
          tempClearedMessage = "Removed \(count) temporary items."
        }.disabled(model.running)
        if !tempClearedMessage.isEmpty {
          Text(tempClearedMessage).font(.caption).foregroundStyle(.secondary)
        }
      }

      Section("Diagnostics") {
        #if os(iOS)
        LabeledContent("Background GPU device support",
          value: ContinuedProcessing.supportsBackgroundGPU ? "Reported" : "Unavailable")
        Text("iPadOS or iOS must report GPU support, and the signed app also needs Background GPU Access.")
          .font(.caption).foregroundStyle(.secondary)
        #endif
        Toggle("Log each claim", isOn: o.verbose)
        NavigationLink("Third-party licenses") { Licenses() }
      }
    }
    #if os(macOS)
    .formStyle(.grouped)
    .scrollIndicators(.visible)
    .frame(maxWidth: 840)
    .frame(maxWidth: .infinity, alignment: .top)
    #endif
    .onAppear { tempBytes = model.temporaryStorageBytes() }
    .onDisappear { model.save() }
  }
}

struct Licenses: View {
  @State private var text = ""
  var body: some View {
    ScrollView { Text(text).font(.caption).textSelection(.enabled).padding() }
      .navigationTitle("Licenses")
      .task {
        if let url = Bundle.main.url(forResource: "ThirdParty", withExtension: "txt") {
          text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        }
      }
  }
}

struct Logs: View {
  @State private var confirmClearLogs = false
  @EnvironmentObject var model: Model
  var body: some View {
    List {
      if model.library.events.isEmpty { Text("No events yet.").foregroundStyle(.secondary) }
      ForEach(model.library.events.indices.reversed(), id: \.self) { i in
        Text(model.library.events[i]).font(.caption.monospaced()).textSelection(.enabled)
          #if os(macOS)
          .padding(.vertical, 4)
          #endif
      }
    }.toolbar {
      Button("Clear logs") { confirmClearLogs = true }
        .disabled(model.library.events.isEmpty)
        .confirmationDialog("Clear all log entries?", isPresented: $confirmClearLogs, titleVisibility: .visible) {
          Button("Clear logs", role: .destructive) { model.clearLogs() }
          Button("Cancel", role: .cancel) {}
        }
      ShareLink(item: model.library.events.joined(separator: "\n")) {
        Label("Export", systemImage: "square.and.arrow.up")
      }
    }
  }
}

private struct OutputSizeSettings: View {
  @Binding var options: Options
  var body: some View {
    Picker("Output size", selection: $options.outputPreset) {
      ForEach(OutputPreset.allCases, id: \.self) { preset in
        Text(preset.rawValue).tag(preset)
      }
    }
    if let target = Binding($options.target) {
      if options.outputPreset == .custom {
        dimension("Width", target.width)
        dimension("Height", target.height)
        Toggle("Preserve aspect ratio", isOn: target.preserveAspect)
      }
      Text(target.wrappedValue.preserveAspect
        ? "Fit within \(target.wrappedValue.width) × \(target.wrappedValue.height) without cropping or stretching."
        : "Exact dimensions can stretch the image.")
        .font(.caption).foregroundStyle(.secondary)
    }
    Text("Lanczos 3 reduces the model’s 4× output to the selected size. Maximum 4× and 80 MP. Use a fresh folder when changing size.")
      .font(.caption).foregroundStyle(.secondary)
  }

  private func dimension(_ label: String, _ value: Binding<Int>) -> some View {
    LabeledContent(label) {
      TextField("Pixels", value: value, format: .number.grouping(.never))
        .multilineTextAlignment(.trailing)
        .frame(maxWidth: 130)
        #if os(iOS)
        .keyboardType(.numberPad)
        #endif
      Text("px").foregroundStyle(.secondary)
    }
  }
}
