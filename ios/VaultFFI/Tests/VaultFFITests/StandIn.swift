// SPDX-License-Identifier: MIT
import Foundation
import Network

/// The browser side of a pairing: vault-client/examples/browser_stand_in.rs, which CI
/// runs on the Mac (`browser_stand_in 47100 47101`). The simulator shares its loopback.
///
/// Plain HTTP over `NWConnection`: no App Transport Security exception is needed.
struct StandIn: Sendable {
  struct Failure: Error {
    let path: String
    let status: Int
    let body: String
  }

  private static let port: NWEndpoint.Port = 47101
  private let queue = DispatchQueue(label: "stand-in")

  /// Status and body of `GET path`.
  func get(_ path: String) async throws -> (Int, String) {
    let connection = NWConnection(host: "127.0.0.1", port: Self.port, using: .tcp)
    defer { connection.cancel() }
    try await connect(connection)
    let request = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
    try await send(Data(request.utf8), on: connection)
    var reply = Data()
    while let chunk = try await receive(on: connection) { reply.append(chunk) }

    guard let headEnd = reply.range(of: Data("\r\n\r\n".utf8)) else {
      throw Failure(path: path, status: 0, body: "no HTTP response")
    }
    let head = String(decoding: reply[..<headEnd.lowerBound], as: UTF8.self)
    let status = head.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
    return (status, String(decoding: reply[headEnd.upperBound...], as: UTF8.self))
  }

  /// The body of `GET path`; throws unless the status is 200.
  func ok(_ path: String) async throws -> String {
    let (status, body) = try await get(path)
    guard status == 200 else { throw Failure(path: path, status: status, body: body) }
    return body
  }

  /// A new pairing of the test vaults' app; returns the text of its QR code.
  func pair() async throws -> String {
    try await ok("/pair?app=todo&origin=https%3A%2F%2Ftodo.example&device=Stand-in+Browser")
  }

  /// Waits until the browser's session is `state`; returns it, with the reason if closed.
  func reached(_ state: String) async throws -> String {
    try await ok("/state?until=\(state)&timeout_ms=10000")
  }

  private func connect(_ connection: NWConnection) async throws {
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
      let first = FirstResult(done)
      connection.stateUpdateHandler = { state in
        switch state {
        case .ready: first.finish(.success(()))
        // Waiting: nothing listens there.
        case .waiting(let error), .failed(let error): first.finish(.failure(error))
        default: break
        }
      }
      connection.start(queue: queue)
    }
  }

  private func send(_ data: Data, on connection: NWConnection) async throws {
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
      connection.send(
        content: data,
        completion: .contentProcessed { error in
          if let error { done.resume(throwing: error) } else { done.resume() }
        })
    }
  }

  /// The next bytes; nil at the end.
  private func receive(on connection: NWConnection) async throws -> Data? {
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data?, any Error>) in
      connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, error in
        // The last bytes and the end can come together: the next call reports the end.
        if let data, !data.isEmpty {
          done.resume(returning: data)
        } else if let error {
          done.resume(throwing: error)
        } else {
          done.resume(returning: nil)
        }
      }
    }
  }
}
