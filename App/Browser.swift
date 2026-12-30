import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
private struct PickerController: UIViewControllerRepresentable {
  let receive: (URL) -> Void
  class Delegate: NSObject, UIDocumentPickerDelegate {
    let receive: (URL) -> Void
    init(_ receive: @escaping (URL) -> Void) { self.receive = receive }
    func documentPicker(
      _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
    ) {
      if let first = urls.first { receive(first) }
    }
  }
  func makeCoordinator() -> Delegate { Delegate(receive) }
  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    let c = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
    c.delegate = context.coordinator
    return c
  }
  func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
}
#endif

struct Locations: View {
  @EnvironmentObject var model: Model
  @State private var picking = false
  @State private var editing: Server?
  @State private var place: Location?

  var body: some View {
    List {
      if model.assignment == nil, model.library.continueDismissed != true, let last = model.library.lastClaim {
        Section("Continue where you left off") {
          Button {
            model.continueLastClaim()
          } label: {
            VStack(alignment: .leading, spacing: 4) {
              Label("Resume · \(Worker.claimLabel(last.workName))", systemImage: "arrow.counterclockwise.circle.fill")
                .font(.headline)
              Text(last.location.source).font(.subheadline).foregroundStyle(.secondary)
            }
          }.disabled(model.running)
          Button {
            place = last.location
          } label: {
            Label("Open folder", systemImage: "folder")
          }
          Button("Dismiss suggestion") { model.dismissContinue() }
        }
      }

      Section {
        ForEach(model.library.servers) { server in
          Button {
            place = Location(label: server.name, server: server, path: server.path)
          } label: {
            Label(server.name, systemImage: "externaldrive.connected.to.line.below")
          }.swipeActions {
            Button("Edit") { editing = server }
            Button("Forget", role: .destructive) {
              if model.library.jobs.contains(where: {
                $0.location.server?.id == server.id && $0.state != .completed
              }) {
                model.problem = "This connection is used by an unfinished job."
                return
              }
              model.library.servers.removeAll { $0.id == server.id }
              model.library.recent.removeAll { $0.server?.id == server.id }
              Vault.remove(server.id)
              UserDefaults.standard.removeObject(forKey: server.identityKey)
              model.save()
            }
          }.contextMenu { Button("Edit connection") { editing = server } }
        }
        Button {
          editing = Server()
        } label: {
          Label("Add SMB server", systemImage: "plus.circle")
        }
      } header: {
        Text("Distributed processing")
      } footer: {
        Text(
          "Claims one batch at a time and publishes upscaled PNGs to the sibling '<folder> upscayl' directory."
        )
      }

      Section {
        Button {
          picking = true
        } label: {
          Label("Browse Files", systemImage: "folder")
        }
      } header: {
        Text("Local Files")
      } footer: {
        #if os(macOS)
        Text("Choose your input folder, then click Queue this folder. Output goes alongside it in '<folder> upscayl'.")
        #else
        Text(
          "Choose a parent folder in On My Device, iCloud Drive, or USB, then browse into your input folder so '<folder> upscayl' can be created alongside it."
        )
        #endif
      }

      if !model.library.recent.isEmpty {
        Section("Recent folders") {
          ForEach(model.library.recent) { item in
            Button {
              place = item
            } label: {
              VStack(alignment: .leading) {
                Text(item.source)
                Text(item.title).foregroundStyle(.secondary).font(.caption)
              }
            }
          }
        }
      }
    }
#if os(iOS)
    .sheet(isPresented: $picking) {
      PickerController { url in
        picking = false
        do { place = try Location.picked(url) } catch { model.problem = error.localizedDescription }
      }
    }
    .sheet(item: $editing) { server in Connection(server: server) }
#else
    .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
      do { place = try Location.picked(result.get()) } catch CocoaError.userCancelled { return } catch { model.problem = error.localizedDescription }
    }
    .sheet(item: $editing) { server in
      Connection(server: server)
        .frame(minWidth: 500, idealWidth: 540, minHeight: 400, idealHeight: 540)
    }

#endif
    .navigationDestination(
      isPresented: Binding(get: { place != nil }, set: { if !$0 { place = nil } })
    ) {
      if let place { Browser(location: place).id(place.id) }
    }
  }
}

struct Connection: View {
  @EnvironmentObject var model: Model
  @Environment(\.dismiss) var dismiss
  @State var server: Server
  @State private var auth = Credentials()
  @State private var shares = [String]()
  @State private var status = ""
  @State private var busy = false
  @State private var confirmChange = false
  @State private var startFresh = false
  @State private var change = Server.Change.keep
  @State private var cancelled = false

