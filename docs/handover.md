# 引き継ぎ書（次セッション向け）

最終更新: 2026-12-08

このドキュメントは、別セッション（別の開発者・AIエージェント）が本プロジェクトを
継続開発するための引き継ぎ資料です。あわせて `docs/design.md`（設計書）と
`docs/development-plan.md`（当初計画）を参照してください。

**これまでの作業記録（日付ごとの詳しい経緯・原因・判断）は `docs/handover-history.md` に移しました**（2026-12-08）。
この引継書には「いまの状態・残っていること・作業の決まり・コードの要点」だけを置きます。
過去の経緯を調べるときは履歴のほうを日付や機能名で検索してください。

**今後の書き方**: 作業をしたら、①履歴（`docs/handover-history.md`）の末尾に日付の節を足し、
②この引継書の「2. 現在の状態」の「直近の変更」と「残っていること」を更新する。

---

## 1. これは何か

大波（oominami）向けの、アルバイト「従業員」の勤怠申告 → 給与計算 → 明細配信 →
税理士資料作成までを行う給与管理システム。**すでに本番稼働しており、実データでの
テスト評価フェーズ**に入っている。

- 本番URL: https://oominami-payroll.shinsekai.workers.dev
- 経費管理(別リポジトリ `richardx007/oominami-business`)も 2026-10-12 から同じアドレスの `/expense` で動く(この Worker の `worker.ts` が中継。設計書§31)
- 入店管理(別リポジトリ `richardx007/oominami-visit`)も 2026-11-15 から `/visit` で動く(同じく `worker.ts` が中継)
- リポジトリ: `richardx007/oominami-payroll`
- オーナー: richard.nishikawa@gmail.com（最初の管理者アカウント）

---

## 2. 現在の状態（2026-12-08 時点）

本番稼働中。給与計算・明細配信・税理士への送付は毎月の実運用で回っている。
同じアドレスで経費管理（`/expense`、2026-10-12〜）と入店管理（`/visit`、2026-11-15〜）も動いている（どちらもこの Worker の `worker.ts` が中継）。

### 本番で動いている主な機能
- 認証: 初回登録（メールのみ→リンク→パスワード設定）、ログイン、管理者発行のパスワード再設定、退職者のログイン拒否
- 権限: オーナー／システム管理者（オーナー以外の管理者）／リーダ（シフトの編集）／従業員。ダミー従業員（`status = 'dummy'`。設計書§33）
- 端末承認制（「記録だけ」の段階で運用中。試験対象の従業員だけ承認を求める。確認コードでの承認。設計書§28）
- 従業員管理（登録・編集・時給/税区分/昼食補助の履歴・退職・完全削除・招待）
- シフト予定表（確定/調整中モード・従業員による希望入力・ロック・リーダ・シフト変更通知・ICS 購読フィード）
- 勤務表（カレンダー入力・予実の突き合わせ・編集ロック・登録/修正者の表示）
- QR 打刻（標準カメラ／アプリ内の読み取り／アプリメニュー。位置の確認・未打刻の Web Push 通知）
- 給与計算（深夜・残業・昼食補助・前払金控除・立替の精算・月度途中の時給変更・源泉徴収税額表・税額仮計算）
- 締め処理・給与明細（画面・メール・PDF〈支払元・印〉）・従業員による明細 PDF と源泉徴収票のダウンロード
- 税理士への送付（CSV＋PDF 添付のメール・テスト送信・複数宛先）
- 日当レポート・日別実績（PDF/CSV）
- 配信（お知らせ・メール。5人ずつ送信）
- 営業カレンダー（HP 埋め込み・ポスター）と営業時間・勤務ルール、アプリの解説と操作説明ムービー
- 操作ログ（カテゴリ・実行環境・フリーワード検索・再読み込み。ブラウザから読む）
- 時刻・数値の入力欄は `TimeInput`／`NumericInput`（設計書§34）
- 毎日のバックアップ（`.github/workflows/backup.yml` → `oominami-payroll-backups`。経費の領収書も含む）

### 直近の変更（2026-11-17〜2026-12-08）
詳細は各コミットと `docs/handover-history.md` の同じ日付の節。
- **11/17** lint の対象から `.claude/**`（スキルの見本コード）を外した（`3678a6d`）。11/15 に残っていた「スキルの見本の lint エラー1件」はこれで解消。
- **12/01** バックアップの定時実行を毎時0分 → JST 03:17 にずらした（毎時0分は GitHub の定時実行が混み、5〜9時間遅れていた。`c040250`）。
- **12/01** Cloudflare Observability の料金改定（12/1〜）を確認。Workers Free なので課金なし・対応不要（`docs/cloudflare-observability-pricing-2026-12.md`、`8ff2d30`）。
- **12/02** バックアップの定時実行を JST 00:17（UTC 15:17）に変更（03:17 でも昼過ぎまで始まらなかったため。オーナー依頼。`df49008`）。
- **12/06** 操作ログの見出しの右端に再読み込みボタンと最終更新時刻（入店管理と同じ。`7d4261c`、自動デプロイ成功）。
- **12/08** QR 打刻: 掲示用 A4 で出勤・退勤の QR が両方写ったとき、アプリ内カメラが小さく写った退勤 QR を読んで退勤画面が開いていた。
  読めた QR を塗りつぶして読み直し、反対側の QR も見えたら進まずに案内を出す。操作ログの「打刻失敗」にも開いた経路（アプリ内QR／アプリメニュー／標準カメラ）と PWA/ブラウザを付けた（`0f56555`、自動デプロイ成功）。
- **12/14** レシートの Google ドライブへのバックアップを自分用の OAuth クライアントID（Secrets `GDRIVE_CLIENT_ID` / `GDRIVE_CLIENT_SECRET`）に切り替え。
  12/13 に共有クライアントIDの上限（`403 rateLimitExceeded`）で失敗したため。コピー先は新フォルダ `oominami-receipts-backup/expense-receipts`、
  旧フォルダ `oominami-backups/` は消さない（期限切れで消した分の原本がある）。12/14 の手動実行で 239件・46MB 成功（`docs/disaster-recovery.md` §2.3）。
