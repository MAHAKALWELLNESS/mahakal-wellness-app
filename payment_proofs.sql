-- ============================================================================
-- PAYMENT SCREENSHOTS FOR EVERY ONLINE PAYMENT: keep the screenshot and everything that was read from it
--
--   >>>  THIS FILE ONLY ADDS NEW THINGS.  It does not change, delete or reset any bill, payment, wallet, expense, booking or stock.  <<<
--   (It is already installed on your live database - it was applied for you. This copy is only for your records / a fresh database.)
--
--   What it adds
--     * table payment_proofs  - one row per screenshot: the picture's file name (the picture itself lives in the private bucket "payment-proofs"),
--       what the reader found (status, UTR, amount, date, time, who PAID - name / UPI id / mobile / bank - and who RECEIVED, the app, the mode,
--       the other transaction id, the remark) and where the screenshot was used (bill payment, hall booking, wallet, expense ... + a readable line).
--       "saved_utr / saved_amount" are what was finally saved with the entry, so a difference between the picture and the entry can be seen later.
--     * payment_proof_reads.staff_id - the screenshot reader counts a logged-in staff member separately from the public order form
--     * functions: payment_proof_link, payment_proof_link_public, payment_proofs_list, payment_proofs_for, payment_utr_usage
--   Who may do what: the table itself cannot be read by anybody through the website; the functions below are for LOGGED-IN staff only
--   (franchisee screenshots: the main admin only). The one public function (payment_proof_link_public) can only attach a screenshot to the
--   hall booking its own customer has just made.
-- Safe to run again.
-- ============================================================================

alter table payment_proof_reads add column if not exists staff_id uuid;
create index if not exists payment_proof_reads_staff_idx on payment_proof_reads (staff_id, created_at) where staff_id is not null;

create table if not exists payment_proofs (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  source text not null default 'staff' check (source in ('staff', 'public')),
  created_by uuid,                       -- the staff login that added the screenshot (empty: a customer on a public page)
  created_by_name text,
  kind text check (kind is null or kind ~ '^[a-z_]{2,40}$'),   -- where it was added: bill_payment, bill_edit, bill_refund, payment_fix, payment_edit, franchisee, hall_booking, hall_balance, hall_public, wallet_add, wallet_withdraw, expense, expense_edit, market_purchase_mahakal, market_purchase_self
  ref_id text,                           -- bill no / hall booking number ... of the entry it belongs to (when there is one)
  ref_label text,                        -- a readable line, e.g. "Bill 1234 - Ramesh"
  linked_at timestamptz,                 -- set when the entry was really saved (a screenshot that was read but never saved stays empty)
  mobile text,                           -- the customer's 10-digit mobile (public pages)
  proof_path text,                       -- the file in the private bucket payment-proofs
  read_ok boolean not null default false,
  is_payment_screenshot boolean,
  status text,
  utr text,
  amount numeric,
  pay_date date,
  pay_time text,
  paid_at timestamptz,
  payer_name text, payer_upi_id text, payer_mobile text, payer_account text, payer_app text,
  payee_name text, payee_upi_id text, payee_account text,
  pay_mode text, txn_id text, remark text, notes text,
  saved_utr text, saved_amount numeric,
  read_raw jsonb
);
create index if not exists payment_proofs_created_idx on payment_proofs (created_at desc);
create index if not exists payment_proofs_utr_idx on payment_proofs (upper(utr)) where utr is not null;
create index if not exists payment_proofs_saved_utr_idx on payment_proofs (upper(saved_utr)) where saved_utr is not null;
create index if not exists payment_proofs_ref_idx on payment_proofs (ref_id, kind) where ref_id is not null;
alter table payment_proofs enable row level security;
revoke all on table payment_proofs from anon, authenticated;

-- ---------------------------------------------------------------- the entry was saved: attach the screenshot to it (staff)
create or replace function payment_proof_link(p_proof_id uuid, p_kind text, p_ref_id text, p_label text, p_saved_utr text default null, p_saved_amount numeric default null)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  if auth.uid() is null then raise exception 'Please log in.'; end if;
  update payment_proofs set
    kind = coalesce(nullif(btrim(coalesce(p_kind, '')), ''), kind),
    ref_id = nullif(btrim(coalesce(p_ref_id, '')), ''),
    ref_label = left(nullif(btrim(coalesce(p_label, '')), ''), 300),
    saved_utr = nullif(upper(regexp_replace(coalesce(p_saved_utr, ''), '\s', '', 'g')), ''),
    saved_amount = p_saved_amount,
    linked_at = now()
  where id = p_proof_id and source = 'staff';
