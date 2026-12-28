import ActivityKit
import Foundation

@MainActor
final class WorkerActivity {
  private var requested = false
  private var lastUpdate = Date.distantPast
  private var pending: Task<Void, Never>?

  init() {
    // A previous process may have ended while an activity was still visible.
    if #available(iOS 16.2, macOS 27.3, *) {
      for old in Activity<WorkerAttributes>.activities {
        Task { await old.end(nil, dismissalPolicy: .immediate) }
      }
    }
  }

  func sync(_ slots: [Model.WorkerSlot], holding: Bool, force: Bool = false) throws {
    guard #available(iOS 16.2, macOS 27.3, *) else { return }
    if slots.isEmpty {
      requested = false
      pending?.cancel()
      for active in Activity<WorkerAttributes>.activities {
        Task { await active.end(nil, dismissalPolicy: .immediate) }
      }
      return
    }
    guard ActivityAuthorizationInfo().areActivitiesEnabled,
      force || Date().timeIntervalSince(lastUpdate) >= 5 else { return }
    lastUpdate = Date()
    let lanes = slots.map { slot -> WorkerAttributes.Lane in
      let metrics = slot.control.snapshot
      return .init(label: slot.label, completed: metrics.completed,
                   percent: Int(min(1, max(0, metrics.frameProgress)) * 100))
    }
    let state = WorkerAttributes.ContentState(lanes: lanes, holding: holding)
    let content = ActivityContent(state: state, staleDate: holding ? nil : Date().addingTimeInterval(90))
    if !requested {
      guard !holding else { return }
      requested = true
      _ = try Activity.request(attributes: WorkerAttributes(), content: content, pushType: nil)
    } else if let active = Activity<WorkerAttributes>.activities.first(where: {
      $0.activityState == .active || $0.activityState == .stale
    }) {
      pending?.cancel()
      pending = Task {
        guard !Task.isCancelled else { return }
        await active.update(content)
      }
    }
  }
}
