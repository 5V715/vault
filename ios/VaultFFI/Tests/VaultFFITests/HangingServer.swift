// SPDX-License-Identifier: MIT
import Foundation
import Network
import XCTest

/// A server on 127.0.0.1 that accepts connections and never answers.
final class HangingServer: @unchecked Sendable {
  let url: String
  private let listener: NWListener
  private let connections: Connections

  /// Connections stay open as long as someone holds them.
  private final class Connections: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [NWConnection] = []

    var isEmpty: Bool { lock.withLock { all.isEmpty } }

    func add(_ connection: NWConnection) { lock.withLock { all.append(connection) } }

    func cancelAll() {
      for connection in lock.withLock({ all }) { connection.cancel() }
    }
  }

  static func start() async throws -> HangingServer {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    let connections = Connections()
    let queue = DispatchQueue(label: "hanging-server")
    listener.newConnectionHandler = { connection in
      connections.add(connection)
      connection.start(queue: queue)
    }
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
      let first = FirstResult(done)
      listener.stateUpdateHandler = { state in
        switch state {
        case .ready: first.finish(.success(()))
        case .waiting(let error), .failed(let error): first.finish(.failure(error))
        default: break
        }
      }
      listener.start(queue: queue)
    }
    let port = try XCTUnwrap(listener.port)
    return HangingServer(
      url: "http://127.0.0.1:\(port.rawValue)/dav", listener: listener, connections: connections)
  }

  private init(url: String, listener: NWListener, connections: Connections) {
    self.url = url
    self.listener = listener
    self.connections = connections
  }

  /// Returns once a client has connected; fails the test after 10 s.
  func accepted() async {
    do {
      try await eventually("a connection") { !self.connections.isEmpty }
    } catch {
      XCTFail("no client connected: \(error)")
    }
  }

  func stop() {
    listener.cancel()
    connections.cancelAll()
  }
}
