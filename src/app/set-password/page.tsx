"use client";

import { Suspense, useState } from "react";
import { useRouter, useSearchParams } from "next/navigation";
import { isAuthRetryableFetchError } from "@supabase/supabase-js";
import { createClient } from "@/lib/supabase/client";
import { describeClient } from "@/lib/client-info";
import { RETRY_MESSAGE, withTimeout } from "@/lib/submit-retry";

function SetPasswordInner() {
  const router = useRouter();
  const searchParams = useSearchParams();
  const isInitialSetup = searchParams.get("setup") === "1";
  const [password, setPassword] = useState("");
  const [confirm, setConfirm] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);

  async function handleSubmit(e: React.FormEvent) {
    e.preventDefault();
    setError(null);

    if (password !== confirm) {
      setError("パスワードが一致しません");
      return;
    }
    if (password.length < 8) {
      setError("パスワードは8文字以上にしてください");
      return;
    }
    if (!/[0-9]/.test(password) || !/[a-zA-Z]/.test(password)) {
      setError("パスワードは英字と数字の両方を含めてください");
      return;
    }

    if (loading) return;
    setLoading(true);
    // 失敗(通信の失敗・時間切れ)でも必ずボタンを戻し、押し直せるようにする(lib/submit-retry.ts)。
    // 押し直しても困らない: 前回の設定が通っていれば same_password になり、成功と同じに扱う(下)。
    // 画面を移るときだけは戻さない(移る間に二重に押されないように)
    let leaving = false;
    try {
      const supabase = createClient();

      const {
        data: { user },
        error: userError,
      } = await withTimeout(supabase.auth.getUser());
      if (!user) {
        // 通信の失敗と、セッション切れ(リンクを開き直す必要がある)を分ける
        setError(
          isAuthRetryableFetchError(userError)
            ? RETRY_MESSAGE
            : "セッションが確認できません。お手数ですが、確認メールのリンクをもう一度開いてください。"
        );
        return;
      }

      const { error: updateError } = await withTimeout(supabase.auth.updateUser({ password }));
      if (updateError) {
        // 「以前と同じパスワード」は許容する(過去パスワードとの一致チェックは不要)。
        // Supabase(GoTrue)は同一パスワードだと same_password エラーを返すため、
        // その場合は設定成功と同等に扱ってそのまま進める。
        const isSamePassword =
          (updateError as { code?: string }).code === "same_password" ||
          /different from the old password/i.test(updateError.message);
        if (!isSamePassword) {
          setError(isAuthRetryableFetchError(updateError) ? RETRY_MESSAGE : "設定に失敗しました: " + updateError.message);
          return;
        }
      }

      // 操作ログを記録。初回登録(setup=1)と通常の再設定を区別する。失敗しても無視する
      try {
        await withTimeout(
          supabase.rpc("log_activity", {
            p_action: isInitialSetup ? "初回ログイン" : "パスワード設定",
            p_source: describeClient()?.mode === "PWA" ? "アプリ" : "ブラウザ",
          }),
          10_000
        );
      } catch {}

      // 初回登録の場合のみ、管理者へPush通知を送る(再設定・自己申請時は送らない)
      if (isInitialSetup) {
        try {
          await withTimeout(supabase.rpc("notify_first_login"), 10_000);
        } catch {}
      }

      // 初回登録はホーム画面に追加の案内へ進める。そこから追加したアプリには引き継ぎ札が付き、
      // 初めて開いたときに自動で承認される(端末承認制)。ホーム画面アプリで登録した場合は不要
      const standalone =
        window.matchMedia?.("(display-mode: standalone)").matches ||
        (navigator as unknown as { standalone?: boolean }).standalone === true;
      leaving = true;
      router.push(isInitialSetup && !standalone ? "/install" : "/");
      router.refresh();
    } catch {
      setError(RETRY_MESSAGE);
    } finally {
      if (!leaving) setLoading(false);
    }
  }

  return (
    <main className="flex min-h-screen items-center justify-center p-4">
      <div className="w-full max-w-sm">
        <h1 className="mb-2 text-center text-2xl font-bold">パスワードの設定</h1>
        <p className="mb-8 text-center text-sm text-gray-500">
          次回からのログインに使うパスワードを設定してください
        </p>
        <form onSubmit={handleSubmit} className="space-y-4">
          <div>
            <label htmlFor="password" className="mb-1 block text-sm font-medium">
              パスワード(8文字以上・英字と数字を両方含める)
            </label>
            <input
              id="password"
              type="password"
              required
              autoComplete="new-password"
              value={password}
              onChange={(e) => setPassword(e.target.value)}
              className="w-full rounded-lg border border-gray-300 px-3 py-2.5 focus:border-blue-500 focus:outline-none focus:ring-1 focus:ring-blue-500"
            />
          </div>
          <div>
            <label htmlFor="confirm" className="mb-1 block text-sm font-medium">
              パスワード(確認)
            </label>
            <input
              id="confirm"
              type="password"
              required
              autoComplete="new-password"
              value={confirm}
              onChange={(e) => setConfirm(e.target.value)}
              className="w-full rounded-lg border border-gray-300 px-3 py-2.5 focus:border-blue-500 focus:outline-none focus:ring-1 focus:ring-blue-500"
            />
          </div>
          {error && <p className="text-sm text-red-600">{error}</p>}
          <button
            type="submit"
            disabled={loading}
            className="w-full rounded-lg bg-blue-600 py-2.5 font-medium text-white transition hover:bg-blue-700 disabled:opacity-50"
          >
            {loading ? "設定中..." : "設定して始める"}
          </button>
        </form>
      </div>
    </main>
  );
}

export default function SetPasswordPage() {
  return (
    <Suspense fallback={null}>
      <SetPasswordInner />
    </Suspense>
  );
}
