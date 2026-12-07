-- ============================================================================
-- CLOSE THE STAFF FUNCTIONS TO THE PUBLIC  (anyone who opens your website can reach the "public key")
--
--   >>>  THIS FILE DOES NOT CHANGE, DELETE OR RESET ANY DATA.  <<<
--   It only changes WHO IS ALLOWED TO CALL which function. Bills, payments, stock, customers, settings: nothing is touched.
--
-- Why: until now every function in the database could be called by anyone who knows the website's public key (it is inside the page
-- source) - including save_invoice, delete_bill_completely and reset_all_sales_data (which erases every bill and payment).
--
-- After this file:
--   * the 36 functions the PUBLIC pages really use stay open (order form, front page, public bill, hall booking, notifications)
--   * every other function can be called only by LOGGED-IN users (your staff screens) - nothing changes for them
--   * the one-time tools reset_all_sales_data and fix_duplicate_approval_saves can be called by NOBODY through the website
--   * 7 old public functions that no page uses any more (the old official-work / direct-save flow) are closed too
--
-- UNDO - puts every function back exactly as it was before (one line, run it if anything ever looks wrong):
--     grant execute on all functions in schema public to public, anon, authenticated, service_role;
--
-- Safe to run again. Before it changes anything it checks that no table rule / default used by the PUBLIC (a rule that needs no login) depends
-- on a function it is about to close; if one does, it STOPS and tells you which - nothing is changed.
-- (Table rules that ask for a login, like  using (auth.uid() is not null),  let the public in nowhere, so they are not a reason to stop.)
-- The last table shows every function that matters with OK / CHECK. Everything should say OK.
-- ============================================================================

do $$
declare
  public_fns text[] := array['create_hall_booking', 'customer_delete_account', 'get_app_look', 'get_bills_by_mobile', 'get_customer_for_order', 'get_hall_availability', 'customer_ack_birthday', 'customer_ack_reminder', 'customer_change_password', 'customer_complete_profile', 'customer_set_whatsapp', 'customer_forgot_password', 'customer_get_bills', 'customer_get_offers', 'customer_login', 'customer_logout', 'customer_me', 'customer_register', 'customer_set_photo', 'customer_push_link', 'customer_get_notifications', 'customer_mark_notifications_read', 'get_public_bill_status', 'get_public_order_link', 'get_public_order_status', 'get_public_payment_info', 'get_public_product_catalog', 'get_public_products_for_order', 'get_recent_notifications', 'public_utr_in_use', 'save_public_order_payment', 'save_public_order_request', 'save_push_subscription', 'submit_customer_query', 'verify_admin_link_code', 'payment_proof_link_public'];
  owner_only text[] := array['reset_all_sales_data', 'fix_duplicate_approval_saves'];
  r record; keep text[]; g text; bad text;
  n_closed int := 0; n_owner int := 0;
  all_roles text;
