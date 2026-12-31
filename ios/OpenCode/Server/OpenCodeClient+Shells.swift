import Foundation

nonisolated extension OpenCodeClient {
  @concurrent
  static func requestRunningShells(
    _ server: OpenCodeServer,
    directory: String
  ) async throws(OpenCodeClientError) -> [OpenCodeShell] {
    let payload: DataPayload<[ShellInfo]> = try await request(
      path: "/api/shell",
      query: locationQuery(directory),
      server: server
    )
    return payload.data.filter { $0.status == "running" }.map { $0.shell(isListed: true) }
  }

  @concurrent
  static func requestShell(
    _ server: OpenCodeServer,
    directory: String,
    shellID: String
  ) async throws(OpenCodeClientError) -> OpenCodeShell {
    let payload: DataPayload<ShellInfo> = try await request(
      path: "/api/shell/\(shellID)",
      query: locationQuery(directory),
      server: server
    )
    return payload.data.shell(isListed: true)
  }

  @concurrent
  static func requestShellOutput(
    _ server: OpenCodeServer,
    directory: String,
    shellID: String,
    cursor: Int,
    limit: Int
  ) async throws(OpenCodeClientError) -> OpenCodeShellOutputPage {
    let payload: DataPayload<OpenCodeShellOutputPage> = try await request(
      path: "/api/shell/\(shellID)/output",
      query: locationQuery(directory) + [
        URLQueryItem(name: "cursor", value: String(cursor)),
        URLQueryItem(name: "limit", value: String(limit)),
      ],
      timeout: 20,
      server: server
    )
    return payload.data
  }

  /// Running jobs owned by the session or any session below it.
  @concurrent
  static func requestRunningJobs(
    _ server: OpenCodeServer,
    sessionID: String
  ) async throws(OpenCodeClientError) -> [OpenCodeJob] {
    try await requestRunningJobs(server, scope: [
      URLQueryItem(name: "sessionID", value: sessionID),
      URLQueryItem(name: "descendants", value: "true"),
    ])
  }

  /// Running jobs across every session on the server.
  @concurrent
  static func requestAllRunningJobs(
    _ server: OpenCodeServer
  ) async throws(OpenCodeClientError) -> [OpenCodeJob] {
    try await requestRunningJobs(server, scope: [])
  }

  private static func requestRunningJobs(
    _ server: OpenCodeServer,
    scope: [URLQueryItem]
  ) async throws(OpenCodeClientError) -> [OpenCodeJob] {
    let payload: DataPayload<[JobInfo]> = try await request(
      path: "/api/experimental/job",
      query: scope + [URLQueryItem(name: "status", value: "running")],
      server: server
    )
    return payload.data.map(\.job).filter(\.isRunning)
  }

  @concurrent
  static func requestCancelJob(
    _ server: OpenCodeServer,
    jobID: String
  ) async throws(OpenCodeClientError) {
    _ = try await perform(path: "/api/experimental/job/\(jobID)/cancel", method: "POST", idempotency: .idempotent, server: server)
  }

  @concurrent
  static func requestGoal(
    _ server: OpenCodeServer,
    directory: String,
    sessionID: String
  ) async throws(OpenCodeClientError) -> OpenCodeGoal? {
    struct Payload: Decodable, Sendable { var output: Lenient<OpenCodeGoal>? }
    let payload: Payload = try await request(
      path: "/api/rpc/opencode.goal/get",
      query: locationQuery(directory),
      method: "POST",
      body: try encodedBody(["input": ["sessionID": sessionID]], describing: "goal request"),
      idempotency: .idempotent,
      server: server
    )
    return payload.output?.value
  }

  @concurrent
  static func requestStopShell(
    _ server: OpenCodeServer,
    directory: String,
    shellID: String
  ) async throws(OpenCodeClientError) {
    _ = try await perform(
      path: "/api/shell/\(shellID)",
      query: locationQuery(directory),
      method: "DELETE",
      server: server
    )
  }
}
