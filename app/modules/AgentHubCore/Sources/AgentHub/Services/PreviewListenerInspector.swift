import Darwin
import Foundation

struct PreviewListenerIdentity: Equatable, Sendable {
  let owner: ProcessTree.Identity
  let socketsByDescriptor: [Int32: UInt64]
  let acceptsIPv4: Bool
  let workingDirectory: String?

  var sockets: Set<UInt64> { Set(socketsByDescriptor.values) }
}

protocol PreviewListenerInspecting: Sendable {
  func listener(on port: Int) async -> PreviewListenerIdentity?
  @MainActor func isCurrent(_ listener: PreviewListenerIdentity) -> Bool
  @MainActor func hasExited(_ owner: ProcessTree.Identity) -> Bool
}

/// Inspection is local and read-only. An uninspectable or shared listener remains unknown.
actor DarwinPreviewListenerInspector: PreviewListenerInspecting {
  func listener(on port: Int) -> PreviewListenerIdentity? {
    guard let first = observeListener(port), observeListener(port) == first else { return nil }
    return first
  }

  nonisolated func isCurrent(_ listener: PreviewListenerIdentity) -> Bool {
    guard Self.sockets(for: listener.owner, descriptors: listener.socketsByDescriptor.keys) == listener.socketsByDescriptor
    else { return false }
    return listener.workingDirectory == nil || Self.workingDirectory(for: listener.owner) == listener.workingDirectory
  }

  nonisolated func hasExited(_ owner: ProcessTree.Identity) -> Bool {
    if let current = ProcessTree.identity(for: owner.pid) { return current != owner }
    return getpgid(owner.pid) == -1 && errno == ESRCH
  }

  private func observeListener(_ port: Int) -> PreviewListenerIdentity? {
    guard let output = listingListeners(port),
      let listener = Self.loopbackListener(in: output, port: port),
      let owner = ProcessTree.identity(for: listener.pid),
      let sockets = Self.sockets(for: owner, descriptors: listener.descriptors)
    else { return nil }

    return PreviewListenerIdentity(owner: owner, socketsByDescriptor: sockets,
      acceptsIPv4: listener.acceptsIPv4, workingDirectory: Self.workingDirectory(for: owner))
  }

  private static func workingDirectory(for owner: ProcessTree.Identity) -> String? {
    guard ProcessTree.identity(for: owner.pid) == owner else { return nil }
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    guard proc_pidinfo(owner.pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size,
      ProcessTree.identity(for: owner.pid) == owner else { return nil }
    return withUnsafePointer(to: &info.pvi_cdir.vip_path) { pointer in
      pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
        guard $0.pointee != 0 else { return nil }
        return String(validatingUTF8: $0)
      }
    }
  }

  private static func sockets(for owner: ProcessTree.Identity, descriptors: some Sequence<Int32>) -> [Int32: UInt64]? {
    guard ProcessTree.identity(for: owner.pid) == owner else { return nil }
    var sockets: [Int32: UInt64] = [:]
    for descriptor in descriptors {
      var info = socket_fdinfo()
      let size = Int32(MemoryLayout<socket_fdinfo>.size)
      guard proc_pidfdinfo(owner.pid, descriptor, PROC_PIDFDSOCKETINFO, &info, size) == size,
        info.psi.soi_so != 0 else { return nil }
      sockets[descriptor] = info.psi.soi_so
    }
    guard ProcessTree.identity(for: owner.pid) == owner else { return nil }
    return sockets
  }

  private func listingListeners(_ port: Int) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
    process.arguments = ["-nP", "-S2", "-a", "-iTCP:\(port)", "-sTCP:LISTEN", "-F0pftn"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
      let data = pipe.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else { return nil }
      return String(data: data, encoding: .utf8)
    } catch {
      return nil
    }
  }

  /// `lsof -F0` outputs NUL-terminated fields with newlines between records.
  static func loopbackListener(in output: String, port: Int) -> (pid: pid_t, descriptors: Set<Int32>, acceptsIPv4: Bool)? {
    let ipv4 = Set(["0.0.0.0", "127.0.0.1", "[::ffff:127.0.0.1]"].map { "\($0):\(port)" })
    let wildcard = "*:\(port)"
    let endpoints = ipv4.union([wildcard, "[::]:\(port)", "[::1]:\(port)"])
    var pid: pid_t?
    var descriptor: Int32?
    var descriptorType: String?
    var owner: pid_t?
    var descriptors: Set<Int32> = []
    var acceptsIPv4 = false
    for rawField in output.split(separator: "\0") {
      let field = rawField.drop(while: \.isNewline)
      let value = field.dropFirst()
      switch field.first {
      case "p":
        pid = pid_t(value)
        descriptor = nil
        descriptorType = nil
      case "f":
        descriptor = Int32(value)
        descriptorType = nil
      case "t":
        descriptorType = String(value)
      case "n" where endpoints.contains(String(value)):
        guard let pid, pid > 1, let descriptor, descriptor >= 0,
          owner == nil || owner == pid else { return nil }
        owner = pid
        descriptors.insert(descriptor)
        let endpoint = String(value)
        acceptsIPv4 = acceptsIPv4 || ipv4.contains(endpoint) || (endpoint == wildcard && descriptorType == "IPv4")
      default:
        break
      }
    }
    guard let owner else { return nil }
    return (owner, descriptors, acceptsIPv4)
  }
}