  private var original: Server? { model.library.servers.first { $0.id == server.id } }
  private var addressChanged: Bool {
    guard let original else { return false }
    return original.host != server.host || original.port != server.port
  }


  var body: some View {
    NavigationStack {
      Form {
        Section("Server") {
          TextField("Connection name", text: $server.name)
          TextField("Hostname or IP address", text: $server.host)
          HStack {
            Text("Port")
            TextField("445", value: $server.port, format: .number.grouping(.never))
#if os(iOS)
              .keyboardType(.numberPad)
#endif
              .multilineTextAlignment(.trailing)
          }
          TextField("Share", text: $server.share)
          TextField("Starting directory (optional)", text: $server.path)
        }.disabled(startFresh)
        Section("Authentication") {
          if startFresh {
            Text("Enter credentials for the new destination or choose Guest. Save & Clear removes the old connection’s local records. Cancel keeps everything unchanged.")
          }
          Toggle("Guest", isOn: $server.guest)
          if !server.guest {
            TextField("Username", text: $auth.user).textContentType(.username)
            SecureField("Password", text: $auth.password).textContentType(.password)
            TextField("Domain (optional)", text: $auth.domain)
            Toggle("Require signing", isOn: $server.sign)
          }
          Toggle("Require SMB3 encryption", isOn: $server.encrypt)
        }
        Section {
          Button("List shares") { test(true) }
          ForEach(shares, id: \.self) { name in Button(name) { server.share = name }.disabled(startFresh) }
          Button("Test connection") { test(false) }
          if busy { ProgressView() }
          if !status.isEmpty { Text(status) }
        }.disabled(busy)
      }
      .disabled(busy)
      .interactiveDismissDisabled(busy)
      #if os(macOS)
      // The default Mac form clips overflowing rows when share discovery expands the sheet.
      .formStyle(.grouped)
      .scrollIndicators(.visible)
      #endif
      .autocorrectionDisabled()
#if os(iOS)
      .textInputAutocapitalization(.never)
#endif
      .navigationTitle("SMB connection")
#if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
#endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { cancelled = true; dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button(startFresh ? "Save & Clear" : "Save") { save() }.disabled(
              busy || (startFresh && !server.guest && auth.user.isEmpty) ||
            server.host.isEmpty || server.share.isEmpty || server.name.isEmpty
              || !(1...65535).contains(server.port))
        }
      }
      .onAppear { if !startFresh, let saved = try? Vault.read(server.id) { auth = saved } }
      .alert("Clear saved connection data?", isPresented: $confirmChange) {
        Button("Start Fresh", role: .destructive) {
          if change != .share && !server.guest {
            startFresh = true
            auth = Credentials()
            shares = []
            status = ""
          } else {
            commit(reset: true)
          }
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text(warning)
      }
    }
  }

  private var warning: String {
    let reason: String
    switch change {
    case .share: reason = "The share changed. Your login will be kept."
    case .machine: reason = "This is a different SMB server. The old login will be removed."
    case .unknown: reason = "The original server ID is unavailable. Starting fresh removes the old login."
    case .keep: return ""
    }
    return reason + " This removes this connection’s jobs (including cleared jobs), recent folders and local recovery data. Unfinished work may need manual recovery. Server files stay untouched."
  }

  private func checkDestination(_ action: @escaping (Server.Change) -> Void) {
    let candidate = server
    let old = original
    busy = true
    status = "Checking SMB server…"
    Task {
      let (previous, current) = await Task.detached {
        let current = candidate.probeGUID()
        let sameAddress = old?.host == candidate.host && old?.port == candidate.port
        let previous = old?.knownGUID ?? (sameAddress || current == nil ? current : old?.probeGUID())
        return (previous, current)
      }.value
      busy = false
      status = ""
      guard !cancelled else { return }
      if let old, current == nil, addressChanged || old.share != server.share {
        status = "Couldn’t verify the SMB server. Check the address and port, then try again. Nothing was cleared."
        return
      }
      server.serverGUID = current ?? old?.knownGUID
      action(old.map { server.change(from: $0, previousID: previous) } ?? .keep)
    }
  }

  func test(_ enumerate: Bool) {
    if (addressChanged || original?.knownGUID != nil) && !server.guest && !startFresh {
      checkDestination { result in
        guard result == .keep || result == .share else {
          status = "The saved login belongs to another or unverified server. Save the new destination before testing with new credentials."
          return
        }
        runTest(enumerate)
      }
    } else {
      runTest(enumerate)
    }
  }

  private func runTest(_ enumerate: Bool) {
    busy = true
    status = ""
    var c = server
    if startFresh || original == nil || (addressChanged && server.guest) { c.id = UUID() }
    c.path = c.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let network = Network(
      c, auth,
      timeoutSeconds: Int32(model.library.options.networkTimeoutSeconds),
      maxRetryAttempts: 1)
    Task {
      defer { busy = false }
      do {
        if enumerate {
          shares = try await Task.detached { try network.shares() }.value
          status = "\(shares.count) shares"
        } else {
          let n = try await Task.detached { try network.list("").count }.value
          status = "Connected · \(n) items"
        }
      } catch {
        status = error.localizedDescription
        model.event("SMB — " + status)
      }
    }
  }

  func save() {
    do {
      server.path = try checked(
        server.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")), smb: true)
    } catch { status = error.localizedDescription; return }
    if startFresh {
      commit(reset: true)
      return
    }
    checkDestination { result in
      change = result
      let hasRecords = model.library.jobs.contains { $0.location.server?.id == server.id }
        || model.library.recent.contains { $0.server?.id == server.id }
        || model.library.lastClaim?.location.server?.id == server.id
      let losesLogin = result != .share && original?.guest == false
        && (try? Vault.read(server.id)) != nil
      if result != .keep && (hasRecords || losesLogin) {
        confirmChange = true
      } else {
        commit(reset: result != .keep)
      }
    }
  }

  private func commit(reset: Bool) {
    do {
      let oldKey = original?.identityKey
      try model.saveConnection(server, credentials: server.guest ? Credentials() : auth, reset: reset)
      if let oldKey, reset || server.serverGUID != nil { UserDefaults.standard.removeObject(forKey: oldKey) }
      dismiss()
    } catch { status = error.localizedDescription }
  }
}