- **12/08** 初回登録・ログイン（「パスワードを忘れたら」も）・パスワード設定の送信が失敗（Error 1102・通信の失敗）または30秒無応答のとき、
  ボタンを戻して「もう一度押してください」と出す（10/28 に初回登録が「送信中...」のまま止まった件。`src/lib/submit-retry.ts`、設計書§32「出たとき」）。

### 残っていること・未確認のこと
**要対応**
- `supabase/schema.sql` は 2026-12-08 に 2026-12-06 のバックアップの写しへ更新済み（それまでは 2026-07-28 時点のままだった）。
  自動では新しくならないので、スキーマを変えたら翌日以降のバックアップの `schema.sql` をコピーする。
  `supabase/migrations/` は完全な履歴ではないので、**障害で作り直すときはバックアップリポジトリの最新の `schema.sql` を使う**。
- 送信の失敗時の「もう一度押してください」（12/08 対応）が、本物の Error 1102 でどう見えるかは未確認。次に起きたときにオーナーに見てもらう。
- 退職者（ログインできない人）の源泉徴収票を管理者側から出す機能（10/10 時点で未対応）。
- 経費管理の `DeviceHint`・middleware はホーム画面アプリの目印に未対応（経費の端末記録は常にブラウザ名）。
- 旧営業カレンダーアプリ `oominami-calendar` の停止（9/17 に「1ヶ月ほど様子を見てから」としたまま）。
- HP（Wix）への営業カレンダー・本日の営業の埋め込み（10/12 時点でオーナーが貼る予定）。

**オーナーの実機・実運用での確認待ち（記録上は未確認のまま）**
- 配信の送信ボタンが送信後に「送信する」へ戻ること（11/01 の修正）。
- 一斉送信で回線が切れたとき 60 秒で待ち切る表示（10/31。回線を切らないと試せない）。
- 税理士の宛先の複数登録と、締めでの複数宛先への送信（10/26）。
- ダミーのバイト三郎での招待→登録→ホーム画面に追加の結果（端末一覧で「登録直後・自動」「アプリ」になるか。10/28）。
- 打刻後に勤務表へ自動で移ること（10/13。店舗で従業員に確認してもらう予定）。
- 12/08 の QR 読み取りの修正（次に掲示用 A4 の前で打刻したとき、操作ログの「打刻失敗」とあわせて見る）。

**判断待ち・様子見**
- Workers を Paid（月5ドル）にするか → 2026-10-18 に**無料プランのまま**と決定済み。月1回 `node scripts/cpu-report.mjs` で CPU を確認（トークンに Workers Observability: Read が要る）。
- iOS のホーム画面アプリでカメラの許可が何度も聞かれる件（iOS の仕様。10/13）。

---

## 3. 開発ワークフロー（重要）

### ブランチとデプロイ
- **main が本番**。main に push すると Cloudflare Workers Builds が自動でデプロイする
  （commit の check run `Workers Builds: oominami-payroll` で成否が分かる。`gh api repos/richardx007/oominami-payroll/commits/{sha}/check-runs`）。
- 作業は作業用のブランチで行い、ビルド・テストを通してから main へ。
- 🔴 **作業前とデプロイ前に必ず `git fetch origin main` して、`main...origin/main` に差が無いことを確かめる**。
  オーナーは複数の Mac で作業し、GitHub 上で `wrangler.jsonc` などを直接直すこともある
  （2026-10-30 に古い Mac から `npm run deploy` して本番が2分間古いコードに戻った）。
- `npm run deploy`（手元から直接デプロイ）を使うときは「①コミット → ②`npm run deploy` → ③`git push`」の順（§4「過去にハマった点」8）。
- 🔴 **依存を変えたら package-lock.json を npm 10 で作り直す**: Workers Builds の npm は 10.9.2。npm 11 で `npm install` すると
  ロックの項目が消えて自動デプロイが失敗する（10/18〜10/31 に全部失敗していた）。
  `npx npm@10.9.2 install --package-lock-only --ignore-scripts` → `npx npm@10.9.2 ci --ignore-scripts --dry-run` で確かめる。

### ローカル作業の基本
```bash
npm install
npm run lint       # ESLint（.claude/** は対象外）
npm test           # Vitest
npm run build      # Next.js ビルド（型チェック含む）
```
- **メール送信はローカルでは動かない**（cloudflare:sockets は本番Workersのみ）。
  メール周りの検証は本番デプロイ後に実機で行う。
- Workers 用ビルドの確認は `npx opennextjs-cloudflare build`。

### DBマイグレーション
- Supabase MCP の `apply_migration` で適用してきた（project_id: `zvrwkmriosaldjqpxdwi`。MCP 接続名は `supabase-oominami`）。
- 経費管理・入店管理と **同じ DB を共用**している。適用前の確認表・オーナーの了承・バックアップの確認は経費管理の `CLAUDE.md` の決まりに従う。
- 新しい表・ビューには同じマイグレーションで権限を明示（`CLAUDE.md`）。従業員に紐づく表には `*_hide_dummy` ポリシー。
- スキーマ変更後は `get_advisors`（security）で RLS 警告を確認する。
- SECURITY DEFINER 関数は匿名実行を revoke する運用（`email_registered` など、ログイン前に要るものだけ anon 許可）。
- マイグレーションのファイルは `supabase/migrations/` に保存してコミットする。`supabase/schema.sql` は自動では新しくならない（スキーマを変えたらバックアップの写しで更新する）。

---

## 4. 環境・シークレットの在り処（超重要）

