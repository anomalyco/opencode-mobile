import UIKit
import WebKit

/// A Mermaid diagram drawn once per source and theme: vector PDF from the
/// web view, at its natural size in points (padding included).
struct MermaidDiagram: Sendable {
  let pdf: Data
  let size: CGSize
}

nonisolated enum MermaidRenderError: Error, Equatable {
  /// Mermaid rejected both the unmodified source and its `MermaidRepair`
  /// fallback: deterministic, so it's the only failure that's cached.
  case invalidDiagram
  /// The page went away mid-render (a timeout, or the web content process
  /// ending under memory pressure or in the background): worth a retry.
  case interrupted
  case unavailable, invalidResult, imageFailed
}

/// Renders Mermaid from Pele's SVG (`MermaidLayout`, off the main actor),
/// capturing a vector PDF in one shared offscreen `WKWebView`, rasterised at
/// whatever size a view asks for. The page is offline (a strict Content
/// Security Policy, no navigation) and has no script message handlers:
/// nothing in it can reach the app. The web view goes `idleTimeout` after
/// the last render, and on a memory warning with the rasters.
@MainActor
final class MermaidRenderer: NSObject, WKNavigationDelegate {
  static let shared = MermaidRenderer()

  /// How long the web view outlives the last render.
  var idleTimeout: Duration = .seconds(30)
  /// How long a render may wait on the web view before resetting it.
  var renderTimeout: Duration = .seconds(15)
  var startLoad: @MainActor (WKWebView) -> Void = { webView in
    _ = webView.loadHTMLString(MermaidRenderer.page, baseURL: nil)
  }
  var clearDiagram: @MainActor (WKWebView, @escaping @MainActor (Result<Void, Error>) -> Void) -> Void = { webView, finish in
    webView.evaluateJavaScript("document.getElementById('diagram').innerHTML = ''", in: nil, in: .page) { result in
      switch result {
      case .success: finish(.success(()))
      case let .failure(error): finish(.failure(error))
      }
    }
  }

  /// Diagrams by source and theme. Small: PDFs of a few kilobytes.
  private var diagrams: [MermaidCacheKey: Result<MermaidDiagram, Error>] = [:]
  private var diagramOrder: [MermaidCacheKey] = []
  private var running: [MermaidCacheKey: Task<MermaidDiagram, Error>] = [:]
  /// The last render queued: each waits for the one before it.
  private var tail: Task<Void, Never>?
  private let images: NSCache<NSString, UIImage> = {
    let cache = NSCache<NSString, UIImage>()
    cache.totalCostLimit = 64 * 1024 * 1024
    return cache
  }()

  private var webView: WKWebView?
  private var isPageLoaded = false
  private var loadCompletion: (@MainActor (Result<Void, Error>) -> Void)?
  private var idle: Task<Void, Never>?
  /// Renders queued or under way.
  private var pending = 0
  private let memoryWarning = MemoryWarningObserver()

  /// Whether the offscreen web view (and its web content process) is up.
  var hasWebView: Bool { webView != nil }

  override init() {
    super.init()
    memoryWarning.start(queue: .main) { [weak self] in
      MainActor.assumeIsolated { self?.purge() }
    }
  }

  /// Rasters and the JS heap go; drawn PDFs (a few kilobytes each) and laid
  /// out sizes stay, so cards keep their height and redraw from the PDF.
  func purge() {
    images.removeAllObjects()
    MermaidLayout.purge()
    if pending == 0 { reset() }
  }

  // MARK: Cache

  func cachedDiagram(source: String, theme: MermaidTheme) -> MermaidDiagram? {
    try? diagrams[MermaidCacheKey(source: source, theme: theme)]?.get()
  }

  /// Natural size in points (including 16 pt card padding), so a diagram
  /// card lays out at its final aspect height on the first frame without a
  /// 180 pt placeholder jump. A lookup: the Markdown parse laid the source
  /// out off the main actor (`MermaidLayout.warm`); nil until then.
  func naturalSize(source: String, theme: MermaidTheme) -> CGSize? {
    if let diagram = cachedDiagram(source: source, theme: theme) { return diagram.size }
    return try? MermaidLayout.cached(source)?.get().size
  }