struct Browser: View {
  @EnvironmentObject var model: Model
  @State var location: Location
  @State private var entries = [Entry]()
  @State private var looseImageCount = 0
  @State private var loading = true
  @State private var issue = ""
  @State private var create = false
  @State private var name = ""
  @State private var recovery = ""
  @State private var choosingFolders = false
  @State private var folders = [Location]()
  @State private var browserSession: Network?

  private func queueCandidates(_ entries: [Entry]) -> [Location] {
    entries.compactMap { entry in
      guard entry.kind == .directory, !Worker.isWorkDirectory(entry.name),
        !entry.name.hasPrefix(".aus-"), !entry.name.hasPrefix("blob_"), entry.name != "done",
        !entry.name.hasSuffix(" upscayl")
      else { return nil }
      var child = location
      child.id = UUID()
      child.path = join(location.path, entry.name)
      return child
    }
  }

  var body: some View {
    List {
      Section {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack {
            Button(location.server?.share ?? location.label) { location.path = "" }
            let parts = location.path.split(separator: "/")
            ForEach(parts.indices, id: \.self) { i in
              Image(systemName: "chevron.right").font(.caption)
              Button(String(parts[i])) { location.path = parts[...i].joined(separator: "/") }
            }
          }.buttonStyle(.borderless)
        }
        if loading {
          ProgressView()
        } else if !issue.isEmpty {
          Text(issue).foregroundStyle(.red)
        } else {
          if !folders.isEmpty {
            Button { choosingFolders = true } label: {
              Label("Select folders to queue", systemImage: "folder.badge.plus")
            }
          }
          LabeledContent("Loose images", value: String(looseImageCount))
          if location.hasParentForSiblingOutput {
            Button {
              model.enqueue(location)
            } label: {
              Label(model.sourceTitle ?? "Queue this folder", systemImage: "plus.circle.fill")
                .labelStyle(ProminentButtonLabelStyle())
            }.buttonStyle(.borderedProminent)
          } else {
            Text(
              "Navigate into a subfolder to queue it so the sibling '<folder> upscayl' output directory can be created."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        }
      }

      Section("Contents") {
        ForEach(entries) { entry in
          if entry.kind == .directory {
            if Worker.isWorkDirectory(entry.name) {
              if location.server != nil && location.hasParentForSiblingOutput {
                Button {
                  recovery = entry.name
                } label: {
                  VStack(alignment: .leading, spacing: 4) {
                    Label(Worker.claimLabel(entry.name), systemImage: "arrow.counterclockwise.circle")
                      .fixedSize(horizontal: false, vertical: true)
                    if model.library.lastClaim?.workName == entry.name
                      && model.library.lastClaim?.location.source == location.source
                    {
                      Text("Last active claim").font(.caption).foregroundStyle(.teal)
                    }
                  }
                }
              } else {
                Label(entry.name, systemImage: "folder")
              }
            } else {
              Button {
                location.path = join(location.path, entry.name)
              } label: {
                Label(entry.name, systemImage: "folder")
              }
            }
          } else {
            LabeledContent(entry.name, value: bytes(entry.size)).font(.subheadline)
          }
        }
      }
    }
    .navigationTitle(location.title)
    .sheet(isPresented: $choosingFolders) {
      FolderSelection(folders: folders)
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 360)
        #endif
    }
    .toolbar {
      Button {
        create = true
      } label: {
        Label("New folder", systemImage: "folder.badge.plus")
      }.disabled(loading)
      Button {
        Task { await refresh() }
      } label: {
        Label("Refresh", systemImage: "arrow.clockwise")
      }
    }
    .alert("New folder", isPresented: $create) {
      TextField("Folder name", text: $name)
      Button("Create") {
        let folder = name.trimmingCharacters(in: .whitespacesAndNewlines)
        name = ""
        guard !folder.isEmpty else { return }
        Task {
          do {
            let (store, currentPath) = try location.open(
              timeoutSeconds: Int32(model.library.options.networkTimeoutSeconds),
              maxRetries: model.library.options.maxRetries)
            try await Task.detached {
              try store.mkdir(join(currentPath, folder))
            }.value
            await refresh()
          } catch {
            issue = error.localizedDescription
          }
        }
      }
      Button("Cancel", role: .cancel) { name = "" }
    }
    .confirmationDialog(
      "Take over this batch?\n\(Worker.claimLabel(recovery))",
      isPresented: Binding(get: { !recovery.isEmpty }, set: { if !$0 { recovery = "" } }),
      titleVisibility: .visible
    ) {
      Button("Adopt and resume", role: .destructive) {
        let chosen = recovery
        recovery = ""
        model.enqueue(location, adoption: chosen)
      }
      Button("Cancel", role: .cancel) { recovery = "" }
    } message: {
      Text(
        "Only take over a batch after verifying its worker has completely stopped."
      )
    }
    .task(id: location.path) {
      await refresh()
    }
  }

