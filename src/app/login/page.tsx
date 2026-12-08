"use client";

import { useEffect, useState } from "react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import { isAuthRetryableFetchError } from "@supabase/supabase-js";
import { createClient } from "@/lib/supabase/client";
import { requestPasswordReset } from "./actions";
import { describeClient, formatClientInfo } from "@/lib/client-info";
import { AccessHelp } from "@/components/AccessHelp";
import { isWorkingStatus } from "@/lib/employee-status";
import { RETRY_MESSAGE, withTimeout } from "@/lib/submit-retry";

/**
 * ログイン後に戻る先(?redirect=)を検証する。オープンリダイレクト対策として
 * 自サイト内の単純なパス + クエリだけを許可する("//..." や絶対URLは弾く)。
 * QR打刻の "/clock?type=in" を通せるようクエリ文字列も許容する。
 */
function safeRedirect(raw: string | null): string | null {
  if (!raw) return null;
  if (!raw.startsWith("/") || raw.startsWith("//")) return null;
  if (raw.startsWith("/login")) return null;
  if (!/^\/[A-Za-z0-9\-_/]*(\?[A-Za-z0-9\-_=&%.]*)?$/.test(raw)) return null;
  return raw;
}

export default function LoginPage() {
  const router = useRouter();
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);
  const [resetLoading, setResetLoading] = useState(false);
  const [resetMessage, setResetMessage] = useState<string | null>(null);
  // QR打刻(/clock)からログイン画面に飛ばされて来たか。来ていれば打刻向けの案内を出す。
  const [fromClock, setFromClock] = useState(false);

  useEffect(() => {
    const r = new URLSearchParams(window.location.search).get("redirect") ?? "";
    if (r.startsWith("/clock")) {
      // eslint-disable-next-line react-hooks/set-state-in-effect -- URLパラメータの初回読み取り
      setFromClock(true);
    }
  }, []);

  async function handleSubmit(e: React.FormEvent) {
    e.preventDefault();
    if (loading) return;
    setLoading(true);
    setError(null);
    // 失敗(通信の失敗・時間切れ)でも必ずボタンを戻し、押し直せるようにする(lib/submit-retry.ts)。
    // 画面を移るときだけは戻さない(移る間に二重に押されないように)
    let leaving = false;
    try {
      const supabase = createClient();
      const { data: signInData, error } = await withTimeout(
        supabase.auth.signInWithPassword({ email, password })
      );

      if (error) {
        // 通信の失敗(fetch できない)は「パスワードが違う」と区別して、押し直しを案内する
        setError(isAuthRetryableFetchError(error) ? RETRY_MESSAGE : "メールアドレスまたはパスワードが正しくありません");
        return;
      }

      // 退職済みの従業員はログインさせない。認証(Supabase Auth)自体は成功してしまうため、
      // ここで status を確認し、退職済みならセッションを破棄する。
      // 「退職済みのため」とは案内せず、通常の認証エラーと同じ文言にする
      // (在職状況を外部から推測されないようにするため)。
      // employees を直接読まず関数で確かめる(承認されていない端末からは employees が読めず、
      // 「見つからない」扱いでログアウトしてしまい、承認待ちの画面にたどり着けないため)
      const { data: status, error: statusError } = signInData.user
        ? await withTimeout(supabase.rpc("login_employee_status"))
        : { data: null, error: null };
      if (statusError) {
        // 在籍を確かめられなかった(通信の失敗)。ログインしたままにせず、押し直してもらう
        await withTimeout(supabase.auth.signOut()).catch(() => {});
        setError(RETRY_MESSAGE);
        return;
      }
      // ダミー(テスト用の見えない従業員)も在職と同じくログインできる
      if (!isWorkingStatus(status)) {
        await withTimeout(supabase.auth.signOut()).catch(() => {});
        setError("メールアドレスまたはパスワードが正しくありません");
        return;
      }

      // 操作ログ(ログイン)を記録。失敗しても無視する。
      // 端末情報(PWA/ブラウザ・デバイス・OS・ブラウザ)も併記する。PWAかどうかは
      // User-Agent では分からずクライアントでしか判定できないため、ここで組み立てる。
      try {
        const info = describeClient();
        await withTimeout(
          supabase.rpc("log_activity", {
            p_action: "ログイン",
            p_detail: info ? `${email} / ${formatClientInfo(info)}` : email,
            p_source: info ? (info.mode === "PWA" ? "アプリ" : "ブラウザ") : null,
          }),
          10_000
        );
      } catch {}

      const dest =
        safeRedirect(
          new URLSearchParams(window.location.search).get("redirect")
        ) ?? "/";
      leaving = true;
      router.push(dest);
      router.refresh();
    } catch {
      setError(RETRY_MESSAGE);
    } finally {
      if (!leaving) setLoading(false);
    }
  }

  async function handleForgotPassword() {
    if (resetLoading) return;
    setError(null);
    setResetMessage(null);
    setResetLoading(true);
    try {
      const fd = new FormData();
      fd.set("email", email);
      const result = await withTimeout(requestPasswordReset(fd));
      if (result.ok) {
        setResetMessage(result.message);
      } else {
        setError(result.message);
      }
    } catch {
      setError(RETRY_MESSAGE);
    } finally {
      setResetLoading(false);
    }
  }

  return (
    <main className="flex min-h-screen items-center justify-center p-4">
      <div className="w-full max-w-sm">
        <h1 className="mb-2 text-center text-2xl font-bold">給与管理システム</h1>
        <p className="mb-8 text-center text-sm text-gray-500">
          ver.{process.env.NEXT_PUBLIC_BUILD_TIME ?? "dev"}
        </p>
        {fromClock && <AccessHelp variant="login" />}
        <form onSubmit={handleSubmit} className="space-y-4">
          <div>
            <label htmlFor="email" className="mb-1 block text-sm font-medium">
              メールアドレス
            </label>
            <input
              id="email"
              type="email"
              required
              autoComplete="email"
              value={email}
              onChange={(e) => setEmail(e.target.value)}
              className="w-full rounded-lg border border-gray-300 px-3 py-2.5 focus:border-blue-500 focus:outline-none focus:ring-1 focus:ring-blue-500"
            />
          </div>
          <div>
            <label htmlFor="password" className="mb-1 block text-sm font-medium">
              パスワード
            </label>
            <input
              id="password"
              type="password"
              required
              autoComplete="current-password"
              value={password}
              onChange={(e) => setPassword(e.target.value)}
              className="w-full rounded-lg border border-gray-300 px-3 py-2.5 focus:border-blue-500 focus:outline-none focus:ring-1 focus:ring-blue-500"
            />
          </div>
          {error && <p className="text-sm text-red-600">{error}</p>}
          {resetMessage && (
            <p className="text-sm text-green-700">{resetMessage}</p>
          )}
          <button
            type="submit"
            disabled={loading}
            className="w-full rounded-lg bg-blue-600 py-2.5 font-medium text-white transition hover:bg-blue-700 disabled:opacity-50"
          >
            {loading ? "ログイン中..." : "ログイン"}
          </button>
          <button
            type="button"
            onClick={handleForgotPassword}
            disabled={resetLoading}
            className="w-full text-center text-sm text-blue-600 hover:underline disabled:opacity-50"
          >
            {resetLoading ? "送信中..." : "パスワードを忘れたら"}
          </button>
        </form>
        <p className="mt-6 text-center text-sm text-gray-500">
          初めての方は{" "}
          <Link href="/register" className="text-blue-600 hover:underline">
            初回登録
          </Link>
        </p>
      </div>
    </main>
  );
}
