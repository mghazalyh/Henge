// Henge: builds CommandLine.arguments for Swift tools that run inside Henge.
// libswiftCore reads the app's own argv, so tl_tool.h sends the tool's
// CommandLine.arguments getter here with the tool's own argc/argv.
@_cdecl("henge_tool_swift_args")
public func hengeToolSwiftArgs(_ argc: Int32, _ argv: UnsafePointer<UnsafePointer<CChar>?>?) -> UnsafeMutableRawPointer {
    var a: [String] = []
    if let argv = argv {
        for i in 0..<Int(max(argc, 0)) { if let s = argv[i] { a.append(String(cString: s)) } }
    }
    // Hand one retained array buffer to the caller, who owns it (+1) like the real getter.
    let box = UnsafeMutablePointer<[String]>.allocate(capacity: 1)
    box.initialize(to: a)
    let raw = UnsafeRawPointer(box).load(as: UnsafeMutableRawPointer.self)
    box.deallocate()
    return raw
}

@_silgen_name("henge_tool_read_line") public func hengeToolReadLine(strippingNewline: Bool) -> String? {
    var bytes: [UInt8] = []
    var c: CChar = 0
    while hengeSwiftToolStreamRead(&c, 1) == 1 {
        bytes.append(UInt8(bitPattern: c))
        if c == 10 { break }
    }
    if bytes.isEmpty { return nil }
    if strippingNewline, bytes.last == 10 {
        bytes.removeLast()
        if bytes.last == 13 { bytes.removeLast() }
    }
    return String(decoding: bytes, as: UTF8.self)
}
@_silgen_name("tl_tool_stream_read") private func hengeSwiftToolStreamRead(_ buffer: UnsafeMutablePointer<CChar>, _ count: Int) -> Int
