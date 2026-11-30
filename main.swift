import Foundation
import CryptoKit

let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser
let config = home.appendingPathComponent(".config/airdrop-cli")
let inbox = home.appendingPathComponent("AirDrop")
let chunk = 512 * 1024

struct Header: Codable {
    let name: String
    let bytes: UInt64
}

struct Status: Codable {
    let error: String?
}

extension Stream {
    func sendMessage<T: Encodable>(_ message: T) throws {
        let data = try JSONEncoder().encode(message)
        guard data.count <= 8192 else { throw Failure("Control message too large") }
        var size = UInt32(data.count).bigEndian
        try write(withUnsafeBytes(of: &size) { Data($0) } + data)
    }

    func message<T: Decodable>(_ type: T.Type) throws -> T {
        let size = try readExactly(4).reduce(0) { $0 * 256 + Int($1) }
        guard (1...8192).contains(size) else { throw Failure("Invalid control message length") }
        return try JSONDecoder().decode(type, from: readExactly(size))
    }

    func checkStatus() throws {
        if let error = try message(Status.self).error { throw Failure("Receiver: " + error) }
    }
}

func validate(name: String) throws {
    guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
          !name.utf8.contains(0) else { throw Failure("Invalid filename") }
}

func sendFile(_ path: String, over stream: Stream) throws {
    let url = URL(fileURLWithPath: path)
    try validate(name: url.lastPathComponent)
    // O_NONBLOCK also prevents opening a named pipe from hanging the CLI.
    let fd = open(url.path, O_RDONLY | O_NONBLOCK)
    guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
        throw Failure("Expected a regular file: " + path)
    }
    let header = Header(name: url.lastPathComponent, bytes: UInt64(info.st_size))
    let start = ProcessInfo.processInfo.systemUptime
    try stream.sendMessage(header)
    try stream.checkStatus()
    var remaining = header.bytes
    var hash = SHA256()
    while remaining > 0 {
        let count = Int(min(UInt64(chunk), remaining))
        guard let data = try file.read(upToCount: count), !data.isEmpty else {
            throw Failure("Input shrank: " + path)
        }
        hash.update(data: data)
        try stream.write(data)
        remaining -= UInt64(data.count)
    }
    if let extra = try file.read(upToCount: 1), !extra.isEmpty { throw Failure("Input grew: " + path) }
    try stream.write(Data(hash.finalize()))
    try stream.checkStatus()
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    print(String(format: "%llu bytes in %.3f s (%.2f MB/s) via awdl0", header.bytes, elapsed,
                 Double(header.bytes) / elapsed / 1e6), header.name.debugDescription)
}

func receiveFile(over stream: Stream) throws {
    let header = try stream.message(Header.self)
    try validate(name: header.name)
    let target = inbox.appendingPathComponent(header.name)
    guard !fm.fileExists(atPath: target.path) else { throw Failure("File already exists: " + header.name) }
    let stage = inbox.appendingPathComponent(".airdrop-" + UUID().uuidString)
    let fd = open(stage.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
    guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    defer { unlink(stage.path) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    try stream.sendMessage(Status(error: nil))
    var remaining = header.bytes
    var hash = SHA256()
    while remaining > 0 {
        let data = try stream.read(upTo: Int(min(UInt64(chunk), remaining)))
        try file.write(contentsOf: data)
        hash.update(data: data)
        remaining -= UInt64(data.count)
    }
    guard try stream.readExactly(32) == Data(hash.finalize()) else { throw Failure("SHA-256 mismatch") }
    try file.synchronize()
    // link(2) publishes the verified file atomically and cannot replace an existing name.
    guard link(stage.path, target.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    try stream.sendMessage(Status(error: nil))
}

let usage = "Usage: airdrop send --to PEER FILE... | airdrop receive"
func run() throws {
    let args = Array(CommandLine.arguments.dropFirst())
    if args == ["--help"] || args == ["-h"] { print(usage); return }
    let receiving = args == ["receive"]
    guard receiving || (args.count >= 4 && Array(args.prefix(2)) == ["send", "--to"]) else {
        throw Failure(usage)
    }
    let key = try Data(contentsOf: config.appendingPathComponent("key"))
    guard key.count == 32 else { throw Failure("Pair key must be 32 bytes") }
    if receiving {
        let name = try String(contentsOf: config.appendingPathComponent("name"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try listen(name: name, key: key) { stream in
            do {
                let count = try stream.message(UInt32.self)
                for _ in 0..<count { try receiveFile(over: stream) }
            } catch {
                try? stream.sendMessage(Status(error: String(describing: error)))
                throw error
            }
        }
    } else {
        let peer = try String(contentsOf: config.appendingPathComponent("peer"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard args[2].lowercased() == peer.lowercased() else { throw Failure("Unpaired recipient: " + args[2]) }
        let files = args.dropFirst(3)
        let stream = try connect(to: peer, key: key)
        defer { stream.connection.cancel() }
        try stream.sendMessage(UInt32(files.count))
        for path in files { try sendFile(path, over: stream) }
    }
}

do { try run() }
catch { fputs("airdrop: \(error)\n", stderr); exit(1) }
