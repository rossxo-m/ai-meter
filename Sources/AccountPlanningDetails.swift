import SwiftUI

/// Explanations belong to a local disclosure; opening it leaves the prepared plot untouched.
struct AccountPlanningAssumptions: View {
  let scenario: AccountPlanningModel.Scenario
  let condensed: Bool
  @State private var expanded = false

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(
        scenario == .idle
          ? "Conditional forecast · gray is unknown usage"
          : "Measured pace retained · forecast is conditional"
      )
      .font(.system(size: 10)).foregroundStyle(.secondary)
      DisclosureGroup("How estimates work", isExpanded: $expanded) {
        VStack(alignment: .leading, spacing: 5) {
          Text(
            scenario == .idle
              ? "If unused since the last read, keep that reported usage until Now, then resume at the window's average pace. Signing out does not prove inactivity elsewhere."
              : "Historic cadence is retained at the last read. Faded forward areas use only the continuously supported interval."
          )
          Text(
            "Each account contributes its lowest main-limit remaining percentage divided by the fixed member count. Unverified providers keep an unknown share. Different accounts do not share an allowance; credits, bonuses and model limits are separate. Resets do not imply refills."
          )
          if condensed {
            Text(
              "Dense chart detail is condensed. Gaps and unsupported boundaries remain Unknown; event calculations keep their exact supported times."
            )
          }
        }.font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(
          horizontal: false, vertical: true)
      }.font(.system(size: 10))
    }
  }
}

/// Event selection owns only its detail cards; it cannot invalidate chart preparation.
struct AccountPlanningEvents: View {
    @Environment(\.hideAccountEmails) private var hideEmails
  let model: AccountPlanningModel
  let width: CGFloat
  @State private var selectedEvent: String?
  @State private var showModelCaps = false
  private var eventIndex: Int { model.events.firstIndex { $0.id == selectedEvent } ?? 0 }
  private var chosenEvent: AccountPlanningModel.Event? {
    model.events.isEmpty ? nil : model.events[eventIndex]
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      if model.events.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          Label("No supported exhaustion event", systemImage: "info.circle")
            .font(.system(size: 11, weight: .medium))
          Text("Gaps and unconfirmed resets stay Unknown.")
            .font(.system(size: 10)).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
          .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.035)))
      } else if width >= 600 {
        HStack(alignment: .top, spacing: 8) {
          nextEvent
          composition
        }
      } else {
        nextEvent
        composition
      }
      if !model.modelEvents.isEmpty {
        DisclosureGroup(
          "Separate model-cap events (\(model.modelEvents.count))", isExpanded: $showModelCaps
        ) {
          AccountPlanningModelEvents(events: model.modelEvents, width: width)
        }.font(.system(size: 10))
      }
    }.padding(.top, 5).accessibilityElement(children: .contain)
      .accessibilityLabel("Supported main-limit exhaustion events and remaining composition")
  }

  private var nextEvent: some View {
    VStack(alignment: .leading, spacing: 5) {
      Label("What runs out next", systemImage: "clock").font(.system(size: 11, weight: .semibold))
      if let event = chosenEvent {
        HStack(alignment: .top, spacing: 4) {
          Text("\(event.accountLabel) · \(event.limitLabel)").lineLimit(2)
          Spacer(minLength: 2)
          Text(event.time, style: .time).monospacedDigit()
        }.font(.system(size: 10)).frame(height: 30, alignment: .top)
        if model.events.count > 1 {
          HStack(spacing: 6) {
            Button("Previous") { moveEvent(-1) }.disabled(eventIndex == 0)
            Text("\(eventIndex + 1)/\(model.events.count)").monospacedDigit()
            Button("Next") { moveEvent(1) }.disabled(eventIndex + 1 >= model.events.count)
          }.font(.system(size: 10)).buttonStyle(.bordered)
        }
      } else {
        Text("No main-limit exhaustion established in supported forecasts")
          .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(
            horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
    }.frame(maxWidth: .infinity, alignment: .leading).frame(height: width < 400 ? 95 : 85)
      .padding(8).background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.035)))
  }

  private var composition: some View {
    VStack(alignment: .leading, spacing: 4) {
      Label("Remaining afterwards", systemImage: "list.bullet").font(
        .system(size: 11, weight: .semibold))
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 3) {
          if let event = chosenEvent {
            Text(event.time.formatted(date: .abbreviated, time: .shortened))
              .font(.system(size: 10)).foregroundStyle(.secondary)
            ForEach(event.composition) { item in
              HStack(alignment: .top, spacing: 5) {
                Text(AccountPrivacy.redact(item.label, hide: hideEmails)).lineLimit(2)
                Spacer(minLength: 2)
                Text(item.remaining.map { String(format: "%.0f%%", $0) } ?? "Unknown")
                  .monospacedDigit()
              }.font(.system(size: 10)).accessibilityElement(children: .combine)
            }
          } else {
            Text(
              "Remaining composition needs a supported exhaustion event. Gaps and unconfirmed resets stay Unknown."
            )
            .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(
              horizontal: false, vertical: true)
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }.frame(height: width < 400 ? 105 : 65)
    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
      .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.035)))
  }

  private func moveEvent(_ direction: Int) {
    guard !model.events.isEmpty else { return }
    let index = min(max(0, eventIndex + direction), model.events.count - 1)
    selectedEvent = model.events[index].id
  }
}
