import Foundation
import XCTest
@testable import QundaoCore

final class ReminderTimeInferrerTests: XCTestCase {
  private let cal = ReminderItem.gregorianCalendar

  private func makeDate(_ year: Int, _ month: Int, _ day: Int, hour: Int = 9, minute: Int = 0) -> Date {
    var comps = DateComponents()
    comps.calendar = cal
    comps.timeZone = cal.timeZone
    comps.year = year
    comps.month = month
    comps.day = day
    comps.hour = hour
    comps.minute = minute
    return cal.date(from: comps)!
  }

  func testAIPriorityOverTextRule() {
    let ref = makeDate(2026, 12, 15, hour: 9, minute: 30)
    let result = ReminderTimeInferrer.infer(
      dueDateISO: "2026-12-15",
      dueTimeHHMM: "16:00",
      fallbackTexts: ["请于明天上午参会"],
      referenceDate: ref,
      calendar: cal
    )
    XCTAssertEqual(result?.source, .ai)
    XCTAssertEqual(result?.dueDateISO, "2026-12-15")
    XCTAssertEqual(result?.dueTimeHHMM, "16:00")
    XCTAssertEqual(result?.hasTime, true)
    XCTAssertEqual(result?.shortLabel(now: ref, calendar: cal), "今日 16:00")
    XCTAssertEqual(result?.isMoreSpecificThanToday(now: ref, calendar: cal), true)
  }

  func testMeetingSubjectMonthDayAndFullWidthColon() {
    let ref = makeDate(2026, 12, 15, hour: 9, minute: 50)
    let result = ReminderTimeInferrer.extractFromText(
      "【会议通知】腾讯会议：123-456-7890，请相关负责人于周二下午(12月15日)16：00参与方案评审",
      referenceDate: ref,
      calendar: cal
    )
    XCTAssertEqual(result?.source, .textRule)
    XCTAssertEqual(result?.dueDateISO, "2026-12-15")
    XCTAssertEqual(result?.dueTimeHHMM, "16:00")
    XCTAssertEqual(result?.hasTime, true)
  }

  func testTonightMapsToToday1800() {
    let ref = makeDate(2026, 12, 15, hour: 9, minute: 5)
    let result = ReminderTimeInferrer.extractFromText(
      "麻烦提供下今晚的灰度版本材料",
      referenceDate: ref,
      calendar: cal
    )
    XCTAssertEqual(result?.dueDateISO, "2026-12-15")
    XCTAssertEqual(result?.dueTimeHHMM, "18:00")
    XCTAssertEqual(result?.hasTime, true)
    XCTAssertEqual(result?.smartBadgeLabel(now: ref, calendar: cal), "智能：今日 18:00")
  }

  func testReschedulePrefersNewPeriod() {
    let ref = makeDate(2026, 12, 7, hour: 17, minute: 24)
    let result = ReminderTimeInferrer.extractFromText(
      "紧急通知：明天上午评审取消，改为下午，请各位知晓",
      referenceDate: ref,
      calendar: cal
    )
    XCTAssertEqual(result?.dueDateISO, "2026-12-08")
    XCTAssertEqual(result?.dueTimeHHMM, "14:00")
    XCTAssertEqual(result?.hasTime, true)
  }

  func testEndOfMonthAndRelativeDays() {
    let ref = makeDate(2026, 12, 14, hour: 17, minute: 25)
    let endOfMonth = ReminderTimeInferrer.extractFromText(
      "集团要求12月底完成，请安排纳入月底最后一个版本",
      referenceDate: ref,
      calendar: cal
    )
    XCTAssertEqual(endOfMonth?.dueDateISO, "2026-12-31")
    XCTAssertEqual(endOfMonth?.hasTime, false)
    XCTAssertEqual(endOfMonth?.shortLabel(now: ref, calendar: cal), "12-31")

    let threeDays = ReminderTimeInferrer.extractFromText(
      "P1性能隐患要求3天内闭环",
      referenceDate: ref,
      calendar: cal
    )
    XCTAssertEqual(threeDays?.dueDateISO, "2026-12-17")
    XCTAssertEqual(threeDays?.hasTime, false)
  }

  func testIgnoresNoiseAndHistoricalTimestamps() {
    let ref = makeDate(2026, 12, 15, hour: 8, minute: 0)
    let result = ReminderTimeInferrer.extractFromText(
      "统计周期2026-12-14 16:30至2026-12-15 07:30，受理时间2026-12-02 14:16，涉及图片20261202381455.jpg，请协助核查。",
      referenceDate: ref,
      calendar: cal
    )
    XCTAssertNil(result)
  }

  func testAIResultAndDigestBackwardCompatibility() throws {
    let legacyJSON = """
      {"summary":"测试摘要","relevant":true,"relevanceReason":"测试依据","evidenceIDs":["m1"],"judgements":[{"messageID":"m1","needsResponse":true,"confidence":"high","title":"确认排期","reason":"点名"}]}
      """.data(using: .utf8)!
    let decoded = try JSONDecoder().decode(AIResult.self, from: legacyJSON)
    XCTAssertNil(decoded.dueDateISO)
    XCTAssertNil(decoded.dueTimeHHMM)
    XCTAssertNil(decoded.judgements.first?.dueDateISO)

    let withDueJSON = """
      {"summary":"测试摘要","relevant":true,"relevanceReason":"测试依据","evidenceIDs":["m1"],"dueDateISO":"2026-12-16","dueTimeHHMM":"14:30","judgements":[{"messageID":"m1","needsResponse":true,"confidence":"high","title":"确认排期","reason":"点名","dueDateISO":"2026-12-16","dueTimeHHMM":"14:30"}]}
      """.data(using: .utf8)!
    let decodedWithDue = try JSONDecoder().decode(AIResult.self, from: withDueJSON)
    XCTAssertEqual(decodedWithDue.dueDateISO, "2026-12-16")
    XCTAssertEqual(decodedWithDue.dueTimeHHMM, "14:30")
    XCTAssertEqual(decodedWithDue.judgements.first?.dueTimeHHMM, "14:30")
  }
}