| 設定 | 場所 | 変更方法 |
|------|------|---------|
| 送信元Gmail / 税理士アドレス / 会社名 / 責任者名 | DB `app_settings` | **管理画面「設定」→ メール設定** |
| GMAIL_APP_PASSWORD | Cloudflare **Secret** | ダッシュボードで Secret 登録（Plaintextにしない） |
| SUPABASE 公開URL/キー | `wrangler.jsonc` vars + `.env` | コード |

### 過去にハマった点（再発注意）
1. **Plaintext 変数はビルドで消える**: Cloudflare ダッシュボードで Plaintext として
   追加した変数は `wrangler deploy` のたびに消える。秘密情報は必ず **Secret**、
   非秘密の設定は **DB(app_settings)** か **wrangler.jsonc** に置く。
2. **NEXT_PUBLIC_* はビルド時埋め込み**: `.env`（コミット済み、公開値のみ）に
   ないとクライアントから Supabase に接続できず、登録画面が「送信中」で止まる。
3. **メール未着**: 送信成功でも iCloud 等で迷惑メール判定される。`Message-ID`
   ヘッダーは実装済み。運用では「初回は迷惑メール確認」を案内する。
4. **Cloudflare の「Retry build」を過去バージョンで実行しない**: Plaintext 変数が
   消える。設定変更後の反映は最新 main の再デプロイで行う。
5. **git proxy が一時的に 403 を返すことがある**: このセッション中に何度か発生。
   数十秒〜で自然回復する。回復しない場合は GitHub MCP の `create_or_update_file` で
   個別ファイルを push する回避策あり（ただしこれも同時に 403 になることがある）。
6. **一括 sed 置換の二重変換に注意**: 「雇用者」「バイト」→「従業員」を sed で置換した際、
   「バイトの雇用者」→「従業員の従業員」、「アルバイト」→「アル従業員」の崩れが発生した。
   置換後は `grep -rn '従業員の従業員\|アル従業員'` 等で確認すること。
7. **オーナーが GitHub 上で wrangler.jsonc / コードを直接編集する**ことがある。
   作業前に必ず `git fetch origin main` で最新を取り込む。
8. 🔴 **`npm run deploy`（`opennextjs-cloudflare build && deploy`）は「コミット済みかどうか」を見ない**。
   PWA の更新バナーが検知する `SW_VERSION` はビルド時点の `git rev-parse --short HEAD` から生成される
   （`scripts/generate-sw.mjs`）ため、**変更をコミットする前にデプロイすると、コード自体は最新化されて
   いるのに `SW_VERSION` が変わらず更新バナーが一切出ない**（2026-08-23に発生・原因究明済み）。
   手順は必ず「①コミット → ②`npm run deploy` → ③`git push`」の順で行うこと（本セッションの節参照）。
   なお `wrangler whoami` が通れば（＝`CLOUDFLARE_API_TOKEN` が環境に設定済みなら）ローカルから直接
   `npm run deploy` できる。GitHub 連携の自動ビルド（main push）と両方が動く経路なので、
   手動デプロイ後に push すると同じ内容で2回デプロイされる形になるが実害はない。
9. 🔴 **本アプリはCloudflare Workers Freeプラン（CPU時間の既定上限10ms・サブリクエスト数にも上限）**。
   サーバーアクションで「プレビュー取得（重いDB問い合わせ）」→「本番実行（同じ問い合わせをもう一度）」
   という2段構えの実装をすると、それだけでリクエストがリソース上限に触れて丸ごと失敗しうる
   （2026-08-25、税理士向けメールにPDF添付を追加した際に発生。SMTP送信自体は成功して`activity_logs`
   にも記録されるのに、Workerがレスポンスを返す前後で失敗しブラウザには汎用の「This page couldn't
   load / A server error occurred」しか出ないため原因特定に時間がかかった）。**同じ重い問い合わせを
   1回にまとめる**（先に取得した結果を後続のアクションへ引数でそのまま渡す）のが対処法。詳細は
   設計書「15.4」参照。

---

## 5. コード上の要点（変更時に見るべき場所）

- 給与計算を変えるとき: `src/lib/payroll.ts`（純粋関数）+ `payroll.test.ts` を必ず更新。
  DB集計は `src/lib/payroll-data.ts`。
- 給与期間（26日〜25日）の定義: `src/lib/period.ts`。締め日・支払日ルール・`todayJST()` はここ。
- メール本文・送信: `src/lib/email.ts`（設定取得・本文生成・添付・リトライ）、`src/lib/smtp.ts`（SMTP・multipart・タイムアウト）。
- 交通費の内訳・カレンダー表示: `src/app/(employee)/timesheet/ui.tsx`。祝日は `src/lib/holidays.ts`。
- 初回登録フロー: `/register`（メールのみ・OTP送信・`friendlyOtpError`）→ `/auth/callback`（検証なしのリダイレクトのみ）
  → `/auth/confirm`（「続ける」ボタン押下時に`verifyOtp`実行、setup=1判定）→ `/set-password`。
  `/auth/callback`が即座に検証していた旧実装はメールのセキュリティスキャナーによる自動先読みでトークンが
  消費される不具合があったため2026-07-18に`/auth/confirm`経由に変更(`docs/handover-history.md` の 2026-07-18 の節)。
  `/set-password`（`src/app/set-password/page.tsx`）は `updateUser` で設定。8文字以上＋英数字混在必須。
  **過去パスワードとの一致チェックは不要**方針のため、GoTrue の `same_password` エラーは成功扱いにして `/` へ進める
  （同一パスワードで再設定可）。
- 税額表の取込・国税庁リンク: `src/app/admin/settings/{page,ui,actions.ts}`（`importTaxTable`）。甲欄0〜7人＋乙欄を保持。
  取込済みデータは年選択の表で表示。国税庁DLページ（No.2502）への外部リンク＋コピペ手順を UI に併記。
