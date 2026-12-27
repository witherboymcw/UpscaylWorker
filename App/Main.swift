import Combine
import SwiftUI

@main struct UpscaylWorkerApp: App {
  @StateObject private var model = Model()
  @Environment(\.scenePhase) var phase

  var body: some Scene {
    #if os(macOS)
    Window("UpscaylWorker", id: "worker") { content }
    #else
    WindowGroup { content }
    #endif
  }

  private var content: some View {
      Root()
        .environmentObject(model)
#if os(iOS)
        .onChange(of: phase) { value in
          if value == .background { model.background() }
          if value == .active { model.foreground() }
        }
        .onReceive(
          NotificationCenter.default.publisher(
            for: UIApplication.didReceiveMemoryWarningNotification)
        ) { _ in model.pressure() }
#else
        .frame(minWidth: 760, minHeight: 520)
#endif
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
          model.tick()
        }
        .alert(
          "UpscaylWorker",
          isPresented: Binding(
            get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })
        ) {
          Button("OK", role: .cancel) {}
        } message: {
          Text(model.problem ?? "")
        }
        #if DEBUG
          .task {
            if CommandLine.arguments.contains("--verify-worker") {
              await DeviceCheck.run()
            }
          }
        #endif
  }
}

struct Root: View {
  @EnvironmentObject var model: Model
#if os(iOS)
  @Environment(\.horizontalSizeClass) var size
  private var useSidebar: Bool { size == .regular }
#else
  private let useSidebar = true
#endif

  let sections = [
    ("Dashboard", "gauge.with.dots.needle.50percent"),
    ("Locations", "folder"),
    ("Queue", "list.bullet.rectangle"),
    ("Settings", "gearshape"),
    ("Logs", "text.alignleft"),
  ]

  @ViewBuilder func page(_ n: Int) -> some View {
    Group {
      switch n {
      case 1: Locations()
      case 2: QueueView()
      case 3: SettingsView()
      case 4: Logs()
      default: Dashboard()
      }
    }
    #if os(macOS)
    .environment(\.defaultMinListRowHeight, 36)
    .listStyle(.inset)
    #endif
    .navigationTitle(sections[n].0)
  }

  var body: some View {
    if #available(iOS 18.0, macOS 15.0, *) {
      TabView(selection: $model.section) {
        ForEach(0..<sections.count, id: \.self) { n in
          Tab(sections[n].0, systemImage: sections[n].1, value: n) {
            NavigationStack { page(n) }
          }
        }
      }
      .tabViewStyle(.sidebarAdaptable)
    } else if useSidebar {
      NavigationSplitView {
        List(
          selection: Binding<Int?>(
            get: { model.section }, set: { if let n = $0 { model.section = n } })
        ) {
          ForEach(0..<sections.count, id: \.self) { n in
            Label(sections[n].0, systemImage: sections[n].1).tag(n)
          }
        }.navigationTitle("UpscaylWorker")
      } detail: {
        NavigationStack { page(model.section) }.id(model.section)
      }
      .navigationSplitViewStyle(.balanced)
    } else {
      TabView(selection: $model.section) {
        ForEach(0..<sections.count, id: \.self) { n in
          NavigationStack { page(n) }
            .tabItem { Label(sections[n].0, systemImage: sections[n].1) }
            .tag(n)
        }
      }
    }
  }
}

func bytes(_ n: Int) -> String {
  ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
}

func duration(_ n: Int) -> String {
  String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
}

struct AddFoldersButton: View {
  @EnvironmentObject private var model: Model

  var body: some View {
    Button { model.section = 1 } label: {
      Label("Add folders to queue", systemImage: "folder.badge.plus")
        .labelStyle(.titleAndIcon)
    }.buttonStyle(.borderedProminent)
  }
}

struct Dashboard: View {
  @EnvironmentObject var model: Model
  @State private var stopping = false
  var m: Metrics { model.metrics }

