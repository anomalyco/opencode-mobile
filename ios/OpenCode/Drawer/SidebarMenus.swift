import ComposableArchitecture
import SwiftUI
import UIKit

/// Native `UIMenu` builders for Hide, section-header context menus, and custom
/// section assignment.
@MainActor
enum SidebarMenus {
  static func hideMenu(
    title: String = "Hide",
    image: UIImage? = UIImage(systemName: "eye.slash"),
    verb: Bool = false,
    onPick: @escaping (SidebarHideChoice) -> Void
  ) -> UIMenu {
    func item(_ choice: SidebarHideChoice) -> UIAction {
      UIAction(
        title: verb ? choice.verbTitle : choice.title,
        image: UIImage(systemName: choice.systemImage)
      ) { _ in onPick(choice) }
    }
    let timed = UIMenu(options: .displayInline, children: SidebarHideChoice.timed.map(item))
    let untimed = UIMenu(options: .displayInline, children: SidebarHideChoice.untimed.map(item))
    return UIMenu(title: title, image: image, children: [timed, untimed])
  }

  static func sectionMenu(
    sections: [SidebarSection],
    currentSectionID: String?,
    onAssign: @escaping (String?) -> Void,
    onNewSection: @escaping () -> Void
  ) -> UIMenu {
    var items: [UIMenuElement] = sections.map { section in
      UIAction(
        title: section.name,
        image: UIImage(systemName: "folder"),
        state: section.id == currentSectionID ? .on : .off
      ) { _ in
        onAssign(section.id == currentSectionID ? nil : section.id)
      }
    }
    if currentSectionID != nil {
      items.append(UIAction(title: "Remove from Section", image: UIImage(systemName: "folder.badge.minus")) { _ in
        onAssign(nil)
      })
    }
    let create = UIAction(title: "New Section…", image: UIImage(systemName: "folder.badge.plus")) { _ in
      onNewSection()
    }
    let children: [UIMenuElement] = items.isEmpty
      ? [create]
      : [UIMenu(options: .displayInline, children: items), create]
    return UIMenu(title: "Move to Section", image: UIImage(systemName: "folder"), children: children)
  }

  static func headerMenu(
    header: DrawerListHeader,
    store: StoreOf<HomeFeature>
  ) -> UIMenu? {
    var items: [UIMenuElement] = []
    if header.isCollapsible {
      items.append(UIAction(
        title: header.isCollapsed ? "Expand" : "Collapse",
        image: UIImage(systemName: header.isCollapsed ? "chevron.down" : "chevron.right")
      ) { _ in
        store.send(.sidebar(.toggleSectionCollapsed(header.id)))
      })
    }
    if !header.unreadSessionIDs.isEmpty, header.role == .statusNeedsYou {
      let ids = header.unreadSessionIDs
      let serverID = store.server.persistenceID
      items.append(UIAction(title: "Mark All as Read", image: UIImage(systemName: "envelope.open")) { _ in
        store.send(.sidebar(.markAllRead(serverID: serverID, sessionIDs: ids)))
      })
    }
    switch header.role {
    case .main, .statusIdle, .project:
      if !header.hideableSessionIDs.isEmpty {
        let ids = header.hideableSessionIDs
        let serverID = store.server.persistenceID
        let sectionID = header.id
        items.append(hideMenu(title: "Hide All", image: UIImage(systemName: "eye.slash")) { choice in
          store.send(.sidebar(.hideAll(serverID: serverID, sectionID: sectionID, sessionIDs: ids, choice: choice)))
        })
      }
    case let .userSection(sectionID):
      items.append(UIAction(title: "Rename Section…", image: UIImage(systemName: "pencil")) { _ in
        store.send(.sidebar(.promptRenameSection(sectionID: sectionID)))
      })
      items.append(UIAction(
        title: "Remove Section",
        image: UIImage(systemName: "trash"),
        attributes: .destructive
      ) { _ in
        store.send(.sidebar(.deleteSection(sectionID)))
      })
    default:
      break
    }
    return items.isEmpty ? nil : UIMenu(children: items)
  }
}

/// Touch-friendly List options sheet matching OpenCode Desktop's `List options`
/// controls (Sort, Group by, Show, Actions, and custom sections) without
/// three-level nested hover menus.
struct SidebarListOptionsSheet: View {
  let store: StoreOf<HomeFeature>
  let serverCount: Int

