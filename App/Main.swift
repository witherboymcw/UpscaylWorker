import Combine
import SwiftUI

@main struct UpscaylWorkerApp: App {
  @StateObject private var model = Model()
  @Environment(\.scenePhase) var phase

  var body: some Scene {
    #if os(macOS)
    Window("UpscaylWorker", id: "worker") { content }
      .windowResizability(.contentMinSize)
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
        .frame(minHeight: 520)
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
        .confirmationDialog(
          "Run this task on NPU instead?",
          isPresented: Binding(
            get: { model.gpuStartPrompt != nil },
            set: { if !$0 { model.gpuStartPrompt = nil } }
          ),
          titleVisibility: .visible
        ) {
          Button("Yes") { model.startPromptOnNPU() }
          Button("No") { model.startPromptOnGPU() }
          if !model.workerPolicy.exclusive {
            Button("Start both GPU and NPU") { model.startPromptOnBoth() }
          }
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

private extension View {
  @ViewBuilder func compactTabTopMargin() -> some View {
    if #available(iOS 17, macOS 14, *) {
      contentMargins(.top, 4, for: .scrollContent)
    } else {
      self
    }
  }
}

#if os(macOS)
// Lists don't report a minimum width for their rows. Reserve the unwrapped
// single-column controls and progress labels, leaving sidebar sizing to macOS.
private struct SingleColumnMinimum: ViewModifier {
  func body(content: Content) -> some View {
    ZStack {
      content
      VStack(spacing: 0) {
        ProcessedHeading(elapsed: "0:00:00")
        HStack {
          Button {} label: { Label("Pause all", systemImage: "pause.fill") }
          Button {} label: { Label("Stop all", systemImage: "stop.fill") }
        }.buttonStyle(.borderedProminent).labelStyle(.titleAndIcon)
      }
      .fixedSize()
      .padding(.horizontal, 16)
      .hidden()
      .accessibilityHidden(true)
    }
  }
}
#endif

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
    .modifier(SingleColumnMinimum())
    .environment(\.defaultMinListRowHeight, 36)
    .listStyle(.inset)
    #endif
    .navigationTitle(n == 0 ? model.workerName : (n == 1 ? model.sourceTitle ?? sections[n].0 : sections[n].0))
    #if os(iOS)
    .navigationBarTitleDisplayMode(.inline)
    #endif
    .compactTabTopMargin()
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
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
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

struct ProminentButtonLabelStyle: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    Label {
      configuration.title
    } icon: {
      configuration.icon.foregroundStyle(.white).symbolRenderingMode(.monochrome)
    }
    .labelStyle(.titleAndIcon)
  }
}

struct AssignSourceButtons: View {
  @EnvironmentObject var model: Model

  private func assign(_ target: Model.Assignment) -> some View {
    let blocked = model.workerPolicy.blocksAssignment(ane: target == .npu)
    return Button {
      model.assignment = target
      model.section = 1
    } label: {
      Label(model.assignmentTitle(target), systemImage: target == .gpu ? "square.3.layers.3d" : "brain")
        .labelStyle(ProminentButtonLabelStyle())
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .frame(maxWidth: .infinity)
    }
    .buttonStyle(.borderedProminent)
    .disabled(blocked || !target.available)
    .blur(radius: blocked ? 2 : 0)
    .accessibilityHint(blocked ? "The other worker is running or has queued jobs." : "")
  }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 10) {
        assign(.gpu)
        assign(.npu)
      }
      VStack(spacing: 10) {
        assign(.gpu)
        assign(.npu)
      }
    }
  }
}

private struct ProgressTime: View {
  let label: LocalizedStringKey
  let value: String

  var body: some View {
    HStack(spacing: 3) {
      Text(label)
      ZStack(alignment: .trailing) {
        // Reserve the same space while the estimate is unknown or hours gain digits.
        Text("888:88:88").hidden().accessibilityHidden(true)
        Text(value)
      }
      .monospacedDigit()
    }
    .font(.caption)
    .foregroundStyle(.secondary)
    .fixedSize()
    .accessibilityElement(children: .combine)
  }
}

private struct ProcessedHeading: View {
  let elapsed: String

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text("Processed")
      Spacer(minLength: 0)
      ProgressTime(label: "Elapsed", value: elapsed)
    }
  }
}

struct Dashboard: View {
  @Environment(\.colorScheme) private var colorScheme
  private var workerNameColor: Color {
    // SuperBattery metric_amber (#FFB300) in dark mode, source button tint in light mode.
    colorScheme == .dark ? Color(red: 1, green: 179.0 / 255, blue: 0) : .accentColor
  }

