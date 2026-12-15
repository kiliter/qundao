import Foundation
import QundaoCore
import SwiftUI

// MARK: - Shared P5 Date & Time Wheel Popover (Midnight-Safe & Value-Bound)

/// 待办事项（快速新建栏、详情检查器）与邮件待办（自定义提醒时间）共用的 P5 风格月历 + 双滚轮时间选择器。
struct P5DateTimeWheelPopover: View {
  let initialDate: Date?
  let initialHasTime: Bool
  let initialHour: Int
  let initialMinute: Int
  let onConfirm: (Date?, Bool, Int, Int) -> Void
  let onClear: () -> Void
  let onCancel: () -> Void

  @State private var draftDate: Date?
  @State private var draftHasTime: Bool
  @State private var draftHour: Int
  @State private var draftMinute: Int
  @State private var displayedMonth: Date
  @State private var timeInputText: String
  @State private var dayRefreshToken: Int = 0

  static var mondayFirstCalendar: Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = .autoupdatingCurrent
    cal.firstWeekday = 2
    return cal
  }

  init(
    initialDate: Date?,
    initialHasTime: Bool,
    initialHour: Int,
    initialMinute: Int,
    onConfirm: @escaping (Date?, Bool, Int, Int) -> Void,
    onClear: @escaping () -> Void,
    onCancel: @escaping () -> Void
  ) {
    self.initialDate = initialDate
    self.initialHasTime = initialHasTime
    self.initialHour = initialHour
    self.initialMinute = initialMinute
    self.onConfirm = onConfirm
    self.onClear = onClear
    self.onCancel = onCancel

    let cal = Self.mondayFirstCalendar
    let seedDate = initialDate ?? Date()
    let initialText = initialHasTime ? String(format: "%02d:%02d", initialHour, initialMinute) : ""
    _draftDate = State(initialValue: initialDate ?? cal.startOfDay(for: Date()))
    _draftHasTime = State(initialValue: initialHasTime)
    _draftHour = State(initialValue: initialHour)
    _draftMinute = State(initialValue: initialMinute)
    _displayedMonth = State(initialValue: seedDate)
    _timeInputText = State(initialValue: initialText)
  }

  private var summaryText: String {
    _ = dayRefreshToken
    return ReminderItem.formatFriendlyDateTime(
      dueDate: draftDate,
      hasTime: draftHasTime,
      hour: draftHour,
      minute: draftMinute
    )
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("选择提醒时间")
          .font(.system(size: 13, weight: .black))
          .foregroundStyle(.white)
        Spacer()
        Text(summaryText)
          .font(.system(size: 10.5, weight: .heavy))
          .foregroundStyle(.white)
          .padding(.horizontal, 7)
          .padding(.vertical, 2)
          .background(P5.red)
          .lineLimit(1)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 9)
      .background(P5.ink)

      HStack(alignment: .top, spacing: 10) {
        P5MonthCalendarGridView(
          displayedMonth: $displayedMonth,
          draftDate: $draftDate,
          dayRefreshToken: dayRefreshToken
        )
        .frame(width: 214)

        P5TimeWheelPaneView(
          draftDate: $draftDate,
          draftHasTime: $draftHasTime,
          draftHour: $draftHour,
          draftMinute: $draftMinute,
          timeInputText: $timeInputText
        )
        .frame(width: 154)
      }
      .padding(11)
      .background(P5.mainPaper)

      Rectangle().fill(P5WorkPalette.line).frame(height: 1)

      HStack {
        Button("清除", action: onClear)
          .buttonStyle(.plain)
          .font(.system(size: 11.5, weight: .bold))
          .foregroundStyle(P5.red)
          .padding(.horizontal, 10)
          .padding(.vertical, 5)
          .background(P5WorkPalette.redSoft)
          .overlay(Rectangle().stroke(P5.red, lineWidth: 1))

        Spacer()

        Button("取消", action: onCancel)
          .buttonStyle(.plain)
          .font(.system(size: 11.5, weight: .bold))
          .foregroundStyle(P5.ink)
          .padding(.horizontal, 10)
          .padding(.vertical, 5)
          .background(Color.white)
          .overlay(Rectangle().stroke(P5WorkPalette.border, lineWidth: 1))

        Button("确定") {
          if let parsed = FastTimeParser.parse(timeInputText) {
            if draftDate == nil {
              draftDate = Self.mondayFirstCalendar.startOfDay(for: Date())
            }
            draftHasTime = true
            draftHour = parsed.hour
            draftMinute = parsed.minute
          }
          onConfirm(draftDate, draftHasTime, draftHour, draftMinute)
        }
        .buttonStyle(.plain)
        .font(.system(size: 11.5, weight: .black))
        .foregroundStyle(.white)
        .padding(.horizontal, 13)
        .padding(.vertical, 5)
        .background(P5.ink)
        .overlay(Rectangle().stroke(P5.ink, lineWidth: 1))
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 9)
      .background(P5WorkPalette.sidebarPaper)
    }
    .frame(width: 400)
    .overlay(Rectangle().stroke(P5.ink, lineWidth: 1.5))
    .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
      dayRefreshToken &+= 1
    }
  }
}

