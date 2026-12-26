import SwiftUI

struct QueueView: View {
  @EnvironmentObject var model: Model
  @State private var confirmClear = false

  var body: some View {
    List {
      if model.library.queued.isEmpty {
        Section {
          Text("Your queue is empty. Folders run sequentially.").foregroundStyle(.secondary)
          ChooseSourceButton()
        }
      }

      let pending = model.library.queued.filter { $0.state == .pending }
      if model.running || !pending.isEmpty {
        Section {
          if !model.running {
            Button {
              model.start()
              model.section = 0
            } label: {
              Label("Start queue", systemImage: "play.fill")
            }
          }
          AddFoldersButton()
        } footer: {
          Text("After each folder finishes successfully, the next pending folder starts automatically.")
        }
      }
      if !pending.isEmpty {
        Section("Pending (drag to reorder)") {
          ForEach(pending) { job in
            jobRow(job)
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
              model.start(job.id)
              model.section = 0
            }.disabled(model.running)
          }
        }
      }

      if !model.library.clearedTasks.isEmpty {
        Section {
          NavigationLink {
            List(model.library.clearedTasks.reversed()) { job in
              VStack(alignment: .leading, spacing: 6) {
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
      ToolbarItemGroup(placement: .navigationBarTrailing) {
        if model.library.queued.filter({ $0.state == .pending }).count > 1 {
          EditButton()
        }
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
    NavigationLink {
      Results(job: job)
    } label: {
      VStack(alignment: .leading, spacing: 5) {
        Text(job.location.source).font(.headline)
        Text(
          job.location.title
            + " · \(job.id == model.current ? model.metrics.completed : job.count) upscaled"
        ).foregroundStyle(.secondary)
        if let adoption = job.adoption { Text("Recovery · " + adoption).font(.caption) }
        if let issue = job.issue {
          Text(issue).font(.caption).foregroundStyle(.red).textSelection(.enabled)
        }
      }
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

struct Results: View {
  let job: Job
  @State private var files = [FrameResultRecord]()
  @State private var claimFolder = ""

  var body: some View {
    List {
      if !claimFolder.isEmpty { LabeledContent("Active claim", value: claimFolder) }
      if files.isEmpty { Text("No completed frames recorded yet.").foregroundStyle(.secondary) }
      ForEach(files) { r in
        VStack(alignment: .leading, spacing: 3) {
          Text(r.outputName).font(.subheadline)
          Text(
            "\(bytes(r.inputSize)) → \(bytes(r.outputSize)) · \(String(format: "%.2f s", r.elapsedSeconds))"
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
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
  @EnvironmentObject var model: Model
  @State private var tempBytes = 0
  @State private var tempClearedMessage = ""

  var body: some View {
    let o = $model.library.options
    Form {
      Section("Worker") {
        TextField("Name", text: o.worker)
        Text(model.library.options.identifier.uuidString)
          .font(.caption.monospaced())
          .textSelection(.enabled)
      }

      Section {
        Picker("Scale", selection: o.scale) {
          Text("2x").tag(2)
          Text("4x").tag(4)
        }
        .pickerStyle(.segmented)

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
      } header: {
        Text("AI Upscaling")
      } footer: {
        Text("Digital Art is the default. Changes apply when a job starts or resumes.")
      }

      Section {
        Stepper("Blob size · \(o.blobSize.wrappedValue)", value: o.blobSize, in: 1...500)
        Toggle("Prefetch next compressed frame", isOn: o.prefetchOneFrame)
        Toggle("Read back and verify uploads", isOn: o.verifyTransfers)
      } header: {
        Text("Workload & Blobs")
      } footer: {
        Text("Used when splitting loose images into blobs. Already split blobs are processed as-is.")
      }

      Section("Network & Retries") {
        Stepper("Max retries · \(o.maxRetries.wrappedValue)", value: o.maxRetries, in: 0...10)
        Stepper(
          "Network timeout · \(o.networkTimeoutSeconds.wrappedValue)s",
          value: o.networkTimeoutSeconds, in: 10...120, step: 5)
      }

      Section("Power & Temperature") {
        Toggle("Keep screen awake while processing", isOn: o.awake)
        Toggle("Pause at serious thermal pressure", isOn: o.thermal)
        Toggle("Pause at critical thermal pressure", isOn: o.critical)
        Toggle("Resume after cooling", isOn: o.autoResume)
        Toggle("Charging-only processing", isOn: o.power)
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
        Toggle("Log each claim", isOn: o.verbose)
        NavigationLink("Third-party licenses") { Licenses() }
      }
    }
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
  @EnvironmentObject var model: Model
  var body: some View {
    List {
      if model.library.events.isEmpty { Text("No events yet.").foregroundStyle(.secondary) }
      ForEach(model.library.events.indices.reversed(), id: \.self) { i in
        Text(model.library.events[i]).font(.caption.monospaced()).textSelection(.enabled)
      }
    }.toolbar {
      ShareLink(item: model.library.events.joined(separator: "\n")) {
        Label("Export", systemImage: "square.and.arrow.up")
      }
    }
  }
}