end $$;

-- ---------------------------------------------------------------- the customer's own hall booking was made: attach the screenshot (public page)
create or replace function payment_proof_link_public(p_proof_id uuid, p_mobile text, p_ref_id text, p_label text, p_saved_utr text default null, p_saved_amount numeric default null)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare v_mobile text := right(regexp_replace(coalesce(p_mobile, ''), '\D', '', 'g'), 10);
begin
  if length(v_mobile) <> 10 then return; end if;
  update payment_proofs set
    ref_id = nullif(btrim(coalesce(p_ref_id, '')), ''),
    ref_label = left(nullif(btrim(coalesce(p_label, '')), ''), 300),
    saved_utr = nullif(upper(regexp_replace(coalesce(p_saved_utr, ''), '\s', '', 'g')), ''),
    saved_amount = p_saved_amount,
    linked_at = now()
  where id = p_proof_id and source = 'public' and kind = 'hall_public' and linked_at is null and mobile = v_mobile and created_at > now() - interval '3 hours';
end $$;

-- ---------------------------------------------------------------- one screenshot as the screens show it (shared by the two readers below)
create or replace function payment_proof_json_(p payment_proofs) returns jsonb language sql immutable as $$
  select jsonb_build_object(
    'src', 'proof', 'id', p.id::text, 'created_at', p.created_at, 'sort_at', coalesce(p.paid_at, p.created_at),
    'kind', p.kind, 'ref_id', p.ref_id, 'ref_label', p.ref_label, 'linked', p.linked_at is not null, 'source', p.source,
    'status', p.status, 'utr', p.utr, 'amount', p.amount, 'pay_date', p.pay_date::text, 'pay_time', p.pay_time,
    'payer_name', p.payer_name, 'payer_upi_id', p.payer_upi_id, 'payer_mobile', p.payer_mobile, 'payer_account', p.payer_account, 'payer_app', p.payer_app,
    'payee_name', p.payee_name, 'payee_upi_id', p.payee_upi_id, 'payee_account', p.payee_account,
    'pay_mode', p.pay_mode, 'txn_id', p.txn_id, 'remark', p.remark, 'notes', p.notes,
    'saved_utr', p.saved_utr, 'saved_amount', p.saved_amount, 'proof_path', p.proof_path, 'read_ok', p.read_ok,
    'is_payment_screenshot', p.is_payment_screenshot, 'by', p.created_by_name, 'mobile', p.mobile)
$$;

-- ---------------------------------------------------------------- the list of all screenshots (screen: Payment Statement > Screenshots)
-- also lists the screenshots customers attached on the public Order Form (public_orders), so everything is in one place
create or replace function payment_proofs_list(p_q text default null, p_from date default null, p_to date default null, p_kind text default null, p_include_unlinked boolean default false, p_limit integer default 150)
returns jsonb language plpgsql stable security definer set search_path = public, extensions as $$
declare
  v_q text := lower(btrim(coalesce(p_q, ''))); v_su boolean := coalesce(is_super_admin_(), false); v_lim integer := least(greatest(coalesce(p_limit, 150), 1), 500); v_out jsonb;
