-- 端末承認制: 入店管理(oominami-visit。同じアドレスの /visit)を app の種類に足す(2026-11-15)。
--
-- 端末の一覧(/admin/devices)と新しい端末の通知で「どのアプリで初めて見えた端末か」を出すため。
-- これまで入店管理は 'visit' を渡せず、'payroll'(給与)として登録していた。
-- 変えるのは app の許可する値だけ。承認・ブロックの判定は変えない。
--
-- device_register の本体は、適用時点の本番の定義(pg_get_functiondef)を写し、
-- p_app の確認の 1 行だけを変えた(リポジトリの過去のマイグレーションの定義とは細部が違うため)。

-- ============================================================
-- 1. trusted_devices.app に 'visit' を許可
-- ============================================================
alter table public.trusted_devices drop constraint trusted_devices_app_check;
alter table public.trusted_devices add constraint trusted_devices_app_check
  check (app = any (array['payroll'::text, 'business'::text, 'visit'::text]));

-- ============================================================
-- 2. device_register: p_app に 'visit' を許可(ほかは本番の定義のまま)
-- ============================================================
CREATE OR REPLACE FUNCTION public.device_register(p_token text, p_app text, p_label text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
$function$;
