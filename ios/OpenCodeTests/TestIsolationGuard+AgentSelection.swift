import Foundation
import Sharing
@testable import OpenCode

/// Agent Selection's app-wide keys (OC-511), checked like the rest.
nonisolated extension TestIsolationGuard {
  static let agentSelectionProbes: [Probe] = [
    sharedProbe("Shared.agentSelection", key: .agentSelection, storageKind: .userDefaults(key: "agent-selection"), expected: "false", initial: false) { String($0) },
    sharedProbe("Shared.sessionAgents", key: .sessionAgents, storageKind: .fileStorage, expected: "[:]", initial: [:]) { value in
      value.isEmpty ? "[:]" : value.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
    },
    sharedProbe("Shared.knownPrimaryAgents", key: .knownPrimaryAgents, storageKind: .fileStorage, expected: "[]", initial: []) { value in
      value.isEmpty ? "[]" : value.map(\.id).joined(separator: ",")
    },
    sharedProbe("Shared.defaultAgentID", key: .defaultAgentID, storageKind: .userDefaults(key: "default-agent"), expected: "", initial: "") { $0 },
  ]
}