private struct P5TimeWheelPaneView: View {
  @Binding var draftDate: Date?
  @Binding var draftHasTime: Bool
  @Binding var draftHour: Int
  @Binding var draftMinute: Int
  @Binding var timeInputText: String

  private static let minuteOptions = [0, 5, 10, 15, 20, 25, 30, 35, 40, 45, 50, 55]
  private static let hourStrings = (0..<24).map { String(format: "%02d", $0) }
  private static let minuteStrings = minuteOptions.map { String(format: "%02d", $0) }

  var body: some View {
    VStack(spacing: 6) {
      HStack(spacing: 6) {
        Toggle(
          isOn: Binding(
            get: { draftHasTime },
            set: { enabled in
              draftHasTime = enabled
              if enabled {
                if draftDate == nil {
                  draftDate = P5DateTimeWheelPopover.mondayFirstCalendar.startOfDay(for: Date())
                }
                timeInputText = String(format: "%02d:%02d", draftHour, draftMinute)
              } else {
                timeInputText = ""
              }
            }
          )
        ) {
          Text("时间")
            .font(.system(size: 11.5, weight: .bold))
            .foregroundStyle(P5.ink)
        }
        .toggleStyle(.checkbox)

        Spacer()

        TextField("14:30", text: $timeInputText)
          .textFieldStyle(.plain)
          .font(P5WorkPalette.mono(11.5, weight: .bold))
          .multilineTextAlignment(.center)
          .frame(width: 68, height: 22)
          .background(P5WorkPalette.fieldPaper)
          .overlay(Rectangle().stroke(P5WorkPalette.border, lineWidth: 1))
          .onSubmit {
            commitFastTimeIfValid()
          }
          .help("支持直输 14:30 或 1430")
      }

      HStack(spacing: 5) {
        Text("时")
          .font(.system(size: 10, weight: .bold))
          .foregroundStyle(P5WorkPalette.muted)
          .frame(maxWidth: .infinity)
        Text("分")
          .font(.system(size: 10, weight: .bold))
          .foregroundStyle(P5WorkPalette.muted)
          .frame(maxWidth: .infinity)
      }

      HStack(spacing: 5) {
        ScrollViewReader { proxy in
          ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 1.5) {
              ForEach(0..<24, id: \.self) { h in
                let active = draftHasTime && draftHour == h
                Button {
                  selectHour(h)
                } label: {
                  Text(Self.hourStrings[h])
                    .font(P5WorkPalette.mono(11.5, weight: active ? .black : .medium))
                    .foregroundStyle(active ? Color.white : P5.ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: 22)
                    .background(active ? P5.red : Color.clear)
                }
                .buttonStyle(.plain)
                .id("h-\(h)")
              }
            }
            .padding(3)
          }
          .frame(height: 168)
          .background(P5WorkPalette.fieldPaper)
          .overlay(Rectangle().stroke(P5WorkPalette.line, lineWidth: 1))
          .onAppear {
            DispatchQueue.main.async {
              proxy.scrollTo("h-\(draftHour)", anchor: .center)
            }
          }
        }

        ScrollViewReader { proxy in
          ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 1.5) {
              ForEach(Array(Self.minuteOptions.enumerated()), id: \.element) { idx, m in
                let active = draftHasTime && draftMinute == m
                Button {
                  selectMinute(m)
                } label: {
                  Text(Self.minuteStrings[idx])
                    .font(P5WorkPalette.mono(11.5, weight: active ? .black : .medium))
                    .foregroundStyle(active ? Color.white : P5.ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: 22)
                    .background(active ? P5.red : Color.clear)
                }
                .buttonStyle(.plain)
                .id("m-\(m)")
              }
            }
            .padding(3)
          }
          .frame(height: 168)
          .background(P5WorkPalette.fieldPaper)
          .overlay(Rectangle().stroke(P5WorkPalette.line, lineWidth: 1))
          .onAppear {
            let nearest = nearestMinuteSlot(draftMinute)
            DispatchQueue.main.async {
              proxy.scrollTo("m-\(nearest)", anchor: .center)
            }
          }
        }
      }
    }
    .padding(7)
    .background(Color.white)
    .overlay(Rectangle().stroke(P5WorkPalette.border, lineWidth: 1))
  }

  private func selectHour(_ h: Int) {
    if draftDate == nil {
      draftDate = P5DateTimeWheelPopover.mondayFirstCalendar.startOfDay(for: Date())
    }
    draftHasTime = true
    draftHour = h
    timeInputText = String(format: "%02d:%02d", draftHour, draftMinute)
  }

  private func selectMinute(_ m: Int) {
    if draftDate == nil {
      draftDate = P5DateTimeWheelPopover.mondayFirstCalendar.startOfDay(for: Date())
    }
    draftHasTime = true
    draftMinute = m
    timeInputText = String(format: "%02d:%02d", draftHour, draftMinute)
  }

  private func commitFastTimeIfValid() {
    if let parsed = FastTimeParser.parse(timeInputText) {
      if draftDate == nil {
        draftDate = P5DateTimeWheelPopover.mondayFirstCalendar.startOfDay(for: Date())
      }
      draftHasTime = true
      draftHour = parsed.hour
      draftMinute = parsed.minute
      timeInputText = String(format: "%02d:%02d", parsed.hour, parsed.minute)
    }
  }

  private func nearestMinuteSlot(_ m: Int) -> Int {
    Self.minuteOptions.min(by: { abs($0 - m) < abs($1 - m) }) ?? 0
  }
}

