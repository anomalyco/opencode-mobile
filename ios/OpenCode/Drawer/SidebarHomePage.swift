import ComposableArchitecture
import SwiftUI

/// Top-of-drawer `Home` row matching Desktop's sidebar Home entry.
struct DrawerListHomeRow: View {
  let style: DrawerListStyle
  let open: () -> Void

  var body: some View {
    Button(action: open) {
      DrawerShortcutLabel(title: "Home", systemImage: "house") {
        EmptyView()
      }
      .foregroundStyle(.primary)
    }
    .buttonStyle(.plain)
    .padding(.top, style.shortcutsTop)
    .padding(.horizontal, style.rowEdge)
    .accessibilityLabel("Home")
    .accessibilityHint("Shows projects and sessions by day")
    .accessibilityIdentifier("drawer-home")
  }
}

/// Overview pushed from the drawer's `Home` row, mirroring Desktop's Home
/// view: the server's projects (with quick new-session buttons) and recent
/// sessions grouped by day.
struct SidebarHomePage: View {
  let store: StoreOf<HomeFeature>
  let selectedSessionID: String?
  let select: (String) -> Void

  private enum DayBucket: Int, CaseIterable, Identifiable {
    case today, yesterday, earlierThisWeek, older
    var id: Int { rawValue }
    var title: String {
      switch self {
      case .today: "Today"
      case .yesterday: "Yesterday"
      case .earlierThisWeek: "Earlier this week"
      case .older: "Older"
      }
    }
  }

  var body: some View {
    let state = store.state
    let status = state.statusSnapshot()
    let archiving = state.inboxSidebarStatus.archivedIDs
    let hidden = state.hiddenSessionIDs
    let roots = state.sessions
      .filter { $0.parentID == nil && !$0.isArchived && !archiving.contains($0.id) && (!hidden.contains($0.id) || status.attention.contains($0.id)) }
      .sorted(by: SidebarProjection.compareRecent)
    let projects = state.projects
      .filter { $0.id != "global" && !$0.isHomeFolder }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    let byID = Dictionary(state.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let byDir = Dictionary(state.projects.map { ($0.directory, $0) }, uniquingKeysWith: { first, _ in first })
    let counts = Dictionary(grouping: roots) {
      SidebarProjection.realProject(for: $0, byID: byID, byDirectory: byDir)?.id ?? ""
    }.mapValues(\.count)
    TimelineView(.everyMinute) { context in
    let now = context.date
    let grouped = Dictionary(grouping: roots) { Self.bucket(for: $0.updatedAt, now: now) }

    List {
      if !projects.isEmpty {
        Section {
          ForEach(projects) { project in
            HStack(spacing: 10) {
              ProjectIconTile(project: project, server: state.server, side: 22)
              Text(project.name)
                .lineLimit(1)
                .foregroundStyle(.primary)
              Spacer(minLength: 6)
              if let count = counts[project.id], count > 0 {
                Text("\(count)")
                  .font(.footnote)
                  .monospacedDigit()
                  .foregroundStyle(.secondary)
              }
              Button {
                store.send(.sidebar(.newSessionInProject(projectID: project.id)))
              } label: {
                Image(systemName: "plus")
                  .font(.subheadline.weight(.medium))
                  .foregroundStyle(.secondary)
                  .frame(width: 28, height: 28)
                  .openCodeTapTarget()
              }
              .buttonStyle(.plain)
              .accessibilityLabel("New session in \(project.name)")
            }
            .listRowBackground(Color.clear)
          }
        } header: {
          Text("Projects").textCase(nil)
        }
      }

      ForEach(DayBucket.allCases) { bucket in
        if let items = grouped[bucket], !items.isEmpty {
          Section {
            ForEach(items) { session in
              let projectName = SidebarProjection.realProject(for: session, byID: byID, byDirectory: byDir)?.name ?? "No project"
              let indicator = status.indicator(for: session)
              Button {
                store.send(.sidebar(.homeShown(false)))
                select(session.id)
              } label: {
                HStack(spacing: 10) {
                  VStack(alignment: .leading, spacing: 2) {
                    Text(session.title)
                      .font(.body.weight(session.id == selectedSessionID ? .semibold : .regular))
                      .foregroundStyle(.primary)
                      .lineLimit(1)
                    Text(projectName)
                      .font(.caption)
                      .foregroundStyle(.secondary)
                      .lineLimit(1)
                  }
                  Spacer(minLength: 6)
                  statusMark(indicator)
                  Text(SidebarAge.text(for: session.updatedAt, now: now))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 28, alignment: .trailing)
                }
                .contentShape(.rect)
              }
              .buttonStyle(.plain)
              .listRowBackground(
                session.id == selectedSessionID
                  ? Color.primary.opacity(0.08)
                  : Color.clear
              )
            }
          } header: {
            Text(bucket.title).textCase(nil)
          }
        }
      }
    }
    .listStyle(.plain)
    .scrollContentBackground(.hidden)
    .background(ThemePalette.canvas)
    .navigationTitle("Home")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.visible, for: .navigationBar)
    }
  }

  @ViewBuilder
  private func statusMark(_ indicator: HomeFeature.State.Indicator) -> some View {
    switch indicator {
    case .attention:
      Circle().fill(Color.orange).frame(width: 8, height: 8)
    case .failed:
      Circle().fill(Color.red).frame(width: 8, height: 8)
    case .unread:
      Circle().fill(Color.primary.opacity(0.82)).frame(width: 8, height: 8)
    case .running:
      ProgressView().controlSize(.mini)
    case .none:
      EmptyView()
    }
  }

  private static func bucket(for date: Date, now: Date) -> DayBucket {
    let calendar = Calendar.current
    if calendar.isDate(date, inSameDayAs: now) { return .today }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
       calendar.isDate(date, inSameDayAs: yesterday) {
      return .yesterday
    }
    if calendar.isDate(date, equalTo: now, toGranularity: .weekOfYear), date < now {
      return .earlierThisWeek
    }
    return .older
  }
}