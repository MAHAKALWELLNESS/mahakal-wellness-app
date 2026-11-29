-- ============================================================================
-- CUSTOMER NOTIFICATIONS: a personal notification list for every logged-in customer (inside the app, the bell) AND the same
-- notification on his PHONE (phone notification bar, also when the app is closed); plus: the customer login never ends by itself.
-- Run once in Supabase SQL Editor (New query -> Run). Safe to run again.
-- Needs: customer_accounts.sql, push_subscriptions.sql, notification_history.sql.
--
--   >>>  DATA: running this file deletes NOTHING (no bill, payment, stock, customer, login or password is touched).
--        It adds one table (customer_notifications), two columns on push_subscriptions and the functions / triggers below.  <<<
--
-- The two kinds of notification:
--   * COMMON  = what the staff send from the admin "Send Push Notification" card: to EVERY phone that has the app (send-push function, unchanged
--               except: high priority + a one day time limit). It is also in the common list (sent_notifications) that every bell shows.
--   * PERSONAL = only for ONE logged-in customer: a payment reminder, a Happy Birthday wish, an "approved / verified" message, or a message the
--               staff type for him (send_customer_message). Each one is (1) saved in his personal list (customer_notifications) = shown in the bell
--               inside the app next to the popup, and (2) sent to his phone(s) by the push-outbox Edge Function.
--
-- How a phone is linked to a customer: when a customer is logged in AND has allowed notifications on the phone, the app saves the phone's push
-- address together with his login (customer_push_link). push_subscriptions.session_hash points at his login (customer_sessions);
-- when he logs out (or the login is closed) the link goes away by itself (on delete set null) and the phone only gets the COMMON notifications.
--
-- How a personal notification gets out: a row in customer_notifications (made by the triggers below, or by send_customer_message) rings the
-- push-outbox Edge Function through pg_net (asynchronous, after the saving is complete, never blocks or breaks the staff's action: every trigger
-- swallows its own errors); the function sends the push to the customer's linked phones and writes the result back (push_state).
--
-- The customer login: a saved login now lasts "for ever" (100 years from the day it is made; every use pushes the end again; was 1 year).
-- It ends only when the customer taps Logout, changes his password on another phone (the other phones are logged out),
-- the staff reset his password, or he deletes his account.
-- ============================================================================
do $$
begin
  if to_regclass('public.customer_accounts') is null or to_regclass('public.customer_sessions') is null or to_regclass('public.push_subscriptions') is null
     or to_regclass('public.customer_reminders') is null or to_regclass('public.birthday_wishes') is null or to_regclass('public.customer_corrections') is null
     or to_regprocedure('cust_session_mobile_(text)') is null or to_regprocedure('cust_due_json_(text)') is null then
    raise exception 'The customer accounts (customer_accounts.sql) / push subscriptions (push_subscriptions.sql) were not found. Run those files first. Nothing was installed.';
  end if;
end $$;

create schema if not exists extensions;
create extension if not exists pg_net with schema extensions;

-- ---------------------------------------------------------------- a push address can belong to a customer's saved login
alter table push_subscriptions add column if not exists session_hash text;
alter table push_subscriptions add column if not exists updated_at timestamptz not null default now();
do $$ begin
  alter table push_subscriptions add constraint push_subscriptions_session_fk foreign key (session_hash) references customer_sessions (token_hash) on delete set null;
exception when duplicate_object then null; end $$;
create index if not exists push_subscriptions_session_idx on push_subscriptions (session_hash) where session_hash is not null;

-- ---------------------------------------------------------------- the personal list (and the phone pushes still to send)
create table if not exists customer_notifications (
  id bigserial primary key,
  mobile text not null,
  kind text not null default 'message' check (kind in ('reminder', 'birthday', 'approval', 'message')),
  title text not null,
  body text not null,
  created_at timestamptz not null default now(),
  read_at timestamptz,
  push_state text not null default 'pending' check (push_state in ('pending', 'sending', 'sent', 'nodevice', 'failed')),
  push_attempts integer not null default 0,
  push_at timestamptz,
  ref_table text,
  ref_id bigint
);
create unique index if not exists customer_notifications_ref_uq on customer_notifications (ref_table, ref_id) where ref_table is not null;
create index if not exists customer_notifications_mobile_idx on customer_notifications (mobile, created_at desc);
create index if not exists customer_notifications_todo_idx on customer_notifications (id) where push_state in ('pending', 'sending');
alter table customer_notifications enable row level security;
revoke all on table customer_notifications from anon, authenticated;
revoke all on sequence customer_notifications_id_seq from anon, authenticated;
-- the personal list goes away together with the account (the same way the saved logins already do)
do $$ begin
  alter table customer_notifications add constraint customer_notifications_mobile_fkey foreign key (mobile) references customer_accounts (mobile) on delete cascade;