  /// Only a diagram Pele rejected; an interrupted render is tried again.
  func cachedFailure(source: String, theme: MermaidTheme) -> Bool {
    if case .failure = diagrams[MermaidCacheKey(source: source, theme: theme)] { return true }
    if case .failure(.invalidDiagram) = MermaidLayout.cached(source) { return true }
    return false
  }

  func cachedImage(_ key: MermaidCacheKey) -> UIImage? {
    images.object(forKey: key.string as NSString)
  }

  /// The diagram drawn `size` points big (its natural aspect), cached by
  /// source, theme, and width.
  func image(source: String, theme: MermaidTheme, size: CGSize, scale: CGFloat) async throws -> UIImage {
    let key = MermaidCacheKey(source: source, theme: theme, width: size.width)
    if let cached = cachedImage(key) { return cached }
    let diagram = try await diagram(source: source, theme: theme)
    let image = try await rasterized(diagram, theme: theme, size: size, scale: scale)
    images.setObject(image, forKey: key.string as NSString, cost: Int(size.width * size.height * scale * scale * 4))
    return image
  }

  /// Sharp when zoomed: as many pixels as the viewer can use, within a
  /// 4096-pixel side and 16 megapixels.
  nonisolated static func viewerSize(natural: CGSize, scale: CGFloat, screen: CGSize) -> CGSize? {
    let safeScale = max(scale, 1)
    let longest = max(natural.width, natural.height) * safeScale
    guard longest > 0 else { return nil }
    let wanted = max(longest * 3, max(screen.width, screen.height) * safeScale * 2)
    var factor = min(wanted, 4096) / longest
    let area = natural.width * natural.height * safeScale * safeScale * factor * factor
    if area > 16_000_000 { factor *= (16_000_000 / area).squareRoot() }
    return CGSize(
      width: max((natural.width * factor).rounded(), 1),
      height: max((natural.height * factor).rounded(), 1)
    )
  }

