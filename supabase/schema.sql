-- =============================================================================
-- 現在のDBスキーマのスナップショット（2026-12-06 のバックアップ時点）
--
-- ⚠️ このファイルは手で書かない。毎日のバックアップ（.github/workflows/backup.yml）が
--    プライベートリポジトリ `oominami-payroll-backups` に出力する schema.sql の写し。
--    更新するときはバックアップ側の最新版をコピーしてくること。
--
-- なぜ置いているか:
--   `supabase/migrations/` は完全な履歴ではない。初期にダッシュボードから直接適用した分が
--   記録に残っておらず、`initial_schema`（全テーブルのDDL）を含む複数がリポジトリに無い。
--   そのためマイグレーションを順に流しても現在のスキーマは再現できない。
--   再構築のときは**このファイル（またはバックアップの schema.sql）を使うこと。**
--
-- 内容: public スキーマのテーブル69・RLSポリシー151・関数175（pg_dump --schema-only --no-owner）
--       同じ DB を使う経費管理（expense_ / ops_）・入店管理（visit_）の分も含む。
-- 復元手順は docs/disaster-recovery.md を参照。
-- =============================================================================
--
-- PostgreSQL database dump
--

\restrict T4JqQOsdNzuJ1ZNyThNg521cMWmZspRjtiQ2Y0S4yGcJEzmfPxnajnpp3HJg3oA

-- Dumped from database version 17.6
-- Dumped by pg_dump version 17.12 (Ubuntu 17.12-1.pgdg26.04+1)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA public;


--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA public IS 'standard public schema';


--
-- Name: app_guide_view_progress(uuid, numeric, numeric); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.app_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_duration numeric := case when p_duration_sec > 0 and p_duration_sec < 86400 then round(p_duration_sec, 1) end;
begin
  update public.app_guide_views v
  set duration_sec = coalesce(v_duration, v.duration_sec),
      watched_sec = greatest(
        v.watched_sec,
        least(round(greatest(coalesce(p_watched_sec, 0), 0), 1), coalesce(v_duration, v.duration_sec, 0))
      ),
      updated_at = now()
  where v.id = p_view_id
    and v.employee_id = public.current_employee_id()
    and v.opened_at > now() - interval '12 hours';
end;
$$;


--
-- Name: app_guide_view_start(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.app_guide_view_start(p_guide_id uuid) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_employee uuid;
  v_title text;
  v_id uuid;
begin
  select e.id into v_employee
  from public.employees e
  where e.id = public.current_employee_id() and e.status in ('active', 'dummy');
  if v_employee is null then
    return null;
  end if;
  select g.title into v_title
  from public.app_guides g
  where g.id = p_guide_id and g.video_path is not null and (public.is_admin() or g.for_employee);
  if v_title is null then
    return null;
  end if;
  insert into public.app_guide_views (guide_id, employee_id) values (p_guide_id, v_employee)
  returning id into v_id;
  perform public.log_activity('アプリの解説', '視聴: ' || v_title);
  return v_id;
end;
$$;


--
-- Name: apply_jp_holidays_sync(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.apply_jp_holidays_sync() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_req bigint;
  v_status int;
  v_body text;
  v_json jsonb;
  v_count int;
  v_min date;
  v_max date;
begin
  select request_id into v_req from jp_holiday_sync where id = 1;
  if v_req is null then
    return 0;
  end if;

  select status_code, content into v_status, v_body
  from net._http_response where id = v_req;

  if v_status is distinct from 200 then
    update jp_holiday_sync
      set last_error = format('取得失敗(status=%s)', coalesce(v_status::text, '応答なし'))
      where id = 1;
    return 0;
  end if;

  begin
    v_json := v_body::jsonb;
  exception when others then
    update jp_holiday_sync set last_error = '応答がJSONではありません' where id = 1;
    return 0;
  end;

  select count(*), min(key::date), max(key::date) into v_count, v_min, v_max
  from jsonb_each_text(v_json);

  if v_count = 0 then
    update jp_holiday_sync set last_error = '祝日が0件でした' where id = 1;
    return 0;
  end if;

  insert into jp_holidays (date, name, synced_at)
  select key::date, value, now() from jsonb_each_text(v_json)
  on conflict (date) do update set name = excluded.name, synced_at = excluded.synced_at;

  delete from jp_holidays h
  where h.date between date_trunc('year', v_min)::date
                   and (date_trunc('year', v_max) + interval '1 year - 1 day')::date
    and not (v_json ? h.date::text);

  update jp_holiday_sync
    set synced_at = now(), holiday_count = v_count, last_error = null
    where id = 1;
  return v_count;
end;
$$;


--
-- Name: business_day_type(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.business_day_type(p_date date) RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
  select case
    when exists (select 1 from jp_holidays where date = p_date + 1) then 'pre_holiday'
    when exists (select 1 from jp_holidays where date = p_date)
         and extract(dow from p_date) not in (5, 6) then 'holiday'
    else case extract(dow from p_date)::int
      when 5 then 'fri'
      when 6 then 'sat'
      when 0 then 'sun'
      else 'weekday'
    end
  end;
$$;


--
-- Name: calendar_feed(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.calendar_feed(p_token text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $_$
declare
  v_emp uuid;
begin
  if p_token is null or p_token !~ '^[0-9a-f]{64}$' then
    return null;
  end if;

  select f.employee_id into v_emp
  from calendar_feeds f
  join employees e on e.id = f.employee_id
  where f.token = p_token and e.status in ('active', 'dummy');

  if v_emp is null then
    return null;
  end if;

  return jsonb_build_object(
    'employee_id', v_emp,
    'company_name', (select value from app_settings where key = 'company_name'),
    'slots', coalesce(
      (select jsonb_agg(jsonb_build_object('key', s.key, 'value', s.value))
       from app_settings s where s.key like 'shift\_slot\_%'),
      '[]'::jsonb
    ),
    'slot_versions', coalesce(
      (select jsonb_agg(jsonb_build_object('effective_from', w.effective_from, 'key', w.key, 'value', w.value))
       from work_time_settings w where w.key like 'shift\_slot\_%'),
      '[]'::jsonb
    ),
    'shifts', coalesce(
      (select jsonb_agg(
         jsonb_build_object(
           'work_date', sa.work_date,
           'slot', sa.slot,
           'custom_start', sa.custom_start,
           'custom_end', sa.custom_end,
           'draft', is_shift_draft(sa.work_date),
           'overnight', is_overnight_day(sa.work_date)
         ) order by sa.work_date)
       from shift_assignments sa
       where sa.employee_id = v_emp
         and sa.work_date >= ((now() at time zone 'Asia/Tokyo')::date - 62)),
      '[]'::jsonb
    )
  );
end;
$_$;


--
-- Name: can_see_dummies(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_see_dummies() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.employees
    where auth_user_id = auth.uid()
      and ((status = 'active' and is_admin and not is_owner) or status = 'dummy')
  );
$$;


--
-- Name: collect_punch_alerts(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.collect_punch_alerts() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_now timestamp;
  v_enabled_in boolean;
  v_enabled_out boolean;
  v_delay_in interval := interval '5 minutes';
  v_delay_out interval := interval '30 minutes';
  v_window interval := interval '12 hours';
  v_alerts jsonb;
  v_subs jsonb;
begin
  select coalesce(
    (select value <> 'false' from app_settings where key = 'notify_missing_punch_in'),
    true
  ) into v_enabled_in;
  select coalesce(
    (select value <> 'false' from app_settings where key = 'notify_missing_punch_out'),
    true
  ) into v_enabled_out;

  if not v_enabled_in and not v_enabled_out then
    return jsonb_build_object('alerts', '[]'::jsonb, 'subscriptions', '[]'::jsonb);
  end if;

  v_now := (now() at time zone 'Asia/Tokyo');

  with slot_default(slot, s, e) as (
    values ('A'::text, interval '8 hours', interval '17 hours'),
           ('B', interval '15 hours', interval '0 hours'),
           ('C', interval '0 hours', interval '9 hours')
  ),
  raw as (
    select
      sa.employee_id,
      sa.work_date,
      coalesce(parse_slot_time(nullif(trim(sa.custom_start), '')),
               parse_slot_time(work_setting_at(sa.work_date, 'shift_slot_' || lower(sa.slot) || '_start')),
               sd.s) as s,
      coalesce(parse_slot_time(nullif(trim(sa.custom_end), '')),
               parse_slot_time(slot_end_at(sa.work_date, sa.slot)),
               sd.e) as e
    from shift_assignments sa
    join employees de on de.id = sa.employee_id and de.status <> 'dummy'
    join slot_default sd on sd.slot = sa.slot
    where sa.work_date between (v_now::date - 2) and (v_now::date + 1)
  ),
  sched as (
    select
      r.employee_id,
      r.work_date,
      (r.work_date + r.s + case when r.s < interval '5 hours' then interval '1 day' else interval '0' end) as start_at,
      (r.work_date + r.s + case when r.s < interval '5 hours' then interval '1 day' else interval '0' end)
        + (case when r.e > r.s then r.e - r.s else r.e - r.s + interval '24 hours' end) as end_at
    from raw r
  ),
  found as (
    select s.employee_id, s.work_date, 'in'::text as kind, s.start_at as due_at
    from sched s
    left join work_entries w
      on w.employee_id = s.employee_id and w.work_date = s.work_date
    where v_enabled_in
      and w.id is null
      and v_now >= s.start_at + v_delay_in
      and s.start_at >= v_now - v_window
    union all
    select s.employee_id, s.work_date, 'out', s.end_at
    from sched s
    join work_entries w
      on w.employee_id = s.employee_id and w.work_date = s.work_date
    where v_enabled_out
      and w.end_time is null
      and v_now >= s.end_at + v_delay_out
      and s.end_at >= v_now - v_window
  ),
  inserted as (
    insert into punch_alerts (employee_id, work_date, kind)
    select employee_id, work_date, kind from found
    on conflict (employee_id, work_date, kind) do nothing
    returning employee_id, work_date, kind
  )
  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'name', coalesce(nullif(trim(e.nickname), ''), e.name),
        'work_date', to_char(i.work_date, 'YYYY-MM-DD'),
        'kind', i.kind,
        'due_at', to_char(f.due_at, 'HH24:MI')
      )
    ),
    '[]'::jsonb
  )
  into v_alerts
  from inserted i
  join employees e on e.id = i.employee_id
  join found f
    on f.employee_id = i.employee_id and f.work_date = i.work_date and f.kind = i.kind;

  if v_alerts = '[]'::jsonb then
    return jsonb_build_object('alerts', '[]'::jsonb, 'subscriptions', '[]'::jsonb);
  end if;

  select coalesce(
    jsonb_agg(
      jsonb_build_object('endpoint', ps.endpoint, 'p256dh', ps.p256dh, 'auth', ps.auth)
    ),
    '[]'::jsonb
  )
  into v_subs
  from push_subscriptions ps
  join employees e on e.id = ps.employee_id
  where e.is_admin and e.status = 'active';

  return jsonb_build_object('alerts', v_alerts, 'subscriptions', v_subs);
end;
$$;


--
-- Name: FUNCTION collect_punch_alerts(); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.collect_punch_alerts() IS '未打刻を検出し、通知済みとして記録したうえで Web Push 送信用のペイロードを返す。pg_cron から呼ぶ。';


--
-- Name: collect_shift_change_notices(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.collect_shift_change_notices() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_notices jsonb;
begin
  if not exists (select 1 from shift_change_notices where notified_at is null) then
    return jsonb_build_object('notices', '[]'::jsonb);
  end if;

  with ready as (
    select employee_id
    from shift_change_notices
    where notified_at is null
    group by employee_id
    having max(created_at) <= now() - interval '2 minutes'
  ),
  taken as (
    update shift_change_notices n
    set notified_at = now()
    from ready r
    where n.employee_id = r.employee_id and n.notified_at is null
    returning n.*
  ),
  per_day as (
    select
      employee_id,
      work_date,
      (array_agg(before_text order by id))[1] as before_text,
      (array_agg(after_text order by id desc))[1] as after_text
    from taken
    group by employee_id, work_date
  ),
  per_emp as (
    select
      d.employee_id,
      jsonb_agg(
        jsonb_build_object('date', to_char(d.work_date, 'FMMM/FMDD'), 'before', d.before_text, 'after', d.after_text)
        order by d.work_date
      ) as changes
    from per_day d
    where d.before_text <> d.after_text
    group by d.employee_id
  )
  select coalesce(jsonb_agg(x), '[]'::jsonb)
  into v_notices
  from (
    select jsonb_build_object(
      'changes', p.changes,
      'actors', (select jsonb_agg(distinct t.actor_name) from taken t where t.employee_id = p.employee_id),
      'subscriptions', (
        select jsonb_agg(jsonb_build_object('endpoint', ps.endpoint, 'p256dh', ps.p256dh, 'auth', ps.auth))
        from push_subscriptions ps
        where ps.employee_id = p.employee_id
      )
    ) as x
    from per_emp p
    join employees e on e.id = p.employee_id and e.status in ('active', 'dummy')
    where exists (select 1 from push_subscriptions ps where ps.employee_id = p.employee_id)
  ) t;

  delete from shift_change_notices where notified_at < now() - interval '90 days';

  return jsonb_build_object('notices', v_notices);
end;
$$;


--
-- Name: FUNCTION collect_shift_change_notices(); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.collect_shift_change_notices() IS 'シフト変更通知の対象(最後の変更から2分たった人)をまとめ、送信済みにしたうえで Web Push 用のペイロードを返す。pg_cron から呼ぶ。';


--
-- Name: collect_shift_reminders(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.collect_shift_reminders() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_now timestamp := (now() at time zone 'Asia/Tokyo');
  v_reminders jsonb;
begin
  if not exists (select 1 from shift_reminder_settings) then
    return jsonb_build_object('reminders', '[]'::jsonb);
  end if;

  with slot_default(slot, s, e) as (
    values ('A'::text, interval '8 hours', interval '17 hours'),
           ('B', interval '15 hours', interval '0 hours'),
           ('C', interval '0 hours', interval '9 hours')
  ),
  raw as (
    select
      sa.employee_id,
      sa.work_date,
      rs.minutes_before,
      rs.end_minutes_before,
      coalesce(parse_slot_time(nullif(trim(sa.custom_start), '')),
               parse_slot_time(work_setting_at(sa.work_date, 'shift_slot_' || lower(sa.slot) || '_start')),
               sd.s) as s,
      coalesce(parse_slot_time(nullif(trim(sa.custom_end), '')),
               parse_slot_time(slot_end_at(sa.work_date, sa.slot)),
               sd.e) as e
    from shift_assignments sa
    join shift_reminder_settings rs on rs.employee_id = sa.employee_id
    join employees e on e.id = sa.employee_id and e.status in ('active', 'dummy')
    join slot_default sd on sd.slot = sa.slot
    where sa.work_date between (v_now::date - 2) and (v_now::date + 1)
      and not is_shift_draft(sa.work_date)
  ),
  sched as (
    select
      r.employee_id,
      r.work_date,
      r.minutes_before,
      r.end_minutes_before,
      (r.work_date + r.s + case when r.s < interval '5 hours' then interval '1 day' else interval '0' end) as start_at,
      (r.work_date + r.s + case when r.s < interval '5 hours' then interval '1 day' else interval '0' end)
        + (case when r.e > r.s then r.e - r.s else r.e - r.s + interval '24 hours' end) as end_at
    from raw r
  ),
  found as (
    select s.employee_id, s.work_date, 'start'::text as kind, s.start_at as target_at
    from sched s
    left join work_entries w
      on w.employee_id = s.employee_id and w.work_date = s.work_date
    where s.minutes_before is not null
      and w.id is null
      and v_now >= s.start_at - make_interval(mins => s.minutes_before)
      and v_now < s.start_at
    union all
    select s.employee_id, s.work_date, 'end', s.end_at
    from sched s
    join work_entries w
      on w.employee_id = s.employee_id and w.work_date = s.work_date
    where s.end_minutes_before is not null
      and w.end_time is null
      and v_now >= s.end_at - make_interval(mins => s.end_minutes_before)
      and v_now < s.end_at - make_interval(mins => s.end_minutes_before) + interval '10 minutes'
  ),
  inserted as (
    insert into shift_reminders (employee_id, work_date, kind, target_at)
    select employee_id, work_date, kind, target_at from found
    on conflict do nothing
    returning employee_id, work_date, kind, target_at
  )
  select coalesce(jsonb_agg(x), '[]'::jsonb)
  into v_reminders
  from (
    select jsonb_build_object(
      'kind', i.kind,
      'time', to_char(i.target_at, 'HH24:MI'),
      'date', to_char(i.target_at, 'FMMM/FMDD'),
      'minutes_left', ceil(extract(epoch from (i.target_at - v_now)) / 60)::int,
      'subscriptions', (
        select jsonb_agg(jsonb_build_object('endpoint', ps.endpoint, 'p256dh', ps.p256dh, 'auth', ps.auth))
        from push_subscriptions ps
        where ps.employee_id = i.employee_id
      )
    ) as x
    from inserted i
    where exists (select 1 from push_subscriptions ps where ps.employee_id = i.employee_id)
  ) t;

  return jsonb_build_object('reminders', v_reminders);
end;
$$;


--
-- Name: FUNCTION collect_shift_reminders(); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.collect_shift_reminders() IS 'シフト開始前通知の対象を検出し、送信済みとして記録したうえで Web Push 送信用のペイロードを返す。pg_cron から呼ぶ。';


--
-- Name: count_employee_work_entries(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.count_employee_work_entries(p_employee_id uuid) RETURNS integer
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  n integer;
begin
  if not public.is_admin() then
    raise exception 'not authorized';
  end if;
  select count(*)::int into n from work_entries where employee_id = p_employee_id;
  return n;
end $$;


--
-- Name: create_business_month_if_due(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_business_month_if_due(p_today date DEFAULT NULL::date) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_today date := coalesce(p_today, (now() at time zone 'Asia/Tokyo')::date);
  v_target date := (date_trunc('month', v_today) + interval '2 month')::date;
  v_kind text := null;
  v_error text := null;
  v_month business_months%rowtype;
  v_enabled boolean;
  v_subs jsonb;
  v_secret text;
  v_url text;
begin
  if extract(day from v_today) < 15 then
    return jsonb_build_object('action', 'not_due', 'target', v_target);
  end if;

  if not exists (select 1 from business_months where ym = v_target) then
    begin
      perform generate_business_month(v_target);
      v_kind := 'created';
      insert into activity_logs (actor_id, actor_name, action, detail)
      values (null, 'システム(自動)', '営業カレンダー',
              format('作成: %s年%s月分（自動作成）', extract(year from v_target), extract(month from v_target)));
    exception when others then
      v_kind := 'failed';
      v_error := sqlerrm;
      insert into activity_logs (actor_id, actor_name, action, detail)
      values (null, 'システム(自動)', '営業カレンダー', left('自動作成に失敗: ' || v_error, 1000));
    end;
  end if;

  select * into v_month from business_months where ym = v_target;

  if v_kind is null then
    if v_month.ym is not null and v_month.generated_by is null and v_month.notified_at is null then
      v_kind := 'created';
    else
      return jsonb_build_object('action', 'none', 'target', v_target);
    end if;
  end if;

  select coalesce((select value <> 'false' from app_settings where key = 'notify_business_calendar'), true)
    into v_enabled;

  if not v_enabled then
    update business_months set notified_at = now() where ym = v_target and notified_at is null;
    return jsonb_build_object('action', v_kind, 'target', v_target, 'notified', false, 'reason', 'disabled', 'error', v_error);
  end if;

  select coalesce(
    jsonb_agg(jsonb_build_object('endpoint', ps.endpoint, 'p256dh', ps.p256dh, 'auth', ps.auth)),
    '[]'::jsonb
  )
  into v_subs
  from push_subscriptions ps
  join employees e on e.id = ps.employee_id
  where e.is_admin and e.status = 'active';

  if jsonb_array_length(v_subs) = 0 then
    update business_months set notified_at = now() where ym = v_target and notified_at is null;
    return jsonb_build_object('action', v_kind, 'target', v_target, 'notified', false, 'reason', 'no_subscriptions', 'error', v_error);
  end if;

  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'notify_secret';
  select decrypted_secret into v_url from vault.decrypted_secrets where name = 'notify_business_calendar_url';

  if v_secret is null or v_url is null then
    raise warning '営業カレンダー通知: Vault に notify_secret / notify_business_calendar_url がありません';
    return jsonb_build_object('action', v_kind, 'target', v_target, 'notified', false, 'reason', 'vault_missing', 'error', v_error);
  end if;

  perform net.http_post(
    url := v_url,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-notify-secret', v_secret),
    body := jsonb_build_object(
      'kind', v_kind,
      'ym', to_char(v_target, 'YYYY-MM'),
      'subscriptions', v_subs
    ),
    timeout_milliseconds := 15000
  );

  if v_kind = 'created' then
    update business_months set notified_at = now() where ym = v_target;
  end if;

  return jsonb_build_object('action', v_kind, 'target', v_target, 'notified', true, 'error', v_error);
end;
$$;


--
-- Name: FUNCTION create_business_month_if_due(p_today date); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.create_business_month_if_due(p_today date) IS 'pg_cron から毎日呼ぶ。JSTで15日以降かつ翌々月が未作成なら定義から作成し、管理者へ通知(1回だけ)。p_today はテスト用。';


--
-- Name: current_employee_id(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.current_employee_id() RETURNS uuid
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select id from employees where auth_user_id = auth.uid() and public.device_session_ok();
$$;


--
-- Name: delete_employee(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_employee(p_employee_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  if not public.is_admin() then
    raise exception 'not authorized';
  end if;

  delete from notifications
  where sender_id = p_employee_id or recipient_id = p_employee_id;

  delete from employees where id = p_employee_id;
end $$;


--
-- Name: delete_hours_version(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_hours_version(p_from date) RETURNS integer
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  v_count int;
begin
  if not is_admin() then
    raise exception '管理者のみ実行できます';
  end if;
  if p_from <= date '2000-01-01' then
    raise exception '最初の定義は削除できません';
  end if;
  delete from business_hour_patterns where effective_from = p_from;
  get diagnostics v_count = row_count;
  delete from work_time_settings where effective_from = p_from;
  return v_count;
end;
$$;


--
-- Name: device_approve(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_approve(p_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_owner uuid;
  v_me uuid := public.current_employee_id();
begin
  if not public.is_admin() then raise exception '管理者だけが承認できます'; end if;
  select auth_user_id into v_owner from public.trusted_devices where id = p_id;
  if v_owner is null then raise exception '端末が見つかりません'; end if;
  if v_owner = auth.uid() then raise exception '自分の端末は、もう1人の管理者に承認してもらってください'; end if;
  update public.trusted_devices
  set status = 'approved', approved_how = 'admin', approved_at = now(), approved_by = v_me,
      revoked_at = null, revoked_by = null
  where id = p_id;
  update public.device_sessions set approved = true where device_id = p_id;
end;
$$;


--
-- Name: device_approve_current(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_approve_current(p_how text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_sid uuid := nullif(auth.jwt() ->> 'session_id', '')::uuid;
  v_dev uuid;
begin
  select d.id into v_dev
  from public.device_sessions s
  join public.trusted_devices d on d.id = s.device_id
  where s.session_id = v_sid and s.auth_user_id = auth.uid() and d.status = 'pending';
  if v_dev is null then
    return null;
  end if;
  update public.trusted_devices
  set status = 'approved', approved_how = p_how, approved_at = now()
  where id = v_dev;
  update public.device_sessions set approved = true where device_id = v_dev;
  return v_dev;
end;
$$;


--
-- Name: device_enforce_test_list(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_enforce_test_list() RETURNS TABLE(name text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(e.name, e2.name, o.label, '(不明)')
  from public.device_enforce_test t
  left join public.employees e on e.auth_user_id = t.auth_user_id
  left join public.employees e2 on e2.id = t.employee_id
  left join public.ops_shared_accounts o on o.auth_user_id = t.auth_user_id
  where public.is_admin()
    and (coalesce(e.status, e2.status, '') <> 'dummy' or public.can_see_dummies())
  order by 1;
$$;


--
-- Name: device_enforced(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_enforced() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(
    (select value from public.app_settings where key = 'device_enforcement'), 'log'
  ) = 'enforce'
  or exists (
    select 1 from public.device_enforce_test t
    where t.auth_user_id = auth.uid()
       or t.employee_id = (select e.id from public.employees e where e.auth_user_id = auth.uid())
  );
$$;


--
-- Name: device_handoff_create(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_handoff_create() RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid := auth.uid();
  v_sid uuid := nullif(auth.jwt() ->> 'session_id', '')::uuid;
  v_token text;
begin
  if v_uid is null or v_sid is null then
    return null;
  end if;
  if not exists (select 1 from public.device_sessions where session_id = v_sid and approved) then
    return null;
  end if;
  delete from public.device_handoffs
  where auth_user_id = v_uid and (expires_at < now() or used_at is not null);
  delete from public.device_handoffs
  where id in (select id from public.device_handoffs where auth_user_id = v_uid
               order by created_at desc offset 4);
  v_token := encode(extensions.gen_random_bytes(24), 'hex');
  insert into public.device_handoffs (auth_user_id, token_hash, expires_at)
  values (v_uid, encode(extensions.digest(v_token, 'sha256'), 'hex'), now() + interval '24 hours');
  return v_token;
end;
$$;


--
-- Name: device_handoff_redeem(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_handoff_redeem(p_token text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_uid uuid := auth.uid();
  v_id uuid;
  v_dev uuid;
begin
  if v_uid is null or coalesce(p_token, '') !~ '^[0-9a-f]{48}$' then
    return 'invalid';
  end if;
  select id into v_id from public.device_handoffs
  where token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex')
    and auth_user_id = v_uid and used_at is null and expires_at > now()
  for update;
  if v_id is null then
    return 'invalid';
  end if;
  v_dev := public.device_approve_current('handoff');
  if v_dev is null then
    return 'invalid';
  end if;
  update public.device_handoffs set used_at = now(), used_device_id = v_dev where id = v_id;
  return 'approved';
end;
$_$;


--
-- Name: device_list(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_list() RETURNS TABLE(id uuid, owner_id uuid, owner_employee_no text, owner_name text, owner_is_admin boolean, is_me boolean, app text, label text, status text, approved_how text, approved_at timestamp with time zone, approver_name text, created_at timestamp with time zone, last_seen_at timestamp with time zone)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select d.id,
         d.auth_user_id as owner_id,
         e.employee_no as owner_employee_no,
         coalesce(e.name, o.label, '(不明)') as owner_name,
         coalesce(e.is_admin, false) as owner_is_admin,
         d.auth_user_id = auth.uid() as is_me,
         d.app, d.label, d.status, d.approved_how, d.approved_at,
         a.name as approver_name,
         d.created_at, d.last_seen_at
  from public.trusted_devices d
  left join public.employees e on e.auth_user_id = d.auth_user_id
  left join public.ops_shared_accounts o on o.auth_user_id = d.auth_user_id
  left join public.employees a on a.id = d.approved_by
  where public.is_admin()
    and (e.status is distinct from 'dummy' or public.can_see_dummies())
  -- 従業員画面と同じく従業員No順(共有アカウントなど No の無いものは最後)。同じ人の中では承認待ち→最近使った順
  order by e.employee_no nulls last, (d.status = 'pending') desc, d.last_seen_at desc;
$$;


--
-- Name: device_my_status(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_my_status() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select jsonb_build_object(
    'approved', coalesce(s.approved, false),
    'device_status', d.status,
    'label', d.label,
    'enforced', public.device_enforced(),
    'name', coalesce(nullif(trim(e.nickname), ''), e.name, o.label, '')
  )
  from (select auth.uid() as uid, nullif(auth.jwt() ->> 'session_id', '')::uuid as sid) me
  left join public.device_sessions s on s.session_id = me.sid
  left join public.trusted_devices d on d.id = s.device_id
  left join public.employees e on e.auth_user_id = me.uid
  left join public.ops_shared_accounts o on o.auth_user_id = me.uid
  where me.uid is not null;
$$;


--
-- Name: device_notify_pending(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_notify_pending(p_device_id uuid, p_kind text DEFAULT 'pending'::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_name text;
  v_app text;
  v_label text;
  v_owner uuid;
  v_secret text;
  v_url text;
  v_subs jsonb;
begin
  select coalesce(nullif(trim(e.nickname), ''), e.name, o.label, '(不明)'), d.app, d.label, d.auth_user_id
  into v_name, v_app, v_label, v_owner
  from trusted_devices d
  left join employees e on e.auth_user_id = d.auth_user_id
  left join ops_shared_accounts o on o.auth_user_id = d.auth_user_id
  where d.id = p_device_id;

  select coalesce(
    jsonb_agg(jsonb_build_object('endpoint', ps.endpoint, 'p256dh', ps.p256dh, 'auth', ps.auth)),
    '[]'::jsonb
  )
  into v_subs
  from push_subscriptions ps
  join employees e on e.id = ps.employee_id
  where e.is_admin and e.status = 'active' and e.auth_user_id is distinct from v_owner
    and not (e.is_owner and exists (select 1 from employees x where x.auth_user_id = v_owner and x.status = 'dummy'));

  if jsonb_array_length(v_subs) = 0 then
    return;
  end if;

  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'notify_secret';
  select decrypted_secret into v_url from vault.decrypted_secrets where name = 'notify_new_device_url';
  if v_secret is null or v_url is null then
    raise warning '新しい端末の通知: Vault に notify_secret / notify_new_device_url がありません';
    return;
  end if;

  perform net.http_post(
    url := v_url,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-notify-secret', v_secret),
    body := jsonb_build_object(
      'owner_name', v_name, 'app', v_app, 'label', v_label, 'subscriptions', v_subs, 'kind', p_kind
    ),
    timeout_milliseconds := 15000
  );
end;
$$;


--
-- Name: device_pair_code_create(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_pair_code_create() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid := auth.uid();
  v_sid uuid := nullif(auth.jwt() ->> 'session_id', '')::uuid;
  v_code text;
  v_expires timestamptz := now() + interval '10 minutes';
begin
  if v_uid is null or v_sid is null then
    raise exception 'ログインしていません';
  end if;
  if not exists (select 1 from public.device_sessions where session_id = v_sid and approved) then
    raise exception 'この端末はまだ承認されていないため、コードを出せません';
  end if;
  if (select count(*) from public.device_pair_codes
      where auth_user_id = v_uid and created_at > now() - interval '1 hour') >= 10 then
    raise exception 'コードを出せる回数(1時間に10回)を超えました。しばらくしてからやり直してください';
  end if;

  update public.device_pair_codes set expires_at = now()
  where auth_user_id = v_uid and used_at is null and expires_at > now();

  v_code := lpad(((('x' || encode(extensions.gen_random_bytes(4), 'hex'))::bit(32)::bigint) % 1000000)::text, 6, '0');
  insert into public.device_pair_codes (auth_user_id, code_hash, expires_at)
  values (v_uid, encode(extensions.digest(v_uid::text || ':' || v_code, 'sha256'), 'hex'), v_expires);

  return jsonb_build_object('code', v_code, 'expires_at', v_expires);
end;
$$;


--
-- Name: device_pair_code_redeem(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_pair_code_redeem(p_code text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_uid uuid := auth.uid();
  v_row public.device_pair_codes%rowtype;
  v_dev uuid;
begin
  if v_uid is null then
    raise exception 'ログインしていません';
  end if;
  if not exists (
    select 1 from public.device_sessions s
    join public.trusted_devices d on d.id = s.device_id
    where s.session_id = nullif(auth.jwt() ->> 'session_id', '')::uuid and d.status = 'pending'
  ) then
    return jsonb_build_object('result', 'not_pending');
  end if;

  select * into v_row from public.device_pair_codes
  where auth_user_id = v_uid and used_at is null and expires_at > now()
  order by created_at desc limit 1
  for update;

  if v_row.id is null then
    return jsonb_build_object('result', 'expired');
  end if;
  if v_row.failed_attempts >= 5 then
    return jsonb_build_object('result', 'locked');
  end if;

  if coalesce(p_code, '') !~ '^[0-9]{6}$'
     or encode(extensions.digest(v_uid::text || ':' || p_code, 'sha256'), 'hex') <> v_row.code_hash then
    update public.device_pair_codes set failed_attempts = failed_attempts + 1 where id = v_row.id;
    if v_row.failed_attempts + 1 >= 5 then
      return jsonb_build_object('result', 'locked');
    end if;
    return jsonb_build_object('result', 'wrong', 'remaining', 5 - (v_row.failed_attempts + 1));
  end if;

  v_dev := public.device_approve_current('code');
  update public.device_pair_codes set used_at = now(), used_device_id = v_dev where id = v_row.id;
  return jsonb_build_object('result', 'approved');
end;
$_$;


--
-- Name: device_register(text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_register(p_token text, p_app text, p_label text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_uid uuid := auth.uid();
  v_sid uuid := nullif(auth.jwt() ->> 'session_id', '')::uuid;
  v_hash text;
  v_dev public.trusted_devices%rowtype;
  v_sess public.device_sessions%rowtype;
  v_how text;
  v_grace interval;
begin
  if v_uid is null or v_sid is null then
    raise exception 'ログインしていません';
  end if;
  if p_app not in ('payroll', 'business', 'visit') then
    raise exception 'app が不正です';
  end if;
  if p_token is null or length(p_token) < 32 then
    raise exception '端末の合言葉が不正です';
  end if;

  v_hash := encode(extensions.digest(p_token, 'sha256'), 'hex');

  select * into v_dev from public.trusted_devices
  where auth_user_id = v_uid and token_hash = v_hash;

  select * into v_sess from public.device_sessions where session_id = v_sid;

  v_grace := make_interval(mins => coalesce(
    public.device_test_grace_minutes(), 24 * 60));

  if v_dev.id is null then
    if v_sess.approved then
      v_how := 'existing';
    elsif exists (
      select 1 from auth.users u
      where u.id = v_uid and u.created_at > now() - v_grace
    )
    and not exists (
      select 1 from public.employees e where e.auth_user_id = v_uid and e.is_admin
    )
    and not exists (
      select 1 from public.trusted_devices d where d.auth_user_id = v_uid and d.status = 'revoked'
    ) then
      v_how := 'invite';
    end if;

    insert into public.trusted_devices (auth_user_id, token_hash, app, label, status, approved_how, approved_at)
    values (
      v_uid, v_hash, p_app, left(coalesce(p_label, ''), 200),
      case when v_how is not null then 'approved' else 'pending' end,
      v_how,
      case when v_how is not null then now() end
    )
    returning * into v_dev;

    if v_how is null then
      perform public.device_notify_pending(v_dev.id, 'pending');
    elsif v_how = 'invite' then
      perform public.device_notify_pending(v_dev.id, 'auto');
    end if;
  else
    update public.trusted_devices
    set last_seen_at = now(),
        label = case when coalesce(p_label, '') <> '' then left(p_label, 200) else label end
    where id = v_dev.id;
  end if;

  insert into public.device_sessions (session_id, auth_user_id, device_id, approved)
  values (v_sid, v_uid, v_dev.id, v_dev.status = 'approved')
  on conflict (session_id) do update
    set device_id = excluded.device_id,
        approved = case
          when v_dev.status = 'revoked' then false
          else public.device_sessions.approved or excluded.approved
        end;

  return v_dev.status;
end;
$$;


--
-- Name: FUNCTION device_register(p_token text, p_app text, p_label text); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.device_register(p_token text, p_app text, p_label text) IS '端末の登録。ログイン後にアプリの middleware がセッションごとに1回呼ぶ。新しい端末は承認待ち(pending)になり管理者へ通知する。';


--
-- Name: device_revoke(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_revoke(p_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.is_admin() then raise exception '管理者だけが取り消せます'; end if;
  update public.trusted_devices
  set status = 'revoked', revoked_at = now(), revoked_by = public.current_employee_id()
  where id = p_id;
  if not found then raise exception '端末が見つかりません'; end if;
  update public.device_sessions set approved = false where device_id = p_id;
end;
$$;


--
-- Name: device_session_ok(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_session_ok() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select not public.device_enforced()
  or exists (
    select 1 from public.device_sessions
    where session_id = nullif(auth.jwt() ->> 'session_id', '')::uuid
      and approved
  );
$$;


--
-- Name: device_test_grace_minutes(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.device_test_grace_minutes() RETURNS integer
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select t.grace_minutes from public.device_enforce_test t
  where t.auth_user_id = auth.uid()
     or t.employee_id = (select e.id from public.employees e where e.auth_user_id = auth.uid())
  limit 1;
$$;


--
-- Name: dummy_auth_ids(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dummy_auth_ids() RETURNS uuid[]
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(array_agg(auth_user_id), '{}') from public.employees
  where status = 'dummy' and auth_user_id is not null;
$$;


--
-- Name: dummy_employee_ids(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dummy_employee_ids() RETURNS uuid[]
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(array_agg(id), '{}') from public.employees where status = 'dummy';
$$;


--
-- Name: email_registered(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.email_registered(p_email text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1 from employees
    where email = lower(p_email) and status in ('active', 'dummy') and auth_user_id is null
  );
$$;


--
-- Name: employee_profiles_for_admin(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.employee_profiles_for_admin() RETURNS TABLE(employee_id uuid, postal_code text, address text, phone text, birth_date text, masked boolean)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select p.employee_id,
         case when o.v then p.postal_code else public.mask_personal(p.postal_code) end,
         case when o.v then p.address else public.mask_personal(p.address) end,
         case when o.v then p.phone else public.mask_personal(p.phone) end,
         case when p.birth_date is null then ''
              when o.v then p.birth_date::text
              else '****-**-**' end,
         not o.v
  from public.employee_profiles p
  cross join (select public.is_owner() as v) o
  where public.is_admin();
$$;


--
-- Name: expense_categories_log_master(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_categories_log_master() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_labels text[] := array['費目名', '備考', '勘定科目', '現場向け', '状態'];
  v_old text[];
  v_new text[];
begin
  if tg_op <> 'INSERT' then
    v_old := array[old.name, old.note, old.account_title,
                   case when old.field_use then 'はい' else 'いいえ' end,
                   case when old.is_active then '使用中' else '未使用' end];
  end if;
  if tg_op <> 'DELETE' then
    v_new := array[new.name, new.note, new.account_title,
                   case when new.field_use then 'はい' else 'いいえ' end,
                   case when new.is_active then '使用中' else '未使用' end];
  end if;
  perform public.expense_master_log(
    public.expense_master_action(tg_op, old.is_active, new.is_active),
    '費目「' || coalesce(new.name, old.name) || '」',
    v_labels, v_old, v_new);
  return null;
end $$;


--
-- Name: expense_categories_stamp(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_categories_stamp() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if tg_op = 'INSERT' then
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.updated_by := new.created_by;
    new.created_at := now();
  else
    new.created_by := old.created_by;
    new.created_at := old.created_at;
    new.updated_by := coalesce(auth.uid(), new.updated_by);
  end if;
  return new;
end $$;


--
-- Name: expense_entries_guard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_entries_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_uid uuid := auth.uid();
  v_admin boolean := public.is_admin();
  v_kind text;
begin
  -- 支払方法ごとの入力項目
  select kind into v_kind from public.expense_payment_methods where id = new.payment_method_id;
  if v_kind = 'advance' then
    if new.advanced_by is null then
      raise exception '立替のときは立替者を指定してください';
    end if;
  else
    new.advanced_by := null;
    new.reimbursed_at := null;
  end if;
  if v_kind is distinct from 'invoice' then
    new.due_on := null;
    new.paid_on := null;
  end if;

  if tg_op = 'INSERT' then
    new.created_by := coalesce(v_uid, new.created_by);
    new.updated_by := new.created_by;
    new.created_at := now();
    new.updated_at := now();
    if v_uid is not null and not v_admin then
      new.status := 'submitted';
      new.reimbursed_at := null;
      new.paid_on := null;
      new.deleted_at := null;
    end if;
  else
    new.id := old.id;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
    new.updated_by := coalesce(v_uid, new.updated_by);
    new.updated_at := now();
    if v_uid is not null and not v_admin then
      if old.status = 'approved' then
        raise exception '確認済みの経費は修正できません';
      end if;
      if old.deleted_at is not null then
        raise exception '取消済みの経費は修正できません';
      end if;
      if new.status is distinct from old.status and new.status <> 'submitted' then
        raise exception '確認済み・差し戻しにできるのは管理者だけです';
      end if;
      if new.reimbursed_at is distinct from old.reimbursed_at or new.paid_on is distinct from old.paid_on then
        raise exception '精算・支払済みの登録は管理者だけができます';
      end if;
      -- 差し戻された経費を直したら入力済みに戻す
      new.status := 'submitted';
    end if;
  end if;

  -- 確認済みの記録
  if new.status = 'approved' then
    if tg_op = 'INSERT' or old.status <> 'approved' then
      new.approved_by := v_uid;
      new.approved_at := now();
    end if;
  else
    new.approved_by := null;
    new.approved_at := null;
  end if;
  if new.status <> 'returned' then
    new.returned_reason := null;
  end if;

  return new;
end $$;


--
-- Name: expense_entries_log_history(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_entries_log_history() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_action text;
  v_lines jsonb;
  v_old_lines jsonb;
begin
  if tg_op = 'INSERT' then
    v_action := 'insert';
  elsif old.deleted_at is null and new.deleted_at is not null then
    v_action := 'cancel';
  elsif old.deleted_at is not null and new.deleted_at is null then
    v_action := 'restore';
  elsif new.status is distinct from old.status and new.status = 'approved' then
    v_action := 'approve';
  elsif new.status is distinct from old.status and new.status = 'returned' then
    v_action := 'return';
  else
    v_action := 'update';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'category_id', l.category_id,
           'tax_rate', l.tax_rate,
           'item_name', l.item_name,
           'amount', l.amount,
           'amount_incl', l.amount_incl,
           'tax_amount', l.tax_amount
         ) order by l.sort_order, l.created_at), '[]'::jsonb)
  into v_lines
  from public.expense_lines l
  where l.expense_id = new.id;

  if tg_op = 'UPDATE' then
    select h.new_row -> 'lines' into v_old_lines
    from public.expense_history h
    where h.expense_id = new.id
    order by h.id desc
    limit 1;
  end if;

  insert into public.expense_history (expense_id, action, changed_by, old_row, new_row, source)
  values (
    new.id,
    v_action,
    auth.uid(),
    case when tg_op = 'UPDATE' then to_jsonb(old) || jsonb_build_object('lines', v_old_lines) end,
    to_jsonb(new) || jsonb_build_object('lines', v_lines),
    public.ops_request_source()
  );
  return null;
end $$;


--
-- Name: expense_entries_payroll_guard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_entries_payroll_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_label text;
begin
  if coalesce(current_setting('expense.payroll_op', true), '') = 'on' then
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.payroll_period_id := null;
    return new;
  end if;
  if new.payroll_period_id is distinct from old.payroll_period_id then
    raise exception '給与で精算する月度は、給与管理の締め処理でだけ変更できます';
  end if;
  if old.payroll_period_id is not null
     and (new.amount, new.advanced_by, new.payment_method_id, new.status, new.deleted_at, new.reimbursed_at)
         is distinct from
         (old.amount, old.advanced_by, old.payment_method_id, old.status, old.deleted_at, old.reimbursed_at) then
    select period_label into v_label from public.pay_periods where id = old.payroll_period_id;
    raise exception '%の給与で精算する立替のため、金額・立替者・支払方法・確認・取消・精算は変更できません(給与管理で締めを解除すると変更できます)',
      coalesce(v_label, '給与');
  end if;
  return new;
end $$;


--
-- Name: expense_entries_slip_no(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_entries_slip_no() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if tg_op = 'INSERT' then
    new.slip_no := nextval('public.expense_slip_no_seq');
  else
    new.slip_no := old.slip_no;
  end if;
  return new;
end $$;


--
-- Name: expense_entries_verify_lines(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_entries_verify_lines() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform public.expense_lines_verify(new.id);
  return null;
end $$;


--
-- Name: expense_lines_verify(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_lines_verify(p_expense_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_amount integer;
  v_mode text;
  v_tax_std integer;
  v_tax_red integer;
  v_count integer;
  v_sum bigint;
  v_sum_std bigint;
  v_sum_red bigint;
  v_bad integer;
begin
  select amount, price_mode, tax_standard, tax_reduced into v_amount, v_mode, v_tax_std, v_tax_red
  from public.expense_entries where id = p_expense_id;
  if not found then
    return;
  end if;

  select
    count(*),
    coalesce(sum(amount_incl), 0),
    coalesce(sum(tax_amount) filter (where tax_kind = 'standard'), 0),
    coalesce(sum(tax_amount) filter (where tax_kind = 'reduced'), 0),
    count(*) filter (where amount_incl <> case when v_mode = 'excluded' then amount + tax_amount else amount end)
  into v_count, v_sum, v_sum_std, v_sum_red, v_bad
  from public.expense_lines where expense_id = p_expense_id;

  if v_amount is null then
    if v_count > 0 then
      raise exception '金額が未入力の経費に明細は入れられません';
    end if;
    if v_tax_std is not null or v_tax_red is not null then
      raise exception '金額が未入力の経費に消費税額は入れられません';
    end if;
    return;
  end if;

  if v_count = 0 then
    raise exception '経費の明細がありません';
  end if;
  if v_sum <> v_amount then
    raise exception '明細の合計(%円)がレシートの合計(%円)と合いません', v_sum, v_amount;
  end if;
  if v_bad > 0 then
    raise exception '明細の税込金額が正しくありません';
  end if;
  if v_mode = 'excluded' and (v_sum_std <> coalesce(v_tax_std, 0) or v_sum_red <> coalesce(v_tax_red, 0)) then
    raise exception '明細の消費税の合計が、税率ごとの消費税額と合いません';
  end if;
  if v_mode = 'included' and (v_tax_std is not null or v_tax_red is not null) then
    raise exception '税込(内税)のときは税率ごとの消費税額を入れません';
  end if;
end $$;


--
-- Name: expense_lines_verify_entry(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_lines_verify_entry() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if tg_op in ('UPDATE', 'DELETE') then
    perform public.expense_lines_verify(old.expense_id);
  end if;
  if tg_op in ('INSERT', 'UPDATE') and (tg_op = 'INSERT' or new.expense_id <> old.expense_id) then
    perform public.expense_lines_verify(new.expense_id);
  end if;
  return null;
end $$;


--
-- Name: expense_master_action(text, boolean, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_master_action(p_op text, p_was_active boolean, p_is_active boolean) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select case
    when p_op = 'INSERT' then 'マスター登録'
    when p_op = 'DELETE' then 'マスター取消'
    when p_was_active is distinct from p_is_active then 'マスター状態変更'
    else 'マスター訂正'
  end
$$;


--
-- Name: expense_master_log(text, text, text[], text[], text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_master_log(p_action text, p_title text, p_labels text[], p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_lines text[] := array[p_title];
  v_parts text[] := '{}';
  i integer;
begin
  for i in 1 .. coalesce(array_length(p_labels, 1), 0) loop
    if p_old is null then
      if coalesce(p_new[i], '') <> '' then v_parts := v_parts || (p_labels[i] || ': ' || p_new[i]); end if;
    elsif p_new is null then
      if coalesce(p_old[i], '') <> '' then v_parts := v_parts || (p_labels[i] || ': ' || p_old[i]); end if;
    elsif p_old[i] is distinct from p_new[i] then
      v_lines := v_lines || (p_labels[i] || ': ' || coalesce(nullif(p_old[i], ''), '(なし)') || ' → ' || coalesce(nullif(p_new[i], ''), '(なし)'));
    end if;
  end loop;
  if p_old is null or p_new is null then
    if coalesce(array_length(v_parts, 1), 0) > 0 then v_lines := v_lines || array_to_string(v_parts, ' / '); end if;
  elsif array_length(v_lines, 1) = 1 then
    return; -- 見せる項目が変わっていない(並べ替えだけなど)
  end if;
  insert into public.ops_activity_logs (user_id, action, detail, source)
  values (auth.uid(), p_action, left(array_to_string(v_lines, E'\n'), 1000), public.ops_request_source());
end $$;


--
-- Name: expense_payroll_attach(uuid, uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_payroll_attach(p_period_id uuid, p_employee_ids uuid[]) RETURNS TABLE(employee_id uuid, total integer, item_count integer)
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_end date;
begin
  if not public.is_admin() then
    raise exception '給与精算の操作は管理者だけができます';
  end if;
  select end_date into v_end from public.pay_periods where id = p_period_id;
  if v_end is null then
    raise exception '給与の月度が見つかりません';
  end if;

  perform set_config('expense.payroll_op', 'on', true);
  update public.expense_entries
     set payroll_period_id = null
   where payroll_period_id = p_period_id and reimbursed_at is null;
  update public.expense_entries e
     set payroll_period_id = p_period_id
   where e.payroll_period_id is null
     and e.advanced_by = any (p_employee_ids)
     and e.status = 'approved'
     and e.reimbursed_at is null
     and e.deleted_at is null
     and e.purchased_on <= v_end;
  perform set_config('expense.payroll_op', 'off', true);

  return query
    select e.advanced_by, sum(e.amount)::integer, count(*)::integer
    from public.expense_entries e
    where e.payroll_period_id = p_period_id and e.deleted_at is null
    group by e.advanced_by;
end $$;


--
-- Name: FUNCTION expense_payroll_attach(p_period_id uuid, p_employee_ids uuid[]); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.expense_payroll_attach(p_period_id uuid, p_employee_ids uuid[]) IS '給与の締め: 確認済み・未精算の立替(購入日が締め日以前)をその月度に乗せ、従業員ごとの合計を返す。管理者のみ。';


--
-- Name: expense_payroll_detach(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_payroll_detach(p_period_id uuid) RETURNS integer
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_count integer;
begin
  if not public.is_admin() then
    raise exception '給与精算の操作は管理者だけができます';
  end if;
  perform set_config('expense.payroll_op', 'on', true);
  update public.expense_entries
     set payroll_period_id = null
   where payroll_period_id = p_period_id and reimbursed_at is null;
  get diagnostics v_count = row_count;
  perform set_config('expense.payroll_op', 'off', true);
  return v_count;
end $$;


--
-- Name: FUNCTION expense_payroll_detach(p_period_id uuid); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.expense_payroll_detach(p_period_id uuid) IS '給与の締め解除: その月度に乗せた立替を外す。管理者のみ。';


--
-- Name: expense_payroll_mark_paid(uuid, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_payroll_mark_paid(p_period_id uuid, p_paid_on date) RETURNS integer
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_count integer;
begin
  if not public.is_admin() then
    raise exception '給与精算の操作は管理者だけができます';
  end if;
  perform set_config('expense.payroll_op', 'on', true);
  update public.expense_entries
     set reimbursed_at = (p_paid_on + time '12:00') at time zone 'Asia/Tokyo'
   where payroll_period_id = p_period_id and reimbursed_at is null and deleted_at is null;
  get diagnostics v_count = row_count;
  perform set_config('expense.payroll_op', 'off', true);
  return v_count;
end $$;


--
-- Name: FUNCTION expense_payroll_mark_paid(p_period_id uuid, p_paid_on date); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.expense_payroll_mark_paid(p_period_id uuid, p_paid_on date) IS '給与の支払済み: その月度に乗せた立替を精算済みにする(精算日 = 支払日)。管理者のみ。';


--
-- Name: expense_receipt_retention_cutoff(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_receipt_retention_cutoff() RETURNS date
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select ((now() at time zone 'Asia/Tokyo')::date
          - make_interval(years => coalesce(
              (select (s.value #>> '{}')::int from public.ops_settings s where s.key = 'receipt_retention_years'), 3)))::date
$$;


--
-- Name: expense_receipts_guard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_receipts_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if tg_op = 'INSERT' then
    new.uploaded_by := coalesce(auth.uid(), new.uploaded_by);
    new.created_at := now();
    new.deleted_at := null;
    new.deleted_by := null;
    new.purged_at := null;
  else
    if (new.expense_id, new.storage_path, new.mime_type, new.bytes, new.width, new.height, new.uploaded_by, new.created_at)
       is distinct from
       (old.expense_id, old.storage_path, old.mime_type, old.bytes, old.width, old.height, old.uploaded_by, old.created_at) then
      raise exception 'レシートの情報は変更できません(取り消して登録し直してください)';
    end if;
    if new.purged_at is distinct from old.purged_at and auth.uid() is not null then
      raise exception '期限切れの削除の記録は変更できません';
    end if;
    if new.deleted_at is distinct from old.deleted_at then
      new.deleted_by := case when new.deleted_at is null then null else auth.uid() end;
    else
      new.deleted_by := old.deleted_by;
    end if;
  end if;
  return new;
end $$;


--
-- Name: expense_receipts_mark_purged(text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_receipts_mark_purged(p_paths text[]) RETURNS integer
    LANGUAGE sql
    SET search_path TO ''
    AS $$
  with done as (
    update public.expense_receipts r
    set purged_at = now()
    from public.expense_entries e
    where e.id = r.expense_id
      and r.purged_at is null
      and r.storage_path = any (p_paths)
      and e.purchased_on < public.expense_receipt_retention_cutoff()
    returning 1
  )
  select count(*)::integer from done
$$;


--
-- Name: expense_receipts_purge_targets(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_receipts_purge_targets() RETURNS TABLE(storage_path text)
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select r.storage_path
  from public.expense_receipts r
  join public.expense_entries e on e.id = r.expense_id
  where r.purged_at is null
    and e.purchased_on < public.expense_receipt_retention_cutoff()
  order by r.storage_path
$$;


--
-- Name: expense_recurring_generate(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_recurring_generate(p_today date DEFAULT NULL::date) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_today date := coalesce(p_today, (now() at time zone 'Asia/Tokyo')::date);
  r record;
  d date;
  v_id uuid;
  v_std smallint;
  v_red smallint;
  v_rate smallint;
  v_count integer := 0;
begin
  for r in
    select * from public.expense_recurring where is_active order by created_at
  loop
    for d in
      select g::date from generate_series(greatest(v_today - 6, r.starts_on), v_today, interval '1 day') g
    loop
      if not (
        (r.day_of_month = 31 and d = (date_trunc('month', d) + interval '1 month - 1 day')::date)
        or (r.day_of_month <> 31 and extract(day from d) = r.day_of_month)
      ) then
        continue;
      end if;
      if exists (select 1 from public.expense_recurring_runs where recurring_id = r.id and occur_on = d) then
        continue;
      end if;

      begin
        set constraints all deferred;
        select standard_rate, reduced_rate into v_std, v_red from public.expense_tax_rates_on(d);
        v_rate := case when r.tax_kind = 'reduced' then v_red else v_std end;

        insert into public.expense_entries (
          purchased_on, vendor, description, category_id, amount, tax_rate, payment_method_id, staff_id,
          note, created_by, updated_by, status, price_mode
        ) values (
          d, r.vendor, r.description, r.category_id, r.amount, v_rate, r.payment_method_id, r.staff_id,
          r.note, r.created_by, r.created_by, 'submitted', 'included'
        )
        returning id into v_id;

        if r.amount is not null then
          insert into public.expense_lines (expense_id, sort_order, category_id, tax_rate, tax_kind, item_name, amount, amount_incl, tax_amount)
          values (v_id, 10, r.category_id, v_rate, r.tax_kind, null, r.amount, r.amount,
                  floor(r.amount * v_rate / (100.0 + v_rate))::integer);
        end if;

        insert into public.expense_recurring_runs (recurring_id, occur_on, expense_id) values (r.id, d, v_id);
        set constraints all immediate;
        v_count := v_count + 1;
      exception when others then
        raise warning '定常経費(%: %)の % の自動登録に失敗しました: %', r.id, r.vendor, d, sqlerrm;
      end;
    end loop;
  end loop;
  set constraints all deferred;
  return v_count;
end $$;


--
-- Name: FUNCTION expense_recurring_generate(p_today date); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.expense_recurring_generate(p_today date) IS '定常経費の自動登録(pg_cron で毎日 8:00 日本時間)。その日から6日前までの発生基準日で未登録のものを「未確認」で登録する。';


--
-- Name: expense_recurring_guard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_recurring_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if tg_op = 'INSERT' then
    new.created_by := coalesce(auth.uid(), new.created_by);
    new.updated_by := new.created_by;
    new.created_at := now();
    new.starts_on := (now() at time zone 'Asia/Tokyo')::date + 1;
  else
    new.id := old.id;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
    new.updated_by := coalesce(auth.uid(), new.updated_by);
    if new.is_active and not old.is_active then
      new.starts_on := (now() at time zone 'Asia/Tokyo')::date + 1;
    else
      new.starts_on := old.starts_on;
    end if;
  end if;
  new.updated_at := now();
  return new;
end $$;


--
-- Name: expense_recurring_log_master(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_recurring_log_master() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_old text[];
  v_new text[];
begin
  if tg_op <> 'INSERT' then v_old := public.expense_recurring_master_values(old); end if;
  if tg_op <> 'DELETE' then v_new := public.expense_recurring_master_values(new); end if;
  perform public.expense_master_log(
    public.expense_master_action(tg_op, old.is_active, new.is_active),
    '定常経費「' || coalesce(new.description, old.description) || '」',
    array['品名・内容', '支払先', '金額', '税率', '費目', '発生基準日', '支払方法', 'メモ', '状態'],
    v_old, v_new);
  return null;
end $$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: expense_recurring; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.expense_recurring (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    day_of_month smallint NOT NULL,
    vendor text NOT NULL,
    description text NOT NULL,
    amount integer,
    category_id uuid NOT NULL,
    tax_kind text DEFAULT 'standard'::text NOT NULL,
    payment_method_id uuid NOT NULL,
    staff_id uuid NOT NULL,
    note text,
    is_active boolean DEFAULT true NOT NULL,
    starts_on date DEFAULT (((now() AT TIME ZONE 'Asia/Tokyo'::text))::date + 1) NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid DEFAULT auth.uid(),
    CONSTRAINT expense_recurring_amount_check CHECK (((amount IS NULL) OR ((amount >= 1) AND (amount <= 9999999)))),
    CONSTRAINT expense_recurring_day_of_month_check CHECK ((((day_of_month >= 1) AND (day_of_month <= 28)) OR (day_of_month = 31))),
    CONSTRAINT expense_recurring_description_check CHECK (((length(TRIM(BOTH FROM description)) >= 1) AND (length(TRIM(BOTH FROM description)) <= 200))),
    CONSTRAINT expense_recurring_note_check CHECK (((note IS NULL) OR (length(note) <= 500))),
    CONSTRAINT expense_recurring_tax_kind_check CHECK ((tax_kind = ANY (ARRAY['standard'::text, 'reduced'::text]))),
    CONSTRAINT expense_recurring_vendor_check CHECK (((length(TRIM(BOTH FROM vendor)) >= 1) AND (length(TRIM(BOTH FROM vendor)) <= 100)))
);


--
-- Name: TABLE expense_recurring; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.expense_recurring IS '定常経費(毎月決まった日に自動で登録する経費。家賃・光熱費など)。day_of_month = 31 は月末。amount = null は金額が毎月変わる(未入力で登録)。管理者だけが読み書きできる。物理削除しない(停止は is_active = false)。';


--
-- Name: COLUMN expense_recurring.updated_by; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_recurring.updated_by IS '最後に更新したアカウント(auth.users.id)。2026-11-27 より前の行は空';


--
-- Name: expense_recurring_master_values(public.expense_recurring); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_recurring_master_values(r public.expense_recurring) RETURNS text[]
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select array[
    r.description,
    r.vendor,
    case when r.amount is null then '毎月変わる(空欄)' else '¥' || to_char(r.amount, 'FM999,999,999') end,
    case r.tax_kind when 'reduced' then '軽減税率' else '通常税率' end,
    (select c.name from public.expense_categories c where c.id = r.category_id),
    case when r.day_of_month = 31 then '毎月末' else '毎月' || r.day_of_month || '日' end,
    (select p.name from public.expense_payment_methods p where p.id = r.payment_method_id),
    r.note,
    case when r.is_active then '使用中' else '停止' end
  ]
$$;


--
-- Name: expense_save(uuid, jsonb, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_save(p_id uuid, p_entry jsonb, p_lines jsonb) RETURNS uuid
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_id uuid;
  v_main jsonb;
  v_date date := (p_entry ->> 'purchased_on')::date;
  v_std smallint;
  v_red smallint;
  v_lines jsonb;
begin
  if jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception '明細がありません';
  end if;
  if jsonb_array_length(p_lines) > 30 then
    raise exception '明細は30行までです';
  end if;

  select standard_rate, reduced_rate into v_std, v_red from public.expense_tax_rates_on(v_date);
  select jsonb_agg(
           l || jsonb_build_object('tax_kind', coalesce(l ->> 'tax_kind', case when (l ->> 'tax_rate')::smallint = 8 then 'reduced' else 'standard' end))
           order by n)
  into v_lines
  from jsonb_array_elements(p_lines) with ordinality as t(l, n);
  if exists (
    select 1 from jsonb_array_elements(v_lines) l
    where (l ->> 'tax_kind') not in ('standard', 'reduced')
       or (l ->> 'tax_rate')::smallint <> case when l ->> 'tax_kind' = 'reduced' then v_red else v_std end
  ) then
    raise exception '税率が発生日(%)の消費税率(通常 %・軽減 %)と合いません。画面を読み込み直してください',
      v_date, v_std || '%', v_red || '%';
  end if;

  select l into v_main
  from jsonb_array_elements(v_lines) with ordinality as t(l, n)
  order by (l ->> 'amount_incl')::integer desc, n
  limit 1;

  if p_id is null then
    insert into public.expense_entries (
      purchased_on, vendor, description, category_id, amount, tax_rate, invoice_no, payment_method_id,
      staff_id, advanced_by, due_on, no_receipt_reason, note, price_mode, tax_standard, tax_reduced, status
    ) values (
      v_date,
      p_entry ->> 'vendor',
      p_entry ->> 'description',
      (v_main ->> 'category_id')::uuid,
      (p_entry ->> 'amount')::integer,
      (v_main ->> 'tax_rate')::smallint,
      p_entry ->> 'invoice_no',
      (p_entry ->> 'payment_method_id')::uuid,
      (p_entry ->> 'staff_id')::uuid,
      (p_entry ->> 'advanced_by')::uuid,
      (p_entry ->> 'due_on')::date,
      p_entry ->> 'no_receipt_reason',
      p_entry ->> 'note',
      coalesce(p_entry ->> 'price_mode', 'included'),
      coalesce(p_entry ->> 'tax_standard', p_entry ->> 'tax_10')::integer,
      coalesce(p_entry ->> 'tax_reduced', p_entry ->> 'tax_8')::integer,
      coalesce(p_entry ->> 'status', 'submitted')
    )
    returning id into v_id;
  else
    update public.expense_entries set
      purchased_on = v_date,
      vendor = p_entry ->> 'vendor',
      description = p_entry ->> 'description',
      category_id = (v_main ->> 'category_id')::uuid,
      amount = (p_entry ->> 'amount')::integer,
      tax_rate = (v_main ->> 'tax_rate')::smallint,
      invoice_no = p_entry ->> 'invoice_no',
      payment_method_id = (p_entry ->> 'payment_method_id')::uuid,
      staff_id = (p_entry ->> 'staff_id')::uuid,
      advanced_by = (p_entry ->> 'advanced_by')::uuid,
      due_on = (p_entry ->> 'due_on')::date,
      no_receipt_reason = p_entry ->> 'no_receipt_reason',
      note = p_entry ->> 'note',
      price_mode = coalesce(p_entry ->> 'price_mode', 'included'),
      tax_standard = coalesce(p_entry ->> 'tax_standard', p_entry ->> 'tax_10')::integer,
      tax_reduced = coalesce(p_entry ->> 'tax_reduced', p_entry ->> 'tax_8')::integer
    where id = p_id
    returning id into v_id;
    if v_id is null then
      raise exception '経費が見つからないか、修正できません';
    end if;
    delete from public.expense_lines where expense_id = v_id;
  end if;

  insert into public.expense_lines (expense_id, sort_order, category_id, tax_rate, tax_kind, item_name, amount, amount_incl, tax_amount)
  select
    v_id,
    (n * 10)::integer,
    (l ->> 'category_id')::uuid,
    (l ->> 'tax_rate')::smallint,
    l ->> 'tax_kind',
    nullif(trim(l ->> 'item_name'), ''),
    (l ->> 'amount')::integer,
    (l ->> 'amount_incl')::integer,
    (l ->> 'tax_amount')::integer
  from jsonb_array_elements(v_lines) with ordinality as t(l, n);

  return v_id;
end $$;


--
-- Name: expense_tax_rates_log_master(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_tax_rates_log_master() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_labels text[] := array['適用年月日', '通常税率', '軽減税率'];
  v_old text[];
  v_new text[];
begin
  if tg_op <> 'INSERT' then
    v_old := array[to_char(old.effective_from, 'YYYY/FMMM/FMDD'), old.standard_rate || '%', old.reduced_rate || '%'];
  end if;
  if tg_op <> 'DELETE' then
    v_new := array[to_char(new.effective_from, 'YYYY/FMMM/FMDD'), new.standard_rate || '%', new.reduced_rate || '%'];
  end if;
  perform public.expense_master_log(
    public.expense_master_action(tg_op, null, null),
    '消費税率(' || to_char(coalesce(new.effective_from, old.effective_from), 'YYYY/FMMM/FMDD') || ' から)',
    v_labels, v_old, v_new);
  return null;
end $$;


--
-- Name: expense_tax_rates_on(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expense_tax_rates_on(p_date date) RETURNS TABLE(standard_rate smallint, reduced_rate smallint)
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select x.standard_rate, x.reduced_rate
  from (
    (select r.standard_rate, r.reduced_rate, 0 as o
       from public.expense_tax_rates r where r.effective_from <= p_date
      order by r.effective_from desc limit 1)
    union all
    (select r.standard_rate, r.reduced_rate, 1
       from public.expense_tax_rates r
      order by r.effective_from limit 1)
    union all
    select 10::smallint, 8::smallint, 2
  ) x
  order by x.o
  limit 1;
$$;


--
-- Name: FUNCTION expense_tax_rates_on(p_date date); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.expense_tax_rates_on(p_date date) IS 'その日の消費税率(通常・軽減)。expense_tax_rates から決める。';


--
-- Name: generate_business_month(date, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.generate_business_month(p_ym date, p_regenerate boolean DEFAULT false) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_ym date := date_trunc('month', p_ym)::date;
  v_end date := (date_trunc('month', p_ym) + interval '1 month - 1 day')::date;
  v_by uuid := null;
  v_count int;
begin
  if auth.uid() is not null then
    if not is_admin() then
      raise exception '管理者のみ実行できます';
    end if;
    v_by := current_employee_id();
  end if;

  if not p_regenerate and exists (select 1 from business_months where ym = v_ym) then
    raise exception '%年%月分は作成済みです', extract(year from v_ym), extract(month from v_ym);
  end if;

  if not exists (select 1 from jp_holidays
                 where date >= date_trunc('year', v_ym)
                   and date < date_trunc('year', v_ym) + interval '1 year')
     or not exists (select 1 from jp_holidays
                    where date >= date_trunc('year', v_end + 1)
                      and date < date_trunc('year', v_end + 1) + interval '1 year') then
    raise exception '祝日データを取得できていません（%年%月分の作成を中止しました）',
      extract(year from v_ym), extract(month from v_ym);
  end if;

  with src as (
    select d::date as date, business_day_type(d::date) as day_type
    from generate_series(v_ym, v_end, interval '1 day') d
  )
  insert into business_days
    (date, day_type, holiday_name, status, open_min, close_min, overnight, is_manual, updated_at, updated_by)
  select s.date, s.day_type, h.name,
         case when p.is_open then 'open' else 'closed' end,
         case when p.is_open then p.open_min end,
         case when p.is_open and not p.overnight then p.close_min end,
         p.is_open and p.overnight,
         false, now(), v_by
  from src s
  join lateral (
    select * from business_hour_patterns bp
    where bp.day_type = s.day_type and bp.effective_from <= s.date
    order by bp.effective_from desc
    limit 1
  ) p on true
  left join jp_holidays h on h.date = s.date
  on conflict (date) do update set
    holiday_name = excluded.holiday_name,
    day_type   = case when business_days.is_manual then business_days.day_type  else excluded.day_type  end,
    status     = case when business_days.is_manual then business_days.status    else excluded.status    end,
    open_min   = case when business_days.is_manual then business_days.open_min  else excluded.open_min  end,
    close_min  = case when business_days.is_manual then business_days.close_min else excluded.close_min end,
    overnight  = case when business_days.is_manual then business_days.overnight else excluded.overnight end,
    updated_at = case when business_days.is_manual then business_days.updated_at else excluded.updated_at end,
    updated_by = case when business_days.is_manual then business_days.updated_by else excluded.updated_by end;
  get diagnostics v_count = row_count;

  insert into business_months (ym, generated_at, generated_by)
  values (v_ym, now(), v_by)
  on conflict (ym) do update set generated_at = excluded.generated_at, generated_by = excluded.generated_by;

  if v_by is not null then
    perform log_activity(
      '営業カレンダー',
      format('%s: %s年%s月分', case when p_regenerate then '作り直し' else '作成' end,
             extract(year from v_ym), extract(month from v_ym))
    );
  end if;

  return v_count;
end;
$$;


--
-- Name: get_break_settings(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_break_settings() RETURNS TABLE(key text, value text)
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select key, value from app_settings where key like 'break\_window\_%' escape '\';
$$;


--
-- Name: get_clock_settings(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_clock_settings() RETURNS TABLE(key text, value text)
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select key, value from public.app_settings where key like 'clock\_%' escape '\';
$$;


--
-- Name: get_contact_settings(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_contact_settings() RETURNS TABLE(key text, value text)
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select key, value from app_settings where key in ('company_name', 'gmail_user');
$$;


--
-- Name: get_employee_names(uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_employee_names(p_ids uuid[]) RETURNS TABLE(id uuid, display_name text)
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select id, coalesce(nullif(trim(nickname), ''), name)
  from employees
  where id = any(p_ids) and (status <> 'dummy' or public.can_see_dummies());
$$;


--
-- Name: get_shift_roster(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_shift_roster() RETURNS TABLE(id uuid, name text, nickname text, color text)
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select id, name, nickname, color
  from employees
  where (status = 'active' or (status = 'dummy' and public.can_see_dummies())) and is_admin = false
  order by employee_no;
$$;


--
-- Name: get_shift_settings(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_shift_settings() RETURNS TABLE(key text, value text)
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select key, value from app_settings
  where key like 'shift_slot_%' or key = 'shift_month_start';
$$;


--
-- Name: get_shift_status(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_shift_status(p_start date, p_end date) RETURNS TABLE(employee_id uuid, work_date date, status text, planned_start text, planned_end text, actual_start text, actual_end text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  return query
  with plan as (
    select sa.employee_id eid, sa.work_date wd,
      coalesce(norm_hhmm(sa.custom_start),
               norm_hhmm(work_setting_at(sa.work_date, 'shift_slot_' || lower(sa.slot) || '_start'))) ps,
      coalesce(norm_hhmm(sa.custom_end),
               norm_hhmm(slot_end_at(sa.work_date, sa.slot))) pe
    from shift_assignments sa
    where sa.work_date between p_start and p_end
  ),
  act as (
    select we.employee_id eid, we.work_date wd,
      to_char(we.start_time, 'HH24:MI') as_s,
      case when we.end_time is null then null else to_char(we.end_time, 'HH24:MI') end as_e
    from work_entries we
    where we.work_date between p_start and p_end
  )
  select
    coalesce(p.eid, a.eid),
    coalesce(p.wd, a.wd),
    case
      when p.eid is null then 'unplanned'
      when a.eid is null then 'missing'
      when p.ps = a.as_s and coalesce(p.pe, '') = coalesce(a.as_e, '') then 'match'
      else 'timediff'
    end,
    p.ps,
    p.pe,
    a.as_s,
    a.as_e
  from plan p
  full outer join act a on p.eid = a.eid and p.wd = a.wd
  where not (coalesce(p.eid, a.eid) = any (public.dummy_employee_ids())) or public.can_see_dummies();
end;
$$;


--
-- Name: get_timesheet_lock(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_timesheet_lock() RETURNS boolean
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select coalesce((select value from app_settings where key = 'lock_employee_time_edit'), 'false') = 'true';
$$;


--
-- Name: get_work_rules_meta(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_work_rules_meta() RETURNS TABLE(key text, value text)
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select key, value from app_settings where key like 'work\_rules\_%' escape '\';
$$;


--
-- Name: guard_employee_owner(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.guard_employee_owner() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if auth.uid() is not null
     and (tg_op = 'INSERT' and new.is_owner
          or tg_op = 'UPDATE' and new.is_owner is distinct from old.is_owner) then
    if not public.is_owner() then
      raise exception 'オーナーの設定は、オーナーだけが変更できます';
    end if;
    if tg_op = 'UPDATE' and old.auth_user_id = auth.uid() then
      raise exception '自分自身のオーナーは外せません(別のオーナーが変更してください)';
    end if;
  end if;
  return new;
end;
$$;


--
-- Name: is_admin(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_admin() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1 from employees
    where auth_user_id = auth.uid() and is_admin = true and status in ('active', 'dummy')
  ) and public.device_session_ok();
$$;


--
-- Name: is_leader(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_leader() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1 from employees
    where auth_user_id = auth.uid() and is_leader = true and status in ('active', 'dummy')
  ) and public.device_session_ok();
$$;


--
-- Name: is_overnight_day(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_overnight_day(p_date date) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select coalesce(
    (select status = 'open' and overnight from business_days where date = p_date),
    (select is_open and overnight from business_hour_patterns
     where day_type = business_day_type(p_date) and effective_from <= p_date
     order by effective_from desc limit 1),
    false
  );
$$;


--
-- Name: is_owner(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_owner() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1 from employees
    where auth_user_id = auth.uid() and is_admin and is_owner and status in ('active', 'dummy')
  ) and public.device_session_ok();
$$;


--
-- Name: is_period_open(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_period_open(d date) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select not exists (
    select 1 from pay_periods
    where d between start_date and end_date and status <> 'open'
  );
$$;


--
-- Name: is_shift_draft(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_shift_draft(d date) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select coalesce(
    (select m.status = 'draft' from shift_modes m
      where m.period_key = shift_period_key(d)),
    shift_period_key(d) > shift_period_key(((now() at time zone 'Asia/Tokyo')::date))
  );
$$;


--
-- Name: is_shift_locked(uuid, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_shift_locked(p_employee_id uuid, d date) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1 from shift_locks l
    where l.employee_id = p_employee_id and l.work_date = d
  );
$$;


--
-- Name: is_shift_member(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_shift_member(p_employee_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1 from employees
    where id = p_employee_id and is_admin = false and status in ('active', 'dummy')
  );
$$;


--
-- Name: link_employee_account(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.link_employee_account() RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  update employees
  set auth_user_id = auth.uid()
  where email = (auth.jwt()->>'email') and auth_user_id is null;
  return found;
end $$;


--
-- Name: log_activity(text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.log_activity(p_action text, p_detail text DEFAULT NULL::text, p_source text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_id uuid;
  v_name text;
  v_deleted integer;
  v_recent_anon integer;
  v_source text;
begin
  select e.id, coalesce(nullif(trim(e.nickname), ''), e.name) into v_id, v_name
  from public.employees e
  where e.auth_user_id = auth.uid();

  if v_id is null then
    select count(*) into v_recent_anon
    from public.activity_logs
    where actor_id is null
      and created_at > now() - interval '1 minute';

    if v_recent_anon >= 20 then
      return;
    end if;
  end if;

  v_source := case
    when p_source in ('アプリ', 'ブラウザ') then p_source
    else case coalesce(current_setting('request.headers', true), '{}')::json ->> 'x-oom-source'
      when 'app' then 'アプリ'
      when 'browser' then 'ブラウザ'
    end
  end;

  insert into public.activity_logs (actor_id, actor_name, action, detail, source)
  values (v_id,
          coalesce(v_name, case when p_action = 'メール送信' then 'システム' else '(未ログイン)' end),
          p_action, left(p_detail, 1000), v_source);

  if random() < 0.05 then
    delete from public.activity_logs
    where created_at < now() - interval '90 days';
    get diagnostics v_deleted = row_count;
    if v_deleted > 0 then
      insert into public.activity_logs (actor_id, actor_name, action, detail, source)
      values (
        null,
        'システム(自動)',
        'ログ削除',
        format('保持期間(90日)超過のログを%s件削除しました', v_deleted),
        'Supabase'
      );
    end if;
  end if;
end;
$$;


--
-- Name: login_employee_status(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.login_employee_status() RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select status from public.employees where auth_user_id = auth.uid();
$$;


--
-- Name: FUNCTION login_employee_status(); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.login_employee_status() IS 'ログイン直後の在職確認用。本人の employees.status を返す(端末の承認状態に関係なく)。未連携なら null。';


--
-- Name: mask_personal(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.mask_personal(p text) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select case when p is null or p = '' then coalesce(p, '')
    else regexp_replace(
      regexp_replace(p, '[\x20-\x7E｡-ﾟ]', '*', 'g'),
      '[^*]', '＊', 'g')
  end;
$$;


--
-- Name: my_calendar_token(boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_calendar_token(p_rotate boolean DEFAULT false) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_emp uuid := current_employee_id();
  v_token text;
begin
  if v_emp is null then
    raise exception '従業員が見つかりません';
  end if;

  if not p_rotate then
    select token into v_token from calendar_feeds where employee_id = v_emp;
    if v_token is not null then
      return v_token;
    end if;
  end if;

  v_token := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
  insert into calendar_feeds (employee_id, token) values (v_emp, v_token)
  on conflict (employee_id) do update set token = excluded.token, created_at = now();
  return v_token;
end;
$$;


--
-- Name: norm_hhmm(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.norm_hhmm(t text) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'public'
    AS $$
  select case
    when t is null or t = '' then null
    else lpad((((split_part(t, ':', 1))::int % 24))::text, 2, '0')
         || ':' || lpad(coalesce(nullif(split_part(t, ':', 2), ''), '0'), 2, '0')
  end;
$$;


--
-- Name: notify_first_login(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.notify_first_login() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_id uuid;
  v_name text;
  v_enabled boolean;
  v_secret text;
  v_url text;
  v_subs jsonb;
begin
  select coalesce(
    (select value <> 'false' from app_settings where key = 'notify_first_login'),
    true
  ) into v_enabled;

  if not v_enabled then
    return;
  end if;

  select e.id, coalesce(nullif(trim(e.nickname), ''), e.name) into v_id, v_name
  from employees e
  where e.id = current_employee_id();

  if v_id is null then
    raise exception '従業員が見つかりません';
  end if;

  select coalesce(
    jsonb_agg(
      jsonb_build_object('endpoint', ps.endpoint, 'p256dh', ps.p256dh, 'auth', ps.auth)
    ),
    '[]'::jsonb
  )
  into v_subs
  from push_subscriptions ps
  join employees e on e.id = ps.employee_id
  where e.is_admin and e.status = 'active'
    and not (e.is_owner and exists (select 1 from employees x where x.id = v_id and x.status = 'dummy'));

  if jsonb_array_length(v_subs) = 0 then
    return;
  end if;

  select decrypted_secret into v_secret
  from vault.decrypted_secrets where name = 'notify_secret';

  select decrypted_secret into v_url
  from vault.decrypted_secrets where name = 'notify_first_login_url';

  if v_secret is null or v_url is null then
    raise warning '初回ログイン通知: Vault に notify_secret / notify_first_login_url がありません';
    return;
  end if;

  perform net.http_post(
    url := v_url,
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-notify-secret', v_secret
    ),
    body := jsonb_build_object('employee_name', v_name, 'subscriptions', v_subs),
    timeout_milliseconds := 15000
  );
end;
$$;


--
-- Name: FUNCTION notify_first_login(); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.notify_first_login() IS '本人の初回パスワード設定完了時に呼ぶ。管理者の購読先へPush通知を送る(送信自体はAPI経由)。';


--
-- Name: ops_account_names(uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ops_account_names(p_ids uuid[]) RETURNS TABLE(auth_user_id uuid, display_name text, is_shared boolean)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select e.auth_user_id, coalesce(nullif(trim(e.nickname), ''), e.name), false
  from public.employees e
  where public.ops_is_staff() and e.auth_user_id = any (p_ids)
    and (e.status <> 'dummy' or public.can_see_dummies())
  union all
  select s.auth_user_id, s.label, true
  from public.ops_shared_accounts s
  where public.ops_is_staff() and s.auth_user_id = any (p_ids);
$$;


--
-- Name: FUNCTION ops_account_names(p_ids uuid[]); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.ops_account_names(p_ids uuid[]) IS 'ログインアカウントの表示名(経費の作成・更新者の表示用)。店のスタッフだけが呼べる。名前と共有アカウントかどうかだけを返す。';


--
-- Name: ops_can_view_expense(uuid, uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ops_can_view_expense(p_created_by uuid, p_staff_id uuid, p_advanced_by uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.device_session_ok() and case
    when public.is_admin() then true
    when exists (select 1 from public.ops_shared_accounts where auth_user_id = auth.uid() and is_active) then
      not exists (select 1 from public.employees where auth_user_id = p_created_by and is_admin)
    else
      p_created_by = auth.uid()
      or exists (
        select 1 from public.employees
        where auth_user_id = auth.uid() and status in ('active', 'dummy') and id in (p_staff_id, p_advanced_by)
      )
      or (
        public.ops_employees_view_all()
        and exists (select 1 from public.employees where auth_user_id = auth.uid() and status in ('active', 'dummy'))
        and not exists (select 1 from public.employees where auth_user_id = p_created_by and is_admin)
      )
  end;
$$;


--
-- Name: FUNCTION ops_can_view_expense(p_created_by uuid, p_staff_id uuid, p_advanced_by uuid); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.ops_can_view_expense(p_created_by uuid, p_staff_id uuid, p_advanced_by uuid) IS '経費を見られるか(RLS 用)。管理者=すべて / 共有アカウント=管理者の入力を除くすべて / 従業員=自分が入力・担当者・立替者の経費(employees_view_all がオンなら共有アカウントと同じ範囲も)。';


--
-- Name: ops_employees_view_all(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ops_employees_view_all() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.ops_is_staff()
     and coalesce((select (s.value #>> '{}')::boolean from public.ops_settings s where s.key = 'employees_view_all'), false)
$$;


--
-- Name: FUNCTION ops_employees_view_all(); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.ops_employees_view_all() IS '従業員の権限「他の従業員が入力した経費も見える」がオンか(ops_settings.employees_view_all)。';


--
-- Name: ops_guide_view_progress(uuid, numeric, numeric); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ops_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_duration numeric := case when p_duration_sec > 0 and p_duration_sec < 86400 then round(p_duration_sec, 1) end;
begin
  update public.ops_guide_views v
  set duration_sec = coalesce(v_duration, v.duration_sec),
      watched_sec = greatest(
        v.watched_sec,
        least(round(greatest(coalesce(p_watched_sec, 0), 0), 1), coalesce(v_duration, v.duration_sec, 0))
      ),
      updated_at = now()
  where v.id = p_view_id
    and v.user_id = auth.uid()
    and v.opened_at > now() - interval '12 hours';
end;
$$;


--
-- Name: ops_guide_view_start(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ops_guide_view_start(p_guide_id uuid) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_id uuid;
  v_title text;
begin
  if auth.uid() is null or not public.ops_is_staff() then
    return null;
  end if;
  select g.title into v_title
  from public.ops_guides g
  where g.id = p_guide_id and g.video_path is not null and (public.is_admin() or g.for_staff);
  if not found then
    return null;
  end if;
  insert into public.ops_guide_views (guide_id, user_id) values (p_guide_id, auth.uid())
  returning id into v_id;
  insert into public.ops_activity_logs (user_id, action, detail, source)
  values (auth.uid(), '動画の視聴', left(v_title, 1000), public.ops_request_source());
  return v_id;
end;
$$;


--
-- Name: ops_is_staff(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ops_is_staff() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select (
    exists (
      select 1 from public.employees
      where auth_user_id = auth.uid() and status in ('active', 'dummy')
    ) or exists (
      select 1 from public.ops_shared_accounts
      where auth_user_id = auth.uid() and is_active
    )
  ) and public.device_session_ok();
$$;


--
-- Name: ops_log_activity(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ops_log_activity(p_action text, p_detail text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if auth.uid() is null then
    return;
  end if;
  if not (p_action = 'ログイン' or (p_action = 'メール送信' and public.is_admin())) then
    return;
  end if;
  if (
    select count(*) from public.ops_activity_logs l
    where l.user_id = auth.uid() and l.created_at > now() - interval '1 minute'
  ) >= 30 then
    return;
  end if;
  insert into public.ops_activity_logs (user_id, action, detail, source)
  values (auth.uid(), p_action, left(p_detail, 1000), public.ops_request_source());
end;
$$;


--
-- Name: ops_request_source(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ops_request_source() RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select case
    when coalesce(current_setting('request.headers', true), '') = '' then 'Supabase'
    else case current_setting('request.headers', true)::json ->> 'x-oom-source'
      when 'app' then 'アプリ'
      when 'browser' then 'ブラウザ'
    end
  end
$$;


--
-- Name: ops_set_updated_at(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ops_set_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  new.updated_at = now();
  return new;
end $$;


--
-- Name: ops_settings_stamp(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ops_settings_stamp() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end $$;


--
-- Name: ops_staff_list(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ops_staff_list() RETURNS TABLE(id uuid, display_name text, color text, is_active boolean)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select e.id,
         coalesce(nullif(trim(e.nickname), ''), e.name),
         e.color,
         e.status in ('active', 'dummy')
  from public.employees e
  where public.ops_is_staff() and (e.status <> 'dummy' or public.can_see_dummies())
  order by e.employee_no;
$$;


--
-- Name: ops_storage_usage(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ops_storage_usage() RETURNS TABLE(receipt_files bigint, receipt_bytes bigint, storage_bytes bigint, database_bytes bigint)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.is_admin() then
    raise exception '使用量を見られるのは管理者だけです';
  end if;

  return query
  select
    count(*) filter (where o.bucket_id = 'expense-receipts'),
    coalesce(sum((o.metadata ->> 'size')::bigint) filter (where o.bucket_id = 'expense-receipts'), 0)::bigint,
    coalesce(sum((o.metadata ->> 'size')::bigint), 0)::bigint,
    pg_catalog.pg_database_size(pg_catalog.current_database())
  from storage.objects o;
end $$;


--
-- Name: FUNCTION ops_storage_usage(); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.ops_storage_usage() IS '設定画面の使用量表示用(管理者のみ)。expense-receipts の件数・容量と、Storage 全体・DB 全体の容量を返す。';


--
-- Name: overnight_days(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.overnight_days(p_start date, p_end date) RETURNS SETOF date
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select d::date from generate_series(p_start, p_end, interval '1 day') d
  where p_end - p_start <= 400 and is_overnight_day(d::date);
$$;


--
-- Name: parse_slot_time(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.parse_slot_time(t text) RETURNS interval
    LANGUAGE sql IMMUTABLE
    AS $_$
  select case
    when t is null or trim(t) !~ '^\d{1,2}:\d{1,2}$' then null
    else make_interval(
      hours => (split_part(trim(t), ':', 1))::int % 24,
      mins  => (split_part(trim(t), ':', 2))::int
    )
  end;
$_$;


--
-- Name: payslip_issuer_public(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.payslip_issuer_public() RETURNS TABLE(key text, value text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select s.key, s.value
  from public.app_settings s
  where (public.current_employee_id() is not null)
    and s.key in (
      'company_name',
      'payslip_payer_line1', 'payslip_payer_line2',
      'payslip_seal_data_url', 'payslip_seal_filename', 'payslip_seal_size_mm',
      'employer_name', 'employer_address', 'employer_phone'
    );
$$;


--
-- Name: FUNCTION payslip_issuer_public(); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.payslip_issuer_public() IS '給与明細PDFの支払元・印、源泉徴収票の支払者情報(本人のPDF出力用)。ログイン中の従業員・管理者だけが読める。';


--
-- Name: protect_default_event_type(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_default_event_type() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  if old.is_default then
    raise exception '既定の種類は削除できません';
  end if;
  return old;
end;
$$;


--
-- Name: public_business_calendar(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.public_business_calendar(p_from date, p_to date) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_today date := (now() at time zone 'Asia/Tokyo')::date;
  v_max date := (date_trunc('month', v_today) + interval '2 month - 1 day')::date;
  v_to date := least(p_to, v_max);
  v_from date := greatest(p_from, v_max - 430);
begin
  if p_from is null or p_to is null or v_from > v_to then
    return jsonb_build_object('days', '[]'::jsonb, 'events', '[]'::jsonb, 'types', '[]'::jsonb, 'notes', '[]'::jsonb);
  end if;

  return jsonb_build_object(
    'days', coalesce((
      select jsonb_agg(jsonb_build_object(
        'date', d.date, 'holiday_name', d.holiday_name, 'status', d.status,
        'open_min', d.open_min, 'close_min', d.close_min, 'overnight', d.overnight
      ) order by d.date)
      from business_days d
      where d.date between v_from and v_to), '[]'::jsonb),
    'events', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', e.id, 'start_date', e.start_date,
        'end_date', least(e.end_date, v_to), 'title', e.title, 'type_id', e.type_id
      ) order by e.start_date, e.end_date desc)
      from calendar_events e
      where e.is_public and e.start_date <= v_to and e.end_date >= v_from), '[]'::jsonb),
    'types', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', t.id, 'name', t.name, 'color', t.color, 'sort_order', t.sort_order, 'is_default', t.is_default
      ) order by t.sort_order, t.created_at)
      from calendar_event_types t), '[]'::jsonb),
    'notes', coalesce((
      select jsonb_agg(jsonb_build_object('ym', to_char(m.ym, 'YYYY-MM'), 'footnote', m.footnote) order by m.ym)
      from business_months m
      where m.ym between date_trunc('month', v_from)::date and v_to
        and m.footnote is not null), '[]'::jsonb)
  );
end;
$$;


--
-- Name: request_jp_holidays_sync(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.request_jp_holidays_sync() RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_id bigint;
begin
  v_id := net.http_get(
    url := 'https://holidays-jp.github.io/api/v1/date.json',
    timeout_milliseconds := 15000
  );
  update jp_holiday_sync set request_id = v_id, requested_at = now() where id = 1;
  return v_id;
end;
$$;


--
-- Name: run_punch_alert_job(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.run_punch_alert_job() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_payload jsonb;
  v_secret text;
  v_url text;
begin
  v_payload := public.collect_punch_alerts();

  -- 未打刻が無い(=大半のケース)なら何もしない
  if jsonb_array_length(v_payload->'alerts') = 0 then
    return;
  end if;

  select decrypted_secret into v_secret
  from vault.decrypted_secrets where name = 'notify_secret';

  select decrypted_secret into v_url
  from vault.decrypted_secrets where name = 'notify_url';

  if v_secret is null or v_url is null then
    raise warning '未打刻通知: Vault に notify_secret / notify_url がありません';
    return;
  end if;

  perform net.http_post(
    url := v_url,
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-notify-secret', v_secret
    ),
    body := v_payload,
    timeout_milliseconds := 15000
  );
end;
$$;


--
-- Name: FUNCTION run_punch_alert_job(); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.run_punch_alert_job() IS 'pg_cron から5分ごとに呼ぶ未打刻通知ジョブ。通知がある時だけ API へ POST する。';


--
-- Name: run_shift_change_notice_job(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.run_shift_change_notice_job() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $_$
declare
  v_payload jsonb;
  v_secret text;
  v_url text;
begin
  v_payload := public.collect_shift_change_notices();

  if jsonb_array_length(v_payload->'notices') = 0 then
    return;
  end if;

  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'notify_secret';
  select regexp_replace(decrypted_secret, '/api/notify/punch/?$', '/api/notify/shift-change')
    into v_url
  from vault.decrypted_secrets where name = 'notify_url';

  if v_secret is null or v_url is null then
    raise warning 'シフト変更通知: Vault に notify_secret / notify_url がありません';
    return;
  end if;

  perform net.http_post(
    url := v_url,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-notify-secret', v_secret),
    body := v_payload,
    timeout_milliseconds := 15000
  );
end;
$_$;


--
-- Name: FUNCTION run_shift_change_notice_job(); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.run_shift_change_notice_job() IS 'pg_cron から毎分呼ぶシフト変更通知ジョブ。送るものがある時だけ API へ POST する。';


--
-- Name: run_shift_reminder_job(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.run_shift_reminder_job() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $_$
declare
  v_payload jsonb;
  v_secret text;
  v_url text;
begin
  v_payload := public.collect_shift_reminders();

  if jsonb_array_length(v_payload->'reminders') = 0 then
    return;
  end if;

  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'notify_secret';
  select decrypted_secret into v_url from vault.decrypted_secrets where name = 'notify_shift_reminder_url';
  if v_url is null then
    select regexp_replace(decrypted_secret, '/api/notify/punch/?$', '/api/notify/shift-reminder')
      into v_url
    from vault.decrypted_secrets where name = 'notify_url';
  end if;

  if v_secret is null or v_url is null then
    raise warning 'シフト開始前通知: Vault に notify_secret / notify_url がありません';
    return;
  end if;

  perform net.http_post(
    url := v_url,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-notify-secret', v_secret),
    body := v_payload,
    timeout_milliseconds := 15000
  );
end;
$_$;


--
-- Name: FUNCTION run_shift_reminder_job(); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.run_shift_reminder_job() IS 'pg_cron から毎分呼ぶシフト開始前通知ジョブ。通知がある時だけ API へ POST する。';


--
-- Name: save_hours_version(date, jsonb, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_hours_version(p_from date, p_patterns jsonb, p_settings jsonb) RETURNS void
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  v_by uuid := current_employee_id();
begin
  if not is_admin() then
    raise exception '管理者のみ実行できます';
  end if;

  insert into business_hour_patterns
    (day_type, effective_from, is_open, open_min, close_min, overnight, updated_at, updated_by)
  select p.day_type, p_from, p.is_open,
         case when p.is_open then p.open_min end,
         case when p.is_open and not p.overnight then p.close_min end,
         p.is_open and p.overnight, now(), v_by
  from jsonb_to_recordset(p_patterns)
    as p(day_type text, is_open boolean, open_min int, close_min int, overnight boolean)
  on conflict (day_type, effective_from) do update set
    is_open = excluded.is_open, open_min = excluded.open_min, close_min = excluded.close_min,
    overnight = excluded.overnight, updated_at = excluded.updated_at, updated_by = excluded.updated_by;

  insert into work_time_settings (effective_from, key, value, updated_at, updated_by)
  select p_from, s.key, s.value, now(), v_by
  from jsonb_each_text(p_settings) s
  on conflict (effective_from, key) do update set
    value = excluded.value, updated_at = excluded.updated_at, updated_by = excluded.updated_by;
end;
$$;


--
-- Name: set_business_month_footnote(date, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_business_month_footnote(p_ym date, p_footnote text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_ym date := date_trunc('month', p_ym)::date;
  v_note text := nullif(trim(p_footnote), '');
begin
  if not is_admin() then
    raise exception '管理者のみ実行できます';
  end if;

  update business_months set footnote = v_note where ym = v_ym;
  if not found then
    raise exception '%年%月分はまだ作成されていません', extract(year from v_ym), extract(month from v_ym);
  end if;

  perform log_activity(
    '営業カレンダー',
    format('注釈を変更: %s年%s月分: %s', extract(year from v_ym), extract(month from v_ym), coalesce(v_note, '（なし）'))
  );
end;
$$;


--
-- Name: set_updated_at(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  new.updated_at = now();
  return new;
end $$;


--
-- Name: set_work_entry_audit(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_work_entry_audit() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  if tg_op = 'INSERT' then
    new.created_by = coalesce(new.created_by, new.updated_by);
  elsif tg_op = 'UPDATE' then
    new.created_by = old.created_by;
  end if;
  return new;
end $$;


--
-- Name: shift_assignments_on_change(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.shift_assignments_on_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_emp uuid := coalesce(new.employee_id, old.employee_id);
  v_date date := coalesce(new.work_date, old.work_date);
  v_actor_id uuid;
  v_actor_name text;
  v_target_name text;
  v_before text;
  v_after text;
begin
  -- 中身が変わらない上書き(同じ値での保存)は記録しない
  if tg_op = 'UPDATE'
     and new.slot is not distinct from old.slot
     and new.custom_start is not distinct from old.custom_start
     and new.custom_end is not distinct from old.custom_end
     and new.work_date = old.work_date
     and new.employee_id = old.employee_id then
    return null;
  end if;

  -- 調整中の月は希望の出し入れが多いので記録・通知しない(確定月だけ)
  if is_shift_draft(v_date) then
    return null;
  end if;

  -- アプリからの操作だけを対象にする(SQL での保守作業などログイン者のいない変更は除く)
  select e.id, coalesce(nullif(trim(e.nickname), ''), e.name) into v_actor_id, v_actor_name
  from employees e where e.auth_user_id = auth.uid();
  if v_actor_id is null then
    return null;
  end if;

  -- 従業員の削除に伴う連鎖削除では記録・通知しない(本人の行がもう無い)
  select coalesce(nullif(trim(e.nickname), ''), e.name) into v_target_name
  from employees e where e.id = v_emp;
  if v_target_name is null then
    return null;
  end if;

  v_before := case when tg_op = 'INSERT' then 'なし'
                   else shift_text(old.work_date, old.slot, old.custom_start, old.custom_end) end;
  v_after := case when tg_op = 'DELETE' then 'なし'
                  else shift_text(new.work_date, new.slot, new.custom_start, new.custom_end) end;

  perform log_activity(
    'シフト',
    format('%s %s: %s → %s', to_char(v_date, 'YYYY-MM-DD'), v_target_name, v_before, v_after)
  );

  -- 本人以外が変更した → 本人に通知(本人が通知をオフにしていなければ)
  if v_actor_id <> v_emp
     and coalesce((select s.shift_change from shift_reminder_settings s where s.employee_id = v_emp), true) then
    insert into shift_change_notices (employee_id, work_date, before_text, after_text, actor_name)
    values (v_emp, v_date, v_before, v_after, v_actor_name);
  end if;

  return null;
end;
$$;


--
-- Name: shift_period_key(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.shift_period_key(d date) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select case
    when coalesce(
      (select value from app_settings where key = 'shift_month_start'), '0'
    ) in ('1', 'true')
      then to_char(d, 'YYYY-MM')
    else to_char(
      case when extract(day from d) > 25 then (d + interval '1 month') else d end,
      'YYYY-MM'
    )
  end;
$$;


--
-- Name: shift_text(date, text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.shift_text(p_date date, p_slot text, p_start text, p_end text) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select case
    when p_slot is null then 'なし'
    else coalesce(nullif(trim(work_setting_at(p_date, 'shift_slot_' || lower(p_slot) || '_label')), ''), p_slot)
      || case
           when nullif(trim(p_start), '') is null and nullif(trim(p_end), '') is null then ''
           else '(' || coalesce(nullif(trim(p_start), ''), '') || '〜' || coalesce(nullif(trim(p_end), ''), '') || ')'
         end
  end;
$$;


--
-- Name: slot_end_at(date, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.slot_end_at(p_date date, p_slot text) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select case
    when p_slot = 'B' and is_overnight_day(p_date)
      then coalesce(work_setting_at(p_date, 'shift_slot_b_end_overnight'), work_setting_at(p_date, 'shift_slot_b_end'))
    else work_setting_at(p_date, 'shift_slot_' || lower(p_slot) || '_end')
  end;
$$;


--
-- Name: update_own_profile(text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_own_profile(p_nickname text, p_name text, p_furigana text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_id uuid;
begin
  v_id := current_employee_id();
  if v_id is null then
    raise exception '従業員が見つかりません';
  end if;
  if p_name is null or length(trim(p_name)) = 0 then
    raise exception '氏名を入力してください';
  end if;
  if length(trim(p_name)) > 100 or length(coalesce(p_nickname, '')) > 50
     or length(coalesce(p_furigana, '')) > 50 then
    raise exception '入力が長すぎます';
  end if;

  update employees
  set nickname = nullif(trim(p_nickname), ''),
      name = trim(p_name),
      furigana = nullif(trim(p_furigana), '')
  where id = v_id;
end;
$$;


--
-- Name: FUNCTION update_own_profile(p_nickname text, p_name text, p_furigana text); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.update_own_profile(p_nickname text, p_name text, p_furigana text) IS '本人がニックネーム・氏名・ふりがなを変更する。自分の行のこの3列のみ更新可能。';


--
-- Name: visit_activity_log(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_activity_log(p_date date) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_start timestamptz;
  v_masked boolean := public.visit_is_masked();
  v_dummies boolean := public.can_see_dummies();
  v_rows jsonb;
begin
  if not public.is_admin() then raise exception 'not authorized'; end if;
  if p_date is null then raise exception '日付を指定してください'; end if;
  -- 営業日の範囲(切り替わり時刻 〜 翌日の切り替わり時刻)
  v_start := (p_date + (select day_start from public.visit_settings where id = 1)) at time zone 'Asia/Tokyo';

  select coalesce(jsonb_agg(jsonb_build_object(
      'id', r.id, 'at', r.created_at, 'category', r.category,
      'detail', case when r.hide then r.detail_masked else r.detail end,
      'masked', r.hide and r.detail_masked is null,
      'source', r.source,
      'user_id', r.user_id,
      'by_name', coalesce(
        (select coalesce(nullif(e.nickname, ''), e.name) from public.employees e where e.auth_user_id = r.user_id limit 1),
        (select a.label from public.ops_shared_accounts a where a.auth_user_id = r.user_id limit 1),
        case when r.user_id is not null then '(不明)' when r.category = '通知' then '(自動)' else '(DB で直接)' end)
    ) order by r.created_at desc, r.id desc), '[]'::jsonb)
  into v_rows
  from (
    select ('v' || l.id) as id, l.created_at, l.category, l.detail, l.detail_masked, l.source, l.user_id,
           -- 伏せ字の管理者には、店の様子が分かる記録の内容は本人の操作のときだけ(通知は伏せ字版の文面)
           (v_masked and l.category not in ('設定の変更', '分類の変更', '合言葉の設定', 'テスト通知', 'アプリの解説')
                     and l.user_id is distinct from auth.uid()) as hide
    from public.visit_activity_logs l
    where l.created_at >= v_start and l.created_at < v_start + interval '1 day'
    union all
    select ('o' || o.id), o.created_at, 'ログイン', o.detail, null, o.source, o.user_id, false
    from public.ops_activity_logs o
    where o.action = 'ログイン' and o.detail like '入店管理 /%'
      and o.created_at >= v_start and o.created_at < v_start + interval '1 day'
    order by 2 desc
    limit 3000
  ) r
  where v_dummies or not exists (
    select 1 from public.employees e where e.auth_user_id = r.user_id and e.id = any (public.dummy_employee_ids()));

  return jsonb_build_object('masked', v_masked, 'date', p_date, 'rows', v_rows);
end;
$$;


--
-- Name: visit_amedas_value(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_amedas_value(p jsonb) RETURNS numeric
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select case when jsonb_typeof(p) = 'array' and (p ->> 1) = '0' and jsonb_typeof(p -> 0) = 'number' then (p ->> 0)::numeric end;
$$;


--
-- Name: visit_bulk_exit(bigint[], timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_bulk_exit(p_ids bigint[], p_at timestamp with time zone) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare n int;
begin
  if not public.visit_can_view() then raise exception 'not authorized'; end if;
  update public.visit_entries
  set exited_at = greatest(coalesce(p_at, now()), entered_at), exit_method = 'bulk',
      exited_by = auth.uid(), updated_at = now()
  where id = any (p_ids) and exited_at is null and canceled_at is null;
  get diagnostics n = row_count;
  -- 上限・下限の通知は出さない(閉店後の後片付けで「下回りました」が鳴らないように)。状態は次の入店・退店で戻る
  return n;
end;
$$;


--
-- Name: visit_business_date(timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_business_date(p_at timestamp with time zone) RETURNS date
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select (((p_at at time zone 'Asia/Tokyo') - (select day_start from public.visit_settings where id = 1)::interval))::date;
$$;


--
-- Name: visit_can_view(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_can_view() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.is_owner()
      or (public.is_admin() and not (select mask_sysadmin from public.visit_settings where id = 1))
      or (public.is_leader() and (select managers_can_view from public.visit_settings where id = 1))
      or ((select staff_can_view from public.visit_settings where id = 1)
          and not public.is_admin()
          and (exists (select 1 from public.employees
                       where auth_user_id = auth.uid() and status in ('active', 'dummy'))
               or exists (select 1 from public.ops_shared_accounts
                          where auth_user_id = auth.uid() and is_active)));
$$;


--
-- Name: visit_cancel_entry(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_cancel_entry(p_id bigint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.visit_is_staff() then raise exception 'not authorized'; end if;
  update public.visit_entries
  set canceled_at = now(), canceled_by = auth.uid(), updated_at = now()
  where id = p_id and canceled_at is null
    and (public.visit_can_view()
         or (entered_at > now() - interval '30 minutes'
             and (not public.visit_is_masked() or entered_by = auth.uid())));
  if not found then raise exception '取り消せません(30分を過ぎたものは管理者が直します)'; end if;
  perform public.visit_check_thresholds();
end;
$$;


--
-- Name: visit_category_log(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_category_log() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_kind text := case tg_table_name
    when 'visit_age_groups' then '年齢層'
    when 'visit_traits' then '特徴'
    when 'visit_traits2' then (select trait2_title from public.visit_settings where id = 1)
    else '要望・クレームの分類' end;
begin
  if tg_op = 'INSERT' then
    perform public.visit_log_write('分類の変更', null, null, null, format('%s: 「%s」を追加', v_kind, new.label));
  elsif new.label is distinct from old.label then
    perform public.visit_log_write('分類の変更', null, null, null, format('%s: 「%s」→「%s」', v_kind, old.label, new.label));
  elsif new.is_active is distinct from old.is_active then
    perform public.visit_log_write('分類の変更', null, null, null,
      format('%s: 「%s」を%s', v_kind, new.label, case when new.is_active then '使う' else '使わない' end));
  elsif tg_table_name <> 'visit_feedback_categories'
    and (to_jsonb(new) ->> 'color') is distinct from (to_jsonb(old) ->> 'color') then
    perform public.visit_log_write('分類の変更', null, null, null,
      format('%s: 「%s」の色 %s → %s', v_kind, new.label,
        coalesce(to_jsonb(old) ->> 'color', '自動'), coalesce(to_jsonb(new) ->> 'color', '自動')));
  end if;
  return null;
end;
$$;


--
-- Name: visit_check_thresholds(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_check_thresholds() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  s public.visit_settings%rowtype;
  st public.visit_notify_state%rowtype;
  v_bd date := public.visit_business_date(now());
  v_count int := public.visit_inside_count();
  v_time text := to_char(now() at time zone 'Asia/Tokyo', 'HH24:MI');
  v_msgs jsonb := '[]'::jsonb;
begin
  select * into s from public.visit_settings where id = 1;
  select * into st from public.visit_notify_state where id = 1 for update;

  -- 営業日が変わったら状態を戻す
  if st.business_date is distinct from v_bd then
    st.business_date := v_bd; st.upper_armed := true; st.lower_armed := false;
  end if;

  -- 戻ったら(上限は2人下がる・下限は2人上がる)もう一度知らせられるようにする
  if not st.upper_armed and v_count <= greatest(s.upper_limit - 2, 0) then st.upper_armed := true; end if;
  if not st.lower_armed and v_count >= s.lower_limit + 2 then st.lower_armed := true; end if;

  if public.visit_in_report_hours(now()) then
    if s.upper_enabled and st.upper_armed and v_count > s.upper_limit then
      st.upper_armed := false;
      v_msgs := v_msgs || jsonb_build_array(jsonb_build_object(
        'title', format('入店者が%s人を超えました', s.upper_limit),
        'body', format('現在 %s人(%s)。上限の設定は %s人です', v_count, v_time, s.upper_limit),
        'masked_title', '入店者が上限を超えました', 'masked_body', format('現在 ＊＊人(%s)', v_time),
        'url', '/visit/admin'));
    end if;
    if s.lower_enabled and st.lower_armed and v_count < s.lower_limit then
      st.lower_armed := false;
      v_msgs := v_msgs || jsonb_build_array(jsonb_build_object(
        'title', format('入店者が%s人を下回りました', s.lower_limit),
        'body', format('現在 %s人(%s)。下限の設定は %s人です', v_count, v_time, s.lower_limit),
        'masked_title', '入店者が下限を下回りました', 'masked_body', format('現在 ＊＊人(%s)', v_time),
        'url', '/visit/admin'));
    end if;
  end if;

  update public.visit_notify_state
  set business_date = st.business_date, upper_armed = st.upper_armed, lower_armed = st.lower_armed
  where id = 1;

  perform public.visit_dispatch(v_msgs);
end;
$$;


--
-- Name: visit_crypto_keys_log(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_crypto_keys_log() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform public.visit_log_write('合言葉の設定', null, null, null,
    case when exists (select 1 from public.visit_crypto_keys where id <> new.id)
         then '要望・クレームの合言葉を作り直し' else '要望・クレームの合言葉を設定' end);
  return null;
end;
$$;


--
-- Name: visit_daily(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_daily(p_from date, p_to date) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_masked boolean := public.visit_is_masked();
begin
  if not (public.visit_can_view() or v_masked) then raise exception 'not authorized'; end if;
  if p_to < p_from or p_to - p_from > 400 then raise exception '期間が不正です'; end if;
  return (
    select jsonb_build_object('masked', v_masked, 'days', jsonb_agg(jsonb_build_object(
      'date', d::date,
      'total', case when v_masked then null else
        (select count(*) from public.visit_entries where business_date = d::date and canceled_at is null) end,
      'stay_sum', case when v_masked then null else st.stay_sum end,
      'stay_n', case when v_masked then null else st.stay_n end,
      'weather', public.visit_weather_day(d::date)
    ) order by d))
    from generate_series(p_from, p_to, interval '1 day') d
    cross join lateral (
      select coalesce(round(sum(extract(epoch from (x.exited_at - x.entered_at)) / 60)), 0)::int as stay_sum,
             count(*)::int as stay_n
      from public.visit_entries x
      where x.business_date = d::date and x.canceled_at is null
        and x.exited_at is not null and x.exit_method <> 'bulk'
    ) st
  );
end;
$$;


--
-- Name: visit_dashboard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_dashboard() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  s public.visit_settings%rowtype;
  v_bd date := public.visit_business_date(now());
  v_masked boolean := public.visit_is_masked();
  v jsonb;
begin
  if not (public.visit_can_view() or v_masked) then raise exception 'not authorized'; end if;
  select * into s from public.visit_settings where id = 1;
  if v_masked then
    return jsonb_build_object('masked', true, 'business_date', v_bd, 'long_stay_minutes', s.long_stay_minutes,
      'trait2_title', s.trait2_title,
      'ages', (select coalesce(jsonb_agg(jsonb_build_object('label', label) order by sort_order), '[]') from public.visit_age_groups where is_active),
      'traits', (select coalesce(jsonb_agg(jsonb_build_object('label', label) order by sort_order), '[]') from public.visit_traits where is_active),
      'traits2', (select coalesce(jsonb_agg(jsonb_build_object('label', label) order by sort_order), '[]') from public.visit_traits2 where is_active));
  end if;

  with inside as (
    select * from public.visit_entries
    where exited_at is null and canceled_at is null
  ), today as (
    select * from public.visit_entries where business_date = v_bd and canceled_at is null
  )
  select jsonb_build_object(
    'masked', false,
    'business_date', v_bd,
    'long_stay_minutes', s.long_stay_minutes,
    'trait2_title', s.trait2_title,
    'inside', (select count(*) from inside),
    'today_total', (select count(*) from today),
    'first_entry_at', (select min(entered_at) from today),
    'stay_median', (select public.visit_stay_median(
                      array_agg(extract(epoch from (coalesce(exited_at, now()) - entered_at)) / 60),
                      array_agg(exited_at is not null))
                    from today where exit_method is distinct from 'bulk'),
    'long_stay_count', (select count(*) from inside where entered_at < now() - make_interval(mins => s.long_stay_minutes)),
    'stale_open', (select count(*) from inside where business_date < v_bd),
    'ages', (select coalesce(jsonb_agg(jsonb_build_object('label', a.label, 'color', a.color, 'count',
               (select count(*) from inside i where i.age_group_id = a.id)) order by a.sort_order), '[]')
             from public.visit_age_groups a
             where a.is_active or exists (select 1 from inside i where i.age_group_id = a.id)),
    'traits', (select coalesce(jsonb_agg(jsonb_build_object('label', t.label, 'color', t.color, 'count',
               (select count(*) from inside i where t.id = any (i.trait_ids))) order by t.sort_order), '[]')
             from public.visit_traits t
             where t.is_active or exists (select 1 from inside i where t.id = any (i.trait_ids))),
    'traits2', (select coalesce(jsonb_agg(jsonb_build_object('label', t.label, 'color', t.color, 'count',
               (select count(*) from inside i where i.trait2_id = t.id)) order by t.sort_order), '[]')
             from public.visit_traits2 t
             where t.is_active or exists (select 1 from inside i where i.trait2_id = t.id)),
    'list', (select coalesce(jsonb_agg(jsonb_build_object(
               'id', i.id, 'key_no', i.key_no, 'entered_at', i.entered_at,
               'previous_day', i.business_date < v_bd,
               'age', (select label from public.visit_age_groups where id = i.age_group_id),
               'traits', coalesce((select jsonb_agg(t.label order by t.sort_order) from public.visit_traits t where t.id = any (i.trait_ids)), '[]'::jsonb),
               'trait2', (select label from public.visit_traits2 where id = i.trait2_id),
               'age_id', i.age_group_id, 'trait_ids', to_jsonb(i.trait_ids), 'trait2_id', i.trait2_id
             ) order by i.entered_at), '[]') from inside i)
  ) into v;
  return v;
end;
$$;


--
-- Name: visit_dispatch(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_dispatch(p_messages jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  s public.visit_settings%rowtype;
  v_secret text;
  v_url text;
  v_deliveries jsonb;
  v_subs jsonb;
  v_owner int;
  v_sys int;
  v_dest text;
begin
  if p_messages is null or jsonb_array_length(p_messages) = 0 then return; end if;
  select * into s from public.visit_settings where id = 1;

  -- 送り先(今までと同じ選び方)。台数を操作ログに書くため、いったん配列にする
  with people as (
    select e.id, e.is_owner
    from public.employees e
    where e.status = 'active' and e.is_admin
      and ((e.is_owner and s.notify_owner) or (not e.is_owner and s.notify_sysadmin))
  ),
  subs as (
    -- 入店管理の購読がある人はそちらへ、無い人は給与管理の購読へ
    select p.is_owner, v.endpoint, v.p256dh, v.auth
    from people p join public.visit_push_subscriptions v on v.employee_id = p.id
    union all
    select p.is_owner, g.endpoint, g.p256dh, g.auth
    from people p join public.push_subscriptions g on g.employee_id = p.id
    where not exists (select 1 from public.visit_push_subscriptions v where v.employee_id = p.id)
  )
  select coalesce(jsonb_agg(to_jsonb(subs)), '[]'::jsonb) into v_subs from subs;

  select count(*) filter (where (d->>'is_owner')::boolean), count(*) filter (where not (d->>'is_owner')::boolean)
  into v_owner, v_sys
  from jsonb_array_elements(v_subs) d;

  select coalesce(jsonb_agg(jsonb_build_object(
    'subscription', jsonb_build_object('endpoint', d->>'endpoint', 'p256dh', d->>'p256dh', 'auth', d->>'auth'),
    'title', case when not (d->>'is_owner')::boolean and s.mask_sysadmin then coalesce(m->>'masked_title', m->>'title') else m->>'title' end,
    'body',  case when not (d->>'is_owner')::boolean and s.mask_sysadmin then coalesce(m->>'masked_body', '') else m->>'body' end,
    'url', m->>'url'
  )), '[]'::jsonb)
  into v_deliveries
  from jsonb_array_elements(v_subs) d cross join jsonb_array_elements(p_messages) m;

  if jsonb_array_length(v_deliveries) > 0 then
    select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'visit_notify_secret';
    select decrypted_secret into v_url from vault.decrypted_secrets where name = 'visit_notify_url';
  end if;

  -- 送り先の説明(操作ログ用)
  v_dest := case
    when jsonb_array_length(v_deliveries) = 0 then '送り先なし(通知を受け取る設定・端末がありません)'
    when v_secret is null or v_url is null then '送れませんでした(Vault の設定がありません)'
    else concat_ws('・',
      case when v_owner > 0 then format('オーナー %s台', v_owner) end,
      case when v_sys > 0 then format('システム管理者 %s台', v_sys) end) || 'へ送信'
  end;

  -- 操作ログ: 1通ごとに1行(誰が = なし〔自動〕)
  insert into public.visit_activity_logs (user_id, category, detail, detail_masked, source)
  select null, '通知',
         left(concat_ws(' / ', m->>'title', nullif(m->>'body', ''), v_dest), 1000),
         left(concat_ws(' / ', coalesce(m->>'masked_title', m->>'title'), nullif(coalesce(m->>'masked_body', ''), ''), v_dest), 1000),
         public.ops_request_source()
  from jsonb_array_elements(p_messages) m;

  if jsonb_array_length(v_deliveries) = 0 then return; end if;
  if v_secret is null or v_url is null then
    raise warning '入店管理の通知: Vault に visit_notify_secret / visit_notify_url がありません';
    return;
  end if;

  perform net.http_post(
    url := v_url,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-notify-secret', v_secret),
    body := jsonb_build_object('deliveries', v_deliveries),
    timeout_milliseconds := 15000
  );
end;
$$;


--
-- Name: visit_distribution(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_distribution(p_from date, p_to date) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_masked boolean := public.visit_is_masked();
begin
  if not (public.visit_can_view() or v_masked) then raise exception 'not authorized'; end if;
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 400 then raise exception '期間が不正です'; end if;

  if v_masked then
    return jsonb_build_object('masked', true, 'from', p_from, 'to', p_to,
      'ages', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'label', label) order by sort_order), '[]')
               from public.visit_age_groups where is_active),
      'bodies', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'label', label) order by sort_order), '[]')
                 from public.visit_traits2 where is_active));
  end if;

  return (
    with e as (
      select age_group_id, trait2_id from public.visit_entries
      where business_date between p_from and p_to and canceled_at is null
    )
    select jsonb_build_object(
      'masked', false, 'from', p_from, 'to', p_to,
      'total', (select count(*) from e where trait2_id is not null),
      'unset', (select count(*) from e where trait2_id is null),
      'ages', (select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'label', a.label, 'color', a.color) order by a.sort_order), '[]')
               from public.visit_age_groups a
               where a.is_active or exists (select 1 from e where e.age_group_id = a.id)),
      'bodies', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'label', t.label, 'color', t.color) order by t.sort_order), '[]')
                 from public.visit_traits2 t
                 where t.is_active or exists (select 1 from e where e.trait2_id = t.id)),
      'cells', (select coalesce(jsonb_agg(jsonb_build_object('age_id', age_group_id, 'body_id', trait2_id, 'count', n)), '[]')
                from (select age_group_id, trait2_id, count(*) as n from e where trait2_id is not null
                      group by age_group_id, trait2_id) c)
    )
  );
end;
$$;


--
-- Name: FUNCTION visit_distribution(p_from date, p_to date); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.visit_distribution(p_from date, p_to date) IS '推移の画面: 期間の入店を 年齢層 × 特徴の分類2 で数える(伏せ字の管理者には分類の名前だけ)。';


--
-- Name: visit_edit_profile(bigint, integer, integer[], integer, double precision, double precision, double precision); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_edit_profile(p_id bigint, p_age integer, p_traits integer[], p_trait2 integer DEFAULT NULL::integer, p_lat double precision DEFAULT NULL::double precision, p_lng double precision DEFAULT NULL::double precision, p_accuracy double precision DEFAULT NULL::double precision) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_traits int[];
begin
  if not public.visit_is_staff() or public.visit_is_masked() then raise exception 'not authorized'; end if;
  if not (public.visit_geo_judge('profile', p_lat, p_lng) ->> 'ok')::boolean then
    raise exception '範囲外なので操作できません';
  end if;
  if not exists (select 1 from public.visit_age_groups where id = p_age and is_active) then
    raise exception '年齢層を選んでください';
  end if;
  select coalesce(array_agg(distinct t order by t), '{}') into v_traits
  from unnest(coalesce(p_traits, '{}')) t
  where exists (select 1 from public.visit_traits where id = t and is_active);
  if p_trait2 is not null and not exists (select 1 from public.visit_traits2 where id = p_trait2 and is_active) then
    raise exception '%を選び直してください', (select trait2_title from public.visit_settings where id = 1);
  end if;
  if p_trait2 is null and exists (select 1 from public.visit_traits2 where is_active) then
    raise exception '%を選んでください', (select trait2_title from public.visit_settings where id = 1);
  end if;

  update public.visit_entries
  set age_group_id = p_age, trait_ids = v_traits, trait2_id = p_trait2, updated_at = now()
  where id = p_id and canceled_at is null;
  if not found then raise exception 'この入店はもう取り消されています'; end if;
end;
$$;


--
-- Name: visit_edit_times(bigint, timestamp with time zone, timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_edit_times(p_id bigint, p_entered_at timestamp with time zone, p_exited_at timestamp with time zone) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.visit_can_view() then raise exception 'not authorized'; end if;
  if p_exited_at is not null and p_exited_at < p_entered_at then raise exception '退店は入店より後にしてください'; end if;
  update public.visit_entries
  set entered_at = p_entered_at,
      exited_at = p_exited_at,
      exit_method = case when p_exited_at is null then null else 'edit' end,
      exited_by = case when p_exited_at is null then null else coalesce(exited_by, auth.uid()) end,
      updated_at = now()
  where id = p_id and canceled_at is null;
  if not found then raise exception '記録が見つかりません'; end if;
  perform public.visit_check_thresholds();
end;
$$;


--
-- Name: visit_enter(integer, integer, integer[], integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_enter(p_key integer, p_age integer, p_traits integer[], p_trait2 integer DEFAULT NULL::integer) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_row public.visit_entries%rowtype;
  v_traits int[];
begin
  if not public.visit_is_staff() then raise exception 'not authorized'; end if;
  if p_key is null or p_key not between 1 and 9999 then raise exception '受付番号は 1〜9999 で入力してください'; end if;
  if not exists (select 1 from public.visit_age_groups where id = p_age and is_active) then
    raise exception '年齢層を選んでください';
  end if;
  select coalesce(array_agg(distinct t order by t), '{}') into v_traits
  from unnest(coalesce(p_traits, '{}')) t
  where exists (select 1 from public.visit_traits where id = t and is_active);
  -- 特徴の分類2: 使う分類があるときは必須(択一)
  if p_trait2 is not null and not exists (select 1 from public.visit_traits2 where id = p_trait2 and is_active) then
    raise exception '%を選び直してください', (select trait2_title from public.visit_settings where id = 1);
  end if;
  if p_trait2 is null and exists (select 1 from public.visit_traits2 where is_active) then
    raise exception '%を選んでください', (select trait2_title from public.visit_settings where id = 1);
  end if;

  begin
    insert into public.visit_entries (key_no, business_date, age_group_id, trait_ids, trait2_id)
    values (p_key, public.visit_business_date(now()), p_age, v_traits, p_trait2)
    returning * into v_row;
  exception when unique_violation then
    raise exception 'KEY_IN_USE' using hint = format('%s番はまだ店内にいます(退店の記録がありません)', p_key);
  end;

  perform public.visit_check_thresholds();
  return jsonb_build_object('id', v_row.id, 'key_no', v_row.key_no, 'entered_at', v_row.entered_at);
end;
$$;


--
-- Name: visit_entries_log(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_entries_log() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_key text := format('%s番', new.key_no);
begin
  if tg_op = 'INSERT' then
    perform public.visit_log_write('入店', new.id, null, new.key_no,
      concat_ws(' / ', v_key, nullif(public.visit_profile_text(new.age_group_id, new.trait_ids, new.trait2_id), '')));
    return null;
  end if;

  if old.canceled_at is null and new.canceled_at is not null then
    perform public.visit_log_write('入店の取り消し', new.id, null, new.key_no,
      format('%s / 入店 %s', v_key, public.visit_log_hm(new.entered_at)));
  elsif old.exited_at is null and new.exited_at is not null and new.exit_method = 'normal' then
    perform public.visit_log_write('退店', new.id, null, new.key_no,
      format('%s / 滞在 %s', v_key, public.visit_log_stay(new.entered_at, new.exited_at)));
  elsif old.exited_at is null and new.exited_at is not null and new.exit_method = 'bulk' then
    perform public.visit_log_write('まとめて退店', new.id, null, new.key_no,
      format('%s / 入店 %s → 退店 %s', v_key, public.visit_log_hm(new.entered_at), public.visit_log_hm(new.exited_at)));
  elsif old.exited_at is not null and new.exited_at is null and new.entered_at = old.entered_at
        and old.exit_method in ('normal', 'bulk') then
    perform public.visit_log_write('退店の取り消し', new.id, null, new.key_no,
      format('%s / 退店 %s を取り消し', v_key, public.visit_log_hm(old.exited_at)));
  elsif new.entered_at is distinct from old.entered_at or new.exited_at is distinct from old.exited_at then
    perform public.visit_log_write('時刻の訂正', new.id, null, new.key_no,
      concat_ws(' / ', v_key,
        case when new.entered_at is distinct from old.entered_at
             then format('入店 %s → %s', public.visit_log_hm(old.entered_at), public.visit_log_hm(new.entered_at)) end,
        case when new.exited_at is distinct from old.exited_at
             then format('退店 %s → %s', public.visit_log_hm(old.exited_at), public.visit_log_hm(new.exited_at)) end));
  elsif new.age_group_id is distinct from old.age_group_id or new.trait_ids is distinct from old.trait_ids
        or new.trait2_id is distinct from old.trait2_id then
    perform public.visit_log_write('客層の訂正', new.id, null, new.key_no,
      format('%s / %s → %s', v_key,
        coalesce(nullif(public.visit_profile_text(old.age_group_id, old.trait_ids, old.trait2_id), ''), 'なし'),
        coalesce(nullif(public.visit_profile_text(new.age_group_id, new.trait_ids, new.trait2_id), ''), 'なし')));
  end if;
  return null;
end;
$$;


--
-- Name: visit_entry_undo_exit(bigint, double precision, double precision, double precision); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_entry_undo_exit(p_id bigint, p_lat double precision DEFAULT NULL::double precision, p_lng double precision DEFAULT NULL::double precision, p_accuracy double precision DEFAULT NULL::double precision) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.visit_is_staff() or public.visit_is_masked() then raise exception 'not authorized'; end if;
  if not (public.visit_geo_judge('profile', p_lat, p_lng) ->> 'ok')::boolean then
    raise exception '範囲外なので操作できません';
  end if;
  begin
    update public.visit_entries
    set exited_at = null, exit_method = null, exited_by = null, updated_at = now()
    where id = p_id and canceled_at is null and exited_at is not null;
  exception when unique_violation then
    raise exception 'この番号はいま別の入店で使われているので、退店を取り消せません';
  end;
  if not found then raise exception 'この入店は退店していないか、取り消されています'; end if;
  perform public.visit_check_thresholds();
end;
$$;


--
-- Name: visit_exit(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_exit(p_id bigint) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare v_row public.visit_entries%rowtype;
begin
  if not public.visit_is_staff() then raise exception 'not authorized'; end if;
  update public.visit_entries
  set exited_at = now(), exit_method = 'normal', exited_by = auth.uid(), updated_at = now()
  where id = p_id and exited_at is null and canceled_at is null
  returning * into v_row;
  if v_row.id is null then raise exception 'この番号は店内にいません'; end if;
  perform public.visit_check_thresholds();
  return jsonb_build_object('id', v_row.id, 'key_no', v_row.key_no, 'entered_at', v_row.entered_at, 'exited_at', v_row.exited_at);
end;
$$;


--
-- Name: visit_feedback_add(text, integer, integer, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_feedback_add(p_kind text, p_category integer, p_key integer, p_body_cipher text) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_id bigint;
  v_cat text;
begin
  if not public.visit_is_staff() then raise exception 'not authorized'; end if;
  select label into v_cat from public.visit_feedback_categories where id = p_category and is_active;
  if v_cat is null then raise exception '分類を選んでください'; end if;
  insert into public.visit_feedback (kind, category_id, key_no, business_date, body_cipher)
  values (p_kind, p_category, p_key, public.visit_business_date(now()), p_body_cipher)
  returning id into v_id;

  if p_kind = 'complaint' and (select complaint_enabled from public.visit_settings where id = 1) then
    perform public.visit_dispatch(jsonb_build_array(jsonb_build_object(
      'title', 'クレームが登録されました',
      'body', format('%s%s(内容はアプリで確認してください)', v_cat,
                     case when p_key is null then '' else format('・%s番', p_key) end),
      'masked_title', 'クレームが登録されました',
      'masked_body', '(伏せ字の設定のため内容は表示しません)',
      'url', '/visit/admin/feedback')));
    insert into public.visit_notify_log (kind, slot) values ('complaint', v_id::text) on conflict do nothing;
  end if;
  return v_id;
end;
$$;


--
-- Name: visit_feedback_counts(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_feedback_counts() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select case when not public.visit_can_view() then null else jsonb_build_object(
    'open', (select count(*) from public.visit_feedback where status = 'open'),
    'in_progress', (select count(*) from public.visit_feedback where status = 'in_progress')
  ) end;
$$;


--
-- Name: visit_feedback_log(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_feedback_log() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_head text;
  v_status jsonb := '{"open":"未対応","in_progress":"対応中","done":"完了"}';
begin
  v_head := concat_ws('・', (select label from public.visit_feedback_categories where id = new.category_id),
                      case when new.key_no is not null then format('%s番', new.key_no) end);
  if tg_op = 'INSERT' then
    perform public.visit_log_write(case new.kind when 'complaint' then 'クレームの登録' else '要望の登録' end,
      null, new.id, new.key_no, v_head);
  elsif new.status is distinct from old.status or new.handling_cipher is distinct from old.handling_cipher then
    perform public.visit_log_write('対応の記録', null, new.id, new.key_no,
      concat_ws(' / ',
        format('%s(%s)', v_head, case new.kind when 'complaint' then 'クレーム' else '要望' end),
        case when new.status is distinct from old.status
             then format('%s → %s', v_status ->> old.status, v_status ->> new.status) end,
        case when new.handling_cipher is distinct from old.handling_cipher
             then case when new.handling_cipher is null then '対応の内容を削除' else '対応の内容を記録' end end));
  end if;
  return null;
end;
$$;


--
-- Name: visit_feedback_update(bigint, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_feedback_update(p_id bigint, p_status text, p_handling_cipher text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.visit_can_view() then raise exception 'not authorized'; end if;
  update public.visit_feedback
  set status = p_status, handling_cipher = p_handling_cipher, updated_at = now(), updated_by = auth.uid()
  where id = p_id;
  if not found then raise exception '見つかりません'; end if;
end;
$$;


--
-- Name: visit_geo_check(text, bigint, double precision, double precision, double precision); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_geo_check(p_purpose text, p_entry bigint, p_lat double precision DEFAULT NULL::double precision, p_lng double precision DEFAULT NULL::double precision, p_accuracy double precision DEFAULT NULL::double precision) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v jsonb;
  v_key int;
begin
  if not public.visit_is_staff() then raise exception 'not authorized'; end if;
  v := public.visit_geo_judge(p_purpose, p_lat, p_lng);
  if not (v ->> 'ok')::boolean then
    select key_no into v_key from public.visit_entries where id = p_entry;
    perform public.visit_log_write('範囲外の操作', p_entry, null, v_key,
      concat_ws(' / ',
        case when v_key is not null then format('%s番', v_key) end,
        '客層の訂正',
        case when v ->> 'reason' = 'unknown' then '位置情報なし'
             else concat('距離約', v ->> 'distance_m', 'm',
                          case when p_accuracy is not null and p_accuracy >= 0 then format('・精度±%sm', round(p_accuracy)) end) end));
  end if;
  return v;
end;
$$;


--
-- Name: visit_geo_judge(text, double precision, double precision); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_geo_judge(p_purpose text, p_lat double precision, p_lng double precision) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  s public.visit_settings%rowtype;
  v_lat double precision;
  v_lng double precision;
  v_r double precision;
  v_d double precision;
begin
  select * into s from public.visit_settings where id = 1;
  if p_purpose <> 'profile' or not s.geo_profile_enabled then
    return jsonb_build_object('ok', true, 'reason', 'off');
  end if;
  if s.geo_admin_exempt and public.is_admin() then
    return jsonb_build_object('ok', true, 'reason', 'exempt');
  end if;

  -- 給与管理の打刻と同じ職場の位置・半径(読むだけ)。数として読めないものは未設定と同じ
  select case when value ~ '^\s*-?[0-9]+(\.[0-9]+)?\s*$' then value::double precision end into v_lat
    from public.app_settings where key = 'clock_base_lat';
  select case when value ~ '^\s*-?[0-9]+(\.[0-9]+)?\s*$' then value::double precision end into v_lng
    from public.app_settings where key = 'clock_base_lng';
  select case when value ~ '^\s*[0-9]+\s*$' then value::double precision end into v_r
    from public.app_settings where key = 'clock_radius_m';
  if v_lat is null or v_lng is null or coalesce(v_r, 0) <= 0 then
    return jsonb_build_object('ok', true, 'reason', 'nobase');
  end if;

  if p_lat is null or p_lng is null or not (p_lat between -90 and 90) or not (p_lng between -180 and 180) then
    return jsonb_build_object('ok', s.geo_allow_unknown, 'reason', 'unknown');
  end if;

  -- 2点間の距離(m。給与管理の haversineMeters と同じ式・地球の半径 6371km)
  v_d := 2 * 6371000 * asin(sqrt(
           power(sin(radians(p_lat - v_lat) / 2), 2)
           + cos(radians(v_lat)) * cos(radians(p_lat)) * power(sin(radians(p_lng - v_lng) / 2), 2)));
  return jsonb_build_object('ok', v_d <= v_r, 'reason', case when v_d <= v_r then 'in' else 'out' end,
                            'distance_m', round(v_d));
end;
$_$;


--
-- Name: visit_guide_view_progress(uuid, numeric, numeric); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_duration numeric := case when p_duration_sec > 0 and p_duration_sec < 86400 then round(p_duration_sec, 1) end;
begin
  update public.visit_guide_views v
  set duration_sec = coalesce(v_duration, v.duration_sec),
      watched_sec = greatest(
        v.watched_sec,
        least(round(greatest(coalesce(p_watched_sec, 0), 0), 1), coalesce(v_duration, v.duration_sec, 0))
      ),
      updated_at = now()
  where v.id = p_view_id
    and v.user_id = auth.uid()
    and v.opened_at > now() - interval '12 hours';
end;
$$;


--
-- Name: visit_guide_view_start(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_guide_view_start(p_guide_id uuid) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_id uuid;
  v_title text;
begin
  if auth.uid() is null then
    return null;
  end if;
  select g.title into v_title from public.visit_guides g
    where g.id = p_guide_id and g.video_path is not null
      and (
        public.is_admin()
        or (g.for_admin and public.visit_my_role() in ('owner', 'viewer', 'masked'))
        or (g.for_staff and public.visit_is_staff())
      );
  if v_title is null then
    return null;
  end if;
  insert into public.visit_guide_views (guide_id, user_id) values (p_guide_id, auth.uid())
  returning id into v_id;
  if (select count(*) from public.visit_activity_logs l
      where l.user_id = auth.uid() and l.category = 'アプリの解説' and l.created_at > now() - interval '1 minute') < 10 then
    perform public.visit_log_write('アプリの解説', null, null, null, '視聴: ' || v_title);
  end if;
  return v_id;
end;
$$;


--
-- Name: visit_hourly(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_hourly(p_date date) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_masked boolean := public.visit_is_masked();
  s public.visit_settings%rowtype;
  v_start timestamptz;
  v jsonb;
begin
  if not (public.visit_can_view() or v_masked) then raise exception 'not authorized'; end if;
  select * into s from public.visit_settings where id = 1;
  v_start := (p_date + s.day_start) at time zone 'Asia/Tokyo';
  with hours as (
    select h, v_start + make_interval(hours => h) as t0, v_start + make_interval(hours => h + 1) as t1
    from generate_series(0, 23) h
  ), e as (
    -- その営業日の 24 時間のうちに少しでも店内にいた人(営業日は問わない)
    select entered_at, exited_at from public.visit_entries
    where canceled_at is null
      and entered_at < v_start + interval '24 hours'
      and (exited_at is null or exited_at > v_start)
  )
  select jsonb_build_object(
    'masked', v_masked, 'date', p_date, 'upper_limit', case when v_masked then null else s.upper_limit end,
    'weather', public.visit_weather_day(p_date),
    'hours', jsonb_agg(jsonb_build_object(
      'hour', extract(hour from hours.t0 at time zone 'Asia/Tokyo')::int,
      'future', hours.t0 > now(),
      'entries', case when v_masked then null else
        (select count(*) from e where e.entered_at >= hours.t0 and e.entered_at < hours.t1) end,
      'exits', case when v_masked then null else
        (select count(*) from e where e.exited_at >= hours.t0 and e.exited_at < hours.t1) end,
      'inside', case when v_masked or hours.t0 > now() then null else
        (select count(*) from e where e.entered_at < least(hours.t1, now()) and (e.exited_at is null or e.exited_at >= least(hours.t1, now()))) end,
      'temp', w.temp, 'precip', w.precip_1h, 'sun', w.sun_1h
    ) order by hours.h))
  into v
  from hours
  left join public.visit_weather_hourly w on w.station = s.weather_station and w.obs_at = hours.t1;
  return v;
end;
$$;


--
-- Name: visit_in_report_hours(timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_in_report_hours(p_at timestamp with time zone) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select case when s.report_start <= s.report_end
              then (p_at at time zone 'Asia/Tokyo')::time between s.report_start and s.report_end
              else (p_at at time zone 'Asia/Tokyo')::time >= s.report_start
                or (p_at at time zone 'Asia/Tokyo')::time <= s.report_end end
  from public.visit_settings s where s.id = 1;
$$;


--
-- Name: visit_inside_cancel(bigint, double precision, double precision, double precision); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_inside_cancel(p_id bigint, p_lat double precision DEFAULT NULL::double precision, p_lng double precision DEFAULT NULL::double precision, p_accuracy double precision DEFAULT NULL::double precision) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.visit_is_staff() or public.visit_is_masked() then raise exception 'not authorized'; end if;
  if not (public.visit_geo_judge('profile', p_lat, p_lng) ->> 'ok')::boolean then
    raise exception '範囲外なので操作できません';
  end if;
  update public.visit_entries
  set canceled_at = now(), canceled_by = auth.uid(), updated_at = now()
  where id = p_id and canceled_at is null;
  if not found then raise exception 'この入店はもう取り消されています'; end if;
  perform public.visit_check_thresholds();
end;
$$;


--
-- Name: visit_inside_count(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_inside_count() RETURNS integer
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select count(*)::int from public.visit_entries
  where exited_at is null and canceled_at is null;
$$;


--
-- Name: visit_inside_edit_entered(bigint, integer, double precision, double precision, double precision); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_inside_edit_entered(p_id bigint, p_minutes integer, p_lat double precision DEFAULT NULL::double precision, p_lng double precision DEFAULT NULL::double precision, p_accuracy double precision DEFAULT NULL::double precision) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_old timestamptz;
  v_exit timestamptz;
  v_at timestamptz;
  v_local timestamp;
begin
  if not public.visit_is_staff() or public.visit_is_masked() then raise exception 'not authorized'; end if;
  if not (public.visit_geo_judge('profile', p_lat, p_lng) ->> 'ok')::boolean then
    raise exception '範囲外なので操作できません';
  end if;
  if p_minutes is null or p_minutes not between 0 and 1439 then raise exception '時刻は「21:30」のように入れてください'; end if;

  select entered_at, exited_at into v_old, v_exit from public.visit_entries
  where id = p_id and canceled_at is null
  for update;
  if v_old is null then raise exception 'この入店はもう取り消されています'; end if;

  v_local := (v_old at time zone 'Asia/Tokyo')::date + make_interval(mins => p_minutes);
  if v_local - (v_old at time zone 'Asia/Tokyo') > interval '12 hours' then v_local := v_local - interval '1 day';
  elsif (v_old at time zone 'Asia/Tokyo') - v_local > interval '12 hours' then v_local := v_local + interval '1 day';
  end if;
  v_at := v_local at time zone 'Asia/Tokyo';
  if v_at > now() then raise exception 'いまより後の時刻にはできません'; end if;
  if v_exit is not null and v_at >= v_exit then raise exception '退店の時刻より前にしてください'; end if;

  update public.visit_entries
  set entered_at = v_at, business_date = public.visit_business_date(v_at), updated_at = now()
  where id = p_id;
  return jsonb_build_object('entered_at', v_at);
end;
$$;


--
-- Name: visit_inside_now(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_inside_now() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_bd date := public.visit_business_date(now());
  v_long int;
  v jsonb;
begin
  if not public.visit_is_staff() then raise exception 'not authorized'; end if;
  if public.visit_is_masked() then
    return jsonb_build_object('masked', true, 'business_date', v_bd);
  end if;
  select long_stay_minutes into v_long from public.visit_settings where id = 1;
  select jsonb_build_object(
    'masked', false,
    'business_date', v_bd,
    'long_stay_minutes', v_long,
    'inside', count(*),
    'list', coalesce(jsonb_agg(jsonb_build_object(
      'id', v.id, 'key_no', v.key_no, 'entered_at', v.entered_at,
      'previous_day', v.business_date < v_bd,
      'age', (select label from public.visit_age_groups where id = v.age_group_id),
      'traits', coalesce((select jsonb_agg(t.label order by t.sort_order) from public.visit_traits t where t.id = any (v.trait_ids)), '[]'::jsonb),
      'trait2', (select label from public.visit_traits2 where id = v.trait2_id),
      'age_id', v.age_group_id, 'trait_ids', to_jsonb(v.trait_ids), 'trait2_id', v.trait2_id
    ) order by v.entered_at), '[]'::jsonb))
  into v
  from public.visit_entries v
  where v.exited_at is null and v.canceled_at is null;
  return v;
end;
$$;


--
-- Name: visit_is_masked(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_is_masked() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.is_admin() and not public.is_owner()
     and (select mask_sysadmin from public.visit_settings where id = 1);
$$;


--
-- Name: visit_is_staff(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_is_staff() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.employees
    where auth_user_id = auth.uid() and status in ('active', 'dummy')
  ) or exists (
    select 1 from public.ops_shared_accounts
    where auth_user_id = auth.uid() and is_active
  );
$$;


--
-- Name: visit_log_hm(timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_log_hm(p_at timestamp with time zone) RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$ select case when p_at is null then 'なし' else to_char(p_at at time zone 'Asia/Tokyo', 'FMMM/FMDD HH24:MI') end $$;


--
-- Name: visit_log_stay(timestamp with time zone, timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_log_stay(p_from timestamp with time zone, p_to timestamp with time zone) RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select case when p_from is null or p_to is null then '' else (
    select case when m >= 60 then format('%s時間%s分', m / 60, m % 60) else format('%s分', m) end
    from (select greatest(0, floor(extract(epoch from (p_to - p_from)) / 60))::int as m) s
  ) end
$$;


--
-- Name: visit_log_test_notify(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_log_test_notify(p_detail text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if auth.uid() is null or not public.is_admin() then return; end if;
  if (select count(*) from public.visit_activity_logs l
      where l.user_id = auth.uid() and l.category = 'テスト通知' and l.created_at > now() - interval '1 minute') >= 30 then
    return;
  end if;
  insert into public.visit_activity_logs (category, detail, source)
  values ('テスト通知', left(coalesce(p_detail, ''), 1000), public.ops_request_source());
end;
$$;


--
-- Name: visit_log_value(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_log_value(p jsonb) RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $_$
  select case
    when p is null or p = 'null'::jsonb then 'なし'
    when jsonb_typeof(p) = 'boolean' then case when p::text = 'true' then 'オン' else 'オフ' end
    when jsonb_typeof(p) = 'string' and (p #>> '{}') ~ '^\d{2}:\d{2}:\d{2}$' then left(p #>> '{}', 5)
    else p #>> '{}'
  end
$_$;


--
-- Name: visit_log_write(text, bigint, bigint, integer, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_log_write(p_category text, p_entry bigint, p_feedback bigint, p_key integer, p_detail text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  insert into public.visit_activity_logs (category, entry_id, feedback_id, key_no, detail, source)
  values (p_category, p_entry, p_feedback, p_key, left(p_detail, 1000), public.ops_request_source());
$$;


--
-- Name: visit_lookup(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_lookup(p_key integer) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  -- 伏せ字の管理者には返さない(番号を順に調べて店内の様子がわかってしまうため)
  select case when not public.visit_is_staff() or public.visit_is_masked() then null else (
    select jsonb_build_object(
      'id', v.id, 'key_no', v.key_no, 'entered_at', v.entered_at,
      'age', (select label from public.visit_age_groups where id = v.age_group_id),
      'traits', coalesce((select jsonb_agg(t.label order by t.sort_order) from public.visit_traits t where t.id = any (v.trait_ids)), '[]'::jsonb),
      'trait2', (select label from public.visit_traits2 where id = v.trait2_id),
      'previous_day', v.business_date < public.visit_business_date(now()))
    from public.visit_entries v
    where v.key_no = p_key and v.exited_at is null and v.canceled_at is null
  ) end;
$$;


--
-- Name: visit_my_last_op(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_my_last_op() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  l record;
begin
  if not public.visit_is_staff() then raise exception 'not authorized'; end if;
  select g.id, g.category, g.entry_id, g.key_no, g.created_at into l
  from public.visit_activity_logs g
  where g.user_id = auth.uid() and g.entry_id is not null
    and g.category in ('入店', '退店', '入店の取り消し', '退店の取り消し')
  order by g.created_at desc, g.id desc
  limit 1;
  if l.id is null or l.category not in ('入店', '退店') then return null; end if;
  if l.created_at < now() - interval '2 hours' then return null; end if;
  if not exists (select 1 from public.visit_entries e
                 where e.id = l.entry_id and e.canceled_at is null
                   and (l.category = '入店' or (e.exited_at is not null and e.exit_method = 'normal'))) then
    return null;
  end if;
  return jsonb_build_object('log_id', l.id, 'action', case l.category when '入店' then 'enter' else 'exit' end,
                            'key_no', l.key_no, 'at', l.created_at, 'until', l.created_at + interval '2 hours');
end;
$$;


--
-- Name: visit_my_role(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_my_role() RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select case
    when public.is_owner() then 'owner'
    when public.visit_can_view() then 'viewer'
    when public.visit_is_masked() then 'masked'
    when public.visit_is_staff() then 'staff'
  end;
$$;


--
-- Name: visit_profile_text(integer, integer[], integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_profile_text(p_age integer, p_traits integer[], p_trait2 integer) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select concat_ws('・', (select label from public.visit_age_groups where id = p_age),
                   nullif((select string_agg(t.label, '・' order by t.sort_order) from public.visit_traits t where t.id = any (p_traits)), ''),
                   (select label from public.visit_traits2 where id = p_trait2));
$$;


--
-- Name: visit_recent(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_recent() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select case when not public.visit_is_staff() or public.visit_is_masked() then '[]'::jsonb else (
    select coalesce(jsonb_agg(r order by r.at desc), '[]'::jsonb) from (
      select x.id, x.key_no, x.action, x.at, x.mine,
        coalesce(
          (select coalesce(nullif(e.nickname, ''), e.name) from public.employees e where e.auth_user_id = x.by_uid limit 1),
          (select a.label from public.ops_shared_accounts a where a.auth_user_id = x.by_uid limit 1),
          '') as by_name
      from (
        select v.id, v.key_no, 'enter' as action, v.entered_at as at, v.entered_by as by_uid,
               v.entered_by = auth.uid() as mine
        from public.visit_entries v
        where v.canceled_at is null and v.entered_at > now() - interval '30 minutes'
        union all
        select v.id, v.key_no, 'exit', v.exited_at, v.exited_by, v.exited_by = auth.uid()
        from public.visit_entries v
        where v.canceled_at is null and v.exit_method = 'normal' and v.exited_at > now() - interval '10 minutes'
        order by 4 desc limit 20
      ) x
    ) r
  ) end;
$$;


--
-- Name: visit_recompute_business_dates(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_recompute_business_dates() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare n int;
begin
  update public.visit_entries
  set business_date = public.visit_business_date(entered_at), updated_at = now()
  where business_date is distinct from public.visit_business_date(entered_at);
  get diagnostics n = row_count;
  return n;
end;
$$;


--
-- Name: visit_run_notify_job(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_run_notify_job() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  s public.visit_settings%rowtype;
  v_now timestamp := now() at time zone 'Asia/Tokyo';
  v_bd date := public.visit_business_date(now());
  v_slot timestamp;
  v_msgs jsonb := '[]'::jsonb;
  v_count int;
  v_total int;
  v_req int;
  v_req_detail text;
  v_since timestamptz;
begin
  select * into s from public.visit_settings where id = 1;

  -- 定時報告: 開始時刻から interval 時間ごとの枠のうち、いまから15分以内に過ぎたもの(1回だけ)
  if s.report_enabled then
    -- 枠は「その日の開始時刻」から終了時刻まで(終了が開始より前なら翌日の終了時刻まで)。
    -- 日をまたぐ設定のため、昨日の開始から始まる枠も候補にする
    select t into v_slot
    from (values (v_now::date - 1 + s.report_start), (v_now::date + s.report_start)) b(base)
    cross join lateral generate_series(
      b.base,
      b.base + case when s.report_end >= s.report_start then s.report_end - s.report_start
                    else s.report_end - s.report_start + interval '24 hours' end,
      make_interval(hours => s.report_interval_hours)) t
    where t <= v_now and t > v_now - interval '15 minutes'
    order by t desc limit 1;
    if v_slot is not null then
      insert into public.visit_notify_log (kind, slot) values ('report', to_char(v_slot, 'YYYY-MM-DD HH24:MI'))
      on conflict do nothing;
      if found then
        v_count := public.visit_inside_count();
        select count(*) into v_total from public.visit_entries where business_date = v_bd and canceled_at is null;
        v_msgs := v_msgs || jsonb_build_array(jsonb_build_object(
          'title', format('入店状況 %s', to_char(v_slot, 'FMHH24:MI')),
          'body', format('現在 %s人 / 本日累計 %s人', v_count, v_total),
          'masked_title', format('入店状況 %s', to_char(v_slot, 'FMHH24:MI')),
          'masked_body', '現在 ＊＊人 / 本日累計 ＊＊＊人',
          'url', '/visit/admin'));
      end if;
    end if;
  end if;

  -- 要望のまとめ: 指定時刻を過ぎてから15分以内に1回。前回のまとめ以降に入った要望(2026-12-03)
  if s.request_summary_enabled
     and v_now::time >= s.request_summary_time and v_now::time < s.request_summary_time + interval '15 minutes' then
    insert into public.visit_notify_log (kind, slot) values ('request_summary', v_bd::text) on conflict do nothing;
    if found then
      -- 前回のまとめ(今回の行を除く)の送信時刻。無ければその営業日の始まりから
      select max(sent_at) into v_since from public.visit_notify_log
      where kind = 'request_summary' and slot <> v_bd::text;
      if v_since is null then
        v_since := (v_bd + s.day_start) at time zone 'Asia/Tokyo';
      end if;
      select coalesce(sum(f.n), 0), string_agg(format('%s %s件', c.label, f.n), '・' order by c.sort_order)
      into v_req, v_req_detail
      from (select category_id, count(*) n from public.visit_feedback
            where kind = 'request' and created_at >= v_since and created_at < now() group by category_id) f
      join public.visit_feedback_categories c on c.id = f.category_id;
      if v_req > 0 then
        v_msgs := v_msgs || jsonb_build_array(jsonb_build_object(
          'title', format('要望のまとめ %s件', v_req),
          'body', format('%s(%s 以降。内容はアプリで確認してください)', v_req_detail,
                         to_char(v_since at time zone 'Asia/Tokyo', 'FMMM/FMDD HH24:MI')),
          'masked_title', '要望のまとめ',
          'masked_body', '(伏せ字の設定のため内容は表示しません)',
          'url', '/visit/admin/feedback'));
      end if;
    end if;
  end if;

  perform public.visit_dispatch(v_msgs);
end;
$$;


--
-- Name: visit_settings_guard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_settings_guard() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.is_owner() and (
       new.mask_sysadmin is distinct from old.mask_sysadmin
    or new.managers_can_view is distinct from old.managers_can_view
    or new.staff_can_view is distinct from old.staff_can_view
    or new.notify_owner is distinct from old.notify_owner
    or new.notify_sysadmin is distinct from old.notify_sysadmin) then
    raise exception '伏せ字・店長・スタッフ・通知を受け取る人の設定はオーナーだけが変更できます';
  end if;
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end;
$$;


--
-- Name: visit_settings_log(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_settings_log() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  -- 伏せ字は画面と同じ「システム管理者に見せる」(オン = 見せる)の向きで残す(2026-12-01)
  v_old jsonb := (to_jsonb(old) - 'mask_sysadmin') || jsonb_build_object('sysadmin_can_view', not old.mask_sysadmin);
  v_new jsonb := (to_jsonb(new) - 'mask_sysadmin') || jsonb_build_object('sysadmin_can_view', not new.mask_sysadmin);
  v_label jsonb := '{
    "day_start": "翌日入店の時刻", "long_stay_minutes": "長時間滞在(分)",
    "report_enabled": "定時の人数報告", "report_start": "報告の開始", "report_end": "報告の終わり",
    "report_interval_hours": "報告の間隔(時間)",
    "upper_enabled": "上限の通知", "upper_limit": "上限(人)", "lower_enabled": "下限の通知", "lower_limit": "下限(人)",
    "complaint_enabled": "クレームの通知", "request_summary_enabled": "要望のまとめ", "request_summary_time": "要望のまとめの時刻",
    "notify_owner": "通知を受け取る(オーナー)", "notify_sysadmin": "通知を受け取る(システム管理者)",
    "sysadmin_can_view": "システム管理者に見せる", "managers_can_view": "店長に見せる", "staff_can_view": "スタッフに見せる",
    "weather_station": "天候の観測所", "trait2_title": "特徴の分類2の見出し",
    "geo_profile_enabled": "客層の訂正を現場だけにする", "geo_admin_exempt": "管理者は現場以外でも操作できる",
    "geo_allow_unknown": "位置情報が取れないときも許可(緊急用)"}';
  v_parts text[];
begin
  select array_agg(format('%s: %s → %s', coalesce(v_label ->> k, k), public.visit_log_value(v_old -> k), public.visit_log_value(v_new -> k)) order by k)
    into v_parts
  from jsonb_object_keys(v_new) k
  where k not in ('id', 'updated_at', 'updated_by') and (v_old -> k) is distinct from (v_new -> k);
  if v_parts is not null then
    perform public.visit_log_write('設定の変更', null, null, null, array_to_string(v_parts, ' / '));
  end if;
  return null;
end;
$$;


--
-- Name: visit_settings_recompute(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_settings_recompute() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare n int;
begin
  if new.day_start is distinct from old.day_start then
    n := public.visit_recompute_business_dates();
    if n > 0 then
      perform public.visit_log_write('設定の変更', null, null, null,
        format('翌日入店の時刻の変更に合わせて、これまでの入店 %s件の営業日を数え直しました', n));
    end if;
  end if;
  return null;
end;
$$;


--
-- Name: visit_stay_median(double precision[], boolean[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_stay_median(p_dur double precision[], p_done boolean[]) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  with o as (
    select d, e from unnest(p_dur, p_done) as t(d, e) where d is not null
  ), c as (
    select count(*) filter (where e) as exited, count(*) filter (where not e) as inside from o
  ), r as (
    -- その時点でまだ残っている人数(同じ長さなら、退店した人を先に数える)
    select d, e, count(*) over (order by d desc, e asc rows between unbounded preceding and current row) as nrisk from o
  ), s as (
    select d, e, exp(sum(case when e then ln(greatest(1 - 1.0 / nrisk, 1e-12)) else 0 end)
                   over (order by d, e desc rows between unbounded preceding and current row)) as surv
    from r
  )
  select jsonb_build_object(
    'minutes', case
      when c.exited = 0 then null
      when c.inside = 0 then (select round(percentile_cont(0.5) within group (order by d))::int from o)
      when c.exited < 5 then null
      else (select round(min(d))::int from s where e and surv <= 0.5 + 1e-9)
    end,
    'exited', c.exited, 'inside', c.inside)
  from c;
$$;


--
-- Name: visit_stay_trend(date, date, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_stay_trend(p_from date, p_to date, p_unit text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_masked boolean := public.visit_is_masked();
begin
  if not (public.visit_can_view() or v_masked) then raise exception 'not authorized'; end if;
  if p_to < p_from or p_to - p_from > 400 then raise exception '期間が不正です'; end if;
  if p_unit not in ('days', 'weeks', 'months') then raise exception '単位が不正です'; end if;
  if v_masked then return jsonb_build_object('masked', true); end if;
  return (
    with x as (
      select case p_unit
               when 'days' then to_char(business_date, 'YYYY-MM-DD')
               when 'weeks' then to_char(date_trunc('week', business_date), 'YYYY-MM-DD')
               else to_char(business_date, 'YYYY-MM') end as k,
             extract(epoch from (exited_at - entered_at)) / 60 as dur,
             true as done
      from public.visit_entries
      where business_date between p_from and p_to and canceled_at is null
        and exited_at is not null and exit_method <> 'bulk'
    )
    select jsonb_build_object('masked', false,
      'buckets', coalesce((select jsonb_object_agg(k, m) from
                   (select k, public.visit_stay_median(array_agg(dur), array_agg(done)) as m from x group by k) g), '{}'::jsonb),
      'all', (select public.visit_stay_median(array_agg(dur), array_agg(done)) from x))
  );
end;
$$;


--
-- Name: visit_timeline(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_timeline() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_masked boolean := public.visit_is_masked();
  s public.visit_settings%rowtype;
  v_bd date := public.visit_business_date(now());
  v_from timestamptz;
  v jsonb;
begin
  if not (public.visit_can_view() or v_masked) then raise exception 'not authorized'; end if;
  select * into s from public.visit_settings where id = 1;
  v_from := ((v_bd - 3) + s.day_start) at time zone 'Asia/Tokyo';
  if v_masked then
    return jsonb_build_object('masked', true, 'from', v_from, 'now', now(), 'day_start', s.day_start);
  end if;
  select jsonb_build_object(
    'masked', false, 'from', v_from, 'now', now(), 'day_start', s.day_start,
    'rows', coalesce(jsonb_agg(jsonb_build_object(
      'id', x.id, 'key_no', x.key_no, 'entered_at', x.entered_at, 'exited_at', x.exited_at, 'exit_method', x.exit_method,
      'age', (select label from public.visit_age_groups where id = x.age_group_id),
      'traits', coalesce((select jsonb_agg(t.label order by t.sort_order) from public.visit_traits t where t.id = any (x.trait_ids)), '[]'::jsonb),
      'trait2', (select label from public.visit_traits2 where id = x.trait2_id),
      'age_id', x.age_group_id, 'trait_ids', to_jsonb(x.trait_ids), 'trait2_id', x.trait2_id
    ) order by x.entered_at), '[]'::jsonb))
  into v
  from public.visit_entries x
  where x.canceled_at is null
    and x.entered_at <= now()
    and (x.exited_at is null or x.exited_at > v_from);
  return v;
end;
$$;


--
-- Name: visit_today_entries(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_today_entries() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_bd date := public.visit_business_date(now());
begin
  if not public.visit_is_staff() or public.visit_is_masked() then raise exception 'not authorized'; end if;
  return jsonb_build_object(
    'business_date', v_bd,
    'now', now(),
    'long_stay_minutes', (select long_stay_minutes from public.visit_settings where id = 1),
    'rows', (select coalesce(jsonb_agg(jsonb_build_object(
               'id', e.id, 'key_no', e.key_no, 'entered_at', e.entered_at,
               'exited_at', e.exited_at, 'exit_method', e.exit_method,
               'previous_day', e.business_date < v_bd,
               'age', (select label from public.visit_age_groups where id = e.age_group_id),
               'traits', coalesce((select jsonb_agg(t.label order by t.sort_order) from public.visit_traits t where t.id = any (e.trait_ids)), '[]'::jsonb),
               'trait2', (select label from public.visit_traits2 where id = e.trait2_id),
               'age_id', e.age_group_id, 'trait_ids', to_jsonb(e.trait_ids), 'trait2_id', e.trait2_id
             ) order by e.entered_at, e.id), '[]')
             from public.visit_entries e
             where e.canceled_at is null and (e.business_date = v_bd or e.exited_at is null)));
end;
$$;


--
-- Name: visit_undo_exit(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_undo_exit(p_id bigint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.visit_is_staff() then raise exception 'not authorized'; end if;
  begin
    update public.visit_entries
    set exited_at = null, exit_method = null, exited_by = null, updated_at = now()
    where id = p_id and exited_at is not null and canceled_at is null
      and (public.visit_can_view()
           or (exited_at > now() - interval '10 minutes'
               and (not public.visit_is_masked() or exited_by = auth.uid())));
  exception when unique_violation then
    raise exception 'この番号はすでに別の入店で使われています';
  end;
  if not found then raise exception '戻せません(10分を過ぎたものは管理者が直します)'; end if;
  perform public.visit_check_thresholds();
end;
$$;


--
-- Name: visit_undo_last(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_undo_last(p_log_id bigint) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v jsonb := public.visit_my_last_op();
  v_entry bigint;
begin
  if v is null or (v ->> 'log_id')::bigint is distinct from p_log_id then
    raise exception '取り消せる操作がありません(画面を読み直してください)';
  end if;
  select entry_id into v_entry from public.visit_activity_logs where id = p_log_id;
  if v ->> 'action' = 'enter' then
    update public.visit_entries
    set canceled_at = now(), canceled_by = auth.uid(), updated_at = now()
    where id = v_entry and canceled_at is null;
  else
    begin
      update public.visit_entries
      set exited_at = null, exit_method = null, exited_by = null, updated_at = now()
      where id = v_entry and canceled_at is null and exited_at is not null;
    exception when unique_violation then
      raise exception 'この番号はいま別の入店で使われているので、退店を取り消せません';
    end;
  end if;
  if not found then raise exception '取り消せる操作がありません(画面を読み直してください)'; end if;
  perform public.visit_check_thresholds();
  return v;
end;
$$;


--
-- Name: visit_weather_apply(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_weather_apply() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  r record;
  j jsonb;
  k int;
  total int := 0;
begin
  for r in
    select q.request_id, q.station, q.requested_at, h.status_code, h.content
    from public.visit_weather_requests q
    left join net._http_response h on h.id = q.request_id
    where q.applied_at is null
    order by q.request_id
  loop
    if r.status_code is null then
      -- まだ応答が無い。30分を過ぎたら諦める(次の回で取り直す)
      if r.requested_at < now() - interval '30 minutes' then
        update public.visit_weather_requests set applied_at = now(), result = '応答なし' where request_id = r.request_id;
      end if;
      continue;
    end if;
    if r.status_code <> 200 then
      update public.visit_weather_requests set applied_at = now(), result = format('取得失敗(status=%s)', r.status_code)
      where request_id = r.request_id;
      continue;
    end if;
    begin
      j := r.content::jsonb;
    exception when others then
      update public.visit_weather_requests set applied_at = now(), result = '応答がJSONではありません' where request_id = r.request_id;
      continue;
    end;

    insert into public.visit_weather_hourly (station, obs_at, temp, precip_1h, sun_1h, humidity, wind, fetched_at)
    select r.station,
           to_timestamp(e.key, 'YYYYMMDDHH24MISS')::timestamp at time zone 'Asia/Tokyo',
           public.visit_amedas_value(e.value -> 'temp'),
           public.visit_amedas_value(e.value -> 'precipitation1h'),
           public.visit_amedas_value(e.value -> 'sun1h'),
           public.visit_amedas_value(e.value -> 'humidity')::smallint,
           public.visit_amedas_value(e.value -> 'wind'),
           now()
    from jsonb_each(j) e
    where e.key ~ '^[0-9]{10}0000$'
    on conflict (station, obs_at) do update
      set temp = excluded.temp, precip_1h = excluded.precip_1h, sun_1h = excluded.sun_1h,
          humidity = excluded.humidity, wind = excluded.wind, fetched_at = excluded.fetched_at;
    get diagnostics k = row_count;
    total := total + k;
    update public.visit_weather_requests set applied_at = now(), result = format('%s件', k) where request_id = r.request_id;
  end loop;

  delete from public.visit_weather_requests where requested_at < now() - interval '7 days';
  return total;
end;
$_$;


--
-- Name: visit_weather_day(date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_weather_day(p_date date) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  with s as (
    select weather_station as st, ((p_date + day_start) at time zone 'Asia/Tokyo') as t0
    from public.visit_settings where id = 1
  ), w as (
    select h.* from public.visit_weather_hourly h, s
    where h.station = s.st and h.obs_at > s.t0 and h.obs_at <= s.t0 + interval '24 hours'
  ), a as (
    select count(*) as n, max(temp) as tmax, min(temp) as tmin, sum(precip_1h) as precip, sum(sun_1h) as sun,
           count(*) filter (where precip_1h >= 0.5) as rain_hours
    from w
  )
  select case when a.n = 0 then null else jsonb_build_object(
    'label', case when a.precip >= 1.0 then '雨' when a.sun >= 5 then '晴' else '曇' end,
    'tmax', a.tmax, 'tmin', a.tmin, 'precip', coalesce(a.precip, 0), 'sun', coalesce(a.sun, 0),
    'rain_hours', a.rain_hours, 'hours', a.n
  ) end
  from a;
$$;


--
-- Name: visit_weather_job(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_weather_job() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform public.visit_weather_apply();
  perform public.visit_weather_request(9);
end;
$$;


--
-- Name: visit_weather_request(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.visit_weather_request(p_hours integer DEFAULT 9) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_station text;
  v_now timestamp := now() at time zone 'Asia/Tokyo';
  v_from timestamp;
  v_block timestamp;
  v_name text;
  v_id bigint;
  n int := 0;
begin
  select weather_station into v_station from public.visit_settings where id = 1;
  if v_station is null then return 0; end if;
  v_from := v_now - make_interval(hours => greatest(1, least(coalesce(p_hours, 9), 264)));
  v_from := date_trunc('day', v_from) + make_interval(hours => (extract(hour from v_from)::int / 3) * 3);
  for v_block in select generate_series(v_from, v_now, interval '3 hours') loop
    v_name := to_char(v_block, 'YYYYMMDD_HH24');
    v_id := net.http_get(
      url := format('https://www.jma.go.jp/bosai/amedas/data/point/%s/%s.json', v_station, v_name),
      timeout_milliseconds := 15000
    );
    insert into public.visit_weather_requests (request_id, station, block) values (v_id, v_station, v_name);
    n := n + 1;
  end loop;
  return n;
end;
$$;


--
-- Name: work_setting_at(date, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.work_setting_at(p_date date, p_key text) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select value from work_time_settings
  where key = p_key and effective_from <= p_date
  order by effective_from desc
  limit 1;
$$;


--
-- Name: activity_logs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.activity_logs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_id uuid,
    actor_name text,
    action text NOT NULL,
    detail text,
    source text
);


--
-- Name: COLUMN activity_logs.source; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.activity_logs.source IS '実行環境(アプリ / ブラウザ / GitHub / Supabase / Cloudflare / Claude)。不明は null';


--
-- Name: advance_payments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.advance_payments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    employee_id uuid NOT NULL,
    work_date date NOT NULL,
    amount integer NOT NULL,
    note text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT advance_payments_amount_check CHECK ((amount >= 0))
);


--
-- Name: app_guide_views; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.app_guide_views (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    guide_id uuid NOT NULL,
    employee_id uuid NOT NULL,
    opened_at timestamp with time zone DEFAULT now() NOT NULL,
    watched_sec numeric(8,1) DEFAULT 0 NOT NULL,
    duration_sec numeric(8,1),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT app_guide_views_duration_sec_check CHECK (((duration_sec IS NULL) OR (duration_sec > (0)::numeric))),
    CONSTRAINT app_guide_views_watched_sec_check CHECK ((watched_sec >= (0)::numeric))
);


--
-- Name: TABLE app_guide_views; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.app_guide_views IS 'アプリの解説の動画の視聴履歴。再生画面を開くたびに1行。watched_sec = 実際に再生した秒数(動画の長さが上限)。管理者だけが読める。書き込みは app_guide_view_start / app_guide_view_progress だけ。';


--
-- Name: app_guides; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.app_guides (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    title text NOT NULL,
    url text,
    summary text DEFAULT ''::text NOT NULL,
    for_admin boolean DEFAULT true NOT NULL,
    for_employee boolean DEFAULT false NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    video_path text,
    video_size bigint,
    video_created_at timestamp with time zone,
    video_file_name text,
    CONSTRAINT app_guides_check CHECK ((for_admin OR for_employee)),
    CONSTRAINT app_guides_link_check CHECK (((url IS NOT NULL) OR (video_path IS NOT NULL))),
    CONSTRAINT app_guides_summary_check CHECK ((length(summary) <= 400)),
    CONSTRAINT app_guides_title_check CHECK (((length(TRIM(BOTH FROM title)) >= 1) AND (length(TRIM(BOTH FROM title)) <= 60))),
    CONSTRAINT app_guides_url_check CHECK (((url IS NULL) OR ((url ~ '^https?://'::text) AND (length(url) <= 1000)))),
    CONSTRAINT app_guides_video_file_name_check CHECK (((video_file_name IS NULL) OR (length(video_file_name) <= 255)))
);


--
-- Name: TABLE app_guides; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.app_guides IS 'アプリの解説(操作説明の動画・資料へのリンク)。for_admin/for_employee が公開対象。従業員は for_employee の行だけ読める。';


--
-- Name: COLUMN app_guides.video_path; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.app_guides.video_path IS 'Storage バケット app-guides 内のパス（動画をアプリに保存した場合）。url とどちらか一方';


--
-- Name: COLUMN app_guides.video_size; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.app_guides.video_size IS '動画のバイト数（設定画面で容量の目安を出すため）';


--
-- Name: COLUMN app_guides.video_created_at; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.app_guides.video_created_at IS '動画ファイルの作成日時（設定画面で登録。既定はファイルの最終更新日時）';


--
-- Name: COLUMN app_guides.video_file_name; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.app_guides.video_file_name IS 'アップロードした動画の元のファイル名（設定画面で表示。Storage のパスはランダムID）';


--
-- Name: app_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.app_settings (
    key text NOT NULL,
    value text DEFAULT ''::text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: business_days; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.business_days (
    date date NOT NULL,
    day_type text NOT NULL,
    holiday_name text,
    status text NOT NULL,
    open_min integer,
    close_min integer,
    overnight boolean DEFAULT false NOT NULL,
    is_manual boolean DEFAULT false NOT NULL,
    note text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT business_days_close_min_check CHECK (((close_min >= 1) AND (close_min <= 2880))),
    CONSTRAINT business_days_day_type_check CHECK ((day_type = ANY (ARRAY['weekday'::text, 'fri'::text, 'sat'::text, 'sun'::text, 'holiday'::text, 'pre_holiday'::text]))),
    CONSTRAINT business_days_open_min_check CHECK (((open_min >= 0) AND (open_min <= 1439))),
    CONSTRAINT business_days_status_check CHECK ((status = ANY (ARRAY['open'::text, 'closed'::text, 'temp_closed'::text])))
);


--
-- Name: TABLE business_days; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.business_days IS '営業カレンダーの日ごとの営業情報。is_manual=true は手で変更した日で、作り直しで上書きしない。note は非公開。';


--
-- Name: business_hour_patterns; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.business_hour_patterns (
    day_type text NOT NULL,
    is_open boolean DEFAULT true NOT NULL,
    open_min integer,
    close_min integer,
    overnight boolean DEFAULT false NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    effective_from date DEFAULT '2000-01-01'::date NOT NULL,
    CONSTRAINT business_hour_patterns_close_min_check CHECK (((close_min >= 1) AND (close_min <= 2880))),
    CONSTRAINT business_hour_patterns_day_type_check CHECK ((day_type = ANY (ARRAY['weekday'::text, 'fri'::text, 'sat'::text, 'sun'::text, 'holiday'::text, 'pre_holiday'::text]))),
    CONSTRAINT business_hour_patterns_open_min_check CHECK (((open_min >= 0) AND (open_min <= 1439)))
);


--
-- Name: TABLE business_hour_patterns; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.business_hour_patterns IS '営業カレンダーの営業時間の定義(区分×適用開始日)。その日以前で最も新しい effective_from の行を使う。2000-01-01 は最初の定義。overnight=true は翌日まで通し(お泊まり可)で close_min は使わない。';


--
-- Name: business_months; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.business_months (
    ym date NOT NULL,
    generated_at timestamp with time zone DEFAULT now() NOT NULL,
    generated_by uuid,
    notified_at timestamp with time zone,
    footnote text,
    CONSTRAINT business_months_footnote_check CHECK ((char_length(footnote) <= 200)),
    CONSTRAINT business_months_ym_check CHECK ((EXTRACT(day FROM ym) = (1)::numeric))
);


--
-- Name: TABLE business_months; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.business_months IS '営業カレンダーの月ごとの作成記録。自動作成は generated_by = null。notified_at は作成通知の重複送信防止。';


--
-- Name: COLUMN business_months.footnote; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.business_months.footnote IS '営業カレンダー下部の注釈。公開。長文は表示側で折り返す。';


--
-- Name: calendar_event_types; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.calendar_event_types (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    color text DEFAULT 'gold'::text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    is_default boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT calendar_event_types_color_check CHECK ((color = ANY (ARRAY['gold'::text, 'blue'::text, 'purple'::text, 'pink'::text, 'orange'::text, 'gray'::text]))),
    CONSTRAINT calendar_event_types_name_check CHECK ((length(TRIM(BOTH FROM name)) > 0))
);


--
-- Name: TABLE calendar_event_types; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.calendar_event_types IS '営業カレンダーのイベントの種類と色。is_default の種類は削除不可(種類未設定のイベントの表示に使う)。';


--
-- Name: calendar_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.calendar_events (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    start_date date NOT NULL,
    end_date date NOT NULL,
    title text NOT NULL,
    type_id uuid,
    is_public boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT calendar_events_check CHECK ((end_date >= start_date)),
    CONSTRAINT calendar_events_title_check CHECK ((length(TRIM(BOTH FROM title)) > 0))
);


--
-- Name: TABLE calendar_events; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.calendar_events IS '営業カレンダーのイベント・お知らせ(単日/複数日)。is_public=false は管理画面だけに表示。';


--
-- Name: calendar_feeds; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.calendar_feeds (
    employee_id uuid NOT NULL,
    token text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE calendar_feeds; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.calendar_feeds IS 'シフトのカレンダー購読URL用トークン(従業員ごと1つ)。直接の参照・更新は不可で、関数 my_calendar_token()/calendar_feed() 経由でのみ扱う。';


--
-- Name: clock_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.clock_events (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    employee_id uuid NOT NULL,
    type text NOT NULL,
    event_at timestamp with time zone NOT NULL,
    work_entry_id uuid,
    latitude double precision,
    longitude double precision,
    accuracy double precision,
    distance_m double precision,
    out_of_range boolean,
    location_denied boolean DEFAULT false NOT NULL,
    user_agent text,
    CONSTRAINT clock_events_type_check CHECK ((type = ANY (ARRAY['in'::text, 'out'::text])))
);


--
-- Name: device_enforce_test; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.device_enforce_test (
    auth_user_id uuid,
    note text DEFAULT ''::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    grace_minutes integer,
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    employee_id uuid,
    CONSTRAINT device_enforce_test_grace_minutes_check CHECK ((grace_minutes >= 0)),
    CONSTRAINT device_enforce_test_target_check CHECK (((auth_user_id IS NOT NULL) OR (employee_id IS NOT NULL)))
);


--
-- Name: TABLE device_enforce_test; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.device_enforce_test IS '端末承認制の試験運用。ここに入れたアカウント(auth_user_id か employee_id で指定)だけ、app_settings.device_enforcement が log でも実際にブロックする。SQL で追加・削除する。';


--
-- Name: COLUMN device_enforce_test.grace_minutes; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.device_enforce_test.grace_minutes IS '登録直後の自動承認の時間(分)。null は通常の24時間。試験のために短くする。';


--
-- Name: device_handoffs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.device_handoffs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    auth_user_id uuid NOT NULL,
    token_hash text NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    used_at timestamp with time zone,
    used_device_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE device_handoffs; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.device_handoffs IS '端末承認制の引き継ぎ札。承認済みの端末で「ホーム画面に追加」の案内を開いたときに発行し、manifest の start_url に付ける。24時間・1回限り。token_hash は札の SHA-256。直接の参照・更新は不可。';


--
-- Name: device_pair_codes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.device_pair_codes (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    auth_user_id uuid NOT NULL,
    code_hash text NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    failed_attempts integer DEFAULT 0 NOT NULL,
    used_at timestamp with time zone,
    used_device_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE device_pair_codes; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.device_pair_codes IS '端末承認制の確認コード(承認済みの端末で発行し、承認待ちの端末で入力)。code_hash は sha256(auth_user_id:コード)。10分・1回限り・5回まちがえたら無効。直接の参照・更新は不可。';


--
-- Name: device_sessions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.device_sessions (
    session_id uuid NOT NULL,
    auth_user_id uuid NOT NULL,
    device_id uuid,
    approved boolean NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE device_sessions; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.device_sessions IS 'ログイン(JWT の session_id)ごとの承認状態。device_id が null で approved=true は導入時点のログイン。直接の参照・更新は不可。';


--
-- Name: employee_profiles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.employee_profiles (
    employee_id uuid NOT NULL,
    postal_code text DEFAULT ''::text NOT NULL,
    address text DEFAULT ''::text NOT NULL,
    phone text DEFAULT ''::text NOT NULL,
    birth_date date,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT employee_profiles_address_check CHECK ((length(address) <= 200)),
    CONSTRAINT employee_profiles_phone_check CHECK ((length(phone) <= 20)),
    CONSTRAINT employee_profiles_postal_code_check CHECK ((length(postal_code) <= 10))
);


--
-- Name: TABLE employee_profiles; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.employee_profiles IS '源泉徴収票に載せる本人の住所・電話・生年月日。本人とオーナーだけが読める。システム管理者には employee_profiles_for_admin() が伏せ字にして返す。';


--
-- Name: employees; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.employees (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    employee_no text NOT NULL,
    name text NOT NULL,
    email text NOT NULL,
    auth_user_id uuid,
    is_admin boolean DEFAULT false NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    invited_at timestamp with time zone,
    furigana text,
    nickname text,
    color text,
    is_leader boolean DEFAULT false NOT NULL,
    is_owner boolean DEFAULT false NOT NULL,
    CONSTRAINT employees_leader_not_admin CHECK ((NOT (is_admin AND is_leader))),
    CONSTRAINT employees_owner_is_admin CHECK (((NOT is_owner) OR is_admin)),
    CONSTRAINT employees_status_check CHECK ((status = ANY (ARRAY['active'::text, 'retired'::text, 'dummy'::text])))
);


--
-- Name: COLUMN employees.invited_at; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.employees.invited_at IS '最後に初回登録の招待メールを送信した日時(再招待で更新)';


--
-- Name: COLUMN employees.furigana; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.employees.furigana IS 'ふりがな(カタカナ推奨、任意)';


--
-- Name: COLUMN employees.nickname; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.employees.nickname IS 'ニックネーム(任意)';


--
-- Name: COLUMN employees.color; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.employees.color IS 'シフト表でニックネーム背景に使う識別色(HEX。パレット10色から選択・任意・重複可)';


--
-- Name: COLUMN employees.is_leader; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.employees.is_leader IS 'リーダ権限(従業員のみ)。他の従業員のシフトを確定月でも変更でき、シフトの調整中/確定を切り替えられる。';


--
-- Name: COLUMN employees.is_owner; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.employees.is_owner IS 'オーナー(管理者のうち、従業員の個人情報を見て編集できる人)。画面からは変更できない。';


--
-- Name: expense_categories; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.expense_categories (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    account_title text,
    sort_order integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    field_use boolean DEFAULT false NOT NULL,
    note text,
    created_by uuid DEFAULT auth.uid(),
    updated_by uuid DEFAULT auth.uid(),
    CONSTRAINT expense_categories_name_check CHECK ((length(TRIM(BOTH FROM name)) > 0)),
    CONSTRAINT expense_categories_note_check CHECK (((note IS NULL) OR (length(note) <= 60)))
);


--
-- Name: TABLE expense_categories; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.expense_categories IS '経費の費目(画面上の名前は「費目」。旧称「区分」)。account_title は税理士向けの勘定科目(未設定でも可)。使わなくなったら is_active=false。';


--
-- Name: COLUMN expense_categories.field_use; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_categories.field_use IS '現場向け(従業員が日常の入力で使う費目)。true の費目を入力画面で最初に出す。選べる費目の制限ではない。';


--
-- Name: COLUMN expense_categories.note; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_categories.note IS '備考(主に用例)。経費入力の費目の一覧に「費目(備考)」で出す。60文字まで。';


--
-- Name: COLUMN expense_categories.created_by; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_categories.created_by IS '作成したアカウント(auth.users.id)。2026-11-27 より前の行は空';


--
-- Name: COLUMN expense_categories.updated_by; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_categories.updated_by IS '最後に更新したアカウント(auth.users.id)。2026-11-27 より前の行は空';


--
-- Name: expense_entries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.expense_entries (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    purchased_on date NOT NULL,
    vendor text NOT NULL,
    description text NOT NULL,
    category_id uuid NOT NULL,
    amount integer,
    tax_rate smallint DEFAULT 10 NOT NULL,
    invoice_no text,
    payment_method_id uuid NOT NULL,
    staff_id uuid NOT NULL,
    advanced_by uuid,
    reimbursed_at timestamp with time zone,
    due_on date,
    paid_on date,
    status text DEFAULT 'submitted'::text NOT NULL,
    returned_reason text,
    no_receipt_reason text,
    note text,
    created_by uuid DEFAULT auth.uid(),
    updated_by uuid DEFAULT auth.uid(),
    approved_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    approved_at timestamp with time zone,
    deleted_at timestamp with time zone,
    price_mode text DEFAULT 'included'::text NOT NULL,
    tax_standard integer,
    tax_reduced integer,
    payroll_period_id uuid,
    slip_no integer NOT NULL,
    CONSTRAINT expense_entries_amount_before_approve CHECK (((amount IS NOT NULL) OR ((status <> 'approved'::text) AND (reimbursed_at IS NULL) AND (paid_on IS NULL)))),
    CONSTRAINT expense_entries_amount_check CHECK ((amount > 0)),
    CONSTRAINT expense_entries_description_check CHECK ((length(TRIM(BOTH FROM description)) > 0)),
    CONSTRAINT expense_entries_invoice_no_check CHECK ((invoice_no ~ '^T[0-9]{13}$'::text)),
    CONSTRAINT expense_entries_price_mode_check CHECK ((price_mode = ANY (ARRAY['included'::text, 'excluded'::text]))),
    CONSTRAINT expense_entries_returned_reason CHECK (((status <> 'returned'::text) OR (COALESCE(length(TRIM(BOTH FROM returned_reason)), 0) > 0))),
    CONSTRAINT expense_entries_status_check CHECK ((status = ANY (ARRAY['submitted'::text, 'approved'::text, 'returned'::text]))),
    CONSTRAINT expense_entries_tax_rate_check CHECK (((tax_rate >= 1) AND (tax_rate <= 99))),
    CONSTRAINT expense_entries_vendor_check CHECK ((length(TRIM(BOTH FROM vendor)) > 0))
);


--
-- Name: TABLE expense_entries; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.expense_entries IS '経費(店の備品・消耗品)。物理削除しない(取消は deleted_at)。確認済み(approved)以降は管理者だけが変更できる。変更はすべて expense_history に記録される。';


--
-- Name: COLUMN expense_entries.category_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_entries.category_id IS '主な費目(明細のうち税込額の一番大きいもの)。費目別の集計は expense_lines で行う。';


--
-- Name: COLUMN expense_entries.amount; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_entries.amount IS 'レシート合計(税込)。null = 金額未入力(定常経費の自動登録で金額が毎月変わるもの)。未入力の間は明細なし・確認済みにできない。';


--
-- Name: COLUMN expense_entries.tax_rate; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_entries.tax_rate IS '主な税率(明細のうち税込額の一番大きいもの)。税率別の集計は expense_lines で行う。';


--
-- Name: COLUMN expense_entries.staff_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_entries.staff_id IS '担当者(購入・入力した従業員)。共有アカウントで入力するときは従業員から選ぶ。';


--
-- Name: COLUMN expense_entries.advanced_by; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_entries.advanced_by IS '立替者。支払方法が立替(advance)のとき必須。';


--
-- Name: COLUMN expense_entries.no_receipt_reason; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_entries.no_receipt_reason IS 'レシート・領収書が無い場合の理由。';


--
-- Name: COLUMN expense_entries.price_mode; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_entries.price_mode IS '明細の金額の書き方。included = 税込(内税)、excluded = 税抜(外税)。';


--
-- Name: COLUMN expense_entries.tax_standard; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_entries.tax_standard IS '外税のときの通常税率分の消費税額(レシート記載の値)。明細(tax_kind = standard)の tax_amount の合計と一致する。内税のときは null。旧名 tax_10。';


--
-- Name: COLUMN expense_entries.tax_reduced; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_entries.tax_reduced IS '外税のときの軽減税率分の消費税額(レシート記載の値)。明細(tax_kind = reduced)の tax_amount の合計と一致する。内税のときは null。旧名 tax_8。';


--
-- Name: COLUMN expense_entries.payroll_period_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_entries.payroll_period_id IS '給与で精算する月度(給与管理の pay_periods)。給与の締めで入り、締め解除で外れる。null = 給与精算に乗っていない。expense_payroll_* 関数だけが変更できる。';


--
-- Name: COLUMN expense_entries.slip_no; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_entries.slip_no IS '伝票番号(登録順の連番)。トリガーが振り、変更できない。';


--
-- Name: expense_history; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.expense_history (
    id bigint NOT NULL,
    expense_id uuid NOT NULL,
    action text NOT NULL,
    changed_by uuid,
    changed_at timestamp with time zone DEFAULT now() NOT NULL,
    old_row jsonb,
    new_row jsonb NOT NULL,
    source text,
    CONSTRAINT expense_history_action_check CHECK ((action = ANY (ARRAY['insert'::text, 'update'::text, 'approve'::text, 'return'::text, 'cancel'::text, 'restore'::text])))
);


--
-- Name: TABLE expense_history; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.expense_history IS '経費の登録・訂正・取消の履歴(トリガーで自動記録)。管理者だけが読める。書き込みはトリガー経由のみ。';


--
-- Name: COLUMN expense_history.source; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_history.source IS '実行環境(アプリ / ブラウザ / Supabase)。不明は null';


--
-- Name: expense_history_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.expense_history ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.expense_history_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: expense_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.expense_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    expense_id uuid NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    category_id uuid NOT NULL,
    tax_rate smallint NOT NULL,
    item_name text,
    amount integer NOT NULL,
    amount_incl integer NOT NULL,
    tax_amount integer NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    tax_kind text NOT NULL,
    CONSTRAINT expense_lines_amount_check CHECK ((amount <> 0)),
    CONSTRAINT expense_lines_item_name_check CHECK (((item_name IS NULL) OR (length(item_name) <= 100))),
    CONSTRAINT expense_lines_tax_kind_check CHECK ((tax_kind = ANY (ARRAY['standard'::text, 'reduced'::text]))),
    CONSTRAINT expense_lines_tax_rate_check CHECK (((tax_rate >= 1) AND (tax_rate <= 99)))
);


--
-- Name: TABLE expense_lines; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.expense_lines IS '経費の明細(費目・税率・金額)。1件の経費(レシート1枚)に1行以上。税込額の合計は expense_entries.amount と一致する。追加・変更・削除は経費の保存(expense_save)で行い、内容は expense_history に経費と一緒に記録される。';


--
-- Name: COLUMN expense_lines.tax_kind; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_lines.tax_kind IS '税率の区分。standard = 通常税率、reduced = 軽減税率。tax_rate(%)は発生日の expense_tax_rates の値(保存時に確かめる)。';


--
-- Name: expense_payment_methods; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.expense_payment_methods (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    kind text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT expense_payment_methods_kind_check CHECK ((kind = ANY (ARRAY['cash'::text, 'card'::text, 'qr'::text, 'invoice'::text, 'advance'::text]))),
    CONSTRAINT expense_payment_methods_name_check CHECK ((length(TRIM(BOTH FROM name)) > 0))
);


--
-- Name: TABLE expense_payment_methods; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.expense_payment_methods IS '経費の支払方法。kind で入力項目と後処理が変わる(invoice=支払済み登録、advance=立替者と精算済み登録)。使わなくなったら is_active=false。';


--
-- Name: expense_receipts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.expense_receipts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    expense_id uuid NOT NULL,
    storage_path text NOT NULL,
    mime_type text NOT NULL,
    bytes integer NOT NULL,
    width integer,
    height integer,
    uploaded_by uuid DEFAULT auth.uid(),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    deleted_by uuid,
    purged_at timestamp with time zone,
    CONSTRAINT expense_receipts_bytes_check CHECK ((bytes > 0)),
    CONSTRAINT expense_receipts_mime_type_check CHECK ((mime_type = ANY (ARRAY['image/jpeg'::text, 'image/png'::text, 'application/pdf'::text])))
);


--
-- Name: TABLE expense_receipts; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.expense_receipts IS 'レシート・領収書・請求書のファイル(Storage: expense-receipts/{expense_id}/{id}.jpg)。物理削除しない(取り消しは deleted_at)。';


--
-- Name: COLUMN expense_receipts.purged_at; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.expense_receipts.purged_at IS '保存期間を過ぎて Supabase Storage から画像を削除した日時(毎日のバックアップが記録する)。画像は Google ドライブのバックアップに残る。';


--
-- Name: expense_recurring_runs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.expense_recurring_runs (
    recurring_id uuid NOT NULL,
    occur_on date NOT NULL,
    expense_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE expense_recurring_runs; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.expense_recurring_runs IS '定常経費の自動登録の記録(同じ発生日の二重登録を防ぐ)。書き込みは expense_recurring_generate() だけ。管理者だけが読める。';


--
-- Name: expense_slip_no_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.expense_slip_no_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: SEQUENCE expense_slip_no_seq; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON SEQUENCE public.expense_slip_no_seq IS '経費の伝票番号(expense_entries.slip_no)の連番。';


--
-- Name: expense_tax_rates; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.expense_tax_rates (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    effective_from date NOT NULL,
    standard_rate smallint NOT NULL,
    reduced_rate smallint NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT expense_tax_rates_reduced_lt_standard CHECK ((reduced_rate < standard_rate)),
    CONSTRAINT expense_tax_rates_reduced_rate_check CHECK (((reduced_rate >= 1) AND (reduced_rate <= 99))),
    CONSTRAINT expense_tax_rates_standard_rate_check CHECK (((standard_rate >= 1) AND (standard_rate <= 99)))
);


--
-- Name: TABLE expense_tax_rates; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.expense_tax_rates IS '消費税率(適用年月日・通常税率・軽減税率、%)。経費の発生日以前で一番新しい適用年月日の行を使う。書き込みは管理者のみ。';


--
-- Name: jp_holiday_sync; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.jp_holiday_sync (
    id integer DEFAULT 1 NOT NULL,
    request_id bigint,
    requested_at timestamp with time zone,
    synced_at timestamp with time zone,
    holiday_count integer,
    last_error text,
    CONSTRAINT jp_holiday_sync_id_check CHECK ((id = 1))
);


--
-- Name: TABLE jp_holiday_sync; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.jp_holiday_sync IS '祝日同期の状態(1行)。request_id は pg_net の要求ID。';


--
-- Name: jp_holidays; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.jp_holidays (
    date date NOT NULL,
    name text NOT NULL,
    synced_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE jp_holidays; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.jp_holidays IS '日本の祝日(holidays-jp から pg_cron で毎日同期)。書き込みは関数 apply_jp_holidays_sync() 経由のみ。';


--
-- Name: lunch_allowance_rates; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lunch_allowance_rates (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    employee_id uuid NOT NULL,
    lunch_allowance integer NOT NULL,
    effective_from date NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT lunch_allowance_rates_lunch_allowance_check CHECK ((lunch_allowance >= 0))
);


--
-- Name: notifications; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.notifications (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    sender_id uuid NOT NULL,
    recipient_id uuid,
    type text NOT NULL,
    subject text NOT NULL,
    body text NOT NULL,
    emailed boolean DEFAULT false NOT NULL,
    sent_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT notifications_type_check CHECK ((type = ANY (ARRAY['individual'::text, 'broadcast'::text, 'reminder'::text])))
);


--
-- Name: ops_activity_logs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ops_activity_logs (
    id bigint NOT NULL,
    user_id uuid,
    action text NOT NULL,
    detail text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    source text,
    CONSTRAINT ops_activity_logs_action_check CHECK ((action = ANY (ARRAY['ログイン'::text, 'メール送信'::text, '動画の視聴'::text, 'マスター登録'::text, 'マスター訂正'::text, 'マスター状態変更'::text, 'マスター取消'::text]))),
    CONSTRAINT ops_activity_logs_detail_check CHECK (((detail IS NULL) OR (length(detail) <= 1000)))
);


--
-- Name: TABLE ops_activity_logs; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.ops_activity_logs IS '経費管理(業務管理)の操作ログ。ログイン・税理士へのメール送信・アプリの解説の動画の視聴・マスター(費目・定常経費・消費税率)の登録/訂正/状態変更/取消。user_id = auth のユーザー ID。経費の変更は expense_history。管理者だけが読める。書き込みは ops_log_activity / ops_guide_view_start / expense_*_log_master(トリガー)だけ。';


--
-- Name: COLUMN ops_activity_logs.source; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ops_activity_logs.source IS '実行環境(アプリ / ブラウザ / Supabase)。不明は null';


--
-- Name: ops_activity_logs_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.ops_activity_logs ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.ops_activity_logs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: ops_guide_views; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ops_guide_views (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    guide_id uuid NOT NULL,
    user_id uuid NOT NULL,
    opened_at timestamp with time zone DEFAULT now() NOT NULL,
    watched_sec numeric(8,1) DEFAULT 0 NOT NULL,
    duration_sec numeric(8,1),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ops_guide_views_duration_sec_check CHECK (((duration_sec IS NULL) OR (duration_sec > (0)::numeric))),
    CONSTRAINT ops_guide_views_watched_sec_check CHECK ((watched_sec >= (0)::numeric))
);


--
-- Name: TABLE ops_guide_views; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.ops_guide_views IS 'アプリの解説の動画の視聴履歴。再生画面を開くたびに1行。user_id = auth のユーザー ID(従業員・店舗共有アカウント)。watched_sec = 実際に再生した秒数(動画の長さが上限)。管理者だけが読める。書き込みは ops_guide_view_start / ops_guide_view_progress だけ。';


--
-- Name: ops_guides; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ops_guides (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    title text NOT NULL,
    url text,
    video_path text,
    video_size bigint,
    video_created_at timestamp with time zone,
    video_file_name text,
    summary text DEFAULT ''::text NOT NULL,
    for_admin boolean DEFAULT true NOT NULL,
    for_staff boolean DEFAULT false NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid DEFAULT auth.uid(),
    CONSTRAINT ops_guides_link_check CHECK (((url IS NOT NULL) OR (video_path IS NOT NULL))),
    CONSTRAINT ops_guides_summary_check CHECK ((length(summary) <= 400)),
    CONSTRAINT ops_guides_target_check CHECK ((for_admin OR for_staff)),
    CONSTRAINT ops_guides_title_check CHECK (((length(TRIM(BOTH FROM title)) >= 1) AND (length(TRIM(BOTH FROM title)) <= 60))),
    CONSTRAINT ops_guides_url_check CHECK (((url IS NULL) OR ((url ~ '^https?://'::text) AND (length(url) <= 1000)))),
    CONSTRAINT ops_guides_video_file_name_check CHECK (((video_file_name IS NULL) OR (length(video_file_name) <= 255))),
    CONSTRAINT ops_guides_video_size_check CHECK (((video_size IS NULL) OR (video_size >= 0)))
);


--
-- Name: TABLE ops_guides; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.ops_guides IS 'アプリの解説(操作説明の動画・資料へのリンク)。for_admin / for_staff が公開対象。スタッフは for_staff の行だけ読める。書き込みは管理者のみ。';


--
-- Name: COLUMN ops_guides.video_path; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ops_guides.video_path IS 'Storage バケット ops-guides 内のパス(ランダムID.mp4)。url とどちらか一方';


--
-- Name: COLUMN ops_guides.video_file_name; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ops_guides.video_file_name IS 'アップロードした動画の元のファイル名(一覧で表示)';


--
-- Name: COLUMN ops_guides.updated_by; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ops_guides.updated_by IS '最後に保存した人(auth のユーザー ID)';


--
-- Name: ops_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ops_settings (
    key text NOT NULL,
    value jsonb NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid DEFAULT auth.uid(),
    CONSTRAINT ops_settings_employees_view_all CHECK (((key <> 'employees_view_all'::text) OR (jsonb_typeof(value) = 'boolean'::text))),
    CONSTRAINT ops_settings_key_check CHECK ((key ~ '^[a-z_]+$'::text)),
    CONSTRAINT ops_settings_receipt_retention_years CHECK (((key <> 'receipt_retention_years'::text) OR ((jsonb_typeof(value) = 'number'::text) AND ((value #>> '{}'::text[]) ~ '^[0-9]+$'::text) AND ((((value #>> '{}'::text[]))::integer >= 1) AND (((value #>> '{}'::text[]))::integer <= 10)))))
);


--
-- Name: TABLE ops_settings; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.ops_settings IS '経費管理・売上管理で使う共通設定(キーと値)。receipt_retention_years = レシート画像の保存期間(年)。employees_view_all = 従業員が他の従業員の入力した経費も見られるか。';


--
-- Name: ops_shared_accounts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ops_shared_accounts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    auth_user_id uuid NOT NULL,
    label text NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ops_shared_accounts_label_check CHECK ((length(TRIM(BOTH FROM label)) > 0))
);


--
-- Name: TABLE ops_shared_accounts; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.ops_shared_accounts IS '店舗共有アカウント(店の iPad 用)。employees には入れない。is_active=false で本アプリのデータを一切読めなくなる。';


--
-- Name: pay_periods; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pay_periods (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    period_label text NOT NULL,
    start_date date NOT NULL,
    end_date date NOT NULL,
    payment_date date NOT NULL,
    status text DEFAULT 'open'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT pay_periods_status_check CHECK ((status = ANY (ARRAY['open'::text, 'closed'::text, 'paid'::text])))
);


--
-- Name: payslips; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payslips (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    employee_id uuid NOT NULL,
    pay_period_id uuid NOT NULL,
    work_days integer NOT NULL,
    total_minutes integer NOT NULL,
    hourly_wage integer NOT NULL,
    base_pay integer NOT NULL,
    transport_total integer NOT NULL,
    lunch_total integer NOT NULL,
    gross_pay integer NOT NULL,
    income_tax integer NOT NULL,
    net_pay integer NOT NULL,
    tax_category text NOT NULL,
    finalized_at timestamp with time zone,
    emailed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    night_minutes integer DEFAULT 0 NOT NULL,
    night_pay integer DEFAULT 0 NOT NULL,
    overtime_minutes integer DEFAULT 0 NOT NULL,
    overtime_pay integer DEFAULT 0 NOT NULL,
    advance_deduction integer DEFAULT 0 NOT NULL,
    expense_reimbursement integer DEFAULT 0 NOT NULL,
    CONSTRAINT payslips_expense_reimbursement_check CHECK ((expense_reimbursement >= 0))
);


--
-- Name: COLUMN payslips.overtime_minutes; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.payslips.overtime_minutes IS '1日8時間を超えた残業分数の合計';


--
-- Name: COLUMN payslips.overtime_pay; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.payslips.overtime_pay IS '残業手当(単価の25%割増分)の合計';


--
-- Name: COLUMN payslips.expense_reimbursement; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.payslips.expense_reimbursement IS '立替精算(従業員が立て替えた経費の払い戻し。非課税・給与ではない)。総支給額・差引支給額には含めない。お振込額 = net_pay + この値。';


--
-- Name: punch_alerts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.punch_alerts (
    employee_id uuid NOT NULL,
    work_date date NOT NULL,
    kind text NOT NULL,
    notified_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT punch_alerts_kind_check CHECK ((kind = ANY (ARRAY['in'::text, 'out'::text])))
);


--
-- Name: TABLE punch_alerts; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.punch_alerts IS '未打刻通知の送信済み記録。(従業員, 業務日, 種別)で重複送信を防ぐ。';


--
-- Name: push_subscriptions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.push_subscriptions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    employee_id uuid NOT NULL,
    endpoint text NOT NULL,
    p256dh text NOT NULL,
    auth text NOT NULL,
    user_agent text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE push_subscriptions; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.push_subscriptions IS 'Web Push の購読情報(端末ごと)。通知を許可した端末だけがここに登録される。';


--
-- Name: shift_assignments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.shift_assignments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    employee_id uuid NOT NULL,
    work_date date NOT NULL,
    slot text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    custom_start text,
    custom_end text,
    CONSTRAINT shift_assignments_slot_check CHECK ((slot = ANY (ARRAY['A'::text, 'B'::text, 'C'::text])))
);


--
-- Name: COLUMN shift_assignments.custom_start; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.shift_assignments.custom_start IS '変則出勤予定(HH:MMまたは"24:00"等)。入力時は枠の既定開始時刻を上書き。空なら枠の既定を使用';


--
-- Name: COLUMN shift_assignments.custom_end; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.shift_assignments.custom_end IS '変則退勤予定(HH:MMまたは"24:00"等)。入力時は枠の既定終了時刻を上書き。空なら枠の既定を使用';


--
-- Name: shift_change_notices; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.shift_change_notices (
    id bigint NOT NULL,
    employee_id uuid NOT NULL,
    work_date date NOT NULL,
    before_text text NOT NULL,
    after_text text NOT NULL,
    actor_name text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    notified_at timestamp with time zone
);


--
-- Name: TABLE shift_change_notices; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.shift_change_notices IS 'シフト変更通知のキュー(トリガーで追加)。最後の変更から2分後に本人ごと1通にまとめて送り notified_at を入れる。管理者だけが読める。';


--
-- Name: shift_change_notices_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.shift_change_notices ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.shift_change_notices_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: shift_locks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.shift_locks (
    employee_id uuid NOT NULL,
    work_date date NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: shift_modes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.shift_modes (
    period_key text NOT NULL,
    status text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT shift_modes_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'confirmed'::text])))
);


--
-- Name: shift_reminder_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.shift_reminder_settings (
    employee_id uuid NOT NULL,
    minutes_before integer,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    end_minutes_before integer,
    shift_change boolean,
    CONSTRAINT shift_reminder_settings_any CHECK (((minutes_before IS NOT NULL) OR (end_minutes_before IS NOT NULL) OR (shift_change IS NOT NULL))),
    CONSTRAINT shift_reminder_settings_end_minutes_before_check CHECK (((end_minutes_before >= '-720'::integer) AND (end_minutes_before <= 720))),
    CONSTRAINT shift_reminder_settings_minutes_before_check CHECK (((minutes_before >= 5) AND (minutes_before <= 720)))
);


--
-- Name: TABLE shift_reminder_settings; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.shift_reminder_settings IS 'シフト開始前/終了前後の通知の本人設定。行が無い = どちらも通知しない。';


--
-- Name: COLUMN shift_reminder_settings.minutes_before; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.shift_reminder_settings.minutes_before IS 'シフト開始の何分前に通知するか(5〜720)。null = 開始の通知はしない。';


--
-- Name: COLUMN shift_reminder_settings.end_minutes_before; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.shift_reminder_settings.end_minutes_before IS 'シフト終了の何分前に通知するか(-720〜720)。マイナスは終了の何分後。null = 終了の通知はしない。';


--
-- Name: COLUMN shift_reminder_settings.shift_change; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.shift_reminder_settings.shift_change IS '確定月のシフトを他人(リーダ・管理者)に変更されたときに通知するか。null(または行が無い) = する。';


--
-- Name: shift_reminders; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.shift_reminders (
    employee_id uuid NOT NULL,
    work_date date NOT NULL,
    target_at timestamp without time zone NOT NULL,
    notified_at timestamp with time zone DEFAULT now() NOT NULL,
    kind text NOT NULL,
    CONSTRAINT shift_reminders_kind_check CHECK ((kind = ANY (ARRAY['start'::text, 'end'::text])))
);


--
-- Name: TABLE shift_reminders; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.shift_reminders IS 'シフト通知の送信済み記録。(従業員, 業務日, 種類, 基準日時)で重複送信を防ぐ。';


--
-- Name: COLUMN shift_reminders.target_at; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.shift_reminders.target_at IS '基準にしたシフトの開始/終了日時(日本時間)。';


--
-- Name: tax_reports; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.tax_reports (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    pay_period_id uuid NOT NULL,
    emailed_to text,
    emailed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: tax_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.tax_settings (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    employee_id uuid NOT NULL,
    tax_category text DEFAULT 'otsu'::text NOT NULL,
    dependents integer DEFAULT 0 NOT NULL,
    effective_from date NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT tax_settings_dependents_check CHECK ((dependents >= 0)),
    CONSTRAINT tax_settings_tax_category_check CHECK ((tax_category = ANY (ARRAY['kou'::text, 'otsu'::text])))
);


--
-- Name: trusted_devices; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.trusted_devices (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    auth_user_id uuid NOT NULL,
    token_hash text NOT NULL,
    app text NOT NULL,
    label text DEFAULT ''::text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    approved_how text,
    approved_at timestamp with time zone,
    approved_by uuid,
    revoked_at timestamp with time zone,
    revoked_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    last_seen_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT trusted_devices_app_check CHECK ((app = ANY (ARRAY['payroll'::text, 'business'::text, 'visit'::text]))),
    CONSTRAINT trusted_devices_approved_how_check CHECK ((approved_how = ANY (ARRAY['existing'::text, 'admin'::text, 'invite'::text, 'code'::text, 'handoff'::text]))),
    CONSTRAINT trusted_devices_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'approved'::text, 'revoked'::text])))
);


--
-- Name: TABLE trusted_devices; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.trusted_devices IS '端末承認制の端末(ブラウザ×アプリ×ユーザー)。token_hash は httpOnly Cookie の合言葉の SHA-256。status=pending は管理者の承認待ち。approved_how=existing は導入時点で使っていた端末。直接の参照・更新は不可で、関数経由でのみ扱う。';


--
-- Name: visit_activity_logs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_activity_logs (
    id bigint NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    user_id uuid DEFAULT auth.uid(),
    category text NOT NULL,
    entry_id bigint,
    feedback_id bigint,
    key_no integer,
    detail text,
    source text,
    detail_masked text,
    CONSTRAINT visit_activity_logs_category_check CHECK ((category = ANY (ARRAY['入店'::text, '退店'::text, '入店の取り消し'::text, '退店の取り消し'::text, 'まとめて退店'::text, '時刻の訂正'::text, '客層の訂正'::text, '要望の登録'::text, 'クレームの登録'::text, '対応の記録'::text, '設定の変更'::text, '分類の変更'::text, '合言葉の設定'::text, '通知'::text, 'テスト通知'::text, 'アプリの解説'::text, '範囲外の操作'::text]))),
    CONSTRAINT visit_activity_logs_detail_check CHECK (((detail IS NULL) OR (length(detail) <= 1000))),
    CONSTRAINT visit_activity_logs_detail_masked_check CHECK (((detail_masked IS NULL) OR (length(detail_masked) <= 1000)))
);


--
-- Name: TABLE visit_activity_logs; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_activity_logs IS '入店管理の操作ログ(トリガーで記録)。受付・退店・取り消し・時刻の訂正・要望/クレーム(本文は載せない)・設定・分類・合言葉。user_id = auth のユーザー ID。読むのは管理者だけで、関数 visit_activity_log から(伏せ字の管理者には店の様子が分かる記録を返さない)。ログインは ops_activity_logs。';


--
-- Name: COLUMN visit_activity_logs.detail_masked; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.visit_activity_logs.detail_masked IS '伏せ字の管理者に見せる内容(通知の伏せ字版の文面)。null なら伏せ字の管理者には内容を返さない。';


--
-- Name: visit_activity_logs_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.visit_activity_logs ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.visit_activity_logs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: visit_age_groups; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_age_groups (
    id integer NOT NULL,
    label text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    color text,
    CONSTRAINT visit_age_groups_color_check CHECK ((color ~ '^#[0-9a-f]{6}$'::text)),
    CONSTRAINT visit_age_groups_label_check CHECK (((length(TRIM(BOTH FROM label)) >= 1) AND (length(TRIM(BOTH FROM label)) <= 20)))
);


--
-- Name: TABLE visit_age_groups; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_age_groups IS '入店の年齢層の区分(設定画面で変更)。';


--
-- Name: COLUMN visit_age_groups.color; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.visit_age_groups.color IS 'グラフの色(#rrggbb の小文字)。null は自動の色。';


--
-- Name: visit_age_groups_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.visit_age_groups ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.visit_age_groups_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: visit_crypto_keys; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_crypto_keys (
    id integer NOT NULL,
    public_jwk jsonb NOT NULL,
    private_enc jsonb NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid()
);


--
-- Name: TABLE visit_crypto_keys; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_crypto_keys IS '要望・クレームの暗号化の鍵。秘密鍵は合言葉で暗号化してあり、DB だけでは復号できない。';


--
-- Name: visit_crypto_keys_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.visit_crypto_keys ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.visit_crypto_keys_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: visit_entries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_entries (
    id bigint NOT NULL,
    key_no integer NOT NULL,
    business_date date NOT NULL,
    age_group_id integer NOT NULL,
    trait_ids integer[] DEFAULT '{}'::integer[] NOT NULL,
    entered_at timestamp with time zone DEFAULT now() NOT NULL,
    exited_at timestamp with time zone,
    exit_method text,
    canceled_at timestamp with time zone,
    entered_by uuid DEFAULT auth.uid(),
    exited_by uuid,
    canceled_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    trait2_id integer,
    CONSTRAINT visit_entries_exit_after_enter CHECK (((exited_at IS NULL) OR (exited_at >= entered_at))),
    CONSTRAINT visit_entries_exit_method CHECK (((exited_at IS NULL) = (exit_method IS NULL))),
    CONSTRAINT visit_entries_exit_method_check CHECK ((exit_method = ANY (ARRAY['normal'::text, 'bulk'::text, 'edit'::text]))),
    CONSTRAINT visit_entries_key_no_check CHECK (((key_no >= 1) AND (key_no <= 9999)))
);


--
-- Name: TABLE visit_entries; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_entries IS '入店・退店の記録。1行 = 受付番号(ロッカーキー)1つ = 1人。';


--
-- Name: COLUMN visit_entries.trait2_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.visit_entries.trait2_id IS '特徴の分類2(択一)。分類が無いとき・追加より前の記録は null。';


--
-- Name: visit_entries_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.visit_entries ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.visit_entries_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: visit_feedback; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_feedback (
    id bigint NOT NULL,
    kind text NOT NULL,
    category_id integer NOT NULL,
    key_no integer,
    business_date date NOT NULL,
    body_cipher text NOT NULL,
    status text DEFAULT 'open'::text NOT NULL,
    handling_cipher text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid DEFAULT auth.uid(),
    CONSTRAINT visit_feedback_body_cipher_check CHECK (((length(body_cipher) >= 10) AND (length(body_cipher) <= 20000))),
    CONSTRAINT visit_feedback_handling_cipher_check CHECK (((handling_cipher IS NULL) OR ((length(handling_cipher) >= 10) AND (length(handling_cipher) <= 20000)))),
    CONSTRAINT visit_feedback_key_no_check CHECK (((key_no >= 1) AND (key_no <= 9999))),
    CONSTRAINT visit_feedback_kind_check CHECK ((kind = ANY (ARRAY['request'::text, 'complaint'::text]))),
    CONSTRAINT visit_feedback_status_check CHECK ((status = ANY (ARRAY['open'::text, 'in_progress'::text, 'done'::text])))
);


--
-- Name: TABLE visit_feedback; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_feedback IS 'お客様の要望・クレーム。本文・対応内容は端末で暗号化した文字列(DB では読めない)。';


--
-- Name: visit_feedback_categories; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_feedback_categories (
    id integer NOT NULL,
    label text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT visit_feedback_categories_label_check CHECK (((length(TRIM(BOTH FROM label)) >= 1) AND (length(TRIM(BOTH FROM label)) <= 20)))
);


--
-- Name: TABLE visit_feedback_categories; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_feedback_categories IS '要望・クレームの分類(設定画面で変更)。';


--
-- Name: visit_feedback_categories_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.visit_feedback_categories ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.visit_feedback_categories_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: visit_feedback_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.visit_feedback ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.visit_feedback_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: visit_guide_views; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_guide_views (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    guide_id uuid NOT NULL,
    user_id uuid NOT NULL,
    opened_at timestamp with time zone DEFAULT now() NOT NULL,
    watched_sec numeric(8,1) DEFAULT 0 NOT NULL,
    duration_sec numeric(8,1),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT visit_guide_views_duration_sec_check CHECK (((duration_sec IS NULL) OR (duration_sec > (0)::numeric))),
    CONSTRAINT visit_guide_views_watched_sec_check CHECK ((watched_sec >= (0)::numeric))
);


--
-- Name: TABLE visit_guide_views; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_guide_views IS 'アプリの解説の動画の視聴履歴。再生画面を開くたびに1行。watched_sec = 実際に再生した秒数(動画の長さが上限)。管理者だけが読める。書き込みは visit_guide_view_start / visit_guide_view_progress だけ。';


--
-- Name: visit_guides; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_guides (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    title text NOT NULL,
    url text,
    video_path text,
    video_size bigint,
    video_created_at timestamp with time zone,
    video_file_name text,
    summary text DEFAULT ''::text NOT NULL,
    for_admin boolean DEFAULT true NOT NULL,
    for_staff boolean DEFAULT false NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid DEFAULT auth.uid(),
    CONSTRAINT visit_guides_link_check CHECK (((url IS NOT NULL) OR (video_path IS NOT NULL))),
    CONSTRAINT visit_guides_summary_check CHECK ((length(summary) <= 400)),
    CONSTRAINT visit_guides_target_check CHECK ((for_admin OR for_staff)),
    CONSTRAINT visit_guides_title_check CHECK (((length(TRIM(BOTH FROM title)) >= 1) AND (length(TRIM(BOTH FROM title)) <= 60))),
    CONSTRAINT visit_guides_url_check CHECK (((url IS NULL) OR ((url ~ '^https?://'::text) AND (length(url) <= 1000)))),
    CONSTRAINT visit_guides_video_file_name_check CHECK (((video_file_name IS NULL) OR (length(video_file_name) <= 255))),
    CONSTRAINT visit_guides_video_size_check CHECK (((video_size IS NULL) OR (video_size >= 0)))
);


--
-- Name: TABLE visit_guides; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_guides IS 'アプリの解説(操作説明の動画・資料へのリンク)。for_admin = 管理画面を開ける人、for_staff = 受付の人。書き込みは管理者のみ。';


--
-- Name: COLUMN visit_guides.video_path; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.visit_guides.video_path IS 'Storage バケット visit-guides 内のパス(ランダムID.mp4)。url とどちらか一方';


--
-- Name: COLUMN visit_guides.video_file_name; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.visit_guides.video_file_name IS 'アップロードした動画の元のファイル名(一覧で表示)';


--
-- Name: COLUMN visit_guides.updated_by; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.visit_guides.updated_by IS '最後に保存した人(auth のユーザー ID)';


--
-- Name: visit_notify_log; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_notify_log (
    kind text NOT NULL,
    slot text NOT NULL,
    sent_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT visit_notify_log_kind_check CHECK ((kind = ANY (ARRAY['report'::text, 'upper'::text, 'lower'::text, 'complaint'::text, 'request_summary'::text])))
);


--
-- Name: TABLE visit_notify_log; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_notify_log IS '入店管理の通知の送信済み記録(定時報告・要望のまとめの二重送信を防ぐ)。';


--
-- Name: visit_notify_state; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_notify_state (
    id smallint DEFAULT 1 NOT NULL,
    business_date date,
    upper_armed boolean DEFAULT true NOT NULL,
    lower_armed boolean DEFAULT false NOT NULL,
    CONSTRAINT visit_notify_state_id_check CHECK ((id = 1))
);


--
-- Name: visit_push_subscriptions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_push_subscriptions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    employee_id uuid NOT NULL,
    endpoint text NOT NULL,
    p256dh text NOT NULL,
    auth text NOT NULL,
    user_agent text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE visit_push_subscriptions; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_push_subscriptions IS '入店管理のアプリ(/visit)で通知を許可した端末。';


--
-- Name: visit_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_settings (
    id smallint DEFAULT 1 NOT NULL,
    day_start time without time zone DEFAULT '06:00:00'::time without time zone NOT NULL,
    long_stay_minutes integer DEFAULT 180 NOT NULL,
    report_enabled boolean DEFAULT true NOT NULL,
    report_start time without time zone DEFAULT '11:00:00'::time without time zone NOT NULL,
    report_end time without time zone DEFAULT '23:00:00'::time without time zone NOT NULL,
    report_interval_hours integer DEFAULT 2 NOT NULL,
    upper_enabled boolean DEFAULT true NOT NULL,
    upper_limit integer DEFAULT 20 NOT NULL,
    lower_enabled boolean DEFAULT true NOT NULL,
    lower_limit integer DEFAULT 5 NOT NULL,
    complaint_enabled boolean DEFAULT true NOT NULL,
    request_summary_enabled boolean DEFAULT true NOT NULL,
    request_summary_time time without time zone DEFAULT '23:30:00'::time without time zone NOT NULL,
    notify_owner boolean DEFAULT true NOT NULL,
    notify_sysadmin boolean DEFAULT true NOT NULL,
    mask_sysadmin boolean DEFAULT true NOT NULL,
    managers_can_view boolean DEFAULT true NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid DEFAULT auth.uid(),
    weather_station text DEFAULT '62078'::text NOT NULL,
    staff_can_view boolean DEFAULT true NOT NULL,
    trait2_title text DEFAULT '特徴の分類2'::text NOT NULL,
    geo_profile_enabled boolean DEFAULT false NOT NULL,
    geo_admin_exempt boolean DEFAULT false NOT NULL,
    geo_allow_unknown boolean DEFAULT false NOT NULL,
    CONSTRAINT visit_settings_id_check CHECK ((id = 1)),
    CONSTRAINT visit_settings_limits CHECK ((lower_limit < upper_limit)),
    CONSTRAINT visit_settings_long_stay_minutes_check CHECK (((long_stay_minutes >= 30) AND (long_stay_minutes <= 1440))),
    CONSTRAINT visit_settings_lower_limit_check CHECK (((lower_limit >= 0) AND (lower_limit <= 9999))),
    CONSTRAINT visit_settings_report_interval_hours_check CHECK (((report_interval_hours >= 1) AND (report_interval_hours <= 12))),
    CONSTRAINT visit_settings_trait2_title_check CHECK (((length(TRIM(BOTH FROM trait2_title)) >= 1) AND (length(TRIM(BOTH FROM trait2_title)) <= 20))),
    CONSTRAINT visit_settings_upper_limit_check CHECK (((upper_limit >= 1) AND (upper_limit <= 9999))),
    CONSTRAINT visit_settings_weather_station_check CHECK ((weather_station ~ '^[0-9]{5}$'::text))
);


--
-- Name: TABLE visit_settings; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_settings IS '入店管理の設定(1行だけ)。通知の時刻・人数、伏せ字、店長の閲覧など。';


--
-- Name: COLUMN visit_settings.weather_station; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.visit_settings.weather_station IS '天候の実績を取る気象庁アメダスの観測所番号(62078 = 大阪。浪速区から約3km)。';


--
-- Name: COLUMN visit_settings.staff_can_view; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.visit_settings.staff_can_view IS 'スタッフ(在籍中の従業員。共有アカウントは除く)に管理画面を見せるか。オーナーだけが変えられる。';


--
-- Name: COLUMN visit_settings.trait2_title; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.visit_settings.trait2_title IS '特徴の分類2の見出し(受付・集計に出る名前)。';


--
-- Name: COLUMN visit_settings.geo_profile_enabled; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.visit_settings.geo_profile_enabled IS '客層の訂正を現場(給与管理の打刻と同じ職場の位置・半径)だけにする。';


--
-- Name: COLUMN visit_settings.geo_admin_exempt; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.visit_settings.geo_admin_exempt IS '管理者(オーナー・システム管理者)は現場以外でも操作できる。';


--
-- Name: COLUMN visit_settings.geo_allow_unknown; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.visit_settings.geo_allow_unknown IS '位置情報が取れないときも操作を許可する(緊急用)。';


--
-- Name: visit_traits; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_traits (
    id integer NOT NULL,
    label text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    color text,
    CONSTRAINT visit_traits_color_check CHECK ((color ~ '^#[0-9a-f]{6}$'::text)),
    CONSTRAINT visit_traits_label_check CHECK (((length(TRIM(BOTH FROM label)) >= 1) AND (length(TRIM(BOTH FROM label)) <= 20)))
);


--
-- Name: TABLE visit_traits; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_traits IS '入店の特徴の分類(複数選択。設定画面で変更)。';


--
-- Name: COLUMN visit_traits.color; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.visit_traits.color IS 'グラフの色(#rrggbb の小文字)。null は自動の色。';


--
-- Name: visit_traits2; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_traits2 (
    id integer NOT NULL,
    label text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    color text,
    CONSTRAINT visit_traits2_color_check CHECK ((color ~ '^#[0-9a-f]{6}$'::text)),
    CONSTRAINT visit_traits2_label_check CHECK (((length(TRIM(BOTH FROM label)) >= 1) AND (length(TRIM(BOTH FROM label)) <= 20)))
);


--
-- Name: TABLE visit_traits2; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_traits2 IS '入店の特徴の分類2(択一。見出しは visit_settings.trait2_title。設定画面で変更)。';


--
-- Name: COLUMN visit_traits2.color; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.visit_traits2.color IS 'グラフの色(#rrggbb の小文字)。null は自動の色。';


--
-- Name: visit_traits2_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.visit_traits2 ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.visit_traits2_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: visit_traits_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.visit_traits ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.visit_traits_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: visit_weather_hourly; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_weather_hourly (
    station text NOT NULL,
    obs_at timestamp with time zone NOT NULL,
    temp numeric(4,1),
    precip_1h numeric(5,1),
    sun_1h numeric(3,1),
    humidity smallint,
    wind numeric(4,1),
    fetched_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE visit_weather_hourly; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_weather_hourly IS '天候の実績(気象庁アメダスの1時間ごとの観測値)。毎時 visit_weather_apply が入れる。品質が正常でない値は null。';


--
-- Name: visit_weather_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.visit_weather_requests (
    request_id bigint NOT NULL,
    station text NOT NULL,
    block text NOT NULL,
    requested_at timestamp with time zone DEFAULT now() NOT NULL,
    applied_at timestamp with time zone,
    result text
);


--
-- Name: TABLE visit_weather_requests; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.visit_weather_requests IS '気象庁への取り込みの記録(pg_net の要求ID)。applied_at が空 = 応答待ち。result に件数か失敗の理由。7日で消す。';


--
-- Name: wage_rates; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.wage_rates (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    employee_id uuid NOT NULL,
    hourly_wage integer NOT NULL,
    effective_from date NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT wage_rates_hourly_wage_check CHECK ((hourly_wage >= 0))
);


--
-- Name: withholding_tax_table; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.withholding_tax_table (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    year integer NOT NULL,
    min_amount integer NOT NULL,
    max_amount integer,
    tax_kou_0 integer,
    tax_kou_1 integer,
    tax_kou_2 integer,
    tax_kou_3 integer,
    tax_otsu integer NOT NULL,
    tax_kou_4 integer,
    tax_kou_5 integer,
    tax_kou_6 integer,
    tax_kou_7 integer,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE withholding_tax_table; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.withholding_tax_table IS '源泉徴収税額表(月額表)。国税庁公開の甲欄(扶養0〜7人)・乙欄を保持する。';


--
-- Name: COLUMN withholding_tax_table.created_at; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.withholding_tax_table.created_at IS '取り込み日時(取込のたびに当該年度を入れ替えて再作成される)';


--
-- Name: work_entries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.work_entries (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    employee_id uuid NOT NULL,
    work_date date NOT NULL,
    start_time time without time zone NOT NULL,
    end_time time without time zone,
    break_minutes integer DEFAULT 0 NOT NULL,
    transport_cost integer DEFAULT 0 NOT NULL,
    note text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    transport_mode text,
    station_from text,
    station_to text,
    round_trip boolean DEFAULT true NOT NULL,
    created_by uuid,
    updated_by uuid,
    lunch_change_amount integer,
    lunch_change_reason_type text,
    lunch_change_reason_note text,
    CONSTRAINT work_entries_break_minutes_check CHECK ((break_minutes >= 0)),
    CONSTRAINT work_entries_lunch_change_amount_check CHECK (((lunch_change_amount IS NULL) OR (lunch_change_amount >= 0))),
    CONSTRAINT work_entries_lunch_change_consistency_check CHECK ((((lunch_change_amount IS NULL) AND (lunch_change_reason_type IS NULL)) OR ((lunch_change_amount IS NOT NULL) AND (lunch_change_reason_type IS NOT NULL) AND ((lunch_change_reason_type <> 'other'::text) OR ((lunch_change_reason_note IS NOT NULL) AND (length(TRIM(BOTH FROM lunch_change_reason_note)) > 0)))))),
    CONSTRAINT work_entries_lunch_change_reason_type_check CHECK (((lunch_change_reason_type IS NULL) OR (lunch_change_reason_type = ANY (ARRAY['in_kind'::text, 'other'::text])))),
    CONSTRAINT work_entries_transport_cost_check CHECK ((transport_cost >= 0))
);


--
-- Name: work_time_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.work_time_settings (
    effective_from date NOT NULL,
    key text NOT NULL,
    value text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT work_time_settings_key_check CHECK ((key ~ '^(shift_slot_[abc]_(label|start|end)|shift_slot_b_end_overnight|break_window_[123]_(start|end))$'::text))
);


--
-- Name: TABLE work_time_settings; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.work_time_settings IS 'シフト枠・休憩時間の定義(適用開始日×キー)。キーごとに、その日以前で最も新しい effective_from の値を使う。適用開始日は business_hour_patterns と同じ集合。';


--
-- Name: activity_logs activity_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.activity_logs
    ADD CONSTRAINT activity_logs_pkey PRIMARY KEY (id);


--
-- Name: advance_payments advance_payments_employee_id_work_date_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.advance_payments
    ADD CONSTRAINT advance_payments_employee_id_work_date_key UNIQUE (employee_id, work_date);


--
-- Name: advance_payments advance_payments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.advance_payments
    ADD CONSTRAINT advance_payments_pkey PRIMARY KEY (id);


--
-- Name: app_guide_views app_guide_views_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_guide_views
    ADD CONSTRAINT app_guide_views_pkey PRIMARY KEY (id);


--
-- Name: app_guides app_guides_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_guides
    ADD CONSTRAINT app_guides_pkey PRIMARY KEY (id);


--
-- Name: app_settings app_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_settings
    ADD CONSTRAINT app_settings_pkey PRIMARY KEY (key);


--
-- Name: business_days business_days_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.business_days
    ADD CONSTRAINT business_days_pkey PRIMARY KEY (date);


--
-- Name: business_hour_patterns business_hour_patterns_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.business_hour_patterns
    ADD CONSTRAINT business_hour_patterns_pkey PRIMARY KEY (day_type, effective_from);


--
-- Name: business_months business_months_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.business_months
    ADD CONSTRAINT business_months_pkey PRIMARY KEY (ym);


--
-- Name: calendar_event_types calendar_event_types_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.calendar_event_types
    ADD CONSTRAINT calendar_event_types_pkey PRIMARY KEY (id);


--
-- Name: calendar_events calendar_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.calendar_events
    ADD CONSTRAINT calendar_events_pkey PRIMARY KEY (id);


--
-- Name: calendar_feeds calendar_feeds_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.calendar_feeds
    ADD CONSTRAINT calendar_feeds_pkey PRIMARY KEY (employee_id);


--
-- Name: calendar_feeds calendar_feeds_token_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.calendar_feeds
    ADD CONSTRAINT calendar_feeds_token_key UNIQUE (token);


--
-- Name: clock_events clock_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.clock_events
    ADD CONSTRAINT clock_events_pkey PRIMARY KEY (id);


--
-- Name: device_enforce_test device_enforce_test_auth_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_enforce_test
    ADD CONSTRAINT device_enforce_test_auth_user_id_key UNIQUE (auth_user_id);


--
-- Name: device_enforce_test device_enforce_test_employee_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_enforce_test
    ADD CONSTRAINT device_enforce_test_employee_id_key UNIQUE (employee_id);


--
-- Name: device_enforce_test device_enforce_test_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_enforce_test
    ADD CONSTRAINT device_enforce_test_pkey PRIMARY KEY (id);


--
-- Name: device_handoffs device_handoffs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_handoffs
    ADD CONSTRAINT device_handoffs_pkey PRIMARY KEY (id);


--
-- Name: device_handoffs device_handoffs_token_hash_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_handoffs
    ADD CONSTRAINT device_handoffs_token_hash_key UNIQUE (token_hash);


--
-- Name: device_pair_codes device_pair_codes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_pair_codes
    ADD CONSTRAINT device_pair_codes_pkey PRIMARY KEY (id);


--
-- Name: device_sessions device_sessions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_sessions
    ADD CONSTRAINT device_sessions_pkey PRIMARY KEY (session_id);


--
-- Name: employee_profiles employee_profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.employee_profiles
    ADD CONSTRAINT employee_profiles_pkey PRIMARY KEY (employee_id);


--
-- Name: employees employees_auth_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.employees
    ADD CONSTRAINT employees_auth_user_id_key UNIQUE (auth_user_id);


--
-- Name: employees employees_email_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.employees
    ADD CONSTRAINT employees_email_key UNIQUE (email);


--
-- Name: employees employees_employee_no_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.employees
    ADD CONSTRAINT employees_employee_no_key UNIQUE (employee_no);


--
-- Name: employees employees_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.employees
    ADD CONSTRAINT employees_pkey PRIMARY KEY (id);


--
-- Name: expense_categories expense_categories_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_categories
    ADD CONSTRAINT expense_categories_name_key UNIQUE (name);


--
-- Name: expense_categories expense_categories_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_categories
    ADD CONSTRAINT expense_categories_pkey PRIMARY KEY (id);


--
-- Name: expense_entries expense_entries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_entries
    ADD CONSTRAINT expense_entries_pkey PRIMARY KEY (id);


--
-- Name: expense_entries expense_entries_slip_no_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_entries
    ADD CONSTRAINT expense_entries_slip_no_key UNIQUE (slip_no);


--
-- Name: expense_history expense_history_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_history
    ADD CONSTRAINT expense_history_pkey PRIMARY KEY (id);


--
-- Name: expense_lines expense_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_lines
    ADD CONSTRAINT expense_lines_pkey PRIMARY KEY (id);


--
-- Name: expense_payment_methods expense_payment_methods_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_payment_methods
    ADD CONSTRAINT expense_payment_methods_name_key UNIQUE (name);


--
-- Name: expense_payment_methods expense_payment_methods_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_payment_methods
    ADD CONSTRAINT expense_payment_methods_pkey PRIMARY KEY (id);


--
-- Name: expense_receipts expense_receipts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_receipts
    ADD CONSTRAINT expense_receipts_pkey PRIMARY KEY (id);


--
-- Name: expense_receipts expense_receipts_storage_path_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_receipts
    ADD CONSTRAINT expense_receipts_storage_path_key UNIQUE (storage_path);


--
-- Name: expense_recurring expense_recurring_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_recurring
    ADD CONSTRAINT expense_recurring_pkey PRIMARY KEY (id);


--
-- Name: expense_recurring_runs expense_recurring_runs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_recurring_runs
    ADD CONSTRAINT expense_recurring_runs_pkey PRIMARY KEY (recurring_id, occur_on);


--
-- Name: expense_tax_rates expense_tax_rates_effective_from_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_tax_rates
    ADD CONSTRAINT expense_tax_rates_effective_from_key UNIQUE (effective_from);


--
-- Name: expense_tax_rates expense_tax_rates_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_tax_rates
    ADD CONSTRAINT expense_tax_rates_pkey PRIMARY KEY (id);


--
-- Name: jp_holiday_sync jp_holiday_sync_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.jp_holiday_sync
    ADD CONSTRAINT jp_holiday_sync_pkey PRIMARY KEY (id);


--
-- Name: jp_holidays jp_holidays_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.jp_holidays
    ADD CONSTRAINT jp_holidays_pkey PRIMARY KEY (date);


--
-- Name: lunch_allowance_rates lunch_allowance_rates_employee_id_effective_from_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lunch_allowance_rates
    ADD CONSTRAINT lunch_allowance_rates_employee_id_effective_from_key UNIQUE (employee_id, effective_from);


--
-- Name: lunch_allowance_rates lunch_allowance_rates_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lunch_allowance_rates
    ADD CONSTRAINT lunch_allowance_rates_pkey PRIMARY KEY (id);


--
-- Name: notifications notifications_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_pkey PRIMARY KEY (id);


--
-- Name: ops_activity_logs ops_activity_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ops_activity_logs
    ADD CONSTRAINT ops_activity_logs_pkey PRIMARY KEY (id);


--
-- Name: ops_guide_views ops_guide_views_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ops_guide_views
    ADD CONSTRAINT ops_guide_views_pkey PRIMARY KEY (id);


--
-- Name: ops_guides ops_guides_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ops_guides
    ADD CONSTRAINT ops_guides_pkey PRIMARY KEY (id);


--
-- Name: ops_settings ops_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ops_settings
    ADD CONSTRAINT ops_settings_pkey PRIMARY KEY (key);


--
-- Name: ops_shared_accounts ops_shared_accounts_auth_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ops_shared_accounts
    ADD CONSTRAINT ops_shared_accounts_auth_user_id_key UNIQUE (auth_user_id);


--
-- Name: ops_shared_accounts ops_shared_accounts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ops_shared_accounts
    ADD CONSTRAINT ops_shared_accounts_pkey PRIMARY KEY (id);


--
-- Name: pay_periods pay_periods_period_label_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_periods
    ADD CONSTRAINT pay_periods_period_label_key UNIQUE (period_label);


--
-- Name: pay_periods pay_periods_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_periods
    ADD CONSTRAINT pay_periods_pkey PRIMARY KEY (id);


--
-- Name: pay_periods pay_periods_start_date_end_date_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pay_periods
    ADD CONSTRAINT pay_periods_start_date_end_date_key UNIQUE (start_date, end_date);


--
-- Name: payslips payslips_employee_id_pay_period_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payslips
    ADD CONSTRAINT payslips_employee_id_pay_period_id_key UNIQUE (employee_id, pay_period_id);


--
-- Name: payslips payslips_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payslips
    ADD CONSTRAINT payslips_pkey PRIMARY KEY (id);


--
-- Name: punch_alerts punch_alerts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.punch_alerts
    ADD CONSTRAINT punch_alerts_pkey PRIMARY KEY (employee_id, work_date, kind);


--
-- Name: push_subscriptions push_subscriptions_endpoint_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.push_subscriptions
    ADD CONSTRAINT push_subscriptions_endpoint_key UNIQUE (endpoint);


--
-- Name: push_subscriptions push_subscriptions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.push_subscriptions
    ADD CONSTRAINT push_subscriptions_pkey PRIMARY KEY (id);


--
-- Name: shift_assignments shift_assignments_employee_id_work_date_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shift_assignments
    ADD CONSTRAINT shift_assignments_employee_id_work_date_key UNIQUE (employee_id, work_date);


--
-- Name: shift_assignments shift_assignments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shift_assignments
    ADD CONSTRAINT shift_assignments_pkey PRIMARY KEY (id);


--
-- Name: shift_change_notices shift_change_notices_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shift_change_notices
    ADD CONSTRAINT shift_change_notices_pkey PRIMARY KEY (id);


--
-- Name: shift_locks shift_locks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shift_locks
    ADD CONSTRAINT shift_locks_pkey PRIMARY KEY (employee_id, work_date);


--
-- Name: shift_modes shift_modes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shift_modes
    ADD CONSTRAINT shift_modes_pkey PRIMARY KEY (period_key);


--
-- Name: shift_reminder_settings shift_reminder_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shift_reminder_settings
    ADD CONSTRAINT shift_reminder_settings_pkey PRIMARY KEY (employee_id);


--
-- Name: shift_reminders shift_reminders_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shift_reminders
    ADD CONSTRAINT shift_reminders_pkey PRIMARY KEY (employee_id, work_date, kind, target_at);


--
-- Name: tax_reports tax_reports_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tax_reports
    ADD CONSTRAINT tax_reports_pkey PRIMARY KEY (id);


--
-- Name: tax_settings tax_settings_employee_id_effective_from_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tax_settings
    ADD CONSTRAINT tax_settings_employee_id_effective_from_key UNIQUE (employee_id, effective_from);


--
-- Name: tax_settings tax_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tax_settings
    ADD CONSTRAINT tax_settings_pkey PRIMARY KEY (id);


--
-- Name: trusted_devices trusted_devices_auth_user_id_token_hash_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.trusted_devices
    ADD CONSTRAINT trusted_devices_auth_user_id_token_hash_key UNIQUE (auth_user_id, token_hash);


--
-- Name: trusted_devices trusted_devices_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.trusted_devices
    ADD CONSTRAINT trusted_devices_pkey PRIMARY KEY (id);


--
-- Name: visit_activity_logs visit_activity_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_activity_logs
    ADD CONSTRAINT visit_activity_logs_pkey PRIMARY KEY (id);


--
-- Name: visit_age_groups visit_age_groups_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_age_groups
    ADD CONSTRAINT visit_age_groups_pkey PRIMARY KEY (id);


--
-- Name: visit_crypto_keys visit_crypto_keys_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_crypto_keys
    ADD CONSTRAINT visit_crypto_keys_pkey PRIMARY KEY (id);


--
-- Name: visit_entries visit_entries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_entries
    ADD CONSTRAINT visit_entries_pkey PRIMARY KEY (id);


--
-- Name: visit_feedback_categories visit_feedback_categories_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_feedback_categories
    ADD CONSTRAINT visit_feedback_categories_pkey PRIMARY KEY (id);


--
-- Name: visit_feedback visit_feedback_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_feedback
    ADD CONSTRAINT visit_feedback_pkey PRIMARY KEY (id);


--
-- Name: visit_guide_views visit_guide_views_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_guide_views
    ADD CONSTRAINT visit_guide_views_pkey PRIMARY KEY (id);


--
-- Name: visit_guides visit_guides_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_guides
    ADD CONSTRAINT visit_guides_pkey PRIMARY KEY (id);


--
-- Name: visit_notify_log visit_notify_log_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_notify_log
    ADD CONSTRAINT visit_notify_log_pkey PRIMARY KEY (kind, slot);


--
-- Name: visit_notify_state visit_notify_state_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_notify_state
    ADD CONSTRAINT visit_notify_state_pkey PRIMARY KEY (id);


--
-- Name: visit_push_subscriptions visit_push_subscriptions_endpoint_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_push_subscriptions
    ADD CONSTRAINT visit_push_subscriptions_endpoint_key UNIQUE (endpoint);


--
-- Name: visit_push_subscriptions visit_push_subscriptions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_push_subscriptions
    ADD CONSTRAINT visit_push_subscriptions_pkey PRIMARY KEY (id);


--
-- Name: visit_settings visit_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_settings
    ADD CONSTRAINT visit_settings_pkey PRIMARY KEY (id);


--
-- Name: visit_traits2 visit_traits2_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_traits2
    ADD CONSTRAINT visit_traits2_pkey PRIMARY KEY (id);


--
-- Name: visit_traits visit_traits_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_traits
    ADD CONSTRAINT visit_traits_pkey PRIMARY KEY (id);


--
-- Name: visit_weather_hourly visit_weather_hourly_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_weather_hourly
    ADD CONSTRAINT visit_weather_hourly_pkey PRIMARY KEY (station, obs_at);


--
-- Name: visit_weather_requests visit_weather_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_weather_requests
    ADD CONSTRAINT visit_weather_requests_pkey PRIMARY KEY (request_id);


--
-- Name: wage_rates wage_rates_employee_id_effective_from_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.wage_rates
    ADD CONSTRAINT wage_rates_employee_id_effective_from_key UNIQUE (employee_id, effective_from);


--
-- Name: wage_rates wage_rates_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.wage_rates
    ADD CONSTRAINT wage_rates_pkey PRIMARY KEY (id);


--
-- Name: withholding_tax_table withholding_tax_table_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.withholding_tax_table
    ADD CONSTRAINT withholding_tax_table_pkey PRIMARY KEY (id);


--
-- Name: withholding_tax_table withholding_tax_table_year_min_amount_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.withholding_tax_table
    ADD CONSTRAINT withholding_tax_table_year_min_amount_key UNIQUE (year, min_amount);


--
-- Name: work_entries work_entries_employee_id_work_date_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.work_entries
    ADD CONSTRAINT work_entries_employee_id_work_date_key UNIQUE (employee_id, work_date);


--
-- Name: work_entries work_entries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.work_entries
    ADD CONSTRAINT work_entries_pkey PRIMARY KEY (id);


--
-- Name: work_time_settings work_time_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.work_time_settings
    ADD CONSTRAINT work_time_settings_pkey PRIMARY KEY (effective_from, key);


--
-- Name: activity_logs_created_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX activity_logs_created_at_idx ON public.activity_logs USING btree (created_at DESC);


--
-- Name: advance_payments_work_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX advance_payments_work_date_idx ON public.advance_payments USING btree (work_date);


--
-- Name: app_guide_views_employee_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX app_guide_views_employee_idx ON public.app_guide_views USING btree (employee_id);


--
-- Name: app_guide_views_guide_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX app_guide_views_guide_idx ON public.app_guide_views USING btree (guide_id, opened_at DESC);


--
-- Name: app_guide_views_opened_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX app_guide_views_opened_at_idx ON public.app_guide_views USING btree (opened_at DESC);


--
-- Name: calendar_event_types_one_default; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX calendar_event_types_one_default ON public.calendar_event_types USING btree (is_default) WHERE is_default;


--
-- Name: calendar_events_range; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX calendar_events_range ON public.calendar_events USING btree (start_date, end_date);


--
-- Name: clock_events_employee_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX clock_events_employee_idx ON public.clock_events USING btree (employee_id, created_at DESC);


--
-- Name: device_handoffs_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX device_handoffs_user_idx ON public.device_handoffs USING btree (auth_user_id, created_at DESC);


--
-- Name: device_pair_codes_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX device_pair_codes_user_idx ON public.device_pair_codes USING btree (auth_user_id, created_at DESC);


--
-- Name: device_sessions_device_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX device_sessions_device_idx ON public.device_sessions USING btree (device_id);


--
-- Name: expense_entries_category_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_entries_category_id_idx ON public.expense_entries USING btree (category_id);


--
-- Name: expense_entries_payment_method_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_entries_payment_method_id_idx ON public.expense_entries USING btree (payment_method_id);


--
-- Name: expense_entries_payroll_period_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_entries_payroll_period_idx ON public.expense_entries USING btree (payroll_period_id) WHERE (payroll_period_id IS NOT NULL);


--
-- Name: expense_entries_purchased_on_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_entries_purchased_on_idx ON public.expense_entries USING btree (purchased_on);


--
-- Name: expense_entries_staff_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_entries_staff_id_idx ON public.expense_entries USING btree (staff_id);


--
-- Name: expense_entries_status_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_entries_status_idx ON public.expense_entries USING btree (status) WHERE (deleted_at IS NULL);


--
-- Name: expense_entries_unpaid_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_entries_unpaid_idx ON public.expense_entries USING btree (due_on) WHERE ((due_on IS NOT NULL) AND (paid_on IS NULL));


--
-- Name: expense_entries_unreimbursed_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_entries_unreimbursed_idx ON public.expense_entries USING btree (advanced_by) WHERE ((advanced_by IS NOT NULL) AND (reimbursed_at IS NULL));


--
-- Name: expense_history_expense_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_history_expense_id_idx ON public.expense_history USING btree (expense_id, changed_at);


--
-- Name: expense_lines_category_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_lines_category_id_idx ON public.expense_lines USING btree (category_id);


--
-- Name: expense_lines_expense_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_lines_expense_id_idx ON public.expense_lines USING btree (expense_id, sort_order);


--
-- Name: expense_receipts_expense_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_receipts_expense_id_idx ON public.expense_receipts USING btree (expense_id);


--
-- Name: expense_recurring_category_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_recurring_category_id_idx ON public.expense_recurring USING btree (category_id);


--
-- Name: expense_recurring_payment_method_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_recurring_payment_method_id_idx ON public.expense_recurring USING btree (payment_method_id);


--
-- Name: expense_recurring_runs_expense_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_recurring_runs_expense_id_idx ON public.expense_recurring_runs USING btree (expense_id);


--
-- Name: expense_recurring_staff_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expense_recurring_staff_id_idx ON public.expense_recurring USING btree (staff_id);


--
-- Name: ops_activity_logs_created_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX ops_activity_logs_created_at_idx ON public.ops_activity_logs USING btree (created_at DESC);


--
-- Name: ops_guide_views_guide_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX ops_guide_views_guide_idx ON public.ops_guide_views USING btree (guide_id, opened_at DESC);


--
-- Name: ops_guide_views_opened_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX ops_guide_views_opened_at_idx ON public.ops_guide_views USING btree (opened_at DESC);


--
-- Name: shift_assignments_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX shift_assignments_date_idx ON public.shift_assignments USING btree (work_date);


--
-- Name: shift_change_notices_pending; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX shift_change_notices_pending ON public.shift_change_notices USING btree (employee_id) WHERE (notified_at IS NULL);


--
-- Name: trusted_devices_status_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX trusted_devices_status_idx ON public.trusted_devices USING btree (status);


--
-- Name: visit_activity_logs_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX visit_activity_logs_created_at ON public.visit_activity_logs USING btree (created_at DESC);


--
-- Name: visit_crypto_keys_one_active; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX visit_crypto_keys_one_active ON public.visit_crypto_keys USING btree ((true)) WHERE is_active;


--
-- Name: visit_entries_business_date; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX visit_entries_business_date ON public.visit_entries USING btree (business_date);


--
-- Name: visit_entries_key_in_store; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX visit_entries_key_in_store ON public.visit_entries USING btree (key_no) WHERE ((exited_at IS NULL) AND (canceled_at IS NULL));


--
-- Name: visit_entries_open; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX visit_entries_open ON public.visit_entries USING btree (business_date) WHERE ((exited_at IS NULL) AND (canceled_at IS NULL));


--
-- Name: visit_feedback_business_date; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX visit_feedback_business_date ON public.visit_feedback USING btree (business_date);


--
-- Name: visit_feedback_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX visit_feedback_status ON public.visit_feedback USING btree (status, created_at DESC);


--
-- Name: visit_guide_views_guide_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX visit_guide_views_guide_idx ON public.visit_guide_views USING btree (guide_id, opened_at DESC);


--
-- Name: visit_guide_views_opened_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX visit_guide_views_opened_at_idx ON public.visit_guide_views USING btree (opened_at DESC);


--
-- Name: visit_weather_requests_pending; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX visit_weather_requests_pending ON public.visit_weather_requests USING btree (requested_at) WHERE (applied_at IS NULL);


--
-- Name: app_settings app_settings_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER app_settings_updated_at BEFORE UPDATE ON public.app_settings FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: calendar_event_types calendar_event_types_protect_default; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER calendar_event_types_protect_default BEFORE DELETE ON public.calendar_event_types FOR EACH ROW EXECUTE FUNCTION public.protect_default_event_type();


--
-- Name: employees employees_guard_owner; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER employees_guard_owner BEFORE INSERT OR UPDATE OF is_owner ON public.employees FOR EACH ROW EXECUTE FUNCTION public.guard_employee_owner();


--
-- Name: employees employees_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER employees_updated_at BEFORE UPDATE ON public.employees FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: expense_categories expense_categories_log_master; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER expense_categories_log_master AFTER INSERT OR DELETE OR UPDATE ON public.expense_categories FOR EACH ROW EXECUTE FUNCTION public.expense_categories_log_master();


--
-- Name: expense_categories expense_categories_stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER expense_categories_stamp BEFORE INSERT OR UPDATE ON public.expense_categories FOR EACH ROW EXECUTE FUNCTION public.expense_categories_stamp();


--
-- Name: expense_categories expense_categories_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER expense_categories_updated_at BEFORE UPDATE ON public.expense_categories FOR EACH ROW EXECUTE FUNCTION public.ops_set_updated_at();


--
-- Name: expense_entries expense_entries_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER expense_entries_guard BEFORE INSERT OR UPDATE ON public.expense_entries FOR EACH ROW EXECUTE FUNCTION public.expense_entries_guard();


--
-- Name: expense_entries expense_entries_log_history; Type: TRIGGER; Schema: public; Owner: -
--

CREATE CONSTRAINT TRIGGER expense_entries_log_history AFTER INSERT OR UPDATE ON public.expense_entries DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.expense_entries_log_history();


--
-- Name: expense_entries expense_entries_payroll_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER expense_entries_payroll_guard BEFORE INSERT OR UPDATE ON public.expense_entries FOR EACH ROW EXECUTE FUNCTION public.expense_entries_payroll_guard();


--
-- Name: expense_entries expense_entries_slip_no; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER expense_entries_slip_no BEFORE INSERT OR UPDATE ON public.expense_entries FOR EACH ROW EXECUTE FUNCTION public.expense_entries_slip_no();


--
-- Name: expense_entries expense_entries_verify_lines; Type: TRIGGER; Schema: public; Owner: -
--

CREATE CONSTRAINT TRIGGER expense_entries_verify_lines AFTER INSERT OR UPDATE ON public.expense_entries DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.expense_entries_verify_lines();


--
-- Name: expense_lines expense_lines_verify_entry; Type: TRIGGER; Schema: public; Owner: -
--

CREATE CONSTRAINT TRIGGER expense_lines_verify_entry AFTER INSERT OR DELETE OR UPDATE ON public.expense_lines DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.expense_lines_verify_entry();


--
-- Name: expense_payment_methods expense_payment_methods_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER expense_payment_methods_updated_at BEFORE UPDATE ON public.expense_payment_methods FOR EACH ROW EXECUTE FUNCTION public.ops_set_updated_at();


--
-- Name: expense_receipts expense_receipts_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER expense_receipts_guard BEFORE INSERT OR UPDATE ON public.expense_receipts FOR EACH ROW EXECUTE FUNCTION public.expense_receipts_guard();


--
-- Name: expense_recurring expense_recurring_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER expense_recurring_guard BEFORE INSERT OR UPDATE ON public.expense_recurring FOR EACH ROW EXECUTE FUNCTION public.expense_recurring_guard();


--
-- Name: expense_recurring expense_recurring_log_master; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER expense_recurring_log_master AFTER INSERT OR DELETE OR UPDATE ON public.expense_recurring FOR EACH ROW EXECUTE FUNCTION public.expense_recurring_log_master();


--
-- Name: expense_tax_rates expense_tax_rates_log_master; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER expense_tax_rates_log_master AFTER INSERT OR DELETE OR UPDATE ON public.expense_tax_rates FOR EACH ROW EXECUTE FUNCTION public.expense_tax_rates_log_master();


--
-- Name: expense_tax_rates expense_tax_rates_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER expense_tax_rates_updated_at BEFORE UPDATE ON public.expense_tax_rates FOR EACH ROW EXECUTE FUNCTION public.ops_set_updated_at();


--
-- Name: ops_guides ops_guides_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER ops_guides_updated_at BEFORE UPDATE ON public.ops_guides FOR EACH ROW EXECUTE FUNCTION public.ops_set_updated_at();


--
-- Name: ops_settings ops_settings_stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER ops_settings_stamp BEFORE UPDATE ON public.ops_settings FOR EACH ROW EXECUTE FUNCTION public.ops_settings_stamp();


--
-- Name: ops_shared_accounts ops_shared_accounts_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER ops_shared_accounts_updated_at BEFORE UPDATE ON public.ops_shared_accounts FOR EACH ROW EXECUTE FUNCTION public.ops_set_updated_at();


--
-- Name: shift_assignments shift_assignments_on_change; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER shift_assignments_on_change AFTER INSERT OR DELETE OR UPDATE ON public.shift_assignments FOR EACH ROW EXECUTE FUNCTION public.shift_assignments_on_change();


--
-- Name: visit_age_groups visit_age_groups_log; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER visit_age_groups_log AFTER INSERT OR UPDATE ON public.visit_age_groups FOR EACH ROW EXECUTE FUNCTION public.visit_category_log();


--
-- Name: visit_crypto_keys visit_crypto_keys_log; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER visit_crypto_keys_log AFTER INSERT ON public.visit_crypto_keys FOR EACH ROW EXECUTE FUNCTION public.visit_crypto_keys_log();


--
-- Name: visit_entries visit_entries_log; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER visit_entries_log AFTER INSERT OR UPDATE ON public.visit_entries FOR EACH ROW EXECUTE FUNCTION public.visit_entries_log();


--
-- Name: visit_feedback_categories visit_feedback_categories_log; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER visit_feedback_categories_log AFTER INSERT OR UPDATE ON public.visit_feedback_categories FOR EACH ROW EXECUTE FUNCTION public.visit_category_log();


--
-- Name: visit_feedback visit_feedback_log; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER visit_feedback_log AFTER INSERT OR UPDATE ON public.visit_feedback FOR EACH ROW EXECUTE FUNCTION public.visit_feedback_log();


--
-- Name: visit_settings visit_settings_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER visit_settings_guard BEFORE UPDATE ON public.visit_settings FOR EACH ROW EXECUTE FUNCTION public.visit_settings_guard();


--
-- Name: visit_settings visit_settings_log; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER visit_settings_log AFTER UPDATE ON public.visit_settings FOR EACH ROW EXECUTE FUNCTION public.visit_settings_log();


--
-- Name: visit_settings visit_settings_recompute; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER visit_settings_recompute AFTER UPDATE OF day_start ON public.visit_settings FOR EACH ROW EXECUTE FUNCTION public.visit_settings_recompute();


--
-- Name: visit_traits2 visit_traits2_log; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER visit_traits2_log AFTER INSERT OR UPDATE ON public.visit_traits2 FOR EACH ROW EXECUTE FUNCTION public.visit_category_log();


--
-- Name: visit_traits visit_traits_log; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER visit_traits_log AFTER INSERT OR UPDATE ON public.visit_traits FOR EACH ROW EXECUTE FUNCTION public.visit_category_log();


--
-- Name: work_entries work_entries_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER work_entries_audit BEFORE INSERT OR UPDATE ON public.work_entries FOR EACH ROW EXECUTE FUNCTION public.set_work_entry_audit();


--
-- Name: work_entries work_entries_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER work_entries_updated_at BEFORE UPDATE ON public.work_entries FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: activity_logs activity_logs_actor_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.activity_logs
    ADD CONSTRAINT activity_logs_actor_id_fkey FOREIGN KEY (actor_id) REFERENCES public.employees(id) ON DELETE SET NULL;


--
-- Name: advance_payments advance_payments_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.advance_payments
    ADD CONSTRAINT advance_payments_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: advance_payments advance_payments_work_entry_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.advance_payments
    ADD CONSTRAINT advance_payments_work_entry_fkey FOREIGN KEY (employee_id, work_date) REFERENCES public.work_entries(employee_id, work_date) ON UPDATE CASCADE;


--
-- Name: app_guide_views app_guide_views_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_guide_views
    ADD CONSTRAINT app_guide_views_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: app_guide_views app_guide_views_guide_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_guide_views
    ADD CONSTRAINT app_guide_views_guide_id_fkey FOREIGN KEY (guide_id) REFERENCES public.app_guides(id) ON DELETE CASCADE;


--
-- Name: app_guides app_guides_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_guides
    ADD CONSTRAINT app_guides_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.employees(id) ON DELETE SET NULL;


--
-- Name: business_days business_days_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.business_days
    ADD CONSTRAINT business_days_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.employees(id) ON DELETE SET NULL;


--
-- Name: business_hour_patterns business_hour_patterns_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.business_hour_patterns
    ADD CONSTRAINT business_hour_patterns_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.employees(id) ON DELETE SET NULL;


--
-- Name: business_months business_months_generated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.business_months
    ADD CONSTRAINT business_months_generated_by_fkey FOREIGN KEY (generated_by) REFERENCES public.employees(id) ON DELETE SET NULL;


--
-- Name: calendar_events calendar_events_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.calendar_events
    ADD CONSTRAINT calendar_events_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.employees(id) ON DELETE SET NULL;


--
-- Name: calendar_events calendar_events_type_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.calendar_events
    ADD CONSTRAINT calendar_events_type_id_fkey FOREIGN KEY (type_id) REFERENCES public.calendar_event_types(id) ON DELETE SET NULL;


--
-- Name: calendar_events calendar_events_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.calendar_events
    ADD CONSTRAINT calendar_events_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.employees(id) ON DELETE SET NULL;


--
-- Name: calendar_feeds calendar_feeds_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.calendar_feeds
    ADD CONSTRAINT calendar_feeds_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: clock_events clock_events_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.clock_events
    ADD CONSTRAINT clock_events_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: clock_events clock_events_work_entry_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.clock_events
    ADD CONSTRAINT clock_events_work_entry_id_fkey FOREIGN KEY (work_entry_id) REFERENCES public.work_entries(id) ON DELETE SET NULL;


--
-- Name: device_enforce_test device_enforce_test_auth_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_enforce_test
    ADD CONSTRAINT device_enforce_test_auth_user_id_fkey FOREIGN KEY (auth_user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: device_enforce_test device_enforce_test_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_enforce_test
    ADD CONSTRAINT device_enforce_test_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: device_handoffs device_handoffs_auth_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_handoffs
    ADD CONSTRAINT device_handoffs_auth_user_id_fkey FOREIGN KEY (auth_user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: device_handoffs device_handoffs_used_device_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_handoffs
    ADD CONSTRAINT device_handoffs_used_device_id_fkey FOREIGN KEY (used_device_id) REFERENCES public.trusted_devices(id) ON DELETE SET NULL;


--
-- Name: device_pair_codes device_pair_codes_auth_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_pair_codes
    ADD CONSTRAINT device_pair_codes_auth_user_id_fkey FOREIGN KEY (auth_user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: device_pair_codes device_pair_codes_used_device_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_pair_codes
    ADD CONSTRAINT device_pair_codes_used_device_id_fkey FOREIGN KEY (used_device_id) REFERENCES public.trusted_devices(id) ON DELETE SET NULL;


--
-- Name: device_sessions device_sessions_auth_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_sessions
    ADD CONSTRAINT device_sessions_auth_user_id_fkey FOREIGN KEY (auth_user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: device_sessions device_sessions_device_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.device_sessions
    ADD CONSTRAINT device_sessions_device_id_fkey FOREIGN KEY (device_id) REFERENCES public.trusted_devices(id) ON DELETE CASCADE;


--
-- Name: employee_profiles employee_profiles_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.employee_profiles
    ADD CONSTRAINT employee_profiles_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: employees employees_auth_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.employees
    ADD CONSTRAINT employees_auth_user_id_fkey FOREIGN KEY (auth_user_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: expense_entries expense_entries_advanced_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_entries
    ADD CONSTRAINT expense_entries_advanced_by_fkey FOREIGN KEY (advanced_by) REFERENCES public.employees(id);


--
-- Name: expense_entries expense_entries_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_entries
    ADD CONSTRAINT expense_entries_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.expense_categories(id);


--
-- Name: expense_entries expense_entries_payment_method_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_entries
    ADD CONSTRAINT expense_entries_payment_method_id_fkey FOREIGN KEY (payment_method_id) REFERENCES public.expense_payment_methods(id);


--
-- Name: expense_entries expense_entries_payroll_period_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_entries
    ADD CONSTRAINT expense_entries_payroll_period_id_fkey FOREIGN KEY (payroll_period_id) REFERENCES public.pay_periods(id) ON DELETE SET NULL;


--
-- Name: expense_entries expense_entries_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_entries
    ADD CONSTRAINT expense_entries_staff_id_fkey FOREIGN KEY (staff_id) REFERENCES public.employees(id);


--
-- Name: expense_history expense_history_expense_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_history
    ADD CONSTRAINT expense_history_expense_id_fkey FOREIGN KEY (expense_id) REFERENCES public.expense_entries(id);


--
-- Name: expense_lines expense_lines_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_lines
    ADD CONSTRAINT expense_lines_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.expense_categories(id);


--
-- Name: expense_lines expense_lines_expense_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_lines
    ADD CONSTRAINT expense_lines_expense_id_fkey FOREIGN KEY (expense_id) REFERENCES public.expense_entries(id);


--
-- Name: expense_receipts expense_receipts_expense_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_receipts
    ADD CONSTRAINT expense_receipts_expense_id_fkey FOREIGN KEY (expense_id) REFERENCES public.expense_entries(id);


--
-- Name: expense_recurring expense_recurring_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_recurring
    ADD CONSTRAINT expense_recurring_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.expense_categories(id);


--
-- Name: expense_recurring expense_recurring_payment_method_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_recurring
    ADD CONSTRAINT expense_recurring_payment_method_id_fkey FOREIGN KEY (payment_method_id) REFERENCES public.expense_payment_methods(id);


--
-- Name: expense_recurring_runs expense_recurring_runs_expense_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_recurring_runs
    ADD CONSTRAINT expense_recurring_runs_expense_id_fkey FOREIGN KEY (expense_id) REFERENCES public.expense_entries(id);


--
-- Name: expense_recurring_runs expense_recurring_runs_recurring_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_recurring_runs
    ADD CONSTRAINT expense_recurring_runs_recurring_id_fkey FOREIGN KEY (recurring_id) REFERENCES public.expense_recurring(id);


--
-- Name: expense_recurring expense_recurring_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_recurring
    ADD CONSTRAINT expense_recurring_staff_id_fkey FOREIGN KEY (staff_id) REFERENCES public.employees(id);


--
-- Name: lunch_allowance_rates lunch_allowance_rates_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lunch_allowance_rates
    ADD CONSTRAINT lunch_allowance_rates_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: notifications notifications_recipient_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_recipient_id_fkey FOREIGN KEY (recipient_id) REFERENCES public.employees(id);


--
-- Name: notifications notifications_sender_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_sender_id_fkey FOREIGN KEY (sender_id) REFERENCES public.employees(id);


--
-- Name: ops_guide_views ops_guide_views_guide_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ops_guide_views
    ADD CONSTRAINT ops_guide_views_guide_id_fkey FOREIGN KEY (guide_id) REFERENCES public.ops_guides(id) ON DELETE CASCADE;


--
-- Name: ops_shared_accounts ops_shared_accounts_auth_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ops_shared_accounts
    ADD CONSTRAINT ops_shared_accounts_auth_user_id_fkey FOREIGN KEY (auth_user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: payslips payslips_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payslips
    ADD CONSTRAINT payslips_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: payslips payslips_pay_period_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payslips
    ADD CONSTRAINT payslips_pay_period_id_fkey FOREIGN KEY (pay_period_id) REFERENCES public.pay_periods(id) ON DELETE CASCADE;


--
-- Name: punch_alerts punch_alerts_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.punch_alerts
    ADD CONSTRAINT punch_alerts_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: push_subscriptions push_subscriptions_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.push_subscriptions
    ADD CONSTRAINT push_subscriptions_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: shift_assignments shift_assignments_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shift_assignments
    ADD CONSTRAINT shift_assignments_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: shift_change_notices shift_change_notices_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shift_change_notices
    ADD CONSTRAINT shift_change_notices_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: shift_locks shift_locks_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shift_locks
    ADD CONSTRAINT shift_locks_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: shift_reminder_settings shift_reminder_settings_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shift_reminder_settings
    ADD CONSTRAINT shift_reminder_settings_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: shift_reminders shift_reminders_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shift_reminders
    ADD CONSTRAINT shift_reminders_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: tax_reports tax_reports_pay_period_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tax_reports
    ADD CONSTRAINT tax_reports_pay_period_id_fkey FOREIGN KEY (pay_period_id) REFERENCES public.pay_periods(id) ON DELETE CASCADE;


--
-- Name: tax_settings tax_settings_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tax_settings
    ADD CONSTRAINT tax_settings_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: trusted_devices trusted_devices_approved_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.trusted_devices
    ADD CONSTRAINT trusted_devices_approved_by_fkey FOREIGN KEY (approved_by) REFERENCES public.employees(id) ON DELETE SET NULL;


--
-- Name: trusted_devices trusted_devices_auth_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.trusted_devices
    ADD CONSTRAINT trusted_devices_auth_user_id_fkey FOREIGN KEY (auth_user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: trusted_devices trusted_devices_revoked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.trusted_devices
    ADD CONSTRAINT trusted_devices_revoked_by_fkey FOREIGN KEY (revoked_by) REFERENCES public.employees(id) ON DELETE SET NULL;


--
-- Name: visit_entries visit_entries_age_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_entries
    ADD CONSTRAINT visit_entries_age_group_id_fkey FOREIGN KEY (age_group_id) REFERENCES public.visit_age_groups(id);


--
-- Name: visit_entries visit_entries_trait2_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_entries
    ADD CONSTRAINT visit_entries_trait2_id_fkey FOREIGN KEY (trait2_id) REFERENCES public.visit_traits2(id);


--
-- Name: visit_feedback visit_feedback_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_feedback
    ADD CONSTRAINT visit_feedback_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.visit_feedback_categories(id);


--
-- Name: visit_guide_views visit_guide_views_guide_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_guide_views
    ADD CONSTRAINT visit_guide_views_guide_id_fkey FOREIGN KEY (guide_id) REFERENCES public.visit_guides(id) ON DELETE CASCADE;


--
-- Name: visit_push_subscriptions visit_push_subscriptions_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.visit_push_subscriptions
    ADD CONSTRAINT visit_push_subscriptions_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: wage_rates wage_rates_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.wage_rates
    ADD CONSTRAINT wage_rates_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: work_entries work_entries_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.work_entries
    ADD CONSTRAINT work_entries_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.employees(id) ON DELETE SET NULL;


--
-- Name: work_entries work_entries_employee_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.work_entries
    ADD CONSTRAINT work_entries_employee_id_fkey FOREIGN KEY (employee_id) REFERENCES public.employees(id) ON DELETE CASCADE;


--
-- Name: work_entries work_entries_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.work_entries
    ADD CONSTRAINT work_entries_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.employees(id) ON DELETE SET NULL;


--
-- Name: work_time_settings work_time_settings_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.work_time_settings
    ADD CONSTRAINT work_time_settings_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.employees(id) ON DELETE SET NULL;


--
-- Name: activity_logs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.activity_logs ENABLE ROW LEVEL SECURITY;

--
-- Name: activity_logs activity_logs_admin_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY activity_logs_admin_select ON public.activity_logs FOR SELECT USING (public.is_admin());


--
-- Name: activity_logs activity_logs_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY activity_logs_hide_dummy ON public.activity_logs AS RESTRICTIVE TO authenticated USING (((actor_id IS NULL) OR (NOT (actor_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: advance_payments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.advance_payments ENABLE ROW LEVEL SECURITY;

--
-- Name: advance_payments advance_payments_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY advance_payments_admin ON public.advance_payments USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: advance_payments advance_payments_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY advance_payments_hide_dummy ON public.advance_payments AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: advance_payments advance_payments_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY advance_payments_select ON public.advance_payments FOR SELECT USING (((employee_id = public.current_employee_id()) OR public.is_admin()));


--
-- Name: app_guide_views; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.app_guide_views ENABLE ROW LEVEL SECURITY;

--
-- Name: app_guide_views app_guide_views_admin_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY app_guide_views_admin_select ON public.app_guide_views FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: app_guide_views app_guide_views_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY app_guide_views_hide_dummy ON public.app_guide_views AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: app_guides; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.app_guides ENABLE ROW LEVEL SECURITY;

--
-- Name: app_guides app_guides_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY app_guides_admin ON public.app_guides TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: app_guides app_guides_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY app_guides_select ON public.app_guides FOR SELECT TO authenticated USING ((public.is_admin() OR for_employee));


--
-- Name: app_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.app_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: app_settings app_settings_admin_all; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY app_settings_admin_all ON public.app_settings USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: app_settings app_settings_admin_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY app_settings_admin_select ON public.app_settings FOR SELECT USING (public.is_admin());


--
-- Name: business_days; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.business_days ENABLE ROW LEVEL SECURITY;

--
-- Name: business_days business_days_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY business_days_admin ON public.business_days TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: business_hour_patterns; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.business_hour_patterns ENABLE ROW LEVEL SECURITY;

--
-- Name: business_hour_patterns business_hour_patterns_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY business_hour_patterns_admin ON public.business_hour_patterns TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: business_months; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.business_months ENABLE ROW LEVEL SECURITY;

--
-- Name: business_months business_months_admin_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY business_months_admin_read ON public.business_months FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: calendar_event_types; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.calendar_event_types ENABLE ROW LEVEL SECURITY;

--
-- Name: calendar_event_types calendar_event_types_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY calendar_event_types_admin ON public.calendar_event_types TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: calendar_events; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.calendar_events ENABLE ROW LEVEL SECURITY;

--
-- Name: calendar_events calendar_events_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY calendar_events_admin ON public.calendar_events TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: calendar_feeds; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.calendar_feeds ENABLE ROW LEVEL SECURITY;

--
-- Name: clock_events; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.clock_events ENABLE ROW LEVEL SECURITY;

--
-- Name: clock_events clock_events_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY clock_events_admin ON public.clock_events USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: clock_events clock_events_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY clock_events_hide_dummy ON public.clock_events AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: clock_events clock_events_insert_self; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY clock_events_insert_self ON public.clock_events FOR INSERT WITH CHECK ((employee_id = public.current_employee_id()));


--
-- Name: clock_events clock_events_select_self; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY clock_events_select_self ON public.clock_events FOR SELECT USING ((employee_id = public.current_employee_id()));


--
-- Name: device_enforce_test; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.device_enforce_test ENABLE ROW LEVEL SECURITY;

--
-- Name: device_handoffs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.device_handoffs ENABLE ROW LEVEL SECURITY;

--
-- Name: device_pair_codes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.device_pair_codes ENABLE ROW LEVEL SECURITY;

--
-- Name: device_sessions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.device_sessions ENABLE ROW LEVEL SECURITY;

--
-- Name: employee_profiles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.employee_profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: employee_profiles employee_profiles_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY employee_profiles_hide_dummy ON public.employee_profiles AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: employee_profiles employee_profiles_insert_self; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY employee_profiles_insert_self ON public.employee_profiles FOR INSERT TO authenticated WITH CHECK ((employee_id = public.current_employee_id()));


--
-- Name: employee_profiles employee_profiles_owner; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY employee_profiles_owner ON public.employee_profiles TO authenticated USING (public.is_owner()) WITH CHECK (public.is_owner());


--
-- Name: employee_profiles employee_profiles_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY employee_profiles_select ON public.employee_profiles FOR SELECT TO authenticated USING (((employee_id = public.current_employee_id()) OR public.is_owner()));


--
-- Name: employee_profiles employee_profiles_update_self; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY employee_profiles_update_self ON public.employee_profiles FOR UPDATE TO authenticated USING ((employee_id = public.current_employee_id())) WITH CHECK ((employee_id = public.current_employee_id()));


--
-- Name: employees; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.employees ENABLE ROW LEVEL SECURITY;

--
-- Name: employees employees_admin_all; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY employees_admin_all ON public.employees USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: employees employees_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY employees_hide_dummy ON public.employees AS RESTRICTIVE TO authenticated USING (((status <> 'dummy'::text) OR ( SELECT public.can_see_dummies() AS can_see_dummies))) WITH CHECK (((status <> 'dummy'::text) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: employees employees_select_self; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY employees_select_self ON public.employees FOR SELECT USING ((((auth_user_id = auth.uid()) AND public.device_session_ok()) OR public.is_admin()));


--
-- Name: expense_categories; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.expense_categories ENABLE ROW LEVEL SECURITY;

--
-- Name: expense_categories expense_categories_admin_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_categories_admin_insert ON public.expense_categories FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: expense_categories expense_categories_admin_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_categories_admin_update ON public.expense_categories FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: expense_categories expense_categories_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_categories_select ON public.expense_categories FOR SELECT TO authenticated USING (public.ops_is_staff());


--
-- Name: expense_entries; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.expense_entries ENABLE ROW LEVEL SECURITY;

--
-- Name: expense_entries expense_entries_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_entries_hide_dummy ON public.expense_entries AS RESTRICTIVE TO authenticated USING ((( SELECT public.can_see_dummies() AS can_see_dummies) OR (NOT (COALESCE((staff_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[])), false) OR COALESCE((advanced_by = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[])), false) OR COALESCE((created_by = ANY (( SELECT public.dummy_auth_ids() AS dummy_auth_ids)::uuid[])), false)))));


--
-- Name: expense_entries expense_entries_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_entries_insert ON public.expense_entries FOR INSERT TO authenticated WITH CHECK (public.ops_is_staff());


--
-- Name: expense_entries expense_entries_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_entries_select ON public.expense_entries FOR SELECT TO authenticated USING ((public.ops_is_staff() AND public.ops_can_view_expense(created_by, staff_id, advanced_by)));


--
-- Name: expense_entries expense_entries_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_entries_update ON public.expense_entries FOR UPDATE TO authenticated USING ((public.is_admin() OR (public.ops_is_staff() AND (status <> 'approved'::text) AND (deleted_at IS NULL) AND public.ops_can_view_expense(created_by, staff_id, advanced_by)))) WITH CHECK ((public.is_admin() OR (public.ops_is_staff() AND (status <> 'approved'::text) AND public.ops_can_view_expense(created_by, staff_id, advanced_by))));


--
-- Name: expense_history; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.expense_history ENABLE ROW LEVEL SECURITY;

--
-- Name: expense_history expense_history_admin_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_history_admin_select ON public.expense_history FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: expense_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.expense_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: expense_lines expense_lines_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_lines_delete ON public.expense_lines FOR DELETE TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.expense_entries e
  WHERE ((e.id = expense_lines.expense_id) AND (public.is_admin() OR (public.ops_is_staff() AND (e.status <> 'approved'::text) AND (e.deleted_at IS NULL)))))));


--
-- Name: expense_lines expense_lines_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_lines_insert ON public.expense_lines FOR INSERT TO authenticated WITH CHECK ((EXISTS ( SELECT 1
   FROM public.expense_entries e
  WHERE ((e.id = expense_lines.expense_id) AND (public.is_admin() OR (public.ops_is_staff() AND (e.status <> 'approved'::text) AND (e.deleted_at IS NULL)))))));


--
-- Name: expense_lines expense_lines_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_lines_select ON public.expense_lines FOR SELECT TO authenticated USING ((public.ops_is_staff() AND (EXISTS ( SELECT 1
   FROM public.expense_entries e
  WHERE (e.id = expense_lines.expense_id)))));


--
-- Name: expense_lines expense_lines_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_lines_update ON public.expense_lines FOR UPDATE TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.expense_entries e
  WHERE ((e.id = expense_lines.expense_id) AND (public.is_admin() OR (public.ops_is_staff() AND (e.status <> 'approved'::text) AND (e.deleted_at IS NULL))))))) WITH CHECK ((EXISTS ( SELECT 1
   FROM public.expense_entries e
  WHERE ((e.id = expense_lines.expense_id) AND (public.is_admin() OR (public.ops_is_staff() AND (e.status <> 'approved'::text) AND (e.deleted_at IS NULL)))))));


--
-- Name: expense_payment_methods; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.expense_payment_methods ENABLE ROW LEVEL SECURITY;

--
-- Name: expense_payment_methods expense_payment_methods_admin_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_payment_methods_admin_insert ON public.expense_payment_methods FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: expense_payment_methods expense_payment_methods_admin_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_payment_methods_admin_update ON public.expense_payment_methods FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: expense_payment_methods expense_payment_methods_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_payment_methods_select ON public.expense_payment_methods FOR SELECT TO authenticated USING (public.ops_is_staff());


--
-- Name: expense_receipts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.expense_receipts ENABLE ROW LEVEL SECURITY;

--
-- Name: expense_receipts expense_receipts_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_receipts_insert ON public.expense_receipts FOR INSERT TO authenticated WITH CHECK ((public.ops_is_staff() AND (EXISTS ( SELECT 1
   FROM public.expense_entries e
  WHERE ((e.id = expense_receipts.expense_id) AND (public.is_admin() OR ((e.status <> 'approved'::text) AND (e.deleted_at IS NULL))))))));


--
-- Name: expense_receipts expense_receipts_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_receipts_select ON public.expense_receipts FOR SELECT TO authenticated USING ((public.ops_is_staff() AND (EXISTS ( SELECT 1
   FROM public.expense_entries e
  WHERE (e.id = expense_receipts.expense_id)))));


--
-- Name: expense_receipts expense_receipts_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_receipts_update ON public.expense_receipts FOR UPDATE TO authenticated USING ((public.is_admin() OR (public.ops_is_staff() AND (deleted_at IS NULL) AND (EXISTS ( SELECT 1
   FROM public.expense_entries e
  WHERE ((e.id = expense_receipts.expense_id) AND (e.status <> 'approved'::text) AND (e.deleted_at IS NULL))))))) WITH CHECK ((public.is_admin() OR public.ops_is_staff()));


--
-- Name: expense_recurring; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.expense_recurring ENABLE ROW LEVEL SECURITY;

--
-- Name: expense_recurring expense_recurring_admin_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_recurring_admin_insert ON public.expense_recurring FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: expense_recurring expense_recurring_admin_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_recurring_admin_select ON public.expense_recurring FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: expense_recurring expense_recurring_admin_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_recurring_admin_update ON public.expense_recurring FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: expense_recurring expense_recurring_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_recurring_hide_dummy ON public.expense_recurring AS RESTRICTIVE TO authenticated USING ((( SELECT public.can_see_dummies() AS can_see_dummies) OR (NOT (COALESCE((staff_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[])), false) OR COALESCE((created_by = ANY (( SELECT public.dummy_auth_ids() AS dummy_auth_ids)::uuid[])), false)))));


--
-- Name: expense_recurring_runs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.expense_recurring_runs ENABLE ROW LEVEL SECURITY;

--
-- Name: expense_recurring_runs expense_recurring_runs_admin_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_recurring_runs_admin_select ON public.expense_recurring_runs FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: expense_tax_rates; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.expense_tax_rates ENABLE ROW LEVEL SECURITY;

--
-- Name: expense_tax_rates expense_tax_rates_admin_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_tax_rates_admin_delete ON public.expense_tax_rates FOR DELETE TO authenticated USING (public.is_admin());


--
-- Name: expense_tax_rates expense_tax_rates_admin_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_tax_rates_admin_insert ON public.expense_tax_rates FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: expense_tax_rates expense_tax_rates_admin_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_tax_rates_admin_update ON public.expense_tax_rates FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: expense_tax_rates expense_tax_rates_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY expense_tax_rates_select ON public.expense_tax_rates FOR SELECT TO authenticated USING (public.ops_is_staff());


--
-- Name: jp_holiday_sync; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.jp_holiday_sync ENABLE ROW LEVEL SECURITY;

--
-- Name: jp_holiday_sync jp_holiday_sync_admin_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY jp_holiday_sync_admin_read ON public.jp_holiday_sync FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: jp_holidays; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.jp_holidays ENABLE ROW LEVEL SECURITY;

--
-- Name: jp_holidays jp_holidays_admin_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY jp_holidays_admin_read ON public.jp_holidays FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: lunch_allowance_rates; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lunch_allowance_rates ENABLE ROW LEVEL SECURITY;

--
-- Name: lunch_allowance_rates lunch_allowance_rates_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lunch_allowance_rates_admin ON public.lunch_allowance_rates USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: lunch_allowance_rates lunch_allowance_rates_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lunch_allowance_rates_hide_dummy ON public.lunch_allowance_rates AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: lunch_allowance_rates lunch_allowance_rates_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lunch_allowance_rates_select ON public.lunch_allowance_rates FOR SELECT USING (((employee_id = public.current_employee_id()) OR public.is_admin()));


--
-- Name: notifications; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;

--
-- Name: notifications notifications_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY notifications_admin ON public.notifications USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: notifications notifications_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY notifications_hide_dummy ON public.notifications AS RESTRICTIVE TO authenticated USING (((recipient_id IS NULL) OR (NOT (recipient_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: notifications notifications_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY notifications_select ON public.notifications FOR SELECT USING (((recipient_id = public.current_employee_id()) OR (recipient_id IS NULL) OR public.is_admin()));


--
-- Name: ops_activity_logs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ops_activity_logs ENABLE ROW LEVEL SECURITY;

--
-- Name: ops_activity_logs ops_activity_logs_admin_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ops_activity_logs_admin_select ON public.ops_activity_logs FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: ops_activity_logs ops_activity_logs_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ops_activity_logs_hide_dummy ON public.ops_activity_logs AS RESTRICTIVE TO authenticated USING (((user_id IS NULL) OR (NOT (user_id = ANY (( SELECT public.dummy_auth_ids() AS dummy_auth_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: ops_guide_views; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ops_guide_views ENABLE ROW LEVEL SECURITY;

--
-- Name: ops_guide_views ops_guide_views_admin_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ops_guide_views_admin_select ON public.ops_guide_views FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: ops_guide_views ops_guide_views_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ops_guide_views_hide_dummy ON public.ops_guide_views AS RESTRICTIVE TO authenticated USING (((user_id IS NULL) OR (NOT (user_id = ANY (( SELECT public.dummy_auth_ids() AS dummy_auth_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: ops_guides; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ops_guides ENABLE ROW LEVEL SECURITY;

--
-- Name: ops_guides ops_guides_admin_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ops_guides_admin_delete ON public.ops_guides FOR DELETE TO authenticated USING (public.is_admin());


--
-- Name: ops_guides ops_guides_admin_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ops_guides_admin_insert ON public.ops_guides FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: ops_guides ops_guides_admin_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ops_guides_admin_update ON public.ops_guides FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: ops_guides ops_guides_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ops_guides_select ON public.ops_guides FOR SELECT TO authenticated USING ((public.is_admin() OR (for_staff AND public.ops_is_staff())));


--
-- Name: ops_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ops_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: ops_settings ops_settings_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ops_settings_select ON public.ops_settings FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: ops_settings ops_settings_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ops_settings_update ON public.ops_settings FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: ops_shared_accounts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ops_shared_accounts ENABLE ROW LEVEL SECURITY;

--
-- Name: ops_shared_accounts ops_shared_accounts_admin_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ops_shared_accounts_admin_delete ON public.ops_shared_accounts FOR DELETE TO authenticated USING (public.is_admin());


--
-- Name: ops_shared_accounts ops_shared_accounts_admin_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ops_shared_accounts_admin_insert ON public.ops_shared_accounts FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: ops_shared_accounts ops_shared_accounts_admin_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ops_shared_accounts_admin_update ON public.ops_shared_accounts FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: ops_shared_accounts ops_shared_accounts_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ops_shared_accounts_select ON public.ops_shared_accounts FOR SELECT USING ((public.is_admin() OR ((auth_user_id = auth.uid()) AND public.device_session_ok())));


--
-- Name: pay_periods; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.pay_periods ENABLE ROW LEVEL SECURITY;

--
-- Name: pay_periods pay_periods_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY pay_periods_admin ON public.pay_periods USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: pay_periods pay_periods_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY pay_periods_select ON public.pay_periods FOR SELECT USING (true);


--
-- Name: payslips; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.payslips ENABLE ROW LEVEL SECURITY;

--
-- Name: payslips payslips_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY payslips_admin ON public.payslips USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: payslips payslips_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY payslips_hide_dummy ON public.payslips AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: payslips payslips_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY payslips_select ON public.payslips FOR SELECT USING (((employee_id = public.current_employee_id()) OR public.is_admin()));


--
-- Name: punch_alerts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.punch_alerts ENABLE ROW LEVEL SECURITY;

--
-- Name: punch_alerts punch_alerts_admin_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY punch_alerts_admin_read ON public.punch_alerts FOR SELECT USING (public.is_admin());


--
-- Name: punch_alerts punch_alerts_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY punch_alerts_hide_dummy ON public.punch_alerts AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: push_subscriptions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.push_subscriptions ENABLE ROW LEVEL SECURITY;

--
-- Name: push_subscriptions push_subscriptions_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY push_subscriptions_hide_dummy ON public.push_subscriptions AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: push_subscriptions push_subscriptions_self; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY push_subscriptions_self ON public.push_subscriptions USING ((employee_id = public.current_employee_id())) WITH CHECK ((employee_id = public.current_employee_id()));


--
-- Name: shift_assignments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.shift_assignments ENABLE ROW LEVEL SECURITY;

--
-- Name: shift_assignments shift_assignments_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_assignments_admin ON public.shift_assignments USING ((public.is_admin() AND (NOT public.is_shift_locked(employee_id, work_date)))) WITH CHECK ((public.is_admin() AND (NOT public.is_shift_locked(employee_id, work_date))));


--
-- Name: shift_assignments shift_assignments_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_assignments_hide_dummy ON public.shift_assignments AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: shift_assignments shift_assignments_leader; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_assignments_leader ON public.shift_assignments USING ((public.is_leader() AND public.is_shift_member(employee_id) AND ((employee_id = public.current_employee_id()) OR (NOT public.is_shift_locked(employee_id, work_date))))) WITH CHECK ((public.is_leader() AND public.is_shift_member(employee_id) AND ((employee_id = public.current_employee_id()) OR (NOT public.is_shift_locked(employee_id, work_date)))));


--
-- Name: shift_assignments shift_assignments_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_assignments_select ON public.shift_assignments FOR SELECT USING (true);


--
-- Name: shift_assignments shift_assignments_self_draft_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_assignments_self_draft_delete ON public.shift_assignments FOR DELETE USING (((employee_id = public.current_employee_id()) AND public.is_shift_draft(work_date)));


--
-- Name: shift_assignments shift_assignments_self_draft_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_assignments_self_draft_insert ON public.shift_assignments FOR INSERT WITH CHECK (((employee_id = public.current_employee_id()) AND public.is_shift_draft(work_date)));


--
-- Name: shift_assignments shift_assignments_self_draft_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_assignments_self_draft_update ON public.shift_assignments FOR UPDATE USING (((employee_id = public.current_employee_id()) AND public.is_shift_draft(work_date))) WITH CHECK (((employee_id = public.current_employee_id()) AND public.is_shift_draft(work_date)));


--
-- Name: shift_change_notices; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.shift_change_notices ENABLE ROW LEVEL SECURITY;

--
-- Name: shift_change_notices shift_change_notices_admin_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_change_notices_admin_read ON public.shift_change_notices FOR SELECT USING (public.is_admin());


--
-- Name: shift_change_notices shift_change_notices_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_change_notices_hide_dummy ON public.shift_change_notices AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: shift_locks; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.shift_locks ENABLE ROW LEVEL SECURITY;

--
-- Name: shift_locks shift_locks_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_locks_hide_dummy ON public.shift_locks AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: shift_locks shift_locks_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_locks_select ON public.shift_locks FOR SELECT USING ((auth.uid() IS NOT NULL));


--
-- Name: shift_locks shift_locks_self_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_locks_self_delete ON public.shift_locks FOR DELETE USING ((employee_id = public.current_employee_id()));


--
-- Name: shift_locks shift_locks_self_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_locks_self_insert ON public.shift_locks FOR INSERT WITH CHECK ((employee_id = public.current_employee_id()));


--
-- Name: shift_modes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.shift_modes ENABLE ROW LEVEL SECURITY;

--
-- Name: shift_modes shift_modes_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_modes_admin ON public.shift_modes USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: shift_modes shift_modes_leader_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_modes_leader_insert ON public.shift_modes FOR INSERT WITH CHECK (public.is_leader());


--
-- Name: shift_modes shift_modes_leader_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_modes_leader_update ON public.shift_modes FOR UPDATE USING (public.is_leader()) WITH CHECK (public.is_leader());


--
-- Name: shift_modes shift_modes_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_modes_select ON public.shift_modes FOR SELECT USING ((auth.uid() IS NOT NULL));


--
-- Name: shift_reminder_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.shift_reminder_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: shift_reminder_settings shift_reminder_settings_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_reminder_settings_hide_dummy ON public.shift_reminder_settings AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: shift_reminder_settings shift_reminder_settings_self; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_reminder_settings_self ON public.shift_reminder_settings USING ((employee_id = public.current_employee_id())) WITH CHECK ((employee_id = public.current_employee_id()));


--
-- Name: shift_reminders; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.shift_reminders ENABLE ROW LEVEL SECURITY;

--
-- Name: shift_reminders shift_reminders_admin_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_reminders_admin_read ON public.shift_reminders FOR SELECT USING (public.is_admin());


--
-- Name: shift_reminders shift_reminders_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY shift_reminders_hide_dummy ON public.shift_reminders AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: tax_reports; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.tax_reports ENABLE ROW LEVEL SECURITY;

--
-- Name: tax_reports tax_reports_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tax_reports_admin ON public.tax_reports USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: tax_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.tax_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: tax_settings tax_settings_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tax_settings_admin ON public.tax_settings USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: tax_settings tax_settings_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tax_settings_hide_dummy ON public.tax_settings AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: tax_settings tax_settings_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tax_settings_select ON public.tax_settings FOR SELECT USING (((employee_id = public.current_employee_id()) OR public.is_admin()));


--
-- Name: withholding_tax_table tax_table_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tax_table_admin ON public.withholding_tax_table USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: withholding_tax_table tax_table_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tax_table_select ON public.withholding_tax_table FOR SELECT USING (true);


--
-- Name: trusted_devices; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.trusted_devices ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_activity_logs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_activity_logs ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_age_groups; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_age_groups ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_age_groups visit_age_groups_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_age_groups_insert ON public.visit_age_groups FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: visit_age_groups visit_age_groups_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_age_groups_select ON public.visit_age_groups FOR SELECT TO authenticated USING (public.visit_is_staff());


--
-- Name: visit_age_groups visit_age_groups_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_age_groups_update ON public.visit_age_groups FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: visit_crypto_keys; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_crypto_keys ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_crypto_keys visit_crypto_keys_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_crypto_keys_insert ON public.visit_crypto_keys FOR INSERT TO authenticated WITH CHECK (public.is_owner());


--
-- Name: visit_crypto_keys visit_crypto_keys_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_crypto_keys_select ON public.visit_crypto_keys FOR SELECT TO authenticated USING (public.visit_is_staff());


--
-- Name: visit_crypto_keys visit_crypto_keys_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_crypto_keys_update ON public.visit_crypto_keys FOR UPDATE TO authenticated USING (public.is_owner()) WITH CHECK (public.is_owner());


--
-- Name: visit_entries; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_entries ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_entries visit_entries_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_entries_select ON public.visit_entries FOR SELECT TO authenticated USING (public.visit_can_view());


--
-- Name: visit_feedback; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_feedback ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_feedback_categories; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_feedback_categories ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_feedback_categories visit_feedback_categories_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_feedback_categories_insert ON public.visit_feedback_categories FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: visit_feedback_categories visit_feedback_categories_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_feedback_categories_select ON public.visit_feedback_categories FOR SELECT TO authenticated USING (public.visit_is_staff());


--
-- Name: visit_feedback_categories visit_feedback_categories_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_feedback_categories_update ON public.visit_feedback_categories FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: visit_feedback visit_feedback_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_feedback_select ON public.visit_feedback FOR SELECT TO authenticated USING (public.visit_can_view());


--
-- Name: visit_guide_views; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_guide_views ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_guide_views visit_guide_views_admin_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_guide_views_admin_select ON public.visit_guide_views FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: visit_guide_views visit_guide_views_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_guide_views_hide_dummy ON public.visit_guide_views AS RESTRICTIVE TO authenticated USING (((NOT (user_id = ANY (( SELECT public.dummy_auth_ids() AS dummy_auth_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: visit_guides; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_guides ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_guides visit_guides_admin_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_guides_admin_delete ON public.visit_guides FOR DELETE TO authenticated USING (public.is_admin());


--
-- Name: visit_guides visit_guides_admin_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_guides_admin_insert ON public.visit_guides FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: visit_guides visit_guides_admin_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_guides_admin_update ON public.visit_guides FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: visit_guides visit_guides_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_guides_select ON public.visit_guides FOR SELECT TO authenticated USING ((public.is_admin() OR (for_admin AND (public.visit_my_role() = ANY (ARRAY['owner'::text, 'viewer'::text, 'masked'::text]))) OR (for_staff AND public.visit_is_staff())));


--
-- Name: visit_notify_log; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_notify_log ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_notify_state; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_notify_state ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_push_subscriptions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_push_subscriptions ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_push_subscriptions visit_push_subscriptions_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_push_subscriptions_hide_dummy ON public.visit_push_subscriptions AS RESTRICTIVE TO authenticated USING ((public.can_see_dummies() OR (NOT (employee_id = ANY (public.dummy_employee_ids())))));


--
-- Name: visit_push_subscriptions visit_push_subscriptions_self; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_push_subscriptions_self ON public.visit_push_subscriptions TO authenticated USING ((employee_id = public.current_employee_id())) WITH CHECK ((employee_id = public.current_employee_id()));


--
-- Name: visit_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_settings visit_settings_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_settings_select ON public.visit_settings FOR SELECT TO authenticated USING (public.visit_is_staff());


--
-- Name: visit_settings visit_settings_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_settings_update ON public.visit_settings FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: visit_traits; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_traits ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_traits2; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_traits2 ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_traits2 visit_traits2_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_traits2_insert ON public.visit_traits2 FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: visit_traits2 visit_traits2_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_traits2_select ON public.visit_traits2 FOR SELECT TO authenticated USING (public.visit_is_staff());


--
-- Name: visit_traits2 visit_traits2_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_traits2_update ON public.visit_traits2 FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: visit_traits visit_traits_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_traits_insert ON public.visit_traits FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: visit_traits visit_traits_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_traits_select ON public.visit_traits FOR SELECT TO authenticated USING (public.visit_is_staff());


--
-- Name: visit_traits visit_traits_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY visit_traits_update ON public.visit_traits FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: visit_weather_hourly; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_weather_hourly ENABLE ROW LEVEL SECURITY;

--
-- Name: visit_weather_requests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.visit_weather_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: wage_rates; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.wage_rates ENABLE ROW LEVEL SECURITY;

--
-- Name: wage_rates wage_rates_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY wage_rates_admin ON public.wage_rates USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: wage_rates wage_rates_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY wage_rates_hide_dummy ON public.wage_rates AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: wage_rates wage_rates_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY wage_rates_select ON public.wage_rates FOR SELECT USING (((employee_id = public.current_employee_id()) OR public.is_admin()));


--
-- Name: withholding_tax_table; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.withholding_tax_table ENABLE ROW LEVEL SECURITY;

--
-- Name: work_entries; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.work_entries ENABLE ROW LEVEL SECURITY;

--
-- Name: work_entries work_entries_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY work_entries_admin ON public.work_entries USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: work_entries work_entries_delete_self; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY work_entries_delete_self ON public.work_entries FOR DELETE USING (((employee_id = public.current_employee_id()) AND public.is_period_open(work_date)));


--
-- Name: work_entries work_entries_hide_dummy; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY work_entries_hide_dummy ON public.work_entries AS RESTRICTIVE TO authenticated USING (((employee_id IS NULL) OR (NOT (employee_id = ANY (( SELECT public.dummy_employee_ids() AS dummy_employee_ids)::uuid[]))) OR ( SELECT public.can_see_dummies() AS can_see_dummies)));


--
-- Name: work_entries work_entries_insert_self; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY work_entries_insert_self ON public.work_entries FOR INSERT WITH CHECK (((employee_id = public.current_employee_id()) AND public.is_period_open(work_date)));


--
-- Name: work_entries work_entries_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY work_entries_select ON public.work_entries FOR SELECT USING (((employee_id = public.current_employee_id()) OR public.is_admin()));


--
-- Name: work_entries work_entries_update_self; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY work_entries_update_self ON public.work_entries FOR UPDATE USING (((employee_id = public.current_employee_id()) AND public.is_period_open(work_date))) WITH CHECK (((employee_id = public.current_employee_id()) AND public.is_period_open(work_date)));


--
-- Name: work_time_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.work_time_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: work_time_settings work_time_settings_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY work_time_settings_admin ON public.work_time_settings TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: work_time_settings work_time_settings_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY work_time_settings_select ON public.work_time_settings FOR SELECT TO authenticated USING (true);


--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA public TO postgres;
GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;


--
-- Name: FUNCTION app_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.app_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION public.app_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric) TO authenticated;
GRANT ALL ON FUNCTION public.app_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric) TO service_role;


--
-- Name: FUNCTION app_guide_view_start(p_guide_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.app_guide_view_start(p_guide_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.app_guide_view_start(p_guide_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.app_guide_view_start(p_guide_id uuid) TO service_role;


--
-- Name: FUNCTION apply_jp_holidays_sync(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.apply_jp_holidays_sync() FROM PUBLIC;
GRANT ALL ON FUNCTION public.apply_jp_holidays_sync() TO service_role;


--
-- Name: FUNCTION business_day_type(p_date date); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.business_day_type(p_date date) TO anon;
GRANT ALL ON FUNCTION public.business_day_type(p_date date) TO authenticated;
GRANT ALL ON FUNCTION public.business_day_type(p_date date) TO service_role;


--
-- Name: FUNCTION calendar_feed(p_token text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.calendar_feed(p_token text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.calendar_feed(p_token text) TO anon;
GRANT ALL ON FUNCTION public.calendar_feed(p_token text) TO authenticated;
GRANT ALL ON FUNCTION public.calendar_feed(p_token text) TO service_role;


--
-- Name: FUNCTION can_see_dummies(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_see_dummies() FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_see_dummies() TO authenticated;
GRANT ALL ON FUNCTION public.can_see_dummies() TO service_role;


--
-- Name: FUNCTION collect_punch_alerts(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.collect_punch_alerts() FROM PUBLIC;
GRANT ALL ON FUNCTION public.collect_punch_alerts() TO anon;
GRANT ALL ON FUNCTION public.collect_punch_alerts() TO authenticated;
GRANT ALL ON FUNCTION public.collect_punch_alerts() TO service_role;


--
-- Name: FUNCTION collect_shift_change_notices(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.collect_shift_change_notices() FROM PUBLIC;
GRANT ALL ON FUNCTION public.collect_shift_change_notices() TO anon;
GRANT ALL ON FUNCTION public.collect_shift_change_notices() TO authenticated;
GRANT ALL ON FUNCTION public.collect_shift_change_notices() TO service_role;


--
-- Name: FUNCTION collect_shift_reminders(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.collect_shift_reminders() FROM PUBLIC;
GRANT ALL ON FUNCTION public.collect_shift_reminders() TO anon;
GRANT ALL ON FUNCTION public.collect_shift_reminders() TO authenticated;
GRANT ALL ON FUNCTION public.collect_shift_reminders() TO service_role;


--
-- Name: FUNCTION count_employee_work_entries(p_employee_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.count_employee_work_entries(p_employee_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.count_employee_work_entries(p_employee_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.count_employee_work_entries(p_employee_id uuid) TO service_role;


--
-- Name: FUNCTION create_business_month_if_due(p_today date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.create_business_month_if_due(p_today date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.create_business_month_if_due(p_today date) TO service_role;


--
-- Name: FUNCTION current_employee_id(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.current_employee_id() FROM PUBLIC;
GRANT ALL ON FUNCTION public.current_employee_id() TO authenticated;
GRANT ALL ON FUNCTION public.current_employee_id() TO service_role;


--
-- Name: FUNCTION delete_employee(p_employee_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_employee(p_employee_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_employee(p_employee_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.delete_employee(p_employee_id uuid) TO service_role;


--
-- Name: FUNCTION delete_hours_version(p_from date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_hours_version(p_from date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_hours_version(p_from date) TO authenticated;
GRANT ALL ON FUNCTION public.delete_hours_version(p_from date) TO service_role;


--
-- Name: FUNCTION device_approve(p_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_approve(p_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_approve(p_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.device_approve(p_id uuid) TO service_role;


--
-- Name: FUNCTION device_approve_current(p_how text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_approve_current(p_how text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_approve_current(p_how text) TO service_role;


--
-- Name: FUNCTION device_enforce_test_list(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_enforce_test_list() FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_enforce_test_list() TO authenticated;
GRANT ALL ON FUNCTION public.device_enforce_test_list() TO service_role;


--
-- Name: FUNCTION device_enforced(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_enforced() FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_enforced() TO authenticated;
GRANT ALL ON FUNCTION public.device_enforced() TO service_role;


--
-- Name: FUNCTION device_handoff_create(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_handoff_create() FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_handoff_create() TO authenticated;
GRANT ALL ON FUNCTION public.device_handoff_create() TO service_role;


--
-- Name: FUNCTION device_handoff_redeem(p_token text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_handoff_redeem(p_token text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_handoff_redeem(p_token text) TO authenticated;
GRANT ALL ON FUNCTION public.device_handoff_redeem(p_token text) TO service_role;


--
-- Name: FUNCTION device_list(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_list() FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_list() TO authenticated;
GRANT ALL ON FUNCTION public.device_list() TO service_role;


--
-- Name: FUNCTION device_my_status(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_my_status() FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_my_status() TO authenticated;
GRANT ALL ON FUNCTION public.device_my_status() TO service_role;


--
-- Name: FUNCTION device_notify_pending(p_device_id uuid, p_kind text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_notify_pending(p_device_id uuid, p_kind text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_notify_pending(p_device_id uuid, p_kind text) TO service_role;


--
-- Name: FUNCTION device_pair_code_create(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_pair_code_create() FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_pair_code_create() TO authenticated;
GRANT ALL ON FUNCTION public.device_pair_code_create() TO service_role;


--
-- Name: FUNCTION device_pair_code_redeem(p_code text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_pair_code_redeem(p_code text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_pair_code_redeem(p_code text) TO authenticated;
GRANT ALL ON FUNCTION public.device_pair_code_redeem(p_code text) TO service_role;


--
-- Name: FUNCTION device_register(p_token text, p_app text, p_label text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_register(p_token text, p_app text, p_label text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_register(p_token text, p_app text, p_label text) TO authenticated;
GRANT ALL ON FUNCTION public.device_register(p_token text, p_app text, p_label text) TO service_role;


--
-- Name: FUNCTION device_revoke(p_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_revoke(p_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_revoke(p_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.device_revoke(p_id uuid) TO service_role;


--
-- Name: FUNCTION device_session_ok(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_session_ok() FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_session_ok() TO authenticated;
GRANT ALL ON FUNCTION public.device_session_ok() TO service_role;


--
-- Name: FUNCTION device_test_grace_minutes(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.device_test_grace_minutes() FROM PUBLIC;
GRANT ALL ON FUNCTION public.device_test_grace_minutes() TO service_role;


--
-- Name: FUNCTION dummy_auth_ids(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dummy_auth_ids() FROM PUBLIC;
GRANT ALL ON FUNCTION public.dummy_auth_ids() TO authenticated;
GRANT ALL ON FUNCTION public.dummy_auth_ids() TO service_role;


--
-- Name: FUNCTION dummy_employee_ids(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dummy_employee_ids() FROM PUBLIC;
GRANT ALL ON FUNCTION public.dummy_employee_ids() TO authenticated;
GRANT ALL ON FUNCTION public.dummy_employee_ids() TO service_role;


--
-- Name: FUNCTION email_registered(p_email text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.email_registered(p_email text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.email_registered(p_email text) TO anon;
GRANT ALL ON FUNCTION public.email_registered(p_email text) TO authenticated;
GRANT ALL ON FUNCTION public.email_registered(p_email text) TO service_role;


--
-- Name: FUNCTION employee_profiles_for_admin(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.employee_profiles_for_admin() FROM PUBLIC;
GRANT ALL ON FUNCTION public.employee_profiles_for_admin() TO authenticated;
GRANT ALL ON FUNCTION public.employee_profiles_for_admin() TO service_role;


--
-- Name: FUNCTION expense_categories_log_master(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_categories_log_master() FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_categories_log_master() TO service_role;


--
-- Name: FUNCTION expense_categories_stamp(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.expense_categories_stamp() TO anon;
GRANT ALL ON FUNCTION public.expense_categories_stamp() TO authenticated;
GRANT ALL ON FUNCTION public.expense_categories_stamp() TO service_role;


--
-- Name: FUNCTION expense_entries_guard(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_entries_guard() FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_entries_guard() TO service_role;


--
-- Name: FUNCTION expense_entries_log_history(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_entries_log_history() FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_entries_log_history() TO service_role;


--
-- Name: FUNCTION expense_entries_payroll_guard(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_entries_payroll_guard() FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_entries_payroll_guard() TO service_role;


--
-- Name: FUNCTION expense_entries_slip_no(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_entries_slip_no() FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_entries_slip_no() TO service_role;


--
-- Name: FUNCTION expense_entries_verify_lines(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_entries_verify_lines() FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_entries_verify_lines() TO service_role;


--
-- Name: FUNCTION expense_lines_verify(p_expense_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_lines_verify(p_expense_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_lines_verify(p_expense_id uuid) TO service_role;


--
-- Name: FUNCTION expense_lines_verify_entry(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_lines_verify_entry() FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_lines_verify_entry() TO service_role;


--
-- Name: FUNCTION expense_master_action(p_op text, p_was_active boolean, p_is_active boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_master_action(p_op text, p_was_active boolean, p_is_active boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_master_action(p_op text, p_was_active boolean, p_is_active boolean) TO service_role;


--
-- Name: FUNCTION expense_master_log(p_action text, p_title text, p_labels text[], p_old text[], p_new text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_master_log(p_action text, p_title text, p_labels text[], p_old text[], p_new text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_master_log(p_action text, p_title text, p_labels text[], p_old text[], p_new text[]) TO service_role;


--
-- Name: FUNCTION expense_payroll_attach(p_period_id uuid, p_employee_ids uuid[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_payroll_attach(p_period_id uuid, p_employee_ids uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_payroll_attach(p_period_id uuid, p_employee_ids uuid[]) TO authenticated;
GRANT ALL ON FUNCTION public.expense_payroll_attach(p_period_id uuid, p_employee_ids uuid[]) TO service_role;


--
-- Name: FUNCTION expense_payroll_detach(p_period_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_payroll_detach(p_period_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_payroll_detach(p_period_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.expense_payroll_detach(p_period_id uuid) TO service_role;


--
-- Name: FUNCTION expense_payroll_mark_paid(p_period_id uuid, p_paid_on date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_payroll_mark_paid(p_period_id uuid, p_paid_on date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_payroll_mark_paid(p_period_id uuid, p_paid_on date) TO authenticated;
GRANT ALL ON FUNCTION public.expense_payroll_mark_paid(p_period_id uuid, p_paid_on date) TO service_role;


--
-- Name: FUNCTION expense_receipt_retention_cutoff(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_receipt_retention_cutoff() FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_receipt_retention_cutoff() TO service_role;


--
-- Name: FUNCTION expense_receipts_guard(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_receipts_guard() FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_receipts_guard() TO service_role;


--
-- Name: FUNCTION expense_receipts_mark_purged(p_paths text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_receipts_mark_purged(p_paths text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_receipts_mark_purged(p_paths text[]) TO service_role;


--
-- Name: FUNCTION expense_receipts_purge_targets(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_receipts_purge_targets() FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_receipts_purge_targets() TO service_role;


--
-- Name: FUNCTION expense_recurring_generate(p_today date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_recurring_generate(p_today date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_recurring_generate(p_today date) TO service_role;


--
-- Name: FUNCTION expense_recurring_guard(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_recurring_guard() FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_recurring_guard() TO service_role;


--
-- Name: FUNCTION expense_recurring_log_master(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_recurring_log_master() FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_recurring_log_master() TO service_role;


--
-- Name: TABLE expense_recurring; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,REFERENCES,TRIGGER,MAINTAIN,UPDATE ON TABLE public.expense_recurring TO authenticated;
GRANT ALL ON TABLE public.expense_recurring TO service_role;


--
-- Name: FUNCTION expense_recurring_master_values(r public.expense_recurring); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_recurring_master_values(r public.expense_recurring) FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_recurring_master_values(r public.expense_recurring) TO service_role;


--
-- Name: FUNCTION expense_save(p_id uuid, p_entry jsonb, p_lines jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_save(p_id uuid, p_entry jsonb, p_lines jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_save(p_id uuid, p_entry jsonb, p_lines jsonb) TO authenticated;
GRANT ALL ON FUNCTION public.expense_save(p_id uuid, p_entry jsonb, p_lines jsonb) TO service_role;


--
-- Name: FUNCTION expense_tax_rates_log_master(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_tax_rates_log_master() FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_tax_rates_log_master() TO service_role;


--
-- Name: FUNCTION expense_tax_rates_on(p_date date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.expense_tax_rates_on(p_date date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.expense_tax_rates_on(p_date date) TO authenticated;
GRANT ALL ON FUNCTION public.expense_tax_rates_on(p_date date) TO service_role;


--
-- Name: FUNCTION generate_business_month(p_ym date, p_regenerate boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.generate_business_month(p_ym date, p_regenerate boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.generate_business_month(p_ym date, p_regenerate boolean) TO authenticated;
GRANT ALL ON FUNCTION public.generate_business_month(p_ym date, p_regenerate boolean) TO service_role;


--
-- Name: FUNCTION get_break_settings(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_break_settings() FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_break_settings() TO anon;
GRANT ALL ON FUNCTION public.get_break_settings() TO authenticated;
GRANT ALL ON FUNCTION public.get_break_settings() TO service_role;


--
-- Name: FUNCTION get_clock_settings(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_clock_settings() FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_clock_settings() TO authenticated;
GRANT ALL ON FUNCTION public.get_clock_settings() TO service_role;


--
-- Name: FUNCTION get_contact_settings(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_contact_settings() FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_contact_settings() TO anon;
GRANT ALL ON FUNCTION public.get_contact_settings() TO authenticated;
GRANT ALL ON FUNCTION public.get_contact_settings() TO service_role;


--
-- Name: FUNCTION get_employee_names(p_ids uuid[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_employee_names(p_ids uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_employee_names(p_ids uuid[]) TO anon;
GRANT ALL ON FUNCTION public.get_employee_names(p_ids uuid[]) TO authenticated;
GRANT ALL ON FUNCTION public.get_employee_names(p_ids uuid[]) TO service_role;


--
-- Name: FUNCTION get_shift_roster(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_shift_roster() FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_shift_roster() TO authenticated;
GRANT ALL ON FUNCTION public.get_shift_roster() TO service_role;


--
-- Name: FUNCTION get_shift_settings(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_shift_settings() FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_shift_settings() TO authenticated;
GRANT ALL ON FUNCTION public.get_shift_settings() TO service_role;


--
-- Name: FUNCTION get_shift_status(p_start date, p_end date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_shift_status(p_start date, p_end date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_shift_status(p_start date, p_end date) TO anon;
GRANT ALL ON FUNCTION public.get_shift_status(p_start date, p_end date) TO authenticated;
GRANT ALL ON FUNCTION public.get_shift_status(p_start date, p_end date) TO service_role;


--
-- Name: FUNCTION get_timesheet_lock(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_timesheet_lock() FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_timesheet_lock() TO anon;
GRANT ALL ON FUNCTION public.get_timesheet_lock() TO authenticated;
GRANT ALL ON FUNCTION public.get_timesheet_lock() TO service_role;


--
-- Name: FUNCTION get_work_rules_meta(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.get_work_rules_meta() FROM PUBLIC;
GRANT ALL ON FUNCTION public.get_work_rules_meta() TO anon;
GRANT ALL ON FUNCTION public.get_work_rules_meta() TO authenticated;
GRANT ALL ON FUNCTION public.get_work_rules_meta() TO service_role;


--
-- Name: FUNCTION guard_employee_owner(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.guard_employee_owner() TO anon;
GRANT ALL ON FUNCTION public.guard_employee_owner() TO authenticated;
GRANT ALL ON FUNCTION public.guard_employee_owner() TO service_role;


--
-- Name: FUNCTION is_admin(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.is_admin() FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_admin() TO authenticated;
GRANT ALL ON FUNCTION public.is_admin() TO service_role;


--
-- Name: FUNCTION is_leader(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.is_leader() TO anon;
GRANT ALL ON FUNCTION public.is_leader() TO authenticated;
GRANT ALL ON FUNCTION public.is_leader() TO service_role;


--
-- Name: FUNCTION is_overnight_day(p_date date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.is_overnight_day(p_date date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_overnight_day(p_date date) TO authenticated;
GRANT ALL ON FUNCTION public.is_overnight_day(p_date date) TO service_role;


--
-- Name: FUNCTION is_owner(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.is_owner() FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_owner() TO authenticated;
GRANT ALL ON FUNCTION public.is_owner() TO service_role;


--
-- Name: FUNCTION is_period_open(d date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.is_period_open(d date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_period_open(d date) TO authenticated;
GRANT ALL ON FUNCTION public.is_period_open(d date) TO service_role;


--
-- Name: FUNCTION is_shift_draft(d date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.is_shift_draft(d date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_shift_draft(d date) TO anon;
GRANT ALL ON FUNCTION public.is_shift_draft(d date) TO authenticated;
GRANT ALL ON FUNCTION public.is_shift_draft(d date) TO service_role;


--
-- Name: FUNCTION is_shift_locked(p_employee_id uuid, d date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.is_shift_locked(p_employee_id uuid, d date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_shift_locked(p_employee_id uuid, d date) TO anon;
GRANT ALL ON FUNCTION public.is_shift_locked(p_employee_id uuid, d date) TO authenticated;
GRANT ALL ON FUNCTION public.is_shift_locked(p_employee_id uuid, d date) TO service_role;


--
-- Name: FUNCTION is_shift_member(p_employee_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.is_shift_member(p_employee_id uuid) TO anon;
GRANT ALL ON FUNCTION public.is_shift_member(p_employee_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.is_shift_member(p_employee_id uuid) TO service_role;


--
-- Name: FUNCTION link_employee_account(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.link_employee_account() FROM PUBLIC;
GRANT ALL ON FUNCTION public.link_employee_account() TO authenticated;
GRANT ALL ON FUNCTION public.link_employee_account() TO service_role;


--
-- Name: FUNCTION log_activity(p_action text, p_detail text, p_source text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.log_activity(p_action text, p_detail text, p_source text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.log_activity(p_action text, p_detail text, p_source text) TO anon;
GRANT ALL ON FUNCTION public.log_activity(p_action text, p_detail text, p_source text) TO authenticated;
GRANT ALL ON FUNCTION public.log_activity(p_action text, p_detail text, p_source text) TO service_role;


--
-- Name: FUNCTION login_employee_status(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.login_employee_status() FROM PUBLIC;
GRANT ALL ON FUNCTION public.login_employee_status() TO authenticated;
GRANT ALL ON FUNCTION public.login_employee_status() TO service_role;


--
-- Name: FUNCTION mask_personal(p text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.mask_personal(p text) TO anon;
GRANT ALL ON FUNCTION public.mask_personal(p text) TO authenticated;
GRANT ALL ON FUNCTION public.mask_personal(p text) TO service_role;


--
-- Name: FUNCTION my_calendar_token(p_rotate boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.my_calendar_token(p_rotate boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.my_calendar_token(p_rotate boolean) TO anon;
GRANT ALL ON FUNCTION public.my_calendar_token(p_rotate boolean) TO authenticated;
GRANT ALL ON FUNCTION public.my_calendar_token(p_rotate boolean) TO service_role;


--
-- Name: FUNCTION norm_hhmm(t text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.norm_hhmm(t text) TO anon;
GRANT ALL ON FUNCTION public.norm_hhmm(t text) TO authenticated;
GRANT ALL ON FUNCTION public.norm_hhmm(t text) TO service_role;


--
-- Name: FUNCTION notify_first_login(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.notify_first_login() FROM PUBLIC;
GRANT ALL ON FUNCTION public.notify_first_login() TO anon;
GRANT ALL ON FUNCTION public.notify_first_login() TO authenticated;
GRANT ALL ON FUNCTION public.notify_first_login() TO service_role;


--
-- Name: FUNCTION ops_account_names(p_ids uuid[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ops_account_names(p_ids uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.ops_account_names(p_ids uuid[]) TO authenticated;
GRANT ALL ON FUNCTION public.ops_account_names(p_ids uuid[]) TO service_role;


--
-- Name: FUNCTION ops_can_view_expense(p_created_by uuid, p_staff_id uuid, p_advanced_by uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ops_can_view_expense(p_created_by uuid, p_staff_id uuid, p_advanced_by uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.ops_can_view_expense(p_created_by uuid, p_staff_id uuid, p_advanced_by uuid) TO authenticated;
GRANT ALL ON FUNCTION public.ops_can_view_expense(p_created_by uuid, p_staff_id uuid, p_advanced_by uuid) TO service_role;


--
-- Name: FUNCTION ops_employees_view_all(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ops_employees_view_all() FROM PUBLIC;
GRANT ALL ON FUNCTION public.ops_employees_view_all() TO authenticated;
GRANT ALL ON FUNCTION public.ops_employees_view_all() TO service_role;


--
-- Name: FUNCTION ops_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ops_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION public.ops_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric) TO authenticated;
GRANT ALL ON FUNCTION public.ops_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric) TO service_role;


--
-- Name: FUNCTION ops_guide_view_start(p_guide_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ops_guide_view_start(p_guide_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.ops_guide_view_start(p_guide_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.ops_guide_view_start(p_guide_id uuid) TO service_role;


--
-- Name: FUNCTION ops_is_staff(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ops_is_staff() FROM PUBLIC;
GRANT ALL ON FUNCTION public.ops_is_staff() TO authenticated;
GRANT ALL ON FUNCTION public.ops_is_staff() TO service_role;


--
-- Name: FUNCTION ops_log_activity(p_action text, p_detail text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ops_log_activity(p_action text, p_detail text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.ops_log_activity(p_action text, p_detail text) TO authenticated;
GRANT ALL ON FUNCTION public.ops_log_activity(p_action text, p_detail text) TO service_role;


--
-- Name: FUNCTION ops_request_source(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ops_request_source() FROM PUBLIC;
GRANT ALL ON FUNCTION public.ops_request_source() TO authenticated;
GRANT ALL ON FUNCTION public.ops_request_source() TO service_role;


--
-- Name: FUNCTION ops_set_updated_at(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ops_set_updated_at() FROM PUBLIC;
GRANT ALL ON FUNCTION public.ops_set_updated_at() TO service_role;


--
-- Name: FUNCTION ops_settings_stamp(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ops_settings_stamp() FROM PUBLIC;
GRANT ALL ON FUNCTION public.ops_settings_stamp() TO service_role;


--
-- Name: FUNCTION ops_staff_list(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ops_staff_list() FROM PUBLIC;
GRANT ALL ON FUNCTION public.ops_staff_list() TO authenticated;
GRANT ALL ON FUNCTION public.ops_staff_list() TO service_role;


--
-- Name: FUNCTION ops_storage_usage(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.ops_storage_usage() FROM PUBLIC;
GRANT ALL ON FUNCTION public.ops_storage_usage() TO authenticated;
GRANT ALL ON FUNCTION public.ops_storage_usage() TO service_role;


--
-- Name: FUNCTION overnight_days(p_start date, p_end date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.overnight_days(p_start date, p_end date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.overnight_days(p_start date, p_end date) TO authenticated;
GRANT ALL ON FUNCTION public.overnight_days(p_start date, p_end date) TO service_role;


--
-- Name: FUNCTION parse_slot_time(t text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.parse_slot_time(t text) TO anon;
GRANT ALL ON FUNCTION public.parse_slot_time(t text) TO authenticated;
GRANT ALL ON FUNCTION public.parse_slot_time(t text) TO service_role;


--
-- Name: FUNCTION payslip_issuer_public(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.payslip_issuer_public() FROM PUBLIC;
GRANT ALL ON FUNCTION public.payslip_issuer_public() TO authenticated;
GRANT ALL ON FUNCTION public.payslip_issuer_public() TO service_role;


--
-- Name: FUNCTION protect_default_event_type(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.protect_default_event_type() TO anon;
GRANT ALL ON FUNCTION public.protect_default_event_type() TO authenticated;
GRANT ALL ON FUNCTION public.protect_default_event_type() TO service_role;


--
-- Name: FUNCTION public_business_calendar(p_from date, p_to date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.public_business_calendar(p_from date, p_to date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.public_business_calendar(p_from date, p_to date) TO anon;
GRANT ALL ON FUNCTION public.public_business_calendar(p_from date, p_to date) TO authenticated;
GRANT ALL ON FUNCTION public.public_business_calendar(p_from date, p_to date) TO service_role;


--
-- Name: FUNCTION request_jp_holidays_sync(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.request_jp_holidays_sync() FROM PUBLIC;
GRANT ALL ON FUNCTION public.request_jp_holidays_sync() TO service_role;


--
-- Name: FUNCTION run_punch_alert_job(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.run_punch_alert_job() FROM PUBLIC;
GRANT ALL ON FUNCTION public.run_punch_alert_job() TO anon;
GRANT ALL ON FUNCTION public.run_punch_alert_job() TO authenticated;
GRANT ALL ON FUNCTION public.run_punch_alert_job() TO service_role;


--
-- Name: FUNCTION run_shift_change_notice_job(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.run_shift_change_notice_job() FROM PUBLIC;
GRANT ALL ON FUNCTION public.run_shift_change_notice_job() TO anon;
GRANT ALL ON FUNCTION public.run_shift_change_notice_job() TO authenticated;
GRANT ALL ON FUNCTION public.run_shift_change_notice_job() TO service_role;


--
-- Name: FUNCTION run_shift_reminder_job(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.run_shift_reminder_job() FROM PUBLIC;
GRANT ALL ON FUNCTION public.run_shift_reminder_job() TO anon;
GRANT ALL ON FUNCTION public.run_shift_reminder_job() TO authenticated;
GRANT ALL ON FUNCTION public.run_shift_reminder_job() TO service_role;


--
-- Name: FUNCTION save_hours_version(p_from date, p_patterns jsonb, p_settings jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_hours_version(p_from date, p_patterns jsonb, p_settings jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_hours_version(p_from date, p_patterns jsonb, p_settings jsonb) TO authenticated;
GRANT ALL ON FUNCTION public.save_hours_version(p_from date, p_patterns jsonb, p_settings jsonb) TO service_role;


--
-- Name: FUNCTION set_business_month_footnote(p_ym date, p_footnote text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_business_month_footnote(p_ym date, p_footnote text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_business_month_footnote(p_ym date, p_footnote text) TO authenticated;
GRANT ALL ON FUNCTION public.set_business_month_footnote(p_ym date, p_footnote text) TO service_role;


--
-- Name: FUNCTION set_updated_at(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.set_updated_at() TO anon;
GRANT ALL ON FUNCTION public.set_updated_at() TO authenticated;
GRANT ALL ON FUNCTION public.set_updated_at() TO service_role;


--
-- Name: FUNCTION set_work_entry_audit(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.set_work_entry_audit() TO anon;
GRANT ALL ON FUNCTION public.set_work_entry_audit() TO authenticated;
GRANT ALL ON FUNCTION public.set_work_entry_audit() TO service_role;


--
-- Name: FUNCTION shift_assignments_on_change(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.shift_assignments_on_change() TO anon;
GRANT ALL ON FUNCTION public.shift_assignments_on_change() TO authenticated;
GRANT ALL ON FUNCTION public.shift_assignments_on_change() TO service_role;


--
-- Name: FUNCTION shift_period_key(d date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.shift_period_key(d date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.shift_period_key(d date) TO anon;
GRANT ALL ON FUNCTION public.shift_period_key(d date) TO authenticated;
GRANT ALL ON FUNCTION public.shift_period_key(d date) TO service_role;


--
-- Name: FUNCTION shift_text(p_date date, p_slot text, p_start text, p_end text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.shift_text(p_date date, p_slot text, p_start text, p_end text) TO anon;
GRANT ALL ON FUNCTION public.shift_text(p_date date, p_slot text, p_start text, p_end text) TO authenticated;
GRANT ALL ON FUNCTION public.shift_text(p_date date, p_slot text, p_start text, p_end text) TO service_role;


--
-- Name: FUNCTION slot_end_at(p_date date, p_slot text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.slot_end_at(p_date date, p_slot text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.slot_end_at(p_date date, p_slot text) TO authenticated;
GRANT ALL ON FUNCTION public.slot_end_at(p_date date, p_slot text) TO service_role;


--
-- Name: FUNCTION update_own_profile(p_nickname text, p_name text, p_furigana text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.update_own_profile(p_nickname text, p_name text, p_furigana text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.update_own_profile(p_nickname text, p_name text, p_furigana text) TO anon;
GRANT ALL ON FUNCTION public.update_own_profile(p_nickname text, p_name text, p_furigana text) TO authenticated;
GRANT ALL ON FUNCTION public.update_own_profile(p_nickname text, p_name text, p_furigana text) TO service_role;


--
-- Name: FUNCTION visit_activity_log(p_date date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_activity_log(p_date date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_activity_log(p_date date) TO authenticated;
GRANT ALL ON FUNCTION public.visit_activity_log(p_date date) TO service_role;


--
-- Name: FUNCTION visit_amedas_value(p jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_amedas_value(p jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_amedas_value(p jsonb) TO service_role;


--
-- Name: FUNCTION visit_bulk_exit(p_ids bigint[], p_at timestamp with time zone); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_bulk_exit(p_ids bigint[], p_at timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_bulk_exit(p_ids bigint[], p_at timestamp with time zone) TO authenticated;
GRANT ALL ON FUNCTION public.visit_bulk_exit(p_ids bigint[], p_at timestamp with time zone) TO service_role;


--
-- Name: FUNCTION visit_business_date(p_at timestamp with time zone); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_business_date(p_at timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_business_date(p_at timestamp with time zone) TO authenticated;
GRANT ALL ON FUNCTION public.visit_business_date(p_at timestamp with time zone) TO service_role;


--
-- Name: FUNCTION visit_can_view(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_can_view() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_can_view() TO authenticated;
GRANT ALL ON FUNCTION public.visit_can_view() TO service_role;


--
-- Name: FUNCTION visit_cancel_entry(p_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_cancel_entry(p_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_cancel_entry(p_id bigint) TO authenticated;
GRANT ALL ON FUNCTION public.visit_cancel_entry(p_id bigint) TO service_role;


--
-- Name: FUNCTION visit_category_log(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_category_log() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_category_log() TO service_role;


--
-- Name: FUNCTION visit_check_thresholds(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_check_thresholds() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_check_thresholds() TO service_role;


--
-- Name: FUNCTION visit_crypto_keys_log(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_crypto_keys_log() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_crypto_keys_log() TO service_role;


--
-- Name: FUNCTION visit_daily(p_from date, p_to date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_daily(p_from date, p_to date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_daily(p_from date, p_to date) TO authenticated;
GRANT ALL ON FUNCTION public.visit_daily(p_from date, p_to date) TO service_role;


--
-- Name: FUNCTION visit_dashboard(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_dashboard() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_dashboard() TO authenticated;
GRANT ALL ON FUNCTION public.visit_dashboard() TO service_role;


--
-- Name: FUNCTION visit_dispatch(p_messages jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_dispatch(p_messages jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_dispatch(p_messages jsonb) TO service_role;


--
-- Name: FUNCTION visit_distribution(p_from date, p_to date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_distribution(p_from date, p_to date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_distribution(p_from date, p_to date) TO authenticated;
GRANT ALL ON FUNCTION public.visit_distribution(p_from date, p_to date) TO service_role;


--
-- Name: FUNCTION visit_edit_profile(p_id bigint, p_age integer, p_traits integer[], p_trait2 integer, p_lat double precision, p_lng double precision, p_accuracy double precision); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_edit_profile(p_id bigint, p_age integer, p_traits integer[], p_trait2 integer, p_lat double precision, p_lng double precision, p_accuracy double precision) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_edit_profile(p_id bigint, p_age integer, p_traits integer[], p_trait2 integer, p_lat double precision, p_lng double precision, p_accuracy double precision) TO authenticated;
GRANT ALL ON FUNCTION public.visit_edit_profile(p_id bigint, p_age integer, p_traits integer[], p_trait2 integer, p_lat double precision, p_lng double precision, p_accuracy double precision) TO service_role;


--
-- Name: FUNCTION visit_edit_times(p_id bigint, p_entered_at timestamp with time zone, p_exited_at timestamp with time zone); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_edit_times(p_id bigint, p_entered_at timestamp with time zone, p_exited_at timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_edit_times(p_id bigint, p_entered_at timestamp with time zone, p_exited_at timestamp with time zone) TO authenticated;
GRANT ALL ON FUNCTION public.visit_edit_times(p_id bigint, p_entered_at timestamp with time zone, p_exited_at timestamp with time zone) TO service_role;


--
-- Name: FUNCTION visit_enter(p_key integer, p_age integer, p_traits integer[], p_trait2 integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_enter(p_key integer, p_age integer, p_traits integer[], p_trait2 integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_enter(p_key integer, p_age integer, p_traits integer[], p_trait2 integer) TO authenticated;
GRANT ALL ON FUNCTION public.visit_enter(p_key integer, p_age integer, p_traits integer[], p_trait2 integer) TO service_role;


--
-- Name: FUNCTION visit_entries_log(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_entries_log() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_entries_log() TO service_role;


--
-- Name: FUNCTION visit_entry_undo_exit(p_id bigint, p_lat double precision, p_lng double precision, p_accuracy double precision); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_entry_undo_exit(p_id bigint, p_lat double precision, p_lng double precision, p_accuracy double precision) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_entry_undo_exit(p_id bigint, p_lat double precision, p_lng double precision, p_accuracy double precision) TO authenticated;
GRANT ALL ON FUNCTION public.visit_entry_undo_exit(p_id bigint, p_lat double precision, p_lng double precision, p_accuracy double precision) TO service_role;


--
-- Name: FUNCTION visit_exit(p_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_exit(p_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_exit(p_id bigint) TO authenticated;
GRANT ALL ON FUNCTION public.visit_exit(p_id bigint) TO service_role;


--
-- Name: FUNCTION visit_feedback_add(p_kind text, p_category integer, p_key integer, p_body_cipher text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_feedback_add(p_kind text, p_category integer, p_key integer, p_body_cipher text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_feedback_add(p_kind text, p_category integer, p_key integer, p_body_cipher text) TO authenticated;
GRANT ALL ON FUNCTION public.visit_feedback_add(p_kind text, p_category integer, p_key integer, p_body_cipher text) TO service_role;


--
-- Name: FUNCTION visit_feedback_counts(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_feedback_counts() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_feedback_counts() TO authenticated;
GRANT ALL ON FUNCTION public.visit_feedback_counts() TO service_role;


--
-- Name: FUNCTION visit_feedback_log(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_feedback_log() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_feedback_log() TO service_role;


--
-- Name: FUNCTION visit_feedback_update(p_id bigint, p_status text, p_handling_cipher text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_feedback_update(p_id bigint, p_status text, p_handling_cipher text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_feedback_update(p_id bigint, p_status text, p_handling_cipher text) TO authenticated;
GRANT ALL ON FUNCTION public.visit_feedback_update(p_id bigint, p_status text, p_handling_cipher text) TO service_role;


--
-- Name: FUNCTION visit_geo_check(p_purpose text, p_entry bigint, p_lat double precision, p_lng double precision, p_accuracy double precision); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_geo_check(p_purpose text, p_entry bigint, p_lat double precision, p_lng double precision, p_accuracy double precision) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_geo_check(p_purpose text, p_entry bigint, p_lat double precision, p_lng double precision, p_accuracy double precision) TO authenticated;
GRANT ALL ON FUNCTION public.visit_geo_check(p_purpose text, p_entry bigint, p_lat double precision, p_lng double precision, p_accuracy double precision) TO service_role;


--
-- Name: FUNCTION visit_geo_judge(p_purpose text, p_lat double precision, p_lng double precision); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_geo_judge(p_purpose text, p_lat double precision, p_lng double precision) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_geo_judge(p_purpose text, p_lat double precision, p_lng double precision) TO service_role;


--
-- Name: FUNCTION visit_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric) TO authenticated;
GRANT ALL ON FUNCTION public.visit_guide_view_progress(p_view_id uuid, p_watched_sec numeric, p_duration_sec numeric) TO service_role;


--
-- Name: FUNCTION visit_guide_view_start(p_guide_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_guide_view_start(p_guide_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_guide_view_start(p_guide_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.visit_guide_view_start(p_guide_id uuid) TO service_role;


--
-- Name: FUNCTION visit_hourly(p_date date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_hourly(p_date date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_hourly(p_date date) TO authenticated;
GRANT ALL ON FUNCTION public.visit_hourly(p_date date) TO service_role;


--
-- Name: FUNCTION visit_in_report_hours(p_at timestamp with time zone); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_in_report_hours(p_at timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_in_report_hours(p_at timestamp with time zone) TO service_role;


--
-- Name: FUNCTION visit_inside_cancel(p_id bigint, p_lat double precision, p_lng double precision, p_accuracy double precision); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_inside_cancel(p_id bigint, p_lat double precision, p_lng double precision, p_accuracy double precision) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_inside_cancel(p_id bigint, p_lat double precision, p_lng double precision, p_accuracy double precision) TO authenticated;
GRANT ALL ON FUNCTION public.visit_inside_cancel(p_id bigint, p_lat double precision, p_lng double precision, p_accuracy double precision) TO service_role;


--
-- Name: FUNCTION visit_inside_count(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_inside_count() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_inside_count() TO service_role;


--
-- Name: FUNCTION visit_inside_edit_entered(p_id bigint, p_minutes integer, p_lat double precision, p_lng double precision, p_accuracy double precision); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_inside_edit_entered(p_id bigint, p_minutes integer, p_lat double precision, p_lng double precision, p_accuracy double precision) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_inside_edit_entered(p_id bigint, p_minutes integer, p_lat double precision, p_lng double precision, p_accuracy double precision) TO authenticated;
GRANT ALL ON FUNCTION public.visit_inside_edit_entered(p_id bigint, p_minutes integer, p_lat double precision, p_lng double precision, p_accuracy double precision) TO service_role;


--
-- Name: FUNCTION visit_inside_now(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_inside_now() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_inside_now() TO authenticated;
GRANT ALL ON FUNCTION public.visit_inside_now() TO service_role;


--
-- Name: FUNCTION visit_is_masked(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_is_masked() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_is_masked() TO authenticated;
GRANT ALL ON FUNCTION public.visit_is_masked() TO service_role;


--
-- Name: FUNCTION visit_is_staff(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_is_staff() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_is_staff() TO authenticated;
GRANT ALL ON FUNCTION public.visit_is_staff() TO service_role;


--
-- Name: FUNCTION visit_log_hm(p_at timestamp with time zone); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_log_hm(p_at timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_log_hm(p_at timestamp with time zone) TO service_role;


--
-- Name: FUNCTION visit_log_stay(p_from timestamp with time zone, p_to timestamp with time zone); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_log_stay(p_from timestamp with time zone, p_to timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_log_stay(p_from timestamp with time zone, p_to timestamp with time zone) TO service_role;


--
-- Name: FUNCTION visit_log_test_notify(p_detail text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_log_test_notify(p_detail text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_log_test_notify(p_detail text) TO authenticated;
GRANT ALL ON FUNCTION public.visit_log_test_notify(p_detail text) TO service_role;


--
-- Name: FUNCTION visit_log_value(p jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_log_value(p jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_log_value(p jsonb) TO service_role;


--
-- Name: FUNCTION visit_log_write(p_category text, p_entry bigint, p_feedback bigint, p_key integer, p_detail text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_log_write(p_category text, p_entry bigint, p_feedback bigint, p_key integer, p_detail text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_log_write(p_category text, p_entry bigint, p_feedback bigint, p_key integer, p_detail text) TO service_role;


--
-- Name: FUNCTION visit_lookup(p_key integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_lookup(p_key integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_lookup(p_key integer) TO authenticated;
GRANT ALL ON FUNCTION public.visit_lookup(p_key integer) TO service_role;


--
-- Name: FUNCTION visit_my_last_op(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_my_last_op() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_my_last_op() TO authenticated;
GRANT ALL ON FUNCTION public.visit_my_last_op() TO service_role;


--
-- Name: FUNCTION visit_my_role(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_my_role() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_my_role() TO authenticated;
GRANT ALL ON FUNCTION public.visit_my_role() TO service_role;


--
-- Name: FUNCTION visit_profile_text(p_age integer, p_traits integer[], p_trait2 integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_profile_text(p_age integer, p_traits integer[], p_trait2 integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_profile_text(p_age integer, p_traits integer[], p_trait2 integer) TO service_role;


--
-- Name: FUNCTION visit_recent(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_recent() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_recent() TO authenticated;
GRANT ALL ON FUNCTION public.visit_recent() TO service_role;


--
-- Name: FUNCTION visit_recompute_business_dates(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_recompute_business_dates() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_recompute_business_dates() TO service_role;


--
-- Name: FUNCTION visit_run_notify_job(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_run_notify_job() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_run_notify_job() TO service_role;


--
-- Name: FUNCTION visit_settings_guard(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_settings_guard() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_settings_guard() TO service_role;


--
-- Name: FUNCTION visit_settings_log(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_settings_log() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_settings_log() TO service_role;


--
-- Name: FUNCTION visit_settings_recompute(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_settings_recompute() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_settings_recompute() TO service_role;


--
-- Name: FUNCTION visit_stay_median(p_dur double precision[], p_done boolean[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_stay_median(p_dur double precision[], p_done boolean[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_stay_median(p_dur double precision[], p_done boolean[]) TO service_role;


--
-- Name: FUNCTION visit_stay_trend(p_from date, p_to date, p_unit text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_stay_trend(p_from date, p_to date, p_unit text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_stay_trend(p_from date, p_to date, p_unit text) TO authenticated;
GRANT ALL ON FUNCTION public.visit_stay_trend(p_from date, p_to date, p_unit text) TO service_role;


--
-- Name: FUNCTION visit_timeline(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_timeline() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_timeline() TO authenticated;
GRANT ALL ON FUNCTION public.visit_timeline() TO service_role;


--
-- Name: FUNCTION visit_today_entries(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_today_entries() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_today_entries() TO authenticated;
GRANT ALL ON FUNCTION public.visit_today_entries() TO service_role;


--
-- Name: FUNCTION visit_undo_exit(p_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_undo_exit(p_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_undo_exit(p_id bigint) TO authenticated;
GRANT ALL ON FUNCTION public.visit_undo_exit(p_id bigint) TO service_role;


--
-- Name: FUNCTION visit_undo_last(p_log_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_undo_last(p_log_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_undo_last(p_log_id bigint) TO authenticated;
GRANT ALL ON FUNCTION public.visit_undo_last(p_log_id bigint) TO service_role;


--
-- Name: FUNCTION visit_weather_apply(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_weather_apply() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_weather_apply() TO service_role;


--
-- Name: FUNCTION visit_weather_day(p_date date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_weather_day(p_date date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_weather_day(p_date date) TO service_role;


--
-- Name: FUNCTION visit_weather_job(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_weather_job() FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_weather_job() TO service_role;


--
-- Name: FUNCTION visit_weather_request(p_hours integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.visit_weather_request(p_hours integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.visit_weather_request(p_hours integer) TO service_role;


--
-- Name: FUNCTION work_setting_at(p_date date, p_key text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.work_setting_at(p_date date, p_key text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.work_setting_at(p_date date, p_key text) TO authenticated;
GRANT ALL ON FUNCTION public.work_setting_at(p_date date, p_key text) TO service_role;


--
-- Name: TABLE activity_logs; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.activity_logs TO anon;
GRANT ALL ON TABLE public.activity_logs TO authenticated;
GRANT ALL ON TABLE public.activity_logs TO service_role;


--
-- Name: TABLE advance_payments; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.advance_payments TO anon;
GRANT ALL ON TABLE public.advance_payments TO authenticated;
GRANT ALL ON TABLE public.advance_payments TO service_role;


--
-- Name: TABLE app_guide_views; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE public.app_guide_views TO authenticated;
GRANT ALL ON TABLE public.app_guide_views TO service_role;


--
-- Name: TABLE app_guides; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.app_guides TO anon;
GRANT ALL ON TABLE public.app_guides TO authenticated;
GRANT ALL ON TABLE public.app_guides TO service_role;


--
-- Name: TABLE app_settings; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.app_settings TO anon;
GRANT ALL ON TABLE public.app_settings TO authenticated;
GRANT ALL ON TABLE public.app_settings TO service_role;


--
-- Name: TABLE business_days; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.business_days TO authenticated;
GRANT ALL ON TABLE public.business_days TO service_role;


--
-- Name: TABLE business_hour_patterns; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.business_hour_patterns TO authenticated;
GRANT ALL ON TABLE public.business_hour_patterns TO service_role;


--
-- Name: TABLE business_months; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.business_months TO authenticated;
GRANT ALL ON TABLE public.business_months TO service_role;


--
-- Name: TABLE calendar_event_types; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.calendar_event_types TO authenticated;
GRANT ALL ON TABLE public.calendar_event_types TO service_role;


--
-- Name: TABLE calendar_events; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.calendar_events TO authenticated;
GRANT ALL ON TABLE public.calendar_events TO service_role;


--
-- Name: TABLE calendar_feeds; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.calendar_feeds TO service_role;


--
-- Name: TABLE clock_events; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.clock_events TO anon;
GRANT ALL ON TABLE public.clock_events TO authenticated;
GRANT ALL ON TABLE public.clock_events TO service_role;


--
-- Name: TABLE device_enforce_test; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.device_enforce_test TO anon;
GRANT ALL ON TABLE public.device_enforce_test TO authenticated;
GRANT ALL ON TABLE public.device_enforce_test TO service_role;


--
-- Name: TABLE device_handoffs; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.device_handoffs TO anon;
GRANT ALL ON TABLE public.device_handoffs TO authenticated;
GRANT ALL ON TABLE public.device_handoffs TO service_role;


--
-- Name: TABLE device_pair_codes; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.device_pair_codes TO anon;
GRANT ALL ON TABLE public.device_pair_codes TO authenticated;
GRANT ALL ON TABLE public.device_pair_codes TO service_role;


--
-- Name: TABLE device_sessions; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.device_sessions TO anon;
GRANT ALL ON TABLE public.device_sessions TO authenticated;
GRANT ALL ON TABLE public.device_sessions TO service_role;


--
-- Name: TABLE employee_profiles; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.employee_profiles TO anon;
GRANT ALL ON TABLE public.employee_profiles TO authenticated;
GRANT ALL ON TABLE public.employee_profiles TO service_role;


--
-- Name: TABLE employees; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.employees TO anon;
GRANT ALL ON TABLE public.employees TO authenticated;
GRANT ALL ON TABLE public.employees TO service_role;


--
-- Name: TABLE expense_categories; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,MAINTAIN,UPDATE ON TABLE public.expense_categories TO authenticated;
GRANT ALL ON TABLE public.expense_categories TO service_role;


--
-- Name: TABLE expense_entries; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,MAINTAIN,UPDATE ON TABLE public.expense_entries TO authenticated;
GRANT ALL ON TABLE public.expense_entries TO service_role;


--
-- Name: TABLE expense_history; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,MAINTAIN,UPDATE ON TABLE public.expense_history TO authenticated;
GRANT ALL ON TABLE public.expense_history TO service_role;


--
-- Name: SEQUENCE expense_history_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.expense_history_id_seq TO anon;
GRANT ALL ON SEQUENCE public.expense_history_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.expense_history_id_seq TO service_role;


--
-- Name: TABLE expense_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,MAINTAIN,UPDATE ON TABLE public.expense_lines TO authenticated;
GRANT ALL ON TABLE public.expense_lines TO service_role;


--
-- Name: TABLE expense_payment_methods; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,MAINTAIN,UPDATE ON TABLE public.expense_payment_methods TO authenticated;
GRANT ALL ON TABLE public.expense_payment_methods TO service_role;


--
-- Name: TABLE expense_receipts; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,MAINTAIN,UPDATE ON TABLE public.expense_receipts TO authenticated;
GRANT ALL ON TABLE public.expense_receipts TO service_role;


--
-- Name: TABLE expense_recurring_runs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE public.expense_recurring_runs TO authenticated;
GRANT ALL ON TABLE public.expense_recurring_runs TO service_role;


--
-- Name: SEQUENCE expense_slip_no_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.expense_slip_no_seq TO service_role;


--
-- Name: TABLE expense_tax_rates; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,MAINTAIN,UPDATE ON TABLE public.expense_tax_rates TO authenticated;
GRANT ALL ON TABLE public.expense_tax_rates TO service_role;


--
-- Name: TABLE jp_holiday_sync; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.jp_holiday_sync TO authenticated;
GRANT ALL ON TABLE public.jp_holiday_sync TO service_role;


--
-- Name: TABLE jp_holidays; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.jp_holidays TO authenticated;
GRANT ALL ON TABLE public.jp_holidays TO service_role;


--
-- Name: TABLE lunch_allowance_rates; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.lunch_allowance_rates TO anon;
GRANT ALL ON TABLE public.lunch_allowance_rates TO authenticated;
GRANT ALL ON TABLE public.lunch_allowance_rates TO service_role;


--
-- Name: TABLE notifications; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.notifications TO anon;
GRANT ALL ON TABLE public.notifications TO authenticated;
GRANT ALL ON TABLE public.notifications TO service_role;


--
-- Name: TABLE ops_activity_logs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE public.ops_activity_logs TO authenticated;
GRANT ALL ON TABLE public.ops_activity_logs TO service_role;


--
-- Name: SEQUENCE ops_activity_logs_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.ops_activity_logs_id_seq TO anon;
GRANT ALL ON SEQUENCE public.ops_activity_logs_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.ops_activity_logs_id_seq TO service_role;


--
-- Name: TABLE ops_guide_views; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE public.ops_guide_views TO authenticated;
GRANT ALL ON TABLE public.ops_guide_views TO service_role;


--
-- Name: TABLE ops_guides; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,MAINTAIN,UPDATE ON TABLE public.ops_guides TO authenticated;
GRANT ALL ON TABLE public.ops_guides TO service_role;


--
-- Name: TABLE ops_settings; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN,UPDATE ON TABLE public.ops_settings TO authenticated;
GRANT ALL ON TABLE public.ops_settings TO service_role;


--
-- Name: TABLE ops_shared_accounts; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,MAINTAIN,UPDATE ON TABLE public.ops_shared_accounts TO authenticated;
GRANT ALL ON TABLE public.ops_shared_accounts TO service_role;


--
-- Name: TABLE pay_periods; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.pay_periods TO anon;
GRANT ALL ON TABLE public.pay_periods TO authenticated;
GRANT ALL ON TABLE public.pay_periods TO service_role;


--
-- Name: TABLE payslips; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.payslips TO anon;
GRANT ALL ON TABLE public.payslips TO authenticated;
GRANT ALL ON TABLE public.payslips TO service_role;


--
-- Name: TABLE punch_alerts; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.punch_alerts TO anon;
GRANT ALL ON TABLE public.punch_alerts TO authenticated;
GRANT ALL ON TABLE public.punch_alerts TO service_role;


--
-- Name: TABLE push_subscriptions; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.push_subscriptions TO anon;
GRANT ALL ON TABLE public.push_subscriptions TO authenticated;
GRANT ALL ON TABLE public.push_subscriptions TO service_role;


--
-- Name: TABLE shift_assignments; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.shift_assignments TO anon;
GRANT ALL ON TABLE public.shift_assignments TO authenticated;
GRANT ALL ON TABLE public.shift_assignments TO service_role;


--
-- Name: TABLE shift_change_notices; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.shift_change_notices TO anon;
GRANT ALL ON TABLE public.shift_change_notices TO authenticated;
GRANT ALL ON TABLE public.shift_change_notices TO service_role;


--
-- Name: SEQUENCE shift_change_notices_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.shift_change_notices_id_seq TO anon;
GRANT ALL ON SEQUENCE public.shift_change_notices_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.shift_change_notices_id_seq TO service_role;


--
-- Name: TABLE shift_locks; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.shift_locks TO anon;
GRANT ALL ON TABLE public.shift_locks TO authenticated;
GRANT ALL ON TABLE public.shift_locks TO service_role;


--
-- Name: TABLE shift_modes; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.shift_modes TO anon;
GRANT ALL ON TABLE public.shift_modes TO authenticated;
GRANT ALL ON TABLE public.shift_modes TO service_role;


--
-- Name: TABLE shift_reminder_settings; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.shift_reminder_settings TO anon;
GRANT ALL ON TABLE public.shift_reminder_settings TO authenticated;
GRANT ALL ON TABLE public.shift_reminder_settings TO service_role;


--
-- Name: TABLE shift_reminders; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.shift_reminders TO anon;
GRANT ALL ON TABLE public.shift_reminders TO authenticated;
GRANT ALL ON TABLE public.shift_reminders TO service_role;


--
-- Name: TABLE tax_reports; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.tax_reports TO anon;
GRANT ALL ON TABLE public.tax_reports TO authenticated;
GRANT ALL ON TABLE public.tax_reports TO service_role;


--
-- Name: TABLE tax_settings; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.tax_settings TO anon;
GRANT ALL ON TABLE public.tax_settings TO authenticated;
GRANT ALL ON TABLE public.tax_settings TO service_role;


--
-- Name: TABLE trusted_devices; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.trusted_devices TO anon;
GRANT ALL ON TABLE public.trusted_devices TO authenticated;
GRANT ALL ON TABLE public.trusted_devices TO service_role;


--
-- Name: TABLE visit_activity_logs; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_activity_logs TO service_role;


--
-- Name: SEQUENCE visit_activity_logs_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.visit_activity_logs_id_seq TO service_role;


--
-- Name: TABLE visit_age_groups; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_age_groups TO service_role;
GRANT SELECT,INSERT,UPDATE ON TABLE public.visit_age_groups TO authenticated;


--
-- Name: SEQUENCE visit_age_groups_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.visit_age_groups_id_seq TO service_role;


--
-- Name: TABLE visit_crypto_keys; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_crypto_keys TO service_role;
GRANT SELECT,INSERT,UPDATE ON TABLE public.visit_crypto_keys TO authenticated;


--
-- Name: SEQUENCE visit_crypto_keys_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.visit_crypto_keys_id_seq TO service_role;


--
-- Name: TABLE visit_entries; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_entries TO service_role;
GRANT SELECT ON TABLE public.visit_entries TO authenticated;


--
-- Name: SEQUENCE visit_entries_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.visit_entries_id_seq TO service_role;


--
-- Name: TABLE visit_feedback; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_feedback TO service_role;
GRANT SELECT ON TABLE public.visit_feedback TO authenticated;


--
-- Name: TABLE visit_feedback_categories; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_feedback_categories TO service_role;
GRANT SELECT,INSERT,UPDATE ON TABLE public.visit_feedback_categories TO authenticated;


--
-- Name: SEQUENCE visit_feedback_categories_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.visit_feedback_categories_id_seq TO service_role;


--
-- Name: SEQUENCE visit_feedback_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.visit_feedback_id_seq TO service_role;


--
-- Name: TABLE visit_guide_views; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_guide_views TO service_role;
GRANT SELECT ON TABLE public.visit_guide_views TO authenticated;


--
-- Name: TABLE visit_guides; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_guides TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.visit_guides TO authenticated;


--
-- Name: TABLE visit_notify_log; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_notify_log TO service_role;


--
-- Name: TABLE visit_notify_state; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_notify_state TO service_role;


--
-- Name: TABLE visit_push_subscriptions; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_push_subscriptions TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.visit_push_subscriptions TO authenticated;


--
-- Name: TABLE visit_settings; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_settings TO service_role;
GRANT SELECT,UPDATE ON TABLE public.visit_settings TO authenticated;


--
-- Name: TABLE visit_traits; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_traits TO service_role;
GRANT SELECT,INSERT,UPDATE ON TABLE public.visit_traits TO authenticated;


--
-- Name: TABLE visit_traits2; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_traits2 TO service_role;
GRANT SELECT,INSERT,UPDATE ON TABLE public.visit_traits2 TO authenticated;


--
-- Name: SEQUENCE visit_traits2_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.visit_traits2_id_seq TO service_role;


--
-- Name: SEQUENCE visit_traits_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.visit_traits_id_seq TO service_role;


--
-- Name: TABLE visit_weather_hourly; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_weather_hourly TO service_role;


--
-- Name: TABLE visit_weather_requests; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.visit_weather_requests TO service_role;


--
-- Name: TABLE wage_rates; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.wage_rates TO anon;
GRANT ALL ON TABLE public.wage_rates TO authenticated;
GRANT ALL ON TABLE public.wage_rates TO service_role;


--
-- Name: TABLE withholding_tax_table; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.withholding_tax_table TO anon;
GRANT ALL ON TABLE public.withholding_tax_table TO authenticated;
GRANT ALL ON TABLE public.withholding_tax_table TO service_role;


--
-- Name: TABLE work_entries; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.work_entries TO anon;
GRANT ALL ON TABLE public.work_entries TO authenticated;
GRANT ALL ON TABLE public.work_entries TO service_role;


--
-- Name: TABLE work_time_settings; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.work_time_settings TO anon;
GRANT ALL ON TABLE public.work_time_settings TO authenticated;
GRANT ALL ON TABLE public.work_time_settings TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- PostgreSQL database dump complete
--

\unrestrict T4JqQOsdNzuJ1ZNyThNg521cMWmZspRjtiQ2Y0S4yGcJEzmfPxnajnpp3HJg3oA

