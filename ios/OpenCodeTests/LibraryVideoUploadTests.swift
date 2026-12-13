import ComposableArchitecture
import Foundation
import Testing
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