- **パスワード再設定（管理者発行）**: `src/app/admin/employees/actions.ts` の `resetEmployeePassword`、
  検証は `src/app/auth/confirm/page.tsx`（`token_hash`+`verifyOtp`、ボタン押下時のみ実行）。
  `src/app/auth/callback/route.ts`は検証を行わず`/auth/confirm`へリダイレクトするだけ。
  **Supabase「Reset password」テンプレート依存**。認証パターンの解説はスキル `.claude/skills/supabase-invite-auth/`。
- RLS/権限: DBの関数 `is_admin()` 等（Supabase側）。画面ガードは `src/lib/auth.ts`。
- 従業員の登録/編集・No自動採番: `src/app/admin/employees/{actions,ui}.tsx`（`addEmployee`/`nextEmployeeNo`/`updateEmployeeProfile`/`resetEmployeePassword`）。
  氏名・ふりがな・ニックネーム・メールアドレスの入力順で登録・編集する（ふりがな/ニックネームは任意・同じ行に横並び）。
- ダッシュボードのカレンダー: `src/app/admin/DashboardCalendar.tsx`。集計は `admin/page.tsx`。
- 勤務表(管理者): `src/app/admin/timesheet/{page,actions}.ts`。UIは従業員用 `src/app/(employee)/timesheet/ui.tsx`
  の `TimesheetCalendar` を共用（`save`/`del`/`basePath`/`employees` などを props で受ける）。入力スキーマは
  `(employee)/timesheet/schema.ts`。※旧「勤務実績 `admin/hours`」は廃止済み。
- 期間ステータス表示: `src/lib/period-status.ts`（ホーム・締め処理・税理士資料で共用。配色を変えるならここ1か所）。
- 管理ナビ/ロゴ/配色/バージョン表示: `src/app/admin/nav.tsx`（`AdminSidebarNav`/`AdminBottomNav`・アイコン）・
  `src/app/admin/layout.tsx`。`ver.` は `NEXT_PUBLIC_BUILD_TIME`（`next.config.ts` で生成）。ロゴ実体は `public/logo.svg`。
- 税理士資料の自動送信/CSV: `src/app/admin/report/{actions,ui}.tsx`（`sendTaxReport`/`buildTaxReportCsv`。
  page は廃止し、締め処理画面 `admin/close` から ui のアイコンボタンを利用）。
- 連絡のCC・管理者宛先: `src/app/admin/notices/actions.ts`・`src/lib/email.ts`（`getAdminEmails`）。
- お知らせ未読バッジ: `src/app/(employee)/{layout,nav}.tsx`（localStorage `notices_seen_at` + `useSyncExternalStore`）。
- 操作ログ: 記録ヘルパー `src/lib/log.ts`（`log_activity` RPC）、閲覧 `src/app/admin/logs/page.tsx`、DB関数 `log_activity`
  （90日自動削除・削除も記録）。記録追加は各アクションで `logActivity("種別", "詳細")` を呼ぶだけ。
- PWAアイコン生成: `scripts/generate-icons.mjs`（手動実行。sharp で PNG 生成。ビルドには含めない）。
- **認証メールの発行（超重要）**: 初回登録は `src/app/register/actions.ts` の `sendRegisterLink`、
  再設定は `admin/employees/actions.ts` の `resetEmployeePassword`・`login/actions.ts` の
  `requestPasswordReset`。**いずれも `createClient({ flowType: 'implicit' })` で送る**こと
  （PKCE だと別端末で開いたリンクが失敗する）。Supabase の Magic Link / Reset password テンプレートは
  `{{ .TokenHash }}` リンク必須。認証パターンはスキル `.claude/skills/supabase-invite-auth/`。
- 従業員の完全削除: `admin/employees/actions.ts`（`deleteEmployee`/`countEmployeeWorkEntries`）＋
  DB 関数 `delete_employee`/`count_employee_work_entries`。UIの2段階警告は `admin/employees/ui.tsx`。
- 勤務表の時刻入力（1行3カラム・iOS重なり対策）: `(employee)/timesheet/ui.tsx` の `timeInputClass`。
- **夜中0時の表記統一（0時に統一）**: `src/lib/shifts.ts` の `normalizeSlotTime()` が "24:00"→"0:00"
  （時を `% 24`・分2桁・時の先頭ゼロなし）へ変換。`parseSlots`/`buildShiftMap`/`customTimeParen`/`rawHour`
  すべて 0時基準で表示する。保存側でも正規化（設定画面 `admin/settings/actions.ts` `updateShiftSlots`、
  シフト割当 `admin/shifts/actions.ts` `assignShift`）。DB既定値・既存値は
  マイグレーション `20260724_normalize_midnight_zero.sql` で '24:00'→'0:00' に更新済み。
  ※処理は元々 `norm_hhmm`(SQL)・`toInputTime`(TS) が `% 24` で 24:00 と 0:00 を同一視していたため、
  この統一は表示のみで予実突き合わせ・給与計算の結果を変えない（安全）。
  勤務表の予実(上下段)では予定行も `shift.startInput`/`endInput`(HH:MM 2桁)で表示し、下段の実績と
  桁を揃える(`(employee)/timesheet/ui.tsx`)。
- **営業カレンダー(外部サービス)への導線**: 別セッション運用の「オオミナミ営業カレンダー」
  (`https://oominami-calendar.shinsekai.workers.dev`)への参照リンクのみをハンバーガーメニューに追加
  (方式A=参照。給与システム側にカレンダー描画・Google APIキーは持たない)。リンク先はポスター表示
  `?poster`(`target="_blank"`)。従業員`(employee)/nav.tsx`・管理者`admin/nav.tsx`双方の「勤務ルール」の
  直下に配置。従業員ナビのPC/iPad行は項目が増えたため`lg:grid-cols-6`→`lg:grid-cols-8`に変更。
  画面内iframeは不採用。ツールバー連携等の追加要望があればカレンダー側セッションに依頼する。
