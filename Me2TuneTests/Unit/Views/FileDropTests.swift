import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Me2Tune

@MainActor
struct FileDropTests {
    @Test("文件拖放兼容 URL、编码数据和路径，保持原顺序并忽略非文件")
    func fileURLs() async {
        let first = URL(filePath: "/tmp/音乐/01.ogg")
        let second = URL(filePath: "/tmp/音乐/02 a.oga")
        let third = URL(filePath: "/tmp/音乐/03 #1.opus")
        let items: [NSSecureCoding] = [first as NSURL, Data(second.absoluteString.utf8) as NSData,
                                       "https://example.org/track.mp3" as NSString, third.path as NSString]
        let providers = items.map { NSItemProvider(item: $0, typeIdentifier: UTType.fileURL.identifier) }
        #expect(await FileOnlyDropDelegate.fileURLs(from: providers) == [first, second, third])
    }
}