  var body: some View {
    let prefs = store.sidebarPreferences
    let groupChoices = SidebarGroupBy.choices(for: prefs.sort)
    NavigationStack {
      Form {
        Section {
          ForEach(SidebarSort.allCases, id: \.self) { sort in
            choiceRow(sort.title, selected: prefs.sort == sort) {
              store.send(.sidebar(.setSort(sort)))
            }
          }
        } header: {
          Text("Sort").textCase(nil)
        }

        Section {
          ForEach(groupChoices, id: \.self) { group in
            choiceRow(group.title, selected: prefs.effectiveGroupBy == group) {
              store.send(.sidebar(.setGroupBy(group)))
            }
          }
        } header: {
          Text("Group By").textCase(nil)
        }

        Section {
          Toggle("Time", isOn: toggle(prefs.showTime, .toggleShowTime))
          Toggle(isOn: toggle(prefs.showProject, .toggleShowProject)) {
            VStack(alignment: .leading, spacing: 2) {
              Text("Project")
              if prefs.effectiveGroupBy == .project {
                Text("Hidden when grouped by project")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
            }
          }
          if serverCount > 1 {
            Toggle("Server", isOn: toggle(prefs.showServer, .toggleShowServer))
          }
          Toggle(isOn: toggle(prefs.showCount, .toggleShowCount)) {
            VStack(alignment: .leading, spacing: 2) {
              Text("Session Count")
              Text("Shown on collapsed sections")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        } header: {
          Text("Show").textCase(nil)
        }

        Section {
          Toggle("Pin", isOn: toggle(prefs.actions.pin, .toggleActionPin))
          Toggle("Mark Read", isOn: toggle(prefs.actions.markRead, .toggleActionMarkRead))
          if prefs.sort == .recent {
            Picker("Hide", selection: Binding(
              get: { prefs.actions.hide },
              set: { store.send(.sidebar(.setActionHide($0))) }
            )) {
              Text("Off").tag(SidebarHideAction.off)
              Divider()
              ForEach(SidebarHideChoice.timed) { choice in
                Text(choice.title).tag(SidebarHideAction.choice(choice))
              }
              Divider()
              ForEach(SidebarHideChoice.untimed) { choice in
                Text(choice.title).tag(SidebarHideAction.choice(choice))
              }
              Divider()
              Text("Ask Each Time").tag(SidebarHideAction.ask)
            }
          }
        } header: {
          Text("Actions").textCase(nil)
        }

        Section {
          ForEach(store.sidebarSections) { section in
            HStack {
              Text(section.name)
                .lineLimit(1)
              Spacer()
              Button {
                store.send(.sidebar(.listOptionsShown(false)))
                store.send(.sidebar(.promptRenameSection(sectionID: section.id)))
              } label: {
                Image(systemName: "pencil")
                  .foregroundStyle(.secondary)
                  .frame(width: 28, height: 28)
                  .openCodeTapTarget()
              }
              .buttonStyle(.plain)
              .accessibilityLabel("Rename \(section.name)")
              Button(role: .destructive) {
                store.send(.sidebar(.deleteSection(section.id)))
              } label: {
                Image(systemName: "trash")
                  .foregroundStyle(.red)
                  .frame(width: 28, height: 28)
                  .openCodeTapTarget()
              }
              .buttonStyle(.plain)
              .accessibilityLabel("Remove \(section.name)")
            }
          }
          Button {
            store.send(.sidebar(.listOptionsShown(false)))
            store.send(.sidebar(.promptNewSection(initialSessionID: nil)))
          } label: {
            Label("New Section…", systemImage: "folder.badge.plus")
              .foregroundStyle(.primary)
          }
        } header: {
          Text("Sections").textCase(nil)
        }
      }
      .navigationTitle("List Options")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { store.send(.sidebar(.listOptionsShown(false))) }
        }
      }
    }
    .presentationDetents([.fraction(0.86), .large])
    .presentationDragIndicator(.visible)
  }

  private func choiceRow(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack {
        Text(title)
          .foregroundStyle(.primary)
        Spacer()
        if selected {
          Image(systemName: "checkmark")
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)
            .accessibilityHidden(true)
        }
      }
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func toggle(_ value: Bool, _ action: SidebarAction) -> Binding<Bool> {
    Binding(
      get: { value },
      set: { next in if next != value { store.send(.sidebar(action)) } }
    )
  }
}

/// Compact sheet listing all six Hide choices when triggered from `Ask each time`
/// or VoiceOver's Hide action.
struct SidebarHideSheet: View {
  let sessionTitle: String
  let onPick: (SidebarHideChoice) -> Void
  let onCancel: () -> Void

  var body: some View {
    NavigationStack {
      Form {
        Section {
          ForEach(SidebarHideChoice.timed) { choice in
            row(choice)
          }
        } header: {
          Text(sessionTitle)
            .lineLimit(1)
            .textCase(nil)
        }
        Section {
          ForEach(SidebarHideChoice.untimed) { choice in
            row(choice)
          }
        }
      }
      .navigationTitle("Hide Session")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", action: onCancel)
        }
      }
    }
    .presentationDetents([.fraction(0.56)])
    .presentationDragIndicator(.visible)
  }

  private func row(_ choice: SidebarHideChoice) -> some View {
    Button {
      onPick(choice)
    } label: {
      Label {
        Text(choice.verbTitle)
          .foregroundStyle(.primary)
      } icon: {
        Image(systemName: choice.systemImage)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
  }
}

/// Create/rename alert for custom shared sidebar sections.
private struct SidebarSectionPromptModifier: ViewModifier {
  let prompt: SidebarSectionPrompt?
  let onCancel: () -> Void
  let onSubmit: (SidebarSectionPrompt.Kind, String) -> Void
  @State private var edited: (id: UUID, text: String)?

  private func draft(for prompt: SidebarSectionPrompt) -> String {
    edited?.id == prompt.id ? (edited?.text ?? prompt.initialText) : prompt.initialText
  }

  func body(content: Content) -> some View {
    let isRename: Bool = if case .rename = prompt?.kind { true } else { false }
    content.alert(
      isRename ? "Rename Section" : "New Section",
      isPresented: Binding(
        get: { prompt != nil },
        set: { if !$0, prompt != nil { onCancel() } }
      ),
      presenting: prompt
    ) { current in
      TextField(
        "Section name",
        text: Binding(
          get: { draft(for: current) },
          set: { edited = (current.id, $0) }
        )
      )
      .submitLabel(.done)
      Button("Cancel", role: .cancel) {}
      Button(isRename ? "Rename" : "Create") { onSubmit(current.kind, draft(for: current)) }
    }
  }
}

extension View {
  func sidebarSectionPrompt(
    _ prompt: SidebarSectionPrompt?,
    onCancel: @escaping () -> Void,
    onSubmit: @escaping (SidebarSectionPrompt.Kind, String) -> Void
  ) -> some View {
    modifier(SidebarSectionPromptModifier(prompt: prompt, onCancel: onCancel, onSubmit: onSubmit))
  }
}