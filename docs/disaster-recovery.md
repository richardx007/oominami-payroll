# 障害復旧手順書（バックアップと再構築）

このシステムが失われた場合に作り直すための手順と、そのために必要な備えをまとめる。

> **結論: Git だけでは再構築できない。**
> コードは Git にあるが、**シークレット・各サービスの設定・DBのデータ**は Git に無い。
> 「Git + データバックアップ + この手順書 + パスワードマネージャ」の4点が揃って初めて復旧できる。

---

## 1. 何がどこにあるか

| 対象 | 保管場所 | 失われたときの影響 |
|---|---|---|
| アプリのコード | GitHub `richardx007/oominami-payroll` | 大（作り直し） |
| DBのスキーマ・データ | **GitHub `oominami-payroll-backups`（毎日自動）** | 致命的 |
| 認証ユーザー（auth.users） | 同上（`auth_data.sql`） | 全員が再登録に |
| シークレット類 | **パスワードマネージャ（要・人手で管理）** | 再発行で対応可 |
| Supabase の各種設定 | Supabase ダッシュボードのみ → 本書 §4 に手順 | 中（手作業で再設定） |
| Cloudflare の設定 | Cloudflare ダッシュボードのみ → 本書 §5 に手順 | 中（手作業で再設定） |
| 勤務ルール文書（Storage） | Supabase Storage のみ | 小（再アップロードで可） |
| 業務管理のレシート画像（Storage `expense-receipts`） | **Google ドライブ（毎日自動・§2.3）** | 大（紙の原本が無いと経費の証憑が失われる） |

**Supabase の無料プランには自動バックアップが無い**（Pro以上のみ）。公式ドキュメントでも
無料プランは `db dump` で自分でエクスポートしオフサイト保管することが推奨されている。
また **プロジェクトを削除すると、Supabase 側のバックアップも含めて完全に消える**。

---

## 2. 毎日のバックアップ（自動）

`.github/workflows/backup.yml` が毎日 JST 00:17 に実行され、
プライベートリポジトリ `oominami-payroll-backups` に以下をコミットする。

| ファイル | 内容 |
|---|---|
| `schema.sql` | テーブル・RLSポリシー・関数・トリガ・権限（**再構築の土台**） |
| `data.sql` | 業務データ（public スキーマ） |
| `auth_data.sql` | 認証ユーザー（`auth.users` / `auth.identities`） |

取得には **`pg_dump` を直接**使う（Supabase CLI は使わない）。CLI は `pg_dump` を
コンテナ内で実行する際に接続URLを解析し直すため、**Session pooler 用のユーザー名
`postgres.<project-ref>` が `postgres` に落ちて認証に失敗する**（2026-07-28に判明。
CLIをやめて `pg_dump` を直接叩いたところ同じ資格情報で認証が通った）。

> ⚠️ **`pg_dump` はサーバーと同じメジャーバージョンが必要**（古いと
> `aborting because of server version mismatch` で失敗する）。GitHub の ubuntu ランナーには
> 16 系が入っているため、PGDG から 17 を入れたうえで **`/usr/lib/postgresql/17/bin` を
> PATH の先頭に入れる**こと。入れ忘れると `/usr/bin/pg_dump`（16系）が使われる。

- **世代管理は Git の履歴そのもの。** 「3日前の状態」は `git show HEAD~3:data.sql` で取り出せる。
  保存期間の上限が無いため、**賃金台帳の5年（当分の間3年）保存義務**にも対応できる。
- 内容に変更が無い日はコミットされない。実行の記録は GitHub の Actions のログに残る。
- **失敗すると GitHub からオーナー宛にメールが届く。** 届いたら放置しないこと。

### 実行結果の確認（管理画面の「操作ログ」）

GitHub を見に行かなくても、**管理画面の「操作ログ」に毎日の結果が残る**。

| 種別 | 意味 |
|---|---|
| `バックアップ`（グレー） | 正常終了。詳細に「コミット済み / 変更なし」とファイルサイズ |
| `バックアップ警告`（オレンジ） | 正常終了したが、**トークンの期限が30日以内**。§2.2 の再発行が必要 |
| `エラー`（赤） | 失敗。詳細にある Actions のURLでログを確認する |

記録はワークフローから `activity_logs` に直接 INSERT している（アプリ経由ではないため
`actor_name` は「自動バックアップ」固定）。**記録に失敗してもバックアップ自体は止めない**
（`continue-on-error`）。

