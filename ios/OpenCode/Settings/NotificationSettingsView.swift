import ComposableArchitecture
import SwiftUI

/// Settings → Notifications: whether the connected server notifies this device
/// and about what, plus In-App Notices.
struct NotificationSettingsView: View {
  let store: StoreOf<HomeFeature>
  @Shared(.inAppNoticeMode) private var noticeMode: InAppNoticeMode

  var body: some View {
    let status = store.notificationState
    let blocked = status.notificationPermission == .disabled
    let unsupported = status.isOffered == false
    let isOn = status.isOn

    List {
      Section {
        Toggle(
          "Notifications",
          isOn: Binding(
            get: { isOn },
            set: { store.send(.notificationsToggled($0)) }
          )
        )
        .disabled(unsupported || blocked || status.isChanging)
        .accessibilityIdentifier("settings-notifications-toggle")

        if isOn {
          SettingsMenuRow(
            "Notify About",
            value: status.setting.level.title,
            selection: Binding(
              get: { status.setting.level },
              set: { store.send(.notificationLevelPicked($0)) }
            )
          ) {
            ForEach(PushLevel.allCases) { level in
              Text(level.title).tag(level)
            }
          }
          .disabled(status.isChanging)
          .accessibilityIdentifier("settings-notifications-level")
        }

        if blocked && !unsupported {
          Button("Open iOS Settings") {
            store.send(.openNotificationSettingsTapped)
          }
        }

        if let error = status.error {
          Text(error).font(.footnote).foregroundStyle(.red)
        }
      } header: {
        Text(store.server.friendlyName)
      } footer: {
        if unsupported {
          Text("This server doesn’t support notifications. Update OpenCode on your computer.")
        } else if blocked {
          Text("Notifications are turned off for OpenCode in iOS Settings.")
        } else if !isOn {
          Text("Get a notification when a session finishes, asks a question or needs permission.")
        }
      }

      Section {
        SettingsMenuRow(
          "In-App Notices",
          value: noticeMode.title,
          selection: Binding(
            get: { noticeMode },
            set: { store.send(.settings(.inAppNoticeModeChanged($0))) }
          )
        ) {
          ForEach(InAppNoticeMode.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .accessibilityIdentifier("experimental-in-app-notices")
      } footer: {
        Text("Names sessions needing your input or finishing at the drawer button.")
      }
    }
    .navigationTitle("Notifications")
    .screenName("Settings › Notifications")
    .navigationBarTitleDisplayMode(.inline)
    .task {
      store.send(.notificationSettingsRequested)
      store.send(.notificationOfferRequested)
    }
  }
}
