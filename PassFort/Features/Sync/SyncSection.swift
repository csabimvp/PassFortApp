import AppKit
import PassFortVault
import SwiftUI

/// Settings ▸ Backup & Sync, the sync half (`m5-sync.md` A.11): turn sync on for the open vault, or
/// its status, server, devices and turning it off. Sync belongs to a vault, not to the Mac: each
/// vault carries its own settings in its file.
struct SyncSection: View {
  @Environment(AppModel.self) private var model
  @Environment(VaultLocationModel.self) private var location
  @State private var showingDevices = false
  @State private var endpointText = SyncEndpoint.lastUsed?.absoluteString ?? ""
  @State private var enrollSecret = ""
  @State private var working = false
  @State private var error: String?
  @State private var confirmingOff = false
  @State private var invite: SyncInvite?
  /// The problem that paused sync, reopened from the status row's Details….
  @State private var problem: PresentedProblem?

  private var title: String { "Sync — \(location.displayName)" }

  var body: some View {
    Group {
      if model.state == .unlocked, model.syncAvailable, let sync = model.sync, let state = sync.state
      {
        enabled(sync, state)
      } else {
        Section(title) {
          if model.state != .unlocked {
            LockedRow()
          } else if !model.syncAvailable {
            Text("No device identity.").foregroundStyle(Palette.warning)
          } else if let sync = model.sync {
            disabled(sync)
          }
        }
      }
    }
    .sheet(item: $invite) { invite in
      AddDeviceSheet(invite: invite)
    }
    .sheet(item: $problem) { presented in
      SyncProblemSheet(problem: presented.problem) {
        Task { await model.sync?.syncNow() }
      }
    }
  }

  // MARK: - Off

  @ViewBuilder
  private func disabled(_ sync: SyncController) -> some View {
    TextField("Server", text: $endpointText, prompt: Text("https://your-server/api/v1"))
    SecureField("Enrollment secret", text: $enrollSecret)
    failure
    HStack {
      if working { ProgressView().controlSize(.small) }
      Spacer()
      Button("Turn On") { Task { await enable(sync) } }
        .disabled(working || SyncEndpoint.parse(endpointText) == nil || enrollSecret.isEmpty)
    }
  }

  // MARK: - On

  @ViewBuilder
  private func enabled(_ sync: SyncController, _ state: VaultRepository.SyncState) -> some View {
    let display = SyncStatusDisplay(sync.status, paused: sync.isPaused)
    Section(title) {
      LabeledContent("Status") {
        HStack {
          Image(systemName: display.symbol).foregroundStyle(display.tint)
          TimelineView(.periodic(from: .now, by: 30)) { context in
            Text(sync.isPaused ? "Paused" : display.title(now: context.date))
          }
          .help(display.detail ?? "")
          if state.dirtyCount > 0 {
            Text("· \(state.dirtyCount) to upload").foregroundStyle(.secondary)
          }
          if case .problem(let problem) = sync.status, sync.isPaused {
            Button("Details…") { self.problem = PresentedProblem(problem: problem) }
          }
          Button("Sync Now") { Task { await sync.syncNow() } }
            .disabled(display.isSyncing)
        }
      }
      LabeledContent("Server") {
        Text(state.endpoint.absoluteString)
          .lineLimit(1).truncationMode(.middle)
          .textSelection(.enabled)
          .help(state.endpoint.absoluteString)
      }
      LabeledContent("Devices") {
        HStack {
          if !sync.devices.isEmpty { Text("\(sync.devices.count)") }
          Button("Show…") { showingDevices = true }
          Button("Add…") {
            invite = SyncInvite(endpoint: state.endpoint, vaultID: state.vaultID)
          }
        }
      }
      failure
      HStack {
        if working { ProgressView().controlSize(.small) }
        Spacer()
        Button("Turn Off Sync…", role: .destructive) { confirmingOff = true }
          .disabled(working)
      }
    }
    .task { try? await sync.refreshDevices() }
    .sheet(isPresented: $showingDevices) { DevicesSheet(sync: sync) }
    .confirmationDialog(
      "Turn off sync?", isPresented: $confirmingOff, titleVisibility: .visible
    ) {
      Button("Turn Off") { Task { await disable(sync, delete: false) } }
      Button("Turn Off and Delete Server Copy", role: .destructive) {
        Task { await disable(sync, delete: true) }
      }
    } message: {
      Text("Deleting the server copy stops every device syncing.")
    }
  }

  @ViewBuilder
  private var failure: some View {
    if let error {
      Label(error, systemImage: "xmark.octagon")
        .font(.callout).foregroundStyle(Palette.danger)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  // MARK: - Actions

  private func enable(_ sync: SyncController) async {
    guard let endpoint = SyncEndpoint.parse(endpointText) else { return }
    working = true
    error = nil
    defer { working = false }
    do {
      try await sync.enable(endpoint: endpoint, enrollSecret: enrollSecret)
      SyncEndpoint.lastUsed = endpoint
      enrollSecret = ""
    } catch let failure as SyncError {
      error = failure.message
    } catch {
      self.error = String(describing: error)
    }
  }

  private func disable(_ sync: SyncController, delete: Bool) async {
    working = true
    error = nil
    defer { working = false }
    do {
      try await sync.disable(deleteServerCopy: delete)
    } catch let failure as SyncError {
      error = "Sync is still on. " + failure.message
    } catch {
      self.error = String(describing: error)
    }
  }
}