## 2.2 バックアップ用トークンの再発行（有効期限が来たら）

`BACKUP_REPO_TOKEN` には有効期限がある（既定1年）。**切れるとバックアップが静かに止まる**ため、
以下のいずれかで気づけるようにしてある。

1. **管理画面の操作ログに `バックアップ警告`** が出る（残り30日から毎日）
2. GitHub の Actions 実行結果の Summary に警告が出る
3. GitHub 自身からも期限切れ予告のメールが届く

### 再発行の手順

1. https://github.com/settings/personal-access-tokens で古い `payroll-backup` を開く
   - **「Regenerate token」**があればそれが最短（権限設定を引き継げる）
   - 無ければ「Generate new token」で新規作成し、下記と同じ設定にする
2. 設定内容（新規作成の場合）
   - Token name: `payroll-backup`
   - Expiration: 1年
   - Repository access: **Only select repositories** → `oominami-payroll-backups` のみ
   - Permissions → Repository permissions → **Contents: Read and write**
   - 発行後、**表示されたトークンをコピー**する（**この画面を閉じると二度と見られない**）
3. https://github.com/richardx007/oominami-payroll/settings/secrets/actions を開き、
   **Repository secrets** にある下記の値を、取得したトークンで更新する（鉛筆アイコンから編集）

   | 名前 | 値 |
   |---|---|
   | `BACKUP_REPO_TOKEN` | 手順2でコピーしたトークン |

4. Actions から「Daily backup」を手動実行し、成功すること・操作ログの警告が消えることを確認

### 必要な Secrets（このリポジトリの Settings > Secrets and variables > Actions）

| 名前 | 値 |
|---|---|
| `SUPABASE_DB_PASSWORD` | Supabase のDBパスワード（**そのまま**。URLエンコード不要） |
| `BACKUP_REPO_TOKEN` | バックアップ先リポジトリへ push できる Personal Access Token |

接続文字列はワークフロー内で `DB_HOST` / `DB_PORT` / `DB_USER`（ファイル冒頭の `env`）と
パスワードから組み立てる。手で組み立てると失敗しやすいため機械的に作る。

> ⚠️ **Session pooler のユーザー名は `postgres.<project-ref>`。**
> ただし **`password authentication failed for user "postgres"` というエラーからは原因を判別できない。**
> Session pooler はプロジェクトを識別したあと内部では `postgres` として認証するため、
> ユーザー名を正しく送っていても文言は常に `user "postgres"` になる。
> このエラーが出たら、パスワード・ユーザー名・**接続URLを解析し直すツール（Supabase CLI）**の
> いずれかを疑うこと。ワークフローには接続テストのステップを入れてあるので、
> そこで通るかどうかで資格情報の問題かダンプ側の問題かを切り分けられる。
> また **直結（`db.<ref>.supabase.co`）は使えない**（GitHub Actions は IPv4 で、Supabase の
> 直結は IPv4 だと有料アドオンが必要）。**Transaction pooler（6543）では `pg_dump` が動かない**ため、
> 必ず **5432 の Session pooler** を使う。

## 2.3 業務管理のレシート画像のバックアップ（Google ドライブ・2026-09-28〜）

同じ DB を共用している業務管理（`oominami-business`）のレシート画像は、Storage のファイルなので
`pg_dump` では取れない。`backup.yml` の **`receipts` ジョブ**（DB の `dump` ジョブとは別ジョブ）が、
毎日 `expense-receipts` バケットの中身を rclone で **店用の Google アカウントのドライブ** の
`oominami-receipts-backup/expense-receipts/` へコピーする（自分用のクライアントID。2026-12-14〜）。
Secrets に `GDRIVE_CLIENT_ID` が無いときは、rclone 標準の共有クライアントIDで旧フォルダ `oominami-backups/expense-receipts/` へコピーする。
**旧フォルダは消さない**（2026-12-12 までの分と、保存期間で Supabase から消したレシートの原本は旧フォルダにだけある）。

