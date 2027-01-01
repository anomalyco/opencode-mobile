import Testing
@testable import OpenCode

/// Inline code that names a file after elided-folder or suffix examples.
struct AgentFileReferenceInlineCodeFilterTests {
  @Test func elidedPathSegmentsAndMediaSuffixesStayPlainCode() {
    for text in [".../sample.png", "…/sample.png", "renders/.../sample.png",
                 ".360p.mp4", ".10bit.mp4", ".codec2.mp4", ".mp4", ".png"] {
      #expect(AgentFileReference.fromInlineCode(text) == nil, "\(text)")
    }
  }

  @Test func hiddenTextFilesAndRealPathsStayFiles() {
    #expect(AgentFileReference.fromInlineCode(".eslintrc.js")?.path == ".eslintrc.js")
    #expect(AgentFileReference.fromInlineCode(".flake8.ini")?.path == ".flake8.ini")
    #expect(AgentFileReference.fromInlineCode("renders/.config.json")?.path == "renders/.config.json")
    #expect(AgentFileReference.fromInlineCode("sample.png")?.kind == .image)
    #expect(AgentFileReference.fromInlineCode(".hidden/foo.png")?.path == ".hidden/foo.png")
    #expect(AgentFileReference.fromInlineCode("dir/.2x.png")?.path == "dir/.2x.png")
  }
}
