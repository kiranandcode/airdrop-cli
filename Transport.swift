import Foundation
import Network
import Security

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private let serviceType = "_kairdrop._tcp"
private let queue = DispatchQueue(label: "airdrop.network")
private let cipher = tls_ciphersuite_t(rawValue: TLS_PSK_WITH_AES_128_GCM_SHA256)!

private func parameters(_ key: Data) -> NWParameters {
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
    sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
    sec_protocol_options_append_tls_ciphersuite(options, cipher)
    let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }
    let identity = Data("airdrop-cli-v1".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
    sec_protocol_options_add_pre_shared_key(options, secret as __DispatchData, identity as __DispatchData)
    let params = NWParameters(tls: tls)
    params.includePeerToPeer = true
    return params
}

// Network callbacks run on a separate serial queue. Bound every blocking operation.
private final class Reply<T> {
    private var result: Result<T, Error>?
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)

    func finish(_ value: Result<T, Error>) {
        lock.lock()
        defer { lock.unlock() }
        guard result == nil else { return }
        result = value
        signal.signal()
    }

    func wait(_ operation: String, seconds: Int = 60) throws -> T {
        guard signal.wait(timeout: .now() + .seconds(seconds)) == .success else {
            throw Failure("Timed out during " + operation)
        }
        lock.lock()
        defer { lock.unlock() }
        return try result!.get()
    }
}

func connect(to name: String, key: Data) throws -> Stream {
    let browser = NWBrowser(for: .bonjour(type: serviceType, domain: "local."), using: parameters(key))
    let found = Reply<(NWEndpoint, NWInterface)>()
    browser.stateUpdateHandler = {
        if case .failed(let error) = $0 { found.finish(.failure(error)) }
        if case .waiting(let error) = $0 { fputs("Bonjour waiting: \(error)\n", stderr) }
    }
    browser.browseResultsChangedHandler = { results, _ in
        for item in results {
            guard case let .service(instance, type, domain, _) = item.endpoint,
                  instance.lowercased() == name.lowercased(),
                  let awdl = item.interfaces.first(where: { $0.name == "awdl0" }) else { continue }
            found.finish(.success((.service(name: instance, type: type, domain: domain, interface: awdl), awdl)))
        }
    }
    browser.start(queue: queue)
    defer { browser.cancel() }
    let (endpoint, interface) = try found.wait("AWDL discovery of " + name, seconds: 30)
    browser.cancel()
    let params = parameters(key)
    params.requiredInterface = interface
    return try Stream(NWConnection(to: endpoint, using: params))
}

func listen(name: String, key: Data, handler: @escaping (Stream) throws -> Void) throws -> Never {
    let listener = try NWListener(using: parameters(key))
    listener.service = NWListener.Service(name: name, type: serviceType)
    listener.stateUpdateHandler = {
        if case .failed(let err) = $0 { fputs("Listener failed: \(err)\n", stderr); exit(1) }
    }
    let slots = DispatchSemaphore(value: 8)
    listener.newConnectionHandler = { connection in
        guard slots.wait(timeout: .now()) == .success else { connection.cancel(); return }
        DispatchQueue.global().async {
            defer { connection.cancel(); slots.signal() }
            do { try handler(Stream(connection)) }
            catch { fputs("Receive failed: \(error)\n", stderr) }
        }
    }
    listener.start(queue: queue)
    withExtendedLifetime(listener) { dispatchMain() }
}

final class Stream {
    let connection: NWConnection

    init(_ connection: NWConnection) throws {
        self.connection = connection
        let ready = Reply<Void>()
        connection.stateUpdateHandler = {
            switch $0 {
            case .ready: ready.finish(.success(()))
            case .failed(let error): ready.finish(.failure(error))
            case .cancelled: ready.finish(.failure(Failure("Connection cancelled")))
            default: break
            }
        }
        connection.start(queue: queue)
        do {
            try ready.wait("TLS connection", seconds: 30)
            guard case let .hostPort(.ipv6(address), _)? = connection.currentPath?.remoteEndpoint,
                  address.isLinkLocal, address.interface?.name == "awdl0" else {
                throw Failure("Peer is outside awdl0")
            }
            guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
                  sec_protocol_metadata_get_negotiated_tls_ciphersuite(metadata.securityProtocolMetadata) == cipher else {
                throw Failure("Peer did not negotiate paired TLS")
            }
        } catch {
            connection.cancel()
            throw error
        }
    }

    func write(_ bytes: Data) throws {
        let sent = Reply<Void>()
        connection.send(content: bytes, completion: .contentProcessed { error in
            if let error = error { sent.finish(.failure(error)) }
            else { sent.finish(.success(())) }
        })
        try sent.wait("socket write")
    }

    func read(upTo count: Int) throws -> Data {
        let read = Reply<Data>()
        connection.receive(minimumIncompleteLength: 1, maximumLength: count) { data, _, _, err in
            if let data = data, !data.isEmpty { read.finish(.success(data)) }
            else { read.finish(.failure(err as Error? ?? Failure("Unexpected end of stream"))) }
        }
        return try read.wait("socket read")
    }

    func readExactly(_ count: Int) throws -> Data {
        var data = Data()
        while data.count < count { data.append(try read(upTo: count - data.count)) }
        return data
    }
}