- `rclone copy --ignore-existing`: 新しいファイルだけを足す。**Supabase 側で消えてもドライブからは消さない**（`sync` は使わない）
- **保存期間を過ぎたレシートの削除（2026-10-04〜）**: コピーのあと、購入日が業務管理の設定（既定 3 年）より古いレシートのうち**ドライブにあることを確かめたものだけ**を Supabase から消し、業務管理の `expense_receipts.purged_at` に記録する（業務管理の DB 関数 `expense_receipts_purge_targets()` / `expense_receipts_mark_purged()`）。ドライブからは消さないので、**古いレシートの原本の画像はドライブにだけ残る**。ドライブに無いものがあれば消さずに残し、ジョブを失敗にする。紙の原本は 7 年保管する運用
- ドライブの権限は `drive.file`（rclone が作ったファイル・フォルダだけが見える）。コピー先フォルダは初回に rclone が作る。
  **ドライブ上でこのフォルダを手で作り直したり移動したりしない**（rclone から見えなくなり、別のフォルダを作ってしまう）
- コピー後、ドライブ側の件数が Supabase 側より少なければ失敗にする（取りこぼし検知）
- 結果は操作ログに `レシートのバックアップ`（件数・容量）、失敗は `エラー` で残る

### 必要な Secrets（`SUPABASE_DB_PASSWORD` は dump ジョブと共用。操作ログへの記録に使う）

| 名前 | 値・作り方 |
|---|---|
| `SUPABASE_S3_ACCESS_KEY_ID` | Supabase ダッシュボード > Project Settings > **Storage** > S3 Connection > **New access key** の Access key ID |
| `SUPABASE_S3_SECRET_ACCESS_KEY` | 同上の Secret access key（**作成時に一度しか表示されない**） |
| `GDRIVE_CLIENT_ID` / `GDRIVE_CLIENT_SECRET` | 自分用の Google OAuth クライアント（下の「自分用のクライアントIDの作り方」）。未設定なら共有クライアントIDになる |
| `GDRIVE_RCLONE_TOKEN` | 手元の Mac で `rclone authorize "drive" "$(printf '{"scope":"drive.file","client_id":"%s","client_secret":"%s"}' '<クライアントID>' '<シークレット>' \| base64)"` を実行 → ブラウザで**店用の Google アカウント**でログイン・許可 → 表示された `{"access_token":...}` の JSON 全体（新しい rclone は `eyJ...` の base64 で出す。そのまま登録してよい。`backup.yml` が戻して使う）。**トークンはクライアントIDごと**なので、クライアントIDを替えたら取り直す（共有クライアントIDのときは `rclone authorize "drive" "eyJzY29wZSI6ImRyaXZlLmZpbGUifQ"`） |

> ⚠️ S3 アクセスキーは RLS を通らず**全バケットを読み書きできる**。GitHub Secrets とパスワードマネージャ以外に置かない。
> 漏れたらダッシュボードで削除して作り直す。

登録は `gh secret set <名前> -R richardx007/oominami-payroll`（値は貼り付けを求められる）。

### 失敗したとき: Google ドライブの `403 rateLimitExceeded`（2026-10-14 に発生）

`Error 403: Quota exceeded ... consumer 'project_number:202264815644'` / `rateLimitExceeded` は、rclone 標準の
**共有クライアントID**（世界中の rclone 利用者と Drive API の上限を共有）が一時的に上限を超えただけ。設定・トークンの問題ではない。
削除ステップの前で止まるのでデータは失われない。

- 対応: Actions の該当 run で **Re-run failed jobs**（`gh run rerun <run_id> --failed`）。または翌日の自動実行を待つ（`--ignore-existing` で足りない分が入る）
- 何日も続くとき: Google Cloud で自分用の OAuth クライアントID（デスクトップアプリ・Drive API を有効化）を作り、
  Secrets に `GDRIVE_CLIENT_ID` / `GDRIVE_CLIENT_SECRET` を追加して `backup.yml` の receipts ジョブに
  `RCLONE_CONFIG_GDRIVE_CLIENT_ID` / `RCLONE_CONFIG_GDRIVE_CLIENT_SECRET` として渡す。
  トークンはそのクライアントIDで取り直す（`rclone authorize "drive" "<base64>"`。`<base64>` は `{"scope":"drive.file","client_id":"…","client_secret":"…"}` を base64 にしたもの）→ `GDRIVE_RCLONE_TOKEN` を更新。
  （2026-10-14 は様子見。**2026-12-13 に再発し、12-14 の再実行も同じエラーだったため切り替えた**。手順は下）

### 自分用のクライアントIDの作り方（2026-12-14）

1. https://console.cloud.google.com/ に**店用の Google アカウント**でログインし、新しいプロジェクトを作る（名前は例: `oominami-backup`）
2. 「API とサービス」>「ライブラリ」で **Google Drive API** を有効にする
3. 「Google Auth Platform」（旧「OAuth 同意画面」）: User Type は**外部**、アプリ名・メールは店用アカウント。
   スコープは足さなくてよい（`drive.file` は審査不要）。
   **「対象」で「アプリを公開」して本番環境にする**（テスト中のままだとトークンが **7日で切れる**）