- **QR打刻: 交通費デフォルト表示の修正(2026-07-25)**: 従来は「交通費が入力済み(>0円)の直近の日」を
  検索してデフォルト表示していたため、普段は交通費が不要な人が臨時で1回だけ入力すると、その内容が
  その後ずっと初期表示され続ける不具合があった。`clock/page.tsx`で「当日以前の直近1件」の勤務記録を
  そのまま使うように変更(0円の日が直近ならデフォルトも0円=交通費欄が空になる)。手段は未入力なら
  「鉄道」に戻す。
- **QR打刻画面のUI改善(2026-07-25)**: 交通費欄に「クリア」ボタン追加(From/To/金額を空にする。
  `clock/ui.tsx`)、直近入力のプレビュー表示を灰色→濃いグリーンの太字に(気づきやすくするため)、
  説明文「手段・区間・金額が〜」「打刻時刻はサーバーの〜」を削除。交通費の初期値は`clock/page.tsx`で
  直近(当日以前)の勤務記録をそのまま使うよう変更(以前は「交通費が入力済みの直近日」を探していたため、
  臨時で1回だけ交通費を入力した人にその後もずっと表示され続ける不具合があった)。
- **カレンダーの色分け(2026-07-25)**: シフト予定表(予定=ブルー)の曜日ヘッダーを`bg-blue-50`に、
  勤務表(実績=グリーン)の曜日ヘッダーを`bg-green-50`に(`ShiftSchedule.tsx`/`timesheet/ui.tsx`)。
  勤務表の予実一覧の交通費表示も灰色→濃いグリーンの太字に。
- **操作ログのニックネーム優先表示(2026-07-25)**: ログ一覧の「名前」列(`actor_name`)は
  `log_activity()`(SQL)が記録時点で`nickname || name`を保存するよう変更(マイグレーション
  `20260725_log_activity_nickname.sql`)。時給変更・税区分変更の詳細文(`employees/actions.ts`)も、
  それまで生の`employee_id`(UUID)を出していたのをニックネーム優先の表示名(`employeeLabel()`)に修正。
- **QR打刻: 締め済み期間へのエラーメッセージ明確化(2026-07-25)**: 給与期間が月末より早く締められた
  状態で当日QR打刻すると、`work_entries`のRLS(`is_period_open`)により挿入/更新が拒否され、従来は
  「出勤/退勤の登録に失敗しました」という原因不明のエラーになっていた。`clock/actions.ts`の
  `punchClock()`で、打刻処理の前に`is_period_open(date)`RPC(authenticated実行可)を呼び、締め済みなら
  「既に今月は締められています。管理者にご連絡ください。」を返すよう変更。念のため、RLS違反(Postgres
  エラーコード`42501`)を検知した場合も同じメッセージにフォールバックする(`isRlsViolation()`)。
  ※本番で実際にこの状態が発生(2026-07-25、7月分の期間が最終日より前に締められていた)し、複数の
  従業員の打刻が失敗した。該当期間は締め解除して復旧済み。
- **残業手当(1日8時間超過分に時給25%増)**: `lib/period.ts`の`overtimeMinutes(workedMinutes)`(8h=480分を超えた分)、
  `lib/payroll.ts`の`computePayslip()`に`overtime_minutes`/`overtime_pay`を追加(深夜手当と同じロジックで日単位切り捨て、
  課税対象額・総支給額に加算)。DB`payslips`に`overtime_minutes`/`overtime_pay`列を追加
  (マイグレーション`20260724_add_overtime_pay.sql`)。反映箇所: 締め処理表(`admin/close/page.tsx`。
  うち深夜の次に「うち残業」、深夜手当の次に「残業手当」)、CSV(`admin/report/actions.ts`の`buildCsv()`。
  税理士送付・ダウンロード共通)、給与明細メール(`lib/email.ts`の`buildPayslipMailText()`。残業がある時のみ内訳表示)、
  従業員の給与明細画面(`(employee)/payslips/page.tsx`。残業がある時のみ内訳表示)、勤務表の予実一覧
  (`(employee)/timesheet/ui.tsx`の`WorkList`。実績行に`(深夜)<残業>`の順で表示、凡例に「&lt;&gt;内は残業」追加)。
  Vitestに2件追加(計27件)。
- **シフト予定表の1日始まり切替**: 設定「シフト枠」のチェックボックス`shift_month_start`(既定'0'=26日始まり)。
  `lib/period.ts` の `shiftPeriodFor(p, monthStart)`/`monthPeriodOf`/`currentMonthPeriod` が暦月/給与期間を切替。
  `loadShiftData(supabase, p)` が `get_shift_settings`(RPCに`shift_month_start`を追加)からフラグを読んで
  期間を決める。**勤務表(給与計算)は常に26日始まり**でこの設定の影響を受けない。
  マイグレーション `20260724_shift_month_start.sql`。
- **前払金(日当)の控除(2026-07-26)**: 給与期間が「前月26日〜当月25日」のため、開店直後などに日当を現金で
  手渡すと同じ勤務が月末給与にも含まれて二重払いになる。日当を`advance_payments`に記録し、
  **差引支給額からのみ控除**する(`net_pay = gross_pay - income_tax - advance_deduction`)。
  **総支給額・課税対象額・源泉所得税は期間全体で計算し前払金の影響を受けない**(所得の控除ではなく既払い分の
  精算のため、源泉徴収は月額表による月単位の計算のまま)。`advance_payments`は**(employee_id, work_date)で一意**、
  `work_date`は支払日ではなく**対象の勤務日**で、これにより前払いした勤務と控除が必ず同じ給与期間から
  差し引かれる(支払日で紐づけると月跨ぎで控除がずれて二重払いが再発する。**この不変条件を壊さないこと**)。
  締め済み・支払済み期間の日は`setAdvancePayment`が変更を拒否する。マイグレーション
  `20260726_advance_payments.sql`。反映箇所: 日当画面/締め処理表/給与明細メール/従業員明細/税理士CSV
  (いずれも0円のときは行を出さない)。Vitestに2件追加(計29件)。詳細は設計書§11。
