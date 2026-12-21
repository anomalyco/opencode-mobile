import ComposableArchitecture
import Foundation
import SwiftUI
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import OpenCode

nonisolated private final class TrackingImageProvider: NSItemProvider, @unchecked Sendable {
  private let types: [String]
  private let fileURL: URL?
  let dataRepresentationCalls = LockIsolated(0)

  init(types: [String], fileURL: URL?) {
    self.types = types
    self.fileURL = fileURL
    super.init()
  }

  override var registeredTypeIdentifiers: [String] { types }

  override func loadFileRepresentation(
    forTypeIdentifier typeIdentifier: String,
    completionHandler: @escaping @Sendable (URL?, (any Error)?) -> Void
  ) -> Progress {
    completionHandler(fileURL, nil)
    return Progress(totalUnitCount: 1)
  }

  override func loadDataRepresentation(
    forTypeIdentifier typeIdentifier: String,
    completionHandler: @escaping @Sendable (Data?, (any Error)?) -> Void
  ) -> Progress {
    dataRepresentationCalls.withValue { $0 += 1 }
    completionHandler(Data([0xFF]), nil)
    return Progress(totalUnitCount: 1)
  }
}

@MainActor
@Suite(.serialized)
struct P2composerTests {
  // MARK: - C025: Bounded image import

