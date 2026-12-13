import AVFoundation
import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

/// A video picked in the photo sheet's grid uploads its movie, as an All
/// Photos pick does, never a frame of it as a JPEG (opencode-ios#496).
@MainActor
struct LibraryVideoUploadTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_1", title: "Clips", projectID: "p", directory: "/project", updatedAt: .now)
  private let photo = LibraryPhoto(id: "photo-1", created: Date(timeIntervalSince1970: 2_000))
  private let video = LibraryPhoto(id: "video-1", created: Date(timeIntervalSince1970: 1_000), videoDuration: 2)
  /// A QuickTime header and 300 KB more: bigger than any poster frame.
  private let movie = Data([0, 0, 0, 0x14]) + Data("ftypqt  ".utf8) + Data([0, 0, 0, 0]) + Data("qt  ".utf8)
    + Data(repeating: 7, count: 300 * 1024)
  private let frame = Data([0xFF, 0xD8, 0xFF, 0xE0])

  private func client(exports: LockIsolated<[String]>) -> PhotoLibraryClient {
    let photos = [photo, video]
    let movie = movie
    let frame = frame
    var client = PhotoLibraryClient.testValue
    client.access = { .full }
    client.requestAccess = { .full }
    client.recent = { _ in photos }
    // What the grid used to send for a video: a still JPEG of it.
    client.imageData = { _ in frame }
    client.videoFile = { id, folder in
      exports.withValue { $0.append(id) }
      let url = folder.appending(component: "IMG_0001.MOV")
      return (try? movie.write(to: url)) == nil ? nil : url
    }
    return client
  }

  private func stage(_ sources: [ComposerFileSource]) async -> [ComposerStagedFile] {
    let importer = ComposerFileImporter()
    return await withCheckedContinuation { continuation in
      importer.start(sources, onStaged: { continuation.resume(returning: $0) }, onFailure: { _ in continuation.resume(returning: []) })
    }
  }

  @Test func aGridVideoUploadsItsWholeMovieAsAVideoFile() async throws {
    let exports = LockIsolated<[String]>([])
    try await withDependencies {
      $0.photoLibrary = client(exports: exports)
    } operation: {
      let library = PlusPhotoLibrary()
      await library.load()
      defer { library.stop() }
      #expect(library.photos == [photo, video])

      let photoID = UUID(), videoID = UUID()
      let imports = library.imports(for: [(photo: photo.id, attachment: photoID), (photo: video.id, attachment: videoID)])
      #expect(imports.images.map(\.attachmentID) == [photoID], "Only the photo takes the inline image path")
      #expect(imports.videos.count == 1)
      #expect(exports.value.isEmpty, "Nothing is read before the import runs")

      let staged = await stage(imports.videos)
      defer { staged.forEach { ComposerFileStaging.discard($0.url) } }
      let file = try #require(staged.first)
      #expect(staged.count == 1)
      #expect(exports.value == [video.id])
      #expect(file.id == videoID, "The chip keeps the attachment ID chosen at Add")
      #expect(file.name == "IMG_0001.MOV")
      #expect(file.mime == "video/quicktime")
      #expect(file.size == Int64(movie.count))
      #expect(try Data(contentsOf: file.url) == movie)

      // It goes up whole and is sent as a video reference, never image/jpeg.
      let uploaded = LockIsolated<[Int]>([])
      let path = "/tmp/opencode/uploads/u/IMG_0001.MOV"
      let store = TestStore(initialState: SessionFeature.State(server: server, session: session, cachedItems: [])) {
        SessionFeature()
      } withDependencies: {
        $0.openCodeClient.uploadFile = { _, _, url, _ in
          uploaded.withValue { $0.append((try? Data(contentsOf: url))?.count ?? -1) }
          return AsyncThrowingStream { continuation in
            continuation.yield(.finished(path: path))
            continuation.finish()
          }
        }
      }
      await store.send(.filesStaged([file])) {
        $0.pendingFiles = [ComposerFileAttachment(file)]
      }
      await store.receive(.fileUploadFinished(id: videoID, .success(path))) {
        $0.pendingFiles[0].status = .uploaded(path: path)
      }
      #expect(uploaded.value == [movie.count])
      #expect(store.state.pendingFiles.map(\.reference) == [OpenCodeFileReference(name: "IMG_0001.MOV", mime: "video/quicktime", path: path)])
      #expect(store.state.pendingAttachments.isEmpty, "No poster frame rides along as an image")
    }
  }

  /// All Photos offers only images to a server that can't take files; the
  /// grid and the hold's strip do the same, rather than send a frame as if
  /// it were the video.
  @Test func aServerWithoutFileUploadsIsNotOfferedVideos() async {
    let exports = LockIsolated<[String]>([])
    await withDependencies {
      $0.photoLibrary = client(exports: exports)
    } operation: {
      let library = PlusPhotoLibrary()
      await library.load()
      defer { library.stop() }
      library.toggle(video.id)
      library.toggle(photo.id)
      #expect(library.picks == [video.id, photo.id])

      library.showsVideos(false)
      #expect(library.photos == [photo])
      #expect(library.picks == [photo.id], "A picked video is dropped with its tile")
      let imports = library.imports(for: [(photo: video.id, attachment: UUID())])
      #expect(imports.images.isEmpty, "Never its frame as an image")
      #expect(imports.videos.isEmpty)

      library.showsVideos(true)
      #expect(library.photos == [photo, video])
      #expect(exports.value.isEmpty)
    }
  }

  /// A real 2 s QuickTime movie, 64 × 48, so the tile has a frame to read.
  private static func writeMovie(to url: URL, seconds: Double = 2) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48,
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 48,
    ])
    writer.add(input)
    #expect(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    for time in [0, seconds - 0.1] {
      var buffer: CVPixelBuffer?
      CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer)
      let frame = try #require(buffer)
      CVPixelBufferLockBaseAddress(frame, [])
      memset(CVPixelBufferGetBaseAddress(frame), 0x80, CVPixelBufferGetDataSize(frame))
      CVPixelBufferUnlockBaseAddress(frame, [])
      while !input.isReadyForMoreMediaData { await Task.yield() }
      #expect(adaptor.append(frame, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600)))
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(seconds: seconds, preferredTimescale: 600))
    await writer.finishWriting()
    #expect(writer.status == .completed)
  }

  /// The tile a grid video used to show (its frame and a 0:02 badge) comes
  /// back on the file it now uploads; the movie itself is what's sent.
  @Test func aPhotosVideoTileShowsItsFrameAndLength() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(component: "LibraryVideoTile-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appending(component: "IMG_0002.MOV")
    try await Self.writeMovie(to: source)
    let bytes = try Data(contentsOf: source)

    let id = UUID()
    let staged = await stage([.libraryVideo(export: { into in
      let url = into.appending(component: "IMG_0002.MOV")
      return (try? FileManager.default.copyItem(at: source, to: url)) == nil ? nil : url
    }, id: id)])
    defer { staged.forEach { ComposerFileStaging.discard($0.url) } }
    let file = try #require(staged.first)
    #expect(file.id == id)
    #expect(file.mime == "video/quicktime")
    #expect(try Data(contentsOf: file.url) == bytes, "The movie is sent as it is; the frame is only drawn")
    let poster = try #require(file.poster.flatMap(UIImage.init(data:)))
    #expect(poster.size.width > 0)
    let duration = try #require(file.videoDuration)
    #expect(abs(duration - 2) < 0.05)
    #expect(LibraryPhoto.formatDuration(duration) == "0:02")

    let attachment = ComposerFileAttachment(file)
    #expect(attachment.poster == file.poster && attachment.videoDuration == file.videoDuration)
    // Tapped, it opens on its frame, and the flight carries its × and badge.
    let preview = try #require(ComposerPhotoViewer.preview(attachments: [], files: [attachment], selected: id))
    #expect(preview.pages.first?.image != nil)
    #expect(preview.pages.first?.videoURL != nil)
    let accessories = ComposerPhotoViewer.flightAccessories(mediaID: ComposerPhotoViewer.mediaID(id), attachments: [], files: [attachment])
    #expect(accessories.map(\.corner) == [.topTrailing, .bottomLeading])
  }

  /// A movie whose frame can't be read keeps the file card.
  @Test func aMovieWithoutAFrameKeepsTheFileCard() async throws {
    let staged = await stage([.libraryVideo(export: { [movie] into in
      let url = into.appending(component: "broken.mov")
      return (try? movie.write(to: url)) == nil ? nil : url
    })])
    defer { staged.forEach { ComposerFileStaging.discard($0.url) } }
    let file = try #require(staged.first)
    #expect(file.poster == nil && file.videoDuration == nil)
    #expect(ComposerPhotoViewer.flightAccessories(mediaID: ComposerPhotoViewer.mediaID(file.id), attachments: [], files: [ComposerFileAttachment(file)]).isEmpty)
  }

  @Test func anEditedVideoKeepsItsOriginalName() {
    #expect(PhotoLibraryClient.movieName(original: "IMG_0001.MOV", written: "FullSizeRender.mov") == "IMG_0001.mov")
    #expect(PhotoLibraryClient.movieName(original: "IMG_0002.MP4", written: "IMG_0002.MP4") == "IMG_0002.MP4")
    #expect(PhotoLibraryClient.movieName(original: "", written: "FullSizeRender.mov") == "FullSizeRender.mov")
  }

  @Test func theLabLibrarysVideosAreMoviesToo() async throws {
    let lab = PhotoLibraryClient.labFixture(limited: false)
    let staged = await stage([.libraryVideo(export: { await lab.videoFile("lab-photo-1", $0) })])
    defer { staged.forEach { ComposerFileStaging.discard($0.url) } }
    let file = try #require(staged.first)
    #expect(file.name == "Lab Video 2.mov")
    #expect(file.mime == "video/quicktime")
  }
}
