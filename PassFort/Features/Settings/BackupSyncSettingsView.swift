import SwiftUI

/// Settings ▸ Backup & Sync: one screen, two different things. Sync carries every change, deletions
/// included, to the other devices; backups are the way back.
struct BackupSyncSettingsView: View {
  var body: some View {
    Form {
      BackupSection()
      SyncSection()
    }
    .settingsTab()
  }
}