- **【重要・撤回済み】給与計算の「運用開始日」(A案)は不採用**: 一度`app_settings.payroll_start_date`で
  給与期間の開始日を繰り下げる実装を入れたが、「7月分も含めて8月に源泉徴収を計算する」という
  オーナー判断により**同日中に全て撤回**した(コード・DBの設定値とも削除済み)。同種の要望が出ても
  期間の繰り下げではなく前払金方式で対応すること(源泉徴収を月単位に保てるため)。
- **日当レポート(`/admin/daily`)**: 任意期間の「従業員×日ごと」の勤務時間・支給額一覧(`lib/daily-report.ts`)。
  **計算方法は月次の給与計算と完全に同一**(標準休憩の導出・深夜25%増・8h超の残業25%増・昼食補助・日単位切り捨て。
  時給と昼食補助(従業員別`lunch_allowance_rates`)はその勤務日時点で有効な設定を使い、昼食補助は
  当日だけの上書き`lunch_change_amount`があればその額を使う)。**給与計算ロジックを変更したらこちらも合わせること**。
  列順は 日付(固定列)/支給額/前払金/出勤/... で、スマホで横スクロールせず支払状況を確認できるようにしている。
  CSVの列順は勤務内容順のまま(画面=支払確認用・CSV=記録用として意図的に分けている。オーナー了承済み)。
  **期間指定は給与明細画面と同じ月度単位**(`?p=YYYY-MM`・前月/翌月移動。2026-07-27に任意日付範囲から変更)。
  前払金が「勤務日」で給与期間から控除される以上、確認単位も給与期間に揃うのが自然なため。
  画面上部は 月度セレクタ＋「日当設定」見出し＋説明文2行、合計枠は開閉式(既定=閉)でCSV/印刷ボタンを内包する。
  **従業員の見出しはニックネーム優先(未設定なら氏名)**。CSVは帳票のため氏名のまま(2026-07-27)。
- **【再発3回目】`useTransition` による体感の遅さ・pending 固着**: pending はサーバーアクションの完了ではなく
  **`revalidatePath`/`router.refresh` による再レンダーの適用まで解除されない**。表の複数行のボタンを続けて
  タップすると後の行の遷移が先の行の再レンダーに巻き取られ「記録中...」のまま固まる
  (**保存自体は成功している**)。自前の`useState`＋`finally`で必ず解除し、押下直後はローカル状態で表示を
  切り替えること(`admin/daily/ui.tsx`の`AdvanceToggle`が実装例)。
  **同じ事象は締め処理でも発生済み**(上記「締め処理『処理中...』固着の解消」)。
  **サーバーアクションを呼ぶボタンでは`useTransition`を使わないことを既定のルールとする。**
  2026-07-27にはシフトの枠ボタンでも同じ構造(`startTransition`＋`await`＋`router.refresh()`)により
  「押してから約1秒カレンダーが変わらない」状態になっていた。**ローカル状態を先に書き換える楽観的更新**に
  変更して解消(`ShiftSchedule.tsx` の `local`/`serverRef`/`savingCount`)。サーバー props が変わったら
  ローカルへ同期するが、**保存中(`savingCount > 0`)は同期を見送る**(未反映の操作が消えてちらつくため)。
  なお同期判定に `useRef` を使うと lint(`react-hooks/refs`「Cannot access ref value during render」)に
  引っかかるので **state で持つこと**。
- **固定列とヘッダーのz-index(2026-07-26修正)**: モバイルヘッダー(`admin/layout.tsx`/`(employee)/layout.tsx`)と
  表の固定列(`sticky left-0 z-10`)が**どちらも`z-10`**で、DOM順で後ろの表セルがヘッダーの上に描画されていた。
  ヘッダーを**`z-30`**に変更(下部タブ`z-40`・ハンバーガーのシート`z-30`より下、固定列`z-10`より上)。
  新しく固定列付きの表を足すときは`z-10`のままにすること。