exception when duplicate_object then null; end $$;

-- ---------------------------------------------------------------- internal helpers (nobody outside can call them)
-- 1250 -> ₹1,250   12500.5 -> ₹12,500.50   125000 -> ₹1,25,000 (Indian grouping)
create or replace function cust_money_(p numeric) returns text language sql immutable as $$
  select '₹' || case when coalesce(p, 0) = trunc(coalesce(p, 0)) then to_char(coalesce(p, 0), 'FM99,99,99,99,99,990') else to_char(coalesce(p, 0), 'FM99,99,99,99,99,990.00') end
$$;

-- put one notification in a customer's personal list (the ring trigger then tells the phone-push function); one row per source (ref) at most
create or replace function cust_notify_(p_mobile text, p_kind text, p_title text, p_body text, p_ref_table text default null, p_ref_id bigint default null)
returns bigint language plpgsql security definer set search_path = public, extensions as $$
declare v_id bigint;
begin
  insert into customer_notifications (mobile, kind, title, body, ref_table, ref_id)
    values (p_mobile, p_kind, left(btrim(p_title), 120), left(btrim(p_body), 1500), p_ref_table, p_ref_id)
    on conflict (ref_table, ref_id) where ref_table is not null do nothing
    returning id into v_id;
  return v_id;
end $$;

-- rings the push-outbox Edge Function ONCE per saving (a bulk "send all reminders" saves many rows in one go: one ring is enough, because the
-- function runs after the saving is complete and takes everything that is waiting). Asynchronous: the request leaves after the saving is
-- complete and never delays or breaks it.
create or replace function trg_notify_ring_() returns trigger language plpgsql security definer set search_path = public, extensions as $$
begin
  if coalesce(current_setting('mw.ring_done', true), '') = '1' then return null; end if;
  begin
    perform net.http_post(url := 'https://lrrqdmmugvizkbjfwneb.supabase.co/functions/v1/push-outbox', body := '{}'::jsonb,
      headers := jsonb_build_object('Content-Type', 'application/json'), timeout_milliseconds := 30000);
    perform set_config('mw.ring_done', '1', true);
  exception when others then null;          -- the notification is saved in any case; the next ring sends it
  end;
  return null;
end $$;

-- a payment reminder the staff sent (customer_reminders)
create or replace function trg_reminder_notify_() returns trigger language plpgsql security definer set search_path = public, extensions as $$
declare v_due jsonb; v_n integer; v_amt numeric; v_txt text;
begin
  begin
    v_due := cust_due_json_(new.mobile);
    v_n := coalesce((v_due->>'dueBills')::integer, 0);
    v_amt := coalesce(new.due_amount, (v_due->>'totalDue')::numeric, 0);
    v_txt := coalesce(nullif(btrim(new.message), ''), 'Kripya jaldi clear kar do. Dhanyavaad!');
    perform cust_notify_(new.mobile, 'reminder', '🔔 Payment reminder',
      case when v_n >= 1 then 'Aapke ' || v_n || ' bill' || case when v_n = 1 then '' else 's' end || ' ka ' else 'Aapka ' end || cust_money_(v_amt) || ' payment baaki hai. ' || v_txt,
      'customer_reminders', new.id);
  exception when others then null;
  end;
  return null;
end $$;

-- a Happy Birthday wish the staff sent to his app (birthday_wishes, channel 'app')
create or replace function trg_birthday_notify_() returns trigger language plpgsql security definer set search_path = public, extensions as $$
declare v_name text; v_txt text;
begin
  begin
    select coalesce(nullif(btrim(c.name), ''), nullif(btrim(a.name), ''), '') into v_name from customer_accounts a left join customers c on c.mobile = a.mobile where a.mobile = new.mobile;
    v_name := coalesce(v_name, '');
    v_txt := coalesce(nullif(btrim(new.message), ''), 'Happy Birthday' || case when v_name = '' then '' else ' ' || v_name end || E'!\n\nजन्मदिन की हार्दिक शुभकामनाएँ! - Mahakal Wellness');
    perform cust_notify_(new.mobile, 'birthday', '🎉 Happy Birthday' || case when v_name = '' then '' else ', ' || v_name end || '! 🎉', v_txt, 'birthday_wishes', new.id);
  exception when others then null;
  end;
  return null;
