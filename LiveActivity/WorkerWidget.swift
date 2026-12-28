import ActivityKit
import WidgetKit
import SwiftUI

@main
struct WorkerWidgets: WidgetBundle {
  var body: some Widget { WorkerWidget() }
}

struct WorkerWidget: Widget {
  typealias State = WorkerAttributes.ContentState

  private func heading(_ state: State, stale: Bool) -> String {
    if state.holding { return "Paused · Open to resume" }
    return stale ? "Waiting for update" : "Upscaling"
  }

  private func lanes(_ state: State) -> some View {
    VStack(spacing: 8) {
      ForEach(state.lanes, id: \.label) { lane in
        HStack(spacing: 10) {
          Text(lane.label).font(.subheadline.bold()).frame(width: 40, alignment: .leading)
          ProgressView(value: Double(lane.percent), total: 100)
            .tint(lane.label == "GPU" ? .cyan : .mint)
          Text("\(lane.percent)%").frame(width: 42, alignment: .trailing)
          Text("\(lane.completed) done").foregroundStyle(.secondary)
        }.font(.caption.monospacedDigit())
      }
    }
  }

  var body: some WidgetConfiguration {
    ActivityConfiguration(for: WorkerAttributes.self) { context in
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Label("UpscaylWorker", systemImage: "arrow.up.left.and.arrow.down.right")
            .font(.headline)
          Spacer()
          Text(heading(context.state, stale: context.isStale)).font(.caption)
        }
        lanes(context.state)
        Text("Current frame  ·  Completed images per active worker")
          .font(.caption2).foregroundStyle(.secondary)
      }.padding().foregroundStyle(.white).activityBackgroundTint(.black.opacity(0.86))
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          Text("UpscaylWorker").font(.headline).foregroundStyle(.mint)
        }
        DynamicIslandExpandedRegion(.trailing) {
          Text(heading(context.state, stale: context.isStale)).font(.caption)
        }
        DynamicIslandExpandedRegion(.bottom) {
          lanes(context.state).padding(.vertical, 6)
        }
      } compactLeading: {
        Image(systemName: context.state.holding ? "pause.fill" : "arrow.up.left.and.arrow.down.right")
          .foregroundStyle(.mint)
      } compactTrailing: {
        Text(context.state.count, format: .number.notation(.compactName)).monospacedDigit()
      } minimal: {
        Image(systemName: context.state.holding ? "pause.fill" : "arrow.up.left.and.arrow.down.right")
          .foregroundStyle(.mint)
      }
    }
  }
}