4. 「クライアント」>「クライアントを作成」で種類を **デスクトップ アプリ** にして作成 → クライアントID とシークレットを控える
5. 手元の Mac で上の表の `rclone authorize ...` を実行（「このアプリは Google で確認されていません」と出たら「詳細」→「（安全ではないページ）に移動」）→ 出た JSON を控える
6. Secrets に `GDRIVE_CLIENT_ID`・`GDRIVE_CLIENT_SECRET`・`GDRIVE_RCLONE_TOKEN`（取り直したもの）を**3つまとめて**登録する。
   クライアントIDとトークンの組み合わせが違うと `invalid_client` / `unauthorized_client` で失敗する
7. Actions の「Daily backup」を手動実行（Run workflow）し、操作ログの `レシートのバックアップ` を確認。
   `drive.file` では共有クライアントIDが作った旧フォルダが見えないため、初回は新フォルダ `oominami-receipts-backup/` に全件（約50MB）を入れ直す

### 復元（Supabase 側のレシートが失われたとき）

ドライブの `oominami-receipts-backup/expense-receipts/`（2026-12-12 までと期限切れで消した分は旧 `oominami-backups/expense-receipts/`）の中身は、Storage と同じ `{経費ID}/{ファイルID}.jpg` の並び。
新しいプロジェクトに `expense-receipts` バケット（業務管理のマイグレーションで作られる）を用意し、
同じ環境変数で rclone を設定して `rclone copy gdrive:oominami-receipts-backup/expense-receipts supa:expense-receipts`
（旧フォルダは共有クライアントIDのトークンでないと見えない。ドライブの画面から手でダウンロードしてもよい）
（コピー元とコピー先を逆にするだけ）。`expense_receipts` テーブルの行は DB のバックアップ（`data.sql`）に入っている。

---

## 3. データを復元する

```bash
# バックアップ取得
git clone https://github.com/richardx007/oominami-payroll-backups.git
cd oominami-payroll-backups
# 特定の日付に戻したい場合は git log で探して checkout する

# 新しい Supabase プロジェクトの接続文字列に対して流し込む
# 順序は必ず schema → auth_data → data。data.sql が auth.users を参照する外部キーを
# 持つため、auth_data.sql より先に data.sql を流すと外部キー制約違反で失敗する
# (2026-07-29 の復元テストで実際に発生・確認済み)。
psql "<新プロジェクトの接続文字列>" -f schema.sql
psql "<新プロジェクトの接続文字列>" -f auth_data.sql
psql "<新プロジェクトの接続文字列>" -f data.sql
```

`schema.sql` 実行時に出る以下のエラーは想定内(空のプロジェクトでも発生する)なので無視してよい。

- `schema "public" already exists`(新規プロジェクトには最初から `public` スキーマがあるため)
- `permission denied to change default privileges`(pooler接続ユーザーはスーパーユーザーではないため。Supabase側の既定権限で運用上は問題ない)

**復元後に必ず確認すること**

- 従業員がログインできる（auth.users が入っているか）
- 給与明細画面で過去の月度が正しく表示される
- QR打刻ができる（`app_settings` の `clock_*` が入っているか）

---

## 4. Supabase を作り直す場合の設定（Git に無い）

新しいプロジェクトを作ったら、以下を**手作業で**再設定する。

1. **Authentication > URL Configuration**
   - Site URL: 本番URL（例 `https://oominami-payroll.shinsekai.workers.dev`）
   - Redirect URLs: 同上（`/auth/callback` を含むパスが通ること）
2. **Authentication > Emails（最重要）**
   - **「Magic Link」「Reset password」「Confirm signup」の3つとも** `{{ .TokenHash }}` を使う
     リンクに書き換える。**1つでも既定のままだと認証が壊れる**
     （設計書§4／スキル `.claude/skills/supabase-invite-auth/` に詳細）
   - 「Confirm signup」は忘れやすく、初回招待だけが失敗する形で表面化する
3. **Authentication > SMTP Settings**: 自社Gmailのカスタム SMTP を設定
4. **Storage**: `work-rules` バケットを作成（`schema.sql` に含まれるが、**中のファイルは含まれない**）。
   勤務ルール文書は管理画面から再アップロードする