end $$;

-- the staff verified his login (not when it comes together with an approved correction: that one has its own message)
create or replace function trg_account_verified_notify_() returns trigger language plpgsql security definer set search_path = public, extensions as $$
begin
  begin
    if not exists (select 1 from customer_corrections k where k.mobile = new.mobile and k.status = 'Pending') then
      perform cust_notify_(new.mobile, 'approval', '✅ Aapka account verify ho gaya', 'Hamari team ne aapka account verify kar diya hai. Ab aap apne bills aur offer progress dekh sakte ho.');
    end if;
  exception when others then null;
  end;
  return null;
end $$;

-- the staff approved the details he typed at registration
create or replace function trg_correction_approved_notify_() returns trigger language plpgsql security definer set search_path = public, extensions as $$
begin
  begin
    perform cust_notify_(new.mobile, 'approval', '✅ Aapki details approve ho gayi', 'Hamari team ne aapki details check karke approve kar di hain. Ab aap apne bills aur offer progress dekh sakte ho.', 'customer_corrections', new.id);
  exception when others then null;
  end;
  return null;
end $$;

revoke all on function cust_money_(numeric) from public, anon, authenticated;
revoke all on function cust_notify_(text, text, text, text, text, bigint) from public, anon, authenticated;
revoke all on function trg_notify_ring_() from public, anon, authenticated;
revoke all on function trg_reminder_notify_() from public, anon, authenticated;
revoke all on function trg_birthday_notify_() from public, anon, authenticated;
revoke all on function trg_account_verified_notify_() from public, anon, authenticated;
revoke all on function trg_correction_approved_notify_() from public, anon, authenticated;
grant execute on function cust_money_(numeric) to service_role;
grant execute on function cust_notify_(text, text, text, text, text, bigint) to service_role;

create or replace trigger customer_reminders_notify after insert on customer_reminders for each row execute function trg_reminder_notify_();
create or replace trigger birthday_wishes_notify after insert on birthday_wishes for each row when (new.channel = 'app') execute function trg_birthday_notify_();
create or replace trigger customer_accounts_verified_notify after update of verified on customer_accounts for each row when (old.verified is distinct from new.verified and new.verified) execute function trg_account_verified_notify_();
create or replace trigger customer_corrections_approved_notify after update of status on customer_corrections for each row when (old.status = 'Pending' and new.status = 'Approved') execute function trg_correction_approved_notify_();
create or replace trigger customer_notifications_ring after insert on customer_notifications referencing new table as new_rows for each statement execute function trg_notify_ring_();

-- ---------------------------------------------------------------- the customer's own functions (open to the public pages, token based)
-- the phone's push address + his login: called when he is logged in and notifications are allowed on the phone (also with a missing / ended login: then it is saved as a COMMON address only)
create or replace function customer_push_link(p_token text, p_endpoint text, p_p256dh_key text, p_auth_key text) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_m text := cust_session_mobile_(p_token); v_h text;
begin
  if coalesce(p_endpoint, '') = '' or coalesce(p_p256dh_key, '') = '' or coalesce(p_auth_key, '') = '' then raise exception 'The notification address is missing.'; end if;
  if length(p_endpoint) > 2000 or length(p_p256dh_key) > 400 or length(p_auth_key) > 200 then raise exception 'The notification address is too long.'; end if;
  if v_m is not null then v_h := encode(digest(p_token, 'sha256'), 'hex'); end if;
  insert into push_subscriptions (endpoint, p256dh_key, auth_key, session_hash, updated_at) values (p_endpoint, p_p256dh_key, p_auth_key, v_h, now())
    on conflict (endpoint) do update set p256dh_key = excluded.p256dh_key, auth_key = excluded.auth_key, session_hash = coalesce(excluded.session_hash, push_subscriptions.session_hash), updated_at = now();
  return jsonb_build_object('ok', true, 'linked', v_m is not null);
end $$;

-- his personal list, newest first (the unread count is the number that is not read yet)
create or replace function customer_get_notifications(p_token text, p_limit integer default 40) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_m text := cust_session_mobile_(p_token);
begin
  if v_m is null then raise exception 'SESSION_EXPIRED'; end if;
  return jsonb_build_object(
    'unread', (select count(*) from customer_notifications n where n.mobile = v_m and n.read_at is null),
    'items', coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'kind', x.kind, 'title', x.title, 'body', x.body, 'createdAt', x.created_at, 'readAt', x.read_at) order by x.created_at desc, x.id desc)
      from (select * from customer_notifications n where n.mobile = v_m order by n.created_at desc, n.id desc limit least(greatest(coalesce(p_limit, 40), 1), 100)) x), '[]'::jsonb));