  private func refresh() async {
    loading = true
    issue = ""
    let loc = location
    let timeout = Int32(model.library.options.networkTimeoutSeconds)
    let session = browserSession
    do {
      let result = try await Task.detached { () -> ([Entry], Int, Network?) in
        let store: Storage
        let currentPath: String
        if let session {
          store = session
          currentPath = try checked(loc.path, smb: true)
        } else {
          (store, currentPath) = try loc.open(timeoutSeconds: timeout, maxRetries: 1)
        }
        let list = try store.list(currentPath).sorted {
          if $0.kind != $1.kind { return $0.kind == .directory }
          return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        let loose = list.filter(\.isSupportedImage).count
        return (list, loose, store as? Network)
      }.value
      guard !Task.isCancelled, location.path == loc.path else { return }
      browserSession = result.2
      entries = result.0
      folders = queueCandidates(entries)
      looseImageCount = result.1
    } catch {
      guard !Task.isCancelled, location.path == loc.path else { return }
      browserSession = nil
      entries = []
      folders = []
      issue = error.localizedDescription
    }
    loading = false
  }
}

private struct FolderSelection: View {
  @EnvironmentObject private var model: Model
  @Environment(\.dismiss) private var dismiss
  let folders: [Location]
  @State private var selection = Set<String>()

  var body: some View {
    let available = folders.filter { !model.hasUnfinishedJob($0) }
    let chosen = available.filter { selection.contains($0.path) }
    NavigationStack {
      List {
        Section {
          Button(chosen.count == available.count ? "Deselect all" : "Select all") {
            selection = chosen.count == available.count ? [] : Set(available.map(\.path))
          }.disabled(available.isEmpty)
          ForEach(folders, id: \.path) { folder in
            let queued = model.hasUnfinishedJob(folder)
            Button {
              if !selection.insert(folder.path).inserted { selection.remove(folder.path) }
            } label: {
              HStack {
                Image(systemName: selection.contains(folder.path) ? "checkmark.circle.fill" : "circle")
                Text((folder.path as NSString).lastPathComponent).foregroundStyle(.primary)
                Spacer()
                if queued { Text("Already queued").font(.caption) }
              }
            }
            .disabled(queued)
            .accessibilityAddTraits(selection.contains(folder.path) ? .isSelected : [])
          }
        } footer: {
          Text("Each worker runs its folders in queue order. You can reorder pending folders in Queue.")
        }
      }
      #if os(macOS)
      .environment(\.defaultMinListRowHeight, 36)
      .listStyle(.inset)
      #endif
      .navigationTitle(model.sourceTitle ?? "Select folders")
#if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
#endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Queue (\(chosen.count))") {
            dismiss()
            model.enqueueFolders(chosen)
          }.disabled(chosen.isEmpty)
        }
      }
    }
  }
}
