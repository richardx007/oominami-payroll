/**
 * QR打刻の「予定どおりの時刻で出勤」(2026-12-18 オーナー依頼)。
 *
 * 出勤の打刻は丸め単位(例: 30分)で切り上げるため、たまたま予定より30分以上早く着くと
 * 予定より早い時刻で記録されてしまう。予定の60〜30分前に出勤画面を開いたときは
 * 「予定より早い打刻です。どちらの時刻で記録しますか？」と聞き、[丸めた時刻] [予定の時刻] を選べるようにする。
 *
 * ここは日付・時刻の計算だけ(DB を読まない)。シフトの読み込みは src/app/clock/schedule.ts。
 */
import { businessDateOf, nowTimeJST, todayJST } from "./period";
import { scheduleWindow, toInputTime } from "./shifts";

/** 本人のシフト予定(業務日付と、予定の開始・終了 "H:MM") */
export type ClockShift = { workDate: string; start: string; end: string };

/** 予定の何分前から「予定どおり」を選べるか(この分数ちょうども含む) */
export const EARLY_FROM_MIN = 60;
/** 予定の何分前まで「予定どおり」を選べるか(この分数ちょうども含む) */
export const EARLY_TO_MIN = 30;
/**
 * サーバーで受け付ける余裕(分)。画面を開いたまま少し置いてから押した場合も通す。
 * 予定の時刻を過ぎていたら受け付けない(遅刻を予定どおりにしない)。
 */
export const EARLY_GRACE_MIN = 5;

/** "H:MM"/"HH:MM" → "9:30" のような表示(先頭の0を付けない) */
export function shortTime(hhmm: string): string {
  const m = /^(\d{1,2}):(\d{2})$/.exec(hhmm.trim());
  if (!m) return hhmm;
  return `${Number(m[1]) % 24}:${m[2]}`;
}

/** 今(分単位に切り捨て)から予定の開始までの分数。予定を過ぎていれば負 */
function minutesUntilStart(now: Date, shift: ClockShift): number {
  const { startAt } = scheduleWindow(shift.workDate, shift.start, shift.end);
  const nowMin = Math.floor(now.getTime() / 60000);
  return Math.round(startAt.getTime() / 60000) - nowMin;
}

/** 出勤の切り上げで何分足されるか(丸めなしは0) */
function roundUpMinutes(now: Date, roundMin: number): number {
  if (!Number.isFinite(roundMin) || roundMin <= 1) return 0;
  const [h, m] = nowTimeJST(now).split(":").map(Number);
  const total = h * 60 + m;
  return Math.ceil(total / roundMin) * roundMin - total;
}

/** 画面に「今日のシフト予定は〜です」として出すシフト(今の業務日付の予定) */
export function todayShift(
  now: Date,
  shifts: ClockShift[]
): ClockShift | null {
  const date = businessDateOf(todayJST(now), nowTimeJST(now));
  return shifts.find((s) => s.workDate === date) ?? null;
}

/**
 * 予定の60〜30分前で、ふつうに打刻すると予定より早い時刻になるシフトを返す(無ければ null)。
 * 画面で「どちらの時刻で記録しますか？」を出すかどうかに使う。
 */
export function earlyShift(
  now: Date,
  shifts: ClockShift[],
  roundMin: number
): ClockShift | null {
  const up = roundUpMinutes(now, roundMin);
  for (const s of shifts) {
    const until = minutesUntilStart(now, s);
    if (until < EARLY_TO_MIN || until > EARLY_FROM_MIN) continue;
    // 切り上げた結果がもう予定の時刻以降なら聞く必要がない(例: 丸め60分)
    if (until - up <= 0) continue;
    return s;
  }
  return null;
}

/**
 * サーバー側の確認。「予定どおり」で送られてきたとき、記録してよいシフトを返す。
 * 予定の (60 + 余裕) 分前から予定の時刻より前までを受け付ける。
 */
export function scheduledStartFor(
  now: Date,
  shifts: ClockShift[]
): { workDate: string; time: string } | null {
  for (const s of shifts) {
    const until = minutesUntilStart(now, s);
    if (until <= 0 || until > EARLY_FROM_MIN + EARLY_GRACE_MIN) continue;
    const time = toInputTime(s.start);
    if (!time) continue;
    return { workDate: s.workDate, time };
  }
  return null;
}