- **管理者メニューの並び(2026-07-26変更)**: スマホ下部タブの主要4項目は シフト/勤務表/給与明細/**日当**。
  **従業員**はハンバーガー(その他)に移動。PCサイドバーは シフト/勤務表/給与明細/日当/従業員/配信/設定/操作ログ。
- **アプリからの打刻導線(2026-07-27)**: 従業員ハンバーガーの一番上「出退勤の記録」→ 下部シートで
  出勤/退勤/キャンセル → `/clock?type=in|out&from=<現在のパス>`。打刻画面は `from` を検証して `backHref` とし、
  **打刻前と打刻成功後の両方に「戻る」**を出す(QR経由は `from` が無いので従来どおり戻るは出ない)。
  **`from` は必ず `clock/page.tsx` の正規表現で検証してから使う**(オープンリダイレクト対策)。
  確認シートを画面中央でなく**下部**に置いているのは、ナビが `z-10` でスタッキングコンテキストを作るため
  内側の要素をヘッダー(`z-30`)より前に出せないから(中央に置くとヘッダーに重なる)。
  PC/iPadの横並び行にも追加したため `lg:grid-cols-8`→`lg:grid-cols-9`。詳細は設計書§12。
- **ログイン時の端末情報記録(2026-07-27)**: 操作ログ「ログイン」に 起動方法/デバイス/OS/ブラウザ を併記
  (例: `staff@example.com / PWA / iPhone / iOS 18.5 / Safari 18`)。**PWAかブラウザかは User-Agent では
  判別できない**(display-mode はウィンドウの状態でヘッダーに乗らず、サーバー側では取得不可)ため、
  ログイン画面のクライアント側で `navigator.standalone` と `(display-mode: ...)` を見て判定している。
  UA解析は `lib/client-info.ts` の `parseUserAgent()`(純粋関数・テスト9件)。**判定順が重要**で
  Edge→Chrome→Safari の順に見る(EdgeのUAは"Chrome"を、ChromeのUAは"Safari"を含むため)。
  **iPadOS 13以降は Macintosh を名乗る**ので `navigator.maxTouchPoints > 1` で iPad と判定している。
  記録失敗はログインを妨げない(try/catchで無視)。詳細は設計書§6.3。
- **用語「月度」(2026-07-27統一)**: 25日締めの給与期間(前月26日〜当月25日)を指す月の表現は
  **「○年○月度」**に統一した(以前は「○月分」)。実装は `lib/period.ts` の `periodOf()` の `label` 1箇所で、
  勤務表・給与明細・日当のカレンダー月選択、`pay_periods.period_label`、給与明細メール・税理士メールの
  件名まで全て波及する。**暦月**(シフトの「1日始まり」設定で使う `monthPeriodOf()`)は月度ではないので
  **「○年○月」のまま**。既存の `pay_periods.period_label` はSQLで一括置換済み
  (`update pay_periods set period_label = replace(period_label,'月分','月度')`)。
- **配色「予定=ブルー / 実績=グリーン」(2026-07-27統一)**: 実績側のグリーンは Tailwind の `green` だと
  彩度が高すぎるため、彩度を抑えたセージ系を `globals.css` の `@theme inline` に独自定義している
  (`--color-result-50/100/200/700` → `bg-result-100` 等が自動生成)。**色味を変えるならこの1箇所だけ**。
  適用箇所: 勤務表カレンダーの曜日行・予実一覧の実績、給与明細/日当の表の見出し行・カード見出し帯・枠線。
  シフト予定表(=予定)はブルーのまま。
- **シフトの「確定/調整中」モード(2026-07-27追加)**: 月ごとに `shift_modes` で保持。調整中は従業員が
  **自分の希望だけ**を編集でき、確定は管理者のみ編集。**表示はどちらのモードでも常に全員分**
  (希望のぶつかりが見えたほうが当人同士で調整できるため。※初版では他人の希望を隠していたが同日中に変更)。
  希望と確定は**同じ `shift_assignments`** に持ち、モード切替でデータは移動せず編集可否だけが変わる。
  **既定モード(レコードが無い月)は「翌月度以降=調整中/今月度以前=確定」で、同じ規則がDBの
  `is_shift_draft()` とTSの `defaultShiftMode()` の2箇所にある。片方だけ変えないこと**
  (ずれると「画面では編集できるのに保存が弾かれる」状態になる)。
  参照ポリシーは `using (true)` のまま。書き込みは `shift_assignments_self_draft_{insert,update,delete}`
  (本人 かつ 調整中の月)で制御し、`assignShift`/`clearShift` の `canEditShift()` は画面に理由を返すための
  もので**最終的な担保はRLS**。画面側は `editableEmployeeId` prop で自分以外の行を読み取り専用にする
  (行は隠さない)。**モードの切り替えUIはモードバッジ自体がボタン**で、タップすると確認ダイアログ
  (「確定しますか？」/「調整中に戻しますか？」＋はい・キャンセル)を経て切り替わる(2026-07-27)。
  誤タップで従業員の編集可否が変わる影響が大きいため確認を必須にしている。詳細は設計書§13。

## 6. 未実装・改善候補（バックログ）

優先度は状況により再判断すること。

- [x] **Supabase 休止対策**: 専用のCron pingは未実装のままだが、**毎日03:00の自動バックアップ
      （`.github/workflows/backup.yml`）が`pg_dump`でSession pooler経由の実DB接続を行うため、
      これ自体が「未アクセスによる一時停止」を回避する活動として機能している**（2026-08-08確認。
      Supabase公式ドキュメント: 一時停止は過去7日間のDBアクティビティが基準で、ダッシュボード
      閲覧に限らずAPI/DB接続でのクエリも活動としてカウントされる）。専用Cron pingを別途追加する
      必要性は低い。
- [ ] **E2Eテスト**: 締め〜配信の一連フローの自動テストは未整備。本番運用中でも実施は可能
      （2026-08-08時点の見解）。Playwright等でテスト用アカウント・テスト期間データを使って
      本番DBに対して行う方法と、Supabaseの開発ブランチ（`create_branch`）を使い本番から分離した
      環境でE2Eを回す方法がある。後者のほうが安全（本番データに影響しない）だが、開発ブランチは
      Pro以上のプラン機能のため、現状の無料プランでは前者（本番DB＋テスト専用アカウント）が現実的。
      着手する場合は方針を別途相談のうえ設計する。
- [x] **税理士へメール自動送信**: 実装済み（CSV自動添付・申し送り追記・宛名「氏名+様」）。
      なお添付は **CSV**。PDF での自動添付が必要なら別途サーバー側PDF生成（@react-pdf等）が要る（2026-10-10 に PDF 添付を再追加済み。§2）。
- [x] **PWA自動更新**: 実装済み（fetch非介入の最小SW + 更新バナー + ロゴ1タップ更新 + ver.表示）。
      ⚠️ Cloudflareでは `@serwist/next` の `defaultCache`／webpackビルド切替は使わないこと（本番障害の原因）。
      iOS用 PNG アイコン（192/512・apple-touch-icon）整備済み。
      残・任意課題: オフラインキャッシュが必要になった場合の設計（現状は更新通知のみでキャッシュしない）。
- [ ] **Supabase メールテンプレ依存の注意（要確認: 3テンプレ全て）**: 初回登録・パスワード再設定は
      「Magic Link」「Reset password」「Confirm signup」の**3つとも**`{{ .TokenHash }}`リンクである
      ことに依存。どれか1つでも初期化/変更すると壊れる（design.md「4. 認証・ロール」参照。
      「Confirm signup」は2026-07-19に見落としが発覚し修正済み）。
- [x] **セキュリティレビュー(2026-07-18)**: 致命的1件・危険4件・勧告5件を全件対応済み。
      詳細・今後の追跡は `docs/security-review-2026-07-18.md` 参照。
- [ ] **Supabase 漏洩パスワード保護は無料プランで利用不可**: Proプランへのアップグレード判断待ち
      （現状はアプリ側の代替策＝英数字混在必須化のみで運用。design.md「6.1 セキュリティ」参照）。
- [x] 給与明細のPDF体裁 → 従業員個別の給与明細PDF（支払元・印）を 2026-09-11 に追加、10/09 にデザイン刷新。
- [ ] 会社名・住所などを給与明細/税理士資料の帳票ヘッダーに反映（company_name は
      メール差出人名のみ利用中）。締め処理/税理士画面には交通費内訳（手段/区間）は未表示。
- [ ] **Supabase 認証メール本文の日本語化は見送り中**: カスタムSMTP（自社Gmail）は設定済みで
      送信自体はできるが、⚠️ **件名/本文テンプレート（Authentication → Emails）の編集は無料
      プランでは不可・有料プランが必要とオーナーが記憶しており**（2026-08-20確認）、既定の
      英語文面のまま運用している。実際に無料プランで編集できないか再確認できれば着手できる
      （テンプレ推敲は手伝える）。
- [x] 88,000円以上の源泉税額表データの投入 → **投入済みを確認**（2026-08-08）。
      `withholding_tax_table`に2026年分232行（金額範囲 105,000〜740,000円）が登録済み。
      翌年分が必要になった時期が来たら、「税額表」画面（2026-08-22に設定画面から独立。
      Excelファイルのアップロードにも対応済み）から追加投入すること。
      ⚠️ 「105,000〜740,000円」という範囲自体は令和8年分として正しいが、
      **表の最小登録額(105,000円)未満の帯を甲欄・乙欄とも一律0円と誤判定するバグが
      2026-08-21に発覚し修正済み**（詳細はdesign.mdの`computeIncomeTax()`の項「🔴 バグ修正」、
      および本ファイルの「乙欄・課税対象額88,000〜105,000円の従業員が源泉所得税¥0になる」
      セクション参照）。
- [ ] **日当・前払金の実運用フィードバック反映**（2026-07-27オープン。必要最低限の要件は満たした状態で
      本番投入しており、実業務で追加要望が出る想定）。
- ⚠️ **テストデータは意図的に残してある**（バイト太郎・バイト次郎は 2026-10-28 にダミー従業員にした。2026-07-26時点：`work_entries` 15件〈7/25まで〉、`payslips` 7件、
      `advance_payments` 2件〈バイト太郎 7/1・7/7〉）。**検証用にオーナー了承のうえ残す判断**のため、
      勝手に削除しないこと。いずれも 2026年8月分の給与期間（7/26〜8/25）には含まれないため給与計算に影響しない。
- [x] **7月分実績をシステム外処理にするための退職者複製案**: 2026-08-20に実施済み。
      詳細は `docs/handover-history.md`「7月分実績の退職者複製案」末尾の実施記録参照。
- [x] **シフトのカレンダー連携（ICS購読フィード）**: 2026-09-17実装。Yahoo!カレンダーへの自動連携は不可
      のため断念し、従業員ごとの ICS 購読フィードで対応。詳細は `docs/handover-history.md`「シフトのカレンダー購読フィード
      （2026-09-17）」参照。

---


## 7. すぐ使えるコマンド集

```bash
# 依存インストール & ビルド & テスト
npm install && npm run build && npm test

# 作業ブランチで作業 → main へ反映
git fetch origin main
git status -sb                       # main...origin/main に差が無いこと
git checkout -b <作業ブランチ> origin/main
# （編集）
npm run lint && npm test && npm run build
git add -A && git commit -m "..."
git push -u origin <作業ブランチ>
git checkout main && git merge --ff-only <作業ブランチ> && git push origin main
```

- Supabase 操作は MCP ツール（project_id: `zvrwkmriosaldjqpxdwi`）。**MCP接続名は`supabase-oominami`
  固定**（2026-08-16、`.mcp.json`+`CLAUDE.md`で運用ルール化。他アプリ・別アカウントと接続名を
  混在させないための取り決め。詳細・セッション開始時プリフライト手順はリポジトリ直下の`CLAUDE.md`
  参照）。
- GitHub 操作は `gh` CLI か GitHub MCP ツール（`richardx007/oominami-payroll`）。
- デプロイは main push による自動ビルド（**Cloudflare Workers Builds**、GitHub App
  `cloudflare-workers-and-pages` 連携。push した commit に対する check run
  `Workers Builds: oominami-payroll` の成功/失敗でビルド結果が分かる。
  `gh api repos/richardx007/oominami-payroll/commits/{sha}/check-runs` で確認可能）。
  **加えて、`npm run deploy`（`opennextjs-cloudflare build && opennextjs-cloudflare deploy`）で
  ローカルから直接デプロイすることも可能**（2026-09-02、ローカルCLIセッションで確認。working treeを
  直接Cloudflareへアップロードするため**`git push`していなくても・コミットしていなくても実行できて
  しまう**）。この2経路は独立しているため、**ローカルで`npm run deploy`した後に該当コミットをpushすると、
  Workers Builds が同じ内容をもう一度自動ビルド・デプロイする**（結果は同一なので無害だが、二度手間・
  ビルドログの混乱を避けたい場合はどちらか一方に統一すること。通常はpush（自動）に任せ、緊急時のみ
  ローカルデプロイを使うのが安全）。**Cloudflare MCP ツールで同一アカウント内の Worker 情報
  （`workers_list`/`workers_get_worker`等）は参照可能**（2026-07-29確認）。ただしデプロイ状況の
  詳細確認はダッシュボード（Deployments タブ）の方が確実。
- Supabase の Session pooler（`*.pooler.supabase.com:5432`）へは、この環境（Claude Code on the web）の
  ネットワークポリシー上 `psql` 等での直接接続はできない。DB復元テスト等で実際に `psql` を叩く必要が
  あるときは、オーナーのローカル端末で実行してもらう（2026-07-29のDR復元テストで判明）。