private struct P5MonthCalendarGridView: View {
  @Binding var displayedMonth: Date
  @Binding var draftDate: Date?
  let dayRefreshToken: Int

  private static let weekdays = ["一", "二", "三", "四", "五", "六", "日"]
  private static let gridCols = Array(repeating: GridItem(.flexible(), spacing: 2), count: 7)

  private struct CalendarCell: Identifiable {
    var id: Date { date }
    let date: Date
    let day: Int
    let isToday: Bool
    let isCurrentMonth: Bool
  }

  var body: some View {
    let cal = P5DateTimeWheelPopover.mondayFirstCalendar
    let _ = dayRefreshToken
    let grid = Self.buildGrid(for: displayedMonth, calendar: cal, now: Date())
    let selectedDay = draftDate.map { cal.startOfDay(for: $0) }

    VStack(spacing: 6) {
      HStack {
        Text(grid.title)
          .font(.system(size: 11.5, weight: .black))
          .foregroundStyle(P5.ink)
        Spacer()
        HStack(spacing: 3) {
          navButton("chevron.left") { shiftMonth(-1, calendar: cal) }
          Button("今") {
            let today = cal.startOfDay(for: Date())
            draftDate = today
            displayedMonth = today
          }
          .buttonStyle(.plain)
          .font(.system(size: 10.5, weight: .bold))
          .foregroundStyle(P5.ink)
          .frame(width: 22, height: 20)
          .background(P5WorkPalette.fieldPaper)
          .overlay(Rectangle().stroke(P5WorkPalette.border, lineWidth: 1))
          navButton("chevron.right") { shiftMonth(1, calendar: cal) }
        }
      }

      HStack(spacing: 2) {
        ForEach(Self.weekdays, id: \.self) { wd in
          Text(wd)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(P5WorkPalette.muted)
            .frame(maxWidth: .infinity)
            .frame(height: 16)
        }
      }

      LazyVGrid(columns: Self.gridCols, spacing: 2) {
        ForEach(grid.cells) { cell in
          let isSelected = selectedDay == cell.date

          Button {
            draftDate = cell.date
            if !cell.isCurrentMonth {
              displayedMonth = cell.date
            }
          } label: {
            Text("\(cell.day)")
              .font(P5WorkPalette.mono(11, weight: (isSelected || cell.isToday) ? .black : .medium))
              .foregroundStyle(
                isSelected
                  ? Color.white
                  : (cell.isToday ? P5.red : (cell.isCurrentMonth ? P5.ink : P5WorkPalette.muted.opacity(0.45)))
              )
              .frame(maxWidth: .infinity)
              .frame(height: 24)
              .background(isSelected ? P5.ink : Color.clear)
              .overlay(
                Rectangle().stroke(cell.isToday && !isSelected ? P5.red : Color.clear, lineWidth: 1.2)
              )
          }
          .buttonStyle(.plain)
        }
      }
    }
    .padding(8)
    .background(Color.white)
    .overlay(Rectangle().stroke(P5WorkPalette.border, lineWidth: 1))
  }

