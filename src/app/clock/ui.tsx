"use client";

import { useEffect, useState } from "react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import { punchClock, reportClockError, type ClockResult } from "./actions";
import { AccessHelp } from "@/components/AccessHelp";
import { useClientValue } from "@/lib/useClientValue";
import { NumericInput } from "@/components/NumericInput";
import {
  earlyShift,
  shortTime,
  todayShift,
  type ClockShift,
} from "@/lib/clock-schedule";

type Coords = { lat: number; lng: number; accuracy: number | null };

export type TransportDefault = {
  mode: string;
  from: string;
  to: string;
  roundTrip: boolean;
  cost: number;
};

const TRANSPORT_MODES = ["鉄道", "バス", "自転車", "その他"];

/** ホーム画面アプリ(PWA standalone)として開いているか */
function readStandalone(): boolean {
  return (
    (navigator as unknown as { standalone?: boolean }).standalone === true ||
    window.matchMedia("(display-mode: standalone)").matches
  );
}

/**
 * "HH:MM" を単位(分)で丸める(サーバーの roundTime と同じ挙動・表示用)。
 * 23:5x台からの切り上げは24:00をまたぎ翌日0時になりうるため、23:59に押し込めず
 * そのまま繰り上げる(表示用なので日付までは扱わないが、時刻自体は正しい「翌日0:00」に
 * 近い値を見せる。2026-08-01: 23:59に丸め込むバグがサーバー側にもあり同時に修正)。
 */
function roundHHMM(hhmm: string, unit: number, dir: "up" | "down"): string {
  if (!hhmm || !Number.isFinite(unit) || unit <= 1) return hhmm;
  const [h, m] = hhmm.split(":").map(Number);
  const total = h * 60 + m;
  let r =
    dir === "up"
      ? Math.ceil(total / unit) * unit
      : Math.floor(total / unit) * unit;
  if (r >= 1440) r -= 1440;
  if (r < 0) r = 0;
  return `${String(Math.floor(r / 60)).padStart(2, "0")}:${String(r % 60).padStart(2, "0")}`;
}

