import Foundation

/// A saved server: where it is, and how to authorize. Foundation only, so the
/// share extension compiles it too (it sends with the credentials the app
/// shares through `ShareCredentials`).
nonisolated struct OpenCodeServer: Equatable, Codable, Sendable, Identifiable {
  /// The address currently in use; every request goes here.
  var url: String {
    didSet { refreshPersistenceID() }
  }
  var username: String {
    didSet { refreshPersistenceID() }
  }
  var password: String
  /// Other addresses the same server answers on — a pairing code reports its
  /// loopback, LAN and tailnet URLs at once, and which one works depends on
  /// where the phone is. Probed in parallel when connecting.
  var alternateURLs: [String] = [] {
    didSet { refreshPersistenceID() }
  }
  /// The name the user gave this server on this iPhone; nil shows `defaultName`.
  var name: String?
  /// Cleaned display label reported by `GET /api/info`'s `hostname` during pairing.
  /// Kept separate from `name` so it never masquerades as a user-chosen name.
  var reportedHostname: String?
  /// Sent with every request to this server (a proxy in front of it, such as
  /// Cloudflare Access, may need them). Kept in the keychain with the password.
  var headers: [Header] = []
  /// Hashed v2 `peer_id` (normalized lowercase 64-char hex) for OpenCode Link (`blood-p2p`).
  var p2pPeerID: String? = nil {
    didSet {
      let normalized = p2pPeerID.flatMap(Self.normalizeHex64)
      if p2pPeerID != normalized { p2pPeerID = normalized }
      refreshPersistenceID()
    }
  }
  /// Signaling / relay WebSocket URLs for `p2pPeerID`.
  var p2pRelays: [String] = []
  /// Server-assigned device ID from `opencode-pair-token/2` enrollment.
  var p2pDeviceID: String? = nil
  /// When true, the user explicitly chose Direct HTTP: skip `blood-p2p` routing and auto-upgrade.
  var directHTTP: Bool = false

  nonisolated struct Header: Equatable, Hashable, Codable, Sendable {
    var name: String
    var value: String

    /// An HTTP field name: one or more token characters (RFC 9110 §5.6.2).
    var hasValidName: Bool {
      !name.isEmpty && name.unicodeScalars.allSatisfy { Self.tokenCharacters.contains($0) }
    }

    /// A field value can't carry a line break, which would start another header.
    var hasValidValue: Bool {
      !value.contains(where: \.isNewline)
    }

    private static let tokenCharacters = CharacterSet(
      charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    )
  }

  init(
    url: String,
    username: String,
    password: String,
    alternateURLs: [String] = [],
    name: String? = nil,
    reportedHostname: String? = nil,
    headers: [Header] = [],
    p2pPeerID: String? = nil,
    p2pRelays: [String] = [],
    p2pDeviceID: String? = nil,
    directHTTP: Bool = false
  ) {
    let normalizedPub = p2pPeerID.flatMap(Self.normalizeHex64)
    self.url = url
    self.username = username
    self.password = password
    self.alternateURLs = alternateURLs
    self.name = name
    self.reportedHostname = reportedHostname
    self.headers = headers
    self.p2pPeerID = normalizedPub
    self.p2pRelays = p2pRelays
    self.p2pDeviceID = p2pDeviceID
    self.directHTTP = directHTTP
    persistenceID = Self.makePersistenceID(
      username: username, url: url, alternateURLs: alternateURLs, p2pPeerID: normalizedPub
    )
  }

  /// `persistenceID` is derived, so it is never saved.
  private enum CodingKeys: String, CodingKey {
    case url, username, password, alternateURLs, name, reportedHostname, headers
    case p2pPeerID, p2pRelays, p2pDeviceID, directHTTP
  }

  /// `alternateURLs`, `name`, `reportedHostname`, `headers`, and the P2P fields post-date the
  /// first saved servers, so they must decode as absent rather than failing the whole record.
  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    url = try container.decode(String.self, forKey: .url)
    username = try container.decode(String.self, forKey: .username)
    password = try container.decode(String.self, forKey: .password)
    alternateURLs = try container.decodeIfPresent([String].self, forKey: .alternateURLs) ?? []
    name = try container.decodeIfPresent(String.self, forKey: .name)
    reportedHostname = try container.decodeIfPresent(String.self, forKey: .reportedHostname)
    headers = try container.decodeIfPresent([Header].self, forKey: .headers) ?? []
    let rawPub = try container.decodeIfPresent(String.self, forKey: .p2pPeerID)
    p2pPeerID = rawPub.flatMap(Self.normalizeHex64)
    p2pRelays = try container.decodeIfPresent([String].self, forKey: .p2pRelays) ?? []
    p2pDeviceID = try container.decodeIfPresent(String.self, forKey: .p2pDeviceID)
    directHTTP = try container.decodeIfPresent(Bool.self, forKey: .directHTTP) ?? false
    persistenceID = Self.makePersistenceID(
      username: username, url: url, alternateURLs: alternateURLs, p2pPeerID: p2pPeerID
    )
  }

  // MARK: - OpenCode Link (P2P)

  static func normalizeHex64(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.utf8.count == 64 else { return nil }
    let valid = trimmed.utf8.allSatisfy { b in
      (0x30...0x39).contains(b) || (0x61...0x66).contains(b) || (0x41...0x46).contains(b)
    }
    return valid ? trimmed.lowercased() : nil
  }

  /// Parses `p2p://<64-hex>` (ignoring trailing path, query, or fragment) into lowercase 64-hex.
  static func parseP2PURL(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let sep = trimmed.range(of: "://"),
          trimmed[..<sep.lowerBound].caseInsensitiveCompare("p2p") == .orderedSame
    else { return nil }
    let rest = trimmed[sep.upperBound...]
    let end = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
    var host = String(rest[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    if host.lowercased().hasSuffix(".p2p") { host = String(host.dropLast(4)) }
    return normalizeHex64(host)
  }

  /// Parses `<64-hex>.p2p` into lowercase 64-hex.
  static func parseP2PVirtualHost(_ host: String) -> String? {
    let lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard lower.hasSuffix(".p2p") else { return nil }
    return normalizeHex64(String(lower.dropLast(4)))
  }

  static func isP2PVirtualHost(_ host: String) -> Bool {
    parseP2PVirtualHost(host) != nil
  }

  /// The server's normalized P2P peer ID, from `p2pPeerID` or a `p2p://` `url`.
  var effectiveP2PPeerID: String? {
    p2pPeerID ?? Self.parseP2PURL(url)
  }

  var isP2PURL: Bool { Self.parseP2PURL(url) != nil }

  var hasP2P: Bool { effectiveP2PPeerID != nil }

  /// Canonical `p2p://<64-hex>` URL when P2P is configured and Direct HTTP is off.
  var p2pURL: String? {
    guard !directHTTP, let pub = effectiveP2PPeerID else { return nil }
    return "p2p://\(pub)"
  }

  /// HTTP(S) candidate addresses (excluding `p2p://` and empty strings), deduplicated.
  var httpCandidateURLs: [String] {
    var seen: Set<String> = []
    return ([url] + alternateURLs).filter { !$0.isEmpty && Self.parseP2PURL($0) == nil && seen.insert($0).inserted }
  }

  /// True when this server has no HTTP(S) fallback addresses and connects only over OpenCode Link.
  var isP2POnly: Bool {
    hasP2P && httpCandidateURLs.isEmpty
  }

  /// The address currently in use. Saved entries are deduplicated by
  /// `persistenceID`, which survives a change of winning address.
  var id: String { url }

  /// Stable across whichever LAN/tailnet/P2P address won the latest connection.
  /// Computed from HTTP(S) addresses whenever any exist, so auto-upgrading an
  /// existing HTTP server to OpenCode Link preserves sessions, pins, and push registrations.
  private(set) var persistenceID: String

  private mutating func refreshPersistenceID() {
    persistenceID = Self.makePersistenceID(
      username: username, url: url, alternateURLs: alternateURLs, p2pPeerID: p2pPeerID
    )
  }

  private static func makePersistenceID(
    username: String,
    url: String,
    alternateURLs: [String],
    p2pPeerID: String?
  ) -> String {
    var seen: Set<String> = []
    let httpURLs = ([url] + alternateURLs).filter {
      !$0.isEmpty && parseP2PURL($0) == nil && seen.insert($0).inserted
    }
    if httpURLs.count == 1 {
      return username + "|" + httpURLs[0]
    }
    if !httpURLs.isEmpty {
      return ([username] + httpURLs.sorted()).joined(separator: "|")
    }
    if let pub = parseP2PURL(url) ?? p2pPeerID.flatMap(normalizeHex64) {
      return username + "|p2p://" + pub
    }
    return username + "|" + url
  }

  /// The same server under a changed address set, username, or P2P key still replaces
  /// its old entry rather than listing twice.
  func supersedes(_ saved: OpenCodeServer) -> Bool {
    if saved.persistenceID == persistenceID || saved.url == url { return true }
    if let pub = effectiveP2PPeerID, pub == saved.effectiveP2PPeerID { return true }
    return false
  }

  /// Every address to try, P2P first when enabled, then primary and alternates, deduplicated.
  var candidateURLs: [String] {
    var all: [String] = []
    if let p2pURL { all.append(p2pURL) }
    all.append(url)
    all.append(contentsOf: alternateURLs)
    var seen: Set<String> = []
    return all.filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  /// "http://100.64.0.3:4096": scheme, host and port, lowercased, with the
  /// scheme's default port filled in, so two spellings of one address match.
  static func origin(_ url: String) -> String? {
    guard let components = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
          let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
          let host = components.host?.lowercased(), !host.isEmpty
    else { return nil }
    return "\(scheme)://\(host):\(components.port ?? (scheme == "https" ? 443 : 80))"
  }

  /// An HTTP(S) server address without trailing slashes on its path, so two
  /// spellings of one address compare equal. Nil for anything else, and for an
  /// address with a query or fragment, whose trailing slash isn't the path's.
  struct Address: Equatable, Sendable {
    let text: String

    init?(_ raw: String) {
      guard let components = URLComponents(string: raw),
            ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
            components.host?.isEmpty == false,
            components.query == nil, components.fragment == nil,
            let path = components.rangeOfPath, path.upperBound == raw.endIndex
      else { return nil }
      var end = path.upperBound
      while end > path.lowerBound, raw[raw.index(before: end)] == "/" { end = raw.index(before: end) }
      text = String(raw[..<end])
    }
  }

  /// `typed` as a server address is saved: without trailing slashes, unless a
  /// `saved` address spells the same one. That spelling is kept, since it is
  /// part of the `persistenceID` the server's state is stored under.
  static func address(_ typed: String, keeping saved: [String]) -> String {
    if saved.contains(typed) { return typed }
    guard let address = Address(typed) else { return typed }
    return saved.first { Address($0) == address } ?? address.text
  }

  /// This server with `preferred`'s address order, when both list the same
  /// addresses. Pairing or the person set that order; which address answered
  /// last is runtime state (`ServerLinkClient`) and never reorders it.
  func keepingAddressOrder(of preferred: OpenCodeServer?) -> Self {
    guard let preferred, preferred.persistenceID == persistenceID else { return self }
    var server = self
    server.url = preferred.url
    server.alternateURLs = preferred.alternateURLs
    return server
  }

  func at(url: String) -> Self {
    Self(
      url: url,
      username: username,
      password: password,
      alternateURLs: candidateURLs.filter { $0 != url },
      name: name,
      reportedHostname: reportedHostname,
      headers: headers,
      p2pPeerID: p2pPeerID,
      p2pRelays: p2pRelays,
      p2pDeviceID: p2pDeviceID,
      directHTTP: directHTTP
    )
  }

  /// "127.0.0.1:4096" — the address in use, without its scheme. Never exposes a raw 64-hex P2P key.
  var host: String {
    if isP2PURL { return "OpenCode Link" }
    guard let components = URLComponents(string: url), let host = components.host else { return url }
    if Self.isP2PVirtualHost(host) { return "OpenCode Link" }
    guard let port = components.port else { return host }
    return "\(host):\(port)"
  }

  /// What the app calls this server: the user's name for it, else `defaultName`.
  var displayName: String {
    let chosen = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return chosen.isEmpty ? defaultName : chosen
  }

  /// Fallback label when only an ephemeral OpenTunnel host is known.
  static let openTunnelFallbackName = "OpenCode Server"

  /// Whether `host` (with or without a port) is an ephemeral OpenTunnel address
  /// (`*.opentunnel.xyz`), whose random subdomain isn't a readable server name.
  static func isOpenTunnelHost(_ host: String) -> Bool {
    let stripped = host.trimmingCharacters(in: .whitespacesAndNewlines)
    let withoutPort = stripped.hasPrefix("[")
      ? stripped
      : (stripped.split(separator: ":", maxSplits: 1).first.map(String.init) ?? stripped)
    let lower = withoutPort.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    return lower == "opentunnel.xyz" || lower.hasSuffix(".opentunnel.xyz")
  }

  /// Best readable hostname across `candidateURLs`: tailnet (`.ts.net`) or
  /// Bonjour (`.local`) first, then `.exe.xyz`, then any other named domain,
  /// skipping IPs, `localhost`, and ephemeral OpenTunnel hosts.
  var preferredHostname: String? {
    let hosts = httpCandidateURLs
      .compactMap { URLComponents(string: $0)?.host?.lowercased() }
      .filter { !$0.isEmpty && !Self.isP2PVirtualHost($0) }
    if let local = hosts.first(where: { $0.hasSuffix(".ts.net") || $0.hasSuffix(".local") }) {
      return local
    }
    if let exe = hosts.first(where: { $0.hasSuffix(".exe.xyz") }) {
      return exe
    }
    return hosts.first { host in
      !Self.isOpenTunnelHost(host)
        && host != "localhost"
        && !(HostAddress(host: host)?.isIP ?? false)
    }
  }

  /// A cleaned display label derived from `GET /api/info`'s `hostname`
  /// (e.g. `"olive-box"` → `"Olive Box"`, `"my-mac.local"` → `"My Mac"`).
  /// Returns nil for blank values, IP addresses, cloud default `ip-a-b-c-d`
  /// names, `localhost`, and OpenTunnel hosts.
  static func displayName(fromHostname raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    guard !trimmed.isEmpty, !isOpenTunnelHost(trimmed) else { return nil }
    if HostAddress(host: trimmed)?.isIP == true || trimmed.contains(":") { return nil }
    guard let first = trimmed.split(separator: ".").first, !first.isEmpty else { return nil }
    if first.lowercased() == "localhost" || isCloudDefaultIPHostname(first) { return nil }
    let label = formattedHostLabel(first)
    return label.isEmpty ? nil : label
  }

  /// Matches AWS/cloud auto-generated IP hostnames such as `ip-10-0-0-5` or `ip-172-31-42-9`.
  private static func isCloudDefaultIPHostname<S: StringProtocol>(_ label: S) -> Bool {
    let parts = label.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 5, parts[0].lowercased() == "ip" else { return false }
    return parts.dropFirst().allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
  }

  /// Formats a hostname's first label into readable words (`"my-mac"` → `"My Mac"`).
  static func formattedHostLabel<S: StringProtocol>(_ label: S) -> String {
    label
      .split(whereSeparator: { $0 == "-" || $0 == "_" })
      .map { $0.prefix(1).uppercased() + $0.dropFirst() }
      .joined(separator: " ")
  }

  /// The machine's name: `reportedHostname` from `GET /api/info` when present,
  /// else the first label of a tailnet (`basebook.tail1234.ts.net`), Bonjour
  /// (`basebook.local`), `.exe.xyz`, or other readable domain listed among
  /// `candidateURLs`. Otherwise the address in use, shortened the same way
  /// (ephemeral OpenTunnel hosts fall back to `"OpenCode Server"`).
  var defaultName: String {
    if let reported = reportedHostname?.trimmingCharacters(in: .whitespacesAndNewlines), !reported.isEmpty {
      return reported
    }
    if let preferred = preferredHostname {
      return Self.machineName(preferred)
    }
    if isP2PURL {
      return Self.openTunnelFallbackName
    }
    return Self.machineName(host)
  }

  /// A host name's first label ("basebook" of basebook.tail1234.ts.net:4443),
  /// `"OpenCode Server"` for ephemeral OpenTunnel hosts, or the whole address for an IP.
  static func machineName(_ host: String) -> String {
    let address = host.hasPrefix("[")
      ? host
      : (host.split(separator: ":", maxSplits: 1).first.map(String.init) ?? host)
    if isOpenTunnelHost(address) { return openTunnelFallbackName }
    let labels = address.split(separator: ".")
    guard labels.count > 1, let first = labels.first,
          !address.allSatisfy({ $0.isNumber || $0 == "." })
    else { return host }
    return String(first)
  }

  /// Whether requests for this server carry the same credentials and custom
  /// headers as requests for `other`, so responses cached for one may be
  /// reused by the other.
  func authorizesLike(_ other: OpenCodeServer) -> Bool {
    basicAuthorization == other.basicAuthorization && headers == other.headers
  }

  /// Whether this server and `other` answer on any of the same origins, so
  /// both can use the same cached response for a request URL.
  func sharesOrigin(with other: OpenCodeServer) -> Bool {
    if let pub = effectiveP2PPeerID, pub == other.effectiveP2PPeerID { return true }
    let origins = Set(candidateURLs.compactMap(Self.origin))
    return other.candidateURLs.contains { candidate in
      guard let origin = Self.origin(candidate) else { return false }
      return origins.contains(origin)
    }
  }

  /// Adds this server's custom headers, then its credentials. `Authorization: Basic`
  /// is omitted for `p2p://` and `*.p2p` requests because `opencode-http/1` is
  /// authenticated by the pinned Ed25519 peer key.
  func authorize(_ request: inout URLRequest) {
    for header in headers where header.hasValidName && header.hasValidValue {
      request.setValue(header.value, forHTTPHeaderField: header.name)
    }
    let isP2PRequest = request.url?.scheme?.lowercased() == "p2p"
      || (request.url?.host.map(Self.isP2PVirtualHost) ?? false)
    if !isP2PRequest, let basicAuthorization {
      request.setValue(basicAuthorization, forHTTPHeaderField: "Authorization")
    }
  }

  /// Whether `url` shares scheme, host, and effective port with any of this
  /// server's candidate addresses (or matches its pinned P2P public key).
  func matchesOrigin(of url: URL) -> Bool {
    if let pub = effectiveP2PPeerID {
      if Self.parseP2PURL(url.absoluteString) == pub { return true }
      if let host = url.host, Self.parseP2PVirtualHost(host) == pub { return true }
    }
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let target = HTTPOrigin(components: components)
    else { return false }
    return candidateURLs.contains { candidate in
      guard let candidateComponents = URLComponents(string: candidate.trimmingCharacters(in: .whitespacesAndNewlines))
      else { return false }
      return HTTPOrigin(components: candidateComponents) == target
    }
  }

  private struct HTTPOrigin: Equatable {
    var scheme: String
    var host: String
    var zone: String?
    var port: Int

    init?(components: URLComponents) {
      guard let scheme = components.scheme?.lowercased(),
            ["http", "https"].contains(scheme),
            let rawHost = components.host,
            let address = HostAddress(host: rawHost)
      else { return nil }
      let trimmedHost = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
      let zone: String?
      if address.hasZone {
        guard let percent = trimmedHost.firstIndex(of: "%") else { return nil }
        let suffix = String(trimmedHost[trimmedHost.index(after: percent)...])
        guard !suffix.isEmpty else { return nil }
        zone = suffix
      } else {
        zone = nil
      }
      self.scheme = scheme
      self.host = address.host
      self.zone = zone
      self.port = components.port ?? (scheme == "https" ? 443 : 80)
    }
  }

  /// A re-paired server keeps the name and headers its saved entry had, since
  /// a pairing code carries neither.
  func keepingLocalSettings(of saved: [OpenCodeServer]) -> Self {
    guard let old = saved.first(where: supersedes) else { return self }
    var server = self
    // A name the user gave wins over the one the computer reports; a freshly
    // reported hostname updates an older one without masquerading as `name`.
    server.name = old.name ?? server.name
    server.reportedHostname = server.reportedHostname ?? old.reportedHostname
    if server.headers.isEmpty { server.headers = old.headers }
    if !server.directHTTP, server.hasP2P {
      let samePeer = server.effectiveP2PPeerID == old.effectiveP2PPeerID
      if server.p2pRelays.isEmpty, samePeer { server.p2pRelays = old.p2pRelays }
      // Re-pairing an upgraded HTTP+P2P server over a P2P-only link keeps its
      // HTTP fallback addresses so `persistenceID` (and local state) stays intact.
      if server.isP2POnly,
         samePeer,
         !old.httpCandidateURLs.isEmpty {
        server.alternateURLs = old.httpCandidateURLs
        if server.password.isEmpty { server.password = old.password }
      }
    } else if !server.hasP2P {
      // Re-pairing over HTTP must not inherit an old or revoked P2P identity;
      // silent `self/key` upgrade will cleanly re-enroll if supported.
      server.p2pPeerID = nil
      server.p2pRelays = []
      server.p2pDeviceID = nil
    }
    return server
  }

  /// No saved entry is this server or shares one of its addresses: pairing
  /// it adds a computer rather than re-pairing one.
  func isNewComputer(among saved: [OpenCodeServer]) -> Bool {
    let addresses = Set(candidateURLs)
    return !saved.contains { supersedes($0) || !addresses.isDisjoint(with: $0.candidateURLs) }
  }

  var isSecure: Bool { url.lowercased().hasPrefix("https") || isP2PURL }

  /// Paired via a V2 `opencode link` code: the password is a device or signed
  /// session token, not something the user typed.
  var usesPairingToken: Bool {
    password.hasPrefix("ocdev_")
      || password.range(of: #"^[0-9]{10,}\.[A-Za-z0-9_-]{20,}$"#, options: .regularExpression) != nil
  }

  /// `path` on this server, replacing any query or fragment in the saved
  /// address. For `p2p://<64-hex>`, builds `http://<64-hex>.p2p<path>?<query>`.
  func endpoint(path: String, query: [URLQueryItem] = []) -> URL? {
    if let pub = Self.parseP2PURL(url) {
      var components = URLComponents()
      components.scheme = "http"
      components.host = "\(pub).p2p"
      components.path = path
      components.queryItems = query.isEmpty ? nil : query
      return components.url
    }
    guard var components = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
          ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
          components.host?.isEmpty == false
    else { return nil }
    components.path = path
    components.queryItems = query.isEmpty ? nil : query
    components.fragment = nil
    return components.url
  }

  /// The `Authorization` header value, or nil when no password is set.
  var basicAuthorization: String? {
    guard !password.isEmpty else { return nil }
    return "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
  }

  /// The request for an image a transcript references: an HTTP(S) URL as is,
  /// or a project file (`file://`, `sandbox:`, absolute under `directory`, or
  /// relative) through this server's authenticated file reader.
  func imageRequest(for source: String, in directory: String?) -> URLRequest? {
    if let url = URL(string: source), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
      return URLRequest(url: url)
    }
    guard let directory else { return nil }
    let path: String
    if source.hasPrefix("file://"), let url = URL(string: source) { path = url.path }
    else if source.hasPrefix("sandbox:") { path = String(source.dropFirst("sandbox:".count)) }
    else { path = source }
    let relativePath: String
    if path.hasPrefix(directory + "/") { relativePath = String(path.dropFirst(directory.count + 1)) }
    else if path.hasPrefix("/") { return nil }
    else { relativePath = path }
    // Only the open session's own directory is read, so this boots no extra locations.
    return fileReadRequest(location: directory, relativePath: relativePath)
  }

  /// `GET /api/fs/read/<relative>?location[directory]=<location>`, authenticated.
  /// V2 scopes reads with `location[directory]` and ignores a bare `directory`.
  func fileReadRequest(location: String, relativePath: String) -> URLRequest? {
    guard let url = endpoint(path: "/api/fs/read/" + relativePath, query: [URLQueryItem(name: "location[directory]", value: location)])
    else { return nil }
    var request = URLRequest(url: url)
    authorize(&request)
    return request
  }

  static let machineFileReadPath = "/api/experimental/device/file/read"

  /// `GET /api/experimental/device/file/read?path=<machine>:<path>`, authenticated:
  /// a file on a machine paired with the server, with ranges and validators
  /// like `/api/fs/read`.
  func machineFileReadRequest(path: String) -> URLRequest? {
    guard let url = endpoint(path: Self.machineFileReadPath, query: [URLQueryItem(name: "path", value: path)]) else { return nil }
    var request = URLRequest(url: url)
    authorize(&request)
    return request
  }

  /// A server only reachable from the machine running it — the phone can never
  /// connect, so this is worth diagnosing before wasting a probe on it.
  static func isLoopback(_ url: String) -> Bool {
    HostAddress(url: url)?.isLoopback ?? false
  }
}

/// How the phone reaches the server, from the address in use.
nonisolated enum ConnectionRoute: String, Equatable, Sendable {
  case p2p = "OpenCode Link"
  case tailscale = "Tailscale"
  case localNetwork = "Local Network"
  case loopback = "Loopback"
  case internet = "Internet"

  init(url: String) {
    if OpenCodeServer.parseP2PURL(url) != nil {
      self = .p2p
      return
    }
    self = HostAddress(url: url)?.route ?? .internet
  }
}

/// A URL's host, classified once: an IPv4 or IPv6 literal (parsed, never
/// guessed from its spelling, so `fd.example.com` is a name) or a name.
/// The one place routes, loopback and reverse lookups read an address from.
nonisolated struct HostAddress: Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    case ipv4([UInt8])
    case ipv6([UInt8])
    case name
  }

  /// Lowercased, without IPv6 brackets or zone (`fe80::1%en0` → `fe80::1`).
  let host: String
  let kind: Kind
  /// An IPv6 literal scoped to an interface (`%en0`).
  let hasZone: Bool

  init?(url: String) {
    guard let host = URLComponents(string: url)?.host else { return nil }
    self.init(host: host)
  }

  init?(host raw: String) {
    var host = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    guard !host.isEmpty else { return nil }
    var zoned = false
    if host.contains(":"), let percent = host.firstIndex(of: "%") {
      host = String(host[..<percent])
      zoned = true
    }
    self.host = host
    hasZone = zoned
    if let bytes = Self.parse(host, family: AF_INET, count: 4) {
      kind = .ipv4(bytes)
    } else if let bytes = Self.parse(host, family: AF_INET6, count: 16) {
      // An IPv4-mapped address (::ffff:0:0/96) is its IPv4 address.
      let mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
      kind = mapped ? .ipv4(Array(bytes[12..<16])) : .ipv6(bytes)
    } else {
      kind = .name
    }
  }

  var isIP: Bool { kind != .name }

  var isLoopback: Bool {
    switch kind {
    case let .ipv4(b): b[0] == 127  // 127.0.0.0/8
    case let .ipv6(b): b == [UInt8](repeating: 0, count: 15) + [1]
    case .name: host == "localhost"
    }
  }

  var route: ConnectionRoute {
    if isLoopback { return .loopback }
    switch kind {
    case let .ipv4(b):
      if b[0] == 100, (64...127).contains(b[1]) { return .tailscale }  // Tailscale's CGNAT range
      let isPrivate = b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1]))
        || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
      return isPrivate ? .localNetwork : .internet
    case let .ipv6(b):
      if b[0...5] == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] { return .tailscale }  // fd7a:115c:a1e0::/48
      let uniqueLocal = b[0] & 0xfe == 0xfc  // fc00::/7
      let linkLocal = b[0] == 0xfe && b[1] & 0xc0 == 0x80  // fe80::/10
      return uniqueLocal || linkLocal ? .localNetwork : .internet
    case .name:
      if OpenCodeServer.isP2PVirtualHost(host) { return .p2p }
      if host.hasSuffix(".ts.net") { return .tailscale }
      return host.hasSuffix(".local") ? .localNetwork : .internet
    }
  }

  private static func parse(_ host: String, family: Int32, count: Int) -> [UInt8]? {
    var bytes = [UInt8](repeating: 0, count: 16)
    let parsed = bytes.withUnsafeMutableBytes { inet_pton(family, host, $0.baseAddress) == 1 }
    return parsed ? Array(bytes.prefix(count)) : nil
  }
}