  @Test func oversizedImageProvidersYieldOversizedWithoutDataFallback() async throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("oversized-\(UUID().uuidString)")
      .appendingPathExtension("png")
    #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
    defer { try? FileManager.default.removeItem(at: url) }
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: UInt64(ImageAttachmentImporter.maxSourceBytes + 1))
    try handle.close()

    let fileProvider = TrackingImageProvider(types: [UTType.png.identifier], fileURL: url)
    let filePayload = await ComposerItemProviderLoader.loadPayload(fileProvider)
    if case .oversized = filePayload {
      #expect(filePayload?.data == nil)
    } else {
      Issue.record("Expected .oversized for file-backed provider")
    }
    #expect(fileProvider.dataRepresentationCalls.value == 0)

    let fileURLProvider = NSItemProvider(item: url as NSURL, typeIdentifier: UTType.fileURL.identifier)
    let urlPayload = await ComposerItemProviderLoader.loadPayload(fileURLProvider)
    if case .oversized = urlPayload {
      #expect(urlPayload?.data == nil)
    } else {
      Issue.record("Expected .oversized for fileURL provider")
    }

    let fallbackProvider = TrackingImageProvider(types: [UTType.png.identifier], fileURL: nil)
    let fallbackPayload = await ComposerItemProviderLoader.loadPayload(fallbackProvider)
    #expect(fallbackPayload?.data == Data([0xFF]))
    #expect(fallbackProvider.dataRepresentationCalls.value == 1)

    let importer = ComposerImageImporter()
    var failures = 0
    var completion: ComposerImageImporter.Result?
    importer.start(
      [.itemProvider(fileProvider), .itemProvider(fileURLProvider)],
      onAttachment: { _ in Issue.record("Oversized providers must not attach") },
      onFailure: { _ in failures += 1 },
      onCompletion: { completion = $0 }
    )
    #expect(await eventually { !importer.isLoading && completion != nil })
    #expect(failures == 2)
    #expect(completion?.addedCount == 0)
    #expect(completion?.sawOversizedSource == true)
    #expect(fileProvider.dataRepresentationCalls.value == 0)
  }

  // MARK: - C035: Non-finite form numbers

  @Test(arguments: ["nan", "NaN", "inf", "+inf", "-inf", "Infinity", "-Infinity", "1e999", "-1e999"])
  func formTypedNumberRejectsNonFiniteInput(_ text: String) {
    #expect(OpenCodeFormValue.typedNumber(text, locale: Locale(identifier: "en_US_POSIX")) == nil)
  }

  @Test func formValidationRejectsNonFiniteNumbers() {
    let bounds: [(Double?, Double?)] = [(nil, nil), (0, 100)]
    let types: [OpenCodeFormFieldType] = [.number, .integer]
    let nonFinite: [Double] = [.nan, .infinity, -.infinity]
    for type in types {
      for (minimum, maximum) in bounds {
        let field = OpenCodeFormField(key: "count", type: type, minimum: minimum, maximum: maximum)
        for value in nonFinite {
          #expect(field.validationError(value: .number(value)) == "Enter a valid number")
        }
      }
    }
    #expect(OpenCodeFormValue.typedNumber("42.5", locale: Locale(identifier: "en_US_POSIX")) == .number(42.5))
  }

  // MARK: - C036: Duplicate form field keys

  @Test func duplicateFormFieldKeysDoNotTrap() throws {
    let json = #"""
    {
      "id": "frm_dup",
      "sessionID": "ses_dup",
      "title": "Duplicates",
      "fields": [
        { "key": "mode", "type": "string", "default": "first" },
        { "key": "mode", "type": "string", "default": "second" },
        { "key": "step", "type": "external" },
        { "key": "step", "type": "external" }
      ]
    }
    """#
    let form = try JSONDecoder().decode(OpenCodeFormRequest.self, from: Data(json.utf8))
    #expect(form.defaultAnswers == ["mode": .string("first"), "step": .boolean(false)])
    let validated = try form.validatedAnswer(["mode": .string("chosen"), "step": .boolean(true)]).get()
    #expect(validated == ["mode": .string("chosen"), "step": .boolean(true)])
  }

  // MARK: - C045: Cancelled SharedLocationMap snapshot cannot overwrite newer image

  @Test(arguments: [false, true])
  func cancelledSharedLocationSnapshotDoesNotOverwriteNewerImage(returnsStaleImage: Bool) async throws {
    let spotA = SharedLocation(latitude: 37.7749, longitude: -122.4194, capturedAt: Date(timeIntervalSince1970: 0))
    let spotB = SharedLocation(latitude: 40.7128, longitude: -74.0060, capturedAt: Date(timeIntervalSince1970: 0))
    let staleImage = Self.solidImage(UIColor(red: 1, green: 0, blue: 0, alpha: 1))
    let freshImage = Self.solidImage(UIColor(red: 0, green: 1, blue: 0, alpha: 1))

    let firstContinuations = LockIsolated<[CheckedContinuation<UIImage?, Never>]>([])
    let firstCancelled = LockIsolated(false)
    let secondCalled = LockIsolated(false)
    defer {
      let pending = firstContinuations.withValue { list in
        defer { list.removeAll() }
        return list
      }
      for continuation in pending {
        continuation.resume(returning: nil)
      }
    }

    let client = LocationClient(
      current: { spotA },
      snapshot: { location, size, _, _ in
        guard size.width > 0, size.height > 0 else { return nil }
        if location == spotA {
          return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
              firstContinuations.withValue { $0.append(continuation) }
            }
          } onCancel: {
            firstCancelled.setValue(true)
          }
        }
        secondCalled.setValue(true)
        return freshImage
      },
      cachedSnapshot: { _, _, _, _ in nil }
    )

    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 220, height: 72)
    window.backgroundColor = .black
    let host = UIHostingController(rootView: Self.makeMap(spotA, client: client))
    host.safeAreaRegions = []
    host.view.backgroundColor = .clear
    window.rootViewController = host
    window.isHidden = false
    window.layoutIfNeeded()
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    #expect(await eventually { !firstContinuations.value.isEmpty })

    host.rootView = Self.makeMap(spotB, client: client)
    host.view.layoutIfNeeded()

    #expect(await eventually { firstCancelled.value && secondCalled.value })
    #expect(await eventually { Self.isGreenPixel(in: window) })

    let pending = firstContinuations.withValue { list in
      defer { list.removeAll() }
      return list
    }
    for continuation in pending {
      continuation.resume(returning: returnsStaleImage ? staleImage : nil)
    }

    try await Task.sleep(for: .milliseconds(350))
    host.view.layoutIfNeeded()
    #expect(Self.isGreenPixel(in: window))
  }

  @Test func loadedSharedLocationSnapshotIsNotReusedForDifferentLocation() async throws {
    let spotA = SharedLocation(latitude: 37.7749, longitude: -122.4194, capturedAt: Date(timeIntervalSince1970: 0))
    let spotB = SharedLocation(latitude: 40.7128, longitude: -74.0060, capturedAt: Date(timeIntervalSince1970: 0))
    let imageA = Self.solidImage(UIColor(red: 1, green: 0, blue: 0, alpha: 1))
    let imageB = Self.solidImage(UIColor(red: 0, green: 1, blue: 0, alpha: 1))
    let secondContinuations = LockIsolated<[CheckedContinuation<UIImage?, Never>]>([])
    defer {
      let pending = secondContinuations.withValue { list in
        defer { list.removeAll() }
        return list
      }
      for continuation in pending {
        continuation.resume(returning: nil)
      }
    }

    let client = LocationClient(
      current: { spotA },
      snapshot: { location, size, _, _ in
        guard size.width > 0, size.height > 0 else { return nil }
        if location == spotA { return imageA }
        return await withCheckedContinuation { continuation in
          secondContinuations.withValue { $0.append(continuation) }
        }
      },
      cachedSnapshot: { _, _, _, _ in nil }
    )

    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 220, height: 72)
    window.backgroundColor = .black
    let host = UIHostingController(rootView: Self.makeMap(spotA, client: client))
    host.safeAreaRegions = []
    host.view.backgroundColor = .clear
    window.rootViewController = host
    window.isHidden = false
    window.layoutIfNeeded()
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }

    // Let spot A finish loading before switching to spot B.
    #expect(await eventually { Self.isRedPixel(in: window) })

    host.rootView = Self.makeMap(spotB, client: client)
    host.view.layoutIfNeeded()
    #expect(await eventually { !secondContinuations.value.isEmpty })
    #expect(await eventually { !Self.isRedPixel(in: window) && !Self.isGreenPixel(in: window) })

    let pending = secondContinuations.withValue { list in
      defer { list.removeAll() }
      return list
    }
    for continuation in pending {
      continuation.resume(returning: imageB)
    }
    #expect(await eventually { Self.isGreenPixel(in: window) })
  }

  // MARK: - C026: Keyboard dismiss padding ownership and reset

  @Test func keyboardDismissPaddingResetsWhenUnreachableAndRespectsOwnership() throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    let root = UIViewController()
    window.rootViewController = root
    window.isHidden = false
    defer {
      root.view.keyboardLayoutGuide.keyboardDismissPadding = 0
      window.isHidden = true
      window.rootViewController = nil
    }

    let containerA = UIView(frame: window.bounds)
    let inputA = ImagePasteTextView()
    let paddingA = ComposerKeyboardDismissal.Padding()
    paddingA.input = { inputA }
    paddingA.frame = CGRect(x: 0, y: 0, width: 390, height: 56)
    containerA.addSubview(inputA)
    containerA.addSubview(paddingA)
    root.view.addSubview(containerA)

    let containerB = UIView(frame: window.bounds)
    let inputB = ImagePasteTextView()
    let paddingB = ComposerKeyboardDismissal.Padding()
    paddingB.input = { inputB }
    paddingB.frame = CGRect(x: 0, y: 0, width: 390, height: 72)
    containerB.isHidden = true
    containerB.addSubview(inputB)
    containerB.addSubview(paddingB)
    root.view.addSubview(containerB)

    try #require(paddingA.window === window)
    try #require(paddingB.window === window)

    paddingA.layoutSubviews()
    #expect(root.view.keyboardLayoutGuide.keyboardDismissPadding == 56)

    // A second hidden Padding sharing the same owner must not clobber active padding.
    paddingB.layoutSubviews()
    #expect(root.view.keyboardLayoutGuide.keyboardDismissPadding == 56)

    // Transient alpha fade keeps padding intact (ignoringFade: true).
    containerA.alpha = 0
    paddingA.layoutSubviews()
    #expect(root.view.keyboardLayoutGuide.keyboardDismissPadding == 56)
    containerA.alpha = 1

    // Becoming reachable transfers ownership to paddingB.
    containerB.isHidden = false
    paddingB.layoutSubviews()
    #expect(root.view.keyboardLayoutGuide.keyboardDismissPadding == 72)

    // Previous owner hiding or detaching leaves paddingB's padding untouched.
    containerA.isHidden = true
    paddingA.layoutSubviews()
    paddingA.detach()
    #expect(root.view.keyboardLayoutGuide.keyboardDismissPadding == 72)

    // Active owner becoming unreachable resets padding to 0.
    containerB.isUserInteractionEnabled = false
    paddingB.layoutSubviews()
    #expect(root.view.keyboardLayoutGuide.keyboardDismissPadding == 0)

    // Active owner detaching also resets padding to 0.
    containerB.isUserInteractionEnabled = true
    paddingB.layoutSubviews()
    #expect(root.view.keyboardLayoutGuide.keyboardDismissPadding == 72)
    paddingB.detach()
    #expect(root.view.keyboardLayoutGuide.keyboardDismissPadding == 0)
  }

  // MARK: - C034: DictationAudio testValue isolation

  @Test func dictationAudioTestValueReturnsIsolatedInertInstances() async throws {
    let first = withDependencies { $0 = .test } operation: {
      @Dependency(\.dictationAudio) var audio
      return audio
    }
    let second = withDependencies { $0 = .test } operation: {
      @Dependency(\.dictationAudio) var audio
      return audio
    }
    #expect(first !== second)

    let env1 = try #require(Self.mirrorChild("environment", of: first))
    let env2 = try #require(Self.mirrorChild("environment", of: second))
    let center1 = try #require(Self.mirrorChild("notifications", of: env1) as? NotificationCenter)
    let center2 = try #require(Self.mirrorChild("notifications", of: env2) as? NotificationCenter)
    #expect(center1 !== NotificationCenter.default)
    #expect(center2 !== NotificationCenter.default)
    #expect(center1 !== center2)
    #expect(!(Self.mirrorChild("session", of: env1) is LiveDictationAudioSession))
    #expect((Self.mirrorChild("queue", of: env1) as? DispatchQueue) == nil)
    #expect((Self.mirrorChild("owner", of: env1) as? AudioSessionOwner) == nil)

    let id = try first.activate()
    #expect(first.isInUse)
    #expect(!second.isInUse)
    first.recordingStopped(id)
    first.release(.failed, owner: 0)
    await first.endHoldAndWait(.call)
    #expect(!first.isInUse)
    #expect(!second.isInUse)
  }

  // MARK: - Helpers

  private static func makeMap(_ location: SharedLocation, client: LocationClient) -> some View {
    withDependencies {
      $0.location = client
    } operation: {
      SharedLocationMap(location: location)
    }
    .frame(width: 220, height: 72)
    .ignoresSafeArea()
    .transaction {
      $0.animation = nil
      $0.disablesAnimations = true
    }
  }

  private static func solidImage(_ color: UIColor, size: CGSize = CGSize(width: 16, height: 16)) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    return UIGraphicsImageRenderer(size: size, format: format).image { context in
      color.setFill()
      context.fill(CGRect(origin: .zero, size: size))
    }
  }

  private static func isGreenPixel(in view: UIView, at point: CGPoint = CGPoint(x: 8, y: 36)) -> Bool {
    guard let pixel = pixelRGBA(in: view, at: point) else { return false }
    return pixel[1] > 180 && pixel[0] < 80 && pixel[2] < 80
  }

  private static func isRedPixel(in view: UIView, at point: CGPoint = CGPoint(x: 8, y: 36)) -> Bool {
    guard let pixel = pixelRGBA(in: view, at: point) else { return false }
    return pixel[0] > 180 && pixel[1] < 80 && pixel[2] < 80
  }

  private static func pixelRGBA(in view: UIView, at point: CGPoint) -> [UInt8]? {
    guard view.bounds.width > point.x, view.bounds.height > point.y else { return nil }
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let rendered = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
      view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
    }
    guard let cgImage = rendered.cgImage else { return nil }
    var pixel = [UInt8](repeating: 0, count: 4)
    guard let context = CGContext(
      data: &pixel,
      width: 1,
      height: 1,
      bitsPerComponent: 8,
      bytesPerRow: 4,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    context.draw(
      cgImage,
      in: CGRect(
        x: -point.x,
        y: -(CGFloat(cgImage.height) - 1 - point.y),
        width: CGFloat(cgImage.width),
        height: CGFloat(cgImage.height)
      )
    )
    return pixel
  }

  private static func mirrorChild(_ label: String, of subject: Any) -> Any? {
    Mirror(reflecting: subject).children.first { $0.label == label }?.value
  }
}
