"use client";

import { useState } from "react";
import Link from "next/link";
import { sendRegisterLink } from "./actions";
import { RETRY_MESSAGE, withTimeout } from "@/lib/submit-retry";

export default function RegisterPage() {
  const [email, setEmail] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [done, setDone] = useState(false);
  const [loading, setLoading] = useState(false);

  async function handleSubmit(e: React.FormEvent) {
    e.preventDefault();
    if (loading) return;
    setError(null);
    setLoading(true);

    // Error 1102 で打ち切られる・通信が切れると「送信中...」のまま止まっていた(2026-10-28)。
    // 失敗も時間切れも受け止めて、押し直せるようにする(lib/submit-retry.ts)
    try {
      const fd = new FormData();
      fd.set("email", email);
      const res = await withTimeout(sendRegisterLink(fd));
      if (!res.ok) {
        setError(res.message);
        return;
      }
      setDone(true);
    } catch {
      setError(RETRY_MESSAGE);
    } finally {
      setLoading(false);
    }
  }

  if (done) {
    return (
      <main className="flex min-h-screen items-center justify-center p-4">
        <div className="w-full max-w-sm text-center">
          <h1 className="mb-4 text-2xl font-bold">確認メールを送信しました</h1>
          <p className="text-sm text-gray-600">
            {email} 宛てに確認メールを送りました。
            メール内のリンクをタップすると、パスワードの設定画面に進みます。
          </p>
          <p className="mt-4 text-xs text-gray-400">
            メールが届かない場合は、迷惑メールフォルダもご確認ください。
          </p>
        </div>
      </main>
    );
  }

  return (
    <main className="flex min-h-screen items-center justify-center p-4">
      <div className="w-full max-w-sm">
        <h1 className="mb-2 text-center text-2xl font-bold">初回登録</h1>
        <p className="mb-8 text-center text-sm text-gray-500">
          会社に届け出たメールアドレスを入力してください。
          確認メールのリンクからパスワードを設定します。
        </p>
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
          {error && <p className="text-sm text-red-600">{error}</p>}
          <button
            type="submit"
            disabled={loading}
            className="w-full rounded-lg bg-blue-600 py-2.5 font-medium text-white transition hover:bg-blue-700 disabled:opacity-50"
          >
            {loading ? "送信中..." : "確認メールを送る"}
          </button>
        </form>
        <p className="mt-6 text-center text-sm text-gray-500">
          登録済みの方は{" "}
          <Link href="/login" className="text-blue-600 hover:underline">
            ログイン
          </Link>
        </p>
      </div>
    </main>
  );
}