  /// Active foreground window scene, for full-screen diagram rasterization.
  static var activeWindowScene: UIWindowScene? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
  }

  /// Active foreground window screen size, for full-screen diagram rasterization.
  static var activeScreenSize: CGSize {
    activeWindowScene?.screen.bounds.size ?? CGSize(width: 440, height: 956)
  }

  /// Sharp when zoomed: as many pixels as the viewer can use, within a
  /// 4096-pixel side and 16 megapixels.
  func viewerImage(source: String, theme: MermaidTheme, scale: CGFloat, screen: CGSize) async throws -> UIImage {
    let diagram = try await diagram(source: source, theme: theme)
    guard let size = Self.viewerSize(natural: diagram.size, scale: scale, screen: screen) else {
      throw MermaidRenderError.imageFailed
    }
    return try await rasterized(diagram, theme: theme, size: size, scale: scale)
  }

  private func rasterized(_ diagram: MermaidDiagram, theme: MermaidTheme, size: CGSize, scale: CGFloat) async throws -> UIImage {
    let background = Self.background(theme)
    let image = await Task.detached(priority: .userInitiated) {
      Self.rasterize(pdf: diagram.pdf, size: size, scale: scale, background: background)
    }.value
    guard let image else { throw MermaidRenderError.imageFailed }
    return image
  }

  // MARK: Rendering

  func diagram(source: String, theme: MermaidTheme) async throws -> MermaidDiagram {
    let key = MermaidCacheKey(source: source, theme: theme)
    if let done = diagrams[key] { return try done.get() }
    if let task = running[key] { return try await task.value }
    let previous = tail
    pending += 1
    idle?.cancel()
    let task = Task { () async throws -> MermaidDiagram in
      await previous?.value
      return try await self.render(source: source, theme: theme)
    }
    tail = Task { _ = try? await task.value }
    running[key] = task
    let result = await task.result
    running[key] = nil
    pending -= 1
    if pending == 0 { scheduleIdle() }
    if Self.caches(result) { remember(result, for: key) }
    return try result.get()
  }

  /// A drawn diagram, or one Mermaid rejected. Interruptions, timeouts and
  /// a page that wouldn't load are tried again on the next appearance.
  nonisolated static func caches(_ result: Result<MermaidDiagram, Error>) -> Bool {
    switch result {
    case .success: true
    case let .failure(error): (error as? MermaidRenderError) == .invalidDiagram
    }
  }

  private func remember(_ result: Result<MermaidDiagram, Error>, for key: MermaidCacheKey) {
    if diagrams[key] == nil { diagramOrder.append(key) }
    diagrams[key] = result
    while diagramOrder.count > 64 {
      diagrams[diagramOrder.removeFirst()] = nil
    }
  }

  /// The web view goes once nothing has rendered for `idleTimeout`.
  private func scheduleIdle() {
    idle?.cancel()
    idle = Task { [weak self] in
      try? await Task.sleep(for: self?.idleTimeout ?? .zero)
      guard !Task.isCancelled, let self, self.pending == 0 else { return }
      self.reset()
    }
  }

  @MainActor
  private final class DeadlineState<T: Sendable> {
    var continuation: CheckedContinuation<T, Error>?
    var timer: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<T, Error>) {
      self.continuation = continuation
    }

    private func take() -> CheckedContinuation<T, Error>? {
      guard let continuation else { return nil }
      self.continuation = nil
      timer?.cancel()
      timer = nil
      return continuation
    }

    func finish(_ result: Result<T, Error>) {
      take()?.resume(with: result)
    }

    func timeout(_ onTimeout: () -> Void) {
      guard let continuation = take() else { return }
      onTimeout()
      continuation.resume(throwing: MermaidRenderError.interrupted)
    }
  }

  /// Runs a callback-based step bounded by `deadline`, resuming the caller once
  /// without waiting on an un-cancellable underlying WebKit reply.
  static func withDeadline<T: Sendable>(
    _ deadline: ContinuousClock.Instant,
    onTimeout: @escaping @MainActor () -> Void,
    start: (@escaping @MainActor (Result<T, Error>) -> Void) -> Void
  ) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      let state = DeadlineState(continuation)
      guard deadline > .now else {
        state.timeout(onTimeout)
        return
      }
      start { result in
        state.finish(result)
      }
      guard state.continuation != nil else { return }
      state.timer = Task { @MainActor in
        try? await Task.sleep(until: deadline, clock: .continuous)
        guard !Task.isCancelled else { return }
        state.timeout(onTimeout)
      }
    }
  }

  private func makeTimeoutHandler(for webView: WKWebView) -> @MainActor () -> Void {
    { [weak self, weak webView] in
      guard let webView else { return }
      webView.stopLoading()
      if let self, self.webView === webView {
        self.reset()
      }
    }
  }

  private func render(source: String, theme: MermaidTheme) async throws -> MermaidDiagram {
    let preparedDiagram = try await MermaidLayout.layout(source).get()
    let deadline = ContinuousClock.now + renderTimeout
    let webView = try await readyWebView(before: deadline)
    let background = Self.cssColor(Self.background(theme))
    // A render stuck in the page takes the page with it and resumes once,
    // rather than waiting on an un-cancellable WebKit IPC call.
    let onTimeout = makeTimeoutHandler(for: webView)
    let renderedSize: CGSize?
    do {
      renderedSize = try await Self.withDeadline(deadline, onTimeout: onTimeout) { finish in
        webView.callAsyncJavaScript(
          "return await window.renderPeleSvg(svg, theme, background)",
          arguments: ["svg": preparedDiagram.svg, "theme": theme == .dark ? "dark" : "light", "background": background],
          in: nil,
          in: .page
        ) { result in
          switch result {
          case let .success(value):
            if let values = value as? [String: Any],
               let width = (values["width"] as? NSNumber)?.doubleValue,
               let height = (values["height"] as? NSNumber)?.doubleValue {
              finish(.success(CGSize(width: width, height: height)))
            } else {
              finish(.success(nil))
            }
          case let .failure(error):
            finish(.failure(error))
          }
        }
      }
    } catch {
      guard self.webView === webView, (error as? WKError)?.code == .javaScriptExceptionOccurred else {
        throw MermaidRenderError.interrupted
      }
      await tidy(webView, before: deadline)
      throw MermaidRenderError.invalidDiagram
    }
    guard self.webView === webView else { throw MermaidRenderError.interrupted }
    guard let renderedSize, renderedSize.width > 0, renderedSize.height > 0 else {
      await tidy(webView, before: deadline)
      throw MermaidRenderError.invalidResult
    }
    let measured = preparedDiagram.size
    // The capture covers the diagram, so the view must too.
    webView.frame.size = CGSize(width: max(measured.width, Self.restingSize), height: max(measured.height, Self.restingSize))
    do {
      try await Self.withDeadline(deadline, onTimeout: onTimeout) { finish in
        webView.evaluateJavaScript("0", in: nil, in: .page) { result in
          switch result {
          case .success: finish(.success(()))
          case let .failure(error): finish(.failure(error))
          }
        }
      }
    } catch {
      guard self.webView === webView else { throw MermaidRenderError.interrupted }
    }
    guard self.webView === webView else { throw MermaidRenderError.interrupted }
    let configuration = WKPDFConfiguration()
    configuration.rect = CGRect(origin: .zero, size: measured)
    let pdf: Data
    do {
      pdf = try await Self.withDeadline(deadline, onTimeout: onTimeout) { finish in
        webView.createPDF(configuration: configuration) { finish($0) }
      }
    } catch {
      await tidy(webView, before: deadline)
      throw self.webView === webView ? error : MermaidRenderError.interrupted
    }
    guard self.webView === webView else { throw MermaidRenderError.interrupted }
    await tidy(webView, before: deadline)
    return MermaidDiagram(pdf: pdf, size: measured)
  }

  private static let restingSize: CGFloat = 320

  /// Empties the page and shrinks the view between diagrams, so neither the
  /// last diagram's DOM nor a large backing store outlives its render.
  private func tidy(_ webView: WKWebView, before deadline: ContinuousClock.Instant) async {
    guard self.webView === webView else { return }
    do {
      try await Self.withDeadline(deadline, onTimeout: makeTimeoutHandler(for: webView)) { finish in
        self.clearDiagram(webView, finish)
      }
    } catch {
      if self.webView === webView {
        AppLog.app.debug("Mermaid cleanup failed: code=\((error as NSError).code)")
      }
    }
    guard self.webView === webView else { return }
    webView.frame.size = CGSize(width: Self.restingSize, height: Self.restingSize)
  }

  private func readyWebView(before deadline: ContinuousClock.Instant) async throws -> WKWebView {
    if let webView, isPageLoaded {
      return webView
    }
    guard deadline > .now else {
      throw MermaidRenderError.interrupted
    }
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.dataDetectorTypes = []
    configuration.suppressesIncrementalRendering = true
    configuration.userContentController.addUserScript(WKUserScript(source: Self.renderScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    let webView = WKWebView(frame: CGRect(x: -20_000, y: 0, width: Self.restingSize, height: Self.restingSize), configuration: configuration)
    webView.navigationDelegate = self
    webView.isUserInteractionEnabled = false
    webView.accessibilityElementsHidden = true
    webView.isInspectable = false
    // In a window but off screen: a web view in no window can have its web
    // content process suspended mid-render.
    if let window = Self.hostWindow() {
      window.insertSubview(webView, at: 0)
    }
    self.webView = webView
    isPageLoaded = false
    do {
      try await Self.withDeadline(deadline, onTimeout: makeTimeoutHandler(for: webView)) { finish in
        self.loadCompletion = finish
        self.startLoad(webView)
      }
    } catch {
      if self.webView === webView {
        reset()
      }
      throw error
    }
    guard self.webView === webView else { throw MermaidRenderError.interrupted }
    isPageLoaded = true
    return webView
  }

  private func reset() {
    webView?.stopLoading()
    webView?.navigationDelegate = nil
    webView?.removeFromSuperview()
    webView = nil
    isPageLoaded = false
    finishLoad(throwing: MermaidRenderError.unavailable)
  }

  private static func hostWindow() -> UIWindow? {
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap(\.windows)
    return ActiveScene.window(windows.first(where: \.isKeyWindow) ?? windows.first)
  }

  // MARK: WKNavigationDelegate

  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
    // Only the page itself, which is loaded from a string.
    navigationAction.request.url?.absoluteString == "about:blank" ? .allow : .cancel
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard self.webView === webView else { return }
    finishLoad()
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    guard self.webView === webView else { return }
    finishLoad(throwing: error)
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    guard self.webView === webView else { return }
    finishLoad(throwing: error)
  }

  private func finishLoad(throwing error: Error? = nil) {
    let completion = loadCompletion
    loadCompletion = nil
    if let error {
      completion?(.failure(error))
    } else {
      completion?(.success(()))
    }
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    guard self.webView === webView else { return }
    reset()
  }

  // MARK: Drawing

  /// The card's colour, drawn into the image so the image is the card.
  static func background(_ theme: MermaidTheme) -> UIColor {
    UIColor.secondarySystemBackground.resolvedColor(with: UITraitCollection(userInterfaceStyle: theme == .dark ? .dark : .light))
  }

  private static func cssColor(_ color: UIColor) -> String {
    var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
    color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
    return String(format: "#%02x%02x%02x", Int(red * 255), Int(green * 255), Int(blue * 255))
  }

  nonisolated static func rasterize(pdf: Data, size: CGSize, scale: CGFloat, background: UIColor) -> UIImage? {
    guard size.width >= 1, size.height >= 1,
          let provider = CGDataProvider(data: pdf as CFData),
          let document = CGPDFDocument(provider),
          let page = document.page(at: 1)
    else { return nil }
    let box = page.getBoxRect(.mediaBox)
    guard box.width > 0, box.height > 0 else { return nil }
    let format = UIGraphicsImageRendererFormat()
    format.scale = scale
    format.opaque = true
    return UIGraphicsImageRenderer(size: size, format: format).image { context in
      background.setFill()
      context.fill(CGRect(origin: .zero, size: size))
      let cg = context.cgContext
      cg.translateBy(x: 0, y: size.height)
      cg.scaleBy(x: size.width / box.width, y: -size.height / box.height)
      cg.translateBy(x: -box.minX, y: -box.minY)
      cg.drawPDFPage(page)
    }
  }

  // MARK: Scripts & Page

  private static let page = """
    <!doctype html>
    <html><head><meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval'; style-src 'unsafe-inline'; img-src data:; font-src data:">
    <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
    <style>
      html, body { margin: 0; padding: 0; }
      #diagram {
        display: inline-block;
        padding: 16px;
        line-height: 0;
        --pele-font: -apple-system, "SF Pro Text", "Helvetica Neue", sans-serif;
        --pele-font-mono: "SF Mono", Menlo, monospace;
        --pele-radius: 6px;
      }
      #diagram[data-theme="light"] {
        --pele-bg: #f2f2f7;
        --pele-fg: #1c1c1e;
        --pele-muted: #636366;
        --pele-line: #636366;
        --pele-surface: #ffffff;
        --pele-surface-alt: #e5e5ea;
        --pele-border: #c7c7cc;
        --pele-accent: #007aff;
        --pele-critical: #ff3b30;
        --pele-error: #ff3b30;
      }
      #diagram[data-theme="dark"] {
        --pele-bg: #1c1c1e;
        --pele-fg: #f2f2f7;
        --pele-muted: #98989d;
        --pele-line: #8e8e93;
        --pele-surface: #2c2c2e;
        --pele-surface-alt: #242426;
        --pele-border: #48484a;
        --pele-accent: #0a84ff;
        --pele-critical: #ff453a;
        --pele-error: #ff453a;
      }
      #diagram > svg { display: block; }
    </style>
    </head><body><div id="diagram"></div></body></html>
    """

  /// Draws one diagram into the page at its natural size, at most 4000
  /// points a side, and returns that size.
  private static let renderScript = """
    (() => {
      window.renderPeleSvg = async (svg, theme, background) => {
        const host = document.getElementById('diagram');
        host.dataset.theme = theme === 'dark' ? 'dark' : 'light';
        host.style.setProperty('--pele-bg', background);
        document.documentElement.style.background = background;
        document.body.style.background = background;
        host.innerHTML = svg;
        const element = host.querySelector('svg');
        if (!element) throw new Error('No diagram');
        const box = element.viewBox && element.viewBox.baseVal;
        if (box && box.width > 0 && box.height > 0) {
          const fit = Math.min(1, 4000 / box.width, 4000 / box.height);
          element.setAttribute('width', box.width * fit);
          element.setAttribute('height', box.height * fit);
        }
        element.style.maxWidth = 'none';
        const rect = host.getBoundingClientRect();
        return { width: rect.width, height: rect.height };
      };
    })();
    """
}