export function ClockConfirm({
  employeeName,
  type,
  locationEnabled,
  roundMin,
  shifts = [],
  transportDefault,
  adminEmail,
  companyName,
  backHref,
  openedVia,
}: {
  employeeName: string;
  type: "in" | "out";
  locationEnabled: boolean;
  roundMin: number;
  /** 本人のシフト予定(出勤の画面のみ。前後1日) */
  shifts?: ClockShift[];
  transportDefault: TransportDefault | null;
  adminEmail: string;
  companyName: string;
  /** 戻り先のパス。アプリのメニューから開いたときのみ渡る(QRから開いた場合は null) */
  backHref?: string | null;
  /** 操作ログ用。どこから打刻画面を開いたか */
  openedVia?: "menu" | "scan" | "camera";
}) {
  // ハンバーガーメニューの「管理者へ✉️」と同じ mailto:(件名・本文を自動生成)
  const mailtoHref = `mailto:${adminEmail}?subject=${encodeURIComponent(
    "給与管理システムについて"
  )}&body=${encodeURIComponent(`${companyName} 管理者様\n${employeeName}です。\n`)}`;
  const isIn = type === "in";
  const [now, setNow] = useState<string>("");
  // 予定の判定用の現在時刻(時計と同じ間隔で更新。サーバーで描くときは null)
  const [nowAt, setNowAt] = useState<Date | null>(null);
  const [coords, setCoords] = useState<Coords | null>(null);
  const [geoState, setGeoStatus] = useState<"idle" | "loading" | "ok" | "denied">(
    locationEnabled ? "loading" : "idle"
  );
  // 位置情報に対応していない端末は取得を試みずに「取得できません」と出す
  const geoSupported = useClientValue(
    () => typeof navigator !== "undefined" && !!navigator.geolocation,
    true
  );
  const geoStatus =
    locationEnabled && !geoSupported ? ("unsupported" as const) : geoState;
  const [pending, setPending] = useState(false);
  const [result, setResult] = useState<ClockResult | null>(null);
  const router = useRouter();
  // アプリ(メニュー・アプリ内QR読み取り)から開いた場合は、打刻できたら自動で勤務表へ移り、
  // 今回の打刻結果をすぐ確認できるようにする(2026-10-13 オーナー依頼)。
  // 注意書き(warn)があるときは読めるよう自動では移らず、「勤務表を開く」を押してもらう。
  const autoToTimesheet = !!result?.ok && !result.warn && backHref != null;
  useEffect(() => {
    if (!autoToTimesheet) return;
    const id = setTimeout(() => router.replace("/timesheet"), 1200);
    return () => clearTimeout(id);
  }, [autoToTimesheet, router]);
  // ホーム画面PWA(スタンドアロン)から開いているかどうか。iOSのSafariには「リンクを
  // タップすると自動でPWA側が開く」仕組みが無いため、Safariで開いている場合は
  // 「勤務表を開く」リンク(Safariが開くだけ)ではなく、ホーム画面アプリの案内文に差し替える。
  const isStandalone = useClientValue<boolean | null>(readStandalone, null);

  // 交通費(最も最近の入力をデフォルト表示。開閉式で、必要な時だけ入力)
  const [showTransport, setShowTransport] = useState(false);
  const [tMode, setTMode] = useState(transportDefault?.mode ?? "鉄道");
  const [tFrom, setTFrom] = useState(transportDefault?.from ?? "");
  const [tTo, setTTo] = useState(transportDefault?.to ?? "");
  const [tRound, setTRound] = useState(transportDefault?.roundTrip ?? true);
  const [tCost, setTCost] = useState<string>(
    transportDefault?.cost ? String(transportDefault.cost) : ""
  );

  // 画面表示用の時計(実際の打刻時刻はサーバーが確定する)
  useEffect(() => {
    const tick = () => {
      const d = new Date();
      setNowAt(d);
      setNow(
        d.toLocaleTimeString("ja-JP", {
          timeZone: "Asia/Tokyo",
          hour: "2-digit",
          minute: "2-digit",
        })
      );
    };
    tick();
    const id = setInterval(tick, 1000 * 10);
    return () => clearInterval(id);
  }, []);

  // 位置情報を取得(基準位置が設定されている場合のみ)
  useEffect(() => {
    if (!locationEnabled || !geoSupported) return;
    navigator.geolocation.getCurrentPosition(
      (pos) => {
        setCoords({
          lat: pos.coords.latitude,
          lng: pos.coords.longitude,
          accuracy: pos.coords.accuracy ?? null,
        });
        setGeoStatus("ok");
      },
      () => setGeoStatus("denied"),
      { enableHighAccuracy: true, timeout: 10000, maximumAge: 0 }
    );
  }, [locationEnabled, geoSupported]);

  // 今日のシフト予定(①: いつも表示)と、予定の60〜30分前か(②: どちらの時刻で記録するか聞く)。2026-12-18
  const shiftToday = isIn && nowAt ? todayShift(nowAt, shifts) : null;
  const early = isIn && nowAt ? earlyShift(nowAt, shifts, roundMin) : null;
  const shownShift = early ?? shiftToday;
  // 押したボタン("round"=丸めた時刻 / "schedule"=予定の時刻)。記録中の表示に使う
  const [chosen, setChosen] = useState<"round" | "schedule" | null>(null);

  async function submit(useSchedule = false) {
    setChosen(useSchedule ? "schedule" : "round");
    setPending(true);
    try {
      const res = await punchClock({
        type,
        lat: coords?.lat ?? null,
        lng: coords?.lng ?? null,
        accuracy: coords?.accuracy ?? null,
        transport_mode: tMode,
        station_from: tFrom,
        station_to: tTo,
        round_trip: tRound,
        transport_cost: Number(tCost) || 0,
        // 操作ログに「アプリメニュー / 標準カメラから」「PWA / ブラウザ」を残す
        // (2026-10-26。以前は画面を開いた時点で別に記録していたが、件数が多いのでやめた)
        from_menu: backHref != null,
        opened_via: openedVia,
        standalone: readStandalone(),
        use_schedule: useSchedule,
      });
      setResult(res);
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      setResult({
        ok: false,
        message: "打刻に失敗しました: " + msg,
      });
      // サーバーに届かなかった失敗はサーバー側にログが残らないので、届くなら後から記録する
      reportClockError({
        type,
        message: msg,
        opened_via: openedVia,
        standalone: readStandalone(),
      }).catch(() => {});
    } finally {
      setPending(false);
    }
  }

  const accent = isIn
    ? "bg-green-600 hover:bg-green-700"
    : "bg-orange-500 hover:bg-orange-600";

  return (
    <main className="flex min-h-screen items-center justify-center bg-gray-50 p-4">
      <div className="w-full max-w-sm rounded-2xl border border-gray-200 bg-white p-6 shadow-sm">
        {result?.ok ? (
          <div className="text-center">
            <div
              className={`mx-auto mb-4 flex h-16 w-16 items-center justify-center rounded-full text-3xl text-white ${
                isIn ? "bg-green-600" : "bg-orange-500"
              }`}
            >
              ✓
            </div>
            <p className="text-lg font-bold text-gray-900">{result.message}</p>
            {result.warn && (
              <p className="mt-2 rounded-lg bg-amber-50 px-3 py-2 text-sm text-amber-800">
                {result.warn}
              </p>
            )}
            {autoToTimesheet && (
              <p className="mt-3 text-sm text-gray-500">勤務表を開いています…</p>
            )}
            <div className="mt-6 flex flex-col gap-2">
              {/* アプリから開いた場合は打刻後に勤務表へ移る(上の autoToTimesheet)。元の画面への「戻る」は出さない */}
              {isStandalone || backHref ? (
                <Link
                  href="/timesheet"
                  className="rounded-lg bg-blue-600 py-2.5 font-medium text-white hover:bg-blue-700"
                >
                  勤務表を開く
                </Link>
              ) : (
                <p className="rounded-lg bg-blue-50 px-3 py-2.5 text-sm text-blue-800">
                  アプリをホーム画面に登録している場合は、そこから勤務表やシフト表を見ることができます。
                </p>
              )}
            </div>
          </div>
        ) : (
          <>
            <p className="text-center text-sm text-gray-500">
              {isIn ? "出勤の打刻" : "退勤の打刻"}
            </p>
            <p className="mt-1 text-center text-2xl font-bold text-gray-900">
              {employeeName} さん
            </p>
            <p
              className={`mt-4 text-center text-5xl font-extrabold tracking-tight ${
                isIn ? "text-green-700" : "text-orange-600"
              }`}
            >
              {isIn ? "出勤" : "退勤"}
            </p>
            <p className="mt-2 text-center text-3xl font-bold tabular-nums text-gray-800">
              {now}
            </p>
            {now && !early && (
              <p className="mt-1 text-center text-sm text-gray-500">
                {roundHHMM(now, roundMin, isIn ? "up" : "down")}{" "}
                {isIn ? "出勤" : "退勤"} とみなします。
              </p>
            )}
            {shownShift && (
              <p className="mt-3 rounded-lg border border-green-200 bg-green-50 px-3 py-2 text-center text-sm text-green-800">
                今日のシフト予定は{" "}
                <span className="font-bold tabular-nums">
                  {shownShift.start}〜{shownShift.end}
                </span>{" "}
                です
              </p>
            )}

            {locationEnabled && (
              <p className="mt-3 text-center text-xs text-gray-500">
                {geoStatus === "loading" && "位置情報を取得しています…"}
                {geoStatus === "ok" && "位置情報を取得しました"}
                {geoStatus === "denied" &&
                  "位置情報が許可されていません(位置なしで記録されます)"}
                {geoStatus === "unsupported" &&
                  "この端末では位置情報を取得できません"}
              </p>
            )}

            {/* 交通費(任意)。最も最近の入力を初期表示。開いて編集できる。 */}
            <div className="mt-4 rounded-xl border border-gray-200 bg-gray-50 p-3">
              <button
                type="button"
                onClick={() => setShowTransport((v) => !v)}
                className="flex w-full items-center justify-between text-left text-sm font-semibold text-gray-700"
              >
                <span>
                  交通費
                  {tFrom && tTo && Number(tCost) > 0 && (
                    <span className="ml-2 font-bold text-green-700">
                      {tFrom}
                      {tRound ? "⇔" : "→"}
                      {tTo} ¥{(Number(tCost) || 0).toLocaleString()}
                    </span>
                  )}
                </span>
                <span className="text-gray-400">{showTransport ? "▲" : "▼"}</span>
              </button>
              {showTransport && (
                <div className="mt-3 space-y-2">
                  <div className="grid grid-cols-2 gap-2">
                    <select
                      value={tMode}
                      onChange={(e) => setTMode(e.target.value)}
                      className="w-full rounded-lg border border-gray-300 bg-white px-2 py-2 text-sm"
                    >
                      <option value="">手段</option>
                      {TRANSPORT_MODES.map((m) => (
                        <option key={m} value={m}>
                          {m}
                        </option>
                      ))}
                    </select>
                    <NumericInput
                      value={tCost}
                      onChange={(e) => setTCost(e.target.value)}
                      placeholder="金額(円)"
                      className="w-full rounded-lg border border-gray-300 bg-white px-2 py-2 text-sm"
                    />
                  </div>
                  <div className="grid grid-cols-2 gap-2">
                    <input
                      value={tFrom}
                      onChange={(e) => setTFrom(e.target.value)}
                      placeholder="区間(From)"
                      className="w-full rounded-lg border border-gray-300 bg-white px-2 py-2 text-sm"
                    />
                    <input
                      value={tTo}
                      onChange={(e) => setTTo(e.target.value)}
                      placeholder="区間(To)"
                      className="w-full rounded-lg border border-gray-300 bg-white px-2 py-2 text-sm"
                    />
                  </div>
                  <div className="flex gap-4 text-sm">
                    <label className="flex items-center gap-1.5">
                      <input
                        type="radio"
                        checked={tRound}
                        onChange={() => setTRound(true)}
                        className="h-4 w-4"
                      />
                      往復
                    </label>
                    <label className="flex items-center gap-1.5">
                      <input
                        type="radio"
                        checked={!tRound}
                        onChange={() => setTRound(false)}
                        className="h-4 w-4"
                      />
                      片道
                    </label>
                  </div>
                  <div className="flex justify-end">
                    <button
                      type="button"
                      onClick={() => {
                        setTFrom("");
                        setTTo("");
                        setTCost("");
                      }}
                      className="rounded-lg border border-gray-300 bg-white px-3 py-1.5 text-xs font-medium text-gray-600 hover:bg-gray-50"
                    >
                      クリア
                    </button>
                  </div>
                </div>
              )}
            </div>

            {result && !result.ok && (
              <p className="mt-3 rounded-lg bg-red-50 px-3 py-2 text-center text-sm text-red-700">
                {result.message}
              </p>
            )}

            {early && !result?.blocked ? (
              // 予定の60〜30分前: 丸めた時刻と予定の時刻のどちらで記録するか選んでもらう(同じ色で左右に並べる)
              <div className="mt-6 text-center">
                <p className="font-bold text-red-600">予定より早い打刻です。</p>
                <p className="mt-1 text-gray-800">どちらの時刻で記録しますか？</p>
                <div className="mt-3 grid grid-cols-2 gap-3">
                  {(
                    [
                      ["round", shortTime(roundHHMM(now, roundMin, "up"))],
                      ["schedule", shortTime(early.start)],
                    ] as const
                  ).map(([kind, label]) => (
                    <button
                      key={kind}
                      onClick={() => submit(kind === "schedule")}
                      disabled={pending || (locationEnabled && geoStatus === "loading")}
                      className={`rounded-xl py-4 text-lg font-bold tabular-nums text-white disabled:opacity-50 ${accent}`}
                    >
                      {pending && chosen === kind
                        ? "記録中..."
                        : locationEnabled && geoStatus === "loading"
                          ? "位置情報を取得中..."
                          : `${label}出勤`}
                    </button>
                  ))}
                </div>
              </div>
            ) : (
              <button
                onClick={() => submit()}
                disabled={
                  pending ||
                  (locationEnabled && geoStatus === "loading") ||
                  result?.blocked
                }
                className={`mt-6 w-full rounded-xl py-4 text-lg font-bold text-white disabled:opacity-50 ${
                  result?.blocked ? "bg-gray-400 hover:bg-gray-400" : accent
                }`}
              >
                {result?.blocked
                  ? "打刻できません"
                  : pending
                    ? "記録中..."
                    : locationEnabled && geoStatus === "loading"
                      ? "位置情報を取得中..."
                      : `OK（${isIn ? "出勤" : "退勤"}を記録）`}
              </button>
            )}
            {/* 圏外などで打刻できない場合、管理者へメールで連絡できるようにする
                (ハンバーガーメニューの「管理者へ✉️」と同じ mailto:) */}
            {result?.blocked && (
              <a
                href={mailtoHref}
                className="mt-3 flex w-full items-center justify-center gap-2 rounded-xl border border-[#152449] py-3 text-base font-bold text-[#152449] hover:bg-[#152449]/5"
              >
                ✉️ 管理者にメール
              </a>
            )}
            {/* 打刻せずに元の画面へ戻る(アプリのメニューから開いた場合のみ) */}
            {backHref && (
              <Link
                href={backHref}
                className="mt-3 block w-full rounded-xl border border-[#152449] py-3 text-center text-base font-bold text-[#152449] hover:bg-[#152449]/5"
              >
                戻る
              </Link>
            )}
            {/* 「毎回ログインを求められる」等でつまずく人向けの案内(プライベートブラウズ/Cookieブロック) */}
            <AccessHelp variant="clock" />
          </>
        )}
      </div>
    </main>
  );
}