5. 新しい URL・キーを Cloudflare 側（`wrangler.jsonc` の vars）に反映する
6. **pg_cron の定期ジョブ**（`cron` スキーマはダンプに含まれないことがあるため `select jobname from cron.job;` で確認し、無ければ登録）
   - 未打刻通知 `punch-alerts`: `supabase/migrations/20260804070000_punch_alert_cron.sql` 末尾の復元手順（Vault 登録が必要）
   - 営業カレンダーの祝日同期 `jp-holidays-request` / `jp-holidays-apply`: `20260917100000_business_calendar.sql` の
     `cron.schedule(...)` 2行を実行（シークレット不要）。復元直後は `select public.request_jp_holidays_sync();` →
     数秒後に `select public.apply_jp_holidays_sync();` で祝日を取り込む（祝日が無いと営業カレンダーの月を作成できない）
   - 営業カレンダーの自動作成 `business-calendar-auto`: `20260918000000_business_calendar_auto_generate.sql` 末尾の復元手順
     （Vault に `notify_business_calendar_url` を登録してから cron 登録）
   - シフト開始前通知 `shift-reminders`: `20260926030000_shift_start_reminder.sql` 末尾の `cron.schedule(...)` を実行
     （Vault は未打刻通知の `notify_secret` / `notify_url` を流用するので追加登録は不要）
   - 入店管理の通知 `visit-notify`(2026-11-15〜): 入店管理のリポジトリ `richardx007/oominami-visit` の
     `supabase/migrations/20261115120000_visit_initial.sql` 末尾の手順。Vault に `visit_notify_secret`(新しく乱数で作る)・
     `visit_notify_url` を登録してから cron 登録。**入店管理の Worker の Secret `VISIT_NOTIFY_SECRET` も同じ値に登録し直す**
     (§5)。定時の人数報告をオフにしてある間は、要望・クレーム・上限/下限の通知だけが動く

---

## 5. Cloudflare を作り直す場合の設定（Git に無い）

1. Workers & Pages > Create > **Continue with GitHub**（画面表記が変わっており、以前の
   「Import a repository」に相当）で `richardx007/oominami-payroll` を接続
   - ビルド: `npx opennextjs-cloudflare build`
   - デプロイ: `npx opennextjs-cloudflare deploy`
2. デプロイ後、**Worker の Domains タブで Production の `*.workers.dev` トグルをオン**
   にしないと URL が有効にならない（既定はオフ）
3. **Secret（暗号化）** を登録: `GMAIL_APP_PASSWORD`
   - 入店管理の Worker(`oominami-visit`)を作り直すときは、給与管理より**先に**デプロイし(給与管理の
     サービスバインディング `VISIT` が参照するため)、Secret `VAPID_PRIVATE_KEY`(給与管理と同じ値)・
     `VISIT_NOTIFY_SECRET`(Vault の `visit_notify_secret` と同じ値)を登録する。
     `! pbpaste | npx wrangler secret put <名前>` の形で入れる(`!` のまま `wrangler secret put` すると空の値が登録される)
4. 環境変数は `wrangler.jsonc` の `vars` に入っているので自動で入る
5. デプロイ後、**Supabase の Site URL / Redirect URLs を新しいURLに合わせる**（§4-1）

---

## 6. パスワードマネージャに保管しておくもの

以下は**どこにも自動保存されていない**。人が保管する必要がある。

- Supabase の **DBパスワード**（プロジェクト作成時に設定するもの）
- Supabase の **service role key**（現在アプリでは未使用だが、復旧作業で必要になりうる）
- **Gmail のアプリパスワード**（`GMAIL_APP_PASSWORD`。再発行も可能）
- GitHub の **Personal Access Token**（バックアップ用。再発行も可能）
- Supabase Storage の **S3 アクセスキー**（レシートのバックアップ用。§2.3。再発行も可能）
- レシートのコピー先の **店用 Google アカウント**のログイン情報（ドライブのトークンは §2.3 の手順で作り直せる）
- 入店管理の **要望・クレームの合言葉**(オーナーが決めたもの。**これが無いと本文は誰にも読めない**。
  バックアップに入っているのは暗号文と、合言葉で暗号化した鍵だけ)
- Supabase / Cloudflare / GitHub の各アカウント情報

---

## 7. 定期的に確認すること