  var thermal: String {
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: return "Nominal"
    case .fair: return "Fair"
    case .serious: return "Serious"
    case .critical: return "Critical"
    @unknown default: return "Unknown"
    }
  }

  var battery: String {
#if os(iOS)
    let device = UIDevice.current
    guard device.batteryLevel >= 0 else { return "Unavailable" }
    let state = device.batteryState
    return "\(Int(device.batteryLevel * 100))% · "
      + (state == .charging ? "Charging" : state == .full ? "Full" : "On battery")
#else
    return model.macPower.label
#endif
  }

  var body: some View {
    List {
      Section {
        HStack {
          Image(systemName: model.running ? "waveform.path.ecg" : "sparkles.rectangle.stack.fill")
            .font(.title).foregroundStyle(.teal).frame(width: 44)
          VStack(alignment: .leading, spacing: 4) {
            Text(model.workerName).foregroundStyle(.secondary).font(.subheadline)
            Text(
              model.pausedReason ?? (model.pendingAction.isEmpty ? m.status : model.pendingAction)
            ).font(.title2.bold())
          }
        }.padding(.vertical, 6)

        if let job = model.job {
          LabeledContent("Server", value: job.location.title)
          LabeledContent("Folder", value: job.location.source)
          if let issue = job.issue { Text(issue).foregroundStyle(.red).textSelection(.enabled) }
        } else {
          Text("Choose a folder of images or blobs to start upscaling.").foregroundStyle(.secondary)
        }
        controls
        if model.running {
          let pending = model.library.queued.filter { $0.state == .pending }
          if let next = pending.first {
            LabeledContent("Up next (\(pending.count) pending)", value: next.location.source)
          }
        }
        AddFoldersButton()
      }

      ForEach(model.slots) { slot in
        let stats = slot.control.snapshot
        Section(slot.label + " · " + stats.modelName) {
          Text(model.library.jobs.first(where: { $0.id == slot.id })?.location.source ?? "")
          Text(stats.deviceName).font(.caption)
          ProgressView(value: stats.frameProgress) { Text(stats.status) }
          LabeledContent("Upscaled", value: String(stats.completed))
          HStack {
            Button("Pause") { model.stopWorker(slot.id, .pause) }
            Button("Stop", role: .destructive) { model.stopWorker(slot.id, .stop) }
          }.buttonStyle(.bordered).disabled(slot.control.request != .none)
        }
      }
      Section {
        ProgressView(value: Double(min(m.publishedPNGs, m.sourceTotal)), total: Double(max(m.sourceTotal, 1))) {
          Text("Overall progress")
        } currentValueLabel: {
          Text("\(m.publishedPNGs) / \(m.sourceTotal)").monospacedDigit()
        }

        if m.blobNumber > 0 {
          LabeledContent("Batch \(m.blobNumber)", value: "\(m.blobCompleted) / \(m.blobFrameTotal) images")
        }

        if !m.currentFilename.isEmpty {
          ProgressView(value: m.frameProgress, total: 1.0) {
            Text(m.currentFilename).font(.caption.monospaced()).lineLimit(1)
          } currentValueLabel: {
            Text("\(Int(m.frameProgress * 100))%").monospacedDigit()
          }.tint(.teal)
        }

        LabeledContent("Published PNGs", value: "\(m.publishedPNGs)")
        LabeledContent("Remaining", value: "\(max(0, m.sourceTotal - m.publishedPNGs))")
        LabeledContent("Skipped (claimed elsewhere)", value: "\(m.skipped)")
        LabeledContent("Failed", value: "\(m.failed)")
      } header: {
        Text("Progress")
      } footer: {
        Text("Published PNGs in the upscayl folder out of the original source images, including claimed and archived frames.")
      }

      Section("Performance") {
        let avgSeconds = Double(model.elapsed) / Double(max(1, m.completed))
        let framesPerHour = m.completed > 0 ? 3600.0 * Double(m.completed) / Double(max(1, model.elapsed)) : 0
        LabeledContent("Elapsed", value: duration(model.elapsed))
        LabeledContent(
          "Estimated remaining",
          value: m.completed > 0 && m.remaining > 0
            ? duration(Int(avgSeconds * Double(m.remaining))) : "—")
        LabeledContent(
          "Average per frame",
          value: m.completed > 0 ? String(format: "%.2f s", avgSeconds) : "—")
        LabeledContent("Frames per hour", value: String(format: "%.1f", framesPerHour))
        LabeledContent("Download", value: bytes(model.down) + "/s")
        LabeledContent("Upload", value: bytes(model.up) + "/s")
      }

      Section("Inference Engine") {
        LabeledContent("Backend", value: m.backendName)
        LabeledContent("Device", value: m.deviceName)
        LabeledContent("Model", value: m.modelName)
        LabeledContent("Scale", value: "\(m.scale)x")
        LabeledContent("Tile size", value: m.tileSize == 0 ? "Auto" : "\(m.tileSize)")
      }

      Section("Device") {
        LabeledContent("Memory", value: bytes(model.memory))
        LabeledContent("Thermal state", value: thermal)
        LabeledContent("Battery", value: battery)
      }
    }
#if os(iOS)
    .listStyle(.insetGrouped)
#else
    .listStyle(.inset)
#endif
  }

  @ViewBuilder var controls: some View {
    if model.running {
      HStack {
        Button {
          model.stop(.pause)
        } label: {
          Label("Pause", systemImage: "pause.fill").frame(maxWidth: .infinity)
        }.buttonStyle(.borderedProminent)

        Button(role: .destructive) {
          stopping = true
        } label: {
          Label("Stop", systemImage: "stop.fill").frame(maxWidth: .infinity)
        }.buttonStyle(.bordered)
      }
      .disabled(!model.pendingAction.isEmpty)
      .confirmationDialog("Stop processing", isPresented: $stopping) {
        Button("Finish current frame") { model.stop(.finishFrame) }
        Button("Finish current batch") { model.stop(.finishBlob) }
        Button("Stop now", role: .destructive) { model.stop(.stop) }
      }
    } else if let job = model.job, job.state != .completed {
      HStack {
        Button {
          model.start(job.id)
        } label: {
          Label(
            job.state == .pending ? "Start" : job.state == .failed ? "Retry" : "Resume",
            systemImage: "play.fill"
          ).frame(maxWidth: .infinity)
        }.buttonStyle(.borderedProminent)

        if job.state == .paused || job.state == .failed {
          Button(role: .destructive) {
            model.clearTasks(job.id)
          } label: {
            Label("Clear", systemImage: "archivebox")
          }.buttonStyle(.bordered)
        }
      }
    } else if model.library.continueDismissed != true, let last = model.library.lastClaim {
      VStack(spacing: 8) {
        Button {
          model.continueLastClaim()
        } label: {
          Label("Continue · \(Worker.claimLabel(last.workName))", systemImage: "arrow.counterclockwise.circle.fill")
            .frame(maxWidth: .infinity)
        }.buttonStyle(.borderedProminent)
        Text(last.location.source).font(.caption).foregroundStyle(.secondary)
        Button("Dismiss suggestion") { model.dismissContinue() }
      }
    }
  }
}
