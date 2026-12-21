import AVFoundation
import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Where a composer file comes from. Every source ends as a private staged
/// copy the upload streams from.
enum ComposerFileSource {
  /// From the Files picker (security scoped) or a dropped file.
  case url(URL)
  /// A dropped file or transcript `.agentFile` item provider.
  case itemProvider(NSItemProvider)
  /// A video picked in the system photo picker. The staged file takes `id`,
  /// so the picker can find its chip again when the video is deselected.
  case photosPickerItem(PhotosPickerItem, id: UUID = UUID())
  /// A video from the photo sheet's grid: `export` writes its movie into the
  /// folder it's given (`PhotoLibraryClient.videoFile`), staged under `id`.
  case libraryVideo(export: @Sendable (_ folder: URL) async -> URL?, id: UUID = UUID())
}

nonisolated private enum ComposerFileImportError: Error {
  case rejected
  case unavailable
}

/// Photos hands over movies as a temporary file; copy it before it goes away.
struct ComposerMovieFile: Transferable {
  let staged: ComposerStagedFile

  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(importedContentType: .movie) { received in
      switch ComposerFileStaging.stageBoundedRegularFile(
        received.file,
        maximumBytes: .max,
        isCancelled: { Task.isCancelled }
      ) {
      case let .staged(file):
        Self(staged: file)
      case .cancelled:
        throw CancellationError()
      case .rejected:
        throw ComposerFileImportError.rejected
      case .unavailable:
        throw ComposerFileImportError.unavailable
      }
    }
  }
}

/// A Photos video's tile: its first frame, as Photos shows it, and its
/// length, read from the staged movie, so a video from the grid, the hold's
/// strip or All Photos looks like a photo with a duration badge while the
/// movie itself uploads.
nonisolated enum ComposerMoviePoster {
  /// Room to aspect-fill the 76 pt tile at 3×.
  static let maxPixels: CGFloat = 480

  @concurrent
  static func adding(to file: ComposerStagedFile) async -> ComposerStagedFile {
    let asset = AVURLAsset(url: file.url)
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: maxPixels, height: maxPixels)
    var file = file
    let frame = try? await generator.image(at: .zero).image
    file.poster = frame.flatMap { UIImage(cgImage: $0).jpegData(compressionQuality: 0.8) }
    let seconds = (try? await asset.load(.duration)).map(CMTimeGetSeconds)
    file.videoDuration = seconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    if file.poster == nil { file.videoDuration = nil }
    return file
  }
}

enum ComposerFileRouting {
  /// Image files from Files keep the inline image path (re-encoded like
  /// photos); everything else uploads.
  nonisolated static func isInlineImage(_ url: URL) -> Bool {
    guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
    return [.png, .jpeg, .gif, .webP, .heic, .heif].contains { type.conforms(to: $0) }
  }
}

/// Stages picked files off the main actor. Unlike image imports, file
/// imports don't supersede one another; each finishes on its own.
@MainActor @Observable
final class ComposerFileImporter {
  nonisolated deinit {}  // swiftlang/swift#88036; see ConnectionMonitor
  private var active = 0

  var isLoading: Bool { active > 0 }

  func start(
    _ sources: [ComposerFileSource],
    onStaged: @escaping ([ComposerStagedFile]) -> Void,
    onFailure: @escaping (Int) -> Void
  ) {
    guard !sources.isEmpty else { return }
    active += 1
    Task { @MainActor [weak self] in
      var staged: [ComposerStagedFile] = []
      var failures = 0
      for source in sources {
        if let file = await Self.stage(source) { staged.append(file) } else { failures += 1 }
      }
      self?.active -= 1
      if !staged.isEmpty { onStaged(staged) }
      if failures > 0 { onFailure(failures) }
    }
  }

  private static func stage(_ source: ComposerFileSource) async -> ComposerStagedFile? {
    switch source {
    case let .url(url):
      return await stage(url: url)
    case let .itemProvider(provider):
      return await stage(provider: provider)
    case let .photosPickerItem(item, id):
      guard var staged = try? await item.loadTransferable(type: ComposerMovieFile.self)?.staged else { return nil }
      staged.id = id
      return await ComposerMoviePoster.adding(to: staged)
    case let .libraryVideo(export, id):
      guard let staged = await stage(libraryVideo: export, id: id) else { return nil }
      return await ComposerMoviePoster.adding(to: staged)
    }
  }

  /// The movie is written into a folder of its own in the staging
  /// directory, staged under `id`, and that folder discarded.
  @concurrent
  private static func stage(libraryVideo export: @Sendable (URL) async -> URL?, id: UUID) async -> ComposerStagedFile? {
    let folder = ComposerFileStaging.directory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    defer { ComposerFileStaging.discard(folder.appending(component: "movie")) }
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    } catch {
      AppLog.app.error("Couldn’t make a folder for a library video: \((error as NSError).code)")
      return nil
    }
    guard let movie = await export(folder) else { return nil }
    return try? ComposerFileStaging.stage(movie, id: id)
  }

  nonisolated static func stageRegularFile(_ url: URL, name: String? = nil) -> ComposerStagedFile? {
    guard case let .staged(file) = ComposerFileStaging.stageBoundedRegularFile(
      url,
      name: name,
      maximumBytes: .max,
      isCancelled: { Task.isCancelled }
    ) else {
      return nil
    }
    return file
  }

  @concurrent
  private static func stage(url: URL) async -> ComposerStagedFile? {
    stageRegularFile(url)
  }

  private static func stage(provider: NSItemProvider) async -> ComposerStagedFile? {
    let preferredType = provider.registeredTypeIdentifiers.first {
      $0 != UTType.fileURL.identifier
        && (UTType($0)?.conforms(to: .data) == true || UTType($0)?.conforms(to: .item) == true)
    } ?? (provider.hasItemConformingToTypeIdentifier(UTType.data.identifier)
      ? UTType.data.identifier
      : UTType.item.identifier)
    let suggestedName = provider.suggestedName

    if provider.hasItemConformingToTypeIdentifier(preferredType) {
      let stagedFromFileRep: ComposerStagedFile? = await withCheckedContinuation { continuation in
        _ = provider.loadFileRepresentation(forTypeIdentifier: preferredType) { url, _ in
          guard let url else {
            continuation.resume(returning: nil)
            return
          }
          let urlName = url.lastPathComponent
          let name: String?
          if !urlName.isEmpty, urlName != "/", (!url.pathExtension.isEmpty || suggestedName == nil) {
            name = urlName
          } else {
            name = suggestedName
          }
          let staged = Self.stageRegularFile(url, name: name)
          continuation.resume(returning: staged)
        }
      }
      if let stagedFromFileRep {
        return stagedFromFileRep
      }
    }

    if provider.canLoadObject(ofClass: URL.self) {
      let url: URL? = await withCheckedContinuation { continuation in
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
          continuation.resume(returning: url)
        }
      }
      if let url, url.isFileURL {
        return await stage(url: url)
      }
    }

    return nil
  }
}
