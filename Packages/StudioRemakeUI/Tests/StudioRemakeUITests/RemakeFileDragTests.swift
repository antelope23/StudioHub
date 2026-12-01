import AppKit
import Testing
@testable import StudioRemakeUI

@MainActor
@Test func chipExportsTheOriginalFileURLToAppKitDropTargets() throws {
    let chip = RemakeChip(id: "hat", category: .oneShot, role: .hihatShot, label: "Hi-Hat Shot",
                          subtitle: "WAV", filePath: "/remake/kit/Хэт #1.wav", dawHint: .both)
    let writer = try #require(RemakeFileDragView.draggingItem(for: chip.fileURL).item as? any NSPasteboardWriting)
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    #expect(pasteboard.writeObjects([writer]))
    #expect(pasteboard.types?.contains(.fileURL) == true)
    let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
    #expect(urls == [chip.fileURL])
}