- [ ] **年1回**、バックアップから実際に復元できるか試す（無料プロジェクトをもう1つ作って流し込む）。
      **試していないバックアップは、あると思い込んでいるだけで存在しないのと同じ。**
      最終確認: 2026-07-29（`kqyziaynvueunqpwfrsx` に復元・全項目確認済み。§3の順序ミスをこの回で発見・修正）
- [ ] **年1回**、Cloudflare 側も別アカウントで実際にデプロイできるか試す。
      最終確認: 2026-07-29（別アカウント `oominami2026@gmail.com` で GitHub 連携 → デプロイ →
      ログイン画面表示まで確認済み。§5-2 の「workers.dev トグルは既定オフ」をこの回で発見・追記。
      メール送信機能は `GMAIL_APP_PASSWORD` を設定しなかったため未検証）
      **テストが終わったら、必ず §7.5 の待機状態（Git 連携を外す・`workers.dev` をオフ）に戻すこと。**
- [ ] バックアップの Actions が失敗していないか（失敗時はメールが届き、操作ログにも `エラー` が残る）
- [ ] 操作ログに毎日 `レシートのバックアップ` が出ているか、たまにドライブの `oominami-receipts-backup/expense-receipts/` を開いて画像が見られるか（§2.3）
- [ ] 操作ログに `バックアップ警告` が出ていないか（トークンの期限が近い。§2.2 で再発行）
- [ ] Supabase の無料プロジェクトは **7日間アクセスが無いと一時停止**する。
      日常的に使っていれば問題ないが、長期休業時は注意

---

## 7.5 復元テスト用に残している環境（2026-07-29〜）

将来また使う可能性があるため、削除せずそのまま残してある。

| 用途 | 環境 |
|---|---|
| Supabase 復元先 | プロジェクト `kqyziaynvueunqpwfrsx`（DBパスワードはテスト後にリセット済み。使う際は要再発行） |
| Cloudflare デプロイ先 | 別アカウント `oominami2026@gmail.com`、Worker `oominami-payroll`（`oominami-payroll.oominami2026.workers.dev`） |

いずれも本番とは別の環境で、本番の Site URL / Redirect URLs 等は変更していない。

### Cloudflare 別アカウントの待機状態（2026-09-15〜）

何かあった時にすぐ使えるよう Worker は**削除せず残す**が、平常時は次の状態にしておく。

- **Git 連携は外す**（Settings > Build で Disconnect。2026-09-15 に解除済み）。
  つないだままだと main への push のたびにこちらでもビルド・デプロイが走り、
  本番 Supabase につながったコピーが公開され続ける（2026-07-29〜09-15 はこの状態だった）。
- **`workers.dev` は Production・Preview とも オフ**（Worker の **Domains タブ > Worker URL** の
  2つのトグル。Settings の中ではない）。外からは見えないが、
  Worker 本体・vars・Secret はそのまま残る。
- ⚠️ GitHub 側で Cloudflare アプリのリポジトリ権限を外してはいけない。GitHub App の
  インストールは本番アカウントと共通なので、本番の自動デプロイまで止まる。

**非常時に使うとき**（本番の Cloudflare アカウントが使えなくなった場合など）

1. 最新のコードにしたい場合は Settings > Build で `richardx007/oominami-payroll` を再接続して
   デプロイする（待機中の Worker のコードは連携を外した時点＝2026-09-15 のまま）
2. **Domains タブ > Worker URL** で Production のトグルをオンにする
3. Supabase の Site URL / Redirect URLs に `oominami-payroll.oominami2026.workers.dev` を追加する（§4-1）
4. メール送信を使うなら Secret `GMAIL_APP_PASSWORD` を登録する（§5-3）
5. Supabase も作り直した場合は、`wrangler.jsonc` の vars を新しい URL・キーに変えてからデプロイする（§4-5）

---

## 8. 既知の課題

- **`supabase/migrations/` は完全な履歴ではない。** 初期のセッションでダッシュボードから
  直接適用したぶんが記録に残っておらず、`initial_schema`（全テーブルのDDL）を含む複数が
  リポジトリに存在しない。**マイグレーションを順に流しても現在のスキーマは再現できない。**
  → 再構築には必ず**バックアップの `schema.sql`**（またはリポジトリの `supabase/schema.sql`）を使うこと。
- **`supabase/schema.sql` は 2026-12-06 時点のスナップショット**（バックアップから取り込んだ写し）。
  スキーマを変更したら、バックアップ側の最新の `schema.sql` をコピーして更新すること。
  自動更新はしていない（毎日コミットすると本番デプロイが毎日走ってしまうため）。
