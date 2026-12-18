import { requireEmployee } from "@/lib/auth";
import { createClient } from "@/lib/supabase/server";
import { todayJST } from "@/lib/period";
import { ClockConfirm } from "./ui";
import { fetchClockShifts } from "./schedule";

export default async function ClockPage({
  searchParams,
}: {
  searchParams: Promise<{ type?: string; from?: string; via?: string }>;
}) {
  const employee = await requireEmployee();
  const { type, from, via } = await searchParams;
  const clockType: "in" | "out" = type === "out" ? "out" : "in";
  // 戻り先。アプリのメニューから開いた場合のみ付く(QRから開いた場合は無し)。
  // オープンリダイレクトを避けるため、自サイト内の単純なパスだけを許可する
  // ("//example.com" のような protocol-relative URL を弾く)。
  const backHref =
    from && /^\/[A-Za-z0-9\-_/]*$/.test(from) && !from.startsWith("//")
      ? from
      : null;
  // 操作ログ用: どこから開いたか(アプリのメニュー / アプリ内のQR読み取り / 標準カメラ)。打刻の判定には使わない
  const openedVia: "menu" | "scan" | "camera" = backHref
    ? via === "scan"
      ? "scan"
      : "menu"
    : "camera";

  const supabase = await createClient();
  // app_settings は管理者のみ SELECT 可のため、関数経由で取得する
  const [{ data }, { data: contactRows }, shifts] = await Promise.all([
    supabase.rpc("get_clock_settings"), // clock_* 設定
    supabase.rpc("get_contact_settings"), // 会社名・送信元メール(圏外時の管理者メール用)
    // 出勤のみ: 「今日のシフト予定」の表示と「予定より早い打刻です」の判定用(前後1日の本人の予定)
    clockType === "in" ? fetchClockShifts(supabase, employee.id) : Promise.resolve([]),
  ]);
  const s = new Map(
    ((data ?? []) as { key: string; value: string }[]).map((r) => [
      r.key,
      r.value,
    ])
  );
  const contact = new Map(
    ((contactRows ?? []) as { key: string; value: string }[]).map((r) => [
      r.key,
      r.value,
    ])
  );
  const hasBase =
    Number.isFinite(parseFloat(s.get("clock_base_lat") ?? "")) &&
    Number.isFinite(parseFloat(s.get("clock_base_lng") ?? "")) &&
    parseInt(s.get("clock_radius_m") ?? "", 10) > 0;
  const roundMin = parseInt(s.get("clock_round_min") ?? "", 10) || 0;

  // 直近(当日以前)の勤務記録の交通費入力状況を、そのままデフォルト表示に使う。
  // 交通費なし(0円)の日が直近であればデフォルトも「なし」にする。
  // ※以前は「交通費が入力済みの直近の日」を探していたため、普段は交通費が不要な人が
  //   臨時で1回入力すると、その内容がその後ずっと初期表示され続ける問題があった。
  const { data: recent } = await supabase
    .from("work_entries")
    .select("transport_mode, station_from, station_to, round_trip, transport_cost")
    .eq("employee_id", employee.id)
    .lte("work_date", todayJST())
    .order("work_date", { ascending: false })
    .limit(1)
    .maybeSingle();

  const transportDefault = recent
    ? {
        // 手段は未入力なら既定の「鉄道」に戻す(金額・区間が空なら実質未入力扱い)
        mode: recent.transport_mode?.trim() || "鉄道",
        from: recent.station_from ?? "",
        to: recent.station_to ?? "",
        roundTrip: recent.round_trip ?? true,
        cost: recent.transport_cost ?? 0,
      }
    : null;

  return (
    <ClockConfirm
      employeeName={employee.name}
      type={clockType}
      locationEnabled={hasBase}
      roundMin={roundMin}
      shifts={shifts}
      transportDefault={transportDefault}
      adminEmail={contact.get("gmail_user") ?? ""}
      companyName={contact.get("company_name") ?? ""}
      backHref={backHref}
      openedVia={openedVia}
    />
  );
}
