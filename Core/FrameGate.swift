import Foundation

/// Holds frame work while the app is not allowed to use the GPU.
///
/// iOS revokes GPU access when an app moves to the background. Closing the gate keeps the
/// worker from starting another frame, and lets a frame that was refused because of the
/// revocation be retried once the app is in the foreground again instead of failing the job.
final class FrameGate: @unchecked Sendable {
  private let lock = NSLock()
  private var closed = false
  private var generation = 0
  private var waiters = [CheckedContinuation<Void, Never>]()

  var isClosed: Bool {
    lock.withLock { closed }
  }

  /// Counts every closure so work can tell that the gate closed (and perhaps reopened)
  /// while it was running.
  var closureGeneration: Int {
    lock.withLock { generation }
  }

  func close() {
    lock.withLock {
      guard !closed else { return }
      closed = true
      generation &+= 1
    }
  }

  func open() {
    let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
      closed = false
      let pending = waiters
      waiters.removeAll()
      return pending
    }
    for waiter in pending { waiter.resume() }
  }

  /// Suspends until the gate is open. Returns immediately when it is already open.
  func waitUntilOpen() async {
    if !isClosed { return }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let resumeNow = lock.withLock { () -> Bool in
        if closed {
          waiters.append(continuation)
          return false
        }
        return true
      }
      if resumeNow { continuation.resume() }
    }
  }
}
