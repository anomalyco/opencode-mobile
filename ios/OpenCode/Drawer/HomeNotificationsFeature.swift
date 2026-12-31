import ComposableArchitecture
import Foundation

/// This device's notifications from one server, as Settings › Notifications
/// shows and changes them.
@Reducer
struct HomeNotificationsFeature {
  @ObservableState
  struct Status: Equatable {
    /// Nil until read, and while this build offers no notifications.
    var notificationPermission: NotificationPermission?
    var setting = PushSetting()
    /// Whether the server supports built-in push; nil until it answers.
    var isOffered: Bool?
    var isChanging = false
    var error: String?

    var isOn: Bool {
      setting.isOn && notificationPermission == .enabled && isOffered != false
    }
  }

  @ObservableState
  struct State: Equatable {
    var server: OpenCodeServer
    var status = Status()
  }

  enum Action: Equatable {
    case notificationSettingsRequested
    case notificationsLoaded(NotificationPermission, PushSetting)
    case notificationOfferRequested
    case notificationOfferLoaded(Bool?)
    case notificationsToggled(Bool)
    case notificationLevelPicked(PushLevel)
    case notificationsChanged(NotificationPermission, PushSetting, String?)
    case openNotificationSettingsTapped
    case notificationSettingsOpened(Bool)
  }

  @Dependency(\.notificationPermission) var notificationPermission
  @Dependency(\.sessionNotifications) var sessionNotifications

  private nonisolated enum CancelID { case offer }

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .notificationSettingsRequested:
        guard sessionNotifications.isAvailable else { return .none }
        let serverKey = state.server.persistenceID
        let notificationPermission = notificationPermission
        let sessionNotifications = sessionNotifications
        return .run { send in
          let permission = await notificationPermission.status()
          let setting = await sessionNotifications.setting(serverKey)
          await send(.notificationsLoaded(permission, setting))
        }

      case let .notificationsLoaded(permission, setting):
        state.status.notificationPermission = permission
        // The permission prompt brings the app back while a change is still in flight.
        if !state.status.isChanging {
          state.status.setting = setting
        }
        return .none

      case .notificationOfferRequested:
        let server = state.server
        let sessionNotifications = sessionNotifications
        return .run { send in
          await send(.notificationOfferLoaded(await sessionNotifications.isOffered(server)))
        }
        .cancellable(id: CancelID.offer, cancelInFlight: true)

      case let .notificationOfferLoaded(isOffered):
        state.status.isOffered = isOffered
        return .none

      case let .notificationsToggled(isOn):
        var wanted = state.status.setting
        wanted.isOn = isOn
        return change(into: &state, to: wanted)

      case let .notificationLevelPicked(level):
        var wanted = state.status.setting
        wanted.level = level
        return change(into: &state, to: wanted)

      case let .notificationsChanged(permission, setting, error):
        state.status.notificationPermission = permission
        state.status.setting = setting
        state.status.isChanging = false
        state.status.error = error
        return .none

      case .openNotificationSettingsTapped:
        state.status.error = nil
        let notificationPermission = notificationPermission
        return .run { send in
          await send(.notificationSettingsOpened(await notificationPermission.openSettings()))
        }

      case let .notificationSettingsOpened(opened):
        if !opened {
          state.status.error = "Couldn’t open Settings. Open iOS Settings and choose Notifications → OpenCode."
        }
        return .none
      }
    }
  }

  private func change(into state: inout State, to wanted: PushSetting) -> Effect<Action> {
    guard !state.status.isChanging else { return .none }
    let previous = state.status.setting
    let server = state.server
    state.status.setting = wanted
    state.status.isChanging = true
    state.status.error = nil
    let notificationPermission = notificationPermission
    let sessionNotifications = sessionNotifications
    return .run { send in
      var permission = await notificationPermission.status()
      if wanted.isOn, permission == .notDetermined {
        permission = await notificationPermission.request()
      }
      if wanted.isOn, permission != .enabled {
        await send(.notificationsChanged(permission, previous, nil))
        return
      }
      if await sessionNotifications.setSetting(server, wanted) {
        await send(.notificationsChanged(permission, wanted, nil))
      } else {
        await send(.notificationsChanged(permission, previous, "Couldn’t change notifications. Try again."))
      }
    }
  }
}

// Keep Home's public actions stable for AppFeature, views, and existing tests.
extension HomeFeature.Action.AllCasePaths {
  var notifications: AnyCasePath<HomeFeature.Action, HomeNotificationsFeature.Action> {
    AnyCasePath(
      embed: { action in
        switch action {
        case .notificationSettingsRequested: .notificationSettingsRequested
        case let .notificationsLoaded(permission, setting): .notificationsLoaded(permission, setting)
        case .notificationOfferRequested: .notificationOfferRequested
        case let .notificationOfferLoaded(value): .notificationOfferLoaded(value)
        case let .notificationsToggled(value): .notificationsToggled(value)
        case let .notificationLevelPicked(value): .notificationLevelPicked(value)
        case let .notificationsChanged(permission, setting, error): .notificationsChanged(permission, setting, error)
        case .openNotificationSettingsTapped: .openNotificationSettingsTapped
        case let .notificationSettingsOpened(value): .notificationSettingsOpened(value)
        }
      },
      extract: { action in
        switch action {
        case .notificationSettingsRequested: .notificationSettingsRequested
        case let .notificationsLoaded(permission, setting): .notificationsLoaded(permission, setting)
        case .notificationOfferRequested: .notificationOfferRequested
        case let .notificationOfferLoaded(value): .notificationOfferLoaded(value)
        case let .notificationsToggled(value): .notificationsToggled(value)
        case let .notificationLevelPicked(value): .notificationLevelPicked(value)
        case let .notificationsChanged(permission, setting, error): .notificationsChanged(permission, setting, error)
        case .openNotificationSettingsTapped: .openNotificationSettingsTapped
        case let .notificationSettingsOpened(value): .notificationSettingsOpened(value)
        default: nil
        }
      }
    )
  }
}