  @EnvironmentObject var model: Model
  @State private var stopping = false
  var m: Metrics { model.metrics }

  private var batchFolder: String {
    if let primary = model.slots.first { return primary.batchFolder }
    guard let job = model.job, job.state != .completed else { return "" }
    return Model.activeClaim(job) ?? ""
  }

  #if os(iOS)
  private var thermal: (indicator: String, description: String) {
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: return ("🟢", "Nominal")
    case .fair: return ("🟡", "Fair")
    case .serious: return ("🟠", "Serious")
    case .critical: return ("🔴", "Critical")
    @unknown default: return ("—", "Unknown")
    }
  }
  #endif

  private var workerStatus: some View {
    HStack {
      Image(systemName: model.running ? "waveform.path.ecg" : "square.stack.3d.up.fill")
        .font(.title).foregroundStyle(.teal).frame(width: 44)
      Text(model.dashboardStatus).font(.title2.bold())
    }
  }

  private var workerPanel: some View {
    VStack(alignment: .leading, spacing: 10) {
      workerStatus
      Divider()
      if let job = model.job {
        LabeledContent("Location", value: job.location.title)
        LabeledContent("Source", value: job.location.source)
        if let issue = job.issue { Text(issue).foregroundStyle(.red).textSelection(.enabled) }
        Divider()
      }
      controls
      if model.running {
        let pending = model.library.queued.filter { $0.state == .pending }
        if let next = pending.first {
          LabeledContent("Up next (\(pending.count) pending)", value: next.location.source)
        }
      }
      AssignSourceButtons()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func reading(_ title: LocalizedStringKey, _ value: String) -> some View {
    HStack(spacing: 12) {
      Text(title)
      Spacer(minLength: 0)
      Text(value).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
    }
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityElement(children: .combine)
  }

  private var deviceReadings: some View {
    VStack(spacing: 10) {
      reading("Memory", bytes(model.memory))
      Divider()
      #if os(iOS)
      let state = thermal
      reading("Thermals", state.indicator)
        .accessibilityLabel("Thermals")
        .accessibilityValue(state.description)
      #else
      reading("Thermals", model.temperature.map { "\($0) °C" } ?? "—")
      #endif
    }
    .monospacedDigit()
  }

  private var dashboardHeader: some View {
    ViewThatFits(in: .horizontal) {
      HStack(alignment: .center, spacing: 24) {
        workerPanel
        // Measure the full readings before deciding whether both panes fit.
        deviceReadings.fixedSize(horizontal: true, vertical: false)
      }
      VStack(spacing: 16) {
        workerPanel
        Divider()
        deviceReadings
      }
    }
    .padding(.vertical, 6)
  }

  var body: some View {
    List {
      Section {
        dashboardHeader
      }

      ForEach(model.slots) { slot in
        let stats = slot.control.snapshot
        Section((slot.ane ? "NPU" : "GPU") + " · " + stats.modelName) {
          Text(model.library.jobs.first(where: { $0.id == slot.id })?.location.source ?? "")
          Text(stats.deviceName).font(.caption)
          ProgressView(value: stats.frameProgress) {
            VStack(alignment: .leading, spacing: 2) {
              Text(stats.status)
              if !stats.currentFilename.isEmpty {
                Text(stats.currentFilename).font(.caption.monospaced()).lineLimit(1)
              }
            }
          } currentValueLabel: {
            Text("\(Int(stats.frameProgress * 100))%").monospacedDigit()
          }
          LabeledContent("Upscaled", value: String(stats.completed))
          if stats.secondsPerFrame > 0 {
            LabeledContent("Average", value: String(format: "%.2f s/image · %.1f images/h",
              stats.secondsPerFrame, stats.framesPerHour))
          }
          if model.slots.count > 1 {
            HStack {
              Button("Pause \(slot.ane ? "NPU" : "GPU")") { model.stopWorker(slot.id, .pause) }
              if let active = model.library.queued.first(where: { $0.id == slot.id }) {
                JobAction(job: active)
              }
            }.buttonStyle(.bordered).disabled(slot.control.request == .pause || slot.control.request == .stop)
          }
        }
      }
      Section("Progress") {
        let eta = m.secondsPerFrame > 0 && m.remaining > 0
          ? duration(Int(m.secondsPerFrame * Double(m.remaining))) : "—"
        VStack(spacing: 4) {
          ProcessedHeading(elapsed: duration(model.elapsed))
          ProgressView(value: Double(min(m.publishedPNGs, m.sourceTotal)), total: Double(max(m.sourceTotal, 1)))
            .accessibilityLabel("Processed")
          let count = Text("\(m.publishedPNGs) / \(m.sourceTotal)").monospacedDigit()
          let remaining = ProgressTime(label: "ETA", value: eta)
          ViewThatFits(in: .horizontal) {
            HStack {
              count
              Spacer(minLength: 0)
              remaining
            }
            VStack(alignment: .trailing) {
              count.frame(maxWidth: .infinity, alignment: .leading)
              remaining
            }
          }
          .font(.caption).foregroundStyle(.secondary)
        }
        ProgressView(value: Double(m.blobCompleted), total: Double(max(m.blobFrameTotal, m.blobCompleted, 1))) {
          Text(batchFolder.isEmpty ? "This batch" : "This batch: \(batchFolder)")
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        } currentValueLabel: {
          Text("\(m.blobCompleted) / \(m.blobFrameTotal)").monospacedDigit()
        }.tint(.teal)
      }

      Section {
        let avgSeconds = m.secondsPerFrame
        LabeledContent(
          "Average per image",
          value: avgSeconds > 0 ? String(format: "%.2f s", avgSeconds) : "—")
        LabeledContent("Images per hour", value: avgSeconds > 0 ? String(format: "%.1f", m.framesPerHour) : "—")
        LabeledContent("Download", value: bytes(model.down) + "/s")
        LabeledContent("Upload", value: bytes(model.up) + "/s")
      } header: {
        let name = Text(verbatim: model.workerName).foregroundColor(workerNameColor)
        ViewThatFits(in: .horizontal) {
          Text("Performance on \(name)").fixedSize(horizontal: true, vertical: false)
          name.lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        }
        .textCase(nil)
        .accessibilityLabel("Performance on \(model.workerName)")
      }

      Section("Inference Engine") {
        LabeledContent("Backend", value: m.backendName)
        LabeledContent("Device", value: m.deviceName)
        LabeledContent("Model", value: m.modelName)
        LabeledContent("Output", value: m.outputLabel ?? "\(m.scale)×")
        LabeledContent("Tile size", value: m.tileSize == 0 ? "Auto" : "\(m.tileSize)")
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
          Label(model.slots.count > 1 ? "Pause all" : "Pause", systemImage: "pause.fill")
            .labelStyle(ProminentButtonLabelStyle())
            .frame(maxWidth: .infinity)
        }.buttonStyle(.borderedProminent)

        Button(role: .destructive) {
          stopping = true
        } label: {
          HStack(spacing: 6) {
            Image(systemName: "stop.fill").symbolRenderingMode(.monochrome)
              .foregroundStyle(.yellow).accessibilityHidden(true)
            Text(model.slots.count > 1 ? "Stop all" : "Stop").foregroundStyle(.white)
          }
          .frame(maxWidth: .infinity)
        }.buttonStyle(.borderedProminent).tint(.red)
      }
      .disabled(!model.pendingAction.isEmpty)
      .confirmationDialog("Stop processing", isPresented: $stopping) {
        Button("Finish current image") { model.stop(.finishFrame) }
        Button("Finish current batch") { model.stop(.finishBlob) }
        Button("Stop now", role: .destructive) { model.stop(.stop) }
        Button("Cancel", role: .cancel) {}
      }
    } else if let job = model.job {
      HStack {
        if job.state != .completed {
          Button {
            model.requestStart(job.id)
          } label: {
            Label(
              job.state == .pending ? "Start" : job.state == .failed ? "Retry" : "Resume",
              systemImage: "play.fill"
            )
              .labelStyle(ProminentButtonLabelStyle())
              .frame(maxWidth: .infinity)
          }.buttonStyle(.borderedProminent)
            .disabled(!model.canStart(job))
        }
        JobAction(job: job)
      }
    } else if model.library.continueDismissed != true, let last = model.library.lastClaim {
      VStack(spacing: 8) {
        Button {
          model.continueLastClaim()
        } label: {
          Label("Continue · \(Worker.claimLabel(last.workName))", systemImage: "arrow.counterclockwise.circle.fill")
            .labelStyle(ProminentButtonLabelStyle())
            .frame(maxWidth: .infinity)
        }.buttonStyle(.borderedProminent)
        Text(last.location.source).font(.caption).foregroundStyle(.secondary)
        Button("Dismiss suggestion") { model.dismissContinue() }
      }
    }
  }
}