begin
  -- the functions this file may close: ordinary functions of this database in schema public (not extension functions, not trigger functions)
  drop table if exists _lock_candidates;
  create temp table _lock_candidates as
    select p.oid as fn_oid, p.proname, p.oid::regprocedure::text as sig, p.prosecdef, p.prosrc
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
       and p.prorettype not in ('trigger'::regtype, 'event_trigger'::regtype)
       and pg_get_userbyid(p.proowner) = current_user
       and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e');

  -- CHECK 1: a table rule (policy) that applies to the public must not use a function that is about to be closed
  select string_agg(format('%s (rule "%s" on table %s)', c.proname, pol.policyname, pol.tablename), '; ') into bad
    from _lock_candidates c
    join pg_policies pol on (pol.qual ~* ('(^|[^a-z0-9_])' || c.proname || '\s*\(') or pol.with_check ~* ('(^|[^a-z0-9_])' || c.proname || '\s*\('))
   where c.proname <> all(public_fns) and ('anon' = any(pol.roles) or 'public' = any(pol.roles))
     and (coalesce(pol.qual, '') || ' ' || coalesce(pol.with_check, '')) !~* 'auth\s*\.\s*(uid|role|jwt|email)\s*\(';     -- a rule that asks for a login (auth.uid() ...) lets the public in nowhere
  if bad is not null then
    raise exception 'NOTHING WAS CHANGED. A table rule that the public pages use depends on a function this file would close: %', bad;
  end if;

  -- CHECK 2: a table the public can ADD rows to must not have a default value or check that uses a function that is about to be closed
  select string_agg(format('%s.%s uses %s', cl.relname, coalesce(a.attname, 'a check'), c.proname), '; ') into bad
    from _lock_candidates c
    join (select distinct tablename from pg_policies where upper(cmd) in ('INSERT', 'ALL') and ('anon' = any(roles) or 'public' = any(roles)) and schemaname = 'public'
             and (coalesce(qual, '') || ' ' || coalesce(with_check, '')) !~* 'auth\s*\.\s*(uid|role|jwt|email)\s*\(') pt on true
    join pg_class cl on cl.relname = pt.tablename and cl.relnamespace = 'public'::regnamespace
    left join pg_attrdef d on d.adrelid = cl.oid
    left join pg_attribute a on a.attrelid = d.adrelid and a.attnum = d.adnum
   where c.proname <> all(public_fns)
     and ( (d.adbin is not null and pg_get_expr(d.adbin, d.adrelid) ~* ('(^|[^a-z0-9_])' || c.proname || '\s*\('))
        or exists (select 1 from pg_constraint k where k.conrelid = cl.oid and k.contype = 'c' and pg_get_constraintdef(k.oid) ~* ('(^|[^a-z0-9_])' || c.proname || '\s*\(')) );
  if bad is not null then
    raise exception 'NOTHING WAS CHANGED. A table the public can add rows to depends on a function this file would close: %', bad;
  end if;

  -- CHECK 3: a public function that runs with the CALLER'S rights must not call a function that is about to be closed
  select string_agg(p.proname || ' calls ' || c.proname, '; ') into bad
    from _lock_candidates p join _lock_candidates c on c.proname <> all(public_fns) and p.prosrc ~* ('(^|[^a-z0-9_])' || c.proname || '\s*\(')
   where p.proname = any(public_fns) and not p.prosecdef;
  if bad is not null then
    raise exception 'NOTHING WAS CHANGED. A public function that runs with the caller''s own rights uses a function this file would close: %', bad;
  end if;

  -- the roles that must keep working are the ones that can run a function today (they keep it); only the public (anon) loses it
  select string_agg(quote_ident(rolname), ', ') into all_roles from pg_roles where rolname in ('anon', 'authenticated', 'service_role');

  for r in select * from _lock_candidates where proname <> all(public_fns) and proname <> all(owner_only) order by sig loop
    keep := array(select rolname::text from pg_roles ro where ro.rolname <> 'anon' and not ro.rolsuper and ro.rolname !~ '^pg_' and has_function_privilege(ro.rolname, r.fn_oid, 'execute'));
    execute format('revoke execute on function %s from public, anon', r.sig);
    foreach g in array keep loop execute format('grant execute on function %s to %I', r.sig, g); end loop;
    n_closed := n_closed + 1;
  end loop;

  -- the one-time tools no screen uses: nobody through the website (only the database owner)
  for r in select * from _lock_candidates where proname = any(owner_only) order by sig loop
    execute format('revoke execute on function %s from public, %s', r.sig, all_roles);
    n_owner := n_owner + 1;
  end loop;

  drop table if exists _lock_candidates;
  raise notice 'closed to the public: % functions; owner-only tools: %', n_closed, n_owner;
end $$;

-- ---------------------------------------------------------------- the result: every function that matters, OK or CHECK
with watch as (
  select unnest(array['create_hall_booking', 'customer_delete_account', 'get_app_look', 'get_bills_by_mobile', 'get_customer_for_order', 'get_hall_availability', 'customer_ack_birthday', 'customer_ack_reminder', 'customer_change_password', 'customer_complete_profile', 'customer_set_whatsapp', 'customer_forgot_password', 'customer_get_bills', 'customer_get_offers', 'customer_login', 'customer_logout', 'customer_me', 'customer_register', 'customer_set_photo', 'customer_push_link', 'customer_get_notifications', 'customer_mark_notifications_read', 'get_public_bill_status', 'get_public_order_link', 'get_public_order_status', 'get_public_payment_info', 'get_public_product_catalog', 'get_public_products_for_order', 'get_recent_notifications', 'public_utr_in_use', 'save_public_order_payment', 'save_public_order_request', 'save_push_subscription', 'submit_customer_query', 'verify_admin_link_code', 'payment_proof_link_public']) as fname, 'public page uses it - must stay OPEN' as kind, true as want_anon
  union all select unnest(array['get_public_order_receipt', 'mark_order_payment_intent', 'mark_public_order_payment_intent', 'save_order_official_entry', 'save_order_official_prefill', 'save_public_order', 'save_public_order_official_entry']), 'old public function, no page uses it - closed', false
  union all select unnest(array['reset_all_sales_data', 'fix_duplicate_approval_saves']), 'one-time tool - nobody via the website', false
  union all select unnest(array['save_invoice', 'confirm_delivery', 'approve_public_order', 'delete_bill_completely', 'cancel_bill', 'edit_bill', 'add_payment', 'change_bill_date', 'replace_bill_cash_memos', 'save_purchase_bill', 'delete_expense', 'add_wallet_credit', 'next_invoice_no']), 'staff function - closed to the public', false
)
select w.kind, p.proname as function_name, has_function_privilege('anon', p.oid, 'execute') as public_can_run,
       has_function_privilege('authenticated', p.oid, 'execute') as logged_in_staff_can_run,
       case when has_function_privilege('anon', p.oid, 'execute') = w.want_anon
             and (w.kind like 'one-time%' or w.kind like 'old public%' or has_function_privilege('authenticated', p.oid, 'execute'))
            then 'OK' else 'CHECK' end as result
  from watch w join pg_proc p on p.proname = w.fname and p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
 order by (case when has_function_privilege('anon', p.oid, 'execute') = w.want_anon then 1 else 0 end), w.kind, p.proname;
