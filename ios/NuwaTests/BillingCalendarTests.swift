import Foundation
import XCTest
@testable import Nuwa

final class BillingCalendarTests: XCTestCase {
    func testBeijingWeekdayBoundariesAndOverrides() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        func period(day: Int, hour: Int) throws -> BillingPeriod {
            let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour)))
            return ReplyBilling.getBillingPeriod(date: date)
        }
        defer { ReplyBilling.setChinaCalendarResolver(nil) }
        for hour in [8, 12, 13, 18] { XCTAssertEqual(try period(day: 25, hour: hour), .offPeak) }
        for hour in [9, 11, 14, 17] { XCTAssertEqual(try period(day: 25, hour: hour), .peak) }
        XCTAssertEqual(try period(day: 26, hour: 9), .offPeak)
        ReplyBilling.setChinaCalendarResolver { day in
            switch day {
            case "2026-12-25": return "holiday"
            case "2026-12-26": return "workday"
            default: return nil
            }
        }
        XCTAssertEqual(try period(day: 25, hour: 9), .offPeak)
        XCTAssertEqual(try period(day: 26, hour: 9), .peak)
        XCTAssertEqual(try period(day: 26, hour: 12), .offPeak)
    }

    func testReminderWeekdayRemainsLocalizedAcrossCalls() throws {
        let date = try XCTUnwrap(Calendar(identifier: .gregorian).date(
            from: DateComponents(year: 2026, month: 12, day: 25, hour: 12)
        ))
        for locale in [AppLocale.enUS, .zhCN, .enUS] {
            let reminder = LocationCatalog.createLatestReminder(locale: locale, location: nil, now: date)
            let weekday = locale == .zhCN ? "星期五" : "Friday"
            XCTAssertTrue(reminder.hasPrefix("2026-12-25,\(weekday),,App,"), reminder)
        }
    }
}