end $$;

-- he opened them (p_ids = which ones; empty = all of his)
create or replace function customer_mark_notifications_read(p_token text, p_ids bigint[] default null) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_m text := cust_session_mobile_(p_token); v_n integer;
begin
  if v_m is null then raise exception 'SESSION_EXPIRED'; end if;
  update customer_notifications set read_at = now() where mobile = v_m and read_at is null and (p_ids is null or id = any (p_ids));
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'marked', v_n);
end $$;

revoke all on function customer_push_link(text, text, text, text) from public;
revoke all on function customer_get_notifications(text, integer) from public;
revoke all on function customer_mark_notifications_read(text, bigint[]) from public;
grant execute on function customer_push_link(text, text, text, text) to anon, authenticated;
grant execute on function customer_get_notifications(text, integer) to anon, authenticated;
grant execute on function customer_mark_notifications_read(text, bigint[]) to anon, authenticated;

-- closing the popup also reads the same notification in his list (so he is not told twice)
create or replace function customer_ack_reminder(p_token text, p_id bigint) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_m text := cust_session_mobile_(p_token);
begin
  if v_m is null then raise exception 'SESSION_EXPIRED'; end if;
  update customer_reminders set seen_at = now() where id = p_id and mobile = v_m and seen_at is null;
  update customer_notifications set read_at = now() where ref_table = 'customer_reminders' and ref_id = p_id and mobile = v_m and read_at is null;
  return jsonb_build_object('ok', true);
end $$;
create or replace function customer_ack_birthday(p_token text, p_id bigint) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_m text := cust_session_mobile_(p_token);
begin
  if v_m is null then raise exception 'SESSION_EXPIRED'; end if;
  update birthday_wishes set seen_at = now() where id = p_id and mobile = v_m and channel = 'app' and seen_at is null;
  update customer_notifications set read_at = now() where ref_table = 'birthday_wishes' and ref_id = p_id and mobile = v_m and read_at is null;
  return jsonb_build_object('ok', true);
end $$;

-- "Delete my account" needs no change: his personal list is removed with the account (customer_notifications_mobile_fkey, on delete cascade)

-- ---------------------------------------------------------------- the staff's function (logged-in only): a personal message for one or more customers
create or replace function send_customer_message(p_mobiles text[], p_title text, p_body text) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare m text; v_t text := btrim(coalesce(p_title, '')); v_b text := btrim(coalesce(p_body, '')); v_sent integer := 0; v_nologin integer := 0; v_list text[] := '{}'; v_phones integer := 0;
begin
  if auth.uid() is null then raise exception 'Staff only.'; end if;
  if v_t = '' then raise exception 'Please enter a title.'; end if;
  if v_b = '' then raise exception 'Please enter the message.'; end if;
  if length(v_t) > 80 then raise exception 'The title is too long (80 characters at most).'; end if;
  if length(v_b) > 500 then raise exception 'The message is too long (500 characters at most).'; end if;
  if coalesce(array_length(p_mobiles, 1), 0) = 0 then raise exception 'Enter at least one mobile number.'; end if;
  if array_length(p_mobiles, 1) > 200 then raise exception 'Too many customers at once (200 at most).'; end if;
  for m in select distinct cust_norm_mobile_(x) from unnest(p_mobiles) as x loop
    if m !~ '^[0-9]{10}$' or not exists (select 1 from customer_accounts a where a.mobile = m and a.verified) then v_nologin := v_nologin + 1; continue; end if;
    perform cust_notify_(m, 'message', v_t, v_b);
    v_sent := v_sent + 1; v_list := v_list || m;
  end loop;
  select count(distinct s.mobile) into v_phones from push_subscriptions ps join customer_sessions s on s.token_hash = ps.session_hash where s.mobile = any (v_list) and s.expires_at > now();
  return jsonb_build_object('sent', v_sent, 'noLogin', v_nologin, 'phones', v_phones);
end $$;
revoke all on function send_customer_message(text[], text, text) from public, anon;
grant execute on function send_customer_message(text[], text, text) to authenticated, service_role;