  private func navButton(_ symbol: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 9.5, weight: .bold))
        .foregroundStyle(P5.ink)
        .frame(width: 20, height: 20)
        .background(P5WorkPalette.fieldPaper)
        .overlay(Rectangle().stroke(P5WorkPalette.border, lineWidth: 1))
    }
    .buttonStyle(.plain)
  }

  private func shiftMonth(_ delta: Int, calendar: Calendar) {
    if let next = calendar.date(byAdding: .month, value: delta, to: displayedMonth) {
      displayedMonth = next
    }
  }

  private static func buildGrid(
    for monthDate: Date,
    calendar: Calendar,
    now: Date
  ) -> (title: String, cells: [CalendarCell]) {
    let comps = calendar.dateComponents([.year, .month], from: monthDate)
    let fallbackYear = calendar.component(.year, from: now)
    let title = "\(comps.year ?? fallbackYear)年 \(comps.month ?? 1)月"

    guard let monthInterval = calendar.dateInterval(of: .month, for: monthDate) else {
      return (title, [])
    }
    let firstOfMonth = monthInterval.start
    let weekday = calendar.component(.weekday, from: firstOfMonth)
    let startOffset = (weekday + 5) % 7
    guard let gridStart = calendar.date(byAdding: .day, value: -startOffset, to: firstOfMonth) else {
      return (title, [])
    }
    let targetMonth = comps.month ?? calendar.component(.month, from: monthDate)
    let todayStart = calendar.startOfDay(for: now)

    let builtCells: [CalendarCell] = (0..<42).compactMap { idx in
      guard let rawDate = calendar.date(byAdding: .day, value: idx, to: gridStart) else { return nil }
      let d = calendar.startOfDay(for: rawDate)
      let dayComps = calendar.dateComponents([.month, .day], from: d)
      return CalendarCell(
        date: d,
        day: dayComps.day ?? 1,
        isToday: d == todayStart,
        isCurrentMonth: dayComps.month == targetMonth
      )
    }
    return (title, builtCells)
  }
}
