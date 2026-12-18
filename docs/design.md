# 給与管理システム 設計書

最終更新: 2026-10-12
対象リポジトリ: `richardx007/oominami-payroll`
本番URL: https://oominami-payroll.shinsekai.workers.dev

> UI: ブランドロゴ（`public/logo.svg`、新世界オオミナミ）を各ヘッダー左上に表示。
> メニューバーはネイビー（`#152449`）で統一。

---

## 1. システム概要

アルバイト従業員（本システムでは「従業員」と表記）の勤務時間・交通費申告をもとに
給与を計算し、給与明細の配信および税理士向け資料の作成・送付までを行う、
小規模事業者向けのシンプルな給与管理システム。

- 締め日: 毎月25日（対象期間は前月26日〜当月25日）
- 支払日: 月末
- 給与 = 時給 × 勤務時間 + 深夜勤務手当（22:00〜翌5:00の勤務に時給25%割増）+ 残業手当（1日8時間超過分に時給25%割増）
  + 交通費実費 + 昼食補助（勤務日ごとに従業員別の設定額。当日だけの上書きがあればその額）− 源泉所得税

### スコープ外
- 年末調整、社会保険・雇用保険の管理
- 銀行振込連携（支払いは手動）
- 正社員給与（月給制）

---

## 2. 技術スタック

| 項目 | 採用技術 |
|------|---------|
| フロントエンド | Next.js 16（App Router）+ TypeScript + React 19 |
| スタイル | Tailwind CSS v4 |
| ホスティング | Cloudflare Workers（`@opennextjs/cloudflare` アダプター） |
| DB / 認証 | Supabase（PostgreSQL + Auth） |
| メール送信 | Gmail SMTP（自前の最小SMTPクライアント `src/lib/smtp.ts`、multipart添付対応） |
| バリデーション | Zod v4 |
| テスト | Vitest（給与計算ロジック） |
| PDF | ブラウザの「印刷 / PDF保存」機能を利用（専用ライブラリなし） |
| 祝日 | holidays-jp（`https://holidays-jp.github.io/`）から実行時fetch、1日キャッシュ |

### 外部サービスの識別子
- Supabase プロジェクト: `oominami-payroll`（project_id: `zvrwkmriosaldjqpxdwi`、region: ap-northeast-1）
  - 既存の別システム `bottle-keep`（project_id: `tzkidxbtchwgmrjvntsr`）と同一組織 `richardx007's Org` に同居
- Cloudflare Worker 名: `oominami-payroll`
- 組織/アカウント: richard.nishikawa@gmail.com

---


### 🔴 業務日付（日をまたぐ深夜勤務の扱い。2026-08-02統一）

**日をまたぐ深夜勤務は、その前日の業務として扱う。これを「業務日付」と呼ぶ。**
`work_entries.work_date` / `shift_assignments.work_date` はすべて業務日付であり、実日付ではない。

- **切り替わり時刻は朝5時**（`lib/period.ts` の `BUSINESS_DAY_START_HOUR`）。
  **5時より前に始まる勤務は前日扱い**。変換は `businessDateOf(実日付, 時刻)`。
  - 例: 実日付 2026-08-01 の 00:00 開始（深夜枠）→ 業務日付 **2026-07-31**
  - 例: 実日付 2026-08-01 の 08:00 開始（早番）→ 業務日付 2026-08-01
- **なぜ必要か**: シフトの「深夜」枠は **0:00〜9:00** で日付が変わってから始まる。実日付で記録すると
  シフト表（業務日付で予定を入れる）と勤務表・日別（実日付で記録）が**必ず1日ずれ**、
  予実がすべて不一致になっていた（2026-08-02に発覚し統一）。
- **25日締めも業務日付ベース**。8/25夜の深夜勤務（実際は8/26未明）は8月度に含まれる。
  - 労基法の行政解釈（昭63.1.1 基発第1号）では、継続勤務が2暦日にわたる場合は
    **始業時刻の属する日の労働として1日で扱う**。日をまたぐ勤務を1日にまとめる考え方自体は
    これと整合的。ただし「0:00開始を前日に寄せる」のは独自の管理ルールなので、
    **賃金規程・就業規則に明記し一貫適用すること**（顧問税理士・社労士に確認済みの前提）。
  - 支払いが早まる方向なので労働者に不利益はない。源泉徴収は**支払時**基準のため税務上の影響もない。
- ⚠️ **金額計算は日付ラベルの影響を受けない。** 深夜割増（22:00〜5:00）も8時間超の割増も
  **実時刻・1勤務単位**で計算しているため、業務日付にしても支給額は変わらない。
- ⚠️ **`BUSINESS_DAY_START_HOUR` は設定画面に出していない。** 変えると過去データとの整合が崩れるため、
  変更する場合は既存 `work_entries.work_date` の移行とセットで行うこと。
  深夜枠の開始（0:00）より後、早番の開始（8:00）より前である必要がある。
- **前提: 1従業員1業務日につき1勤務**（`work_entries` の `UNIQUE(employee_id, work_date)`）。
  同じ業務日に2回勤務する形（例: 早番の後、日付が変わってから深夜）は記録できないが、
  **業務上そうした勤務は発生しない前提でよいとオーナー確認済み**（2026-08-02）。
  将来そうした勤務が生じる場合は、この一意制約を含めた設計の見直しが必要。

### 用語: 「月度」（2026-07-27統一）

25日締めの給与期間（前月26日〜当月25日）を指す月の表現は **「○年○月度」** に統一する
（例: 2026年8月度 = 2026/07/26〜2026/08/25、支払日 2026/08/31）。暦月と紛らわしいため。

- 対象: 勤務表・給与明細（締め処理）・日当設定のカレンダー月選択、`pay_periods.period_label`、
  給与明細メール・税理士メールの件名など、`periodOf()` が返す `label` を使う箇所すべて。
- **暦月**（シフト予定表の「1日始まり」設定時に使う `monthPeriodOf()`）は月度ではないため
  **「○年○月」のまま**にする。
- 実装は `lib/period.ts` の `periodOf()` の `label` 1箇所。ここを直すと全画面・メールに波及する。
- 既存の `pay_periods.period_label`（"○月分"で保存済み）は 2026-07-27 にSQLで一括置換済み。


### 配色の意味づけ（アプリ全体の原則。2026-07-31確立）

**背景色は「その情報が確定しているか」を表す。** 新しい画面・表を作るときもこの原則に従うこと。

| 意味 | 色 | 例 |
|---|---|---|
| **確定**を明示する | **グリーン系**（`result-*`） | 締め済みの給与明細の表、勤務実績 |
| **未確定**を明示する | **イエロー系**（`yellow-*`） | 未締め（給与計算プレビュー）の給与明細の表、シフトの「調整中」 |
| それ以外（通常） | **ブルー系**（`plan-*`） | シフト予定表、勤務表の予定行 |

- イエローは**シフトの「調整中」モードと同じ `yellow-200`** に揃える（見出し行）。
  カードの見出し帯は `yellow-50`、枠線は `yellow-300`。
- 給与明細（`admin/close/page.tsx`）は `status === "open"`（未締め）のときだけイエローになる。
  締め済み・支払済みはグリーン。

### 選択ボタンと処理ボタンの見分け（2026-10-14 オーナー依頼）

**濃い青の塗り（`bg-blue-600` 等＋白文字）は「押すと処理が動くボタン」（保存・登録・送信など）だけに使う。**
選択ボタンは塗りつぶさず、`src/lib/choice-styles.ts` の2種類を使う（経費管理も同じルール・緑）。

| 種類 | 使う場面 | 見た目 | 例 |
|---|---|---|---|
| 案A `choiceState(selected)` | 選択肢が多い・折り返す | 明るい青の地＋青の枠＋太字＋右上の ✓ の丸印 | シフト表の枠、源泉徴収票の年、視聴履歴の絞り込み、日報の「退職者を含む」 |
| 案B `segmentClass` / `segmentItemClass(selected, 文字色)` | 2〜3択の切り替え | 灰色の溝の中で選んだものだけ白い札が浮く | 営業カレンダーのモード・営業/定休、従業員の在職者/退職者・権限、解説の動画/URL |

- ✓ は右上に重ねるのでボタン幅は変わらない。親に `overflow-hidden` があると ✓ が切れるので注意。
- 案B の文字色は意味のある色を渡せる（臨時休業=赤、営業=緑など）。
- 対象外: 勤務表カレンダーの選択日・ナビ/ヘッダー・鍵アイコン（選択ボタンではないため）。
- 新しい画面でもこのどちらかを使い、選択ボタンに塗りの色を使わない。

### 配色: 予定=ブルー / 実績=グリーン（2026-07-27統一）

- **予定（シフト予定表）はブルー系**、**実績（勤務表・給与明細・日当）はグリーン系**で統一する。
- 実績側のグリーンは Tailwind 標準の `green` だと彩度が高くギラつくため、**彩度を抑えたセージ系**を
  `globals.css` の `@theme inline` に独自定義している（`result-50/100/200/700`）。
  予定側のブルーも `blue-50` では淡すぎてメリハリが出ないため、少し濃い `plan-50/100/200` を同様に定義している。
  **色味の調整はこの1箇所を直せばよい**（`bg-result-100` / `bg-plan-100` などのユーティリティが自動生成される）。
- 適用箇所（実績=グリーン）: 勤務表カレンダーの曜日行・予実一覧の実績、
  給与明細/日当の表の見出し行・カードの見出し帯・枠線。
- 適用箇所（予定=ブルー）: シフト表の曜日行、勤務表の予実一覧の予定行。
  **ただしシフトが「調整中」の月は曜日行をモードバッジと同じイエロー（`bg-yellow-200`）にする**（§13）。
  一目で調整中と分かるようにするため。

## 3. データベース設計

Supabase（PostgreSQL）。全テーブルで RLS（行レベルセキュリティ）有効。

### テーブル一覧

| テーブル | 用途 | 主なカラム |
|---------|------|-----------|
| `employees` | 従業員（管理者含む） | id, employee_no, name, furigana(ふりがな・任意), nickname(ニックネーム・任意), color(シフト表の識別色・任意), email, auth_user_id, is_admin, is_leader(リーダ。管理者とは排他。2026-09-30), status(active/retired) |
| `shift_assignments` | 勤務予定/希望（1日3枠A/B/Cの交代制・1従業員1日1枠） | employee_id, work_date, slot(A/B/C), custom_start, custom_end, unique(employee_id,work_date)。RLS は月のモードで変わる（§13）|
| `shift_modes` | シフトの月ごとのモード（確定/調整中。§13） | period_key("YYYY-MM"), status(draft/confirmed), updated_at。RLS=閲覧は全ログインユーザー・変更は管理者とリーダ（2026-09-30〜） |
| `wage_rates` | 時給履歴（値上げ対応） | employee_id, hourly_wage, effective_from |
| `lunch_allowance_rates` | 昼食補助額の履歴（従業員ごと。`wage_rates`と同形。§17） | employee_id, lunch_allowance, effective_from |
| `tax_settings` | 税区分履歴 | employee_id, tax_category(kou/otsu), dependents, effective_from |
| `pay_periods` | 給与計算期間（`period_label` は「2026年8月度」形式。§用語参照） | period_label, start_date, end_date, payment_date, status(open/closed/paid) |
| `work_entries` | 勤務表 | employee_id, work_date, start_time, end_time, break_minutes, transport_cost, transport_mode(手段), station_from(駅1), station_to(駅2), round_trip(往復), note, created_at, updated_at, created_by(登録者=employees.id), updated_by(直近の修正者=employees.id), lunch_change_amount(当日だけの昼食費上書き。最終金額・null=上書きなし), lunch_change_reason_type(in_kind/other), lunch_change_reason_note(other時の自由入力理由) ／ ※深夜勤務(退勤翌日, 例18:00→2:00)を許容するため `end_time > start_time` のCHECK制約は撤去済み。end≤start は翌日とみなし `workMinutes` が24時間加算。created_by/updated_byの記録方式は§14、昼食費の上書き3列は§17参照 |
| `payslips` | 給与明細（締め時に確定保存） | employee_id, pay_period_id, work_days, total_minutes, night_minutes(深夜帯勤務分), overtime_minutes(1日8h超過分), hourly_wage, base_pay, night_pay(深夜勤務手当=時給25%割増分), overtime_pay(残業手当=時給25%割増分), transport_total, lunch_total, gross_pay, income_tax, advance_deduction(前払金控除。既定0), net_pay, tax_category, finalized_at, emailed_at |
| `advance_payments` | 前払金（日当として先に現金で支払った分。§11） | employee_id, work_date, amount, note, created_at, unique(employee_id,work_date)。**(employee_id, work_date) が `work_entries` への複合FK**（`ON UPDATE CASCADE`／`ON DELETE NO ACTION`。§11.3.3）。RLS=従業員は自分の行を参照のみ・登録/変更/削除は管理者(`is_admin()`) |
| `notifications` | 連絡・催促・一斉報知 | sender_id, recipient_id(null=全員), type(individual/broadcast/reminder), subject, body, emailed, sent_at |
| `tax_reports` | 税理士送付記録（※現在は書き込みなし・将来用に残置） | pay_period_id, emailed_to, emailed_at |
| `withholding_tax_table` | 源泉徴収税額表（月額表。国税庁公開の甲欄0〜7人＋乙欄を保持） | year, min_amount, max_amount, tax_kou_0..7, tax_otsu, created_at(取り込み日時) |
| `app_settings` | アプリ設定（キー値） | key, value（gmail_user / tax_accountant_name / tax_accountant_email / company_name / work_rules_{path,filename,mime,uploaded_at,mode} / shift_month_start 等。※shift_slot_* / break_window_* は2026-09-24から `work_time_settings` へ移行し、ここの値は使わない） |
| `activity_logs` | 操作ログ（閲覧は管理者のみ・挿入はSECURITY DEFINER関数経由） | created_at, actor_id, actor_name, action, detail ／ 保持90日（`log_activity` 内で超過分を削除・削除自体も記録） |
| `clock_events` | QR打刻の監査ログ（追記専用。管理者=全件、従業員=自分の挿入/参照） | employee_id, type(in/out), event_at, work_entry_id, latitude, longitude, accuracy, distance_m, out_of_range, location_denied, user_agent |
| `storage.objects`(work-rules バケット) | 勤務ルール文書(jpg/png/pdf)。固定パス`document`に常に上書き保存 | RLS: SELECT=authenticated全員、INSERT/UPDATE/DELETE=管理者のみ(`is_admin()`) |

### 主な設計ポイント
- **従業員No の自動採番**: 新規登録時に区分（管理者/従業員）を選ぶと、管理者は `M001〜`、
  従業員は `E001〜` を既存の最大値から自動採番（手入力なし）。管理者は時給・税区分・扶養親族数の入力不要。
- **氏名・ふりがな・ニックネーム・メール編集**: 管理画面の従業員編集（吹き出しパネル）から変更可。
  ふりがな・ニックネームは任意項目（2026-07-19追加）。登録・編集フォームとも入力順は
  「氏名 → ふりがな/ニックネーム（同じ行に横並び）→ メールアドレス」。**メール変更時は `auth_user_id`
  を null に戻して「未登録」化**し、再招待→新メールでの初回登録（email一致で再連携）を促す。
- **招待日**: `employees.invited_at` に最後に招待メールを送った日時を記録（再招待で更新）。未登録の従業員は
  一覧に「招待日 M/D」を表示し、招待ボタンは初回=「招待」/2回目以降=「再招待」になる。
- **時給・昼食補助額・税区分の履歴編集UI（`admin/employees/ui.tsx`の`WageHistory`/`LunchHistory`/
  `TaxHistory`。2026-07-24整理、2026-09-02に`LunchHistory`追加）**:
  従業員詳細パネル下部に、時給(`wage_rates`)・昼食補助額(`lunch_allowance_rates`)・税区分(`tax_settings`)
  とも**同じフォーマット**で並ぶ（md以上は時給・昼食補助額が2カラム、モバイルは1カラムで縦積み。
  時給↔昼食補助額の間・{時給+昼食補助額}↔税区分の間とも`border-t-2 border-dashed`の明瞭な区切り線で
  分ける）。各履歴一覧は**適用年月日の昇順**（古い順）で表示し、1行は「適用年月日（左）→
  値（右。時給は¥金額、税区分は"甲欄/乙欄(扶養N人)"）→現在有効バッジ→編集/削除ボタン」の構成。
  編集フォームも「適用開始日（左）→値（右）」の順。**iOSの`<input type=date>`は内容(YYYY/MM/DD)に
  合わせた実測幅を要求し、full幅や50%グリッドだと数字が枠からはみ出す／隣の入力に重なる**ため、
  日付だけ**固定幅クラス`historyDateClass`（`w-36 shrink-0`≒144px、iOSウィジェットが余裕で収まる幅）**にし、
  値・区分の入力は`historyFieldClass`（`min-w-0 flex-1`）で残り幅に伸ばす。フィールド行は`flex flex-wrap`で
  横並びを基本にしつつ収まらない時のみ折り返す（縦積み`flex-col`は行が増えすぎ、50%グリッドは重なるため、
  この「日付固定幅＋値flex＋wrap」に落ち着いた。2026-07-24）。時給フォームは日付＋金額で1行に収まる。
  税区分フォームは項目が多い（日付・甲乙・扶養人数）ため、日付＋甲乙で1行・扶養人数＋ボタンで1行に
  意図的に2段組みし、扶養は「扶養〔n〕人」形式の小さな数値入力にする。一覧の下に新規追加フォーム
  （同じ左右順）があり、追加ボタンは右寄せ・「更新」ボタンと同サイズ（`px-4 py-2`）。
  税区分の表示行（適用年月日＋"甲欄/乙欄(扶養N人)"）は文字数が多いため、ラベルに`whitespace-nowrap`、
  編集/削除ボタン側に`ml-auto`＋外側`flex-wrap`で、収まらない場合はボタンごと次行へ折り返す。
  税区分履歴の訂正・削除は`editTaxSetting`/`deleteTaxSetting`（`admin/employees/actions.ts`。
  `editWageRate`/`deleteWageRate`と同じ、適用開始日変更時は一意制約の衝突確認→旧行削除→再作成のパターン）。
  昼食補助額の履歴も`updateLunchAllowance`/`editLunchAllowanceRate`/`deleteLunchAllowanceRate`として
  完全に同じパターンで実装（§17）。
- **時給の値上げ対応**: `wage_rates` に適用開始日つき履歴。勤務日ごとに有効な時給を適用（`effectiveAt()`）。
  **0円を許容**（経営者が現場ヘルプで入る場合など無給勤務の記録用途。DBのCHECK制約・入力欄とも `>=0`）。
- **昼食補助額の従業員別管理（2026-09-02、`allowance_settings`の全社共通定額から移行。§17）**:
  `lunch_allowance_rates`に`wage_rates`と同形の適用開始日つき履歴。**0円を許容**（特定の従業員だけ
  試用期間中は昼食補助を除外する、等の用途）。新規登録時は時給と同じ画面・同じ適用開始日で必須入力
  （初期値ブランク）。
- **税区分**: 従業員ごとに甲欄/乙欄・扶養親族数を適用開始日つきで保持。管理画面から変更可。当面は全員乙欄デフォルト。
  管理画面の税区分入力欄の直下に「**甲欄を適用するには従業員から「扶養控除等（異動）申告書」の提出を
  受けていることが税法上の要件**」である旨を表示している（2026-07-29追加。誤って甲欄を選ぶのを防ぐため）。
- **締め処理**: `pay_periods.status` が open 以外になると、該当期間の `work_entries` が RLS で編集ロックされる。締め時に `payslips` を確定保存。
- **設定の置き場所**:
  - 送信元Gmail・税理士アドレス・会社名・責任者名 → `app_settings`（管理画面から変更）
  - `GMAIL_APP_PASSWORD`（秘密）→ Cloudflare の Secret
  - Supabase 公開値 → `wrangler.jsonc` の vars

### RLS の要点（DB関数）
- `is_admin()`: ログインユーザーが管理者か（SECURITY DEFINER）
- `current_employee_id()`: ログインユーザーの employee.id
- `is_period_open(date)`: その日を含む期間が open か（勤務表の編集可否判定）
- `email_registered(text)`: 未連携の登録済みメールか（初回登録前に匿名で呼べる唯一の関数）
- `link_employee_account()`: ログイン済みユーザーを employees 行に紐付け（auth_user_id のみ更新）
- `count_employee_work_entries(uuid)`: 指定従業員の勤務実績件数（削除前警告用。管理者チェック内包）
- `delete_employee(uuid)`: 従業員の完全削除（管理者チェック内包）。`notifications`（FK が NO ACTION）を
  先に削除し、`employees` 行を削除 → `work_entries`/`payslips`/`wage_rates`/`lunch_allowance_rates`/
  `tax_settings` は FK CASCADE で自動削除。認証アカウント（`auth.users`）はサービスロール鍵不要方針のため
  残る（同メール再登録で再連携）。
- `log_activity(action, detail)`: 操作ログを1行追加（SECURITY DEFINER）。actor は `auth.uid()` から解決
  （未ログインは「(未ログイン)」）。90日超過ログを間引き削除し、削除時は「ログ削除」も記録。
  ログイン/初回登録/再設定申請でも呼べるよう **authenticated と anon に実行付与**（他のDEFINER関数はanon revoke）。
- `get_shift_roster()`: 在籍・非管理者の id/氏名/ニックネーム/色を返す（SECURITY DEFINER・authenticated）。
  従業員は他人の `employees` 行を直接 SELECT できないため、シフト表の名簿表示に使う。
- `get_shift_settings()`: `app_settings` の `shift_slot_*` と `shift_month_start` を返す（SECURITY DEFINER・authenticated）。
  **2026-09-24以降、枠の時刻は `work_time_settings` から読むため、ここは `shift_month_start`（1日始まり）のためだけに使う**（§25）。
- `get_shift_status(start, end)`: シフト予定と勤務実績を突き合わせ、状態
  （match / missing=予定あり実績なし / timediff=時刻相違 / unplanned=実績あり予定なし）だけを返す
  （SECURITY DEFINER・authenticated）。**実際の勤務時刻は返さない**ため、従業員セッションでも他人の
  予実相違（赤太字）を安全に描画できる。`norm_hhmm(text)` で "8:00"/"24:00" 等を "HH24:MI" に正規化して比較。
- `get_clock_settings()`: QR打刻用に `app_settings` の `clock_*` だけを返す（SECURITY DEFINER）。
  `app_settings` は管理者のみ SELECT 可のため、従業員セッションの打刻処理はこの関数で設定を読む。authenticated に実行付与。
- `get_timesheet_lock()`: `app_settings` の `lock_employee_time_edit` を返す（SECURITY DEFINER・authenticated）。§9参照。
- `get_contact_settings()`: `app_settings` の `company_name`・`gmail_user` を返す（SECURITY DEFINER・authenticated）。
  従業員下部メニュー「管理者へ✉️」の `mailto:`（宛先＝送信元メール、本文＝会社名 管理者様/氏名）組み立てに使う。
- `get_break_settings()`: `app_settings` の `break_window_*`（標準休憩時間帯3枠）を返す（SECURITY DEFINER・authenticated）。§10.1参照。
  **2026-09-24以降は未使用**（休憩は `work_time_settings`。デプロイ切替中の旧コード用に残置。§25）。
- `work_setting_at(date, key)` / `is_overnight_day(date)` / `overnight_days(start, end)` / `slot_end_at(date, slot)` /
  `save_hours_version(from, patterns, settings)` / `delete_hours_version(from)`: 営業と勤務時間（適用開始日ごとの定義）。§25参照。
- `get_work_rules_meta()`: `app_settings` の `work_rules_*`（勤務ルール文書のストレージパス・元ファイル名・MIME）を返す
  （SECURITY DEFINER・authenticated）。§10.2参照。
- `get_employee_names(uuid[])`: 指定id群の表示名（ニックネーム優先）だけを返す（SECURITY DEFINER・
  authenticated）。従業員は他人の `employees` 行を直接 SELECT できないため、勤務表の登録者/修正者名の
  解決に使う（§14参照）。
- いずれの SECURITY DEFINER 関数も anon から revoke 済み（`email_registered`・`log_activity` のみ anon 実行可）。
- 従業員は自分のレコードのみ read/write、管理者は全件。`activity_logs` は管理者のみ select。

---

## 4. アプリケーション構成

### アプリシェル（`.app-shell` / `.app-scroll`。2026-07-29導入）

従業員・管理者の各レイアウトは、**ビューポートに固定した縦フレックス（`.app-shell`）＋
本文だけを内部スクロール（`.app-scroll`）＋ 下部タブナビは最下段の通常フロー要素**という構成にする。
定義は `globals.css`。

- **下部タブナビに `position: fixed` を使わないこと。** iOS Safari では fixed 要素がスクロール中に
  再配置されず**画面途中に取り残される**ことがある（2026-07-29に実機で発生）。
  `transform: translateZ(0)` / `will-change: transform` によるGPUレイヤー化は**逆効果**で、
  症状を誘発するうえ、子孫の `position: fixed`（ハンバーガーメニューのオーバーレイ）の
  包含ブロックを乗っ取ってしまう。**この回避策を再導入しないこと。**
- **シェルの高さは `height: 100dvh` ではなく `position: fixed; inset: 0`** で取る。
  `100dvh` だと、PDF生成などでビューポート高さが再計算されたときにシェルの高さがずれ、
  **下部ナビの下に隙間ができて少しずつせり上がる**（2026-07-31に実機で発生。QRのPDF
  ダウンロードを往復するたびに隙間が累積した）。`inset: 0` なら常にビューポートと一致する。
  なおシェル自体は画面全体を覆って動かないため、fixed でも「取り残される」不具合は起きない
  （問題になるのは、スクロールする本文の"上に"浮かせる場合）。
- **`.app-scroll` は `overflow-x: hidden`**（縦だけスクロールさせる）。横スクロールが要る表などは
  それぞれの `overflow-x: auto` の枠内で個別にスクロールさせる。
- **印刷時は `@media print` で `.app-shell` の `position` / 高さ / overflow を必ず解除する。**
  解除しないと**印刷が1画面ぶんで切れる**（日別実績・給与明細の表の続きが出ない）。
  `position: static` に戻す指定を消さないこと。
- **document（html/body）自体をスクロールさせないこと（2026-10-13）。** iPhone のホーム画面アプリでは、document が
  スクロールできると iOS が「ステータスバーの下を通るスクロール内容」と判定して**ヘッダー上部に白いモヤ（すりガラス）**を
  重ね、ヘッダーがステータスバーの裏に潜る。`html, body { height: 100% }` とし、スマホ幅でシェルのある画面は
  `html:has(.app-shell)` の overflow を hidden にしている（`globals.css`）。body に `min-h-screen`（100vh）を付けると
  iOS で画面より数px大きくなり再発しうるので戻さないこと。ヘッダー/サイドバーの上端は `pt-[env(safe-area-inset-top)]`。
  `apple-mobile-web-app-status-bar-style: black-translucent` は試したが効果がなく撤回。修正の反映には
  **アプリを終了して開き直す**必要がある（アプリ内の「更新」では直らなかった）。過去の記録は keihanshin-news の引き継ぎ書 6-1。
- **md 以上（管理画面・従業員画面のサイドバー表示）は通常のページスクロールへ戻す**（`.app-shell--sidebar`）。
  従業員画面も2026-09-17から同じ `.app-shell--sidebar` を使う。
  この幅では下部タブナビ自体が `md:hidden` で出ないため、シェルの固定も内部スクロールも不要。
- **管理画面の横幅制限は `layout.tsx` ではなく各ページ側で持つ**（2026-08-05変更）。
  `admin/layout.tsx` の `<main>` は `max-w` を付けずパディングのみ。表の列を多く見せたい
  「日別」「給与明細」は横幅いっぱいまで広げ、それ以外の画面（シフト・勤務表・従業員・設定・
  操作ログ・配信）は各ページの最上位 `<div>` に `mx-auto w-full max-w-5xl` を付けて読みやすい
  幅に収めている。新しい管理画面を追加するときは、表中心の画面でなければこのクラスを
  忘れずに付けること（付け忘れると横に間延びして見える）。

### ディレクトリ（`src/`）
```
app/
  (employee)/            従業員向け（md以上=左サイドバー/スマホ=上部ヘッダー+下部タブナビ。2026-09-17に管理画面と統一。
                         PC/iPadの2カラムは各ページ側の lg: 指定）
    layout.tsx           本文 スマホ:max-w-lg / lg以上:max-w-5xl。md以上=左サイドバー(EmployeeSidebarNav・最下部に
                         氏名/ver.。ログアウトは2026-10-28にアカウント設定の最下部へ移設)、スマホ=ネイビーの上部ヘッダー(右肩にニックネーム・未設定は氏名)。§23参照。最新お知らせの sent_at と get_contact_settings()
                         (会社名・送信元メール)を取得し EmployeeNav に渡す（未読バッジ・管理者メール用）。
    loading.tsx          画面遷移中のローディング（軽量スピナーのみ、ロゴなし。§後述「起動時スプラッシュ」参照）
    actions.ts           signOut サーバーアクション（クライアントnavから form action で呼ぶ）
    nav.tsx              下部ナビ(単色フラットSVGアイコン)。シフト/勤務表/給与明細＋4つ目。4つ目はスマホ=
                         ハンバーガー(キャプション「その他」。タップで出退勤の記録/お知らせ/管理者へ✉️/
                         区切り線のポップアップ＝管理者ナビと同書式の右寄せ・ネイビー背景)、
                         iPad/PC(lg)=閉じずお知らせ/管理者へ✉️を直接列挙(grid lg:grid-cols-6)。
                         ※ログアウトは2026-10-28にメニューから外し、アカウント設定の最下部へ移設(下記「アカウント設定画面」)
                         ハンバーガーのポップアップの一番下(区切り線の下)に ver.(NEXT_PUBLIC_BUILD_TIME。2026-10-30。経費管理の「その他」と同じ)
                         「管理者へ✉️」は mailto:(宛先=送信元メール, 件名「給与管理システムについて」(2026-10-30 に「給与管理システムより」から変更),
                         本文=会社名 管理者様/氏名です。)。お知らせに未読赤ドット
                         （localStorage `notices_seen_at` と最新お知らせ時刻を useSyncExternalStore で比較）
    business-calendar/   従業員メニュー「営業カレンダー」= A4ポスター画面（管理者の PosterView を共用。§24.6・§30。2026-10-12）
    timesheet/           勤務表カレンダー入力（page/ui/actions/schema）。ui.tsx の TimesheetCalendar は
                         管理者の /admin/timesheet と共用（save/del アクションと基準パスを props で受ける）。
                         入力スキーマ entrySchema は schema.ts に分離（"use server" は関数しか export 不可のため）。
                         ヘッダは ＜ 年月(text-xl) ＞ + 右肩(従業員=「勤務実績」タイトル固定/管理者=従業員セレクト)を1行に。
                         カレンダーは濃いアウトライン(border-2)＋曜日行に塗り。当日背景・祝日赤字・PC/iPad 2カラム。
                         カレンダーの曜日・日のフォントはシフト画面(ShiftSchedule)と統一（曜日=text-sm font-semibold、
                         日付=text-base font-bold sm:text-lg）。カレンダー上部の合計表示は廃止（2026-07-29）。
                         未選択時はカレンダー下(スマホ)/右(PC)に勤務一覧表(日・曜・出勤・退勤・勤務(h:mm右寄せ)・
                         交通費／日と曜は祝日/日=赤・土=青)を表示、日タップで入力枠。新規(未入力)日は最後に表示/
                         入力した内容を既定値に流用(WorkListの行や既存日を開くと既定値更新、保存時も保持)。
                         入力枠(EntryForm)はタイトル=日付のみ(「勤務記録」表記は廃止)＋右に閉じる「×」
                         (押すと勤務一覧表示に戻る)。登録/更新ボタンは枠の右下（削除ボタンと同じ行）に配置。
                         交通費は 手段/区間1/区間2/往復・片道/金額 を全入力 or 全空欄（サーバ側 refine）。
                         交通費欄の「×クリア」ボタンは廃止（2026-07-29）。
                         深夜勤務(退勤翌日, 例18:00→2:00)対応=workMinutesが end≤start に24時間加算
    payslips/            給与明細閲覧（内側 max-w-lg で狭幅維持）。2026-07-29に月度ナビ方式へ刷新
                         (page.tsx が指定月度の payslips を1件だけ取得、新設 ui.tsx の PayslipView が
                         表示・useSwipeNav で左右スワイプ)。ヘッダは ＜ 月度 ＞ + 右に「給与明細」タイトル
                         （「{氏名} 様」表記は廃止）。カード見出し行は「〜月度」(ヘッダと重複)ではなく
                         差引支給額を表示し、日別実績の一覧見出しと同色(bg-result-100)にする。支払日の
                         表示は廃止、支払済みバッジは見出し行の右上に表示。明細が無い月度は専用メッセージ。
    notices/             お知らせ閲覧（内側 max-w-lg）。開くと既読化（赤ドット消去）。上部はバージョン表記のみ
                         右寄せ（ログアウトはハンバーガーメニューへ移動済み）
  admin/                 管理者向け（レスポンシブ。md以上は左サイドバー/スマホは下部タブナビ、ネイビー）
    layout.tsx           認証ガード + ナビ（md以上=左縦サイドバー、スマホ=上部スリムヘッダー+下部タブナビ）
                         サイドバー最下部に氏名・ver.（NEXT_PUBLIC_BUILD_TIME）。モバイルヘッダー右上は
                         ニックネーム(未設定は氏名)のみ（ログアウトは2026-10-28にアカウント設定の最下部へ移設）。
                         スマホは main に pb-24 を付け下部ナビと重ならないようにする
    actions.ts           signOut サーバーアクション（layout・nav から共用）
    account/             アカウント設定(page.tsxは薄いラッパー)。中身は共通コンポーネント
                         `src/app/account/AccountSettingsView.tsx`（従業員側`/account`と共用）。
                         通知許可・通知対象・端末情報などを表示（下記「アカウント設定画面」参照）
    nav.tsx              Logo / AdminSidebarNav / AdminBottomNav（現在ページをハイライト）
                         スマホの「その他」ポップアップの一番下(区切り線の下)に ver.(2026-10-30。従業員側と同じ)
                         メニュー(アイコン+キャプション): ホーム(家) / 勤務表(カレンダー) /
                         給与明細(¥) / 日当(紙幣) / 従業員(人が重なる) / 配信(紙飛行機) / 設定(歯車) / 操作ログ(書類)。
                         下部タブナビはヘッダと同じネイビー背景＋白アイコン/文字（従業員ナビも同配色）。
                         **下部タブナビは position:fixed ではなくシェル(.app-shell)最下段の通常フロー要素**
                         （iOSでfixedがスクロール中に画面途中へ取り残される不具合への対策。§4「アプリシェル」参照）。
                         スマホ下部タブは主要4項目(ホーム/勤務表/給与明細/日当)＋「その他」(ハンバーガー)で、
                         従業員・配信・設定・操作ログなどを右下の最小幅カード(右寄せ)に収める(ログアウトは2026-10-28に
                         アカウント設定の最下部へ移設)。
                         「従業員」は PC サイドバーでは日当の直後に並ぶ（2026-07-26に日当と従業員の順を入替）。
                         ※「税理士資料」はメニュー・画面とも廃止（部品は close から利用）
    logs/                操作ログ閲覧(管理者)。表形式=時刻｜種別バッジ｜操作者｜詳細、1行1ログ・列揃え、
                         日替わりで太い区切り線。新しい順・**全件**（2026-09-27 に最新300件の制限を撤廃。90日で自動削除・日単位の開閉で
                         件数が増えすぎないため。Supabase の1回1000行の上限を超えても取りこぼさないよう、1000行ずつ分けて取得）。
                         種別バッジの配色は**4段階のランク制**（2026-07-19導入）。カテゴリ(action文字列)ごとに
                         色を決め打ちせず、まずランクを割り当ててからランクの色を適用する（`src/app/admin/logs/page.tsx`
                         の`RANK_BY_ACTION`/`RANK_CLASS`）。詳細は「6.2 操作ログのランク制」参照。
    loading.tsx          画面遷移中のローディング（連打防止・iPad体感改善。軽量スピナーのみ、ロゴなし）
    page.tsx             ホーム=シフト表(2026-07-19に旧ダッシュボードから置換)。ShiftSchedule を editable＋
                         canSwitchMode(モード切替可)で表示。
                         右上に状態バッジ。旧 DashboardCalendar(勤務者数カレンダー)は廃止。
    shifts/              シフト表の共有部品(ShiftSchedule.tsx=管理者・リーダは常に全員分を編集可/従業員は「調整中」の月だけ
                         自分の希望を編集可。§13・§8.5.1)と
                         サーバーアクション(assignShift/clearShift)。カレンダーの各日にニックネームを色付きチップで表示、
                         予実相違(get_shift_status が match 以外)の従業員名を太字の赤字にする。従業員側は
                         (employee)/shifts/page.tsx が同じ ShiftSchedule を使う(確定の月は読み取り専用、
                         調整中の月は editableEmployeeId=自分 で編集可。リーダは editableEmployeeId=null で全員分を編集可)。詳しくは「8. 勤務予定・シフト管理」「13. シフトのモード」
    timesheet/           管理者用の勤務表（page/actions）。従業員用 TimesheetCalendar を共用し、
                         右上の従業員セレクトで対象を切替(?e=)、管理者は任意従業員の勤務記録を CRUD。
                         RLS の work_entries_admin(ALL/is_admin) により締め済みでも編集可(closed=false固定)
    employees/           従業員管理（登録・氏名/メール編集・時給・昼食補助額・税区分・退職・招待・
                         パスワード再設定・完全削除）区分(管理者M/従業員E)を選んで自動採番。一覧は
                         iPhone 考慮で「氏名/招待状態/状態」の3列に集約（各セルwhitespace-nowrapで
                         折り返し防止）、行タップで吹き出し詳細(レスポンシブ)を開く。詳細トップに
                         パスワード再設定 / 招待・再招待ボタン。招待状態=未招待→招待済→登録済。
                         詳細下部に時給・昼食補助額・税区分の履歴編集（下記参照）
    daily/               日当設定（page/ui/actions）。給与期間ごとの「従業員×日ごと」の勤務時間・支給額一覧。
                         期間指定は給与明細画面と同じ月度単位（＜ 年月度 ＞ で前月/翌月移動・`?p=YYYY-MM`）。
                         合計枠(対象期間)は開閉式で既定は閉。CSV/印刷ボタンはその枠の中に収める。
                         従業員の見出しはニックネーム優先(未設定なら氏名)。CSVは氏名。
                         列は 日付(固定列) / 支給額 / 前払金 / 出勤 / 退勤 / 休憩 / 実働 / 深夜 / 残業 / 時給 /
                         基本給 / 深夜手当 / 残業手当 / 昼食補助 / 交通費（スマホで横スクロールせずに
                         「いくら・前払済か」を確認できるよう金額2列を日付の直後に置く）。各行の「前払済」ボタンで
                         その日の支給額を前払金として記録/取消（`setAdvancePayment`）。CSV出力・印刷対応。詳しくは「11. 日当レポート・前払金」
                         昼食補助が当日だけ上書きされている行は⚠️マーク→タップで理由を吹き出し表示（§17.6）
    close/               締め処理 + 税理士資料を統合（プレビュー・締め・支払済み・明細メール配信）。
                         タイトルは省略、期間は「締め日：{終了日}、支払日 {支払日}」の1行。操作ボタンはヘッダ部に配置。
                         締め済みは 1行目=締め解除/支払済みにする、2行目=明細をメール配信(アイコン+「従業員」)/
                         税理士へメール(アイコン+「税理士」)/PDF/CSV(後2つは文字ラベルのボタン)。明細配信は0円明細を宛先除外。
                         ⚠️ 2行目のラベルは「〜へ」を付けない(2026-09-11)。iPhone標準幅(390px)でCSVまで
                         1行に収めるため。aria-label/title には「従業員へ明細をメール配信」等の説明を残している。
                         「PDF」は**window.print()ではなくPDFダウンロード**(スマホのPWAでは印刷が動かないため。
                         2026-07-31に印刷ボタンから置換)。詳細は§11.5。
                         見出し下に 総支給/源泉所得税/差引支給 を1項目1行・濃い黒字・金額右寄せで表示。
                         表は No 省略・氏名1行・日数/勤務時間/うち深夜/うち残業/基本時給/基本給/深夜手当/残業手当/交通費/昼食補助/
                         総支給/所得税/差引支給の列順（時間は H:MM、深夜・残業0分は「―」表示。残業列は2026-07-24追加）。所得税も改行させない。
                         月度途中で時給が変わった従業員は時給ごとに行分割（時給非依存の列はrowSpanで人単位にまとめる。§18）
                         明細は**1人おきの縞模様**（`zebraRowClass`。時給分割で複数行になる人も1色でまとめる）。
                         列数が多く横スクロールが必要なため、**左端の「氏名」列は`sticky left-0`で固定**し、
                         横スクロールしても常に見える（見出しセル・データセルとも背景色を明示＋右端に薄い影で
                         区切りを示す。2026-07-24追加）
    notices/             連絡・催促・一斉報知の送信（メニュー名「配信」・画面タイトルも「配信」）。
                         個別=管理者にCC / 一斉=管理者にも配信。フォームは sm:2カラム、送信履歴は折返し対応
                         一斉のメールは5人ずつ(sendNoticeEmails を画面がループ。ボタンに「メール送信中... n/全体」。2026-10-30)
    report/              税理士資料の部品のみ残置（page は廃止）。actions.ts(sendTaxReport/buildTaxReportCsv)と
                         ui.tsx(税理士メール送信=アイコン+文字 / PDF・CSV=文字ラベルのボタン)を close から利用
    settings/            メール設定（会社名/送信元/税理士 氏名・アドレスを2カラム。枠の一番下に税理士向けメールの
                         テスト送信）・給与明細PDF(支払元・印)・源泉徴収票(支払者)・源泉徴収税額表(tax-table.tsx)の順。
                         右上に ver.表示。取り込みは例外安全化し body上限を5mbに拡張（next.config）。
                         2026-10-12 のメニュー整理（オーナー依頼）で、シフト予定表・勤務表ロック・QR打刻の位置設定は
                         「営業と勤務時間」画面の下部へ、イベントの種類と色は営業カレンダー画面へ移し、
                         勤務ルール欄（表示方法の切替＋文書アップロード）は廃止、独立していた税額表をここへ戻した。
                         部品（ShiftMonthStartForm/TimesheetLockForm=ui.tsx、ClockSettingsForm=clock.tsx）と
                         その保存アクション（actions.ts）は settings/ に置いたまま patterns/page.tsx から使う。
                         昼食補助（全社共通定額）の設定は2026-09-02に廃止し`employees/`の従業員別履歴に
                         一本化（§17）
    calendar/            営業カレンダー(§24。2026-09-17)。自動作成通知の送信口は api/notify/business-calendar(§24.5)。
                         poster/=A4ポスター(季節背景・PDF/画像出力。§24.6)page/ui/actions=月の作成・日の3択編集・イベント。
                         patterns/=営業と勤務時間(営業時間・シフト枠・休憩時間を適用開始日でセット管理。§25。
                         管理メニューにも単独項目あり。2026-10-12から下部にシフト予定表・勤務表ロック・QR打刻の位置設定。
                         上部の「← 営業カレンダー」は削除。2026-10-12にメニュー名・画面名を「営業と勤務」に)、
                         preview/=管理メニュー「ホームページ」(2026-10-12〜。ホームページの URL=app_settings.homepage_url、
                         本日の営業(/calendar/embed/today。lib/today-business.ts)と営業カレンダー(/calendar/embed)の
                         見え方と埋め込みコード、一番下に「ホームページを表示」)。カレンダー画面の右上は「ポスター」だけ
    calendar/event-types.tsx  イベントの種類と色（営業カレンダー画面のカレンダーの下。§24。2026-10-12に設定画面から移動）
    close/withholding.tsx     源泉徴収票（管理者。年ごと・在職/退職とも）。給与明細画面の表の下に出す（?y=YYYY で年を切替）。
                         2026-10-12 に独立画面 /admin/withholding とメニューを廃止してここへ移した
    work-rules/          勤務ルール（管理者メニュー）。作られ方の説明＋「営業と勤務時間」へのリンク＋「勤務ルールの表示」
                         ボタン（/work-rules へ遷移）。2026-10-12 追加。PCサイドバーのモーダル表示は廃止
    （tax-table/ は2026-10-12に廃止。源泉徴収税額表の取り込み UI は settings/tax-table.tsx に移し、設定画面の一番下に出す。
                         Excelファイル(.xls/.xlsx)の自動取り込みと手動貼り付けの予備経路は従来どおり。詳細は「乙欄・課税対象額
                         88,000〜105,000円の従業員が源泉所得税¥0になるバグ」の項の「🆕 Excelファイルからの自動入力」参照。
                         旧URL /admin/tax-table・/admin/withholding は next.config の redirects で設定・給与明細へ転送）
    settings/clock.tsx   QR打刻の位置設定＋出退勤QRの生成/印刷/PDFダウンロード。PC(lg以上)は地図を左2/3(縦長 lg:h-96)、
                         許容半径/圏外の扱い/丸め/保存ボタンを右1/3に配置（スクロール時の地図ズーム誤操作を軽減）。
                         印刷内容: 「{会社名}　出退勤登録用QRコード」＋大QR2つ＋説明3項目（丸め単位を反映）＋
                         下部に「アプリをスマホのホーム画面に登録しましょう」の案内文＋案内QR（28mm四方、
                         出退勤QRの70mmより小さめ・`/install`へのQR。設定画面下部にも同じQRのプレビューを表示）。
                         QR画像の縦横比は `aspect-ratio`+`object-fit:contain` で固定。
                         - **印刷**: 独立ウィンドウ方式（`handlePrint()`が`window.open("", "_blank")`で完全に
                           空の新規ウィンドウを開き、印刷内容専用の最小限HTMLを`document.write()`で書き出して
                           そこで`print()`する）。ポップアップブロック時は alert で案内。シートの高さは
                           `297mm`に固定せず`min-height:230mm`の`flexbox`にとどめ、案内QRは`margin-top:auto`で
                           その範囲内で下寄せする（出退勤QRを日常読み取る際に邪魔にならないよう配慮）。
                           iPhone/iPadを**ホーム画面に追加した状態(PWA standalone)では`window.print()`が
                           動作しない**ため、その環境を検出して「印刷」ボタン自体を非表示にする
                           （検出: `navigator.userAgent`のiPad/iPhone/iPod判定＋iPadOSがmacOSを名乗る問題への
                           対応(`navigator.platform==="MacIntel"&&maxTouchPoints>1`)＋`navigator.standalone`
                           または`matchMedia("(display-mode: standalone)")`)。
                         - **PDFダウンロード**: `html2canvas`で非表示の印刷用シート(`.qr-print-sheet`。
                           `display:flex`+`height:297mm`固定+`overflow:hidden`。印刷用シートとは別実装)を
                           画像化し、`jsPDF`でA4 1枚のPDFに貼り付けて保存する（日本語テキストはブラウザ側の
                           canvas描画に任せるため、jsPDF側に日本語フォントを埋め込む必要がない）。案内QRは
                           `margin-top:auto`でシート最下部へ正確に着地する（印刷側とは高さの扱いが異なる。
                           下記「⚠️ 印刷の実装で踏んだ罠」参照）。iPhone/iPad standaloneでも動作する代替手段。
                           依存追加: `html2canvas`/`jspdf`（動的import・クライアント側のみ・ボタン押下時にのみ
                           読み込む）。
                         **⚠️ 印刷の実装で踏んだ罠（再発防止のため経緯を残す）**: 当初は現在のページの
                         `document.body`にクラスを付けて他要素を`display:none`にする方式だったが、空白の
                         2ページ目が生成される不具合があり、独立ウィンドウ方式に変更した。それでも解消せず、
                         原因は「印刷シートの高さを`297mm`(用紙1枚分)ぴったりに固定し`@page{margin:0}`を
                         指定していたこと」（OS/ブラウザが独自に確保する印刷余白と競合し、はみ出した分が
                         2ページ目に流れ込んでいた）と判明。**印刷シートは高さを固定せず内容の実寸なりに
                         収める**方針にして解決した（PDF生成用シートは`html2canvas`経由でOSの印刷余白の
                         影響を受けないため、`height:297mm`固定のままで問題ない＝両者で扱いが異なる点に注意）。
                         詳細・試行錯誤の経緯はスキル`.claude/skills/print-and-pdf-download/`にまとめてある。
  login/                 ログイン
  register/              初回登録（メールのみ入力→マジックリンク送信）
  set-password/          マジックリンク/再設定リンク後のパスワード設定
  auth/callback/         Supabase 認証コールバック。token_hash+verifyOtp で初回登録(magiclink)・
                         再設定(recovery)を検証。setup=1/recovery で /set-password へ
  install/               スマホのホーム画面に追加してもらうための案内ページ。未ログインでもQRから直接開ける
                         よう公開（middlewareの publicPaths に追加）。`AddToHomeScreenBanner`（下記）を
                         表示するだけの薄いラッパー。設定画面「出勤・退勤QRコード」の下部・QR印刷ポスター/PDF
                         にこのページへのQRを掲載する（上記`settings/clock.tsx`参照）。
  calendar/embed/        ホームページ埋め込み用の営業カレンダー（未ログインで公開・iframe許可。§24.4）
  calendar/embed/today/  ホームページのトップに埋め込む「本日の営業」（未ログインで公開・iframe許可。§24.4・§30。2026-10-12）
  admin/work-rules/      管理者メニュー「勤務ルール」（説明＋「勤務ルールの表示」ボタン。§30。2026-10-12）
  manifest.ts            PWA マニフェスト（/manifest.webmanifest）
  pwa/
    ReloadPrompt.tsx     更新バナー（新版検知→ワンタップ更新）
    AppReloadPrompt.tsx  ルートで使うラッパー。/calendar/embed ではバナーを出さない
    reloadApp.ts         ロゴ1タップ最新化（LogoButtonから使用）
    AddToHomeScreenBanner.tsx  ホーム画面追加の手順を端末判定して案内するバナー。iOS/Android/LINE内蔵
                         ブラウザを判定し、Android+通常ブラウザは`beforeinstallprompt`を使ったワンタップ
                         追加、iOSは共有ボタンからの手順テキスト、LINE内蔵ブラウザは外部ブラウザ
                         (Chrome/Safari)で開き直す案内を出し分ける。既にスタンドアロン起動中やPC等の対象外
                         環境では何も表示しない。**`/install`ページ専用**（アプリ全体には常設しない。下部固定
                         表示のため通常利用中は下部タブナビと重なってしまうため）。
                         iOSの案内文には**バージョン判定を行わず**「共有ボタン（画面下の□に↑のアイコン、
                         無い場合はアドレスバーを長押し）」と両方の導線を1文で併記している。iOS26（2025年秋
                         以降。Appleが暦年式に改称した新バージョン体系。旧「iOS 19」相当）でSafariの共有
                         ボタンが画面下から消えアドレスバー長押し方式に変わったが、旧バージョンとの併用期間・
                         正式リリースでのUI微調整の可能性を踏まえ、あえてUA判定で分岐しない設計にした
                         （オーナーとの合意事項）。共有アイコン自体（四角＋上向き矢印）はiOS26でも変わって
                         いないため、同アイコンを模したインラインSVG（`ShareIcon`）を案内文に併記している。
  layout.tsx             ルート（AppReloadPrompt常設・viewport-fit=cover）, page.tsx, globals.css
  loading.tsx             起動直後（ログイン判定・初回データ取得中）のスプラッシュ。中身は`Splash.tsx`
  Splash.tsx              起動時ロゴの共通部品（ロゴ+スピナー、ネイビー全画面固定）。
                         root用loading.tsxのみが使う（admin/(employee)のloading.tsxは軽量スピナー。下記参照）
lib/
  supabase/              client.ts / server.ts / middleware.ts
  auth.ts                requireEmployee() / requireAdmin()
  period.ts              給与期間（26日〜25日）計算・勤務分計算・todayJST()
                         WEEKDAYS/weekdayOf()（曜日）・formatRoute()（区間 ⇔/→）も提供
  period-status.ts       期間ステータスのラベル/バッジ配色（ダッシュボード・締め処理で共用）
  payroll.ts             給与計算エンジン（純粋関数）
  payroll.test.ts        Vitest テスト（20件）
  payroll-data.ts        DBから集計して計算（締め/プレビュー共通）
  email.ts               メール送信・設定取得（DB優先）・添付対応。送信成否は log.ts で操作ログに記録
  smtp.ts                Gmail SMTP 最小実装（cloudflare:sockets）・multipart添付
  log.ts                 操作ログ記録ヘルパー（`log_activity` RPC を best-effort 実行。失敗は握りつぶす）
  holidays.ts            日本の祝日取得（holidays-jp）
  business-calendar-view.ts  営業カレンダーの表示整形（通し営業の帯・週割り付け・区分判定・月の状態。§24.2）
  business-calendar-notify.ts  営業カレンダー自動作成通知の文面（§24.5）
  poster-export.ts       営業カレンダーのポスターの画像化・PDF自前生成（§24.6。pdf-capture.ts とは別方式）
  input-normalize.ts     時刻・数値欄の文字を整える（全角→半角、「900」→9:00。§34）
components/TimeInput.tsx / NumericInput.tsx / AsciiInput.tsx  時刻・数値の入力欄の共通部品（§34）
components/business-calendar/  MonthCalendar.tsx(管理画面の月グリッド) / PublicCalendar.tsx(HP埋め込みの見た目)
middleware.ts            未認証は /login へ（/calendar/embed 等の公開パスを除く）。認証済みで"/"（PWAのstart_url）のときは
                         is_adminを判定し /admin または /timesheet へ直接振り分ける（2026-08-26追加。
                         下記「起動時スプラッシュ」参照）
```

### 認証・ロール
- Supabase Auth。ログインはメール+パスワード。
- 🔴 **退職済み(`employees.status <> 'active'`)は認証に成功してもログインさせない**
  （2026-08-06）。Supabase Auth自体はDBの`status`を知らないため認証は通ってしまう。
  `login/page.tsx`が`signInWithPassword`成功後に`status`を確認し、`active`でなければ
  `signOut()`のうえ**通常の認証エラーと同じ文言**を出す（退職を理由に案内しない）。
  `lib/auth.ts`の`requireEmployee()`にも同じチェックがあり、ログイン後に退職処理された
  場合の保険になっている。
- **メールリンクは3種類とも `token_hash` + `verifyOtp` 方式に統一**（初回登録=magiclink /
  管理者発行の再設定=recovery / ログイン画面「パスワードを忘れたら」=recovery）。
- **⚠️ `/auth/callback` は検証を直接行わない（2026-07-18 に変更・重要）**: メールのリンク先は
  `/auth/callback` のままだが、ここでは `verifyOtp`/`exchangeCodeForSession` を実行せず、
  クエリパラメータをそのまま `/auth/confirm` へ302リダイレクトするだけ。実際の検証は
  `/auth/confirm`（クライアントコンポーネント）で**「続ける」ボタンが押された時**に初めて実行し、
  成功後 `setup=1` または `type=recovery` なら `/set-password` へ遷移する。
  - **理由**: Supabase監査ログで、同一の再設定トークンに対し `POST /verify` が約2分20秒差で2回
    実行され、1回目は成功・2回目が `403 One-time token not found` で失敗する事象を確認した。
    旧実装は `/auth/callback` がGETを受けた瞬間に検証（1回限りのトークンを消費する状態変更操作）を
    実行していたため、メールのセキュリティスキャナー/リンクプレビュー機能がリンクを自動で
    先読み（プリフェッチ）した時点でトークンが消費されてしまい、本人が実際にクリックした頃には
    既に無効という不具合が発生していた（症状: 再設定リンクを押すと再設定画面ではなくログイン画面が
    表示される）。ボタン押下という人の操作を挟むことで、JSを実行しない自動プリフェッチでは
    トークンが消費されなくなる。
  - 実装: `src/app/auth/callback/route.ts`（リダイレクトのみ）、`src/app/auth/confirm/page.tsx`
    （確認ボタン・検証実行・`link_employee_account`呼び出し・遷移）。
- **`code` + `exchangeCodeForSession` 経路も `/auth/confirm` 側で同様にサポート**（PKCEのため後述の
  弱点があり、現状の自前フローでは使っていないが、互換のため残置）。
- **⚠️ PKCE の落とし穴（最重要・再発注意）**: Supabase SSR は既定で **PKCE フロー**。
  `signInWithOtp` / `resetPasswordForEmail` を **PKCE クライアント**で呼ぶと、照合用 `code_verifier` が
  「発行したブラウザ」の Cookie に紐づき、メール内リンクの `token_hash` にも `pkce_` プレフィックスが付く。
  本人はメールを**別端末（スマホのメールアプリ内ブラウザ）**で開くため verifier が無く、`verifyOtp` すら
  失敗して `/login` に戻る（症状: リンクを開くと通常ログイン画面。URL は
  `.../auth/callback?token_hash=pkce_...&type=...`）。管理者発行の再設定は端末が必ず別なので特に顕著。
- **対策: メールを発行するサーバー処理は `flowType: 'implicit'` のクライアントで実行する。**
  `createClient({ flowType: 'implicit' })`（`src/lib/supabase/server.ts`）を使うと、Supabase は
  **`pkce_` の付かない端末非依存の `token_hash`** を発行し、`verifyOtp` が単独で検証できる。
  - 初回登録: `/register` はサーバーアクション `sendRegisterLink`（`register/actions.ts`）で
    `email_registered` を確認 → implicit クライアントで `signInWithOtp`（`shouldCreateUser:true`,
    `emailRedirectTo=/auth/callback?setup=1`）。未登録メールでも列挙対策のため実際には送信せず
    成功と同じ応答を返す（2026-07-18対応）。
  - **管理者からの招待（`inviteEmployee`）を1段階化する案は2026-08-20に検討・実装したが同日中に
    撤回した**: 自前の日本語案内メール（「/registerを開いてメールアドレスを再入力してください」）を
    廃止し`signInWithOtp`を直接呼ぶ案だったが、**本人に届く唯一のメールがSupabaseの「Confirm
    signup」テンプレートそのものになり、かつこのテンプレートの件名/本文カスタマイズは有料プラン
    限定とオーナーが記憶しており（無料プランのままでは変更できない）、結果的に唯一の説明文が
    英語のまま届いてしまう**ため、自前の日本語案内メール（1通目）を残す従来の2段階方式に戻した。
    詳細な経緯は`docs/handover.md`の該当セッション記録を参照。今後同種の相談が来た場合、
    「1段階化」自体は筋が良いが、Confirm signupテンプレの日本語化が有料プラン前提であることを
    先に確認してから着手すること。
  - 管理者発行の再設定: `resetEmployeePassword`（`employees/actions.ts`）が implicit クライアントで
    `resetPasswordForEmail`。
  - ログイン画面の自己申請: `requestPasswordReset`（`login/actions.ts`）が同様に implicit で送信。
    実際の送信失敗（レート超過など）は画面に表示する（空欄時のみ送信せず入力を促す）。
  - ログイン用の通常ブラウザ/サーバークライアント（セッション管理）は **PKCE のまま**（影響を分離）。
  - **リンク生成元のURLは環境変数 `NEXT_PUBLIC_SITE_URL` で固定**（`src/lib/site-url.ts` の
    `getSiteUrl()`）。以前はリクエストの `x-forwarded-host`/`host` ヘッダーから組み立てていたが、
    Hostヘッダー詐称（Host Header Injection）により認証リンクを攻撃者ドメインへ誘導される
    リスクがあったため2026-07-18に修正（セキュリティレビュー致命的#1、下記参照）。
- **⚠️ これは Supabase 側のメールテンプレート変更が「3つ」必須（コードだけでは直らない・再発の主因）**:
  Authentication → Emails の
  - **「Magic Link」**テンプレート →
    `{{ .SiteURL }}/auth/callback?token_hash={{ .TokenHash }}&type=magiclink&setup=1`
  - **「Reset password」**テンプレート →
    `{{ .SiteURL }}/auth/callback?token_hash={{ .TokenHash }}&type=recovery&setup=1`
  - **「Confirm signup」テンプレート**（★見落としやすい・2026-07-19に発覚）→
    `{{ .SiteURL }}/auth/callback?token_hash={{ .TokenHash }}&type=signup&setup=1`
    - **なぜ必要か**: `sendRegisterLink`（初回招待）が呼ぶ `signInWithOtp({ shouldCreateUser: true })` は、
      そのメールアドレスの `auth.users` レコードが**まだ存在しない**(＝そのメールへの初回招待、または
      従業員削除後の初回再招待)場合、Supabase内部で**「サインアップ」フロー**として扱われ、
      「Magic Link」ではなく**「Confirm signup」テンプレート**でメールが送られる。このテンプレートを
      未設定のままにしておくと既定の `{{ .ConfirmationURL }}`（Supabase自身の検証URLへの生リンク、
      PKCE同様に一度きりのトークンをリンクを開いた瞬間に消費する方式）のままになり、メールセキュリティ
      スキャナーの自動先読みでトークンが消費され「有効期限切れ」エラーになる（本セクション末尾の
      プリフェッチ問題と同根）。**2回目以降の再招待では`auth.users`が残っているため「Magic Link」に
      切り替わり症状が出ない**ことがあり、原因特定が難しい。実機テストでは Supabase 監査ログ
      （`get_logs` service=auth）で `user_confirmation_requested`（Confirm signup送信）
      → `GET /verify`（Supabase側で直接検証・303）という並びが出ていれば、このテンプレート未設定が原因。
  - 既定の `{{ .ConfirmationURL }}` のままだと PKCE リンク（`/auth/v1/verify?token=pkce_...`）になり壊れる。
    テンプレの「Reset template（初期化）」を実行すると既定に戻り再発する。**3つとも**再確認すること。
  - この認証パターンはスキル `.claude/skills/supabase-invite-auth/` に文書化済み。
- `/set-password` でパスワードを設定（`updateUser`）→ 完了。サービスロールキーは不要
  （anon/公開キー + ユーザーセッションのみ）。**過去パスワードとの一致チェックは不要方針**のため、
  Supabase(GoTrue)が返す `same_password` エラー（「以前と同じパスワード」）は成功扱いにして
  そのまま進める（同じパスワードでも再設定可）。**8文字以上・英字と数字の両方を含める・確認一致**の
  検証を実施（英数字混在は2026-07-18追加。Supabaseの「漏洩パスワード保護」機能はProプラン以上限定で
  無料プランでは利用できないため、その代替の緩和策として追加した）。
- 🔴 **アクセストークン有効期限を28800秒(8時間)に延長済み（2026-08-08、既定3600秒から変更）**:
  複数端末で同時にテストしていると、操作途中で強制的にログイン画面へ戻される事象が発生した。
  Supabase Auth ログ（`get_logs` service=auth）で `error":"Session not found"`（`session_not_found`,
  403）を実際に確認。原因は端末間の競合ではなく、**同一ブラウザ内で発生する
  リフレッシュトークンの競合(race condition)**: `src/middleware.ts` はほぼ全ページ遷移で
  `supabase.auth.getUser()` を呼び、アクセストークン期限が近い/切れていれば自動リフレッシュするが、
  Next.jsは1回の画面遷移で複数リクエスト（RSCフェッチ・プリフェッチ等）を並行送信することがある。
  アクセストークン失効タイミングでこれが重なると、複数リクエストが同じ（既に古い）リフレッシュ
  トークンを同時に使おうとし、Supabase側の「リフレッシュトークン再利用検知」機能が働いて
  そのユーザーの**全セッションが失効**する（＝再試行しても直らない・実際にログインし直すしかない
  症状と一致）。恒久対策としてリフレッシュ頻度自体を下げるため、Supabaseダッシュボード
  （Authentication → Sessions → Access Tokens → Access token expiry time）で28800秒に変更した。
  コード変更は不要。再発する場合は同ログの`session_not_found`を確認して発生頻度を評価すること。
- `requireAdmin()` で管理画面を保護。ログイン後、管理者は `/admin`、従業員は `/timesheet` へ。
- 最初の管理者: employee_no `0001`（seed 投入済み）。
- **Supabase 認証メール**: カスタムSMTP（自社Gmail）を設定済み。送信元・送信経路はカスタムSMTPで
  自由になるが、⚠️ **件名/本文テンプレート自体（Authentication → Emails）の編集は無料プランでは
  できず、有料プランが必要とオーナーが記憶している**（2026-08-20確認。この認識のため招待フローの
  日本語化・簡略化は見送った経緯あり、上記「管理者からの招待」参照）。そのため既定の英語文面のまま
  運用している。送信はレート制限があり、テスト連投で一時的に届かなくなることがある（数十分で回復）。

### 給与計算エンジン（`lib/payroll.ts`）
- `computePayslip()`: 勤務日ごとに時給を適用して基本給を日割り（分単位、日ごとに切り捨て）、
  昼食補助 = 勤務日ごとに従業員別・勤務日時点で有効な`lunch_allowance_rates`の額を合計（当日だけの
  上書き`work_entries.lunch_change_amount`があればその額を使う。§17）、交通費 = 実費合計。
- **標準休憩ルール（2026-07-23導入）**: 休憩は労使合意の**標準休憩時間帯 12:00-13:00 / 19:00-20:00 / 4:00-5:00**に取る前提で計算する（`lib/period.ts` の `standardBreakMinutes()`。勤務区間に重なる休憩帯の合計）。深夜の人が休憩を5:00の前後どちらで取るかで深夜割増が変わる問題を避けるため、休憩の都度申告を廃止し原則ルールで一意に定める。**勤務時間・深夜割増とも入力された `break_minutes` は使わず標準ルールから導出**する（勤務表の休憩入力欄は廃止し、保存時・QR打刻時に標準ルールで自動計算して `break_minutes` に格納）。
- **深夜勤務手当**: 勤務時間のうち **22:00〜翌5:00** に該当する分数から**標準休憩帯ぶんを除いた**分数（`lib/period.ts` の `nightMinutes()`。特に 4:00-5:00 の休憩は深夜帯に取るため深夜割増から除外される）に対し、**時給の25%**を割増手当として基本給とは別に追加支給する（日ごとに切り捨て）。課税対象額・総支給額に含める。明細（アプリ・メール）と締め処理表・税理士CSVに深夜勤務時間/手当の内訳を表示（深夜勤務があるときのみ）。
- **残業手当（2026-07-24導入）**: **1日の勤務分数(休憩控除後)のうち8時間(480分)を超えた分**（`lib/period.ts` の `overtimeMinutes(workedMinutes)`。日ごとの `workMinutes()` の結果に適用）に対し、**時給の25%**を割増手当として基本給とは別に追加支給する（日ごとに切り捨て）。課税対象額・総支給額に含める。深夜勤務手当と同様、明細（アプリ・メール）と締め処理表・税理士CSVに残業時間/手当の内訳を表示（残業があるときのみ）。深夜割増と残業割増は独立に加算する（同じ時間帯が両方に該当する日でも二重には計算しないが、それぞれの条件を満たす分をそれぞれ計上する＝両方付く時間帯があり得る）。勤務表の予実一覧では実績行の勤務時間の後ろに `(深夜)<残業>` の順で表示する。
- `computeIncomeTax()`: 源泉所得税。
  - 課税対象額（基本給+深夜勤務手当+残業手当+昼食補助。**交通費は非課税のため含めない**。国税庁の
    月額表の基準額「その月の社会保険料等控除後の給与等の金額」も非課税の通勤手当を含まない額であり、
    この扱いで一致する）を `withholding_tax_table`（設定画面から貼付取込。形式は国税庁公開様式に準拠:
    以上,未満,甲0〜甲7,乙。乙欄のみ3列も可）で参照する。甲欄は扶養0〜7人まで参照
    （`Math.min(dependents,7)`）。課税対象額が税額表の登録範囲の**上限を超えている**場合はエラーで
    締めを止める（誤計算防止）。
    - 取込時、国税庁月額表の先頭にある「(最小額)円未満→0」の変則行（未満欄が空で「以上」に最小額が
      入る行）は**取り込み対象外**（上限なしの正当な行は最終行=最大の「以上」のみ）。その帯（=**表の
      最小「以上」金額未満**。年度の税制改正で変わりうる。**令和8年分は105,000円**）は
      `computeIncomeTax` がハードコードではなく取り込み済みデータの最小`min_amount`から動的に判定し、
      **甲欄は0円、乙欄は課税対象額×3.063%(1円未満切り捨て)**とする（表に1件もデータが無い場合のみ
      暫定的に88,000円を使う）。
    - 🔴 **バグ修正（2026-08-21、オーナー報告）**: 以前はこの帯を「甲欄・乙欄とも一律0円」としていた
      （実装ミス）。国税庁の月額表は先頭行でも**乙欄だけは0円ではなく3.063%**であり、令和8年分で
      表の最小額が88,000円→105,000円に上がったことで、乙欄かつ課税対象額88,000〜105,000円の
      従業員（例: 課税対象額103,000円）の源泉所得税が誤って¥0と表示される実例が発生した
      （過去に確定済みの給与明細にはこの帯に該当した例が無いことをSQLで確認済み。実害は今回が初）。
      `lib/payroll.ts`の`computeIncomeTax()`を、ハードコードされた`88000`判定を廃し**税額表データの
      最小`min_amount`から動的に「表の下限」を導出**した上で、その下限未満は甲欄0円・乙欄3.063%を
      一貫して適用する形に修正した。`lib/payroll.test.ts`に修正後の期待値でテスト追加（幸田さんの
      実例=課税対象額103,000円・乙欄・扶養0人 → ¥3,154 も回帰テストとして追加）。
  - 国税庁からの自動取得は非対応（NTAは月額表をPDF/Excelでのみ公開しており安定した機械可読源が無く、
    当環境からnta.go.jpはネットワーク遮断のため）。年に1度、国税庁の月額表を貼り付けて取り込む運用。
  - 🆕 **Excelファイルからの自動入力（2026-08-22追加）**: 上記バグの原因調査で「手動コピペでは
    列・行の選択ミスが起きうる」ことが分かったため、国税庁の月額表Excel（.xls/.xlsx）を
    そのまま選択するだけで対象年・貼付欄を自動入力できる機能を追加した。
    - `src/lib/tax-table-excel.ts`の`parseTaxTableExcel()`（純粋関数・SheetJS `xlsx`使用）が
      シートを走査し、**「以上」列が数値でない行（見出し・空行・冒頭の「(最小額)円未満」の
      文言行）は読み飛ばし**、「以上・未満・乙欄がすべて数値」の帯だけを抽出する。「未満が空だが
      乙欄は数値」の行（＝表の最終行、令和8年分は¥740,000）に達したら**そこで読み取りを打ち切る**
      （それ以降は超高額所得者向けの税率計算式に切り替わり、本アプリの時給制アルバイトでは
      到達しないため）。タイトル行から「令和N年」を検出し西暦へ変換（全角数字にも対応）。
    - 実装したロジックを**オーナー実際の令和8年分ファイルで検証**: 抽出結果232行と、既存DBの
      232行を`min_amount`昇順でCSV化してMD5比較し**完全一致**することを確認済み（調査時のみ、
      本体コードには影響しない検証作業）。
    - 当初は`admin/settings/ui.tsx`の`TaxTableForm`に「ファイルを選択→貼付用テキストエリアを
      自動入力→既存の『取り込む』ボタンを押す」形で追加したが、**生のCSVテキストエリアが主要な
      見た目のままだったためオーナーには「結局コピペのまま」に見えてしまった**（2026-08-22指摘）。
      **UIを「アップロードが主・貼り付けは予備」に再設計**: ファイル選択ボタン(青・破線枠で
      目立たせる)を押すとその場でクライアント側解析→「年・区分数・範囲」だけを要約したプレビュー
      カードを表示→専用の「この内容で取り込む」ボタンで送信、という流れにし、**生のCSVは画面に
      出さない**（`importTaxTable`へはコンポーネント内で`FormData`を組み立てて直接渡す。textarea
      DOMには依存しない）。手動貼り付け(従来のtextarea方式)は`<details>`で**既定折りたたみ**の
      予備経路として残した。`xlsx`は選択時に**動的import**（この画面でしか使わないため他画面の
      バンドルに含めない）。自動送信はせずプレビュー確認後にボタンを押す運用は維持（税務データの
      ため）。読み取り失敗時はエラーメッセージを出し、折りたたみの手動貼り付けへ誘導する。
    - ⚠️ **`xlsx`(SheetJS)のnpm公開版には修正版が無い既知の脆弱性(プロトタイプ汚染・ReDoS)がある**
      （`npm audit`で検出。SheetJS社は自社CDN配布版でのみ修正しているためnpm audit fixでは直らない）。
      オーナーと協議のうえ、**管理者自身が選んだ信頼できるローカルファイルをブラウザ内で読むだけ**
      （外部・不特定多数からのアップロードを処理するものではない）という利用形態のリスクは
      許容範囲と判断し採用した。代替案（`exceljs`。既知の重大脆弱性なしだが .xls 非対応）も
      検討したが、国税庁配布ファイルが.xls形式だったため見送った。
    - テスト: `lib/tax-table-excel.test.ts`に2件（実物相当の構造を模した合成ワークブックで
      抽出結果を検証、データ0件時にエラーを投げること）。実ファイルでの検証は上記の通り別途実施済み。
    - 🆕 **設定画面から独立し専用メニュー「税額表」に（2026-08-22、オーナー依頼）**: 頻度・重要度が
      高い機能のため`admin/settings/`から`admin/tax-table/`へ切り出した（`TaxTableForm`/
      `TaxTableRow`ごと移動。`admin/settings/page.tsx`からは`withholding_tax_table`のクエリごと
      削除）。`admin/nav.tsx`の`moreLinks`に`TableIcon`で追加（PCサイドバー「管理」グループ・
      スマホ「その他」ハンバーガーの「設定」の直後）。`importTaxTable`
      （`admin/settings/actions.ts`に残置。他の設定系アクションと同じファイルで管理）の
      `revalidatePath`も`/admin/settings`→`/admin/tax-table`に更新。
    - 🆕 **「登録済みデータ」表に、表には現れないルールの行を追加（2026-08-22、オーナー指摘）**:
      最小「以上」金額未満（＝Excelの先頭にある「(最小額)円未満」の変則行。取り込み対象外のため
      DBには保持していない）は`computeIncomeTax()`が動的に「甲欄0円・乙欄は課税対象額の3.063%」と
      判定するが、これは表の外の暗黙のルールで、登録済みデータの一覧を見ただけでは分からなかった。
      `admin/tax-table/ui.tsx`の一覧の**先頭行**（アンバー色で区別）に
      `{表示中の年の最小min_amount}円未満: 甲欄はすべて0円 / 乙欄は課税対象額の3.063%`
      を表示するようにし、DB上のデータと実際に適用される全ルールが一覧だけで分かるようにした。
    - 🆕 **画面冒頭の説明文が「88,000円」を直書きしていて矛盾（2026-08-22、オーナー指摘）**:
      `computeIncomeTax()`の閾値ハードコード撤去（本節冒頭のバグ修正）・Excel取り込み・上記の
      表外ルール表示、と一貫して「表の最小登録額は年度により変わりうる・動的に扱う」よう直したのに、
      画面冒頭の説明文だけが「課税対象額が月88,000円以上の人がいる場合に必要です(88,000円未満は
      自動計算: 乙欄3.063%・甲欄0円)」と**具体的な金額(88,000円)を直書き**したままで矛盾していた。
      「課税対象額が下の表の最小登録額以上の人がいる場合に必要です(最小登録額未満は下の一覧に
      表示のとおり自動計算されます)」に修正し、具体的な金額は上記の一覧先頭行のみが示す形に統一した。
    - 🆕 **`computeIncomeTax()`のエラーメッセージも旧画面名のままだった（2026-08-22、ドキュメント
      監査で発覚）**: 課税対象額が税額表の登録範囲の上限を超えたときの`PayrollError`メッセージが
      「設定画面から税額表を登録してください」のままで、税額表画面が独立した後も更新されていな
      かった（案内先を誤らせる）。「『税額表』画面から登録してください」に修正した
      （`src/lib/payroll.ts`）。
- **前払金控除（2026-07-26導入）**: 当期の勤務日について `advance_payments` に記録された額の合計を `computePayslip()` の
  `advanceTotal` に渡し、**差引支給額からのみ控除**する（`net_pay = gross_pay - income_tax - advance_deduction`）。
  **総支給額・課税対象額・源泉所得税は前払金があっても変わらない**（所得の控除ではなく既払い分の精算のため、
  源泉徴収は月額表による月単位の計算のまま）。詳細は「11. 日当レポート・前払金」参照。
- テストは `npm test`（Vitest 29件）。

### メール送信（`lib/smtp.ts` / `lib/email.ts`）
- 外部ライブラリなし。`cloudflare:sockets` で smtp.gmail.com:465 に TLS 接続し AUTH PLAIN。
- 送信元・会社名（差出人名）・税理士アドレスは DB（app_settings）から取得。パスワードは env（Secret）。
- **ローカル開発では送信不可**（cloudflare:sockets は本番Workersのみ）。未設定・失敗時はエラーメッセージを返し、アプリ内通知は動作。
- 用途: ①招待メール ②パスワード再設定メール（Supabase Auth 経由）③給与明細配信
  ④連絡・催促 ⑤税理士向け資料（CSV添付）。
  - 連絡は宛先が空＝全員（一斉報知）、宛先を選べば個別。両方とも有効（種別は連絡/催促）。
    **個別連絡は管理者に CC、一斉報知は管理者にも配信**（`getAdminEmails()` を利用）。
  - 併送失敗時は失敗理由（例: アプリパスワード未設定）を画面に表示。
  - **一斉報知のメールは5人ずつ(2026-10-30)**: `sendNotice` はアプリ内お知らせ(`notifications`)を**先に**保存して
    id を返し、画面(`notices/ui.tsx`)が `sendNoticeEmails(id, offset, 5)` を `hasMore` が false になるまで呼ぶ
    (給与明細の `emailPayslips` と同じ方式)。メールを送れたら `emailed` を true に更新。理由は Workers 無料プランの
    ①CPU 時間(1通ごとの TLS の暗号計算。2026-07-29 に給与明細で Error 1102)②外部通信 50回/リクエスト
    (2026-10-30 に宛先13人を1回で送って12通目以降とお知らせの保存が漏れた)。
    送る順は 従業員(社員番号順)→ 管理者 → ダミー。給与明細の配信もダミーを最後にし、順を固定している(offset で続きを送るため)。
    画面は1回の返事を60秒まで待つ。通信が切れると返事が来ないまま待ち続けることがあるため(2026-10-31)。
    時間切れなら「n/全体件まで送信を確認・続きは応答なし」と出してボタンを戻す。続きは自動で送り直さない(その回が届いていれば二重送信になる)。
    ボタンの「送信中...」は `useTransition` ではなく自前の状態で持ち、`finally` で必ず戻す(2026-11-01。
    `startTransition` の中で `router.refresh()` を呼んでいたため、メールを送り終えて結果も出たのにボタンが戻らなかった。§11.5)。
  - `sendMailToMany`(一斉用)は送信元・会社名を最初に1回だけ読み、1通あたりの通信は SMTP の1回だけ。
    操作ログは呼び出しごとにまとめて1件(「宛先 a,b,…(n件) / 件名 …」。失敗があればエラーも1件)。
  - **配信メールの冒頭1行（2026-07-29追加）**: `admin/notices/actions.ts` の `sendNotice` が本文の先頭に
    宛先に応じた挨拶行を追加してから送信する。**個別**は対象従業員の`{ニックネーム（未設定なら氏名）} さん`、
    **全員**は`従業員のみなさまへ`。アプリ内お知らせ（`notifications`テーブル）にはこの挨拶行を含めない
    （メール本文のみに付与、`d.body`自体は変更しない）。
- `email.ts` は `cc?` に対応。`getTaxName()`（税理士氏名）・`getAdminEmails()`
  （is_admin=true の在籍者メール）も提供。
- 送信は一時的失敗に備え **最大2回リトライ**、SMTP応答に **15秒タイムアウト**（ハング防止）。
- 給与明細メール（`buildPayslipMailText`）は集計に加え **日別明細**（＜日別明細＞: 日付・出勤〜退勤・休憩・
  勤務時間・交通費・昼食補助）を本文末尾に付ける。日付は **MM/DD**、時刻・休憩・勤務時間は **HH:MM**（時も
  2桁ゼロ埋め）で桁を揃える。日別行は `admin/close/actions.ts` の `emailPayslips` が当期 `work_entries` と
  従業員別`lunch_allowance_rates`（勤務日時点で有効な額。当日だけの上書きがあればその額。§17）から
  生成し `PayslipDailyRow[]` として渡す。
- 🔴 **`emailPayslips` は `employees.status` を確認していなかった（2026-08-26発覚・同日修正）**:
  `payslips` を取得するクエリの `employees(...)` に `status` が含まれておらず、配信対象の絞り込みも
  行っていなかったため、**退職済みの従業員にも給与明細メールが送られてしまう不具合**があった
  （本番で退職済みの太郎ちゃんに実際に送信されてしまい発覚）。クエリに `status` を追加し、
  `allTargets` のフィルタに `status !== "active"` の除外を追加して修正。給与明細画面自体の表示は
  変更していない。他のメール配信（お知らせ配信・招待・税理士向け）は元々 `status='active'` で
  絞られていることを確認済み（`docs/handover.md`「テスト用従業員『太郎ちゃん』の扱い」参照）。
- `Message-ID` ヘッダー付き（迷惑メール判定対策）。
- **添付対応**: `smtpSendMail` は `attachments` を受け取り multipart/mixed で送信可能。

#### 税理士向け資料（`admin/report`）
- 画面に支給一覧表を表示。ボタンは3つ：
  1. **印刷 / PDF保存**（ブラウザ印刷／`DownloadPdfButton`）
  2. **CSVダウンロード**（BOM付き `payroll_YYYY-MM.csv` をBlobで保存）
  3. **税理士へメール送信**（アプリから **自動送信**。宛先=税理士、**CSVを添付**）
- CSVの列順（税理士送付・ダウンロードとも共通の `buildCsv()`）: 従業員No/氏名/勤務日数/**勤務時間**/
  **うち深夜**/**うち残業**/**基本時給**/基本給/深夜勤務手当/残業手当/交通費/昼食補助/総支給額/
  **課税対象額**/源泉所得税/前払金控除/差引支給額/税区分
  （勤務時間・うち深夜・うち残業は H:MM。2026-07-23に深夜列、2026-07-24に残業列、2026-08-25に
  課税対象額列を追加、締め処理画面の一覧表と列構成を統一）。**総支給額が0円の人はCSV出力対象外**
  （給与明細画面には表示したまま。2026-08-25追加）。
- 送信ボタンはダイアログを開き、**補足事項/申し送り事項**（textarea）を入力できる。入力内容は
  本文末尾に追記される。本文に勤務データ表は載せない（数値は添付CSVに集約）。
- 宛名・テスト送信機能の詳細は「15. 税理士向けメールの拡充」参照（2026-08-25に大幅拡充。宛名は
  現在2行対応。**一時期CSVに加えてPDFも添付していたが、解像度が粗く2026-08-28に撤回済み**
  （2026-10-10 に画質を落とさない形で再追加。締め画面からの送信は CSV＋PDF、設定画面のテスト送信も
  2026-10-26 から CSV＋PDF。詳細は15.3）。
- 実装: `admin/report/actions.ts`（`loadReport`/`buildTaxReportCsv`/`sendTaxReport`/`sendTaxReportTest`/
  `previewTaxReportRows`/`previewTaxReportTestRows`）、`admin/report/ui.tsx`（`SendReportButton` の
  モーダル + `DownloadCsvButton` + `DownloadPdfButton`）。
- （以前は mailto 方式だったが、CSV自動添付付きの自動送信に戻した。CSVダウンロードは引き続き提供。）

---

## 5. デプロイ / 運用

### デプロイ方式
- Cloudflare Workers Builds（GitHub App `cloudflare-workers-and-pages` 連携）。**main ブランチへの
  push で自動ビルド・デプロイ**（push した commit の check run `Workers Builds: oominami-payroll`
  で成否を確認可能）。
- ビルドコマンド: `npx opennextjs-cloudflare build`
- デプロイコマンド: `npx opennextjs-cloudflare deploy`（`npm run deploy`）。**pushとは独立した経路**
  （working treeを直接Cloudflareへアップロードするため、コミット・push前でも実行できてしまう）。
  ローカルCLIセッションからの緊急デプロイ等に使えるが、通常は「コミット→push→Workers Builds任せ」が
  ビルドログを一本化できて安全（2026-09-02確認）。
- ⚠️ Cloudflare 側で過去バージョンの「Retry build」をすると、その時点のコミットで再ビルドされ、
  Plaintext 変数が消える。設定変更は必ず「最新 main の再デプロイ」または DB/Secret 側で行う。

### 環境変数
| 変数 | 置き場所 | 備考 |
|------|---------|------|
| NEXT_PUBLIC_SUPABASE_URL | wrangler.jsonc vars + .env | ビルド時にクライアントへ埋め込み |
| NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY | wrangler.jsonc vars + .env | 同上（公開キー） |
| NEXT_PUBLIC_SITE_URL | wrangler.jsonc vars + .env | 認証メールのリンク生成に使う本番URL固定値（2026-07-18追加、`src/lib/site-url.ts`） |
| GMAIL_APP_PASSWORD | **Cloudflare Secret** | Gmailアプリパスワード（2段階認証必須） |
| gmail_user / tax_accountant_email / company_name | **DB: app_settings** | 管理画面の「設定」から変更 |

### Supabase Auth 設定（本番URL）
- Authentication → URL Configuration:
  - Site URL: `https://oominami-payroll.shinsekai.workers.dev`
  - Redirect URLs: `https://oominami-payroll.shinsekai.workers.dev/auth/callback`
    （`?setup=1` 付きも同じパスなので許可される）
- Authentication → SMTP Settings: カスタムSMTP（自社Gmail）設定済み。
  これにより無料枠のままメールテンプレートを編集可能（件名/本文の日本語化は運用対応）。
- **⚠️ メールテンプレートは「3つとも」token_hash リンクに変更必須**（既定の `{{ .ConfirmationURL }}` の
  ままだと初回登録・再設定が壊れる。詳細は「4. 認証・ロール」）:
  - **「Magic Link」**（既存アカウントへの再招待・ログイン用）:
    `{{ .SiteURL }}/auth/callback?token_hash={{ .TokenHash }}&type=magiclink&setup=1`
  - **「Reset password」**（パスワード再設定で使用）:
    `{{ .SiteURL }}/auth/callback?token_hash={{ .TokenHash }}&type=recovery&setup=1`
  - **「Confirm signup」**（★見落としやすい・2026-07-19に発覚。**そのメールアドレスへの初回招待時**に
    使われる。Magic Linkだけ設定して安心していると、初回招待だけがここを通り不具合が再発する）:
    `{{ .SiteURL }}/auth/callback?token_hash={{ .TokenHash }}&type=signup&setup=1`
  - 3つとも「Reset template（初期化）」を実行すると既定に戻り再発するので注意。
- Redirect URLs に `/set-password` も登録済み（現行の token_hash 方式では `/auth/callback` 経由で
  セッションを確立してから遷移するため必須ではないが、残置しても無害）。

### 無料枠での運用
- Supabase 無料 / Cloudflare Workers 無料 / Gmail SMTP（無料枠）で運用。
- Supabase 無料プロジェクトは長期未アクセスで一時停止する点に注意（現状 cron ping は未設定 → 未実装事項参照）。

### 👤 アカウント設定画面（2026-08-06追加）
- **ログアウト（2026-10-28、オーナー依頼）**: メニュー（スマホの「その他」）・PC の左下サイドバーから外し、
  この画面の**最下部・右下**に置く（`src/app/account/LogoutSection.tsx`。管理者・従業員それぞれの `signOut` を渡す）。
  押すと画面内に「ログアウトしてよいですか？」と「キャンセル」「ログアウトする」を出す（ブラウザの `confirm()` は
  ホーム画面アプリで出方がまちまちなので使わない）。承認待ちの画面（`/device-pending`）のログアウトはそのまま。
`/admin/account`（管理者）・`/account`（従業員）の2ルート。中身は共通コンポーネント
`src/app/account/AccountSettingsView.tsx` を薄い `page.tsx` から呼ぶ構成
（`DailyReportView` と同じ「共通コンポーネント＋役割ごとの薄いpage.tsx」パターン）。

- **導線**: ヘッダーの氏名/ニックネーム表示に人物アイコン（`admin/nav.tsx`の`PersonIcon`）を
  添え、タップでこの画面へ遷移する。**配置はメニューの位置に合わせて左右を変える**
  （管理者PC/タブレットの左サイドバーではアイコンが名前の左、管理者スマホの上部ヘッダーと
  従業員（常に上部ヘッダー）ではアイコンが名前の右。オーナー指定）。
- **プロフィール編集**（ニックネーム・氏名・ふりがな）: SECURITY DEFINER関数
  `update_own_profile(p_nickname, p_name, p_furigana)`経由。
  🔴 **RLSの自己UPDATEポリシー＋列単位GRANTではなく関数にした理由**: 管理者用の
  `employees_admin_all`ポリシーと本人の自己更新は**同じ`authenticated`ロール**で動くため、
  列単位GRANTで絞ると管理者が他の列（email/is_admin/status等）を更新する権限まで
  一緒に制限されてしまう。関数側で「自分の行の、この3列だけ」に固定するほうが安全。
- **通知（この端末で受け取るボタン）**: 旧`admin/settings`の`NotifySettingsForm`をここへ移設。
  **管理者・従業員の両方に表示**する（現状は従業員向けの通知は無いが、将来のための準備。
  オーナー明示）。サーバーアクションは`account/actions.ts`の
  `saveMyPushSubscription`/`deleteMyPushSubscription`（`requireEmployee()`ベース）。
- **通知種類別スイッチ（管理者のみ）**: 出勤/退勤で別々にオン/オフできる
  （`notify_missing_punch_in`/`notify_missing_punch_out`。旧: 単一スイッチ
  `notify_missing_punch`から分離）。`admin/settings`画面からは完全に削除済み。

### 🔔 未打刻通知（Web Push・2026-08-04追加）
シフトの**出勤予定を5分・退勤予定を30分**過ぎても打刻が無いとき、管理者の端末へ
**OS通知**（アプリを閉じていても届く）を送る。

- **経路**: `pg_cron`(5分ごと) → `collect_punch_alerts()` → `pg_net` で
  `POST /api/notify/punch` → Web Push 送信。
- **役割分担**: 検出・重複判定・送信先の解決は**すべてDB内のSQL**。API ルートは
  暗号化と送信だけで、**DBを一切読まない**。
  - 理由(1) Cloudflare 無料プランの CPU 10ms 制限（Error 1102 の実績あり）を避ける。
  - 理由(2) このアプリは **service_role キーを持たない**ため、サーバー側から RLS を
    越えて `push_subscriptions` を読めない。cron が購読情報ごと POST する。
- **認証**: 共有シークレット `NOTIFY_SECRET` を `x-notify-secret` ヘッダーで照合。
  🔴 **middleware の公開パスに `/api` を含めること**。含めないと cron の POST が
  `/login` にリダイレクトされ、**エラーも出ないまま通知だけが動かない**。
- **重複防止**: `punch_alerts(employee_id, work_date, kind)` が主キー。
  `insert … on conflict do nothing returning` で「今回初めて検出した分」だけを取り出す。
- **遡り上限12時間**: 機能を有効にした瞬間に過去の未打刻が一斉送信されるのを防ぐ。
- 🔴 **終了時刻は「開始＋経過時間」で求める**（終了≦開始なら+24h）。`work_date` は
  業務日付なので、深夜番(0:00〜9:00)は開始が翌日。単純に `work_date + 終了時刻` に
  すると深夜番の終了が同日9:00になり検出が壊れる。
- **鍵**: VAPID。`NEXT_PUBLIC_VAPID_PUBLIC_KEY` / `VAPID_PRIVATE_KEY`(Secret) /
  `VAPID_SUBJECT`。生成は `scripts/generate-vapid-keys.mjs`。
  🔴 **鍵を作り直すと既存の購読が全て無効**になる（各端末で再登録が必要）。
- **暗号化**: `src/lib/web-push.ts`。npm の `web-push` は Node 依存で Workers での動作が
  保証されないため **Web Crypto API のみで自前実装**（RFC 8292 VAPID / RFC 8291 aes128gcm）。
  **RFC 8291 の公式テストベクタで固定テスト済み**（`web-push.test.ts`）。
- **端末登録**: 通知は端末ごとに許可が要る。設定画面の「この端末で通知を受け取る」で購読。
  iPhone/iPad は**ホーム画面に追加した PWA からのみ**（Safari のタブでは Push 不可）。
- **テスト通知**（2026-09-18追加・管理者/従業員共通）: 登録済みの端末では「この端末にテスト通知を送る」
  ボタンが出る。サーバーアクション `sendTestPushToThisDevice(endpoint)`（`app/account/actions.ts`）が
  **押した端末の購読1件だけ**に送る（RLS により自分の購読しか読めないので他人には送れない）。
  404/410（失効）が返ったらその購読を削除し、登録し直すよう案内する。
  🔴 **送信成功＝通知が出る、ではない**。Apple の Web Push は購読が実質無効でも 2xx を返し続けることがあり
  （2026-09-18に発生。§24.5 の実機確認の節・引継書参照）、失効として検出できない。最終確認は
  「端末に通知が見えたか」なので、成功メッセージにも登録し直しの手順を書いている。
- **Service Worker**: `push` / `notificationclick` を追加。この時点では `fetch` を横取りしない
  （2026-10-14 に復帰画面のためだけの限定的な `fetch` を追加。下記「PWA / 自動更新」参照）。

### 🔔 シフト開始前・終了前後の通知（従業員向け・Web Push・2026-09-26追加）
本人がアカウント設定 > 通知 >「シフトの通知」で「**出勤予定時間**の N 分前に通知する」（5〜720分）を
オンにすると、**確定済みの月のシフト**の開始 N 分前に**本人の端末だけ**へ通知する。未打刻通知と同じ設計。

- **設定**: `shift_reminder_settings`（従業員ごと1行。行が無い=オフ。RLSで本人のみ読み書き）。
- **検出**: `collect_shift_reminders()`。開始日時は `collect_punch_alerts()` と同じ求め方
  （個別時刻 > その日の枠設定 `work_setting_at` > 既定値。5時前の開始は翌日）。
  調整中の月（`is_shift_draft`）・出勤打刻済みの日・退職者は対象外。開始時刻を過ぎたら送らない。
- **画面の文言（2026-09-27 オーナー依頼）**: 「シフトの開始時間／終了時間」→「**出勤予定時間／退勤予定時間**」。
  届く通知の本文（「シフト開始の60分前です」等）は変えていない。
- **終了の通知（2026-09-26追加）**: 同じ欄の「退勤予定時間の N 分前に通知する」（-720〜720分、
  `end_minutes_before`）。**マイナスは終了の N 分後**（退勤打刻の忘れ防止）。出勤打刻済み・退勤打刻がまだの日だけ、
  予定時刻から10分以内に限って送る（設定変更の直後に何時間も前のシフトへ飛ばさないため）。
  開始・終了は別々にオン/オフでき、両方オフなら行を消す。文面は `src/lib/shift-reminder-notify.ts`。
- **重複防止**: `shift_reminders`（従業員, 業務日, 種類 start/end, 基準日時 `target_at`）。通知後にシフト時刻が変わったら新しい時刻で再通知。
- **定期実行**: pg_cron `shift-reminders`（**毎分**。N分前のずれを1分以内にするため）。対象が無ければ
  SQLだけで終わり Worker は起こさない。送信口は `POST /api/notify/shift-reminder`。
- **Vault**: `notify_secret` は共用。送信先URLは `notify_shift_reminder_url` があればそれを使い、
  無ければ `notify_url`（…/api/notify/punch）の末尾を置き換えて組み立てる（追加登録は不要）。

### 🔔 シフト変更通知（従業員向け・Web Push・2026-09-30追加）
**確定済みの月**に、自分のシフト予定が**本人以外（リーダ・管理者）**によって変更されたら本人の端末へ通知する。

- **設定**: アカウント設定 > 通知 >「シフトの通知」の「シフト変更通知」（従業員の画面だけに出る）。
  `shift_reminder_settings.shift_change`（**null・行なし=オン**。既定オン）。
- **検出**: `shift_assignments` の AFTER トリガー `shift_assignments_on_change()` が、確定月（`not is_shift_draft`）かつ
  操作者≠本人のとき `shift_change_notices` に「変更前→変更後」（`shift_text()` で「遅番(16:00〜)」等に整形）を積む。
- **まとめて1通**: 枠→変則出勤→変則退勤と続けて変えると何通も飛ぶため、pg_cron `shift-change-notices`（毎分）の
  `collect_shift_change_notices()` が**その人への最後の変更から2分たったら**1通にまとめる。同じ日の複数回の変更は
  「最初の変更前→最後の変更後」にし、元に戻っていれば送らない。送信口は `POST /api/notify/shift-change`
  （URLは `notify_url` の末尾を置き換え）。文面は `src/lib/shift-change-notify.ts`（本文は5日分まで、以降「ほかN日」）。
- 送信済み（`notified_at`）は90日で削除。端末未登録の人は送信済みにだけして送らない。

### 🔔 初回ログイン通知（Web Push・2026-08-08追加）
新しい従業員が**初回パスワード設定を完了した瞬間**、管理者の端末へPush通知を送る
（「○○さんが初回パスワード設定を完了し、利用を開始しました」）。未打刻通知と同じ設計方針を踏襲。

- **経路**: `/set-password`（`setup=1`クエリの時のみ＝初回登録フロー）で `updateUser`成功後、
  クライアントから `notify_first_login()`（SECURITY DEFINER RPC）を呼ぶ → RPC内で
  管理者の`push_subscriptions`を集め`pg_net`で`POST /api/notify/first-login` → Web Push送信。
  未打刻通知が`pg_cron`起点なのに対し、こちらは**本人操作起点**（ユーザーのブラウザ→RPC）の点が異なる。
- **`setup=1`で初回登録とパスワード再設定を区別**: `/auth/confirm`が`/set-password`へ遷移する際、
  初回登録(`setup=1`)は`?setup=1`を残したまま渡し、再設定(`type=recovery`)は付けない。
  `set-password/page.tsx`はこのクエリで分岐し、操作ログのaction文字列も
  「初回ログイン」（初回）と「パスワード設定」（再設定・従来どおり）で分ける。
  **通知は初回のみ送る**（再設定のたびに管理者へ通知が飛ぶのを避けるため）。
- **RPCが直接送信APIをpg_netで叩く**（サーバーアクション経由にしていない）理由は未打刻通知と同じ:
  このアプリは`service_role`キーを持たないため、通常のクライアント/サーバーからはRLSを越えて
  他人（管理者）の`push_subscriptions`を読めない。SECURITY DEFINER関数の中でだけ横断的に読む。
- **Vault**: シークレット`notify_secret`は未打刻通知と共用（新規登録不要）。送信先URLのみ新規に
  `notify_first_login_url`として登録（`supabase/migrations/20260808010000_first_login_notify.sql`
  末尾に復元手順あり。DR復旧時はVaultへの再登録が必要）。
- 送信APIは`src/app/api/notify/first-login/route.ts`（`src/app/api/notify/punch`と同一パターン）。
- **オン/オフスイッチ（2026-08-08追加）**: `app_settings`の`notify_first_login`キー（既定`true`）。
  `notify_first_login()`はRPC冒頭でこのフラグを確認し、`false`なら何もせず正常終了する
  （未打刻通知の`notify_missing_punch_in/_out`と同じ`coalesce(value <> 'false', true)`パターン）。
  管理者アカウント設定画面「通知対象（管理者向け）」の3つ目のチェックボックスから変更する。
- **UI配置（2026-08-08）**: 「通知対象（管理者向け）」（旧称: 未打刻通知（管理者向け）。
  出勤/退勤/初回ログインの3スイッチに増えたため名称変更）は、独立したセクションではなく
  **「通知」枠（端末の通知許可セクション）の内側にネスト**して表示する
  （`DeviceNotificationSection`が`notifyTypeSection` propとして`NotifyTypeForm`を受け取り、
  自身の`<section>`内の末尾で描画する）。端末側の通知許可が親、通知対象の選別が子という
  親子関係を画面構造にも反映させる意図（オーナー指定）。

### スマホの縮小表示の案内（2026-10-28）
Safari の「ぁあ」でページを **50%** に縮小すると、ページから見た画面の幅が広がって PC 用のレイアウト（左のサイドバー）になり、
文字も半分の大きさになる。**この設定はサイトごとに残り、ホーム画面アプリにも効く**（オーナーの iPhone で再現。ピンチでは
縮小できない。75% まではスマホ用のまま）。本人は原因に気づけないので、`pwa/ZoomHint.tsx`（ルートの layout に常設）が、
スマホ（iPhone・Android）でページの幅が端末の画面幅（向きに合わせて短辺/長辺）の1.15倍より広いときに、画面の上に
直し方（「ぁあ」→ 100%）を出す。× で閉じるとその間（sessionStorage）は出さない。経費管理には未設置。
2026-10-29 見直し: 画面の上だと iPhone の時計の下のぼかしに重なって読めないため、**画面中央のカード**にし、縮小の倍率ぶん
CSS `zoom` で大きくしてふつうの文字の大きさに見せる。ホーム画面アプリでは「Safari でサイトを開く→100%→アプリを開き直す」、
`/install` では「このまま追加するとアプリも縮小されたまま」の一文を足す。**ページの側から倍率を 100% に戻すボタンは作れない**
（ブラウザの設定で、Web ページからは変えられない）。
ホーム画面アプリの案内では、サイトのアドレスを `x-safari-https://<host>/` のリンクにする（ふつうのリンクだとアプリの中で開く）。
**オーナーの iPhone で確認済み（2026-10-29）**: アプリから Safari に切り替わって開き、そのまま 100% に戻せた。Safari を 100% に戻すと、
既にあるホーム画面アプリも元の表示に戻る。

### PWA / 自動更新（Service Worker）
ホーム画面追加した PWA で、エンドユーザーが**ロゴ1タップで最新化**でき、新版デプロイ時に
**「新しいバージョンがあります」バナー**で更新を促す仕組み。

- **最小 Service Worker**: `scripts/generate-sw.mjs` がビルド時に `public/sw.js` を生成し、
  `SW_VERSION`（アプリ関連ファイルの内容ハッシュ）を刻印する。キャッシュは使わない。役割は「更新検知」・
  `SKIP_WAITING` による有効化・Web Push・復帰画面。`activate` で旧キャッシュを掃除し `clients.claim()`。
- **復帰画面（2026-10-14）**: Cloudflare 無料プランの CPU 時間上限を超えると、Cloudflare が英語の文字だけの
  画面（Error 1102「Worker exceeded CPU time limit.」）を返し、ホーム画面アプリでは戻れなくなる。そこで
  `fetch` ハンドラ（`RECOVERY_SNIPPET`）を**画面の読み込み（`mode === "navigate"` の GET）だけ**に限定して置き、
  **「500番台かつ HTML でない」応答・通信エラーのときだけ**「画面を表示できませんでした」＋
  「もう一度読み込む／前の画面に戻る／ホームへ」の画面に差し替える。それ以外は受け取った応答をそのまま返す。
  🔴 RSC・API・サーバーアクション・静的ファイルには触らない（`fetch` を広く横取りして本番障害になった過去があるため）。
  経費管理（`/expense/` の SW）にも同じものがあり、直すときは両方の `scripts/generate-sw.mjs` を揃える。
- **更新バナー**: `src/app/pwa/ReloadPrompt.tsx`（素の `navigator.serviceWorker`）。ルート
  `layout.tsx` に常設。登録後は約1分間隔で `registration.update()` をポーリングし、`SW_VERSION` が
  変わった新版を検知するとバナー表示 → タップで `SKIP_WAITING` → **新 SW が `activated` になるのを
  待って**リロード（＋2.5秒のフォールバックタイマー）。初回インストール時は誤リロードしないよう
  `controller` の有無でガード。
  - **バナーの重複表示防止（2段構え）**: 待機中の新 SW は1つでも、`reg.waiting`/`updatefound`/ポーリング/
    `visibilitychange` の複数経路が同じ SW に対して `showBanner` を呼ぶため、以前は1デプロイで2〜3回出た。
    1. **ページ内**: 通知済みの `ServiceWorker` インスタンスを ref に記録し同一版は1回だけ通知。
    2. **リロードを跨ぐ（2026-08-02追加）**: 新 SW に `GET_VERSION` を投げて `SW_VERSION` を取得し、
       `localStorage["sw-notified-version"]` に記録する。更新ボタンを押した時と✕で閉じた時に書き込む。
  - 🔴 **なぜ2が必要か（1だけでは足りなかった実バグ）**: 以前は更新ボタンで「0.8秒後に無条件リロード」
    していた。iOS standalone は新 SW の有効化が遅く0.8秒に間に合わないことがあり、**新版が waiting の
    まま残った状態でリロード**される。すると ref がリセットされる一方 `reg.waiting` は生きているので、
    **同じ1デプロイに対してバナーがもう一度出た**。✕で閉じた場合も、記録がページを離れると消えるため
    再表示されていた。→ ①有効化を待ってからリロード、②バージョンを端末に記録、の両方で解消。
  - **「通知済み」にしても未更新のままにはならない**。この SW は応答をキャッシュせず、復帰画面以外は横取りしないので、
    **アプリの中身はリロードした時点で必ず最新**になる。SW の waiting 状態はアプリのバージョンとは
    無関係で、バナーは「新しいデプロイがあるので読み直してください」の通知にすぎない。
    この前提があるので「1デプロイにつき1回だけ通知」は安全。
  - **クリックフィードバック**: 更新ボタン押下で「更新中...」に切替＋ボタン無効化（✕も一時非表示）してから
    リロードする（同一タブのリロードは無反応に見え連打されやすいため）。
- **ロゴ1タップ更新**: `src/app/pwa/reloadApp.ts` を `admin/nav.tsx` の `LogoButton` に配線
  （管理・従業員ヘッダー）。待機/インストール中の新 SW を有効化して確実に最新化する。
- **マニフェスト**: `src/app/manifest.ts`（`/manifest.webmanifest`）。`viewport-fit=cover`。
- **ビルド**: `build` は `node scripts/generate-sw.mjs && next build`。**Turbopack のまま**（重要）。
- **middleware**: `/sw.js`・`/manifest.webmanifest` は matcher から除外（未ログイン時に /login へ
  リダイレクトされると SW 登録が壊れるため）。
- **バージョン表示（ビルド時刻）**: `next.config.ts` がビルド時に JST の `yyyy-mm-dd hh:MM` を
  `NEXT_PUBLIC_BUILD_TIME` として埋め込み、管理サイドバー最下部（PC/iPad）に `ver.…` を表示する。
  端末が最新版を取り込めたか一目で確認できる（更新デバッグの最重要シグナル）。表示用のこの値と、
  更新検知用の `SW_VERSION`（内容ハッシュ）は独立している。
- **PWA アイコン**: iOS/macOS Safari はホーム/Dock アイコンに SVG を使えないため、PNG を用意している。
  `public/icon-192.png` / `public/icon-512.png` / `src/app/apple-icon.png`（`scripts/generate-icons.mjs`
  が `public/logo.svg` から sharp で生成・白背景でflatten）。`manifest.ts` は PNG を参照。
- **更新バナーの iOS 対応**: `navigator.serviceWorker.controller` は iOS standalone で null になり得るため、
  `reg.waiting`/`reg.active` で検知し、`visibilitychange` でも更新チェックする。

> ⚠️ **Cloudflare Workers + opennext での重要な教訓**（過去に本番障害を起こした）
> - `@serwist/next` の `defaultCache` は**ページ遷移/RSC を横取り**し、この環境では全メニュー遷移が
>   「This page couldn't load」で失敗する（リロードでのみ復帰）。**使用禁止**。SW は fetch 非介入に保つ。
> - `@serwist/next` は webpack ビルドを要求し、Next16 既定の Turbopack から切り替わること自体もリスク。
>   本構成は Serwist を使わず Turbopack を維持している。
> - iOS standalone は SW 更新の反映が鈍い。壊れた SW を配ってしまった場合は、`/sw.js` を自己解除する
>   **キルスイッチ SW**（unregister＋全キャッシュ削除＋再読込）に差し替えて回収する。
> - 🔴 **`SW_VERSION` は「ビルド時点の `git rev-parse --short HEAD`」であり、作業ツリーの差分は見ない**。
>   コミットせずに `npm run deploy`（`opennextjs-cloudflare build && deploy`）を実行すると、Worker の
>   コード自体は新しくなるのに `SW_VERSION` は直前のコミットのままで変わらず、**端末側は「更新なし」と
>   判定して更新バナーが一切出ない**（2026-08-23に実際発生）。デプロイ前に必ず `git commit` してから
>   `npm run deploy` すること。この事象は本番稼働に支障は無い（新コードは即配信されている）が、
>   ユーザーに更新完了を知らせる手段が失われる点が問題。

---

## 6. 既知の制約・注意点
- メール送信はローカル不可（本番のみ）。動作確認は本番デプロイ後に行う。
- 新規宛先へのメールは受信側で迷惑メール判定されやすい（特にiCloud）。初回は迷惑メール確認を案内。
- 給与計算は「時給制アルバイト・源泉徴収のみ」を対象。社会保険・年末調整は対象外。
- 源泉徴収税額表は年度ごとに管理画面から取り込む必要あり（88,000円以上の該当者が出る場合）。
- Supabase無料プランでは「漏洩パスワード保護（Leaked Password Protection）」が使えない
  （Attack Protectionでオンにしても "available on Pro Plans and up" で保存失敗する）。
  代替として`/set-password`にアプリ側で英数字混在の必須化を実装済み（下記「6.1 セキュリティ」参照）。

### 6.1 セキュリティ（2026-07-18 レビュー・対応済み）
外部からのセキュリティレビューを実施し、致命的1件・危険4件・勧告5件を洗い出して全件対応した。
詳細な経緯・調査ログ・対応メモは `docs/security-review-2026-07-18.md` を参照（今後の追加レビュー
はこのファイルに追記していく運用）。設計に影響する主なポイントのみここに要約する。

- **認証リンクのHostヘッダー依存を廃止**（致命的）: 初回登録・パスワード再設定メールのリンク先を
  リクエストヘッダーではなく`NEXT_PUBLIC_SITE_URL`（固定値）から生成するよう変更
  （`src/lib/site-url.ts`）。Hostヘッダー詐称によるアカウント乗っ取りリスクを解消。
- **セキュリティヘッダーの追加**: `next.config.ts`に`X-Frame-Options`・`X-Content-Type-Options`・
  `Strict-Transport-Security`・`Referrer-Policy`・`Permissions-Policy`を設定。
- **DB権限の最小化**: `delete_employee`・`count_employee_work_entries`・`get_clock_settings`の
  anon実行権限を剥奪し`authenticated`のみに限定（いずれも常にログイン後にしか呼ばれないため機能影響なし）。
- **`log_activity`のフラッド対策**: 未ログイン由来の呼び出しが1分間に20件を超えると記録をスキップ
  （登録/パスワード再設定申請フローに必要なanon実行権限自体は維持）。
- **依存脆弱性の解消**: `package.json`に`"overrides": {"postcss": "^8.5.10"}`を追加し、Next内部に
  バンドルされた脆弱なpostcssを固定。`npm audit`は0件。
- **パスワードポリシー強化**: 8文字以上に加え英字・数字の両方を必須化（`set-password/page.tsx`）。
- **一般ユーザー向けエラーメッセージの汎用化**: 打刻（`clock/actions.ts`）で生のDBエラー文を画面表示
  せず、汎用メッセージ+`logActivity`でのサーバー側記録に変更。
- **アカウント列挙対策**: 初回登録申請（`sendRegisterLink`）も未登録メールで成功と同じ応答を返すよう
  統一（`requestPasswordReset`と同じ設計）。
- **認証リンクのプリフェッチ耐性**（レビュー後に別途発見・対応）: `/auth/callback`での即時トークン
  検証をやめ、`/auth/confirm`でのボタン押下後にのみ検証するよう変更。詳細は「4. 認証・ロール」参照。

### 6.2 操作ログのランク制（2026-07-19導入）

`/admin/logs` のバッジ配色は、カテゴリ(action文字列)ごとに個別の色を決め打ちするのではなく、
まず**4段階のランク**を割り当て、ランクに応じた色を適用する方式にしている
（`src/app/admin/logs/LogsView.tsx` の `RANK_BY_ACTION`／`RANK_CLASS`。2026-08-08に`page.tsx`から
分離。理由は下記「日単位トグル・カテゴリ絞り込み」参照）。新しいログカテゴリを追加する際は、
まずこの4ランクのどれに該当するかを判断してから `RANK_BY_ACTION` に追記すること（個別に色を決めない）。

| ランク | 色 | 意味 | 該当カテゴリ |
|--------|-----|------|-------------|
| 1. ルーチン | グレー（`bg-gray-100 text-gray-600`） | 必要に応じて参照する日常操作の情報 | ログイン、打刻（QR打刻の画面を開いた記録を含む。2026-10-06に旧「打刻画面」を統合）、シフト、バックアップ、ログ削除（90日超過分の自動間引き） |
| 2. イベント | ブルー（`bg-blue-50 text-blue-700`） | 不定期に発生する重要な作業 | パスワード設定、**初回ログイン**（2026-08-08追加。初回パスワード設定完了）、メール送信、削除（従業員の完全削除）、権限変更、締め処理、締め解除、支払済み、**勤務修正**（2026-10-06追加） |
| 3. 警告 | オレンジ（`bg-amber-50 text-amber-700`。**従来「パスワード設定」に使っていた色をそのまま踏襲**） | 管理者として注視すべき状況 | 打刻拒否（圏外・reject方針で拒否した分と、警告のみ方針で通した分。後者は詳細に「警告のみで記録」。2026-10-06に旧「圏外打刻」を統合）、**打刻失敗**（2026-09-27追加。すでに出勤済み・出勤記録なし・締め済み・送信できなかった） |
| 4. エラー | 赤（`bg-red-50 text-red-700`） | システム例外・処理失敗など管理者対応/復旧が必要な状況 | DB書き込み失敗（出勤/退勤打刻・従業員削除等）、締め処理失敗、税額表取込失敗、メール送信失敗（サービスから返されたエラー） |

**日単位トグル開閉・カテゴリ絞り込み（2026-08-08追加）**: `/admin/logs`はサーバーコンポーネント
（`page.tsx`、`requireAdmin()`＋データ取得のみ）から表示用クライアントコンポーネント
`LogsView.tsx`を分離し、UI操作用の状態（開閉中の日・選択中カテゴリ）はクライアント側に持たせている。
- **日単位グループ化**: JST日付でグループ化し、日付ヘッダー（▼アイコン・件数バッジ、背景
  `bg-gray-200`/hover`bg-gray-300`でコントラストを強めている・2026-08-08）をクリックで開閉。
  **既定で「8日以前」（今日を含め9日目以降）の日は閉じた状態にする**（2026-08-09追加。
  `jstDaysAgo()`でJST暦日ベースの日数差を計算し、`collapsedDays`の初期値を`useState`の
  遅延初期化関数で構築する。手動でトグルした日はその操作が優先される＝自然に上書きされる）。
- **カテゴリ絞り込み**: 取得済みログから実際に存在するaction文字列を集めてプルダウンの選択肢にする
  （固定リストではない）。「すべて」既定。絞り込みはグループ化の**前**に適用するため、
  カテゴリを絞ると該当しない日はそもそも表示されない。
- **詳細列は折り返さない（2026-08-09追加）**: iPhoneで詳細欄の文字列が縦に折り返され読みにくい
  という指摘に対応。テーブルの`w-full`を外し、詳細`<td>`にも`whitespace-nowrap`を付けて、
  はみ出す場合は`overflow-x-auto`の横スクロールに任せる形にした（折り返しよりスクロールを優先）。

- 未知のカテゴリ（`RANK_BY_ACTION` に無い action 文字列）は既定でルーチン扱い（グレー）にする。
- 「削除」（従業員の完全削除）は本来アプリの意図した操作だが不定期かつ重要なため**イベント**に分類し、
  「打刻拒否」のような**異常系（管理者が注視すべき状況）とは区別**している
  （システムの正常動作としての削除 vs. 想定外の状況を示す警告、という違い）。
- 「エラー」ランクは**真のシステム例外専用**とする方針（2026-07-19に明確化）。当初は「打刻拒否(圏外)」も
  「エラー」で記録していたが、これは運用上想定内の状況であり管理者の復旧対応を要しないため「警告」ランクの
  専用カテゴリに切り出した（詳細はハンドオーバー参照）。
- **「打刻画面」「打刻失敗」（2026-09-27追加）**: 「QRで打刻したはずなのに記録が無い」の切り分け用。以前は、
  ボタンを押さずに閉じた・出勤QRを誤って読んだ・通信失敗のどれでも操作ログに何も残らず、原因を区別できなかった。
  - 打刻画面: 画面の表示後にクライアントから `logClockView`（QR／メニュー、PWA／ブラウザ）。サーバー側で記録すると
    リンクの先読みでも記録されうるため、実際に表示されたときだけ記録する。
  - 打刻失敗: サーバーで断った場合（`punchClock` 内）と、サーバーに届かなかった場合（クライアントの catch から `reportClockError`。
    通信が戻っていないと届かない補助）。
  - 読み方: 「打刻画面」だけあって「打刻」が無い＝画面は開いたがボタンを押していない／送信できなかった。
    どちらも無い＝画面まで届いていない（QRを読めていない・ログイン画面で離脱）。
  - 2026-10-06 からカテゴリは「打刻」に統合（詳細の「…の打刻画面を開いた」で見分ける）。
  - **2026-10-26 「打刻画面を開いた」の記録はやめた**（オーナー依頼。件数が多いため。`logClockView` は削除）。代わりに
    出勤・退勤の「打刻」の記録の末尾に `(アプリメニュー・PWA)` / `(標準カメラから・ブラウザ)` を付ける
    （`punchClock` の `from_menu`・`standalone`。アプリ内のQR読み取りも `from` が付くので「アプリメニュー」）。
    そのため「画面は開いたがボタンを押していない」は操作ログでは見分けられなくなった。
- **アカウントでの絞り込み（2026-10-11・オーナー依頼）**: 選択肢は actor_id(従業員ID)でまとめ(ニックネームを変えると記録時の
  actor_name が変わるため)、今のニックネーム(未設定なら氏名)で出す。在職者(No順)→ 従業員以外の記録(自動バックアップ・
  システム・未ログイン。actor_name でまとめる)→ 退職者(「(退職)」付き)の順。一覧の名前は記録時のまま。
- **カテゴリの整理（2026-10-06・オーナー依頼）**: 似たカテゴリを1つにまとめ、何をしたかは詳細の先頭（「作成: 」「変更: 」など）に書く。
  既存のログもマイグレーション `20261006011240_activity_log_categories.sql` で書き換え済み。

  | 新カテゴリ | 旧カテゴリ |
  |---|---|
  | 通知設定 | notify_settings_update |
  | アプリの解説 | アプリの解説を追加／変更／削除 |
  | バックアップ | レシートのバックアップ |
  | 営業カレンダー | 営業カレンダー作成／作り直し／変更／の注釈を変更／のイベント追加・変更・削除／自動作成失敗 |
  | 営業・勤務時間 | 営業と勤務時間を変更／削除、営業時間の定義を変更 |
  | 打刻拒否 | 圏外打刻 |
  | 打刻 | 打刻画面 |
  | プロフィール | プロフィール更新 |
  | 給与設定 | 時給変更、昼食補助変更 |

  - **実行者「システム」**: 未ログインで送るメール（初回登録の確認・パスワード再設定の本人申請）は、`log_activity()` で
    実行者を「(未ログイン)」ではなく「システム」にする。
  - **勤務修正（2026-10-06追加）**: 勤務表（従業員の `/timesheet`・管理者の `/admin/timesheet`）で保存・削除したときに、
    対象従業員名・日付・変わった項目（出勤・退勤・交通費・昼食費＝管理者のみ）の変更前→変更後を記録する
    （例: `RYO 2026-10-05 退勤 22:00→22:30 / 交通費 なし→500円(電車 A→B 往復)`。新規は「新規: 」、削除は「削除: 」）。
    メモだけの変更は記録しない。共通処理は `src/app/(employee)/timesheet/change-log.ts`。QR打刻は従来どおり「打刻」。

---

### 6.2.1 操作ログの画面と実行環境（2026-10-28、オーナー依頼）
- **明細は時刻だけ**（日付は見出しでまとめているため。`formatJstTime`）。時刻の列は横スクロールしても固定
  （`sticky left-0` ＋ `bg-inherit`。`lib/table.ts` 参照）。
- **氏名の右に実行環境**（`activity_logs.source`。マイグレーション `20261028150000_activity_log_source.sql`）:
  `アプリ`（ホーム画面アプリ）/ `ブラウザ` / `GitHub` / `Supabase` / `Cloudflare` / `Claude`。不明はブランク。
  - 画面からの操作: サーバー側の Supabase クライアント（`lib/supabase/server.ts`）が、ホーム画面アプリの目印
    Cookie `oom_pwa`（`pwa/DeviceHint.tsx` が付け外し）を見てヘッダー `x-oom-source: app|browser` を付け、
    `log_activity` が `request.headers` から読む。ブラウザから直接 `log_activity` を呼ぶ画面（ログイン・パスワード設定）は
    `p_source` で渡す。`log_activity` は3引数（`p_action, p_detail, p_source`）に作り直した（2引数版を残すと呼び出しが曖昧になる）。
  - **Cookie `oom_pwa` とヘッダー `x-oom-source` は経費管理も使っている**（同じ名前・パス `/` で両方のアプリに共通。
    経費管理の `pwa/DeviceHint.tsx` が付け外しし、`lib/supabase/server.ts`・`client.ts` がヘッダーを付ける）。
    名前・値・付け外しの条件を変えるときは経費管理も合わせて直すこと。
  - 自動処理: 記録が無いものは画面側で実行者の名前から補う（「システム(自動)」= Supabase、「自動バックアップ」= GitHub）。
  - Claude が DB で直接ログを書くときは `source = 'Claude'`。
  - 過去分は、詳細の「PWA / ブラウザ」の記載・「DBで直接」・実行者から分かるものだけ埋めた（521件。他はブランク）。
- **詳細**: PC では長い詳細を切り詰め（`md:max-w-[36rem] truncate`。表のセルは max-width が効かないので中の div で）、
  タップで全文（折り返し）。スマホは従来どおり横スクロール。
- **フリーワード検索**（2026-10-31、オーナー依頼）: カテゴリ・アカウントの右の入力欄。ログは全件ブラウザに
  読み込み済みなので、ブラウザ内で絞る（サーバーの CPU を使わない）。対象は日付・時刻・カテゴリ・操作者・実行環境・詳細。
  空白区切りで AND、全角/半角・大文字/小文字は区別しない（NFKC で正規化）。カテゴリ・アカウントの絞り込みと併用できる。
  **経費管理の操作ログ（`admin/history/logs-view.tsx`）と同じ形**にそろえた（入力欄の見た目、絞り込み中＝カテゴリ・
  アカウント・フリーワードのどれかを使っている間は、既定で閉じる古い日（8日以前）もすべて開く）。

### 6.3 ログイン時の端末情報記録（2026-07-27追加）

操作ログの「ログイン」に、**起動方法 / デバイス / OS / ブラウザ**を併記する
（例: `staff@example.com / PWA / iPhone / iOS 18.5 / Safari 18`）。
問い合わせ（「アプリが更新されない」「打刻できない」等）のときに利用環境を追えるようにするため。

- **PWA（ホーム画面アプリ）かブラウザかは User-Agent では判別できない。**
  display-mode は表示中のウィンドウの状態でリクエストヘッダーには乗らず、`Sec-CH-UA-*` にも
  標準ヘッダーが無い。したがって**サーバー側では判定不可**で、ログイン画面のクライアント側で
  `navigator.standalone`（iOS Safari）と `(display-mode: standalone|minimal-ui|fullscreen)` を見て判定する。
- デバイス・OS・ブラウザは `navigator.userAgent` から推定（`lib/client-info.ts` の `parseUserAgent()`。純粋関数）。
  **判定順が重要**: Edge は UA に "Chrome" を、Chrome は "Safari" を含むため **Edge → Chrome → Safari** の順に見る。
  iOS 上の Chrome/Firefox/Edge は CriOS/FxiOS/EdgiOS を名乗る（中身は WebKit）。
- **iPadOS 13以降は既定で `Macintosh` を名乗る**ため UA だけでは Mac と区別できない。
  `navigator.maxTouchPoints > 1` の Mac を iPad とみなす（`clock/ui.tsx` の PWA 判定と同じ手法）。
- ログイン処理はクライアントから `log_activity` RPC を直接呼ぶ作りのため、記録は
  `login/page.tsx` の `handleSubmit` 内で組み立てる。**記録の失敗はログインを妨げない**（try/catch で無視）。
- 実装: `lib/client-info.ts`（`parseUserAgent`/`describeClient`/`formatClientInfo`）、`login/page.tsx`。
  テストは `lib/client-info.test.ts`（主要UAの判定・9件）。


## 7. QR打刻（実装済み・運用テスト中）

> ステータス: **実装済み**（本番反映・運用テスト中）。目的は「従業員の入力の手間・誤入力の低減」。
> 偽装対策は厳密に求めず、「見られている」という抑止感を与えられれば十分。運用前のため
> **環境トラブルに融通が効く（打刻に失敗しても後から手修正できる）ゆるめの設計**を優先している。
> 主な実装ファイル: `src/app/clock/{page,ui,actions}.ts(x)`（打刻）、`src/app/admin/settings/clock.tsx`
> （地図ピン留め・半径・圏外時の扱い・丸め・QR生成/印刷）、`src/app/admin/settings/actions.ts`
> の `updateClockSettings`、DB: `clock_events` / 関数 `get_clock_settings()` / `app_settings` の clock_* キー。

### 7.1 概要・フロー
- 職場に **出勤用QR** と **退勤用QR** を掲示（印刷）。各QRは固定URLを埋め込む。
  - 出勤: `https://<host>/clock?type=in`
  - 退勤: `https://<host>/clock?type=out`
- 従業員はスマホ標準カメラでQRを読む → URLがPWA/ブラウザで開く（未ログインならログイン後に戻す）。
- `/clock` は確認画面（氏名・出勤/退勤・**サーバー時刻**・位置取得の可否）を表示し、**OKで確定**。
- 確定時、**サーバー側の現在時刻（JST）**で `work_entries` に打刻する（クライアント時刻は信頼しない）。
- QR画像は設定画面で生成・印刷できるようにする（アプリ内でQR生成、外部サービス不要）。

### 7.2 打刻ルール（出勤/退勤・日付境界・休憩）
- **時刻はその時点をそのまま打刻**する（丸めなし。丸めが必要なら後日ポリシー追加）。
- **出勤QR（type=in）**: 当日の勤務レコードを作成し `start_time` をセット。
  **同日に既に出勤済み（start あり）の場合、2回目以降はエラー**（誤操作防止。修正は勤務表から）。
- **退勤QR（type=out）**: **直近の「未退勤」レコード**（start あり・end なし。目安として直近18時間以内）に
  `end_time` をセットする。これにより **20:00〜翌5:00 のような日跨ぎ**でも出勤側レコード（前日日付）に
  正しく紐づく。未退勤レコードが無い場合はエラー表示（手入力を案内）。
  - **退勤QRは繰り返し可**：既に退勤済みでも押した時刻で `end_time` を上書きし、勤務時間・休憩を**再計算**する
    （早/遅退勤の訂正に対応）。
  - 勤務時間の計算は既存の `workMinutes`（end≤start は翌日として+24h）をそのまま利用。
- **休憩の自動入力**: 退勤時、`end_time - start_time`（日跨ぎ補正込み）の**総時間が6時間以上なら
  `break_minutes = 60`**、未満なら 0 を自動セット（退勤のたび再計算）。**あとから勤務表で修正可能**。
- **時刻の丸め**: 設定 `clock_round_min`（分）で丸める。**出勤=切り上げ / 退勤=切り捨て**
  （例: 30分なら 8:45→9:00、18:50→18:30）。0または1で丸めなし。打刻確認画面に「HH:MM 出勤/退勤 とみなします。」
  として丸め後のみなし時刻を表示する。
  - 🔴 **出勤の切り上げは24:00をまたぐことがある**（例: 23:50・丸め30分 → 24:00 = 翌日0:00）。
    `roundTime()`（`clock/actions.ts`）はこの場合 `dayOffset=1` を返し、**実日付**を1日進める
    （2026-08-01に発見・修正。以前は当日23:59にクランプしており誤りだった。
    **2026-08-02に本番実データで動作確認済み**: 23:53:24の出勤打刻が翌日0:00として記録された）。
    そのうえで `businessDateOf()` で業務日付に変換して保存するため、**23:50打刻→丸めて翌0:00→
    業務日付は打刻当日に戻る**（0:00は5時より前のため）。§「業務日付」参照。
    **同じロジックが確認画面用に `clock/ui.tsx` にも重複しており、直すときは両方直すこと**
    （`"use server"`ファイルは非asyncをexportできないため共有関数化していない）。
- **予定どおりの時刻で出勤**（2026-12-18 オーナー依頼。たまたま早く着いた人が丸めで予定より早く記録されないように）:
  出勤の確認画面に「今日のシフト予定は 10:00〜18:00 です」を出す（予定が無い日は出さない）。
  **予定の60〜30分前**（両端を含む・秒は切り捨て）で、切り上げても予定より早くなるときは、OK ボタンの代わりに
  「予定より早い打刻です。（赤字）／どちらの時刻で記録しますか？／[9:30出勤] [10:00出勤]（同じ色で左右）」を出す。
  予定の時刻はサーバーがシフト予定を読み直して決める（画面から時刻は受け取らない・`use_schedule` だけ）。
  サーバーは予定の65分前〜予定の時刻より前を受け付け、外れたら通常の丸めで記録する。
  判定は `src/lib/clock-schedule.ts`（テストあり）、シフトの読み込みは `src/app/clock/schedule.ts`。
  操作ログは「出勤 10:00(予定どおり・打刻 9:12)」。
- **退勤の紐付け対象**: ①当日以前で未退勤(end なし)の直近レコード → ②無ければ当日のレコードに上書き。
  **未来日の別レコードには書かない**（当初 max(work_date) を拾って別日を上書きする不具合があり修正済み）。

### 7.2.1 退勤時刻ブランクの許容（重要な仕様変更）
- 出勤だけして**退勤QRを押し忘れる**ケースを許容する。**`work_entries.end_time` を NULL 許容に変更**が必要
  （現状は NOT NULL のため、この変更なしでは出勤のみの打刻を保存できない）。
- 退勤ブランクのレコードは:
  - **入力画面（勤務表の入力欄）・カレンダー・勤務一覧の退勤フィールドを黄色などで警告表示**（未退勤を可視化）。
  - 勤務時間・給与は退勤が無いと計算できないため、**締め処理では「計算できない従業員」として扱う**。
- 既存の勤務時間集計（`workMinutes`／`payroll`／ダッシュボード等）は **end_time が NULL の行を除外/未計算**として
  扱うよう改修が必要（NULLで落ちないようにする）。

### 7.2.2 締め時の未入力チェック
- 締め処理は既に「計算できない従業員がいると締められない」動作（`closePeriod` がエラー列挙）を持つ。
- 退勤ブランクのレコードがある従業員を**未入力として列挙し、エラーメッセージで表示**する
  （例:「退勤未入力の従業員がいます: 山田(7/3, 7/10) …。勤務表で退勤を入力してください」）。
  → 締めを止めることで未入力の取りこぼしを防ぐ。

### 7.3 位置情報（記録＋任意チェック）
- OK時にブラウザ **Geolocation API**（HTTPS必須＝充足）で緯度経度・精度を取得して記録する。
  許可されない場合は座標なしで打刻（＝**未許可でも打刻はできる**。記録は「位置なし」）。
- 設定画面（管理者）で以下を指定:
  - **基準位置**：**地図から座標をピン留め**して保存する（外部ジオコーディングAPIには依存しない）。
    - 地図は**完全無料・オープンな構成**：地図ライブラリ **Leaflet**（OSS）＋ **OpenStreetMap のタイル**（無料）。
      有料APIキー不要。実行環境（Cloudflare）側の外部通信も不要（タイルは利用者ブラウザが直接取得）。
    - 補助として「**現在地を取得してピンを置く**」ボタン（Geolocation）も用意。表示用に住所ラベルは不要（座標のみ保存）。
    - 保存時に **緯度経度を `app_settings` に確定**（住所→座標の変換は行わない）。
  - **許容半径（m）**
  - **圏外時の扱い**: `打刻拒否` / `警告のみ`（＝打刻は通すが要確認フラグを付ける）の二択
- 判定は基準座標からの距離が許容半径超なら「圏外」。`警告のみ`なら記録して管理者ログ/一覧で確認、
  `打刻拒否`なら確定させない（従業員には手入力を案内）。位置未許可は「圏外」とは別扱い（記録のみ）。
  - 圏外メッセージ/ログの**距離表示は 1000m 超で km 換算**（小数第1位、`約 #0.0 km`。1000m以下は `約123m`）。
    `src/app/clock/actions.ts` の `formatDistance()`。
  - **操作ログには圏内の打刻でも距離と GPS 精度を残す**（2026-10-07追加。例 `出勤 09:00 (距離約23m・精度±15m)`、
    圏外は `(圏外 距離約200m・精度±30m・警告のみで記録)`、打刻拒否は `… 距離約92m・精度±100m`）。精度は端末が報告する
    誤差の見込み半径（`coords.accuracy`）。普段の GPS 誤差を観察するため。`locationNote()`。位置なし・基準座標未設定なら付けない。
    値そのものは従来どおり `clock_events.distance_m` / `accuracy` にも保存されている。
  - **圏外で打刻拒否になった場合、確認画面のOKボタンをグレーアウトして再押下できなくする**（2026-07-19追加）。
    同じ場所からの再試行では結果が変わらないため。`ClockResult.blocked`（`true`のとき再試行不可）を
    `punchClock()` が返し、`ClockConfirm`（`src/app/clock/ui.tsx`）がボタンを`disabled`＋灰色表示にする。
  - **操作ログの分類**（2026-07-19追加・その後ランク制に整理): 「警告のみ」ポリシーで圏外のまま打刻が通った
    場合は「打刻」（ランク=ルーチン）ではなく**「圏外打刻」**、`打刻拒否`ポリシーで打刻を拒否した場合は
    **「打刻拒否」**で記録する。どちらもログのランク制（「6.2 操作ログのランク制」参照）で**ランク3=警告
    （オレンジ）**に分類される。当初は打刻拒否を「エラー」（ランク4）で記録していたが、運用上想定内の状況
    （管理者の復旧対応を要しない）であるため警告ランクに訂正した。
- 割り切り: 屋内GPS誤差・位置偽装は防ぎきれない。**サーバー時刻で時刻改ざんは防止**でき、位置は主に抑止目的。

### 7.4 想定するDB追加（実装時）
- `clock_events`（打刻の監査ログ・追記専用）: `employee_id`, `type`(in/out), `event_at`(timestamptz),
  `work_entry_id`(紐付け先), `latitude`, `longitude`, `accuracy`, `distance_m`, `out_of_range`(bool),
  `location_denied`(bool), `user_agent`。→ ここから `work_entries` に反映。
- `work_entries` の **`end_time` を NULL 許容に変更**（退勤ブランクの許容。7.2.1）。打刻由来の補助列（任意）:
  `clock_in_at` / `clock_out_at`（打刻時刻の原本保持）等。
- `app_settings` に位置ポリシー: `clock_base_lat` / `clock_base_lng`（地図ピン留めで確定）/
  `clock_radius_m` / `clock_out_of_range`(reject|warn) / `clock_round_min`(丸め分) を追加。住所文字列は保持しない（座標のみ）。
- **⚠️ `app_settings` は管理者のみ SELECT 可**のRLS。打刻は従業員セッションで実行され直接読めないため、
  **`get_clock_settings()`（SECURITY DEFINER・clock_* のみ返す・authenticated に実行付与）**経由で取得する。
  `/clock` の位置有無判定・丸め・位置判定はすべてこの関数の値を使う（直接 `app_settings` を読むと空になる）。

### 7.5 画面・その他
- `/clock`（確認・OK。type と位置取得を扱うクライアント＋確定はサーバーアクション）。
- 設定画面: QR生成・印刷、基準住所/半径/圏外時の扱い。
- （任意）管理者向けに「圏外・位置未許可の打刻」一覧、または操作ログ（`activity_logs`）へ打刻・圏外を記録。
- 融通のための原則: **打刻はあくまで補助入力**で、勤務表からの手修正を常に許す（打刻失敗＝勤怠不能にしない）。
- **圏外打刻エラー時の管理者連絡（2026-07-22）**: 圏外等で打刻不可(`result.blocked`)の確認画面に
  「✉️ 管理者にメール」ボタンを表示。従業員メニューの「管理者へ✉️」と同一の`mailto:`（宛先=`gmail_user`、
  件名「給与管理システムについて」(2026-10-30 に「給与管理システムより」から変更)、本文=会社名 管理者様/氏名）。`clock/page.tsx`が`get_contact_settings`で
  会社名・送信元メールを取得し`ClockConfirm`へ渡す。
- **印刷/PDFポスターの表記（2026-07-21）**: QRコード下の説明文は「①出勤/退勤時にそれぞれのQRを読み取る
  ②位置情報の確認が出たら必ず『許可』をタップ ③この職場以外からは記録できない」の3点。出勤/退勤QRは
  印刷・PDFとも**画像55mm・QR間の間隔28mm**（`clock.tsx`の`handlePrint`インラインCSSと`globals.css`の
  `.qr-print-code`系を同値で同期）。QRを小さく間隔を広くしたのは、カメラで**片方だけを読み取りやすくする**ため。
  ページ高さ制約（印刷`min-height:230mm`／PDF`height:297mm`。空白2ページ目対策は
  `.claude/skills/print-and-pdf-download/`参照）は縮小により余裕が増える方向のため影響なし。
- **打刻完了画面のPWA誘導（2026-07-21）**: iOSのSafariには「リンクタップやQR読み取りを自動でホーム画面PWAへ
  渡す仕組みが無い」ため、Safariで開いた打刻完了画面から`/timesheet`へ遷移してもSafariのまま（PWAで開けない）。
  そこで`navigator.standalone`/`matchMedia("(display-mode: standalone)")`でスタンドアロン判定し、
  **スタンドアロン時のみ「勤務表を開く」リンクを表示**、Safari等ではリンクの代わりに「アプリをホーム画面に
  登録している場合は、そこから勤務表やシフト表を見ることができます。」の案内文を表示する（`clock/ui.tsx`）。
  打刻自体はPWA未登録でも常に可能（この判定は表示の出し分けのみ）。
- **アプリ内のQR読み取り（2026-10-13）**: 上記の制約のため、従業員のスマホ用ヘッダー中央のカメラボタンから
  アプリ内でQRを読み取れるようにした（`(employee)/QrScanButton.tsx`、判定は`src/lib/clock-qr.ts`）。自サイトの
  `/clock?type=in|out`だけを受け付け、`from`に現在のパスを付けて打刻画面へ進む（PWA内で完結）。あわせてスマホの
  「その他」の「出退勤の記録」は外した（下の「QRコード無しの打刻」で出し入れできる）。
  - 管理画面のスマホ用ヘッダーにも同じボタン（`admin/layout.tsx`）。ヘッダーは左=ロゴ・中央=カメラ・右=名前の3列
    （`grid-cols-[1fr_auto_1fr]`）。題名は「給与」（2026-10-13 に「給与管理」から短縮）。
  - 読み取り画面は `createPortal` で body 直下に出す（ヘッダーの中に描くと下部タブナビが上に重なり「キャンセル」が隠れた）。
  - チラつき対策: 読み取れたら画面を閉じずに打刻画面と同じ灰色＋スピナー（`RootLoading.tsx` の `ClockOpening`）を出す。
    root の `loading.tsx` も `/clock` へ進むときは起動ロゴではなく同じ表示にする（元の画面→ロゴ→打刻画面と切り替わっていた）。
  - ⚠️ iOS のホーム画面アプリはカメラの許可をほとんど覚えない（少し間を置くと再度「カメラへのアクセスを求めています」）。
    「設定 → アプリ → Safari → カメラ → 許可」で抑えられるかを試験中。効かない場合の代案は標準カメラでの撮影
    （`<input type="file" capture="environment">`＋写真から jsQR で読み取り。許可の確認が出ない）。
- **打刻後は勤務表へ（2026-10-13）**: アプリから開いた打刻（`from` 付き＝アプリ内QR読み取り・メニュー）は、打刻できたら
  1.2秒後に `/timesheet` へ自動で移る（`router.replace`。`punchClock` が `/timesheet` を revalidate 済み）。注意書き（warn）が
  あるときは自動では移らず「勤務表を開く」を押してもらう。完了画面の「戻る」は廃止。打刻前の「戻る」は紺の枠・太字。
- **QRコード無しの打刻（2026-10-13）**: 管理者「営業と勤務」の「QRコード無しの打刻」（app_settings `clock_menu_enabled`）を
  ONにしたときだけ、従業員の「その他」に「出退勤の記録」、サイドバーに「出退勤」を出す（既定OFF）。位置情報のチェックは
  打刻時に行うが、QRをかざさないので店舗の外でも打刻できる点に注意（画面の説明文にも記載）。

### 7.7 打刻時の交通費入力（2026-07-19追加）
- QRの出勤・退勤どちらの確認画面でも交通費（手段・区間From/To・往復/片道・金額）を入力できる（開閉式）。
- **最も最近の交通費入力（`work_entries` で `transport_cost>0` かつ区間ありの直近1件）をデフォルト表示**する
  （`clock/page.tsx` が取得し `ClockConfirm` に `transportDefault` で渡す）。
- 保存条件: 手段・区間From・区間To・金額(>0) が**すべて揃った時のみ** `work_entries` に反映
  （`clock/actions.ts` の `transportFields()`）。揃っていなければ交通費は書き込まない（退勤時は既存を消さない）。

### 7.8 「毎回ログインを求められる」「打刻画面が出ない」問い合わせへの案内（AccessHelp・2026-08-31追記）
- ログイン画面（QR経由=`?redirect=/clock…`のとき）と打刻確認画面の下部に、共通コンポーネント
  `src/components/AccessHelp.tsx` が案内文を表示する。**プライベートブラウズ／Cookieブロック**を疑わせる文言と、
  `navigator.cookieEnabled===false` を検知したときの赤字警告を出す（プライベートブラウズ自体はJSから確実に
  判定できないため文言での注意喚起にとどめる）。
- 🔴 **実際の問い合わせ事例で判明した、もう一つの原因（新規利用開始者への注意事項）**: 職場のQRを
  **純正「カメラ」アプリ以外**（LINEやその他アプリに内蔵されたQRスキャナー等）で読み取ると、
  多くの場合そのアプリ内の「アプリ内ブラウザ」（iOSの`SFSafariViewController`。Safari本体ではなくWebKitを
  埋め込んだ別画面）でページが開く。これはSafari本体と見た目が似ているため気づかれにくいが、
  **画面下部に「外部ブラウザで開く」アイコン（四角＋矢印/コンパスのようなアイコン。共有・更新アイコンと並ぶ）が
  あるのが見分け方**（Safari本体にはこのボタンは存在しない）。アプリ内ブラウザはアプリによってセッション/Cookieの
  扱いが異なり、毎回ログインを要求される・打刻画面までたどり着けない、といった症状の原因になり得る
  （2026-08-30に実際の従業員からの問い合わせで確認。送られてきたスクリーンショットのフッタに
  この「外部ブラウザで開く」アイコンが写っていたことから特定）。
  - **新規利用開始者への案内ポイント**: 職場QRは必ず**純正「カメラ」アプリ**で読み取ること。もし他アプリ経由で
    アプリ内ブラウザとして開いてしまった場合は、その「外部ブラウザで開く」アイコンをタップして実際のSafariで
    開き直してから使う（そのうえで上記のプライベートブラウズ／Cookie設定も確認）。
  - この判定はUser-Agentのみでは行っていない（`AccessHelp.tsx`は`navigator.cookieEnabled`のみ検知）。
    アプリ内ブラウザかどうかの自動検知・専用の案内文は**未実装**（現状は人力サポート時の判断材料として
    この設計書に記録するのみ）。将来UIに組み込む場合はこの節を起点に検討すること。

### 7.6 決定事項・未決事項
- **決定**: 基準位置は**地図ピン留めで座標保存**（外部ジオコーディングAPI不使用）。地図は
  **Leaflet＋OpenStreetMapタイル（完全無料・キー不要）**。
- **未決**: 未退勤のまま日付が変わった場合の扱い（自動締め切りの要否／退勤ブランクのまま許容で十分か）。
- **要確認（実装時）**: OSMタイルはブラウザが直接取得するため、アプリの CSP／PWA(サービスワーカー)設定で
  `tile.openstreetmap.org` への接続・画像読み込みを許可する必要がある（Leaflet はバンドルして自ホストから配信）。
- QRの固定URLゆえ「その場にいなくても開ける」点は許容（位置チェックで抑止）。

---

## 8. 勤務予定・シフト管理（2026-07-19追加）

従業員の勤務予定を登録してシフト調整を明示化し、締め時の予実（予定と実績）の食い違いチェックを容易にする機能。

### 8.1 シフト枠（内部キー A/B/C、既定表示名は早番/遅番/深夜）
- 1日3枠の交代制。DB上の枠キーは固定で `A`/`B`/`C`、既定の表示名・時刻は **早番 8:00-17:00 / 遅番 15:00-0:00 / 深夜 0:00-9:00**。
- 枠のラベル・時刻は `work_time_settings`（適用開始日×キー `shift_slot_{a,b,c}_{label,start,end}`）に保存し、
  **管理画面「営業と勤務時間」（`/admin/calendar/patterns`）で営業時間・休憩時間と一緒に適用開始日ごとに編集**する（2026-09-24。
  それまでは app_settings の単一値を設定画面「シフト枠」で編集していた）。勤務日ごとに `lib/work-time.ts` の `slotsResolver()` で引く。
- **夜中0時は「0時」に統一**（"24:00"表記は廃止）。`normalizeSlotTime()`（`src/lib/shifts.ts`）が
  "24:00"→"0:00" に変換し、表示（`parseSlots`/`buildShiftMap`/`slotHourRangeLabel`/`customTimeParen`）も
  保存（`updateShiftSlots`/`assignShift`）も0時基準に統一。既存DB値・既定シード値も 0:00 に更新済み
  （マイグレーション `20260724_normalize_midnight_zero.sql`）。`<input type=time>` や比較用には
  `toInputTime()`/`norm_hhmm()` で "00:00" 等に正規化する。※これらは元々 `% 24` で 24:00 と 0:00 を
  同一視するため、0時統一は表示のみで予実突き合わせ・給与計算の結果を変えない。

### 8.2 シフト予定表（ホーム画面）
- 管理者ホーム(`/admin`)を**シフト表に置換**。従業員も `(employee)/shifts`(`/shifts`・下部ナビに「シフト」タブ追加)で閲覧可能。
  ※2026-07-27に「確定/調整中」モードを追加し、**調整中の月は従業員も自分の希望を入力できる**ようになった(§13)。
- **月の区切りを「1日始まり(暦月)」か「26日始まり(給与期間)」で切替可能**（設定画面「シフト予定表」の
  チェックボックス`shift_month_start`。既定=オフ=26日始まり）。**勤務表(給与計算)は常に26日始まりのまま**で、
  この設定はシフト予定表のカレンダー範囲にのみ影響する。期間は `lib/period.ts` の `shiftPeriodFor(p, monthStart)`
  が `monthPeriodOf`（暦月）か `periodOf`（給与期間）を選ぶ。期間キーはどちらも "YYYY-MM" なので
  前後移動(`adjacentPeriodKey`)は共通。フラグは `loadShiftData` が `get_shift_settings`（従業員も読める
  SECURITY DEFINER・`shift_month_start` を返却対象に追加）から読み、期間を決めてから割当を取得する。
- 給与期間カレンダーの各日に、枠（早番/遅番/深夜）ごとの担当者を**ニックネーム**の色付きチップで表示
  （全員が全員のシフトを閲覧可。**調整中の月も表示は全員分**＝§13）。
- カレンダーのセルは**縦位置で枠を表現**（上段=早番/中段=遅番/下段=深夜）し、
  各人を**横幅いっぱいの色帯＋ニックネーム**で表示（実運用の紙カレンダーに合わせたレイアウト）。
- 予定入力は**管理者のみ**（日をタップ→従業員ごとに枠を選択/解除）。今後の運用で入力者を変える可能性あり。
- カレンダー上部は、編集可能な画面(管理者)のみ「日をタップしてシフトを指定してください」を表示。
  **カレンダーの直下**に、枠の時刻一覧（早番 8〜17時、遅番 15〜0時、深夜 0〜9時。**時(HH)のみの短縮表記**=
  `slotHourRangeLabel()`）と、続けて「太字＝実績入力済み。赤太字＝予定と実績が相違」を表示（枠なしテキスト。
  従業員・管理者どちらの画面にも共通表示）。以前はシフト編集パネル内にのみ表示していたが、従業員も枠時刻を
  確認できるようカレンダー直下（両画面共通）に移した。ホーム画面上部の期間ステータスバッジ（受付中/締め済み等）は
  2026-07-19にシフト予定表へ置換した際に廃止済み。
- **本日のセル強調（2026-08-09、勤務表カレンダーの書式に統一）**: 選択されていない本日のセルは
  `bg-gray-200`＋`ring-2 ring-gray-400`（従来は`bg-gray-100`のみで枠が無く目立たなかった）。
  選択時は従来どおり`ring-2 ring-blue-500`が優先される。`(employee)/timesheet/ui.tsx`の
  `TimesheetCalendar`と同じ配色パターン。
- カレンダーのセルは日付を**中央寄せ・大きめのフォント**で表示し、曜日見出しも大きめのフォントにしている
  （旧: ダッシュボードのカレンダーは日付右寄せ・小さいフォントだったが、勤務表カレンダーのスタイルに合わせた）。
  **セルの余白は最小限**（margin無し・padding無し、区切りは細い border のみ）にして、ニックネーム＋変則時刻
  短縮表記（例「けーやん20〜」）が5文字程度まで収まるようにしている。隣接セルとほぼ接するレイアウトを許容。
- **ニックネームのフォント表示区分**（`nicknameStyle()`）: 実績未入力(missing)は通常フォント、
  実績が予定と合致(match)は**黒字の太字**、実績と不一致(timediff/unplanned)は**赤字の太字**。
- **本日限定のフォント表示（`todayNicknameStyle()`・2026-08-09追加）**: 上記の`nicknameStyle()`は
  「実績が確定した後」の予実比較のため、出勤前・出勤中（退勤前）は常に"missing"＝通常フォントになり、
  遅刻や無断欠勤が視覚的に何も表現されない問題があった（オーナー指摘）。**本日の日付のみ**、
  以下のルールを`nicknameStyle()`より優先して適用する（出退勤とも打刻済みなら`nicknameStyle()`に
  フォールバック＝rule 4）:
  - 出勤予定時刻を過ぎても出勤が未打刻（かつ退勤予定時刻はまだ過ぎていない）→
    **赤字の太字**（`mismatch`と同じ見た目）
  - 出勤済み・退勤予定時刻+30分以内で退勤が未打刻 → **黒字の太字**（`match`と同じ見た目）
  - 退勤予定時刻を30分以上過ぎても退勤が未打刻 → **赤字の細字**（新設の`"overdue"`区分。
    太字にしないことで「相違が確定した赤太字」と区別する）
  - 出勤予定・退勤予定とも過ぎてなお出勤の打刻すら無い → **通常フォント**（既に終わった過去の
    欠勤として扱い、いつまでも赤字表示され続けないようにする。2026-08-09に境界条件を追加）
  - `get_shift_status()`のRPCを拡張し、予実カテゴリ(status)に加えて予定/実績の生時刻
    （`planned_start`/`planned_end`/`actual_start`/`actual_end`）も返すようにした
    （`supabase/migrations/20260809000000_shift_status_raw_times.sql`）。
  - 予定時刻→実時刻の変換は未打刻通知`collect_punch_alerts()`と同じ「開始が0〜5時台なら翌日扱い」
    ルールを`scheduleWindow()`（`src/lib/shifts.ts`）としてTS側に複製した（深夜番の日またぎに対応）。
  - 「現在時刻」はクライアント側（`ShiftSchedule.tsx`）で1分ごとに更新する`state`として持つ。
    初回描画時はSSRとの`hydration`不一致を避けるため`null`とし、本日も通常ルールにフォールバックする
    （マウント後に確定して切り替わる）。
  - 🔴 **「本日」の対象日は当日だけでなく前日の業務日付も含める（2026-08-15にオーナー報告で発覚・
    修正）**: `work_entries`は打刻時に`businessDateOf()`で「業務日付」を決めており、
    0〜5時台に始まる深夜番の勤務は**打刻した日ではなく前日の日付**で記録される（打刻ロジックと
    同じ規則。`src/app/clock/actions.ts`参照）。`shift_assignments`側もこの規則で作成されるため、
    たとえば深夜番(0:00〜9:00)で「8/14」に割り当てられた勤務は、実際の壁時計では8/15の0:00に
    開始する。従来は`date === today`のみを対象にしていたため、日をまたいで進行中の深夜勤務が
    （本日＝8/15のセルではなく前日＝8/14のセルに載っているため）対象外になり、通常の
    `nicknameStyle(status)`（実績未完了＝`timediff`→赤太字）にフォールバックしてしまっていた
    （＝進行中で黒太字になるべきなのに赤太字になるバグ）。`styleFor()`で対象日を
    `today`と`previousDate(today)`の2日に広げて解決。あわせて`todayNicknameStyle()`の
    「出勤予定超過・未打刻→mismatch」判定に**退勤予定時刻を過ぎたら打ち切る上限**を追加し、
    前日側まで対象を広げたことで遠い過去の欠勤まで赤字表示され続けないようにした。
- 各割当に**変則勤務時間**（`shift_assignments.custom_start`/`custom_end`。例「20:00」）を任意で設定でき、
  入力時は枠の既定時刻を上書きして予実判定（`get_shift_status`）に使う。カレンダーのチップには
  変則時刻の**時(HH)のみ**を短縮表示（`shiftNoteLabel()`。例「20〜」「〜7」「20〜7」）。
  編集パネルの変則勤務時間（見出しは「変則勤務」）は**ネイティブのダイアル選択(`<input type="time">`)**で入力する
  （`toInputTime()`で"HH:MM"に正規化して表示、空=枠既定を使う。iOS対策で固定幅`w-24`+`shrink-0`・行は折返し）。
  **入力欄は常に空から始める**（2026-08-01変更）。行は
  「変則勤務 [出勤] 〜 [退勤] [✕]」で**iPhoneで1行に収める**。
  - 🔴 **枠の既定時刻を `value` に入れてはいけない。** 入力欄が常に値を持つことになり、
    **クリアしても既定時刻が即座に再表示されて空に戻せなくなる**
    （iOSの時刻ピッカーの「リセット」が効かない、という形で表面化。2026-08-01修正）。
  - かといって既定時刻を**入力欄の外に出すと横幅を食って行が折り返し、見た目が崩れる**
    （一度そう実装して差し戻した）。そこで `TimeWithDefault` コンポーネントで、
    **`value` は空のまま・既定時刻は `pointer-events-none` のオーバーレイで上に重ねる**。
    タップは下の `input` に素通りするのでダイアルは従来どおり開き、値が入れば消える。
    ※ `<input type="time">` に `placeholder` は効かないため、この方式にしている。
  - **クリアは ✕ ボタン（必ず設置）。** iOSのピッカーの「リセット」は端末により効かないため、
    ネイティブの機能に頼らない。未入力時もレイアウトが動かないよう領域は確保して
    `disabled` で薄く出す。`onMouseDown` の既定動作を止めているのは、クリックで入力欄が blur して
    `onBlur` の保存が先に走り**二重保存**になるのを防ぐため。
  - **変則が入っている欄はグレー地＋白文字**（`bg-gray-500` + `text-white`）にして、
    既定のままの欄（白地＋グレー文字）と一目で区別できるようにする。
    入力に気付かず変則のまま放置する事故を防ぐため（2026-08-01追加）。
  - **`step={1800}`（30分刻み）**を指定している。
    🔴 **ただし iOS Safari は `<input type="time">` の `step` を無視する**（2026-08-01に実機で確認。
    ダイアルの「分」は1分刻みのまま）。PC/Androidでは効くので指定自体は残しているが、
    **「iOSでも刻みを制限できる」と考えないこと。** 勤務表の実績入力の `step={900}` も同様に
    iOSでは効いていない。分を確実に制限したいなら「時」「分」を別々の `<select>` にする必要がある
    （休憩時間の入力で採用している方式。ただしネイティブの時刻ダイアルの使いやすさは失われる）。
  - **未入力の欄を開いたときは `onFocus` で `00:00` を入れる**。指定しないとブラウザが
    **現在時刻**を初期表示するため、「開いただけで中途半端な時刻が入る」事故が起きていた
    （実際に `23:06` という誤データが1件発生。2026-08-01修正）。深夜勤務の `0:00` は
    そのまま確定でき、誤って開いた場合は隣の ✕ で消せる（✕は blur を止めるので保存されない）。
  - 🔴 **`EditRow` の `key` には日付を含めること**（`` `${m.id}|${date}` ``）。`m.id` だけだと
    日付を切り替えても React が同じインスタンスを再利用し `useState` の初期値が再評価されないため、
    **前の日に入力した変則時間が次の日に引き継がれてしまう**（2026-08-01修正）。
  途中交代（分割シフト）は同じ枠に2人割り当て、各自の変則時刻で表現する（例「〜11」「11〜」）。
  - **従業員画面のシフト編集では自分の行を常に先頭に出す**（2026-10-07追加。2番目以降は従来の並び）。
    `ShiftSchedule` の `selfFirst`（従業員の `/shifts` だけが渡す。管理者画面は従来どおり）。
- **日別パネル（カレンダー下・選択日の詳細）の表示**: 編集不可（閲覧のみ）の場合、枠ラベル・ニックネーム・
  変則勤務時間を3列（`grid-cols-[3.5rem_auto_1fr]`）でタブ状に揃えて1人1行で表示する
  （例「早番　ナオキ　（〜11:00）」「遅番　ゴマ　（11:00〜）」）。フォントサイズはカレンダーの日付と同じ
  サイズ（`text-base sm:text-lg`）。変則勤務時間はここでは**分まで含めた表記**をそのまま括弧書きし
  （`customTimeParen()`。カレンダーチップの時のみ短縮表記=`shiftNoteLabel()`とは別関数）、未設定なら括弧ごと非表示。

### 8.3 従業員の識別色
- 従業員マスタの編集パネルで、`employees.color` に**明度が高く彩度の低いパレット10色**（`SHIFT_COLORS`）から色を割当（重複可・任意）。
- シフト表でニックネーム背景色に適用。一覧では氏名の左に色ドットを表示。

### 8.4 勤務表の予実表示・入力デフォルト
- 勤務表(`TimesheetCalendar`)の下部一覧を**予実一覧**に変更。1日ごとに**上段=シフト予定(青)・下段=勤務実績(緑)**を
  色分け＋日ごとの横線で表示。予定と実績で時刻が相違する箇所は実績側を赤太字にする。**予定が無いのに実績がある
  (予定外勤務)日も、出勤・退勤とも赤太字**にする（`unplanned`判定）。**予定と実績が合致する時刻は黒太字**
  （`startMatch`/`endMatch`）。**カレンダー本体のセルに表示する実績時刻も同じ判定（相違=赤太字／合致=黒太字）**に
  し、一覧と色を一致させる（2026-07-22。選択中セル＝青背景は合致でも黒太字にせず可読性優先）。
- **予定行・実績行とも時刻は `HH:MM`（2桁）表記に統一**。予定行は `shift.startInput`/`endInput`
  （`toInputTime()`で正規化した "08:00"/"00:00" 形式）を表示し、下段の実績（`start_time`/`end_time`）と
  桁を揃える（2026-07-24。以前は予定行のみ生の `shift.start`（"8:00"/"0:00"）を表示していた）。
- 予実一覧のヘッダーは「予実一覧」の見出し行と、その下の2行の凡例に分離（幅の狭いスマホでも折り返さないよう
  見出しは単独の行にする。2026-07-23改訂）。凡例1行目「上段:予定、下段:実績、予実不一致は**赤字**」
  （"赤字"のみ赤太字＝色見本兼用）、2行目「（）内は深夜、&lt;&gt;内は残業、¥〜は交通費」（残業表記は2026-07-24追加）。
- 各行から「予定」「実績」の見出しラベルと、予定行の枠バッジ（早番/遅番/深夜）表示を廃止した
  （背景色=青/緑と、凡例の「上段/下段」表記だけで区別する。2026-07-23。バッジを取り除いたことで
  予定・実績どちらの行も先頭から直接時刻が始まるため、タブ位置は自然に揃う＝以前のグリッド列合わせは不要になった）。
- 実績行の勤務時間表示は**丸括弧を外し**、その右にさらに丸括弧書きで**深夜勤務時間**、続けて山括弧書きで
  **残業時間**を追記する（例「09:00〜19:00　9:00（0:00）&lt;1:00&gt;」。"深夜"/"残業"の文字は上記凡例で
  説明済みのため行内では省略する。深夜0分/残業0分の日はそれぞれの括弧部分を表示しない。2026-07-23に深夜、
  2026-07-24に残業を追加。`lib/period.ts`の`nightMinutes()`/`overtimeMinutes()`を`WorkList`でも呼ぶ）。
  実績行全体（時刻・勤務時間・交通費）は`flex-nowrap`にして横並びを1行に保ち、収まりきらない場合のみ
  `overflow-x-auto`で横スクロールする。
- 勤務表で**実績を新規入力するとき、その日のシフト予定の時刻を出勤・退勤の初期値に表示**する（既存レコードがあればそれを優先）。
- シフト予定は `shift_assignments` から表示中従業員ぶんを取得し `buildShiftMap()` で `work_date -> ShiftInfo` に変換して渡す。

### 8.5 カレンダーの左右スワイプ月移動（2026-07-21追加）
- シフト表(`ShiftSchedule`)・勤務表(`TimesheetCalendar`)のカレンダーを**左右スワイプで前後の月に移動**できる
  （左=翌月／右=前月。既存の`periodHref`＝`?p=`クエリ遷移を再利用）。＜＞ボタンも従来通り併存
  （PC・アクセシビリティ用の代替経路）。共通フック`src/lib/useSwipeNav.ts`に集約。
- **追従スライドアニメーション**: ドラッグ中はカレンダーが指に1:1で追従（`transition:none`）、離した時に
  閾値（50px、かつ横移動>縦移動）を超えていればそのまま画面外へスライドアウト→遷移後に反対側から
  スライドインさせる。閾値未満・縦移動優勢（＝スクロール）なら元位置へスナップバック。ボタン押下時の
  「無反応→急に切替」という空振り感を、動きで待ち時間を埋めることで解消するのが狙い。
- **スライドアウトのクリップ**: 全幅translateで横スクロールバーが出ないよう、各カレンダーを`overflow-hidden`の
  外枠で包む。**スライドインの発火**は`router.push`後に`requestAnimationFrame`を2段重ねてから`translateX(0)`へ
  戻す（1段だと描画前にtransitionが走りポップすることがあるため）。
- **遷移中の白紙化**: `router.push`直後はまだ前月データがReactツリーに残っているため、フックは`blank`フラグを返す。
  ドラッグ開始で`blank=true`、第3引数`resetKey`(=`period.key`)が変化した＝新しい月のデータが到着した時点で
  `false`へ戻す。呼び出し側は`blank`中セルの中身（予実/シフト）を`undefined`扱いにして非表示にし、日付と枠だけを
  スライドさせる（前月の残像を防ぐ）。設計意図の詳細はスキル`.claude/skills/mobile-calendar-ui/`に集約。
- **横スワイプの引っかかり対策**: スワイプ要素に`touch-action: pan-y`（縦のみブラウザ・横は自前）を指定し、
  スクロール引き取り時に飛ぶ`touchcancel`でも元位置へ戻すハンドラを持たせる（ブラウザのネイティブ横スクロールと
  競合して途中で止まる事象への対処）。

### 8.5.1 リーダ権限・シフト変更の操作ログ（2026-09-30追加）
- **リーダ**（`employees.is_leader`）: ベースは従業員。従業員管理の編集パネル「権限」で**従業員⇔リーダ**を切り替える
  （管理者は対象外。操作ログ「権限変更」）。ヘッダーの名前の横に金色の星（称号）が出る。
  従業員管理の一覧では、名前の横に**盾に星のマーク**（`admin/employees/ui.tsx` の `LeaderEmblem`）を付け、一覧の右上
  （在職者/退職者の切り替えの右）に凡例「（マーク）リーダ」を出す（2026-10-28、オーナー依頼。以前は「リーダ」の文字バッジ）。
- リーダのシフト画面（`/shifts`）は管理者と同じく**全員の行を編集でき、確定月でも変更できる**。
  月の「調整中⇔確定」も切り替えられる（`setShiftMode`）。確定月の編集パネルには「変更すると本人に通知されます」と出る。
- 本人の「変更不可」ロックは**リーダも尊重**する（他人のロック日は変更不可・ロックの解除も不可。自分のロックは自分で切替可）。
- RLS: `shift_assignments_leader`（`is_leader()` かつ対象が在籍中の非管理者 `is_shift_member()`、他人のロック日は不可）、
  `shift_modes_leader_insert/_update`。
- **シフト予定の変更はすべて操作ログ「シフト」に残る**（2026-09-30。それまではモード切替だけで、予定の変更は記録していなかった）。
  トリガー `shift_assignments_on_change()` が `log_activity()` を呼ぶ（例: `2026-10-20 RYO: 遅番 → 遅番(16:00〜)`）。
  同じ値の上書き・SQLでの保守作業（ログイン者なし）・従業員削除の連鎖削除は記録しない。
  **2026-10-06 から「調整中」の月の変更は記録しない**（希望の出し入れが多いため。確定月だけ記録。モードの切り替え＝調整中⇔確定は常に記録）。確定月の他人による変更は §5「シフト変更通知」へ。

### 8.6 実装ファイル
- DB: `supabase/migrations/20260719_add_shift_scheduling.sql`（適用済みスキーマの記録。シフト関連一式）。
  時給0円許容の制約変更は別ファイル `supabase/migrations/20260719_allow_zero_wage.sql`（シフト機能とは無関係の派生対応）。
- 共通: `src/lib/shifts.ts`（枠定義・色・正規化・予実状態型）、`src/lib/shift-data.ts`（`loadShiftData`）、
  `src/lib/useSwipeNav.ts`（カレンダーの左右スワイプ＋スライドアニメーション＋遷移中の白紙化。§8.5）。
- 画面: `src/app/admin/shifts/{ShiftSchedule.tsx,actions.ts}`、`src/app/admin/page.tsx`、`src/app/(employee)/shifts/page.tsx`。
- 勤務表: `src/app/(employee)/timesheet/{ui,page}.tsx`、`src/app/admin/timesheet/page.tsx`。
- 従業員色: `src/app/admin/employees/{ui,actions,page}.tsx`。設定: `src/app/admin/settings/{ui,actions,page}.tsx`。
- 打刻交通費: `src/app/clock/{page,ui,actions}.ts(x)`。
- **UI/UXスキル**: `.claude/skills/mobile-calendar-ui/`（祝日赤文字・日単位表示・フォントバランス・枠/余白・
  スワイプ月移動・タップ→詳細のmaster-detailを、シフト表/勤務表を題材に体系化。`useSwipeNav`同梱）。

---

## 9. 勤務表の時刻編集ロック（2026-07-20追加）

従業員が勤務表画面から出勤/退勤時刻・休憩時間を自由に書き換えられる状態を、管理者の判断で
制限できるようにする機能。QR打刻の記録を従業員自身が改変できてしまう懸念に対応する。

### 9.1 概要
- 管理画面「設定」→「勤務表ロック」で **ON/OFF を切替**（`app_settings` の `lock_employee_time_edit`。
  既定値は `false`＝ロックなし、従来動作のまま）。
- **ON の場合**: 従業員は勤務表（`/timesheet`）で出勤・退勤時刻・休憩時間を編集できない。
  **交通費・メモは引き続き編集可能**。**QR打刻（出勤/退勤）自体はロックの影響を受けず、従来通り利用できる**
  （QR打刻は`punchClock`経由でこのロックのチェック対象外）。
- 既存レコードが無い日（QR打刻も手入力もまだ無い日）は、ロック中は時刻を確定する手段が無いため
  **従業員による新規作成そのものを拒否**する（フォームを出さず「QR打刻をご利用いただくか、管理者に
  ご連絡ください」と案内）。既存レコードがある日は、交通費・メモだけを更新できる（時刻欄は無効化表示）。
- ロック中は従業員による**削除も拒否**する（削除→再作成で新規扱いになりロックを回避されるのを防ぐため）。
- **管理者は`/admin/timesheet`から常に全項目を編集可能**（このロックの影響を受けない。締め済み期間でも
  編集できる既存仕様と同様、管理者は別経路）。

### 9.2 実装（多層防御）
- クライアント側: 出勤/退勤の`<input type=time>`・休憩の`<select>`を`disabled`にし、視覚的にも操作不可にする。
  `disabled`な入力欄は`FormData`に含まれないため、実際の値を`hidden`入力で別途補って送信する
  （`src/app/(employee)/timesheet/ui.tsx`の`EntryForm`）。
- **サーバー側で最終的に強制**（クライアント側の`disabled`はUXのためだけで、認可の根拠にはしない）:
  `upsertWorkEntry`（`src/app/(employee)/timesheet/actions.ts`）はロック中、クライアントが送ってきた
  出勤/退勤時刻・休憩時間を信用せず、DBの既存値で上書きしてから保存する（交通費・メモのみ送信値を反映）。
  既存レコードが無ければ保存自体を拒否する。`deleteWorkEntry`もロック中は拒否する。
- ロック状態は`app_settings`のキーだが、`app_settings`は管理者のみSELECT可のRLSのため、従業員セッションから
  読むための SECURITY DEFINER 関数 `get_timesheet_lock()`（`clock_*`/`shift_*`設定の`get_clock_settings()`/
  `get_shift_settings()`と同じパターン。anon revoke・authenticated のみ実行可）を新設した。

---

## 10. 標準休憩時間帯の設定化・勤務ルール文書（2026-07-23追加）

### 10.1 標準休憩時間帯を設定画面から編集可能に
> **2026-09-24 変更**: 休憩時間帯は適用開始日ごとの定義（`work_time_settings` の `break_window_*`）になり、
> 管理画面「営業と勤務時間」で営業時間・シフト枠と一緒に編集する。計算は**勤務日に有効な定義**を使う
> （`lib/work-time.ts` の `breakWindowsResolver()`。`computePayslip()` の `breakWindows` は勤務日→休憩帯の関数も受け取る）。
> 以下の app_settings / `get_break_settings()` 経由の読み出しは当時の記録。
- §9.1で導入した標準休憩ルール（休憩は12:00-13:00/19:00-20:00/4:00-5:00に取る前提で勤務時間・深夜割増を
  計算する。理由は§7.2参照）を、**設定画面「シフト枠」の下「休憩時間」セクションから3枠とも編集可能**にした。
- `src/lib/breaks.ts`（新設）: `BreakWindow`型（[開始,終了]を分で表す）、`DEFAULT_BREAK_WINDOWS`（既定値）、
  `BREAK_SETTING_KEYS`（`app_settings`のキー一覧）、`parseBreakWindows()`（key/value配列から3枠を組み立て、
  未設定/不正値は既定値にフォールバック）、`minutesToHHMM()`（フォーム表示用）を提供する共通モジュール。
- `lib/period.ts`の`standardBreakMinutes()`/`nightMinutes()`は第3引数`windows`（省略時は既定値）を取るように変更
  （既存の呼び出し・テストへの後方互換を維持）。`lib/payroll.ts`の`computePayslip()`も`breakWindows`を受け取り
  内部で使用する。
- **設定の読み出し経路**: 管理者セッションのコード（`lib/payroll-data.ts`の`calculatePeriodPayroll()`、
  `admin/close/actions.ts`の`emailPayslips`、`admin/timesheet/actions.ts`、`admin/timesheet/page.tsx`）は
  `app_settings`を直接SELECT。従業員セッションのコード（`(employee)/timesheet/{actions,page}.tsx`、
  `clock/actions.ts`）は`app_settings`が管理者のみSELECT可のため、SECURITY DEFINER関数
  **`get_break_settings()`**（`break_window_*`キーのみ返す。anon revoke・authenticated実行可）経由で読む。
- `(employee)/timesheet/ui.tsx`の`TimesheetCalendar`/`WorkList`は`breakWindows`propを受け取り、勤務時間の
  表示計算に使う（実際に保存される休憩時間は各サーバーアクション側で確定計算するため、クライアント側の
  表示はあくまでプレビュー）。`schema.ts`の実働チェックとモジュール関数`entryFromFormData()`は
  設定にアクセスできないため既定値で概算判定する（保存値そのものではなく安全チェック・プレビュー用途のみ）。
- 設定画面: `admin/settings/{actions,ui,page}.tsx`の`updateBreakWindows`/`BreakWindowsForm`
  （開始<終了のバリデーションつき）。

### 10.2 勤務ルール文書のアップロード・閲覧
> **2026-10-12 廃止**: 表示方法は「営業と勤務時間」から組み立てた画面に固定し、文書のアップロードと表示方法の切替を廃止した
> （設定画面の「勤務ルール」欄・`updateWorkRulesMode`/`uploadWorkRules`・`work-rules/actions.ts` の `getWorkRulesUrl` を削除）。
> ストレージ work-rules バケットの旧文書と app_settings の `work_rules_*`、`get_work_rules_meta()` は参照しなくなっただけで残している。
> 以下は経緯として残す。
> **2026-09-24 変更**: 勤務ルールは既定で「営業と勤務時間」の定義から組み立てた画面を表示する（§25.4）。
> アップロード文書は設定画面「勤務ルール」の表示方法で「アップロードした文書」を選んだときだけ使う
> （画像はページ内に表示・PDFは従来どおり署名付きURLへ）。メニューのリンクは別タブではなく同じ画面で開く
> （ホーム画面アプリで戻れなくなるため。ページ上部に「閉じる」）。以下は導入時の記録。
- 管理者が勤務ルールを記載した文書（jpg/png/pdf、20MBまで）をアップロードでき、従業員・管理者とも
  ハンバーガーメニュー「勤務ルール」からいつでも閲覧できる機能。
- **保存先**: Supabase Storageの非公開バケット `work-rules`。固定パス `document` に常に上書き保存する
  （履歴は持たない・最新のみ）。バケットのRLS: SELECTはログイン済み(authenticated)なら誰でも、
  INSERT/UPDATE/DELETEは管理者のみ(`is_admin()`)。
- **メタ情報**: `app_settings`に`work_rules_path`(=`document`固定)・`work_rules_filename`(元のファイル名)・
  `work_rules_mime`・`work_rules_uploaded_at`を保存。従業員セッションから読むための SECURITY DEFINER 関数
  **`get_work_rules_meta()`**（`work_rules_*`キーのみ返す。anon revoke・authenticated実行可）を新設。
- **アップロード**: 設定画面「QR打刻の位置設定」（出退勤QRコードを含む）の直後に「勤務ルール」セクションを配置。
  `admin/settings/actions.ts`の`uploadWorkRules()`がMIME種別(jpg/png/pdfのみ)・サイズを検証し、
  Storageへ`upsert:true`でアップロード後、上記メタ情報を`app_settings`に保存する。管理画面には現在の登録
  ファイル名とプレビュー用の署名付きURL（`createSignedUrl`、5分間有効）を表示する。
- **閲覧**: 共有ページ `src/app/work-rules/page.tsx`（従業員・管理者どちらの画面にも属さない独立ルート。
  `requireEmployee()`でログインのみ確認しどちらの役割でも可）。`get_work_rules_meta()`でメタを取得し、
  ストレージから署名付きURL（60秒有効）を発行して`redirect()`する。画像/PDFともブラウザが直接レンダリング
  するため専用ビューアは実装していない。未アップロード時は案内メッセージを表示する。
- **メニュー**: 従業員(`(employee)/nav.tsx`)・管理者(`admin/nav.tsx`)双方のハンバーガーメニューに
  「勤務ルール」を追加（`target="_blank"`で新しいタブに開き、元のアプリの状態を保持する）。位置はどちらも
  ログアウトの区切り線の**上**（従業員はスマホのポップアップ内・PC/iPadの横並び双方、管理者はモバイルの
  ハンバーガーシートとPCサイドバー双方に配置）。

### 10.3 営業カレンダー(外部サービス・参照のみ)への導線（2026-07-24追加。2026-09-18に切替済み）
> 🔴 **2026-09-18: サイドバー「関連情報 > 営業カレンダー」のリンク先をアプリ内の `/calendar/embed`（§24.4）に
> 変更した（PC/iPadの縦サイドバーとスマホのメニューの両方）。以下は切替前の記録。**
> **その後、管理者ナビからはこの項目を削除**（「管理 > 営業カレンダー」と同名の項目が2つ並んで紛らわしいとオーナー指摘。
> 管理者が公開ページを見るときは編集画面の 👁 アイコンから）。**従業員ナビには残す**（従業員にはこれが唯一の導線）。
> 旧アプリ（`oominami-calendar`）は1ヶ月ほど様子を見てから停止する。
> 🔴 **2026-10-12: 従業員ナビの「営業カレンダー」はアプリ内のポスター画面 `/business-calendar` に変更**（§24.6）。
> 管理者ナビの「関連情報」は 勤務ルール（`/admin/work-rules`）・ホームページ（`/admin/calendar/preview`）・アプリの解説（§30）。
- 別セッションで構築・本番稼働中の「オオミナミ営業カレンダー」(Cloudflare Workers、
  `https://oominami-calendar.shinsekai.workers.dev`)への**参照リンクのみ**を追加。**方式A(参照)**:
  給与システム側にカレンダー描画コード・Google APIキーは一切持たせない。データはカレンダー側が
  Googleカレンダー(`oominami2026@gmail.com`)からブラウザ直結取得(給与システムのバックエンドは不関与)。
- ハンバーガーメニューの「勤務ルール」の直下に**「営業カレンダー」**を追加（従業員
  `(employee)/nav.tsx`・管理者`admin/nav.tsx`双方、モバイルのハンバーガーシート/ポップアップと
  PC/iPadの横並び双方）。リンク先はポスター表示URL
  `https://oominami-calendar.shinsekai.workers.dev/?poster`（`target="_blank"`で別タブに開く。
  `ym=YYYY-MM`パラメータで対象月を指定できるが、メニューからは省略=当月表示で開く）。
  ポスター側にPDF/画像の印刷・共有ボタンが用意されており、給与システム側での実装は不要。
  従業員ナビの下部タブ（PC/iPad表示、lg:flex）が1項目増えたため、グリッドを
  `lg:grid-cols-6`→`lg:grid-cols-8`（3主要項目+お知らせ+管理者へ✉️+勤務ルール+営業カレンダー+
  ログアウト=8列）に変更。
- 画面内 iframe 埋め込みは不採用（別タブ導線のみ）。将来「給与UI側で月選択・印刷ボタンを持ちたい」等の
  要望が出た場合は、カレンダー側にツールバー非表示パラメータ＋`postMessage`連携の追加改修を
  カレンダー側セッションへ依頼する（このリポジトリでは対応しない）。

### 9.3 実装ファイル
- DB: `supabase/migrations/20260720_add_timesheet_lock.sql`（`app_settings`の既定値・`get_timesheet_lock()`）。
- 設定画面: `src/app/admin/settings/{actions,ui,page}.tsx`（`updateTimesheetLock`/`TimesheetLockForm`）。
- 従業員側: `src/app/(employee)/timesheet/{actions,page,ui}.tsx`（`upsertWorkEntry`/`deleteWorkEntry`の
  ロックチェック、`EntryForm`の`timeLocked`prop）。
- 管理者側（`admin/timesheet`）・QR打刻（`clock/actions.ts`）はこの機能による変更なし（従来通り）。

---

## 11. 日当レポート・前払金（2026-07-26追加）

### 11.1 背景と方式

給与期間は「前月26日〜当月25日」のため、開店直後など**期間の途中から日当を現金で手渡す**運用をすると、
同じ勤務が月末の給与にも含まれて**二重払い**になる。

実際の検討では、給与計算の「運用開始日」を設けて期間の開始日を繰り下げる案（A案）を一度実装したが、
**源泉徴収を月額表による月単位の計算のまま維持したい**というオーナー判断により撤回し、
**前払金方式（B案）**を採用した（A案のコード・設定は削除済み。`payroll_start_date` は存在しない）。

前払金方式の計算：

```
差引支給額 = 総支給額 − 源泉所得税 − 前払金控除
```

- **総支給額・課税対象額・源泉所得税は期間全体（前月26日〜当月25日）で計算し、前払金の影響を受けない。**
  前払金は所得の控除ではなく「既に支払った分の精算」であるため、源泉徴収は従来どおり月額表で月単位に計算する。
- 日当として渡した分は `advance_payments` に記録し、差引支給額からのみ差し引く。

### 11.2 前払金の記録単位（重要）

`advance_payments` は **(employee_id, work_date) で一意**。`work_date` は「対象の勤務日」であり、
支払日ではない。これにより**前払いした勤務と控除が必ず同じ給与期間から差し引かれる**ことが保証される
（支払日で紐づけると、月をまたいだときに控除が別期間にずれて二重払いが再発しうる）。この不変条件は
仕様変更時に壊さないこと。

- 締め済み・支払済みの期間に属する日は前払金を変更できない（`setAdvancePayment` が `pay_periods` を
  引いて拒否。確定済み明細と画面の金額がずれるのを防ぐ）。変更するには先に締め解除する。
- 金額が確定できない日（退勤未入力・時給未設定）は記録できない（ボタンを無効化）。

### 11.3 日別実績（`/admin/daily`、従業員向けは `/daily`。旧称「日当設定」。2026-07-29に画面名・メニュー名を変更）

- メニュー表記は管理者・従業員とも「**日別**」（旧「日当」）、画面タイトルは「**日別実績**」（旧「日当設定」）。
  管理画面ではメニュー順を給与明細の**前**（左）に変更（`admin/nav.tsx` の `primaryLinks`）。
- 画面本体は `admin/daily/report-view.tsx` の `DailyReportView` に共通化し、管理者用
  （`admin/daily/page.tsx`）と従業員用（`(employee)/daily/page.tsx`）の両方から呼び出す。
  `lib/daily-report.ts` の `loadDailyReport(from, to, employeeId?)` に第3引数を追加し、
  従業員セッションでは自分の `employee.id` を渡して**自分の実績のみ**に絞り込む（従業員一覧・勤務実績・
  前払金のクエリすべてに適用）。
  - `editable` propで前払金欄の見た目を切替: 管理者側=`AdvanceToggle`（記録/取消ボタン）、
    従業員側=`AdvanceAmount`（記録済み金額の表示のみ・記録操作不可）。
  - 従業員側の説明文2行目は「日当の前払いが行われた場合もここで確認できます。」（管理者側は前払済ボタンの案内のまま）。
- 従業員ナビ（`(employee)/nav.tsx`）の `mainItems` に「日別」を勤務表と給与明細の間に追加
  （下部タブは4主要項目＋ハンバーガーで`grid-cols-5`、PC/iPadの横並びは項目が1つ増えたため
  `lg:grid-cols-9`→`lg:grid-cols-10`に変更）。
- **「退職者を含む」トグル（管理者のみ・既定オフ、2026-08-20追加）**: 元々この画面は
  `employees.status`で絞っていなかった（2026-08-02、実在の退職者の過去実績も参照できるべき
  という判断）が、2026-08-20に7月分実績を「退職者として複製した仮の従業員」へ付け替える運用
  （`docs/handover.md`「7月分実績の退職者複製案」）を実施したところ、その**仮の退職者**が
  一覧に混ざって紛らわしいという指摘があった。対応として`loadDailyReport(from, to, employeeId?,
  includeRetired?)`に第4引数を追加し、**既定は`status='active'`のみ**（退職者を除外）、管理画面
  上部のトグルボタン（`?retired=1`）でオンにすると退職者(仮の退職者複製を含む)も表示する方式に
  変更した。従業員自身の画面（`(employee)/daily/page.tsx`）は常に`includeRetired={false}`固定
  （退職済みは`requireEmployee()`でログイン自体ができないため実質影響なし）。CSVダウンロード
  （`buildDailyReportCsv`）もトグルの状態を引き継ぐ。PDFは画面のキャプチャのためトグルの状態が
  自動的に反映される。
- **月度切り替えの反応速度（2026-10-07、「＜＞を押してから少し無反応」の指摘への対応）**:
  `?p=` だけが変わる同じページへの遷移では `loading.tsx` が出ないため、サーバーの描画が終わるまで画面が変わらなかった。
  - `admin/daily/ui.tsx` の `PeriodNavProvider` / `PeriodNav` / `PeriodPendingArea`: 押した瞬間に年月表示を移動先に変え、
    読み込み中は一覧を薄く・操作不可にしてスピナーを出す（連打した分は表示中の年月から進める）。
  - ＜＞は `Link prefetch={true}` で**前後の月度を中身ごと先読み**し、押したときは先読み済みのデータで切り替える。
    ⚠️ 先読みした内容は最大5分（Next.js の `staleTimes.static` 既定）クライアントに残り、その間の**他の人の変更**は反映されない
    （再読み込みで最新）。この画面で前払金を記録した場合は `revalidatePath` でキャッシュが破棄される。オーナー了承のうえ採用。
  - 管理者画面（`admin/daily/page.tsx`）は `requireAdmin()` と `loadDailyReport()` を `Promise.all` で並行実行
    （集計はログイン中の本人の権限=RLSで読むので、管理者でなければリダイレクトされ結果は捨てられる）。
  - 見送った案: ログイン確認を `auth.getUser()`（毎回 Auth サーバーへ往復）から `getClaims()`（ES256 署名を手元で検証）に
    変える案。サインアウト・強制ログアウトしたトークンが有効期限（最大1時間）まで通るようになるため採用しなかった。

### 11.3.1 日当設定（旧タイトル。以下は元の仕様メモ）

給与期間（前月26日〜当月25日）ごとに、従業員ごとの日別の勤務時間・支給額を一覧表示する恒久機能。
**期間指定は給与明細画面（`/admin/close`）と同じ月度単位**（＜ 2026年8月度 ＞ で前月/翌月移動・`?p=YYYY-MM`）。
前払金の記録単位が「勤務日」で給与期間から控除される以上、確認単位も給与期間に揃えるのが自然なため
（当初は任意の日付範囲だったが2026-07-27に変更）。
**金額の計算方法（標準休憩の導出・深夜25%増・8時間超の残業25%増・昼食補助・日単位の切り捨て）は
月次の給与計算と完全に同一**（`lib/daily-report.ts`。時給・昼食補助（従業員別`lunch_allowance_rates`）は
その勤務日時点で有効な設定を使い、当日だけの上書き`lunch_change_amount`があればその額を使う。§17）。

- 源泉所得税は月単位の計算のためこの画面には含めない（画面上部の説明文で案内）。
- 画面上部は 月度セレクタ＋「日別実績」見出し、その下に説明文2行（日別支給額の確認／前払済ボタンの案内。従業員側は2行目のみ異なる。§11.3）。
- 全体合計（対象期間・のべ勤務日数・合計勤務時間・支給額合計・前払金記録済み）は**開閉式の枠**にまとめ、
  **既定は閉じる**（日ごとの明細をすぐ見たいことが多いため）。**CSVダウンロード・印刷ボタンはこの枠の中**に置く。
- 従業員ごとの小計を各表の末尾に表示。小計行の背景は`bg-gray-200`（2026-07-29に`bg-gray-50`から変更。
  明細行との区別を付けやすくするため）。
- **従業員別タイトル行は日数のみ表示**（{日数}日。2026-07-29に勤務時間・支給額・前払金の表示を廃止。
  同じ情報が明細の小計行に既にあるため）。
- **従業員の見出しはニックネーム優先（未設定なら氏名）**。画面はニックネーム、CSVは帳票のため氏名、という
  本システムの表示方針（§「従業員表示を原則ニックネームに統一」）に合わせている（2026-07-27修正）。
- CSV出力（BOM付き）・印刷/PDF。**CSVの列順は勤務内容順のまま**（画面＝支払確認用、CSV＝記録用として
  意図的に分けている。2026-07-26にオーナー了承済み）。
- 勤務のなかった従業員は表示しない。
- **表の列順は 日付/支給額/前払金/メモ/出勤/退勤/休憩/実働/深夜/残業/時給/基本給/深夜手当/残業手当/
  昼食補助/交通費**（メモは2026-07-29に追加。当初は最右列だったが同日中に前払金の右へ移動）。
  「メモ」は勤務表の入力欄のメモをそのまま表示。`lib/daily-report.ts`の`DailyRow.note`
  （`work_entries.note`）が元データ。テキストは赤字、他の列と異なり`whitespace-nowrap`を
  付けず`whitespace-normal break-words`で内容に応じて列幅・折り返しが自然に決まるようにしている。
- **残業時間・残業手当は0でなければ青字太字**（2026-07-29追加。明細行・小計行の両方に適用）。
- **時間数・金額が 0 のセルは空白にする**（2026-07-31追加。`hhmm()`/`yen()` が 0 のとき空文字を返す）。
  値のある行だけが目に入るようにするため。
  ⚠️ **出勤・退勤の「時刻」はこの対象外**（深夜0時ちょうどの `0:00` が消えてしまうため、
  DBの値をそのまま出す。`hhmm()` は「時間数」専用で、時刻には使わないこと）。

### 11.3.2 前払金は「実際に渡した額」（支給額と一致しなくてよい。2026-08-01確立）

**`advance_payments.amount` はその日の支給額のコピーではなく、実際に現金で渡した額**である。
両者は一致しないことがあり、それは異常ではない。

- 打刻を後から修正すると**支給額だけが変わる**（渡した現金は戻らない）。実際に
  2026-08-01、打刻の丸め不具合の修正で支給額が 13,390円 → 13,360円 に変わり、
  既に 13,390円 を手渡し済みという状態が発生した。
- **正は「渡した額」。** 渡した額をそのまま控除する。差額はその月の他の勤務日の支給額で
  自動的に精算される（上の例なら 30円 多く控除され、月末の手取りが 30円 少なくなる）。
  総支給額・課税対象額・源泉所得税は前払金の影響を受けないため、税額計算は正しいまま。
- UI（`AdvanceToggle`）: 「前払済」ボタンは**支給額をワンタップで記録する近道**にすぎない。
  金額をタップすると実際に渡した額に修正でき、未記録の日は「金額指定」から任意の額を入れられる。
  **支給額と異なる額が記録されている行は差額を赤字で併記**して、誤記録に気付けるようにしている。
- 桁の打ち間違い（0を1つ多く打つ等）対策として、サーバー側で 100万円超を弾く。

### 11.3.3 前払金と勤務実績の紐付け（複合外部キー。2026-08-01に制約を追加）

前払金は `(employee_id, work_date)` で勤務実績と結びつく。**2026-08-01 に複合外部キーを張り、
DBレベルで紐付きが保証されるようにした**
（`supabase/migrations/20260801044710_advance_payments_work_entry_fk.sql`）。

```sql
foreign key (employee_id, work_date)
  references work_entries (employee_id, work_date)
  on update cascade
  on delete no action
```

- **`ON UPDATE CASCADE`**: 勤務実績の `work_date` を直すと**前払金の日付も自動で追従**する。
  打刻の誤りを後から修正しても紐付きが外れない。
- **`ON DELETE NO ACTION`**: **前払金がある日の勤務実績は削除できない**。現金を渡した記録だけが
  残って控除され続ける事故を防ぐ。アプリは `23503` を捕まえて「先に前払金を取り消してください」と
  案内する（`(employee)/timesheet/schema.ts` の `deleteEntryErrorMessage`）。
- 🔴 **`RESTRICT` ではなく `NO ACTION` にすること。** 従業員を削除すると `employees` からの
  `ON DELETE CASCADE` で `work_entries` と `advance_payments` が**同じ1文の中で**消える。
  `RESTRICT` は即時チェックのため、カスケードの順序次第で従業員削除が失敗しうる。
  `NO ACTION` は文末チェックなので、両方消え終わった時点で参照は無く正常に通る
  （本番で仮データを使い ROLLBACK 付きで実証済み）。

**なぜ制約前に事故が起きたか（背景）**: それまで外部キーが無く、日付が一致するかどうかだけで
紐付いていたため、勤務日をずらすと前払金だけが取り残された。孤立レコードは**日別実績の表に
現れない**（表は勤務実績の行を並べたもの）のに、**給与計算では差引支給額から控除され続ける**
（`payroll-data.ts` は期間内の `advance_payments` を日付範囲で合算するだけで勤務実績の有無を見ない）
ため、「理由の分からない控除」になっていた。

- **孤立検知は制約追加後も残してある**（多層防御）。`loadDailyReport` が検出して
  `DailyReport.orphanAdvances` で返し、日別実績の上部に**赤い警告**を出す（管理者のみ。
  従業員は対処できないため非表示）。制約により新規発生はしないはずだが、
  手作業のSQL等で万一生じたときの検知網として機能する。

### 11.4 前払金の表示箇所

前払金が 0 円のときは行を出さない（通常月の見え方は従来どおり）。

| 画面・帳票 | 表示 |
|---|---|
| 日当レポート | 「前払金」列＋「前払済/取消」ボタン、小計・合計 |
| 管理者の給与明細一覧（`admin/close/page.tsx`） | 「前払金」列、サマリの前払金控除合計 |
| 給与明細メール（`lib/email.ts`） | `前払金(日当としてお支払い済み): -◯◯円` ＋ 説明の注記 |
| 従業員の明細画面（`(employee)/payslips/page.tsx`） | 控除行として表示 |
| 税理士向けCSV（`admin/report/actions.ts`） | 「前払金控除」列 |

### 11.4.1 帳票のPDFダウンロード（`DownloadPdfButton`。2026-07-31導入）

**スマホ（特に iOS のPWA=ホーム画面追加・standalone表示）では `window.print()` が動作しない**
（WebKitの制限。QRコードのPDFで先に判明していたのと同じ事情）。このため給与明細一覧の
「印刷」ボタンを廃止し、**PDFダウンロード**に置き換えた（`admin/report/ui.tsx` の
`DownloadPdfButton`。QRコードのPDFと同じ html2canvas + jsPDF 方式）。

- 対象要素は **id で指定**する（`close/page.tsx` の `id="payslip-report"` ⇔ `close/ui.tsx` の
  `targetId`）。ボタンと帳票が別コンポーネントのため ref を渡せない。**片方だけ変更しないこと。**
- 画面では表を `overflow-x: auto` の枠に収めているため、**そのまま撮ると見えている範囲しか写らない。**
  キャプチャ中だけ `body.pdf-capture-mode` + 対象に `.pdf-capture-target` を付与し、
  画面外（`left: -10000px`）で全幅（1400px）描画してから撮る（`globals.css`）。
  固定列（氏名）の `sticky`/影もこのとき解除する（PDFでは不要かつズレの原因になるため）。
- **A4横向き**に貼り付ける（列数が多いため縦向きだと潰れる）。縦に長い場合は
  canvas を切り出して**複数ページに分割**する。
  🔴 **`sectionSelector` prop（2026-08-05追加）**: 未指定なら固定ピクセル高さで機械的に
  切るが、指定すると**行の途中で改ページしない**（区切りの良い位置まで切断位置を引き戻す）。
  日別実績（`admin/daily/report-view.tsx`）は各従業員の `<section>` に `pdf-section`
  クラスを付け `sectionSelector=".pdf-section"` を渡している。未指定の給与明細画面は
  従来どおり（後方互換）。1セクションが1ページより長い場合は機械的に切るフォールバックが
  残るので無限ループにはならない。
- 日本語はブラウザ側で描画された画像なので、**PDFにフォントを埋め込む必要がない**。
- 例外時も必ず `finally` でキャプチャ用クラスを外すこと（外し忘れると画面から帳票が消える）。
- 🔴 **キャプチャ用ライブラリは用途ごとに使い分けている（統一しないこと）。**

  | 用途 | 使うライブラリ | 理由 |
  |---|---|---|
  | 給与明細一覧（`admin/report/ui.tsx`） | **`html2canvas-pro`** | Tailwind のクラスを使うため `oklch()` 対応が必須 |
  | 日別実績（`admin/daily/report-view.tsx`。2026-08-05追加。`DownloadPdfButton`を再利用） | **`html2canvas-pro`** | 同上 |
  | 出退勤QRシート（`admin/settings/clock.tsx`） | **`html2canvas`（本家）** | pro に変えるとレイアウトが崩れる |

  - 本プロジェクトは **Tailwind CSS v4** で、標準カラー（`gray-*`/`red-*` など）が **`oklch()`** で
    出力される。本家 html2canvas(1.4.1) は `oklch()` を解釈できず
    `Attempting to parse an unsupported color function` で必ず失敗する
    （2026-07-31に給与明細のPDFで発生）。`html2canvas-pro` は API 互換のフォークで oklch に対応する。
  - 一方、**QRシートを `html2canvas-pro` にすると表示が崩れる**（`.qr-print-codes` の flex や
    `img { width: 55mm }` が効かず、QRが縦積みで巨大化。2026-07-31に実機で確認）。
    QRシートは `globals.css` に16進数で書いた独自クラスだけで作っており oklch を含まないため、
    本家のままで問題ない。
  - **どちらか一方に寄せようとしないこと。** 両方とも動的 import（コード分割）なので、
    それぞれの画面を開いたときにしか読み込まれない。
- **`DownloadPdfButton`（`admin/report/ui.tsx`）は `targetId`/`filename` だけの汎用コンポーネント**
  なので、他画面でもそのまま import して使い回せる（新規実装不要）。日別実績画面
  （`admin/daily/report-view.tsx`）はこれをそのまま再利用し、`id="daily-report"` を
  キャプチャ対象にしている。**CSVも同じ発想**で、日別専用の
  `DownloadDailyCsvButton`（`admin/daily/ui.tsx`）を文字ボタン化して見出し横に配置した
  （旧実装は「対象期間」の折りたたみ枠に隠れたアイコンボタンで、印刷は `window.print()`
  のままだった＝iOSのPWAで動作しない状態のまま気付かれず残っていた。オーナー依頼で
  給与明細画面と同じ方式に統一）。
  🔴 **`DailyReportView` は管理者・従業員で共用**（`editable` prop で出し分け）。
  PDF/CSVボタンは `editable` のときだけ出す（従業員の閲覧専用画面には出さない）。

### 11.5 実装で踏んだ落とし穴（再発注意）

- **`useTransition` の pending が解除されない**: 前払金ボタンの保存中フラグを `useTransition` で持つと、
  pending はサーバーアクションの完了ではなく **`revalidatePath` による再レンダーの適用まで解除されない**。
  複数行を続けてタップすると後の行の遷移が先の行の再レンダーに巻き取られ、「記録中...」のまま固まった
  （**保存自体は成功していた**）。自前の `useState` ＋ `finally` で必ず解除し、押下直後にローカル状態で
  表示を切り替える方式に変更（`admin/daily/ui.tsx` の `AdvanceToggle`）。**行単位で並行実行しうるボタンでは
  `useTransition` を使わないこと。**
  同じ事象は締め処理(`admin/close/ui.tsx`)と配信(`admin/notices/ui.tsx`。2026-11-01)でも起きた。
  **サーバーアクションを呼ぶボタンでは `useTransition` を使わない**(引継書の「【再発3回目】」も参照)。
- **固定列がヘッダーを乗り越える**: モバイルヘッダー（`admin/layout.tsx` / `(employee)/layout.tsx`）と
  表の固定列（`sticky left-0 z-10`）が**どちらも `z-10`** で、DOM順で後ろの表セルがヘッダーの上に描画されていた。
  ヘッダーを **`z-30`** に変更して解消（下部タブ `z-40` とハンバーガーのシート `z-30` より下、固定列 `z-10` より上）。
  日当・勤務表・給与明細の各表に共通する問題だったため、ヘッダー側の1箇所で直している。

### 11.6 実装ファイル

- DB: `supabase/migrations/20260726_advance_payments.sql`（`advance_payments` 新設＋`payslips.advance_deduction` 追加）。
- 計算: `lib/payroll.ts`（`computePayslip` の `advanceTotal` / `advance_deduction`）、
  `lib/payroll-data.ts`（当期の前払金を従業員ごとに集計して渡す）、`lib/daily-report.ts`（日当レポートの集計）。
- 画面: `admin/daily/{page,ui,actions,report-view}.tsx`（一覧・`AdvanceToggle`・`setAdvancePayment`・
  `buildDailyReportCsv`・共通ビュー`DailyReportView`）、`(employee)/daily/page.tsx`（従業員自身の閲覧、§11.3）。
- 反映先: `admin/close/{page,actions}.ts(x)`、`admin/report/actions.ts`、`lib/email.ts`、`(employee)/payslips/page.tsx`。
- テスト: `lib/payroll.test.ts` に2件追加（前払金が総支給額・課税対象額・源泉所得税を変えず差引支給額のみ減らすこと）。

### 11.7 給与計算プレビューは締め前は常に「現時点の暫定額」を表示・課税対象額列の追加（2026-08-21）

**背景**: 締め前(`status==="open"`)の給与計算プレビューは、対象期間内に**退勤未入力の日が1件でもある
従業員**がいると、その従業員の行が丸ごとエラー表示になる（`computePayslip`が`PayrollError`を投げる
仕様は締め処理と共通のため。§「退勤未入力」参照）。退勤未入力は「進行中の勤務(まだ退勤打刻していない)」
でも起こりうるため、月の途中で概算の税額を確認したいときにエラーだらけで見られない、という不便があった。

- **`computePayslip`に`ignoreIncomplete?: boolean`を追加**（`lib/payroll.ts`）。`true`のときは退勤未入力の
  日をエラーにせず**計算対象から除外**して続行する（`usableEntries = entries.filter(e => e.end_time)`）。
  除外した日付は`PayslipResult.excluded_dates`（通常計算では常に空配列）で返す。**締め処理本体
  (`closePeriod`)はこのオプションを使わず、従来どおり退勤未入力があれば厳格に止まる**
  （退勤未入力を見逃したまま確定させないため。この仕組みはあくまでプレビューの表示のみに関わり、
  確定処理には一切影響しない）。
- **`calculatePeriodPayroll`（`lib/payroll-data.ts`）に`opts?: { ignoreIncomplete?: boolean }`を追加**し、
  `computePayslip`へそのまま渡す。
- **UI**: 当初はトグルボタンで切り替える設計（`?tentative=1`）で実装したが、オーナーから
  「締め前は常に現時点の最新の勤務実績で計算されていればよく、トグルでの切替は不要」との要望を受け、
  **同日中にトグルを廃止**し、`admin/close/page.tsx`で`status==="open"`の間は**常に**
  `ignoreIncomplete: true`で計算するよう変更した（`tentative = status==="open"`のみで判定）。
  見出しは常に「給与計算プレビュー」のまま（締め済み以降は「確定明細」）。除外があった従業員は
  氏名の下に除外した日付を小さく注記する（文言は `mm/ddは未確定`。当初は `退勤未入力のため除外` だったが
  2026-09-08に短縮。§19.2参照）。締め済み・支払済みの期間は
  従来どおり厳密な計算のまま（全日入力済みのはずのため）。
- **課税対象額列を追加（同日、オーナー依頼）**: 「総支給」列の直後（＝「所得税」列の直前）に
  「課税対象額」（交通費を除いた額。`PayslipResult.taxable_amount`は既存フィールドでそのまま使える）
  を表示し、源泉徴収税額表と突き合わせて検算しやすくした（`computeIncomeTax()`の項の
  「🔴 バグ修正（2026-08-21、オーナー報告）」参照。このバグ調査の過程でオーナーから要望されたもの）。
- **「交通費」列に非課税の注記を追加（2026-08-22、オーナー依頼）**: 交通費が課税対象額に含まれない
  ことを表内で明示するため、列見出しを「交通費*」にし、表の右肩（`overflow-x-auto`の直上、
  右寄せ）に「*印は課税対象外」を追加した。`print-report`の対象内なのでPDF/印刷にも表示される。
- テスト: `lib/payroll.test.ts`に2件追加（除外対象の日を除いて計算されること、除外対象が無ければ
  `excluded_dates`が空配列であること）。

---

## 12. アプリからの打刻導線（2026-07-27追加）

QRコードを読まなくてもアプリ内から打刻できる導線。従業員ナビ（`(employee)/nav.tsx`）の
**ハンバーガーの一番上**に「出退勤の記録」を置き（PC/iPadの横並び行にも「出退勤」として追加。
項目が増えたため `lg:grid-cols-8`→`lg:grid-cols-9`）、タップすると画面下部に
**出勤 / 退勤 / キャンセル**の確認シートを出す。

- 出勤 → `/clock?type=in&from=<現在のパス>`、退勤 → `/clock?type=out&from=...` へ遷移。
- 確認シートは**画面下部**に出す（中央に置くとヘッダー `z-30` に重なるため。ナビ自身が `z-10` で
  スタッキングコンテキストを作っており、その内側の要素は `z-50` にしてもヘッダーより前に出せない。
  ハンバーガーのシートと同じ `fixed inset-0 z-30` + 下部配置で揃えている）。
- **戻り先（`from`）**: 打刻画面は `from` を受け取り、**打刻前（キャンセル相当）に「戻る」**を出す。
  打刻成功後は 2026-10-13 から「戻る」ではなく勤務表へ自動で移る（§7.5）。QRから開いた場合は `from` が無いため「戻る」は出ない。
- **2026-10-13〜**: この導線は管理者の「営業と勤務」→「QRコード無しの打刻」（`clock_menu_enabled`）を ON にしたときだけ出す（既定 OFF。§7.5）。
  通常の打刻はヘッダー中央のカメラ（アプリ内QR読み取り）。
- **オープンリダイレクト対策**: `from` は `clock/page.tsx` で `/^\/[A-Za-z0-9\-_/]*$/` に一致し、かつ
  `//` 始まりでないものだけを採用する（`//example.com` のような protocol-relative URL を弾く）。
  **`from` をそのまま `href` に渡さないこと。**
- 実装: `(employee)/nav.tsx`（`clockOpen` 状態・`clockHref()`・確認シート・`ClockIcon`）、
  `clock/page.tsx`（`from` の検証と `backHref` の受け渡し）、`clock/ui.tsx`（`backHref` prop と「戻る」）。

---

## 13. シフトの「確定 / 調整中」モード（2026-07-27追加）

### 13.1 目的とモード

シフト調整を「まず各従業員が自分の希望を入力 → ぶつかった所・足りない所だけを調整 → 管理者が確定」
という流れで回せるようにする。モードは**月ごと**に `shift_modes` で保持する。

| モード | 従業員 | リーダ（2026-09-30〜。§8.5.1） | 管理者 |
|---|---|---|---|
| **確定**(`confirmed`) | 閲覧のみ | 全員分を編集できる（他人の予定を変えると本人に通知） | 全員分を編集できる（同左） |
| **調整中**(`draft`) | **自分の希望だけ**を入力・変更できる | 全員分を編集できる | 全員分を編集できる |

**表示はどちらのモードでも常に全員分**（2026-07-27の方針変更）。調整中に他の人の希望が
見えることは意図的で、希望がぶつかっていることが分かれば当人同士で調整できるため。
**モードで変わるのは編集できる範囲だけ。**

- **希望と確定は同じ `shift_assignments` に持つ**（希望をそのまま調整して確定させる運用）。
  モードを切り替えてもデータの移し替えは起きず、**RLS の判定だけが変わる**。
  そのため確定後に「もともとの希望は何だったか」は辿れない（2026-07-27にオーナー了承済み）。
- 1従業員1日1枠の制約は調整中も維持する（「早番でも遅番でも可」のような複数希望は持てない）。
- モードを切り替えられるのは管理者とリーダ（リーダは2026-09-30〜）。**画面のモードバッジ自体がボタン**で、タップすると
  確認ダイアログ（「確定しますか？」/「調整中に戻しますか？」＋はい・キャンセル）を経て切り替わる。
  誤タップで従業員の編集可否が変わるのを防ぐため確認を必須にしている。

### 13.2 既定モード（レコードが無い月）

**翌月度以降 = 調整中 / 今月度以前 = 確定**。これから調整する未来の月は、管理者が何もしなくても
従業員が希望を入れられる状態にするため。

- **同じ規則が2箇所にある**: DBの `is_shift_draft()` と TSの `defaultShiftMode()`（`lib/shifts.ts`）。
  **片方だけ変えないこと**（TS側は画面表示、DB側は権限判定に使うため、ずれると「画面では編集できるのに
  保存が弾かれる」状態になる）。
- 期間キーは `shift_period_key(date)`（SQL）が算出する。設定「シフト表を1日始まり」に応じて
  暦月 / 給与期間（26日始まり）を切り替えるため、**シフト表の期間の決め方と必ず一致させる**。

### 13.3 編集範囲の制御

- **参照**: `shift_assignments` の SELECT ポリシーは `using (true)`（全ログインユーザーが全員分）。
  調整中でも変えない。
- **書き込み**: `shift_assignments_self_draft_{insert,update,delete}` ポリシー（**本人 かつ 調整中の月**）。
  管理者は既存の `shift_assignments_admin`（ALL/`is_admin()`）で常に操作できる。
  リーダは `shift_assignments_leader`（ALL/`is_leader()`・対象は在籍中の非管理者。2026-09-30）で常に操作できる。
- サーバーアクションの `canEditShift()` は**画面に分かりやすい理由を返すためのもの**で、
  最終的な担保は RLS。
- 画面側は `editableEmployeeId` prop で制御する。調整中の従業員画面では自分以外の行を
  読み取り専用（枠ボタンを淡色・操作不可）にして表示する。**行自体は隠さない**
  （誰がどの枠を希望しているかが見えることが調整の助けになるため）。

> ※初版（2026-07-27）では調整中に他人の希望を隠す実装にしていたが、同日中に
> 「ぶつかりが見えたほうが当人同士で調整できる」との判断で**表示は全員分**に変更した。
> このとき `get_shift_status()` に入れていた絞り込みも外している。

### 13.3.1 🔒 従業員によるロック（変更不可。2026-08-02追加）

**従業員本人が自分の予定に「変更不可」のロックをかけられる。ロックされた日は
管理者・リーダであってもシフトを追加・変更・削除できない**（本人が外すまで。**確定モードになった後も有効**）。
リーダも他人のロックは解除できない（2026-09-30。`shift_assignments_leader` に同じ条件を入れている）。

- **2つの意味を1つの仕組みで表す**（どちらもロックの有無だけで表現できる）:
  - ロックのみ（枠なし）＝「**この日は勤務不可**」→ 管理者がシフトを入れられない
  - ロック＋枠あり＝「**このシフト希望は変更不可**」→ 管理者が枠を動かせない
- **専用テーブル `shift_locks(employee_id, work_date)`**。`shift_assignments` に
  フラグを持たせなかったのは、`slot` が NOT NULL のため**「勤務不可（シフトなし）」を
  表現できない**から。別テーブルなら枠の有無に関わらずロックを保持できる。
- **解除できるのは本人だけ。管理者は解除できない**（2026-08-02にオーナー判断）。
  管理者が外せると「独断で変更させない」という趣旨が成立しないため。
  RLS の `shift_locks_self_insert` / `_self_delete`（`employee_id = current_employee_id()`）で担保。
- **強制は RLS で行う**。`shift_assignments_admin` を
  `is_admin() and not is_shift_locked(employee_id, work_date)` に変更した。
  - 🔴 **USING と WITH CHECK の両方に条件を入れること。** USING だけだと「ロック日への新規追加」を、
    WITH CHECK だけだと「ロック日の既存行の削除」を防げない。
  - `is_shift_locked(uuid, date)` は SECURITY DEFINER（他人のロック行の可読性に依存させないため）。
- **確定モードでも本人はロックを付け外しできる**（`(employee)/shifts/page.tsx` は
  `editable` を常に true・`setLock` を常に渡す）。管理者が外せない以上、本人がいつでも
  外せないと**解除手段が無くなる**ため。枠ボタン側は `canAssign`（＝`assign`/`clear` の有無）で
  別途制御し、確定モードでは押せないままにしている。
- 表示: 鍵アイコンは**単色フラットのSVG**（`LockIcon`。絵文字は使わない）で、
  **ニックネームラベルの右端に固定**する（名前の直後に置くと名前の長さで位置がばらつくため。
  ラベルを `flex` にし、名前側を `flex-1 truncate`、鍵を `shrink-0` にして右端へ寄せる）。
  - **本人の行**: 常に出る押せるトグル。**オフ＝かなり薄いグレー（`text-gray-300`。
    ひと目で「効いていない」と分かるように）/ オン＝オレンジ（`text-orange-500`）**。
    サイズは `h-5 w-5`（`h-4` だと小さくて状態が読み取りにくかった）。
  - **他の人の行（管理者を含む）**: ロック中のときだけ**黒（`text-gray-900`）**で表示
    （状態表示。押せない）。未ロック時に出すと押せるボタンに見えて紛らわしいため出さない。
  - 🔴 **オレンジ＝「自分のロック」、黒＝「他人のロック」** と色で意味を分けている。
    管理者も1人の従業員として自分の行を持つため、「自分がどこをロックしたか」を
    一覧の中から即座に見分けられるようにするのが狙い。判定は `editableEmployeeId`
    ではなく **`meId`** で行う（編集可否とロックの所有者は別概念。管理者画面では
    `editableEmployeeId` が未指定でも自分の行はオレンジにしたい）。
  - 閲覧専用パネルでは、枠が無くロックだけある人を「**勤務不可**」の行として別途表示する
    （枠一覧には現れないため気付けない）。
- **カレンダーの日付セル**: 自分がロックした日は「日」の数字の右にオレンジの鍵
  （`h-3.5 w-3.5`）を出し、月内のどこをロックしているかをひと目で確認できるようにする。
  `myLockedDates`（`locks` を `meId` で絞ったSet）で判定。スワイプ中の空白セル
  （`swipeBlank`）では出さない（日付が消えているのに鍵だけ残ると誤読を招くため）。

### 13.3.2 ✕ 希望の時間帯の衝突表示（2026-08-04追加、2026-08-05判定方法を修正）

**調整中（draft）に、同じ日・同じ枠に異なる従業員の希望が複数入っている日**は、カレンダーの
日付セル左上に**赤い「✕」**を出す。当人同士が気付いて自分で調整できるようにするのが目的。

- 判定は `collisionDates`（`ShiftSchedule.tsx`）。**「同じ日・同じ枠（A/B/C）に異なる
  employee_id が2人以上入っている」ことだけ**を見る（`work_date|slot` をキーに従業員IDの
  Set を作り、サイズが2以上なら衝突）。
- 🔴 **最初の実装（枠の時刻同士を数値比較して重なりを見る方式）は誤りだった。**
  3交代制では引き継ぎのため枠の時刻自体が意図的に重なる（例: 早番 8:00〜17:00 /
  遅番 15:00〜24:00 → 15:00〜17:00が必ず重複）。そのため「早番・遅番・深夜が1人ずつに
  バラけている日」まで衝突と誤判定していた（オーナー実機テストで発覚）。
  **枠の時刻を比較する方式には戻さないこと。** あくまで「同じ枠を取り合っているか」だけを見る。
- 変則時刻（`custom_start`/`custom_end`）は判定に使わない。同じ枠に複数人いれば、
  時刻をずらしていても「枠の取り合い」自体は起きているとみなす（シンプルさ優先）。
- 表示は `mode === "draft"` のときだけ。確定後は管理者が調整済みの前提なので出さない。
  スワイプ中（`swipeBlank`）も出さない（ロック印と同じ理由）。

### 13.4 実装ファイル

- DB: `supabase/migrations/20260727_shift_modes.sql`（`shift_modes`・`shift_period_key()`・
  `is_shift_draft()`・`shift_assignments` の書き込みポリシー）、
  `20260727_shift_draft_show_all.sql`（表示を全員分に戻す）、
  `20260802051500_shift_locks.sql`（`shift_locks`・`is_shift_locked()`・
  `shift_assignments_admin` にロック条件を追加。§13.3.1）。
- 共通: `lib/shifts.ts`（`ShiftMode`/`defaultShiftMode()`/`shiftModeLabel()`）、
  `lib/shift-data.ts`（`loadShiftData` が `mode` を返す）。
- 画面: `admin/shifts/ShiftSchedule.tsx`（見出し「シフト」＋モードバッジ〈確定=ブルー/調整中=イエロー〉。
  管理者はバッジをタップ→確認ダイアログで切替。`mode`/`canSwitchMode`/`setMode`/`editableEmployeeId` prop）。
  **枠ボタンは楽観的更新**（押した瞬間にローカル状態を書き換えてカレンダーへ反映し、保存は裏で行う。
  `useTransition` だとサーバーの再レンダー完了まで反映されず約1秒待たされるため）。
  保存中はサーバー props からの同期を見送り、未反映の操作が消えてちらつくのを防ぐ、
  `admin/page.tsx`（管理者）、`(employee)/shifts/page.tsx`（従業員）。
- アクション: `admin/shifts/actions.ts`（`canEditShift()`/`setShiftMode()`。`assignShift`/`clearShift` は
  管理者専用から「管理者 or 調整中の本人」に緩和。2026-09-30 にリーダを追加し、`setShiftMode()` もリーダ可）。
- テスト: `lib/shifts.test.ts`（既定モードの判定）。

---

## 14. 勤務表の登録・修正履歴（作成者/更新者）（2026-08-23追加）

勤務表の日別編集枠（`EntryForm`。従業員/管理者の勤務表画面で共通）の一番下に、その日の勤務実績を
「いつ・誰が登録し、いつ・誰が最後に修正したか」を表示する。管理者が代理入力・QR打刻・従業員本人
入力のいずれで記録された勤務実績かを見分けられるようにするのが目的。

### 14.1 スキーマ・トリガー
- `work_entries` に `created_by`/`updated_by`（ともに `employees.id` への FK・NULL許容）を追加
  （`20260823000000_work_entries_audit_fields.sql`）。
- アプリ側は毎回の保存で **`updated_by` に操作者の `employees.id` を渡すだけ**でよい。`created_by` の
  確定はトリガー `work_entries_audit`（`set_work_entry_audit()`）が担う:
  - INSERT時: `created_by` が未指定なら `updated_by` の値で補完する。
  - UPDATE時: `created_by` は常に既存値（`old.created_by`）で上書きし、クライアントからの値は無視する
    （＝登録者は最初の1回で固定され、以後の修正では変わらない）。
- **既存データ（本機能追加より前の行）は `created_by`/`updated_by` とも `NULL`**。過去の登録・修正の
  行為者を遡って特定する手段は無いため、画面側は該当欄を空表示にする（バグではない）。

### 14.2 表示名の解決
- 従業員は自分以外の `employees` 行を直接 SELECT できない（RLS）ため、`created_by`/`updated_by` が
  自分以外のid（例: 管理者が代理保存した行を本人が見るケース）だと素の埋め込みJOINでは名前が
  引けない。これを避けるため `get_employee_names(uuid[])`（SECURITY DEFINER、§3参照）で
  ニックネーム優先の表示名だけを横断解決する。
- 呼び出し元: `(employee)/timesheet/page.tsx` と `admin/timesheet/page.tsx` がそれぞれ、取得した
  月内エントリの `created_by`/`updated_by` の重複除去済みidリストを1回のRPCにまとめて渡し、
  `Map<id, display_name>` を作って各行にマージする（月ごとに最大でも数件のidなのでN+1にはならない）。

### 14.3 書き込み経路（3箇所すべてで `updated_by` を設定）
- 従業員本人の保存: `(employee)/timesheet/actions.ts` の `upsertWorkEntry` → `updated_by: employee.id`。
- 管理者代理の保存: `admin/timesheet/actions.ts` の `adminUpsertWorkEntry` → `updated_by: admin.id`
  （`employeeId`＝対象従業員ではなく、操作した**管理者自身**のidを入れる点に注意）。
- QR打刻: `clock/actions.ts` の `punchClock`（出勤時のupsert・退勤時のupdateの両方）→
  `updated_by: employee.id`（打刻した本人）。

### 14.4 UI
- `(employee)/timesheet/ui.tsx` の `EntryForm` 最下部、**削除/更新ボタンと同じ行**に
  「登録: 日時 氏名」「修正: 日時 氏名」を2行の小さい文字（`text-[11px]`）で表示し、
  `mr-auto` でボタン列と反対側（左）に寄せる。ボタン行と別に枠を伸ばさない配置にしている
  （最初の実装ではボタン行の下に独立ブロックを置いていたが、枠が縦に伸びる指摘を受け統合した）。
  既存レコード（`entry`）がある日のみ表示。日時は `formatDateTimeJa()`（Asia/Tokyo・年/月/日 時:分）。
- 削除ボタンはテキスト「削除」からゴミ箱アイコン（`TrashIcon`。`admin/nav.tsx` のフラットSVGアイコンと
  同じ様式・`currentColor`）に変更。

### 14.5 補足: デプロイ時の注意
本機能をデプロイした際、**変更をコミットせずに `npm run deploy`** したため PWA の更新バナーが
出ない事象が発生した（原因・詳細は「5. デプロイ / 運用 > PWA / 自動更新」の教訓ボックス参照）。
コミット→デプロイの順序を必ず守ること。

---

## 15. 税理士向けメールの拡充（PDF添付・宛名2行・テスト送信・責任者名署名）（2026-08-25追加）

オーナーからの一連の依頼で、税理士向けメール（`admin/report/actions.ts` の `sendTaxReport` /
新設 `sendTaxReportTest`）を大幅に拡充した。

### 15.1 宛名の2行対応
- `tax_accountant_name`（設定画面）を1行の`<input>`から**2行の`<textarea>`**に変更。1行目=事務所名、
  2行目=氏名という運用を想定（改行込みの文字列としてそのまま `app_settings` に保存する）。
- `lib/email.ts` の `buildTaxGreetingLines(taxName): string[]` が宛名行を組み立てる:
  未設定→`["税理士 御中"]`、1行のみ→`["(氏名) 様"]`（後方互換）、2行以上→最終行にだけ「様」を付け、
  それ以外の行はそのまま返す。メール本文には配列をそのまま展開（`...buildTaxGreetingLines(taxName)`）
  して複数行として差し込む。

### 15.2 設定画面「テスト送信」機能
- `/admin/settings` の「メール設定」直下に新設。締め処理を待たず、**当月の現時点情報**
  （`calculatePeriodPayroll(currentPeriod(), {ignoreIncomplete:true})`。`/admin/close` の
  プレビューと同じ方式）でテスト送信できる。テスト送信先を指定でき、件名の冒頭に
  「【テスト送信】」が付く。締め処理（`payslips`確定）は一切行わない。
- 実装は `sendTaxReportTest(testEmail, data, pdf?)`（`admin/report/actions.ts`）。本番送信
  （`sendTaxReport`）と共通の `ReportData`/添付ロジックを使うため、文面・添付ファイルの構成が
  実際の送信内容と一致する（テストの意味が保てる）。
- **2026-10-26 月度を選べるようにした**（オーナー依頼）: 「対象の月度」で当月度から過去12か月を選ぶ
  （名前に「入力受付中/締め済み/支払済み」を付ける。`settings/page.tsx`）。`previewTaxReportTestRows(periodKey)`。
  - 入力受付中: 上記のとおり現時点の情報（退勤未入力の日は除外・立替精算なし）。本文に「締め前の現時点情報です」。
  - 締め済み・支払済み: CSVは本番と同じ確定明細（`loadReport`）、PDFの表は締め画面と同じ計算（立替精算あり）。
  - 呼び出しは `sendTaxReportTest(testEmail, data, { draft, pdfBase64 })`。送信元のCCは付けない（15.8）。

### 15.3 PDF添付（2026-08-28に撤回 → 2026-10-10に再追加）
**2026-10-10 再追加**: 締め画面の「税理士」送信で、CSVに加えて **「PDF」ボタンと同じ明細一覧
（`id="payslip-report"`）のPDF** `payroll_YYYY-MM.pdf` を添付する。
- 解像度はダウンロード用と同じ `scale:2`（**落とさない**のが前回の教訓）。容量はページ画像を
  JPEG(0.92)で埋め込んで抑える（`captureElementToPdfBlob(el, { jpeg: true })`。PNGは無圧縮で数MBになる）。
- ブラウザで作ったPDFを `blobToBase64()` で送信アクション `sendTaxReport(data, note, pdfBase64)` に渡す。
  サーバーは先頭 `JVBERi`(=%PDF)・Base64文字種・上限400万文字を確認し、`smtp.ts` の
  `MailAttachment.encoding:"base64"`（Base64化済みバイナリをそのまま使う）で添付する。
- PDFの作成に失敗したら送信しない（CSVだけ黙って送るとPDF欠落に気づけないため）。
- `wrap76()` は大きな添付でもCPUを食わないよう正規表現から slice に変更（Workers Free のCPU上限対策）。
- **2026-10-26 テスト送信にもPDFを添付**（オーナー依頼）: 設定画面には明細一覧が無いので、締め画面の表を
  共通部品 `admin/close/payslip-report.tsx` の `PayslipReport` に切り出し、テスト送信の時だけ画面外に
  描画して同じ `captureReportPdfBase64()` で撮る（`payroll_YYYY-MM_test.pdf`）。表の元データは
  `previewTaxReportTestRows()` が返す `payrolls`（CSVと同じ1回の計算。サーバーの処理は増やさない）。
  テスト送信は立替精算を乗せないので、表も立替なし・⚠️（予定との不一致）なし・明細PDFボタンの列なし。
  PDFが作れなければ本番と同じく送らない。

以下は2026-08-28の撤回時の記録。

一時期、CSVに加えて支給一覧のPDFも添付していた（実装内容は下記「実装していた内容(参考)」）。
**オーナー確認の結果、添付PDFの解像度が粗く（にじんで見える）実用に耐えないと判断され撤回**。
現在は**CSVのみ**を添付する（元の挙動）。`admin/report/PdfReportTable.tsx`・
`admin/report/pdf-attachment.tsx` は削除、`sendTaxReport`/`sendTaxReportTest` から `pdf` 引数を
除去、`smtp.ts` の `MailAttachment.encoding`（バイナリ添付用に追加していたもの）も未使用になった
ため削除した。`src/lib/pdf-capture.ts` の `captureElementToPdfBlob()` 自体（ダウンロード用PDF
ボタンが使う）は影響なし。**再実装する場合は、この解像度問題（下記参照）を先に解消すること。**

- **解像度が粗かった理由**: 添付用だけ `html2canvas` の `scale` を（ダウンロード用の既定`2`から）
  `1`に落として軽量化していた（15.4のCloudflare Workers Freeプランのリソース上限対策）。
  画質と軽量化はトレードオフで、今回は画質を優先して機能ごと撤回する判断になった。
  再実装するなら、`scale`を上げつつ他の手段（例: JPEG圧縮、PDF側でのダウンサンプリング調整、
  有料プランへの移行でCPU時間上限を緩和 等）でリソース制約と両立させる必要がある。

<details>
<summary>実装していた内容(参考。現在は削除済み)</summary>

- PDF生成はブラウザ側（`html2canvas-pro` + `jsPDF`）でしか行えない（Cloudflare Workers サーバー
  側にはDOM/canvasが無い）ため、既存の「PDFダウンロード」ボタン（`DownloadPdfButton`）と同じ
  キャプチャロジックを `src/lib/pdf-capture.ts` に切り出し、`captureElementToPdfBlob()`
  （DOM要素→PDF Blob）・`blobToBase64()`・`renderAndCapturePdfBase64()`（Reactコンポーネントを
  画面外に一時マウント→キャプチャ→アンマウント。`createRoot` を使用）として共通化していた。
- 添付PDFの中身は `admin/report/PdfReportTable.tsx`（常に `position:fixed; left:-10000px` で
  画面外に配置。CSV=`buildCsv()`と同じ列構成）。送信直前に `previewTaxReportRows(periodKey)` /
  `previewTaxReportTestRows()` で取得した行データを描画→キャプチャ→base64化し、`sendTaxReport`/
  `sendTaxReportTest` の引数として渡していた（`pdf?: { base64, filename }`）。PDF作成に失敗しても
  `undefined` を返してCSVのみで送信を続行するフォールバックがあった。
- バイナリ添付は `smtp.ts` の `b64()`（UTF-8前提）に通すと1バイト超の値がずれてPDFが壊れるため、
  `MailAttachment` に `encoding?: "utf8" | "base64"` を追加し、`"base64"` 指定時はブラウザ側で
  作った base64 文字列をそのままMIMEパートに使う経路を分けていた。

</details>

### 15.4 🔴 障害: Cloudflare Workers Freeプランのリソース上限でテスト送信がエラー画面に
PDF添付を実装した直後、テスト送信を実行すると「This page couldn't load / A server error occurred」
という汎用エラー画面になる不具合が発生した（オーナー報告・2026-08-25）。

- **調査**: `activity_logs` を確認すると該当のメール送信は**成功として記録されていた**
  （実際にメールも届いていた）。つまりSMTP送信自体は完走しているのに、Workerがレスポンスを返す
  前後で失敗していた。`wrangler.jsonc` のコメントに残っていた過去のError 1102（全員一斉配信での
  CPU時間超過）の記録から、**本アプリはCloudflare Workers Freeプラン（CPU時間の既定上限10ms、
  サブリクエスト数にも上限あり）**で動いていることを確認。
- **原因**: PDF添付の実装が、送信直前のプレビュー取得（`previewTaxReportRows`/`previewTaxReportTestRows`。
  重いDB問い合わせ`calculatePeriodPayroll`/`loadReport`を含む）と、送信アクション本体
  （`sendTaxReport`/`sendTaxReportTest`）の**両方で同じ重い問い合わせを別々に実行**していた。
  これにPDFのbase64処理・SMTPの多段ラウンドトリップが加わり、Freeプランのリソース上限に触れて
  リクエストごと失敗していたとみられる。
- **対応**: `previewTaxReportRows`/`previewTaxReportTestRows` が返す `ReportData`
  （`periodLabel`/`companyName`/`rows`/`periodStart`/`periodEnd`/`paymentDate`/`periodKey`）を
  そのまま `sendTaxReport`/`sendTaxReportTest` の引数として渡す設計に変更し、**DB問い合わせは
  1回だけ**で完結するようにした（呼び出し元は `preview.ok` を先にチェックしてから使う）。
  あわせて当時は15.3のとおり添付PDFの `scale` を1に下げ、処理量そのものも減らしていたが、
  **PDF添付自体は後日撤回済み**（15.3参照）。DB問い合わせを1回にまとめる設計だけは、今もCSV
  単独送信のまま有効な対策として残している。
- **教訓**: このアプリでサーバーアクションに機能を追加する際は、**「プレビュー取得」と「本番実行」を
  分けるパターンで同じ重い問い合わせを2回書かない**こと。Freeプランはリクエストあたりの余裕が
  非常に小さく、DB問い合わせ・添付ファイルのエンコード等が二重になるだけで丸ごと失敗しうる。

### 15.5 CSV「課税対象額」列
- CSV（`buildCsv`）に**「課税対象額」列を「総支給額」の直後**に追加（給与明細画面の表と同じ並び）。
  `payslips` テーブルに `taxable_amount` 列は無いため、`loadReport()` で
  `base_pay + night_pay + overtime_pay + lunch_total`（`payroll.ts` の課税対象額の計算式と同じ。
  交通費は非課税のため含めない）から算出して付与している。

### 15.6 総支給額0円の人はCSV出力対象外
`buildCsv` の入口で `gross_pay !== 0` の行だけにフィルタしてから本文・合計行を組み立てる
（合計欄の人数・金額も除外後の値になる）。**給与明細画面（`/admin/close` の表）は従来どおり
0円の人も表示したまま**（出力対象外なのはCSVのみ）。

### 15.7 責任者名（設定）・メール文言
- 設定画面「メール設定」に **責任者名**（`app_settings.manager_name`）を会社名の直下に追加。
  `lib/email.ts` の `getManagerName()` で取得（未設定なら空文字）。
- 税理士向けメール本文の書き出しを `${会社名}の${期間ラベル}　給与支給一覧をお送りします。`
  （全角スペース区切り）に変更。
- 本文末尾の署名を `会社名` 単独から **`会社名　責任者名`**（`buildSignatureLine()`。責任者名未設定
  なら会社名のみ）に変更。
- **署名の直後に空行を追加**（`lines.push("", 署名, "")`）: 空行が無いと一部メールクライアント
  （Gmailアプリ等）で添付ファイルのプレビューカードが署名行の右側に食い込んで表示が崩れる
  （オーナー報告・スクリーンショットで確認）。`sendTaxReport`/`sendTaxReportTest` 両方に適用。

### 15.8 送信元をCCに入れる（2026-10-26追加）
- 締め画面からの本番送信（`sendTaxReport`）は、**送信元アドレス（設定の `gmail_user`。現在 oominami2026@gmail.com）を CC** に
  入れる（オーナー依頼。税理士へ送った内容を送信元の受信箱にも残す）。テスト送信では入れない。
- `sendMail({ ccSender: true })`（`lib/email.ts`）。送信元はもともと `sendMail` の中で取得しているので、DB問い合わせは増えない。
  操作ログの「メール送信」に `(CC: …)` が残る。

### 15.9 税理士の宛先を複数に（2026-10-26追加）
- 設定の「税理士のメールアドレス」は**カンマ区切りで複数可**（全角カンマ・読点・改行・空白も区切りとして受け付け、
  保存時に「, 」区切りにそろえる。1件ずつ形式を確認し、誤りがあればそのアドレスを示して保存しない）。`lib/email-list.ts`。
- 送信は**全員を To に並べた1通**（お互いのアドレスが見える）。`getTaxEmails()` → `sendMail({ to: string[] })` →
  `smtpSendMail` が宛先ごとに `RCPT TO`。To に入っている宛先は CC に重ねない。
- 入力欄は複数のアドレスが折り返して見えるよう textarea(2行)。パソコンでは氏名 2 : 宛先 3 の幅、スマホでは全幅。

## 16. 起動時スプラッシュ・空白画面の短縮（2026-08-26追加）
オーナー報告「久しぶりにアプリを開くと数秒間真っ白になる」への対応。実機の画面録画を
フレーム単位で確認しながら段階的に対応した。詳細な経緯は`docs/handover.md`「起動時の白画面・
ロゴのチラつき調査と対応」参照。

### 16.1 共通`Splash`コンポーネント（2026-09-02更新: 起動時のみに限定）
- `src/app/Splash.tsx`: ロゴ（2026-11-05 から data URI。§16.4）+ アプリ名 + スピナーを、ネイビー（`#152449`）背景の
  `fixed inset-0`（全画面固定）で表示する共通部品。**`src/app/loading.tsx`（ルート）専用**とし、
  アプリ起動直後（ログイン判定・初回データ取得中）にのみ表示する。
- `src/app/admin/loading.tsx`・`src/app/(employee)/loading.tsx`は、メニュー間のページ遷移のたびに
  発火するSuspenseフォールバックのため、`Splash`ではなく**軽量なインラインスピナー**
  （`py-24`で中央寄せした小さい回転インジケーターのみ、ロゴなし）を表示する。
- 🔵 **旧経緯（2026-08-26〜2026-09-02の間は全箇所で`Splash`を使っていた）**: 当初、起動直後に
  ①layout側の認証待ち（root用の見た目）→②page側のデータ取得待ち（page用の見た目）と異なる
  2つのSuspense境界が続けて発火してロゴの大きさ・位置が変わる「チラつき」が実機で確認されたため、
  一時的に3箇所すべてを同じ全画面`Splash`に統一していた。しかしその結果、**通常のメニュー遷移でも
  毎回全画面ロゴが出て画面が遅く感じる**とオーナーから指摘があり（2026-09-02）、admin/(employee)側は
  `540738c`時点の軽量スピナーに戻した。起動直後のチラつきより体感速度を優先する判断。
  **このコンポーネントに再度手を入れる際は、「起動時のロゴは1回だけ・メニュー遷移は軽量スピナーのみ」
  の使い分けを崩さないこと**（全箇所を同じ`Splash`に統一するとこの体感速度の問題が再発する）。

### 16.2 なぜ`loading.tsx`だけでは起動直後の空白を防げないか
- Next.js の `loading.tsx` は、**同じセグメントの`layout.tsx`自体の待ち時間はカバーしない**
  （`page.tsx`と、その下の子だけをSuspenseでラップする）。`admin/layout.tsx`・
  `(employee)/layout.tsx`はどちらも`requireAdmin()`/`requireEmployee()`で認証確認・DB問い合わせを
  行っているが、これらのlayout自身の待ち時間をカバーするのは**親セグメント（ルート）の
  `loading.tsx`**になる。そのため`src/app/loading.tsx`（ルート）を新設していなかった時期は、
  layoutの認証確認中は本当に何も表示されない空白になっていた。
- **`redirect()`を呼ぶページは、その待ち時間を`loading.tsx`で一切カバーできない**（構造上の制約）。
  HTTPリダイレクトはボディを送れないため、Next.jsは`redirect()`を呼ぶ可能性がある非同期
  Server Componentの実行を**完全に完了させてから**でなければストリーミングを開始できない。
  旧`src/app/page.tsx`（"/"）は`auth.getUser()`+`employees`問い合わせの後に必ず`redirect()`を
  呼ぶ構造だったため、ここでの待ち時間はどんなローディングUIを足しても表示できなかった。

### 16.3 middlewareでの二重問い合わせ解消（2026-08-26）
- 画面録画で確認したところ、**認証済みユーザーが"/"（PWAの`start_url`）を開くたびに、
  `middleware.ts`と`src/app/page.tsx`の両方で`auth.getUser()`が実行され、さらに`page.tsx`側で
  `employees.is_admin`の問い合わせも行っていた**（`middleware.ts`は元々全ページで
  `auth.getUser()`を実行しセッションをrefreshする役割だったため、`page.tsx`側の同じ確認は
  完全な重複だった）。この重複区間は前段16.2のとおりローディングUIで一切カバーできないため、
  そのまま体感の空白時間になっていた。
- **対応**: `src/lib/supabase/middleware.ts`の`updateSession()`に、`user`が存在し
  `pathname === "/"`のときは`employees.is_admin`まで問い合わせて`/admin`または`/timesheet`へ
  直接`NextResponse.redirect()`する分岐を追加。これにより`page.tsx`側での再確認が不要になり
  （認証済みユーザーは常にmiddleware側で先に振り分けられるため`page.tsx`のロジックは実質
  到達しなくなる。未認証ユーザー向けの元のロジックは`page.tsx`にそのまま残置＝保険）、
  問い合わせ回数を3回→2回に削減した。
- **既知の限界（これ以上は現状据え置き。オーナー合意・2026-08-26）**: 上記の対応後も、
  **Cloudflare Workers Freeプランのコールドスタート＋Supabaseとの通信**そのものにかかる
  数百ms〜数秒はローディングUIでは短縮できない（middlewareはReactのレンダリング開始前に
  動くため、ここでも`Splash`は出せない）。さらに縮めるには`middleware.ts`の`auth.getUser()`
  （毎回Supabaseに通信してJWTを検証している）を、非対称鍵によるJWTのローカル検証
  （`getClaims()`)に置き換える案があるが、Supabase側の署名鍵方式の変更を伴う認証まわりの
  変更のため、着手前に影響範囲を確認すること。オーナーへは「これ以上はアプリ側のUI実装では
  縮められない領域」と説明し、現状で区切ることに合意済み。

### 16.4 起動の待ち時間の再短縮と起動ロゴの復活（2026-11-05）
オーナー報告「起動時の白い画面が長くなった気がする」「起動ロゴが効いていない」への対応。
- **起動ロゴが出ていなかった原因**: `Splash` のロゴ `/logo.svg` は中身が 2000px の PNG を埋め込んだ
  **約 390KB** の SVG で、しかも `cache-control: max-age=0, must-revalidate`。ルートの `loading.tsx`
  が出ている短い間に画像が間に合わず、白い丸だけが点滅していた。ファビコン `src/app/icon.svg` も同じ
  390KB で、起動のたびに読み込まれていた。
  - 対応: `scripts/generate-icons.mjs` で 240px・約 9KB の PNG を作り、`Splash` は **data URI で埋め込み**
    (`src/app/splash-logo.ts`。生成物なので手で直さない)、ヘッダーのロゴ・`/install` は
    `public/logo-240.png`、ファビコンは `src/app/icon.png` にした。`logo.svg` は元画像として残すが画面では使わない。
    ロゴを差し替えたら `logo.svg` を置き換えて `node scripts/generate-icons.mjs` を実行する。
- **白い画面が長くなっていた原因と対応**(どれも React の描画が始まる前の区間で、ローディング表示を出せない):
  1. **Service Worker の fetch**(2026-10-14 の復帰画面で、画面の読み込みを受けるようになった)。
     fetch を受ける SW は「SW の起動 → 読み込み開始」と直列になる。→ **ナビゲーションプリロード**を
     有効にした(`activate` で `navigationPreload.enable()`、fetch で `event.preloadResponse` を使う)。
     経費管理の `scripts/generate-sw.mjs` にも同じものを入れた(2026-11-05。経費は起動ロゴ `src/app/loading.tsx` も新設)。
  2. **middleware の `auth.getUser()`**(画面を開くたびに Supabase Auth へ問い合わせ。起動時は "/" と
     "/admin" の2回)。→ **`auth.getClaims()`**(署名をその場で検証)に置き換えた。署名鍵は ES256
     (`/auth/v1/.well-known/jwks.json` で確認。Supabase 側の設定変更は不要)。鍵が HS256 のときは
     getClaims が自動で getUser に切り替わる。middleware は振り分けだけで、守りは RLS と各画面の
     `requireEmployee`(こちらは getUser のまま)。
  3. **"/" の振り分けの `employees.is_admin` 問い合わせ**。→ 結果を Cookie `oom_home`
     (`ユーザーID:admin|staff`、7日)に覚え、2回目から問い合わせない。管理者でなくなった人は
     `requireAdmin` が `/timesheet` へ移すので安全。管理者になった人は最長7日、起動先が勤務表のまま。
  4. **リダイレクトの応答にトークン更新の Cookie が載っていなかった**(久しぶりに開くと "/" でトークンを
     更新しても捨てられ、"/admin" でもう一度更新していた)。→ `withDeviceCookies` で `supabaseResponse`
     の Cookie をリダイレクトにも写す。
  5. **`requireEmployee` が layout と page で2回ずつ** getUser + employees を問い合わせていた。→ React の
     `cache()` で1回の読み込みの中では使い回す。
- iPhone のホーム画面アプリは、最初の HTML が届くまで OS が白い画面を出す(`apple-touch-startup-image`
  を機種ごとに用意すれば変えられるが、ホーム画面に追加し直さないと効かず、機種ごとの画像が多いため見送り)。

---

## 17. 昼食補助費の従業員別管理・当日上書き（2026-09-02追加）

**背景**: 「特定の人・日だけ昼食補助を除外したい（現物支給の日など）」「特定の人だけ試用期間中は
昼食補助を除外したい」という要望に対応するため、それまで全社共通の定額（`allowance_settings`。
勤務日数×定額）だった昼食補助を、**時給と同じ「従業員ごとの適用開始日つき履歴」**に一本化し、
さらに**当日だけの上書き**を勤務表に追加した。

### 17.1 スキーマ
- `lunch_allowance_rates`（新設。`wage_rates`と完全に同形）: `employee_id, lunch_allowance, effective_from`。
  0円を許容（CHECK制約 `>=0`）。`unique(employee_id, effective_from)`。RLSは`wage_rates`と同じ
  （管理者=ALL、本人=SELECTのみ）。
- `allowance_settings`（全社共通の定額。旧実装）は**廃止（DROP TABLE）**。移行マイグレーション
  （`20260902000000_lunch_allowance_per_employee.sql`）で、廃止前の履歴行を**全従業員（非管理者）に
  複製**してから削除しており、既存の給与計算結果には影響しない。
- `work_entries`に**当日だけの上書き列**を3つ追加: `lunch_change_amount`（その日の最終金額。**差分では
  なく上書き後の絶対額**。null=上書きなし）、`lunch_change_reason_type`（`in_kind`=現物支給 /
  `other`=その他）、`lunch_change_reason_note`（`other`時の自由入力理由）。DBのCHECK制約で
  「金額があれば理由区分も必須」「理由区分が`other`なら自由入力も必須（空文字不可）」を強制。

### 17.2 給与計算（`lib/payroll.ts` / `lib/payroll-data.ts` / `lib/daily-report.ts` / `admin/close/actions.ts`）
- `computePayslip()`の`allowances`パラメータ（`Allowance[]`・期間末日1回だけ参照）を廃止し、
  `lunchRates: LunchRate[]`（`wage_rates`と同じ`effectiveAt()`パターン）に置き換え。**勤務日ごとの
  ループ内で**、その日時点で有効な`lunch_allowance`を求め、`work_entries.lunch_change_amount`が
  非nullならそちらを優先する（`base ?? override`ではなく`override ?? base`。上書きは絶対額）。
  以前は「期間末時点の1レートを勤務日数倍」だったため、**月度途中で昼食補助額が変わった場合の
  計算精度も同時に改善**された（時給の値上げ対応と同じ扱いになった）。
- 同じロジック（従業員別レート＋当日上書き）を`lib/daily-report.ts`（日別実績・日当レポート）と
  `admin/close/actions.ts`の`emailPayslips`（給与明細メールの日別明細）にも展開し、3箇所の計算方法を
  完全に一致させた（月次給与計算と日別レポートの数字を一致させる既存方針の継続）。
- `payroll.test.ts`に「当日上書きで除外（0円）」「試用期間中は0円→終了後は通常額」のテストを追加
  （既存の`allowances`フィクスチャは`lunchRates`にリネーム）。

### 17.3 従業員画面（`admin/employees/`）
- 登録フォーム・詳細編集パネルとも、**時給欄の直後に昼食補助額欄**を追加（必須・0円可・初期値ブランク）。
  新規登録は時給・税区分と同じ`effective_from`を共有して`lunch_allowance_rates`にも1行挿入する。
- 詳細編集パネルは`WageHistory`と同じフォーマットの`LunchHistory`コンポーネントを新設し、
  `updateLunchAllowance`/`editLunchAllowanceRate`/`deleteLunchAllowanceRate`（`admin/employees/actions.ts`。
  `updateWage`/`editWageRate`/`deleteWageRate`と同一パターン）で履歴のCRUDを行う。
- **区切り線（2026-09-02、オーナー指摘を受けて2段階で調整）**: 当初は履歴セクション全体の上を
  薄い`border-gray-100`のままにしていたが分かりにくいとの指摘で`border-t-2 border-dashed
  border-gray-300`に強化。あわせて、時給履歴と昼食補助額履歴は`md:grid-cols-2`で**PCは横並び・
  モバイルは縦積み**になるため、モバイルでの視認性のために**`md:hidden`の区切り線をグリッド内に
  追加**（`display:none`要素はCSS Gridのレイアウトに参加しないため、PC側の2カラム配置には影響しない）。
  {時給+昼食補助額}のグループと税区分の間も同じ太さの区切り線で分けている。

### 17.4 勤務表画面（`(employee)/timesheet/` と `admin/timesheet/`。`TimesheetCalendar`/`EntryForm`共用）
- 交通費フィールドセットの下に**昼食費フィールドセット**を追加。**「本来の昼食補助費」は常に表示のみ**
  （`effectiveAt(lunchRates, date)`で当日時点の従業員別レートを算出。編集不可）。
- **当日の変更金額・理由の入力は管理者のみ**（`adminMode`。従業員本人の画面では入力欄自体を
  レンダリングしない＝フォーム送信時にキーごと存在しないため、悪意ある直接呼び出しでもサーバー側の
  `entrySchema`はこれらを任意項目として無視するだけで書き込まれない）。理由は「現物支給」固定選択 /
  「その他:（自由入力）」のラジオ。**変更金額を入力した場合のみ理由の選択を`required`にする**（ネイティブ
  のラジオグループ必須制約。金額が空欄なら理由は不要）、「その他」を選ぶと自由入力欄が現れ`required`に
  なる（いずれもReact状態で`required`属性を動的に切り替え、ブラウザの標準バリデーションに任せている。
  交通費フィールドの`setCustomValidity`方式とは異なり追加のJS検証関数は不要だった）。
- 従業員本人の画面では、既に上書きが入っている日は「管理者により変更されています: ¥N（理由: …）」と
  読み取り専用で表示するのみ（透明性のため。編集はできない）。
- 保存経路: `(employee)/timesheet/actions.ts`の`upsertWorkEntry`（従業員本人）は昼食費の3列を
  **一切書き込まない**（Supabaseの`upsert`はペイロードに存在しない列をON CONFLICT時のSET句にも
  含めないため、既存の管理者設定の上書きが従業員の保存操作で消えることはない）。
  `admin/timesheet/actions.ts`の`adminUpsertWorkEntry`のみ3列を書き込み、金額が未入力(undefined)なら
  `null`で明示的に上書きを解除する。
- 新規日への既定値引き継ぎ（`lastDefaults`）には昼食費の上書きを含めない（前日の例外的な変更が
  無関係な別日に誤って引き継がれないようにするため）。

### 17.5 実装ファイル
`supabase/migrations/20260902000000_lunch_allowance_per_employee.sql` /
`src/lib/payroll.ts` / `src/lib/payroll-data.ts` / `src/lib/daily-report.ts` /
`src/app/admin/close/actions.ts`（`emailPayslips`） /
`src/app/admin/employees/{page,ui,actions}.tsx` /
`src/app/(employee)/timesheet/{page,ui,schema,actions}.tsx` /
`src/app/admin/timesheet/{page,actions}.tsx` /
`src/app/admin/settings/{page,ui,actions}.tsx`（全社共通設定`LunchAllowanceForm`/`updateLunchAllowance`
※旧・全社共通版を削除）。

### 17.6 日別画面での当日変更の可視化（2026-09-04追加）
**背景**: 日別画面（§11）の一覧表だけを見ても、その日の昼食補助額が通常どおりなのか当日だけ上書き
されたもの（現物支給など）なのか区別できず、変更理由を確認するには勤務表画面まで開く必要があった。
「日別画面の一覧表で変更箇所に気付けるようにしたい」というオーナー要望に対応。

- 日別画面（`admin/daily`・従業員用`/daily`。両者は`DailyReportView`（`admin/daily/report-view.tsx`）を
  共用しているため1箇所の修正で両画面に反映される）の昼食補助セルに、その行の`work_entries.lunch_change_amount`
  が非nullの日だけ⚠️マークを表示する。タップ/クリックで理由（`in_kind`=現物支給／`other`=その他+自由入力。
  ラベルは勤務表画面§17.4と同じ`LUNCH_REASON_LABELS`）を吹き出しで表示する。従業員・管理者どちらの画面でも
  同じ挙動で、読み取り専用（編集はできない。§17.4の「透明性のための表示のみ」方針を踏襲）。
- `lib/daily-report.ts`の`DailyRow`に`lunchOverridden`（真偽値）・`lunchReasonType`・`lunchReasonNote`を追加。
  entriesクエリに`lunch_change_reason_type`/`lunch_change_reason_note`を追加取得し、`lunch_change_amount`が
  非nullの行だけこれらを設定する（DBのCHECK制約により金額があれば理由区分は必ず入っている）。
  退勤未入力等でエラー表示になる行（列自体をまとめてcolSpanで潰す行）は対象外。
- 吹き出し本体は`admin/daily/ui.tsx`の`LunchReasonBadge`（新規クライアントコンポーネント）。日別画面の
  テーブルは横スクロールする`overflow-x-auto`の中にあるため、`absolute`ではなく**`position: fixed`で
  クリック位置（`getBoundingClientRect()`）を起点に描画**し、スクロールコンテナによるクリップを回避
  （画面幅からはみ出さないよう左位置をクランプ）。透明な全画面オーバーレイを重ねて外側タップで閉じる。
- 実装ファイル: `src/lib/daily-report.ts` / `src/app/admin/daily/{report-view,ui}.tsx`。

## 18. 締め画面：月度途中で時給が変わった場合の明細行分割（2026-09-01追加）

**背景**: 月の途中で時給が変わった（昇給など）従業員がいても、締め画面の明細表は期間末時点の1つの時給だけで
基本給・深夜手当・残業手当を表示していたため、実際の内訳と食い違って見えていた（時給変更への対応自体は
給与計算では既に日ごとに`effectiveAt()`で正しく行われており、表示だけの問題）。

- `lib/payroll.ts`の`computePayslip()`に`wage_breakdown: WageBreakdown[]`
  （`hourly_wage, work_days, total_minutes, night_minutes, overtime_minutes, base_pay, night_pay,
  overtime_pay`）を追加。勤務日を日付順に処理しながら、日ごとに有効な時給（`effectiveAt()`）でグルーピング
  して積み上げる。時給が1種類のみの期間なら要素数1になり、従来と同じ表示のまま。
- `admin/close/page.tsx`の表は`payrolls.flatMap()`に変更し、1従業員につき`wage_breakdown`の要素数ぶんの行を
  出力する。**時給に依存する列**（日数・実働・深夜・残業・時給・基本給・深夜手当・残業手当）は行ごとに
  分け、**時給に依存しない列**（氏名・交通費・昼食補助・総支給・課税対象額・所得税・前払金・差引支給）は
  `rowSpan`で人単位1つにまとめる（先頭行にのみ`rowSpan`付きで出力し、以降の行では出さない）。
- `payroll.test.ts`に月度途中で時給が変わるケースのテストを追加。
- 実装ファイル: `src/lib/payroll.ts` / `src/app/admin/close/page.tsx` / `src/lib/payroll.test.ts`。

---

## 19. シフト予定と実績の突き合わせ導線（2026-09-08追加）

シフトが赤字（予実相違）になっているのに気付いたとき、その従業員の勤務実績を最短の操作で確認できるようにする導線を2か所に追加した。

### 19.1 シフト日別パネルから勤務表へジャンプ

- シフト画面（`ShiftSchedule` の日別パネル）で、日を選ぶと出る従業員一覧の**各行の氏名の左に「勤務表」アイコン**（下部ナビの勤務表と同じカレンダー意匠）を表示。氏名タップでその従業員の勤務表へ遷移し、**シフトで見ていた日を選択済み**（入力フォームを開いた状態）にする。
- **権限による出し分け**: 管理者画面（`/admin`）は全員の行にアイコンを出し `/admin/timesheet?e=<従業員>&p=<月度>&d=<日>` へ。従業員画面（`/shifts`）は**自分の行だけ**（他人の勤務実績は見られないため）で `/timesheet?p=<月度>&d=<日>` へ。`ShiftSchedule` に `timesheetBasePath` / `timesheetSelfOnly` の2 props を追加し、各ページから渡し分ける（Server→Client 境界には文字列・真偽値だけを渡し、行ごとのリンク生成は Client 側の `timesheetHref()` で行う）。
- **日→月度キーの変換**: `lib/period.ts` に `periodKeyForDate(date)` を追加（前月26日〜当月25日の給与期間キー。26日以降は翌月度）。シフトが暦月始まり表示でも、日付そのものは一意に月度へ写せる。
- **勤務表側**: `TimesheetCalendar` に `initialDate?: string` を追加し `useState` の初期選択日に使う（`page.tsx` 側で `d` が期間内のときだけ渡す）。管理者用・従業員用の両 timesheet ページ対応。
- 実装ファイル: `src/lib/period.ts`（+ `src/lib/period.test.ts`）/ `src/app/admin/shifts/ShiftSchedule.tsx` / `src/app/admin/page.tsx` / `src/app/(employee)/shifts/page.tsx` / `src/app/(employee)/timesheet/{page,ui}.tsx` / `src/app/admin/timesheet/page.tsx`。

### 19.2 給与計算プレビューのシフト予実不一致マーク

- `admin/close/page.tsx` で `get_shift_status(period.start, period.end)` を追加取得し、`status` が **`timediff`（時刻相違）または `unplanned`（予定なしで勤務）** の日がある従業員を集合化。ただし**退勤未入力（`actual_end` が null＝「未確定」）の日は相違とはみなさず除外**する（未確定の日はまだ相違が確定していないため。松浦さんのように不一致が未確定日のみの人はマークが外れる）。
- 該当従業員は**「勤務時間」列の値の左に⚠️**を表示し、タップで `/admin/timesheet?e=<従業員>&p=<月度>` へ（その従業員を選択した状態。どの日が不一致かは勤務表の予実一覧で確認する）。
- 不一致がある月は表の左上に凡例「⚠️：勤務予定と不一致あり」を出す（既存の右肩「*印は課税対象外」はそのまま）。
- あわせて、氏名の下の未確定日の注記の文言を「`mm/ddは退勤未入力のため除外`」→「`mm/ddは未確定`」に変更（§11.7）。
- 実装ファイル: `src/app/admin/close/page.tsx`。

---

## 20. 従業員個別の給与明細PDF（支払元・印）（2026-09-11追加）

給与明細画面（`/admin/close`）から、**従業員1人分の給与明細をA4縦のPDFとして出力**できるようにした。
従来のPDF（ヘッダの「PDF」ボタン）は全員分の一覧表であり、個人に渡す明細書としては使えなかった。

### 20.1 出力ボタン（給与明細画面）

- 表の縦位置は**全列そろえて既定（中央）**にする。`align-top` は付けない（氏名列も含む）。
  PDFボタンで行が少し高くなるため、一部だけ `align-top` だと上にずれて見える（2026-09-11）。
- 一覧表に**最右列を1列追加**し、従業員ごとに「PDF」ボタンを置く（`rowSpan` で人単位に1つ。時給分割で
  行が複数になっても1ボタン）。列見出しは空（`sr-only` で「PDF出力」）。
- この列は**一覧表PDF・印刷には出さない**。`pdf-col` クラスを目印に `globals.css` の
  `body.pdf-capture-mode .pdf-capture-target .pdf-col` と `@media print` で `display:none`。
- 同じく、**⚠️（勤務予定と不一致）の印と「⚠️：勤務予定と不一致あり」の注記**も一覧表PDF・税理士への添付・印刷には
  出さない（2026-10-26 オーナー依頼。画面で確認するためのもの）。目印は `pdf-hide`（`globals.css`）。
- 計算できなかった従業員（`result` が null＝エラー行）にはボタンを出さない。エラー行の `colSpan` は
  15→16、「対象の従業員がいません」の `colSpan` は 16→17 に合わせて増やしてある（列追加のたびに要調整）。

### 20.2 プレビュー → ダウンロード / 共有（全PDFボタン共通）

- 「PDF」を押すといきなりダウンロードするのではなく、**プレビューのダイアログを開き**、そこから
  出力方法を選ぶ。**アプリ内のPDFボタンはすべてこの方式に統一**している（2026-09-11）。
  共通部品は `src/components/PdfPreviewDialog.tsx`。適用先は
  **給与明細（従業員別）/ 給与明細の一覧表 / 日別実績 / 出退勤QRコード**の4か所。
- **プレビューには「出来上がったPDFのページ画像そのもの」を出す。** 元のDOMを縮小して見せる方式だと
  「プレビューでは正しいのにPDFは崩れている」という食い違いが起こりうる（§20.3 の事故が実例）。
  画像なら必ず一致する。ページ画像は幅1000px上限のJPEGに落として持つ（`toPreviewImage`）。
  キャプチャ関数は `PdfResult = { blob, pages }` を返す。
- **出し分け**:
  - **スマホ・タブレット**: 「共有」だけを主ボタン（ブルー）で出す。ダウンロードしても扱いにくいため。
  - **PC**: 「ダウンロード」を主ボタン（ブルー）にし、共有できる端末なら「共有」も副ボタン（枠線）で併置。
  - 🔴 **「ダウンロード」を隠す条件に `navigator.canShare({files})` を使わないこと。**
    **macOS の Safari/Chrome も真になる**ため、PCでもダウンロードが消える（2026-09-11に発生）。
    スマホ判定は UA（`iPhone|iPad|iPod|Android`）＋ iPadOS が Mac を名乗る分をタッチ点数で拾う
    `isMobileDevice()` で行い、`canSharePdf()`（共有ボタンを出すか）とは**別の判定**として持つ。
- ⚠️ **PDFはダイアログを開いた時点で先に作る**。「共有」を押してから作ると、iOS では
  `navigator.share()` が「ユーザー操作から直接呼ばれていない」と見なされて弾かれる
  （`share()` の中で `await` を挟まないこと）。作り終わるまでボタンは `disabled`。
- ダイアログは `createPortal` で **body 直下**に出す。表（`overflow-x:auto` の枠）の中に置いたままだと、
  祖先に `transform` 等が付いたときに `position:fixed` の基準がずれて隠れうるため。
- ⚠️ **キャプチャ方式は用途ごとに違うまま**にしてある（`make` を呼び出し側が渡す）。
  一覧表・日別＝`captureElementToPdfBlob`（html2canvas-pro / 横向き / Tailwind）、
  給与明細＝`captureSheetToPdfBlob`（本家 html2canvas / 縦向き / 自己完結CSS）、
  QRシート＝`clock.tsx` 内の独自処理（本家 html2canvas / `.qr-print-sheet`）。
  **「1つにまとめよう」とすると壊れる**（§20.3、および clock.tsx のコメント参照）。

### 20.3 PDFの作り方（🔴 2026-09-11 に方式を変更。理由は下記）

- キャプチャ対象は**画面外**（`.pslip-capture` = `fixed; left:-10000px`）に原寸（210mm幅）で置いた
  明細書専用のDOM（`PayslipSheet`）。`captureSheetToPdfBlob(el)`（`src/lib/pdf-capture.ts`）で撮る。
  ダイアログを開くまでDOMを作らないので、従業員が何人いても通常時の画面は重くならない。
- 🔴 **明細書のCSSは Tailwind を使わず、`PAYSLIP_SHEET_CSS`（`src/lib/payslip-sheet-css.ts`）に
  書いた素のCSSをインラインの `<style>` として取り込み対象のすぐ隣に置く。**
  html2canvas は対象をクローンした文書に描き直すため、**Tailwind のような外部スタイルシート頼みだと
  クローン側でCSSが当たらない環境がある**。2026-09-11にオーナー環境で実際に発生し、
  フォント・枠線・右揃え・印のサイズ指定がすべて消えた「ブラウザ既定のスタイルだけのPDF」が
  出力された（ヘッドレスChromiumでは再現せず、ブラウザ差がある）。インラインの `<style>` は
  クローンにそのまま複製されるため、ネットワーク取得なしで確実に当たる。
  biz-management の請求書（`DocActions.tsx` の `DOC_CSS`）と同じ考え方。
- ⚠️ この帳票は **本家 `html2canvas`** を使う（`html2canvas-pro` にしないこと）。pro(v2) は mm 指定の
  レイアウトを崩す実績がある（QRシートで発生。`clock.tsx` のコメント参照）。`PAYSLIP_SHEET_CSS` は
  16進数の色だけで `oklch` を含まないので本家で問題ない。
  （一覧表のPDF＝`captureElementToPdfBlob` は Tailwind の oklch を含むので引き続き pro。用途で使い分ける。）
- **寸法はすべて mm で書く。** シートを 210mm 幅で作り、PDFには用紙いっぱい（`addImage(...,0,0,210,…)`）に
  貼るので、CSSの mm がそのまま印刷寸法になる。余白はシート側の padding（14mm）で作る。
  印の 16.5mm / 18mm 指定が正確に効くのはこのため。
- ⚠️ **JPEG（0.95）で埋め込む。** PNG を渡すと jsPDF が展開して無圧縮で埋め込むため、
  A4 1枚で **9.4MB** になった（2026-09-11実測。メール・LINEでの共有に耐えない）。JPEGなら約0.3MB。
- ⚠️ **ページ分割は1mm未満の端数を切り捨てる**（`epsilon = Math.ceil(pxPerMm)`）。シートは
  `min-height:297mm` ちょうどで作るが、mm→px→キャンバス（scale倍）の丸めで数pxはみ出ることがあり、
  素直に `y < canvas.height` で回すと**真っ白な2ページ目**が付く（2026-09-11実測）。
- 印の画像（data URL）は `<img>` の読み込み完了（`img.decode()`）を待ってからキャプチャする。待たないと
  印が抜けたPDFになる。

### 20.4 明細書の内容

- 右上に**支払元2行 + 印**（要望どおりの配置）。支払元のかたまりは見出しより**1行ぶん下げ**
  （当初は `.pslip-issuer { margin-top:6mm }`。2026-10-09 以降は §20.4.1 の横並び）、**1行目だけ大きめ・太字**にする（`.pslip-issuer-line1`）。
- 左右の余白は **24mm**（`.pslip-sheet` の padding）。上下より広く取っているのは、A4幅いっぱいだと
  項目名と金額が左右に離れすぎて読みにくいため（2026-09-11、オーナー指摘）。
- 見出し「給与明細書」と、その下に**大きめ・太字の「◯年◯月度」**（`.pslip-period`）、氏名（「様」付き）、対象期間・支払日。
- 「勤務」（日数・勤務時間・うち深夜・うち残業）/「支給」（時給ごとの基本給・深夜手当・残業手当・交通費・
  昼食補助・総支給額）/「控除」（課税対象額・源泉所得税・前払金）/ 最後に**差引支給額**。
- 締め前（`status === "open"`）に出力した場合は「※ この明細は締め前の計算結果です（確定額ではありません）」
  と注記する。プレビュー段階の金額に印を押した明細書が確定額として渡るのを防ぐため。

#### 20.4.1 デザイン刷新「ネイビー・クラシック」（2026-10-09）

- オーナーが3案（A ネイビー・クラシック / B ミニマル・ティール / C 3カラム帳票）から **A** を選択。
  色は紺 `#1e3a5f` × 金 `#c9a227`（16進数のみ。§20.3 の html2canvas の制約どおり）。
- ⚠️ **印刷時のインク節約のため、広い面のべた塗りはしない**（オーナー指定）。見出しは紺の帯ではなく
  「上に紺の太線・下に金の細線」、差引支給額は紺の**枠線**、お振込額は金の**枠線**、項目見出しは
  ごく薄い背景 `#f5f8fc` ＋左端の紺の目印。控除額（源泉所得税・前払金）は赤字。
- 配置: 見出し（`PAY STATEMENT`／給与明細書／右端に◯年◯月度）の下に、**左に宛名・右に支払元2行＋印**を並べる
  （§20.4 の「支払元は見出しより1行ぶん下げ」はこの横並びで満たす）。2ページ目の立替精算一覧も同じ見出し（`SheetHead`）。
- ⚠️ **1ページに収まる高さに調整済み**。最悪ケース（月の途中で時給変更＝支給6行＋深夜・残業・前払金・立替・
  締め前注記がすべてある月）で `.pslip-sheet` がちょうど 297.0mm（headless Chrome で実際に
  `captureSheetToPdfBlob` を通して確認）。余白や行の高さを増やすと、この月だけ末尾がはみ出して
  2ページ目に切れる／白紙ページが付くので注意（旧デザインもこの最悪ケースではお振込額が2ページ目に切れていた）。
  検討時にあったページ下端のフッター（支払元名）はこのため削除した。

### 20.5 支払元・印の登録（設定画面）

- 設定画面（`/admin/settings`）の **「テスト送信」の直下** に **「給与明細PDF（支払元・印）」** セクションを
  置いている（2026-09-11、オーナー依頼で「メール設定＋テスト送信」の並びの直後へ移動）。支払元1行目・
  2行目のテキストと、印の画像（png/jpg・150KBまで）をアップロードできる。「印を削除する」チェックで
  消せる。ファイルを選ばずに保存した場合は現在の印を維持する。
- 🔴 **印が保存されない不具合を修正（2026-10-10）**: 150KB を超える画像を選んで保存すると、エラー表示と同時に
  React が `<form action={fn}>` を自動リセットしてファイル選択が外れ、もう一度「保存する」を押すと
  **印なしで「保存しました」**と出ていた（支払元・サイズだけ保存され、印は一度も保存されていなかった）。
  対策: ① フォームを `onSubmit`（`preventDefault`）で送り、保存に失敗してもファイル選択を残す（成功時だけ空に戻す）。
  ② 150KB を超える画像や webp/gif は**ブラウザ側で自動縮小**して png/jpg にしてから送る
  （`src/lib/seal-image.ts` の `shrinkSealImage`。一辺600px から 3/4 ずつ縮め、png は透明を保つ。
  読めない画像（Chrome の HEIC など）はエラー表示）。サーバー側の 150KB 上限・png/jpg 限定はそのまま。
- **印の印字サイズ**を `16.5mm（認印）` / `18mm（社印）` のラジオで選べる（`SEAL_SIZES`）。選んだ mm が
  `PayslipSheet` の `<img>` に `width/height` として入り、そのままPDFの実寸になる（§20.3 の「寸法は mm」）。
- ファイル選択は Tailwind の `file:` ユーティリティで枠を付け、ボタンと分かるようにしている
  （`fileInputClass`）。勤務ルールのアップロード欄は従来のまま。
- 保存先は `app_settings`（キー: `payslip_payer_line1` / `payslip_payer_line2` / `payslip_seal_data_url` /
  `payslip_seal_filename` / `payslip_seal_size_mm`）。**マイグレーション不要**（既存のキー・バリュー表）。
- ⚠️ **印は Storage ではなく data URL のまま `app_settings` に持つ**。PDFは html2canvas で DOM を画像化して
  作るため、外部URLの画像だと CORS・署名付きURLの期限といった失敗要因が増える。data URL なら
  サーバーコンポーネントが渡した文字列をそのまま `<img>` に載せるだけで確実に写る。代わりに
  設定画面と給与明細画面の転送量に直接乗るので、上限を 150KB に抑えている（印は小さな画像なので十分）。
- base64化は Node の `Buffer` ではなく Web標準の `btoa`（Cloudflare Workers 上で動くため）。1バイトずつの
  文字列連結は遅いので 0x8000 バイトずつ `String.fromCharCode` に渡す。
- 実装ファイル: `src/lib/payslip-issuer.ts`（キー・上限・パーサ）/ `src/app/admin/settings/{actions,ui,page}.tsx`
  （`updatePayslipIssuer` / `PayslipIssuerForm`）/ `src/app/admin/close/{page.tsx,payslip-pdf.tsx}` /
  `src/lib/pdf-capture.ts` / `src/app/globals.css`。

---

## 21. 一覧表の縞模様（2026-09-11追加）

行数の多い表で横に目が滑らないよう、明細行を**1行おきの縞模様**にした（オーナー依頼）。

- 共通ヘルパー `zebraRowClass(index)`（`src/lib/table.ts`）。偶数=`bg-white` / 奇数=`bg-gray-100`。
  当初 `bg-gray-50`（#f9fafb）にしたが「薄くて視認しにくい」との指摘があり、
  `bg-gray-100`（#f3f4f6）へ一段濃くした（2026-09-11。白との明度差が約2.2倍になる）。
- ⚠️ **`tr:nth-child(even)` のようなCSSではなく引数で番号を渡す形**にしている。
  給与明細画面は**1人が複数行（時給ごとの行分割）になる**ため、そこでは「行番号」ではなく
  **「従業員の番号」**を渡して同じ人の行を1色にまとめる必要がある。
- 🔴 給与明細画面では、その番号は **`payrolls` の添字ではなく「実際に行が出る従業員の通し番号」**
  （`rendered` 配列の添字）を使う。**その期間に勤務実績が1日も無い従業員は `wage_breakdown` が空で
  1行も描画されない**ため、`payrolls` の添字で数えると飛ばされたぶん前後の行が同じ色になる
  （2026-09-11に発生。勤務0件の従業員が2人の間に挟まっていた）。
  なお「勤務0件の従業員が一覧に出ない」のは以前からの挙動で、縞模様を入れて初めて可視化された。
- ⚠️ **横スクロールで固定している列（`sticky`）のセルは `bg-inherit` にすること。**
  `bg-white` を直接指定したままだと、固定列だけ白で残って縞から浮く。
- 適用先: 給与明細（`admin/close`）/ 日別実績（`admin/daily/report-view`）/ 従業員一覧
  （`admin/employees/ui`）/ 操作ログ（`admin/logs/LogsView`）/ 税額表（`admin/tax-table/ui`）。
- 従業員一覧は行に選択色（`bg-blue-50/60`）とホバーがあるため、**展開中の行は選択色を優先**し、
  それ以外の行に縞を当てている。
- 縞はPDF出力にもそのまま出る（一覧表のPDFは画面の表をキャプチャしているため）。

## 22. シフトのカレンダー購読フィード（ICS / webcal）（2026-09-17追加）

従業員要望「自分のシフトをカレンダーアプリで見たい」への対応。Yahoo!カレンダーは外部からの取り込み口が
全て閉じている（インポート無し・CalDAV終了・API非公開）ため対象外とし、iPhone標準カレンダー／
Googleカレンダー等で購読できる **従業員ごとの ICS 購読フィード** とした（経緯は handover-history.md）。

### 22.1 仕組み
- URL: `<NEXT_PUBLIC_SITE_URL>/api/ics/<token>.ics`（`/api` は middleware で公開）。登録ボタンは `webcal://` に置換して使う。
- トークン: `calendar_feeds`（`employee_id` PK / `token` 64桁hex unique）。RLS有効・ポリシー無し・anon/authenticated の
  テーブル権限revoke。**直接は読み書きできず、関数経由のみ**。
  - `my_calendar_token(p_rotate)`（authenticated）: 本人のトークンを返す。未発行なら発行、`true`で作り直し（古いURLは即無効）。
    アカウント設定画面を開いた時点で未発行なら自動発行される（`src/lib/calendar-feed-url.ts`）。
  - `calendar_feed(p_token)`（**anon可**・SECURITY DEFINER）: 無効トークン・退職者は null（→404）。シフト枠設定・会社名・
    本人のシフト（62日前以降）＋各日の `is_shift_draft()` を返す。service_roleキーを持たない方針のための構成。
- ICS生成: `src/lib/ics.ts`（`buildShiftIcs`、テスト `ics.test.ts`）。
  - 時刻・日跨ぎは `buildShiftMap()`／`scheduleWindow()` を流用（深夜番0〜5時始まりは翌日、変則時刻は枠既定を上書き）。
  - 時刻は UTC（`...Z`）で出力し VTIMEZONE を持たない。UID は `shift-<日付>-<employee_id>@oominami-payroll`。
  - 件名は枠名（例「早番」）。**調整中の月は「仮:早番」＋`STATUS:TENTATIVE`**（確定すると「仮:」が外れる）。
  - カレンダー名 `X-WR-CALNAME` =「<会社名> シフト」。氏名は含めない（URLを知る人は誰でも見られるため）。
  - 75オクテット折り返し（日本語はUTF-8バイト数で数え、文字の途中で切らない）。

### 22.2 画面（アカウント設定「カレンダー連携」。管理者・従業員共通の `AccountSettingsView`）
- 常時表示: 説明 → 登録ボタン2つ → iPhone手順枠 → Google手順枠。
- 「▶︎ 詳細情報」トグル（既定で閉）: 注記（調整中の表示・変更反映の遅れ・URLを教えない）→ 購読URL（コピー）・QR →
  URLを作り直す（2段階確認・操作ログ「カレンダーURL再発行」）。
- iPhone: ボタン → 「照会カレンダーを追加」で画面下「検索」→ 右上のチェック（✓）で完了。**初回表示まで少し時間がかかる**。
- Google: **パソコンのブラウザで**操作（スマホアプリからは購読追加不可）。`calendar.google.com/calendar/render?cid=<webcal URL>`。
  - 🔴 **`cid` は `webcal://` を渡すこと**。https を渡すと「登録できません。URLを確認してください」で拒否される。
  - 登録直後は名前が「webcal://…」だが、Google の初回同期後に `X-WR-CALNAME` へ自動で変わる。登録直後から予定は表示される。
- 変更の反映はクライアントの再取得間隔次第（`REFRESH-INTERVAL`/`X-PUBLISHED-TTL` は PT1H を指定するが、Googleは数時間〜1日）。

## 23. 従業員画面のPC表示を左サイドバーに統一（2026-09-17追加）
- 旧: 従業員画面は全幅で上部ヘッダー（`max-w-lg` 中央寄せ）＋下部タブ（`lg:` で横並び展開）。Macではヘッダーと本文の
  幅が揃わずロゴ・氏名の位置がずれて見えた。
- 新: 管理画面と同じ構成。`(employee)/layout.tsx` が `.app-shell--sidebar` を使い、**md以上=左サイドバー**
  （ロゴ／`EmployeeSidebarNav`＝シフト・勤務表・日別・給与明細・出退勤・お知らせ（未読ドット）・管理者へ✉️・
  「関連情報」グループ（勤務ルール・営業カレンダー・ホームページ）／最下部に氏名（アイコン左）・管理画面リンク（管理者のみ）・
  ログアウト・ver.）、**スマホ=上部ヘッダー＋下部タブ `EmployeeNav`（`md:hidden`）** は従来どおり。
- 未読判定 `useNoticeUnread`・打刻確認シート `ClockSheet` は両ナビで共用（`(employee)/nav.tsx`）。
- 切替幅は `lg`(1024px) → `md`(768px)。iPad縦もサイドバー表示。オーナーがスマホ・Macで表示確認済み。

## 24. 営業カレンダー（2026-09-17追加・フェーズ1〜6。2026-09-23 適用開始日・月の注釈を追加）

Googleカレンダー（`oominami2026@gmail.com`）＋別アプリ `oominami-calendar` で運用していた営業カレンダーを、
このアプリ内で管理する。**区分ごとの営業時間の定義から月を作り、いつもと違う日だけを直す**方式。
当初計画・オーナー決定事項は `docs/business-calendar-plan.md`。未実装はフェーズ7（移行・切替）。

### 24.1 データベース（`supabase/migrations/20260917100000_business_calendar.sql` ほか、本番適用済み）
追加マイグレーション: `20260923000000_business_hour_patterns_effective_from.sql`（適用開始日）、
`20260923010000_business_month_footnotes.sql`（注釈2欄。同日に廃止）→ `20260923020000_business_month_footnote_single.sql`（注釈1欄）。

時刻は**その日の0:00からの分**（600=10:00、1440=24:00、1740=翌5:00）。

| テーブル | 内容 |
|---|---|
| `business_hour_patterns` | 定義。PK `(day_type, effective_from)`。`day_type`（`weekday`/`fri`/`sat`/`sun`/`holiday`/`pre_holiday`）・`effective_from`（**適用開始日**。その日以前で最も新しい行を使う。`2000-01-01`＝最初の定義で削除不可。2026-09-23追加）・`is_open`・`open_min`・`close_min`・`overnight`（翌日まで通し＝お泊まり可。このとき `close_min` は null） |
| `business_months` | 作成済みの月（`ym`＝月初日）。`generated_by` null＝自動作成。`notified_at` はフェーズ5用。`footnote`（**月の注釈**。200文字まで・改行可・公開。2026-09-23追加） |
| `business_days` | 1日1行。`day_type`・`holiday_name`・`status`（`open`/`closed`＝定休/`temp_closed`＝臨時休業）・時刻・`is_manual`（手で変更＝作り直しで上書きしない）・`note`（非公開メモ） |
| `calendar_event_types` | イベントの種類と色（`gold`/`blue`/`purple`/`pink`/`orange`/`gray`。緑・赤は営業時間・臨時休業と紛らわしいため無し）。`is_default` の種類は削除不可（トリガー）。初期データ「イベント（金）」「お知らせ（青）」 |
| `calendar_events` | イベント・お知らせ。`start_date`〜`end_date`（複数日は帯）・`type_id`（削除時 null＝既定の種類で表示）・`is_public` |
| `jp_holidays` / `jp_holiday_sync` | 祝日マスタと同期状態（1行。`request_id`・`synced_at`・`last_error`） |

- RLS: すべて**管理者のみ**（`is_admin()`）。`business_months`・`jp_holidays`・`jp_holiday_sync` は参照のみ（書き込みは関数）。anon のテーブル権限は revoke。
- `app_settings.notify_business_calendar`（既定 `true`。フェーズ5の通知スイッチ用に先行追加）。

**区分の判定**（`business_day_type()`。TS側 `classifyDayType()` と同じ規則。**片方だけ変えないこと**）
1. 翌日が祝日 → 祝前日
2. その日が祝日 → 祝（**金・土の祝日は除く**＝金・土の区分で通し営業。`holiday_name` は残るので日付は赤字）
3. それ以外 → 曜日

**関数**
- `request_jp_holidays_sync()` / `apply_jp_holidays_sync()`: holidays-jp の `date.json`（前年〜翌年）を pg_net で取得し、
  30分後に取り込む。応答の年の範囲内で無くなった日は削除。失敗時は `last_error` に記録し前日までのデータを残す。
  pg_cron `jp-holidays-request`（毎日 02:00 JST＝`0 17 * * *`）・`jp-holidays-apply`（02:30 JST）。
- `generate_business_month(p_ym, p_regenerate=false)`: 定義から1ヶ月分を作る。`is_manual=false` の行だけ置き換え
  （手修正の日は `holiday_name` だけ更新）。**対象月の年・翌月1日の年の祝日が0件なら中止**。作成済みの月は
  `p_regenerate=true` のときだけ。authenticated は管理者のみ（操作ログ記録）、`auth.uid()` null（cron）は自動作成扱い。
  **過去の月も作成できる**（実績登録のため。オーナー要望）。
  **日ごとに「その日以前で最も新しい適用開始日」の定義を当てはめる**（`join lateral … order by effective_from desc limit 1`。
  TS側 `patternForDate()` と同じ規則。**片方だけ変えないこと**）。
- `set_business_month_footnote(p_ym, p_footnote)`: 月の注釈を保存（管理者のみ・空欄は null・操作ログ「営業カレンダーの注釈を変更」）。
  未作成の月はエラー（作成済みの月だけ設定できる）。
- `public_business_calendar(p_from, p_to)`（**anon可**・SECURITY DEFINER）: HP埋め込み用。`p_to` を **JSTの翌月末で頭打ち**
  （準備中の月は返さない）、範囲は最大約14ヶ月。営業情報・公開イベント・種類・月の注釈（`notes: [{ym, footnote}]`）だけを返す
  （メモ・手修正フラグ・更新者は返さない。準備中の月の注釈も返さない）。

### 24.2 表示整形（`src/lib/business-calendar-view.ts`、テスト `business-calendar-view.test.ts`）
- `buildCalendarView(days, events, types)`: 営業日で `overnight` が続く限り翌日（営業日）へ伸ばして**通し営業の帯**にする。
  帯の先頭「初日10〜通し」、末尾「〜最終24」。通しの末尾で翌日が営業していない場合は「〜最終翌朝」（`OVERNIGHT_END_LABEL`。
  オーナーが実データを見て表記を判断予定）。帯に含まれない営業日は単日チップ「10〜24」。`overnight` の日は「泊まり可」（`STAY_LABEL`。スマホで文字が切れないよう 2026-09-18 に「泊まり可能」から短縮。表示3か所で共用）。
- `layoutWeek(weekStart, spans)`: 週ごとに帯を分割し段に割り付け（営業の帯が上段、複数日イベントが下段）。
- `formatMinutes`: 分00は時のみ、24〜29時はそのまま、30時以降は「翌H」。
- `generateMonthRows()`: DBの作成処理と同じ結果をTSで作る（定義画面の結果例・テスト用）。複数の適用開始日の定義を混ぜて渡してよい
  （`patternForDate()` で日ごとに選ぶ）。
- `regenerateTargetMonths(createdMonths, effectiveFrom, today)`: 定義の保存・削除で作り直す月。適用開始日の月以降のうち、
  **適用開始日が明日以降なら公開中の月（今月・翌月）も含む**（10/1からの変更を公開中の10月に反映するため）。
  最初の定義・適用済みの定義の修正は従来どおり準備中の月だけ。
- `footnoteOf(notes, ym)` / `FOOTNOTE_TEXT_CLASS`: 月の注釈。**文字は赤（`#d81f2a`）の太字**で、HP・プレビュー・ポスター・
  管理画面の入力欄で共用（2026-09-23 オーナー指示）。表示側は `whitespace-pre-line` を足して改行を残す（入力欄には付けない）。
- `weekdayHeaderBg(ym)`: 曜日見出し行の背景色。月ごとに 青→黄→緑→桃 で巡回（旧アプリと同じ）。
  **公開カレンダーと管理画面の月グリッドで共用**するので、同じ月なら同じ色になる（2026-09-18、オーナー指示）。
- **「泊まり可」は営業時間の補足事項なので、枠・背景を付けず濃いグレー（`#374151`）の文字だけで出す**
  （公開カレンダーのセル・吹き出し、管理画面、ポスターで統一。2026-09-18、オーナー指示で金色の枠付きチップから変更）。
- `monthState()`: 未作成＝`none`、**過去・今月・翌月＝公開中**、翌々月以降＝準備中。`draftDeadline()`: 準備中の月は
  **前月1日に公開**（例: 11月分は10/1）、締切はその前日（9/30）。
- 🔴 **月をまたぐ帯を正しく出すため、表示する月のグリッドの前後14日分も読み込むこと**（前日から通しかを判定するため）。

### 24.3 管理画面
- `/admin/calendar`（サイドバー「管理」→「営業カレンダー」）: `admin/calendar/page.tsx`・`ui.tsx`・`actions.ts`。
  - ヘッダー: 1行目に ＜ 年月 ＞ と右寄せの「🖼 ポスター」ボタン（スマホでも文字を出す。2026-10-12 に
    👁 ホームページでの見え方 / ⚙ 営業と勤務時間 / 🎨 イベントの種類と色 のアイコンは削除。それぞれメニュー「ホームページ」・
    メニュー「営業と勤務」・この画面の一番下で開く）、
    **2行目に状態バッジ**（準備中=黄・公開中=緑・未作成=グレー）と、その右に説明文
    「日をタップすると変更できます。●：変更あり」（`text-xs`。**iPhoneでバッジと同じ1行に収めるため短くしている**。2026-09-23）。
    🔴 **状態バッジを年月と同じ行に置かないこと**（スマホで「2026 年10 月」と折り返す。2026-09-18にオーナー指摘で2行に分離。
    年月自体も `whitespace-nowrap`）。
  - 未作成の月は「○月分を今すぐ作成」。準備中の月は「9月30日（あと13日）までに直してください。10月1日から…」。
    **公開中の月は説明文を出さない**（状態バッジで分かるため。2026-09-18にオーナー指示で削除）。
  - 並びはヘッダー → 月グリッド → **月の注釈の入力欄**（「○月の注釈」。2行分の高さの textarea・赤の太字・作成済みの月だけ）→ 凡例
    （2026-09-23 オーナー指示。凡例の下の説明文は削除）。
  - 月グリッド `components/business-calendar/MonthCalendar.tsx`（管理画面用。手修正の日に●、左右スワイプで月移動）。
    **イベント枠（単日・複数日）は左右を片側2px空ける**（営業時間の枠は1px。隣の枠との区切りを見やすくするため。2026-09-23）。
    🔴 **凡例（営業時間・臨時休業・イベントの種類）の印は■**。●は「手で変更した日」のマークなので重ねない
    （2026-09-18にオーナー指摘で ● → ■）。公開カレンダーの凡例は●のまま（手修正のマークが無いため）。
    曜日の行は**公開カレンダーと同じ月ごとの巡回色**（`weekdayHeaderBg()`）、曜日の文字は日付と同じ大きさ
    （`text-base sm:text-lg` 太字）。**月の状態は曜日行の色ではなく状態バッジだけで示す**
    （2026-09-18。以前は準備中=薄イエロー／公開中=薄グリーンだった）。
  - 日をタップ → PC右／スマホ下のパネル: 「いつもどおり／時間を変える／臨時休業」＋管理用メモ、イベントの追加・編集・削除。
    「いつもどおり」は今の祝日データで区分を判定し直し、定義から戻す（`is_manual=false`、メモ消去）。
  - 変更はすべて操作ログ（「営業カレンダー変更」「営業カレンダーのイベント追加」等）。
- `/admin/calendar/patterns` **営業と勤務**（2026-09-24に「営業時間の定義」から「営業と勤務時間」へ、2026-10-12に「営業と勤務」へ改名。
  2026-10-12 から画面の下部にシフト予定表(1日始まり)・勤務表ロック・QR打刻の位置設定(設定画面から移動)。上部の「← 営業カレンダー」は削除。シフト枠・休憩時間も同じ適用開始日で
  セットに管理する。§8.1・§10.1）: 上部に「**適用開始日：［一覧］**」（select。既定は今日使われている定義で
  「（適用中）」付き。末尾が「＋ 適用開始日を追加」＝日付を入れ、開いている定義を写して始める。同じ日付は追加不可）。
  区分ごとに1行（区分｜営業/定休｜開店｜閉店｜通し）。時刻は「10:00」形式のテキスト入力（深夜の閉店は「26:00」）。
  保存時に「作成済みの月（○月・○月）にも反映する（手で直した日はそのまま）」を選べる（対象は `regenerateTargetMonths()`。
  公開中の月が含まれるときは「ホームページの表示もすぐ変わります」と表示）。最初の定義以外は削除できる。
  下部に区分の決まり方と、入力中の定義で計算した結果例（2026年9月の連休）。
  日の「いつもどおり」もその日の適用開始日の定義を使う。
- 「イベントの種類と色（営業カレンダー）」: `admin/calendar/event-types.tsx`。営業カレンダー画面の一番下（`#event-types`。
  2026-10-12 に設定画面から移動）。

### 24.4 HP埋め込みとプレビュー
- `/calendar/embed`（ログイン不要。middleware の公開パスに追加）: `app/calendar/embed/`。旧 `oominami-calendar` の
  見た目を移植した `components/business-calendar/PublicCalendar.tsx`（店名・丸い月送り・今日・土日祝赤・前後月グレー・
  日をタップで吹き出し・凡例は種類ごと・凡例の下に月の注釈）。**データはブラウザから Supabase の `public_business_calendar()` を直接呼ぶ**
  （HP閲覧で Worker の処理を増やさないため）。今月＋翌月まで。背景は透明。
  外側の上下の余白は付けない（`sm:px-6` のみ。Wix の枠が高さ固定のため少しでも低くする。2026-09-23）。
  - `next.config.ts`: 全体の `X-Frame-Options: DENY` から `/calendar/embed` を除外し、`Content-Security-Policy: frame-ancestors *`
    を付ける（公開情報だけのページのため埋め込み元は限定しない）。
  - **高さの自動調整**（2026-09-18追加）: 中身が iframe より高いとHP側に内側のスクロールバーが出る
    （760px 固定に対し、泊まり可の行が入る月は 900px を超える）。埋め込みページが body の高さを
    `postMessage`（`{ type: "oominami-calendar-height", height }`。`src/lib/embed-height.ts`）で親へ送り、
    親に貼ったスクリプトが iframe の `height` を合わせる。日をタップして吹き出しが出たときも追従する。
    埋め込み先のスクリプトの読み込みが遅れて最初の1通を取りこぼす場合に備え、1秒後・3秒後にも送り直す。
    🔴 **ホームページには iframe と script の両方を貼ること**（管理画面の埋め込みコードに両方入っている）。
    スクリプトを置けないページでは iframe の `min-height` を大きくするしかない。
    🔴 **実際のHPは Wix で、埋め込みコードは Wix の「HTML埋め込み」要素（`www-oominami-com.filesusr.com` の iframe）の中にある。
    その枠は高さ固定（当初 882px）で、こちらの script では伸ばせない**。中身がそれを超えると Wix の枠にスクロールバーが出る
    （2026-09-23、注釈のある月でオーナー報告。Chrome 実測: 9月 750px・10月 790px（余白削減後）、吹き出し表示で＋約120px）。
    対策: Wix の枠を 1000px 程度にする（オーナー作業）＋埋め込みコード先頭の
    `<style>html,body{margin:0;padding:0;background:transparent;}</style>`（Wix の body 余白16pxを消す）＋ iframe に `display:block`。
  - `?preview=1`: 管理画面のプレビュー用。サーバーアクション `loadPreviewCalendar()`（`requireAdmin`）で準備中の月（翌々月）まで表示。
  - アプリの更新バナー（`ReloadPrompt`）は埋め込みページでは出さない（`pwa/AppReloadPrompt.tsx`）。アプリ利用者の端末で
    HPを見ると iframe 内にバナーが出ていたため（2026-09-17 本番で発見・修正）。
- **本日の営業 `/calendar/embed/today`**（2026-10-12）: ホームページのトップ用。`public_business_calendar()` を前日〜当日だけ読み、
  `lib/today-business.ts`（テスト `today-business.test.ts`）で「日付（曜日・祝日名）｜営業時間（開始は前日から通しなら
  「昨晩からの通し」、終了は当日が通しなら「通し営業」／休業日・臨時休業・準備中）」と、その日に掛かる公開イベント（2行目）を作る。
  日付は JST の暦日。ホームページの背景が黒いので白文字・赤→ピンク(#ff7eb6)・緑は明るめ(#4ade80)・イベントは黄(#fcd34d)。
  文字はスマホ(枠幅640px未満)=16px、それより広い枠=24px。高さ調整のメッセージは `oominami-today-height`
  （カレンダーの `oominami-calendar-height` と分け、同じページに両方貼っても取り違えない。HPに貼り済みのカレンダーの
  スクリプトは種類だけで判定しているため）。`next.config.ts` の `frame-ancestors *` は `/calendar/embed/:path*` に広げた。
- `/admin/calendar/preview` **管理メニュー「ホームページ」**（2026-10-12〜。以前の「ホームページでの見え方」。ホームページを直接開くのは
  一番下の「ホームページを表示」ボタンに移した）: 上から ホームページの URL（`app_settings.homepage_url`。未設定なら
  https://www.oominami.com。`preview/actions.ts` の `updateHomepageUrl`）、本日の営業（黒背景のプレビュー＋埋め込み用コード）、
  営業カレンダー（下記）、「ホームページを表示」。営業カレンダーの部分: 上記ページを iframe で表示（パソコン／スマホ幅、公開中の月だけ／準備中の月も、
  再読み込み）。iframe 内でメディアクエリが効くので実際の幅での見え方になる。プレビューの iframe も本番と同じ
  高さ自動調整で伸縮する。埋め込みコードのコピー（旧アプリと同じ
  `<iframe … style="width:100%; border:0; min-height:760px; background:transparent;">` に `id="oominami-calendar"` と
  高さ調整の `<script>`（`e.origin` を本番URLで照合）を足した形。2026-09-23 に先頭の `<style>` と `display:block` を追加）。
  プレビューのデータ（`loadPreviewCalendar()`）も月の注釈を含む。
- 🔴 **2026-10-12: 従業員の「関連情報／その他 > 営業カレンダー」はポスター画面 `/business-calendar` に変更**（§24.6）。以下は経緯。
- サイドバー「関連情報 > 営業カレンダー」は **2026-09-18 にこのページ（`/calendar/embed`、別タブ）へ切り替え済み**
  （旧アプリのポスター表示URLから変更。§10.3）。**同日、管理者ナビからは重複のため削除し、従業員ナビにのみ残した。**
  管理者の「管理 > 営業カレンダー」は従来どおり `/admin/calendar`。

### 24.5 毎月15日の自動作成と通知（2026-09-18追加・フェーズ5）
`supabase/migrations/20260918000000_business_calendar_auto_generate.sql`。未打刻通知と同じく、**判定・作成・送信先の解決はDB、
APIは Web Push の暗号化と送信だけ**（service_role キーを持たない方針）。

```
pg_cron business-calendar-auto（毎日 12:00 JST＝0 3 * * * UTC。通知を日中に受けるため）
  → create_business_month_if_due(p_today default JST今日)
      15日より前 → not_due
      翌々月が未作成 → generate_business_month()（自動作成。操作ログ「システム(自動)／営業カレンダー作成」）
        失敗（祝日データ無し等）→ kind=failed（操作ログ「営業カレンダー自動作成失敗」）。翌日また試す
      通知: 今回の作成・失敗、または「自動作成済み(generated_by null)で notified_at null」の月（Vault未設定時の再試行）
        スイッチ notify_business_calendar=false → 送らず notified_at を記録（後でオンにしても送らない）
        管理者の購読が0件 → 送らず notified_at を記録
        Vault notify_secret / notify_business_calendar_url が無い → 送らず（翌日再試行）
        → net.http_post(/api/notify/business-calendar, {kind, ym, subscriptions})、created は notified_at を記録
```
- **管理者が「今すぐ作成」した月（`generated_by` あり）には通知しない**。15日時点で作成済みなら何もしない（冪等）。
- **失敗（`failed`）の通知は成功するまで毎日届く**（祝日データが取れない状態を放置しないため）。
- `p_today` はテスト用。関数は public/anon/authenticated から実行不可（cron・SQLからのみ）。
- 送信API `src/app/api/notify/business-calendar/route.ts`（`x-notify-secret` 認証）。文面は `src/lib/business-calendar-notify.ts`
  （テスト `business-calendar-notify.test.ts`）:
  - created: 「11月の営業カレンダーを作成しました」「9月30日までに、臨時休業・営業時間の変更・イベントを設定してください。
    10月1日からホームページに表示されます。」。締切・公開日は対象月から計算（作成日に依存しない）。
  - failed: 「営業カレンダーを作成できませんでした」「祝日データを取得できていないため、○月分の自動作成を中止しました。明日また自動で試します。」
  - タップで `/admin/calendar?ym=YYYY-MM`。tag `business-calendar-YYYY-MM`。
- アカウント設定 > 通知 > 通知対象（管理者向け）に「営業カレンダーの作成」スイッチ（`notify_business_calendar`、既定オン）。
- 2026-09-18 本番DBで `p_today` を変えたロールバック付きテスト済み: 14日=not_due／9/17=none（11月は手動作成済み）／
  10/15=12月を自動作成＋送信キュー1件／翌日=none／スイッチOFF=作成のみ／祝日無しの年=failed＋送信（翌日も再送）。

### 24.6 A4ポスター（PDF・画像）（2026-09-18追加・フェーズ6）
旧 `oominami-calendar` の `?poster`（iPad/iPhone/Mac Safari で連続出力まで検証済み）を移植。スキル `printable-calendar` の方式。
- `/admin/calendar/poster?ym=YYYY-MM`（営業カレンダー右上の「ポスター」）: `admin/calendar/poster/`。
  2026-10-12 にタイトル・説明文・「← 営業カレンダー」を削除（上は年月と PDF/画像 だけ）。
- **従業員 `/business-calendar?ym=YYYY-MM`**（2026-10-12、従業員メニュー「営業カレンダー」）: `(employee)/business-calendar/page.tsx` が
  同じ `PosterView`（props `basePath`・`maxYm`）を使う。従業員は business_days などを読めない（RLS は管理者のみ）ので
  `public_business_calendar()` から読み、祝日の赤字は営業日の行の `holiday_name` から（未作成の月は祝日名なし）。
  ホームページと同じく公開中の翌月までしか進めない（翌月ボタンを無効化・URL で先の月を指定しても翌月に丸める）。
  - `seasons.tsx`: 月ごとの風物詩SVGと配色（**旧アプリから無変更で移植**）。
  - `PosterCalendar.tsx`: 本体。新しいデータ（`buildCalendarView`/`layoutWeek`）に合わせて移植。**公開イベントだけ**載せる。
    臨時休業=赤枠、「休」=定休（当月のみ）、泊まり可=枠なしの濃いグレー文字（補足事項のため）、イベントは種類の色。
  - 月の注釈はフッターの凡例の上に赤の太字（10.5pt）。カレンダー部分は `flex-1` なので、その分だけ縦に縮む（2026-09-23）。
  - `ui.tsx`: 210mm×297mm のシートを台紙の上に `transform: scale` で縮小表示。「PDF」「画像」ボタン →
    共通の `PdfPreviewDialog`（§20.2。画像用に `kindLabel` を追加し、共有時の MIME を blob の型から取るよう拡張）。
- 🔴 **寸法の決め方（崩さないこと）**: 週エリア 212.4mm を週数で割り、日付行10mm・間隔1.2mm を引いた残りから
  **全週共通のチップ高さ**（7〜14mm）を算出 → A4 1枚に必ず収まる。`grid-template-rows: repeat(n, <mm>) 1fr`
  （`auto` にすると帯が伸びる。末尾 `1fr` が無いと縦の区切り線が途中で切れる）。行間は `gap × rows` で計算。
- 営業時間のラベル（`data-fit`）は `fitTextSize` で**1行に収まる最大サイズ（13pt→8pt、0.25pt刻み）**に個別に詰める
  （1行判定は `Range.getClientRects().length`）。`leading-none` は使わない（画像化で字形の下が切れる）。凡例の●は文字。
- 書き出し `src/lib/poster-export.ts`（**他帳票の `pdf-capture.ts` とまとめないこと**）:
  - html2canvas-pro。🔴 **計算済みスタイルを複製先へ焼き込む**（`data-snap` で対応付け。SVG内部は除外）。
    端末によってスタイルシートが複製先に間に合わず「縦1列」に崩れる問題の対策。
  - `transform` を外して等倍で撮り、`windowWidth/Height` をシート寸法に固定。`document.fonts.ready` を待つ。
  - scale 2 で失敗したら 1.4 で1回再試行。canvas は使い終わり次第 `width=height=0` で解放（iOS の2回目失敗対策）。
  - PDF は **jsPDF を使わず `buildPdfFromJpeg` で自前生成**（JPEG をそのまま DCTDecode で埋め込む。Safari の分割チャンク
    読み込み失敗対策）。テスト `poster-export.test.ts`（xref オフセット・Length）。画像は PNG。
- 確認（2026-09-18、ローカル Chrome）: 2026年9月でシート 210×297mm・はみ出し0・チップ高さ14mmで統一・文字切れ0・
  縦罫線が週の下端まで到達・日付とチップの間隔1.2mm。PDF→PDF→画像の連続出力でプレビュー崩れなし。
  `buildPdfFromJpeg` の出力をスキルの `verify-pdf.mjs` と macOS CoreGraphics（qlmanage）で検証。
  本番でオーナーが実機確認済み（2026-09-18。問題なし）。

## 25. 営業と勤務時間・勤務ルール画面（2026-09-24追加）
営業時間の変更（2026-10-01〜）に連動して勤務時間も変わるため、営業時間・シフト枠・休憩時間を
**1つの適用開始日でセット**に管理し、シフト・勤務表・給与計算・勤務ルールの表示をすべて「その日に有効な定義」で行う。

### 25.1 データベース（マイグレーション `20260924081448_work_time_settings.sql`・`20260924120000_late_shift_end_overnight.sql`、本番適用済み）
- `work_time_settings(effective_from, key, value)`: シフト枠・休憩時間の定義。キーは
  `shift_slot_{a,b,c}_{label,start,end}` / `shift_slot_b_end_overnight` / `break_window_{1,2,3}_{start,end}`（check 制約あり）。
  RLS: ログイン済みは SELECT 可、書き込みは管理者のみ。適用開始日の集合は `business_hour_patterns` と同じ（2000-01-01＝最初の定義）。
- `work_setting_at(date, key)`: **キーごとに、その日以前で最も新しい適用開始日の値**。TS の `workSettingsAt()`（`lib/work-time.ts`）と同じ規則。
- `save_hours_version(from, patterns, settings)` / `delete_hours_version(from)`: 営業時間6区分＋シフト枠・休憩を1トランザクションで保存・削除
  （管理者のみ。最初の定義は削除不可）。
- 遅番の終了: `shift_slot_b_end` =「翌日まで通しの日」**以外**の日の終了、`shift_slot_b_end_overnight` = 通しの日の終了。
  `is_overnight_day(date)` = 営業カレンダー `business_days`（手で直した日を含む。open かつ overnight）、未作成の月は営業時間の定義
  （`business_day_type`×適用開始日）。`slot_end_at(date, slot)` が枠の既定の終了を返す。`overnight_days(start, end)` は期間内の通しの日（画面用）。
- `get_shift_status()`・`collect_punch_alerts()` は枠の開始を `work_setting_at`、終了を `slot_end_at` で日ごとに決める。
  `calendar_feed()` は `slot_versions`（適用開始日つきの枠）と、各シフトの `overnight` を返す。
- 移行: 既存の app_settings の値を 2000-01-01 と 2026-10-01 の両方に写した（`shift_slot_b_end_overnight` は `b_end` と同じ値）。
  移行前後で `get_shift_status()` の結果が一致することを確認済み。

### 25.2 アプリ側の引き方（`src/lib/work-time.ts`・`src/lib/shifts.ts`・`src/lib/breaks.ts`）
- `breakWindowsResolver(rows)` → 勤務日 → 休憩帯。`computePayslip()` の `breakWindows` は配列または勤務日→休憩帯の関数（`BreakWindowsSource`）。
  給与計算・締めの日別明細・日別・勤務表（表示/保存）・QR退勤は**勤務日**の定義で休憩・深夜を計算する。
- `slotsResolver(rows, overnightDates)` → 勤務日 → 枠（遅番は通しの日なら `endOvernight` を終了に。`slotsForDay()`）。
  `buildShiftMap()` は枠の固定値か日付→枠の関数を受け取る。シフト表（`loadShiftData` が `slotVersions`・`overnightDates` を返す）・
  勤務表・ICS が使う。**クライアント部品には関数を渡せない**ので、行データ（`WorkTimeSettingRow[]`）と通しの日の配列を渡して部品内で resolver を作る。
- シフト表の下の枠時刻一覧は廃止し、「早番・遅番・深夜の勤務時間・休憩時間はこちら」（`/work-rules`）のリンクに置き換えた。

### 25.3 画面「営業と勤務時間」（`/admin/calendar/patterns`）
- 管理メニュー（従業員｜配信｜営業カレンダー｜**営業と勤務時間**｜設定｜税額表｜操作ログ）と営業カレンダー右上の⚙から開く。
  `admin/nav.tsx` の `isActive` は、より詳しいメニュー（/admin/calendar/patterns）が一致するときは親（/admin/calendar）を選択中にしない。
- 適用開始日：［一覧］で定義を選ぶ（末尾「＋ 適用開始日を追加」＝開いている定義を写して開始）。営業時間 → シフト枠 → 休憩時間 → 保存。
  遅番の終了は「通しの日」「それ以外」の2欄。保存は `saveHourPatterns(effectiveFrom, patterns, workTime, regenerate)` →
  `save_hours_version`。変更後は `revalidatePath("/", "layout")`（シフト・勤務表・給与など全体に影響するため）。
- 設定画面からシフト枠・休憩時間を削除し、「シフト予定表」（1日始まり `shift_month_start`）だけ残した（`updateShiftMonthStart`）。

### 25.4 勤務ルール画面（`/work-rules`）
- 表示方法は設定画面「勤務ルール」で切替（`app_settings.work_rules_mode`: `generated`=既定 / `image`=アップロード文書）。
- `generated`: 元の画像（iCloud「オオミナミ勤務ルール.jpg」）と同じ構成の書類を、**今日有効な定義**から組み立てる
  （`app/work-rules/WorkRulesView.tsx` の `WorkRulesDocument`）。各番の休憩（基準）・深夜勤務時間は `lib/work-rules.ts` の
  `buildShiftRules()` が**給与計算と同じ関数**（`standardBreakMinutes`/`nightMinutes`/`shiftRange`/`NIGHT_BAND`）で求める。時刻は深夜0時＝「0:00」。
  遅番は「翌日まで通しの日」を本体に、違う部分だけ「通しでない日: 〜23:00」「通しでない日: 〜23:00（1時間）」と小さく添える（深夜は枠の内側）。
  書類右上に「2026年10月1日 版」（最初の定義は「初版」）。
- ヘッダー（`WorkRulesHeader.tsx`。上部固定）: 勤務ルール｜適用開始日の切替「現在｜10/1〜」（先の定義で表示内容が変わるものだけ。`?from=`）｜
  PDF｜閉じる（アプリ内から来たら履歴を戻る、それ以外は `/`）。PCサイドバーはモーダル内の iframe（`/work-rules?embed=1`、閉じるは出さない）。
  🔴 全パスの `X-Frame-Options: DENY` だと iframe が真っ白になるため、`next.config.ts` で `/work-rules` だけ `SAMEORIGIN`＋`frame-ancestors 'self'`。
- 段組みは画面幅ではなく**コンテナクエリ**（`@container` / `@xl:`=36rem以上で3列）。
- PDF: 画面外（left:-10000px）に幅794px（A4の96dpi換算）で置いた書類（id `work-rules-a4`）を `poster-export.ts` の
  `captureFitA4Pdf()`（ポスターと同じ html2canvas-pro＋計算済みスタイル焼き込み＋`buildPdfFromJpeg`）で画像化し、
  縦横比を保ったまま余白8mmの内側に収めて **A4縦1枚**にする → 共通の `PdfPreviewDialog`（ダウンロード/共有）。
  ヘッドレス Chrome で生成確認（1ページ・約540KB）。


## 26. アプリの解説（2026-09-26追加）
操作説明の動画や資料の一覧。管理者はメニュー「アプリの解説」の画面で一覧・再生・登録を行い、従業員は同じメニューから開く。
各項目は「🎬 動画をアプリに保存」か「🔗 URL（外部の資料・動画へのリンク）」のどちらか。動画はアプリ内の画面いっぱいのプレイヤーで再生する。

### 26.1 データベース（本番適用済み）
| マイグレーション | 内容 |
|---|---|
| `20260926000000_app_guides.sql` | `app_guides` 作成・RLS |
| `20260926010000_app_guide_videos.sql` | `url` を任意に、`video_path`/`video_size` 追加、非公開バケット `app-guides`・Storage の RLS |
| `20260926020000_app_guide_video_created_at.sql` | `video_created_at` 追加 |
| `20260928000000_app_guide_video_file_name.sql` | `video_file_name` 追加（255字まで。2026-09-28） |

- `app_guides(id, title, url, video_path, video_size, video_created_at, video_file_name, summary, for_admin, for_employee, sort_order, created_at, updated_at, updated_by)`。
  - タイトル60字・概略400字。`url` は `http(s)://` で始まる1000字まで。**`url` と `video_path` のどちらかが必須**（`app_guides_link_check`）。
  - 公開対象は `for_admin`/`for_employee`（両方可・少なくとも1つ。`app_guides_check`）。
  - `updated_at` は保存のたびにサーバーアクションが入れる（URL の項目の「更新日時」として表示）。
- RLS: SELECT は `is_admin() or for_employee`（従業員は従業員向けの行だけ）。書き込みは管理者のみ。
- Storage `app-guides`（非公開・1ファイル50MB・`video/mp4`/`video/quicktime`）: 閲覧は管理者は全部、従業員は
  `for_employee` の解説の `video_path` に一致するものだけ。アップロード・更新・削除は管理者のみ。
- 従業員／管理者それぞれで読める行・動画が正しいことを、DB 上でロールを切り替えて確認済み（テスト行はロールバック）。

### 26.2 一覧・登録（管理者のメニュー「アプリの解説」`/admin/guides`。`admin/guides/guides.tsx`）
- 2026-09-27 オーナー依頼で、設定画面の最後にあった登録欄をこの画面に移し、元の管理者向け一覧（カード表示）と差し替えた。
  管理者は RLS 上すべての行・動画を読めるので、**従業員用の動画もここから再生できる**。
- 表は**「管理者用」（`for_admin`）と「従業員用」（`for_employee`）のグループ**に分ける。両方公開の項目は両方のグループに出し、タイトルの横に「管理者・従業員」を添える。
  各グループに「＋ 管理者用の解説を追加」などのボタン（公開対象の初期値がそのグループ）。
- 一覧は**1項目1行の表**: 🎬/🔗 タイトル｜解説の冒頭（1行で省略）｜↑↓編集。明細は縞模様（`zebraRowClass`）。
  **タイトルを押すと再生画面 `/watch/[id]`**（URL の項目は別タブ）。↑↓はグループの中で隣と入れ替える（`moveAppGuide(id, dir, group)`）。
  解説の下に、動画は「ファイル名」（アップロードした元の名前）、改行して「作成日時」とファイルサイズ（`video_size`）を出す（2026-09-28 オーナー依頼）。URL は「更新日時」。
  ファイル名の列の追加前に登録した動画は「未記録」（動画を差し替えると記録される）。「編集」でその行の下にフォームを開く。
  見出しの下に、アプリに保存した動画の合計サイズ（無料枠1GBの目安）を出す。
- フォーム: タイトル／内容（🎬 動画をアプリに保存｜🔗 URL）／概略／公開対象（管理者・従業員のチェック）。追加・編集・削除（確認つき）・↑↓で並べ替え。
- **日時はどちらも自動**（手入力の欄は無い。2026-09-26 オーナー依頼）。
  - 動画: 選んだ時点で MP4/MOV の `moov > mvhd` の creation_time を読む（`lib/mp4-meta.ts` の `readMp4CreationTime`。
    ボックスの見出しと mvhd の先頭だけを `slice` で読むので大きな動画でも軽い。テスト `lib/mp4-meta.test.ts`）。
    iPhone・カメラの動画には入っている。記録が無い（0）動画はファイルの更新日時（`File.lastModified`）を使い、画面にその旨を出す。
    ⚠️ **ffmpeg で書き出した動画は `-metadata creation_time=...` を付けないと 0**（解説動画は付けて書き出すこと。§26.4）。
  - URL: 保存した日時（`updated_at`）。
- 動画は**ブラウザから Storage へ直接アップロード**し（`@/lib/supabase/client`、パスは `ランダムID.mp4`）、サーバーアクション
  `saveAppGuide` はパス・大きさ・作成日時・元のファイル名だけ記録する（Storage のパスはランダムIDなので、元の名前は `video_file_name` に残す）。Workers を通すと CPU 時間（無料プラン10ms）とサーバーアクションの
  `bodySizeLimit`（5MB）に当たるため。保存に失敗したらアップロード済みの動画を消す（`discardGuideVideo`）。
  差し替え・URL への切替・項目の削除のときは前の動画を消す。
- サーバーアクション（`admin/guides/actions.ts`）: `saveAppGuide` / `deleteAppGuide` / `moveAppGuide` / `discardGuideVideo`。操作ログに記録。

### 26.3 表示・再生
- 一覧: 管理者 `/admin/guides`（全行を管理者用・従業員用に分けた表。§26.2）、従業員 `/guides`（`for_employee` の行。`components/AppGuideList.tsx`）。
  各行はタイトルと解説だけ（冒頭の説明文・「▶ 動画を見る」・公開対象の表示はオーナー依頼で削除）。
  動画の項目は同じタブで再生画面へ、URL の項目は別タブで開く（URL の項目だけ「Google ドライブで開く ↗」などを添える。`linkKind`）。
- 再生画面 `/watch/[id]`（`app/watch/[id]/page.tsx`・`player.tsx`。管理者・従業員共用で、メニューの枠を出さない）:
  黒背景に `<video controls playsInline preload="metadata">` を画面いっぱい `object-contain`。署名付きURL（4時間）。
  横向きのスマホ（高さ500px以下の横長）では見出し・概略を隠し、左上に×だけ重ねる。「⛶ 全画面」は iPhone では `webkitEnterFullscreen`
  （標準プレイヤー）、それ以外は `requestFullscreen`。「閉じる」は勤務ルール画面と同じ（アプリ内から来たら戻る、それ以外は `/`）。
  SW は動画の取得を横取りしない（横取りするのは画面の読み込みの復帰画面だけ）ので、範囲リクエスト（シーク）もそのまま Supabase Storage に届く。見られる項目は RLS で決まる。
- メニュー: 管理者・従業員とも、PCサイドバーは「関連情報」グループの最後、スマホは「その他」の最後（ログアウトの上）。
  その画面を開いているときは「関連情報」を開いた状態にし、スマホの「その他」を選択中の色にする。
- 経緯: 最初は Google ドライブの共有リンクを登録していたが、iPhone（特にホーム画面に追加したアプリ）では小さいプレビューにしかならず、
  Google にログインしていない状態では「何らかの問題により、この動画を再生できませんでした」になった（ドライブ側の制限でアプリからは直せない）。
- 無料枠の目安: 保存容量1GB・通信量 月5GB。軽量化した動画（約2〜3分で10MB前後）なら20本でも容量は足り、通信量は月300回程度の再生まで。

### 26.5 視聴履歴（2026-10-14 オーナー依頼「誰が何の動画を見たか」。本番適用済み `20261014130000_app_guide_views.sql`）
- テーブル `app_guide_views`（解説・従業員・開いた日時・`watched_sec` 実際に再生した秒数・`duration_sec` 動画の長さ）。再生画面を開くたびに1行。
  読めるのは管理者だけ。書き込みは関数 `app_guide_view_start(解説)`（見られる解説のときだけ1行足して ID を返す）と
  `app_guide_view_progress(行, 再生した秒数, 長さ)`（本人の・12時間以内の行だけ。値は減らさず、動画の長さを上限にする）だけ。解説や従業員を消すと履歴も消える。
- 記録（`app/watch/[id]/use-view-log.ts`・`lib/guide-views.ts`）: 再生画面を開いたら start。`timeupdate` の位置の差が 0〜1.5秒のときだけ足す
  （先送り・巻き戻しは数えない）。10秒ごと・一時停止・再生の終わり・画面を隠したとき・閉じたときに送る（閉じる直前の数秒は残らないことがある）。
- 表示: `/admin/guides` の各動画に「視聴: ○人 ›」、右上に「視聴履歴 →」。`/admin/guides/views`（`?guide=<id>` でその解説だけ）は
  解説の絞り込み・人ごと（いちばん長い再生・回数・最後に開いた日時）・履歴（新しい順500件）。9割以上を再生したら「✓ 最後まで」、再生していなければ「開いただけ」。
- 操作ログ: 開いたときに種類「アプリの解説」・内容「視聴: <タイトル>」も残す（`app_guide_view_start` から `log_activity`。`20261014150000_app_guide_view_activity_log.sql`。操作ログは90日で消えるので、長く残るのは視聴履歴の方）。
- 経費管理（oominami-business）にも同じ形の `ops_guide_views`（人は auth のユーザー ID。店舗共有アカウントも記録し、名前は `ops_account_names`）。

### 26.4 解説動画（操作説明ムービー）の作り方
**標準は縦（1080×1920・スマホ用）**（2026-09-27 オーナー決定。管理者・従業員ともスマホで見ているため）。
文字の大きさ・配置・色・部品の決まりは `tools/guide-movies/DESIGN.md`、見本は `movies/eigyo-calendar-tate/`。
既存の4本は 2026-09-27〜28 に縦で作り直し、アプリの登録も差し替え済み。

制作ツールは **`tools/guide-movies/`**（手順は同フォルダの `README.md`）。アプリとは依存関係を分けた独立した Node スクリプトで、
`eslint`（`tools/**`）・`tsconfig`（`exclude: tools`）の対象外。作業ファイル・完成品（`work/` `out/`）と
VOICEVOX エンジン（`voicevox/engine/`、約1.9GB）は git 管理外。`node lib/build.mjs <動画>` で原稿の合成から
アプリ登録用の書き出しまで1回で作り直せる（2026-09-26 に2本目で作り直して、前回の完成品と長さ・音量・映像が一致することを確認）。
- 映像: 1080×1920（縦。`config.json` の `size`。省略時は横の 1920×1080）の HTML アニメーション（時刻 t を渡すと1コマを描く `renderAt(t)`）を、puppeteer-core（ローカルの Chrome）で
  30fps で1コマずつ撮影し、ffmpeg（`ffmpeg-static`）で H.264 に。画面は実際の画面の文言・配色を再現した模型（スマホ枠に表示）。
- ナレーション: VOICEVOX エンジン（公式配布の macOS arm64 版）の「麒ヶ島宗麟」（2026-09-28 に「ずんだもん（ノーマル）」から変更。動画ごとの指定は `config.json` の `speaker`）。話速1.12・抑揚1.15。
  各文を先に合成し、**文の長さに合わせて映像側の時間を区間ごとに伸ばす**（映像の時刻 ⇔ 実時間の対応表を作る）。
  - ユーザー辞書: 「勤務時間」＝キンムジカン（アクセント3。「営業時間」と同じ形）、「月末」＝ゲツマツ（0）。
  - 無声化した「ヒ」（例:「通しの日と」が「人」に聞こえる）は、音声合成の問い合わせ結果で母音を有声に書き換える。
  - 「10月末」は「じゅうげつまつ」になるため、原稿は「10月の月末」と書く。
  - 🔴 VOICEVOX の利用規約により、動画内に「**VOICEVOX:麒ヶ島宗麟**」のクレジット表記が必要（まとめ画面の右下に入れている）。
- 撮影: 各コマは描画の反映（2フレーム）を待ってから撮り、Chrome は `--disable-gpu`。それでもまれに描画途中（縮小した画面がタイル状に並ぶ）のコマが撮れるため、**2回続けて同じ絵（JPEG が完全一致）になるまで撮り直す**（2026-09-28。`lib/render.mjs` の `stableShot`。撮り直したコマはログに出る）。
- BGM: 自作の合成音（外部音源なし・112BPM）。ナレーション中は自動で音量を下げる（sidechain）。全体 −16 LUFS 前後。
- アプリ登録用: `-crf 27 -tune animation` で軽量化（約1/3）し、`-metadata creation_time=<書き出し日時(UTC)>` を付ける（§26.2 の作成日時用）。
- 現在アプリに登録している動画（2026-09-28。4本とも縦・麒ヶ島宗麟。フォルダ名の末尾 `-tate`、出力名の末尾 `_縦`。横版の `movies/<名前>/` は使っていないが残してある）:
  - 「営業カレンダーの設定方法」（管理者向け・2分46秒。`movies/eigyo-calendar-tate`）: しくみ（HPのカレンダーは給与計算アプリがルールどおり自動作成 → 管理するのはいつもと違う日だけ）→
    メニューからの開き方 → 毎月の流れ → 画面の見方 → 臨時休業・時間変更・イベント・元に戻す → 月の注釈 →
    「営業時間そのものが変わるときは『営業時間と勤務時間の管理』を参照」→ ホームページへの反映 → まとめ（10月時点の運用例）。
  - 「営業時間と勤務時間の設定」（管理者向け・2分16秒。`movies/eigyo-kinmu-tate`）: 画面の役割 → 適用開始日とは → 変わるときの操作（例: 2027/4/1 から開店・早番・昼休憩を1時間遅らせる）→ 勤務ルールへの反映。
  - 「シフトを自分のカレンダーに登録する方法」（従業員向け・2分4秒。`movies/shift-calendar-tate`）: できること（iPhone・Google のカレンダー／対応アプリはたくさんあるので好きなアプリを選ぶ（2026-09-28 追加）／登録は1回／調整中は「仮:」）→
    開き方（右上の名前 → アカウント設定 → カレンダー連携。パソコンは左下の名前）→ iPhone（「検索」→「✓」）→ Google（パソコンで「追加」。名前は webcal://… から自動で変わる）→
    注意（反映の遅れ・URLを教えない）。§22 の画面。
  - 「出退勤の時刻に通知を受け取る方法」（従業員向け・2分6秒。`movies/shift-notify-tate`）: 初めて通知をオンにする前提。iPhone の許可ダイアログ・テスト通知・
    「許可しない」を押したときの直し方 → 出勤予定時間・退勤予定時間の通知（マイナス＝退勤予定時間の後）。

## 27. 立替の給与精算（2026-10-07追加）

経費管理アプリ（oominami-business。同じ DB）で従業員が立て替えた経費を、給与と一緒に支払って精算する。
設計の本体は oominami-business の `docs/payroll-reimbursement-plan.md`。

- **対象**: 締めの時点で、経費管理で確認済み・未精算・購入日が締め日以前の立替（給与明細を作る従業員＝在籍中・管理者以外）。全員分を給与で精算する（オーナー判断）。
- **締め**（`closePeriod`）: 経費管理の関数 `expense_payroll_attach(月度, 従業員ID[])` を呼び、従業員ごとの合計を `payslips.expense_reimbursement` に入れる。再締めは関数の中で付け直す。明細の保存に失敗したら `expense_payroll_detach` で戻す。
- **締め解除**（`reopenPeriod`）: `expense_payroll_detach`。経費は元の「未精算」に戻る。
- **支払済み**（`markPaid`）: `expense_payroll_mark_paid(月度, 支払日)`。経費は精算済み（精算日＝支払日）。失敗したら締め済みに戻す。
- **お金の扱い**: 立替精算は給与ではない（実費の払い戻し・非課税）。総支給額・課税対象額・差引支給額（`net_pay`）には入れず、**お振込額 = 差引支給額 + 立替精算**として別に出す。税理士の確認は後日（オーナー判断で、まず作って評価する）。
- **表示**: 締め画面の一覧（立替がある月だけ「立替精算*」「お振込額」の列。締め前は今締めたら乗る見込み）、明細 PDF・従業員の給与明細・明細メール（立替精算・お振込額と**別表「立替の内訳」**＝日付・購入先・品名・金額）、税理士 CSV（「立替精算(非課税・給与外)」「お振込額」の列。立替だけの人も出す）。
- **読み込み**: `src/lib/expense-reimbursement.ts`。締め後は `expense_entries.payroll_period_id = 月度`、締め前は見込みの条件。経費管理の RLS で、管理者は全員分、従業員は自分が立替者の分だけ読める。
- 給与管理は経費のテーブルを直接書き換えない（経費管理の関数を呼ぶだけ）。経費側では、給与に乗った立替の金額・立替者・確認・取消・精算をトリガーで止める。
- マイグレーション: `supabase/migrations/20261008000100_payslips_expense_reimbursement.sql`（`payslips.expense_reimbursement`）。経費管理側は oominami-business の `20261008000000_expense_payroll_reimbursement.sql`。

## 28. 端末承認制（アクセスの厳格化。2026-10-10 記録開始）
メール・パスワードが漏れても、管理者が承認していない端末からはデータを読めないようにする仕組み。
給与管理と経費管理(oominami-business)で共用する(DBが同じ)。

- **オーナー決定(2026-10-10)**: 管理者の新しい端末は「もう1人の管理者が承認」(TOTPは後日検討)／
  経費管理も同時に対応／まず「記録だけ」の期間を設ける。
- **端末の識別**: 端末(ブラウザ)×アプリごとに乱数の合言葉を httpOnly Cookie `oom_dvt` に持たせ、DBには
  SHA-256 だけを置く(`trusted_devices`)。ログイン(JWT の `session_id`)ごとの承認状態は `device_sessions`。
  RLS は Cookie を見られないので、判定は session_id で行う。
- **登録**: middleware がログインごとに1回 `device_register(token, app, label)` を呼ぶ(目印 Cookie `oom_dvs2`=
  `session_id.t|n`(t=iPad の目印あり)、1日で切れる。一致する間は呼ばない)。新しい端末は `pending` になり、本人以外の管理者へ
  Push 通知(`device_notify_pending` → `/api/notify/new-device`、Vault `notify_new_device_url`)。
- **導入時点のログイン(75件)は承認済み**として登録し、その端末が最初に来たときに `approved_how='existing'` で承認済みの端末になる。
- **管理画面「端末」(`/admin/devices`)**: 一覧・承認・取り消し。自分の端末は承認できない(`device_approve` が拒否)。
  操作ログはカテゴリ「端末」。
- **段階**: `app_settings.device_enforcement` = `log`(記録だけ。現在) / `enforce`。`device_session_ok()` は
  `log` の間は常に true。**実際に止めるのは次の段階**で、`is_admin()`・`current_employee_id()`・`ops_is_staff()`・
  `ops_can_view_expense()` と、`auth.uid()` を直接使う RLS 4件に `device_session_ok()` を組み込む。
  あわせて両アプリに「承認待ち」画面を作る(承認されるまでの案内・再確認)。
- **注意**: QR打刻は Safari で開くため、ホーム画面アプリと Safari は別の端末。プライベートブラウズ等で
  Cookie が残らない端末はログインのたびに承認待ちになる。管理者が全員端末を失った場合は、SQL で
  `device_approve` 相当の更新を行う(災害復旧手順に追記予定)。

### 28.1 試験運用と、承認の手間を減らす仕組み（2026-10-11）
マイグレーション `20261011150000_device_enforce_test.sql`・`20261011160000_login_employee_status.sql`。
見本(画面の流れ): https://claude.ai/artifact/NgFNEQoBYqPsUiYmzxnue5

- **試験運用**: `device_enforce_test` に入れたアカウントだけ、全体が `log` のままでも実際にブロックする
  (`device_enforced()`)。RLS の土台 `current_employee_id`・`is_admin`・`is_owner`・`is_leader`・`ops_is_staff`・
  `ops_can_view_expense` と、`employees`・`ops_shared_accounts` の本人ポリシーに `device_session_ok()` を組み込み済み
  (対象でない人は常に true なので影響なし)。追加・削除は SQL:
  `insert into device_enforce_test(auth_user_id, note) select auth_user_id, '試験' from employees where employee_no='2';`
- **画面**: middleware は承認されていない端末(対象者のみ)を `/device-pending` へ移す。目印 Cookie は
  承認済みか対象外のときだけ付ける(承認待ちの間は毎回確かめる)。承認待ちの画面は確認コードの入力と、
  5秒おきの承認確認(管理者が承認すると自動で切り替わる)。ログイン画面の在職確認は `login_employee_status()`
  (承認されていない端末から employees が読めないため)。端末の合言葉はログイン前(ログイン画面を開いたとき)から持たせる。
- **登録直後の自動承認(`approved_how='invite'`)**: アカウント作成(auth.users.created_at)から24時間以内の端末は
  自動で承認し、管理者へ「自動で承認しました」と通知。管理者・取り消された端末がある人は対象外。
  招待リンクを Gmail アプリ内のブラウザで開く人がいるため「最初の1台だけ」にはしていない。
  ⚠️ パスワード再設定と初回登録はどちらも認証方法が `otp` で見分けられないため、メールのリンクではなく作成日時で判定する。
- **確認コード(`code`)**: 承認済みの端末のアカウント設定「別の端末を承認する」で6桁を出す
  (`device_pair_code_create`。10分・1回限り・最新の1つだけ有効・1時間に10回まで)。承認待ちの端末で入力
  (`device_pair_code_redeem`。5回まちがえたら無効)。アカウント設定の欄は対象者にだけ出す
  （2026-10-28〜: 管理者には期間に関係なく出す。下記 28.2）。
- **引き継ぎ札(`handoff`)**: `/install` を承認済みの端末で開くと `device_handoff_create` が札を作り、
  マニフェストのリンクを `/manifest.webmanifest?h=札` にする(マニフェストはルートハンドラ
  `src/app/manifest.webmanifest/route.ts`。札付きなら start_url=`/?h=札`、id は "/" 固定)。
  ホーム画面アプリを初めて開くと middleware が札を Cookie `oom_hof` に預け、ログイン後の登録で承認待ちなら
  `device_handoff_redeem`。24時間・1回限り。札が `<head>` に入るよう `htmlLimitedBots: /.*/`(generateMetadata は /install だけ)。
  **iPhone が実際にこの start_url を使うかは実機確認待ち。**
- ⚠️ **実機で判明(2026-10-11、iOS 18.7)**: ホーム画面に追加した時点で、Safari の Cookie(ログインと端末の合言葉
  `oom_dvt`)がホーム画面アプリへ写される。追加したアプリはログイン不要で開き、Safari と同じ端末・同じログイン
  として扱われる(DB 上もセッション・端末とも1件のまま)。承認済みの Safari から追加すれば、札が無くても承認済み。
  別々になるのは「追加した後」(その後のログアウト・ログインは各自)。以前の「2行になる」は、端末の記録を始める前に
  追加済みだったアプリが別にログインしていたため。札は古い iOS や Safari のデータを消した場合などの保険として残す。
- **試験用の設定**: `device_enforce_test` は auth_user_id か employee_id で指定できる(招待前の新入社員は
  アカウントがまだ無いので employee_id で)。`grace_minutes` で登録直後の自動承認の時間を短くできる(null=24時間)。
  例: `insert into device_enforce_test(employee_id, grace_minutes, note) select id, 10, '新入社員の流れ' from employees where employee_no='T01';`
- **初回登録の後はホーム画面に追加の案内(/install)へ進む**(ホーム画面アプリで登録したときを除く)。
  そこから追加したアプリには札が付く。ログイン中は「あとで追加する(このまま使い始める)」も出す。
  2026-10-28〜 このリンクは案内の枠（`AddToHomeScreenBanner` の `below`）の**下**に出す（青いリンクが先に目に入って
  押されてしまうため。案内を出さない環境・閉じた後は、その場に出す）。
- **招待メールの文面（2026-10-28 修正）**: メールアドレスだけ入れて送信 →確認メールのリンクで「続ける」→パスワード設定
  →続けて出る案内でホーム画面に追加、の順（以前は「パスワードを設定して『登録する』」と、実際の画面と食い違っていた）。
  「メールアプリの中で開いたら Safari（Android は Chrome）で開き直す」旨も書く（`admin/employees/actions.ts` の `inviteEmployee`）。
- **未対応**: 経費管理(oominami-business)の承認待ち画面・確認コード。試験対象の人が経費管理を開くと、
  承認されていない端末ではデータが見えない(画面の案内は無い)。全体の `enforce` の前に作る。

### 28.2 端末一覧の見直しと「記録だけ」の期間の確認コード（2026-10-28、オーナー依頼）
- **端末一覧**（`admin/devices/ui.tsx`）: 「同じ人・同じ端末名」を1行にまとめる処理をやめ、**記録1件=1行**で氏名ごとにくくる
  （氏名の下に従業員Noを小さく。行内で改行しない）。欄は 端末（Mac / Win / iPhone / iPad / Android）・OS・アプリ・状態
  （承認済 / 承認待ち＋承認ボタン / 取り消し済）・承認者（管理者名、または「（導入時から利用）」「（登録直後・自動）」
  「（確認コード）」「（ホーム画面に追加）」）・最終利用・初回。端末名の分解は `lib/device.ts` の `splitDeviceLabel`。
  ⚠️ iOS 26 以降は User-Agent の OS 版が 18.x で止められている（Apple の仕様）ので、OS 欄は Safari の版で読み替える。
- **「アプリ」の判定**: `DeviceHint` が、ホーム画面アプリで開いている間は Cookie `oom_pwa` を付け（ブラウザでは外す）、
  middleware が端末名の末尾に「/ アプリ」を付けて登録する（目印 `oom_dvs2` の値にも含め、変わったら登録し直す）。
- **確認コードは「記録だけ」の期間でも使える**: この端末が承認待ちなら、アカウント設定の上に案内
  （`account/PendingDeviceNotice.tsx`）を出し、`/device-pending` でコードを入れられる（「承認しないで戻る」も可）。
  `/device-pending` は「承認済み」か「対象外かつ承認待ちでもない」ときだけトップへ戻す。管理者のアカウント設定には
  期間に関係なく「別の端末を承認する」を出す（自分の端末は自分で承認できないため）。従業員は制限の対象になってから。
- **わかったこと**:
  - ホーム画面アプリを作り直しても、**承認済みの通常の Safari から追加すれば**同じ端末・承認済みのまま（Cookie が写る）。
    プライベートブラウズや、ログインが切れた Safari から追加すると、新しい端末として承認待ちになる（正しい動き）。
  - 引き継ぎ札は `/install` を承認済みの端末で開いたときだけ出る（プライベートのタブは承認待ちなので出ない）。
  - QR を標準カメラで読むと、Safari がその時開いている側（通常／プライベート）で開く。ログインが度々切れる人は
    プライベートブラウズの可能性がある（2026-10-28 の鈴木さん。未確定）。

## 29. 従業員の書類ダウンロード（給与明細PDF・源泉徴収票。2026-10-10）
- **給与明細PDF**: 従業員の「給与明細」画面の見出し右の「PDF」。管理者の給与明細画面と同じ帳票
  (`admin/close/payslip-pdf.tsx` の `PayslipPdfButton`)。金額は確定済みの payslips の値。時給が月度の途中で
  変わった人の「時給ごとの行」は管理者画面と同じ計算で内訳を取り、合計が確定額と一致するときだけ使う
  (`lib/my-documents.ts` の `buildPayslipResult`)。支払元・印は `payslip_issuer_public()` から取る
  (app_settings は管理者しか読めないため、印字に使うキーだけを返す関数)。
- **源泉徴収票**: 同じ画面の下に、支払のある年ごとのボタン。年の途中の年は「途中経過」と明記
  (正式なものは年明け)。`components/WithholdingSlipButton.tsx`(受給者交付用の様式に沿った自前の帳票。
  色は16進数・寸法は mm、`captureSheetToPdfBlob` で撮る)。集計は `lib/withholding-slip.ts`(テストあり):
  支払日の年で集計、支払金額=課税対象額(総支給−交通費)の合計、源泉徴収税額=源泉所得税の合計。
  年末調整をしないので給与所得控除後の金額等は空欄、乙欄の月があれば「乙欄」に○、甲欄の月があれば摘要に
  「年末調整未済」。中途就職/退職は入社日・退職日の項目が無いため最初/最後の勤務日で代用。
- **本人の住所・電話・生年月日**: アカウント設定「住所・連絡先」(従業員のみ)。`employee_profiles`
  (本人と管理者だけが読める。employees には本人の更新権限を与えない方針のため別テーブル)。
- **支払者**: 管理者の設定「源泉徴収票(支払者)」(`employer_address`/`employer_name`/`employer_phone`。
  名称が空なら会社名)。
- **管理者の源泉徴収票(2026-10-11)**: 年ごとに在職・退職の全員分を出せる
  (退職者はログインできないため。退職者は年の途中でも「途中経過」にしない)。支払額・税額とも0円の人は出さない。
  2026-10-12 に独立画面 `/admin/withholding` とメニューを廃止し、給与明細画面の表の下(`admin/close/withholding.tsx`、`?y=YYYY`)へ。
  表は 氏名(左右スクロールで固定)｜状態｜[PDF]｜支払金額｜源泉徴収税額｜住所・生年月日(No は出さない)。途中経過は年度ボタンの右に
  赤字で「YYYY/MM/DD 時点の途中経過」、PDF ボタンの文字は「PDF」だけ。
- **未入力の扱い(2026-10-12)**: PDF に「(未入力)」は出さず空欄。住所・生年月日が空なら [PDF] を押したときに確認ダイアログ
  (「出力」「キャンセル」)。`WithholdingSlipButton` の変更なので従業員の画面でも同じ。システム管理者に届く伏せ字は「入力あり」扱い。
- **権限の分離(2026-10-11)**: `employees.is_owner`(オーナー=M001)。個人情報(`employee_profiles`)は
  本人とオーナーだけが直接読める(RLS)。システム管理者には `employee_profiles_for_admin()` が全角「＊」・
  半角「*」の伏せ字にして返す(生年月日は "****-**-**")。オーナーは従業員画面の「個人情報」で編集できる
  (`updateEmployeePersonalInfo`)。オーナーの付け外しは従業員画面の管理者の行「権限(システム管理者/オーナー)」で、**オーナーだけ**が行える
  (`setEmployeeOwner`。トリガー `guard_employee_owner` でも、オーナー以外の変更と自分自身の変更を拒否。
  マイグレーション `20261011190000_owner_toggle_by_owner.sql`)。一覧のバッジも「オーナー」「システム管理者」。
  Supabase のダッシュボードから直接見れば見える(オーナーの意向で「アプリでは見せない」位置づけ)。
- **🐛 帳票の文字が下にずれる(2026-10-11)**: html2canvas(本家)は文字の基準線を「見えない div に置いた1pxの img」
  の位置で測るが、Tailwind の `img{display:block}` で img が改行され、全文字が下にずれていた。測定は**元の document**
  で行われる(onclone では効かない)ので、`captureSheetToPdfBlob` の撮影中だけ元の画面に
  `body > div[style*="visibility: hidden"] > img{display:inline}` を入れる(`fixFontMetricsProbe`)。給与明細PDFにも効く。

## 30. 管理者メニューと画面構成の整理（2026-10-12、オーナー依頼）
管理者の「その他」メニューが増えすぎたため、設定画面と全体を組み替えた。

| 項目 | 変更前 | 変更後 |
|---|---|---|
| テスト送信（税理士向けメール） | 設定画面の独立した欄 | 設定画面「メール設定」の枠の一番下 |
| イベントの種類と色 | 設定画面 | 営業カレンダー画面の一番下（`admin/calendar/event-types.tsx`） |
| シフト予定表（1日始まり）・勤務表ロック・QR打刻の位置設定 | 設定画面 | 「営業と勤務」画面の下部（部品と保存アクションは `admin/settings/` のまま） |
| 勤務ルール（表示方法の切替・文書アップロード） | 設定画面 | 廃止。表示は「営業と勤務」から組み立てた画面に固定 |
| 税額表 | 独立メニュー `/admin/tax-table` | 設定画面の一番下（`admin/settings/tax-table.tsx`） |
| 源泉徴収票 | 独立メニュー `/admin/withholding` | 給与明細画面の表の下（§29） |
| 営業と勤務時間 | メニュー名・画面名 | 「営業と勤務」。上部の「← 営業カレンダー」は削除 |
| 勤務ルール（メニュー） | 表示画面（PC はモーダル） | `/admin/work-rules`: 説明＋「営業と勤務」へのリンク＋「勤務ルールの表示」（/work-rules へ遷移） |
| ホームページ（メニュー） | ホームページを別タブで直接表示 | `/admin/calendar/preview`（URL 設定・本日の営業・営業カレンダー・「ホームページを表示」。§24.4） |
| 営業カレンダー画面の右上 | 4つのアイコン | 「ポスター」だけ（文字付き） |
| ポスター画面 | タイトル・説明・戻るリンクあり | 年月と PDF/画像 だけ |
| 従業員の「営業カレンダー」 | `/calendar/embed` を別タブ | ポスター画面 `/business-calendar`（§24.6） |

- 設定画面に残るのは メール設定（＋テスト送信）・給与明細PDF(支払元・印)・源泉徴収票(支払者)・源泉徴収税額表 の4つ。
- 旧URL `/admin/tax-table`→`/admin/settings`、`/admin/withholding`→`/admin/close` は `next.config.ts` の `redirects` で転送。
- 勤務ルールの旧データ: ストレージ work-rules バケットの文書と app_settings の `work_rules_*`、`get_work_rules_meta()` は
  参照しなくなっただけで残している（§10.2）。`work-rules/actions.ts`（`getWorkRulesUrl`）と PC サイドバーのモーダルは削除。
  `/work-rules` は `?embed=1`（「閉じる」を出さない）と同一オリジンの iframe 許可を残している。
- 管理者ナビの選択中の判定（`admin/nav.tsx` の `isActive`）は、関連情報の画面（`RELATED_HREFS`）も「より詳しいメニュー」として扱う
  （`/admin/calendar/preview` を開いているとき「営業カレンダー」を選択中にしないため）。
  ⚠️ 判定は「より詳しいメニューが一致**しない**とき選択中」なので先頭の `!` を消さないこと（10-12 の改修で抜け、
  「営業と勤務」で「営業カレンダー」が反転＝ほかのメニューは選択中にならない不具合になった。10-13 修正）。
- 「営業と勤務」の下部は シフト予定表・勤務表ロック・**QRコード無しの打刻**（2026-10-13。§7.5）・QR打刻の位置設定 の順。

## 31. 経費管理を同じアドレスで開く(2026-10-12、オーナー依頼)

従業員の個人スマホにアプリ(ホーム画面アイコン)を増やさずに経費管理(`oominami-business`)を使ってもらうため、
経費管理を給与管理と同じアドレスの **`/expense`** の下で動かす。

- **中継**: `worker.ts`(wrangler.jsonc の main)が OpenNext の worker を包み、`/expense` と `/expense/*` を
  サービスバインディング `EXPENSE`(Worker `oominami-business`)へ渡す。それ以外は従来どおり。中継したリクエストは
  給与管理の middleware を通らない(ログイン確認・端末の登録は経費管理側)。経費管理は `basePath: "/expense"`。
- **ログイン・端末承認**: 同じアドレスなので Supabase のログイン Cookie と端末承認の合言葉(`oom_dvt`)が共通。
  端末(trusted_devices)はユーザー×合言葉で決まるので、承認も共通になる。登録済みの目印は分ける
  (給与管理 `oom_dvs2`、経費管理 `oom_dvs2_exp`。共通だと経費で付いた目印を見て給与管理が承認待ちの判定を飛ばすため)。
  ログアウトはどちらでしても両方からログアウトする。
- **メニュー**: PC のサイドバーは、従業員は「管理者へ✉️」の下に「経費の入力」、管理者は「関連情報」の下に「経費へ」（2026-10-13 に「経費管理へ」から短縮）。
  スマホの「その他」は、どちらも(経費管理の「給与管理へ」も)「アプリの解説」の下・ログアウトの上。給与管理の画面ではないので `Link` ではなく `<a href="/expense">`。経費管理のメニューには「給与管理へ」
  (店舗共有アカウントには出さない)。
- **アプリ切り替えの見た目**(2026-10-12 オーナー依頼): ほかのメニューと区別するため、行き先のアプリのテーマ色の地に白い枠・太字・右端に
  左右の矢印(給与管理の「経費へ」「経費の入力」は経費のグリーン `#1b4332`、経費管理の「給与管理へ」は給与の紺 `#152449`)。
  白地に紺の反転は、給与管理では「選択中のメニュー」と同じ見た目になるので使わない。
- **ホーム画面アプリ**: 給与管理のマニフェストは scope `/` なので、給与管理のアイコンから開いた経費の画面はアプリの中に表示される。
  経費管理のマニフェストは id・scope・start_url とも `/expense` なので、`/expense` を開いて「ホーム画面に追加」すれば
  経費だけの別アイコンにもできる(店の iPad の共有アカウント・経費だけ使う人向け)。
- **旧アドレス**: https://oominami-business.shinsekai.workers.dev は経費管理の `worker.ts` が新アドレスへ 302 転送する。
- ⚠️ 給与管理に `/expense` で始まる画面を作らないこと(経費管理へ中継されて届かない)。経費管理の Worker 名を変えるときは wrangler.jsonc の services も直す。

## 32. 無料プランの CPU 時間の上限(Error 1102)への方針(2026-10-18、オーナー決定)

Cloudflare Workers は**無料プランのまま続ける**(Paid にはしない)。無料プランの CPU 時間は1回 10ms が上限で、
大きく超えると Error 1102 で打ち切られる(多少の超過は見逃されるので、普段は通りまれに失敗する)。経費管理(`/expense`)も同じ。

### 作るときのルール
- **件数の多い一覧をサーバーで全件読んで client component に丸ごと渡さない**。ブラウザから読む(RLS で守られていることを
  必ず確認する)か、件数を絞る。例: 操作ログ(`admin/logs/LogsView.tsx` の `fetchAllLogs`)。1,500件を埋め込んで 440〜630ms だった。
- **1回の操作で重い処理を繰り返さない**(メールの一斉送信・暗号計算など)。分けて送るか、DB 側(pg_cron)で動かす。例: 7/29 の給与明細の一斉配信。
- PDF・画像・Excel の作成はブラウザで行う(今どおり)。
- 日付の書式は `src/lib/jst-format.ts` を使う(`toLocaleString("ja-JP", {...})` を1件ごとに呼ぶと書式の準備が毎回走って重い)。

### 確認
- 大きな変更をデプロイしたら、Workers Logs でその画面の CPU 時間を見る。目安は**中央値が数十 ms 以内**。
  最大だけが 100〜300ms なのは、新しい実行環境で初めて表示した回の準備の時間(Next.js 一式の読み込み)で、作りの問題ではない。
- **月1回 `node scripts/cpu-report.mjs`** を実行する(日ごとの 1102 の件数・画面ごとの CPU 時間の順位。両方の Worker)。
  Workers Logs は無料プランだと 3 日分しか残らないので、気になる画面はその週のうちに見る。
- 見張る対象: 経費管理の操作ログ(`/expense/admin/history`。全期間を読む。2026-10-18 時点で 89件・1年ほどで重くなる見込み)。

### 出たとき
- 両アプリの SW の復帰画面(「もう一度読み込む/前の画面に戻る/ホームへ」。`scripts/generate-sw.mjs` の `RECOVERY_SNIPPET`)で戻れる。読み込み直せば通る。
- ⚠️ **ボタンで送る操作(サーバーアクション)が打ち切られると、画面は「送信中...」のまま止まり、何も表示されない**(SW の復帰画面は
  画面の読み込みのときだけ)。2026-10-28、初回登録(`/register`)の「送信」で発生(開始 12ms で打ち切り)。再読み込みして押し直せば通った。
  Next.js は打ち切りの HTML を受けると「An unexpected response was received from the server.」を投げるが、画面で受け止めていなかった。
  **対応済み(2026-12-08)**: 未ログインの画面のボタン(初回登録 `/register`・ログイン `/login` と「パスワードを忘れたら」・
  パスワード設定 `/set-password`)は、失敗を必ず受け止めてボタンを戻し、「送信できませんでした(…)。もう一度押してください。」
  (`RETRY_MESSAGE`)を赤字で出す。返事が **30秒**来ないとき(回線が切れたとき)も同じ(`withTimeout`)。部品は `src/lib/submit-retry.ts`。
  配信画面(「メール送信」の一斉報知)と同じく、ボタンの状態は自前で持ち `finally` で戻す(画面を移るときだけは戻さない)。
  押し直しても困らない: 確認メール・再設定メールは送り直すだけ(連続送信は Supabase が待ち時間を案内)、パスワード設定は
  前回が通っていれば same_password になり成功と同じに扱う。Supabase への通信の失敗(`isAuthRetryableFetchError`)は
  「パスワードが違う」「セッションが確認できません」と区別して、押し直しを案内する。ログイン直後の在籍確認が通信の失敗で
  確かめられないときは、ログアウトしてから押し直しを案内する(以前は「パスワードが違う」と出ていた)。
  操作ログ・初回ログインの通知は10秒で待ち切って先へ進む(失敗しても無視するのは以前どおり)。

### やらないと決めたこと
- **メニューの先読み(Link の prefetch)は止めない**。止めると 1102 は減るかもしれないが、画面の移動が遅く感じる可能性がある(オーナー判断)。
  なお、画面を開くたびにメニューの全画面を先読みしており、リクエストの大半はこれ(管理画面で約15件/回)。
- 定期アクセスで実行環境を温める仕組み(温まるのが別の拠点になりがちで確実でない)。

## 33. ダミー従業員（本番で使うテスト用の見えない従業員。2026-10-28、オーナー依頼）

- `employees.status` に `'dummy'` を追加（`active` / `retired` / `dummy`）。在籍の判定は `src/lib/employee-status.ts` の `isWorkingStatus`・`WORKING_STATUSES`（ダミーも在籍と同じ）。
- **見えるのはシステム管理者（オーナー以外の管理者）とダミー本人だけ**。オーナー・一般の従業員には給与管理・経費管理のどの画面にも出ない（シフト表・従業員の選択肢・お知らせ・操作ログ・端末一覧も含む）。ダミーからは他の従業員の情報が通常どおり見える。
- 守り方（`supabase/migrations/20261028120000_dummy_employees.sql`）:
  - `public.can_see_dummies()`（システム管理者・ダミー本人なら true）と、`dummy_employee_ids()`・`dummy_auth_ids()`。
  - 従業員と従業員に紐づく表に RESTRICTIVE ポリシー `*_hide_dummy` を足す（既存のポリシーに「かつ」で掛かる）。経費の `expense_entries`・`expense_recurring`・`ops_activity_logs`・`ops_guide_views` も同じ。
  - RLS を通らない SECURITY DEFINER の関数（`get_shift_roster`・`get_shift_status`・`get_employee_names`・`ops_staff_list`・`ops_account_names`・`device_list`・`device_enforce_test_list`）は関数の中で絞る。
  - 管理者あての通知: 端末の承認依頼・初回ログインは、ダミーのことはオーナーに送らない（システム管理者には送る）。未打刻の通知はオーナーも受け取る一括の通知なので、ダミーは対象外。本人あての通知（シフトのリマインド・シフト変更）はダミーにも届く。
  - **従業員に紐づく新しい表を作るときは、同じ形の `*_hide_dummy` ポリシーを足すこと**。
- 給与: ダミーも明細を作り、明細を送付する。締め画面の明細一覧ではダミーの行に印を付けるが、**月の合計には入れない**。税理士向けの CSV・メール・明細一覧 PDF には入れない（ダミーがいるときは、PDF 用にダミーを除いた表を画面外に描いて撮る。`admin/close/page.tsx`）。経費の月次集計（税理士に出す PDF・CSV）からも外す（経費の `report-data.ts`）。
- ダミーにする・やめるのは、従業員管理の詳細の「ダミーにする」（システム管理者だけ）。一覧の「ダミー」タブで一覧できる。
- 既知の制限: ダミーが他の人のシフトを変えると、その人へのシフト変更通知に変更した人としてダミーの名前が出る。
- 「ダミー」の印（`components/DummyBadge.tsx`）が付くのは従業員一覧・締め画面の明細一覧・操作ログの絞り込み。シフト表・勤務表・端末一覧は名前だけ。
- ⚠️ ポリシーで `= any ((select f()))` と書くと、副問い合わせが「配列の集合」扱いになり `uuid = uuid[]` のエラーになる。
  `= any ((select f())::uuid[])` と型を明示する（1回目の反映で失敗し、全体が取り消された）。
- 現在のダミー: バイト太郎（No 2）・バイト次郎（E012）・バイト三郎（E013。招待→登録→ホーム画面追加の流れの試験用。2026-10-28 作成）。
  3人とも端末承認の試験対象（`device_enforce_test`）。

## 34. 時刻・数値の入力欄（2026-11-01、オーナー依頼）

- **時刻は `TimeInput`**（`src/components/TimeInput.tsx`）。`<input type="time">` は使わない。テンキーの数字だけで打てる:
  1〜2桁は「時」（9→9:00）、3〜4桁は末尾2桁が「分」（900→9:00、2300→23:00、1530→15:30）。欄を出たとき・Enter で整える
  （Enter はフォーム送信の前に `flushSync` で反映）。読めない値は消さずに残し、保存時のチェックで知らせる。
  `maxMinutes`（既定 23:59。営業時間は `BUSINESS_TIME_MAX` = 47:59 で翌日の時刻も書ける）、`pad`（「09:00」と2桁にする）。
  使っている欄: 営業時間・シフト枠・休憩・営業カレンダー・シフト予定表の変則勤務・勤務表の出勤/退勤。
- **数値は `NumericInput`**（`src/components/NumericInput.tsx`）。`<input type="number">` の代わり。既定は数字だけ、
  `negative` / `decimal` / `hyphen`（郵便番号）で足せる。min/max/step はブラウザでは効かないので、範囲は保存側で調べる。
- 土台は `AsciiInput`（`src/components/AsciiInput.tsx`）。PC/Mac で日本語入力（かなモード）のまま打たれたら、変換が始まった時点で
  確定させて半角に直す。変換中に値を書き換えると「１２３」が「112123」のように二重に入るため、変換中は打った文字をそのまま見せ、
  確定後に半角にして親へ渡す（家計簿アプリ kakeibo と同じ方式）。確定のため一瞬フォーカスを外す間は親の onBlur/onFocus を呼ばない。
- 文字の変換は `src/lib/input-normalize.ts`（`toHalfWidthNumeric` / `sanitizeNumeric` / `parseTimeText` / `normalizeTimeText`。
  テスト `input-normalize.test.ts`）。かなモードの「。」「ー」も . と - に戻す。
- 勤務表の保存（`timesheet/schema.ts`）は「900」「９：００」もサーバー側で HH:MM に直して受ける。営業カレンダーの
  `parseTimeInput` も同じ関数で読む。
- 新しい画面・新しいアプリにも同じ部品を使う（CLAUDE.md・スキル numeric-time-inputs）。
