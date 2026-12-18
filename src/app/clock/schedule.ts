import type { createClient } from "@/lib/supabase/server";
import { businessDateOf, nowTimeJST, todayJST } from "@/lib/period";
import { buildShiftMap, previousDate, type SlotKey } from "@/lib/shifts";
import {
  fetchOvernightDates,
  fetchWorkTimeSettings,
  slotsResolver,
} from "@/lib/work-time";
import type { ClockShift } from "@/lib/clock-schedule";

type SupabaseServer = Awaited<ReturnType<typeof createClient>>;

function nextDate(dateStr: string): string {
  const d = new Date(dateStr + "T00:00:00Z");
  d.setUTCDate(d.getUTCDate() + 1);
  return d.toISOString().slice(0, 10);
}

/**
 * 打刻画面・打刻の処理で使う本人のシフト予定(今の業務日付の前後1日。3件まで)。
 * 深夜番(業務日付は前日)や、翌日の朝早いシフトを打刻の時点から探せるよう前後も読む。
 */
export async function fetchClockShifts(
  supabase: SupabaseServer,
  employeeId: string,
  now: Date = new Date()
): Promise<ClockShift[]> {
  const date = businessDateOf(todayJST(now), nowTimeJST(now));
  const from = previousDate(date);
  const to = nextDate(date);
  const [{ data: rows }, settings, overnight] = await Promise.all([
    supabase
      .from("shift_assignments")
      .select("work_date, slot, custom_start, custom_end")
      .eq("employee_id", employeeId)
      .gte("work_date", from)
      .lte("work_date", to),
    fetchWorkTimeSettings(supabase),
    fetchOvernightDates(supabase, from, to),
  ]);
  const map = buildShiftMap(
    (rows ?? []) as {
      work_date: string;
      slot: SlotKey;
      custom_start: string | null;
      custom_end: string | null;
    }[],
    slotsResolver(settings, overnight)
  );
  return Object.entries(map)
    .filter(([, s]) => s.start && s.end)
    .map(([workDate, s]) => ({ workDate, start: s.start, end: s.end }))
    .sort((a, b) => a.workDate.localeCompare(b.workDate));
}
