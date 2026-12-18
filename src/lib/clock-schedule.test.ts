import { describe, expect, it } from "vitest";
import {
  earlyShift,
  scheduledStartFor,
  shortTime,
  todayShift,
  type ClockShift,
} from "./clock-schedule";

/** JST の日時 */
const at = (s: string) => new Date(`${s}:00+09:00`);
const day: ClockShift = { workDate: "2026-12-18", start: "10:00", end: "18:00" };
// 深夜番: 業務日付 12/18、実際の開始は 12/19 0:00
const night: ClockShift = { workDate: "2026-12-18", start: "0:00", end: "9:00" };

describe("earlyShift(予定の60〜30分前に聞く)", () => {
  it("60分前ちょうど〜30分前ちょうどで聞く", () => {
    expect(earlyShift(at("2026-12-18T09:00"), [day], 30)).toEqual(day);
    expect(earlyShift(at("2026-12-18T09:12"), [day], 30)).toEqual(day);
    expect(earlyShift(at("2026-12-18T09:30"), [day], 30)).toEqual(day);
  });
  it("秒は切り捨てて数える(9:30:59 も30分前)", () => {
    expect(
      earlyShift(new Date("2026-12-18T09:30:59+09:00"), [day], 30)
    ).toEqual(day);
  });
  it("61分以上前・29分前以降は聞かない", () => {
    expect(earlyShift(at("2026-12-18T08:59"), [day], 30)).toBeNull();
    expect(earlyShift(at("2026-12-18T09:31"), [day], 30)).toBeNull();
  });
  it("切り上げでもう予定の時刻になるなら聞かない(丸め60分)", () => {
    expect(earlyShift(at("2026-12-18T09:12"), [day], 60)).toBeNull();
  });
  it("丸めなしでも聞く", () => {
    expect(earlyShift(at("2026-12-18T09:12"), [day], 0)).toEqual(day);
  });
  it("深夜番(0:00開始)は前日23時台に聞く", () => {
    expect(earlyShift(at("2026-12-18T23:15"), [night], 30)).toEqual(night);
    expect(earlyShift(at("2026-12-18T23:45"), [night], 30)).toBeNull();
  });
  it("シフトが無ければ null", () => {
    expect(earlyShift(at("2026-12-18T09:12"), [], 30)).toBeNull();
  });
});

describe("scheduledStartFor(サーバーで受け付ける範囲)", () => {
  it("予定の65分前〜予定の直前まで受け付け、予定の時刻を返す", () => {
    expect(scheduledStartFor(at("2026-12-18T08:55"), [day])).toEqual({
      workDate: "2026-12-18",
      time: "10:00",
    });
    expect(scheduledStartFor(at("2026-12-18T09:59"), [day])).toEqual({
      workDate: "2026-12-18",
      time: "10:00",
    });
  });
  it("それより前・予定の時刻以降は受け付けない", () => {
    expect(scheduledStartFor(at("2026-12-18T08:54"), [day])).toBeNull();
    expect(scheduledStartFor(at("2026-12-18T10:00"), [day])).toBeNull();
  });
  it("深夜番は業務日付のまま 00:00 で返す", () => {
    expect(scheduledStartFor(at("2026-12-18T23:15"), [night])).toEqual({
      workDate: "2026-12-18",
      time: "00:00",
    });
  });
});

describe("todayShift", () => {
  it("今の業務日付の予定を返す(深夜1時は前日の業務)", () => {
    expect(todayShift(at("2026-12-18T09:12"), [day])).toEqual(day);
    expect(todayShift(at("2026-12-19T01:00"), [night])).toEqual(night);
    expect(todayShift(at("2026-12-19T09:12"), [day])).toBeNull();
  });
});

describe("shortTime", () => {
  it("先頭の0を外す", () => {
    expect(shortTime("09:30")).toBe("9:30");
    expect(shortTime("10:00")).toBe("10:00");
    expect(shortTime("0:00")).toBe("0:00");
  });
});