-- how many customers have a phone linked right now (for the admin card)
create or replace function get_customer_push_count() returns integer language plpgsql stable security definer set search_path = public, extensions as $$
begin
  if auth.uid() is null then raise exception 'Staff only.'; end if;
  return (select count(distinct s.mobile)::integer from push_subscriptions ps join customer_sessions s on s.token_hash = ps.session_hash where s.expires_at > now());
end $$;
revoke all on function get_customer_push_count() from public, anon;
grant execute on function get_customer_push_count() to authenticated, service_role;

-- ---------------------------------------------------------------- for the push-outbox Edge Function only (service role)
-- takes the personal notifications that wait for their phone push (up to p_limit), marks them "sending", and returns each with the phones of his live logins
create or replace function push_outbox_claim(p_limit integer default 50) returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_rows jsonb;
begin
  update customer_notifications set push_state = 'failed' where push_state in ('pending', 'sending') and created_at < now() - interval '2 days';
  with c as (
    select n.id from customer_notifications n
    where (n.push_state = 'pending' or (n.push_state = 'sending' and n.push_at < now() - interval '5 minutes')) and n.push_attempts < 4
    order by n.id limit least(greatest(coalesce(p_limit, 50), 1), 100) for update skip locked
  ), u as (
    update customer_notifications n set push_state = 'sending', push_at = now(), push_attempts = n.push_attempts + 1 from c where n.id = c.id returning n.*
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', u.id, 'mobile', u.mobile, 'kind', u.kind, 'title', u.title, 'body', u.body, 'attempts', u.push_attempts,
      'subs', coalesce((select jsonb_agg(jsonb_build_object('endpoint', ps.endpoint, 'p256dh', ps.p256dh_key, 'auth', ps.auth_key))
                        from push_subscriptions ps join customer_sessions s on s.token_hash = ps.session_hash where s.mobile = u.mobile and s.expires_at > now()), '[]'::jsonb)) order by u.id), '[]'::jsonb)
    into v_rows from u;
  return v_rows;
end $$;

-- writes the result back: p_results = [{id, state}] with state sent / nodevice / retry / failed; p_dead = push addresses the phone company says are gone (removed)
create or replace function push_outbox_finish(p_results jsonb, p_dead text[] default '{}') returns void language plpgsql security definer set search_path = public, extensions as $$
declare r jsonb;
begin
  for r in select * from jsonb_array_elements(coalesce(p_results, '[]'::jsonb)) loop
    update customer_notifications set push_state = case r->>'state' when 'sent' then 'sent' when 'nodevice' then 'nodevice'
        when 'retry' then case when push_attempts >= 3 then 'failed' else 'pending' end else 'failed' end
      where id = (r->>'id')::bigint;
  end loop;
  if coalesce(array_length(p_dead, 1), 0) > 0 then delete from push_subscriptions where endpoint = any (p_dead); end if;
end $$;
revoke all on function push_outbox_claim(integer) from public, anon, authenticated;
revoke all on function push_outbox_finish(jsonb, text[]) from public, anon, authenticated;
grant execute on function push_outbox_claim(integer) to service_role;
grant execute on function push_outbox_finish(jsonb, text[]) to service_role;

-- ---------------------------------------------------------------- the customer login never ends by itself
-- (a login is used up only by Logout / a password change on another phone / a password reset by the staff / deleting the account)
-- every NEW login is born with the long end date, whichever function makes it (login, register, change password ...)
create or replace function trg_session_long_() returns trigger language plpgsql security definer set search_path = public, extensions as $$
begin
  new.expires_at := now() + interval '100 years';
  return new;
end $$;
revoke all on function trg_session_long_() from public, anon, authenticated;
create or replace trigger customer_sessions_long before insert on customer_sessions for each row execute function trg_session_long_();
create or replace function cust_session_mobile_(p_token text) returns text language plpgsql volatile security definer set search_path = public, extensions as $$
declare v_h text; v_m text;
begin
  if p_token is null or length(p_token) < 20 then return null; end if;
  v_h := encode(digest(p_token, 'sha256'), 'hex');
  select mobile into v_m from customer_sessions where token_hash = v_h and expires_at > now();
  if v_m is null then return null; end if;
  update customer_sessions set last_seen_at = now(), expires_at = now() + interval '100 years' where token_hash = v_h and last_seen_at < now() - interval '1 hour';
  return v_m;
end $$;
-- the logins that are saved right now get the same (they would end after the old 1 year)
update customer_sessions set expires_at = now() + interval '100 years' where expires_at < now() + interval '99 years' and expires_at > now();
