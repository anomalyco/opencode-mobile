import ComposableArchitecture
import SwiftUI

/// The drawer's session list in a navigation
/// stack whose root hides its bar, so the Archived row pushes the Archived
/// page over the whole drawer, header and controls included. The stack's
/// state is Home's (`ArchivedSessions.isShown`).
struct DrawerNavigation<Root: View>: View {
  let store: StoreOf<HomeFeature>
  let selectedSessionID: String?
  let select: (String) -> Void
  @ViewBuilder let root: Root

  var body: some View {
    NavigationStack {
      root
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(
          isPresented: Binding(
            get: { store.inboxSidebarStatus.archived.isShown },
            set: { store.send(.inboxSidebar(.archived(.pageShown($0)))) }
          )
        ) {
          ArchivedSessionsPage(store: store, selectedSessionID: selectedSessionID, select: select)
        }
    }
  }
}

/// The Archived page: the server's archived sessions, newest first, with
/// Search Archived (the server searches past what's loaded, as on desktop).
/// A tap opens one; swiping is Unarchive (all the way) or Delete, which
/// asks first. More load as the last row shows.
struct ArchivedSessionsPage: View {
  let store: StoreOf<HomeFeature>
  let selectedSessionID: String?
  let select: (String) -> Void
  @FocusState private var isSearchFocused: Bool

  var body: some View {
    let rows = store.state.inboxSidebarArchivedRows()
    let archived = store.inboxSidebarStatus.archived
    let error = store.inboxSidebarStatus.archiveError ?? store.deletionError
    TimelineView(.everyMinute) { context in
      List {
        if let error {
          Text(error)
            .font(.footnote)
            .foregroundStyle(.red)
            .listRowBackground(Color.clear)
        }
        ForEach(rows) { row in
          Button {
            store.send(.inboxSidebar(.archived(.rowTapped(sessionID: row.id))))
            select(row.id)
          } label: {
            InboxSidebarRowView(row: row, now: context.date, server: store.server)
          }
          .listRowBackground(row.id == selectedSessionID ? Color.primary.opacity(0.08) : Color.clear)
          .swipeActions(edge: .trailing) {
            Button("Unarchive", systemImage: "tray.and.arrow.down") {
              store.send(.inboxSidebar(.archived(.unarchiveSwiped(sessionID: row.id))))
            }
            .tint(.indigo)
            Button("Delete", systemImage: "trash") {
              store.send(.inboxSidebar(.archived(.deleteSwiped(sessionID: row.id))))
            }
            .tint(.red)
          }
          .accessibilityIdentifier("archived-row-\(row.id)")
        }
        if !rows.isEmpty, let footer = store.state.inboxSidebarArchivedFooter {
          ArchivedSessionsFooter(footer: footer, rowCount: rows.count) { action in
            store.send(.inboxSidebar(.archived(action)))
          }
        }
      }
      .listStyle(.plain)
      .scrollContentBackground(.hidden)
      .overlay {
        if rows.isEmpty {
          ArchivedSessionsEmpty(archived: archived) {
            store.send(.inboxSidebar(.archived(.retryTapped)))
          }
        }
      }
    }
    .background(ThemePalette.canvas)
    .navigationTitle("Archived")
    .navigationBarTitleDisplayMode(.inline)
    .searchable(
      text: Binding(
        get: { store.inboxSidebarStatus.archived.query },
        set: { store.send(.inboxSidebar(.archived(.searchChanged($0)))) }
      ),
      placement: .navigationBarDrawer(displayMode: .always),
      prompt: "Search Archived"
    )
    .searchFocused($isSearchFocused)
    // Its keyboard belongs to the drawer, never the peeking session card.
    .onChange(of: isSearchFocused) { _, focused in DrawerKeyboardHold.setDrawerSearching(focused) }
    .onDisappear { if isSearchFocused { DrawerKeyboardHold.setDrawerSearching(false) } }
  }
}

/// One archived session: its title, age and project.
struct InboxSidebarRowView: View {
  let row: InboxSidebarRow
  let now: Date
  var server: OpenCodeServer? = nil

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Circle()
        .fill(Color.clear)
        .frame(width: 8, height: 8)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        HStack(alignment: .firstTextBaseline) {
          Text(row.title)
            .font(.body)
            .foregroundStyle(.primary)
            .lineLimit(1)
          Spacer(minLength: 8)
          Text(InboxSidebarRow.age(of: row.updatedAt, now: now))
            .font(.footnote)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        if let project = row.project {
          HStack(spacing: 6) {
            if let server, let resolved = row.resolvedProject {
              ProjectIconTile(project: resolved, server: server, side: 16)
            }
            Text(project)
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
      }
    }
    .padding(.vertical, 2)
    .contentShape(.rect)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(row.title)
    .accessibilityValue(accessibilityValue)
  }

  private var accessibilityValue: String {
    var parts: [String] = []
    if let project = row.project { parts.append(project) }
    parts.append(InboxSidebarRow.age(of: row.updatedAt, now: now))
    return parts.joined(separator: ", ")
  }
}

/// Under the last row: a spinner that reads the next page as it shows (and
/// again after each page while it still shows), or Try Again after a failed one.
private struct ArchivedSessionsFooter: View {
  let footer: DrawerListFooter
  let rowCount: Int
  let send: (InboxSidebarFeature.ArchivedAction) -> Void

  var body: some View {
    Group {
      switch footer {
      case .loading:
        ProgressView()
          .frame(maxWidth: .infinity)
          .task(id: rowCount) { send(.loadMoreRequested) }
      case .failed:
        HStack {
          Text("Couldn’t load more archived sessions")
            .font(.footnote)
            .foregroundStyle(.secondary)
          Spacer(minLength: 8)
          Button("Try Again") { send(.retryTapped) }
            .buttonStyle(.borderless)
            .font(.footnote.weight(.semibold))
        }
      }
    }
    .listRowBackground(Color.clear)
    .listRowSeparator(.hidden)
  }
}

/// No rows: reading, a failed read with Try Again, nothing archived, or no
/// matches. A failed read never claims there's nothing.
private struct ArchivedSessionsEmpty: View {
  let archived: ArchivedSessions
  let retry: () -> Void

  var body: some View {
    let query = archived.trimmedQuery
    if query.isEmpty ? archived.sessions == nil && archived.page.failed : archived.search?.page.failed == true {
      ContentUnavailableView {
        Label("Couldn’t load archived sessions", systemImage: "exclamationmark.triangle")
      } actions: {
        Button("Try Again", action: retry)
      }
    } else if query.isEmpty ? archived.sessions == nil : archived.search?.page.isLoading == true {
      ProgressView()
    } else if query.isEmpty {
      ContentUnavailableView("No Archived Sessions", systemImage: "archivebox")
    } else {
      ContentUnavailableView.search(text: query)
    }
  }
}

extension HomeFeature.State {
  /// What the Archived page shows under its last row: a spinner while
  /// there's more to read, or Try Again.
  var inboxSidebarArchivedFooter: DrawerListFooter? {
    let archived = inboxSidebarStatus.archived
    if let search = archived.search {
      if search.page.failed { return .failed }
      return search.page.isLoading || search.page.next != nil ? .loading : nil
    }
    guard archived.trimmedQuery.isEmpty else { return nil }
    if archived.page.failed { return .failed }
    return archived.page.next != nil ? .loading : nil
  }
}
