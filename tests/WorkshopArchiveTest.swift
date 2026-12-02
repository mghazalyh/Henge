import Foundation
@main
struct WorkshopArchiveTest {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let app = root.appendingPathComponent("Sample.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable":"Sample","CFBundleIdentifier":"test.sample"], format: .xml, options: 0)
        try plist.write(to: app.appendingPathComponent("Info.plist"))
        var executable = Data()
        for word: UInt32 in [0xfeedfacf,0x0100000c,0,2,1,24,0,0,0x32,24,2,0,0,0] {
            var le = word.littleEndian
            withUnsafeBytes(of: &le) { executable.append(contentsOf: $0) }
        }
        try executable.write(to: app.appendingPathComponent("Sample"))
        try WorkshopArchive.package(app: app, to: root.appendingPathComponent("Sample.ipa"))
    }
}