begin
  if auth.uid() is null then raise exception 'Please log in.'; end if;
  with src as (
    select payment_proof_json_(p) as j, coalesce(p.paid_at, p.created_at) as sort_at,
           lower(concat_ws(' ', p.utr, p.amount::text, p.payer_name, p.payer_upi_id, p.payer_mobile, p.payee_name, p.ref_label, p.ref_id, p.saved_utr, p.txn_id, p.mobile, p.kind)) as hay
      from payment_proofs p
     where (v_su or coalesce(p.kind, '') <> 'franchisee')
       and (p_include_unlinked or p.linked_at is not null)
    union all
    select jsonb_build_object(
             'src', 'order', 'id', o.id::text, 'created_at', o.created_at, 'sort_at', coalesce(o.paid_at, o.created_at),
             'kind', 'order_form', 'ref_id', o.approved_invoice_no, 'linked', true, 'source', 'public',
             'ref_label', 'Order form - ' || coalesce(o.customer_name, '') || ' ' || coalesce(o.mobile, ''),
             'status', o.proof_read->'read'->>'status', 'utr', coalesce(o.proof_read->'read'->>'utr', o.utr_no),
             'amount', case when (o.proof_read->'read'->>'amount') ~ '^[0-9]+(\.[0-9]+)?$' then (o.proof_read->'read'->>'amount')::numeric else null end,
             'pay_date', o.proof_read->'read'->>'date', 'pay_time', o.proof_read->'read'->>'time',
             'payer_name', o.proof_read->'read'->>'payer_name', 'payer_upi_id', o.proof_read->'read'->>'payer_upi_id', 'payer_mobile', o.proof_read->'read'->>'payer_mobile',
             'payer_account', o.proof_read->'read'->>'payer_account', 'payer_app', o.proof_read->'read'->>'payer_app',
             'payee_name', o.proof_read->'read'->>'payee_name', 'payee_upi_id', o.proof_read->'read'->>'payee_upi_id', 'payee_account', o.proof_read->'read'->>'payee_account',
             'pay_mode', o.proof_read->'read'->>'pay_mode', 'txn_id', o.proof_read->'read'->>'txn_id', 'remark', o.proof_read->'read'->>'remark',
             'saved_utr', o.utr_no, 'saved_amount', o.reported_amount, 'proof_path', o.proof_path, 'read_ok', (o.proof_read->'read') is not null,
             'by', null, 'mobile', o.mobile) as j,
           coalesce(o.paid_at, o.created_at) as sort_at,
           lower(concat_ws(' ', o.utr_no, o.proof_read->'read'->>'utr', o.reported_amount::text, o.customer_name, o.mobile, o.approved_invoice_no, o.proof_read->'read'->>'payer_name', o.proof_read->'read'->>'payee_name', 'order_form')) as hay
      from public_orders o
     where o.proof_path is not null
  ), pick as (
    select j, sort_at from src
     where (v_q = '' or position(v_q in hay) > 0)
       and (p_kind is null or p_kind = '' or j->>'kind' = p_kind)
       and (p_from is null or (sort_at at time zone 'Asia/Kolkata')::date >= p_from)
       and (p_to is null or (sort_at at time zone 'Asia/Kolkata')::date <= p_to)
     order by sort_at desc
     limit v_lim
  )
  select coalesce(jsonb_agg(j order by sort_at desc), '[]'::jsonb) into v_out from pick;
  return v_out;
end $$;

-- ---------------------------------------------------------------- the screenshots of one entry (a bill, a hall booking ...)
create or replace function payment_proofs_for(p_kinds text[], p_ref_id text)
returns jsonb language plpgsql stable security definer set search_path = public, extensions as $$
declare v_su boolean := coalesce(is_super_admin_(), false); v_out jsonb;
begin
  if auth.uid() is null then raise exception 'Please log in.'; end if;
  if coalesce(btrim(p_ref_id), '') = '' then return '[]'::jsonb; end if;
  select coalesce(jsonb_agg(payment_proof_json_(p) order by p.created_at desc), '[]'::jsonb) into v_out
    from payment_proofs p
   where p.linked_at is not null and p.ref_id = btrim(p_ref_id)
     and (p_kinds is null or p.kind = any(p_kinds))
     and (v_su or coalesce(p.kind, '') <> 'franchisee');
  return v_out;
end $$;

