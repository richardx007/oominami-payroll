import { afterEach, describe, expect, it, vi } from "vitest";
import { SubmitTimeout, withTimeout } from "./submit-retry";

describe("withTimeout", () => {
  afterEach(() => {
    vi.useRealTimers();
  });

  it("時間内に終われば結果をそのまま返す", async () => {
    await expect(withTimeout(Promise.resolve(42), 1000)).resolves.toBe(42);
  });

  it("元の失敗はそのまま投げる(Error 1102 の「unexpected response」など)", async () => {
    await expect(
      withTimeout(Promise.reject(new Error("An unexpected response was received from the server.")), 1000)
    ).rejects.toThrow("unexpected response");
  });

  it("返事が来なければ時間切れで SubmitTimeout", async () => {
    vi.useFakeTimers();
    const p = withTimeout(new Promise(() => {}), 30_000);
    const check = expect(p).rejects.toBeInstanceOf(SubmitTimeout);
    await vi.advanceTimersByTimeAsync(30_000);
    await check;
  });

  it("then だけを持つもの(Supabase の問い合わせ)も待てる", async () => {
    const thenable = { then: (ok: (v: string) => void) => ok("done") } as unknown as PromiseLike<string>;
    await expect(withTimeout(thenable, 1000)).resolves.toBe("done");
  });
});
