# Cloudflare Observability 料金改定の影響確認メモ

- 確認日：2026-12-01
- きっかけ：Cloudflare から「2026年12月1日から Observability（ログ・トレース）をデータ量に応じた料金に変える」という通知メール

## 結論

**料金面の影響はありません。対応も不要です。**

このアカウントは Workers **Free** プランです（2026-10-18 に無料プランのまま続けると決定。`oominami-payroll/CLAUDE.md` 参照）。メールには、Free のアカウントは「Observability Free のまま、課金なし」と書かれています。

## 変わった点（Free プラン）

| | 改定前 | 改定後 |
|---|---|---|
| 上限 | 1日 20万件 | 1日 0.5GB |
| 保存期間 | 3日 | 7日 |
| 上限を超えたとき | その日の記録が止まる | その日の記録が止まり、翌日に再開する（課金なし・アプリは止まらない） |

## ログ記録（observability）が有効なアプリ

- oominami-payroll
- oominami-visit
- oominami-business
- jr-commute-api（cron が毎分実行）
- keihanshin-news-collector（cron が1日2回実行）

ログ記録が無効なアプリ：dragon-bottlekeep、keihanshin-news（web）、oominami-calendar

今の規模なら、ログは 0.5GB/日 を大きく下回る見込みです（実際の量はまだ見ていません。ダッシュボードの Workers & Pages → Observability で確認できます）。

## 将来の注意

- CPU 上限（Error 1102）への対策などで **Workers Paid に切り替えた場合**は、Observability Paid が自動で付きます。月 50GB の取り込みと 10GB-month の保存までは無料です。超えた分は取り込み $0.25/GB、保存 $0.10/GB-month かかります。
- 新しく作る Worker でログ記録を有効にするときは、Free の 0.5GB/日 の上限を共有することを覚えておいてください。