-- ---------------------------------------------------------------- where has this UTR been used already?  (a warning only - never blocks)
create or replace function payment_utr_usage(p_utr text, p_exclude uuid default null)
returns jsonb language plpgsql stable security definer set search_path = public, extensions as $$
declare u text := upper(regexp_replace(coalesce(p_utr, ''), '\s', '', 'g')); v_su boolean := coalesce(is_super_admin_(), false); v_out jsonb;
begin
  if auth.uid() is null then raise exception 'Please log in.'; end if;
  if length(u) < 6 then return '[]'::jsonb; end if;
  select coalesce(jsonb_agg(r), '[]'::jsonb) into v_out from (
    select jsonb_build_object('where', 'Bill payment', 'ref', p.invoice_no, 'amount', p.amount, 'on', to_char(p.payment_date at time zone 'Asia/Kolkata', 'YYYY-MM-DD')) as r
      from payments p where upper(regexp_replace(coalesce(p.utr_no, ''), '\s', '', 'g')) = u and p.reversal_of is null
    union all
    select jsonb_build_object('where', 'Online refund of a bill', 'ref', l.invoice_no, 'amount', l.refund_online, 'on', to_char(l.event_date at time zone 'Asia/Kolkata', 'YYYY-MM-DD'))
      from bill_edit_log l where upper(regexp_replace(coalesce(l.refund_utr, ''), '\s', '', 'g')) = u
    union all
    select jsonb_build_object('where', 'Hall booking advance', 'ref', h.id::text, 'amount', h.advance_amount, 'on', to_char(h.created_at at time zone 'Asia/Kolkata', 'YYYY-MM-DD'))
      from hall_bookings h where upper(regexp_replace(coalesce(h.advance_utr, ''), '\s', '', 'g')) = u
    union all
    select jsonb_build_object('where', 'Hall booking balance', 'ref', h.id::text, 'amount', h.balance_paid, 'on', to_char(h.balance_paid_at at time zone 'Asia/Kolkata', 'YYYY-MM-DD'))
      from hall_bookings h where upper(regexp_replace(coalesce(h.balance_utr, ''), '\s', '', 'g')) = u
    union all
    select jsonb_build_object('where', 'Franchisee entry', 'ref', f.id::text, 'amount', f.online, 'on', f.entry_date::text)
      from franchisee_investments f where v_su and upper(regexp_replace(coalesce(f.utr_no, ''), '\s', '', 'g')) = u
    union all
    select jsonb_build_object('where', 'Order form', 'ref', coalesce(o.approved_invoice_no, '#' || o.id::text), 'amount', o.reported_amount, 'on', to_char(o.created_at at time zone 'Asia/Kolkata', 'YYYY-MM-DD'))
      from public_orders o where upper(regexp_replace(coalesce(o.utr_no, ''), '\s', '', 'g')) = u
    union all
    select jsonb_build_object('where', coalesce(nullif(x.ref_label, ''), 'Payment screenshot'), 'ref', x.ref_id, 'amount', coalesce(x.saved_amount, x.amount), 'on', to_char(x.created_at at time zone 'Asia/Kolkata', 'YYYY-MM-DD'))
      from payment_proofs x
     where x.linked_at is not null and (p_exclude is null or x.id <> p_exclude) and (v_su or coalesce(x.kind, '') <> 'franchisee')
       and (upper(regexp_replace(coalesce(x.saved_utr, ''), '\s', '', 'g')) = u or upper(regexp_replace(coalesce(x.utr, ''), '\s', '', 'g')) = u)
    limit 12
  ) q;
  return v_out;
end $$;

-- ---------------------------------------------------------------- who may call what
revoke execute on function payment_proof_link(uuid, text, text, text, text, numeric) from public, anon;
revoke execute on function payment_proofs_list(text, date, date, text, boolean, integer) from public, anon;
revoke execute on function payment_proofs_for(text[], text) from public, anon;
revoke execute on function payment_utr_usage(text, uuid) from public, anon;
revoke execute on function payment_proof_json_(payment_proofs) from public, anon;
revoke execute on function payment_proof_link_public(uuid, text, text, text, text, numeric) from public;
grant execute on function payment_proof_link(uuid, text, text, text, text, numeric) to authenticated, service_role;
grant execute on function payment_proofs_list(text, date, date, text, boolean, integer) to authenticated, service_role;
grant execute on function payment_proofs_for(text[], text) to authenticated, service_role;
grant execute on function payment_utr_usage(text, uuid) to authenticated, service_role;
grant execute on function payment_proof_json_(payment_proofs) to authenticated, service_role;
grant execute on function payment_proof_link_public(uuid, text, text, text, text, numeric) to anon, authenticated, service_role;
