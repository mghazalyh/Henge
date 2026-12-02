import Foundation

// ZIP32 store-only archive, streamed in bounded chunks. Unsigned packaging, not signing.
enum WorkshopArchive {
    private static func fail(_ text: String) -> NSError {
        NSError(domain: "WorkshopArchive", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
    private static let crcTable: [UInt32] = (0..<256).map { value in
        var c = UInt32(value)
        for _ in 0..<8 { c = (c & 1 != 0) ? (c >> 1) ^ 0xedb88320 : c >> 1 }
        return c
    }
    private static func add<T: FixedWidthInteger>(_ value: T, _ data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    private static func u32(_ data: Data, _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else { return 0 }
        return (0..<4).reduce(UInt32(0)) { $0 | (UInt32(data[offset + $1]) << (8 * $1)) }
    }
    static func checkExecutable(_ url: URL) throws {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        let d = try h.read(upToCount: 1 << 20) ?? Data()
        guard d.count >= 32, u32(d, 0) == 0xfeedfacf, u32(d, 4) == 0x0100000c, u32(d, 12) == 2 else {
            throw fail("Expected thin arm64 Mach-O executable")
        }
        let commands = Int(u32(d, 16))
        guard commands <= 65536 else { throw fail("Malformed Mach-O") }
        var i = 32, ios = false
        for _ in 0..<commands {
            guard i + 8 <= d.count else { throw fail("Truncated Mach-O load commands") }
            let cmd = u32(d, i), size = Int(u32(d, i + 4))
            guard size >= 8, size <= d.count - i else { throw fail("Invalid Mach-O command") }
            if cmd == 0x32 && size >= 24 && u32(d, i + 8) == 2 { ios = true }
            if cmd == 0x25 && size >= 16 { ios = true }
            i += size
        }
        guard ios else { throw fail("Executable is not built for iPhoneOS") }
    }
    static func package(app: URL, to destination: URL) throws {
        let fm = FileManager.default
        guard app.pathExtension == "app" else { throw fail("Expected an .app directory") }
        let plist = try Data(contentsOf: app.appendingPathComponent("Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let exe = info["CFBundleExecutable"] as? String, !exe.isEmpty, exe != ".", exe != "..", !exe.contains("/"),
              let bundle = info["CFBundleIdentifier"] as? String, !bundle.isEmpty else { throw fail("Missing app bundle metadata") }
        try checkExecutable(app.appendingPathComponent(exe))
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let entries = fm.enumerator(at: app, includingPropertiesForKeys: keys) else { throw fail("Cannot enumerate app") }
        let temporary = destination.appendingPathExtension("tmp")
        guard fm.createFile(atPath: temporary.path, contents: nil) else { throw fail("Cannot create IPA") }
        defer { try? fm.removeItem(at: temporary) }
        let out = try FileHandle(forWritingTo: temporary)
        defer { try? out.close() }
        var central = Data(), count: UInt16 = 0
        for case let file as URL in entries {
            let values = try file.resourceValues(forKeys: Set(keys))
            if values.isSymbolicLink == true { throw fail("Symlink not supported in IPA: " + file.lastPathComponent) }
            guard values.isRegularFile == true else { continue }
            let relative = String(file.path.dropFirst(app.path.count + 1))
            let name = Data(("Payload/" + app.lastPathComponent + "/" + relative).utf8)
            guard name.count <= Int(UInt16.max), count < UInt16.max,
                  let size = UInt32(exactly: values.fileSize ?? -1),
                  let offset = UInt32(exactly: try out.offset()) else { throw fail("ZIP32 size limit exceeded") }
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            var crc: UInt32 = 0xffffffff
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                for byte in chunk { crc = (crc >> 8) ^ crcTable[Int((crc ^ UInt32(byte)) & 255)] }
            }
            crc ^= 0xffffffff
            try input.seek(toOffset: 0)
            var local = Data()
            add(UInt32(0x04034b50), &local); add(UInt16(20), &local)
            add(UInt16(0x800), &local); add(UInt16(0), &local)
            add(UInt16(0), &local); add(UInt16(33), &local)
            add(crc, &local); add(size, &local); add(size, &local)
            add(UInt16(name.count), &local); add(UInt16(0), &local); local.append(name)
            try out.write(contentsOf: local)
            var copied: UInt64 = 0
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try out.write(contentsOf: chunk); copied += UInt64(chunk.count)
            }
            guard copied == UInt64(size) else { throw fail("App changed during packaging") }
            add(UInt32(0x02014b50), &central); add(UInt16(0x0314), &central); add(UInt16(20), &central)
            add(UInt16(0x800), &central); add(UInt16(0), &central); add(UInt16(0), &central); add(UInt16(33), &central)
            add(crc, &central); add(size, &central); add(size, &central); add(UInt16(name.count), &central)
            for _ in 0..<4 { add(UInt16(0), &central) }
            let permissions: UInt32 = relative == exe ? 0o100755 : 0o100644
            add(permissions << 16, &central); add(offset, &central); central.append(name)
            count += 1
        }
        guard count > 1, let centralOffset = UInt32(exactly: try out.offset()), let centralSize = UInt32(exactly: central.count),
              UInt64(centralOffset) + UInt64(centralSize) + 22 <= UInt64(UInt32.max) else { throw fail("Empty or oversized IPA") }
        try out.write(contentsOf: central)
        var end = Data()
        add(UInt32(0x06054b50), &end); add(UInt16(0), &end); add(UInt16(0), &end)
        add(count, &end); add(count, &end); add(centralSize, &end); add(centralOffset, &end); add(UInt16(0), &end)
        try out.write(contentsOf: end)
        try out.close()
        try fm.moveItem(at: temporary, to: destination)
    }
}
