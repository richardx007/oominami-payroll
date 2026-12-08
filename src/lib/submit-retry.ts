/**
 * 未ログインの画面(初回登録・ログイン・パスワード設定)の送信ボタン用。
 *
 * Cloudflare 無料プランの CPU 上限(Error 1102)でサーバーアクションが打ち切られると、Next.js は
 * 「An unexpected response was received from the server.」を投げる。画面で受け止めないと
 * ボタンが「送信中...」のまま戻らない(2026-10-28、初回登録で発生)。通信が切れたときは
 * 返事が来ないまま待ち続ける(2026-10-31、配信画面で発生)。
 * そこで、①失敗は必ず受け止めて「もう一度押してください」と出し、②一定時間で待つのをやめる
 * (配信画面 admin/notices/ui.tsx と同じ考え方。設計書§32)。
 */

/** 1回の通信を待つ上限(ミリ秒)。登録・ログインは普段数秒で終わる */
export const SUBMIT_TIMEOUT_MS = 30_000;

/** 失敗・時間切れのときに画面に出す文 */
export const RETRY_MESSAGE =
  "送信できませんでした(通信が混み合っているか、途中で切れた可能性があります)。もう一度押してください。";

export class SubmitTimeout extends Error {
  constructor() {
    super("timeout");
    this.name = "SubmitTimeout";
  }
}

/** promise を ms まで待つ。過ぎたら SubmitTimeout で失敗する(元の処理は止まらない) */
export function withTimeout<T>(promise: PromiseLike<T>, ms: number = SUBMIT_TIMEOUT_MS): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  return Promise.race([
    Promise.resolve(promise),
    new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject(new SubmitTimeout()), ms);
    }),
  ]).finally(() => clearTimeout(timer));
}
