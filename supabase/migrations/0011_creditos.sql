-- =====================================================================
-- 0011 · Ventas a crédito (fiado): prima, cuotas, abonos y estado de cuenta
-- La venta se registra el día que se hace (con forma de pago "Crédito").
-- La prima y los abonos en efectivo entran a la caja abierta.
-- Correr una vez, después de 0010.
-- =====================================================================

-- La forma de pago especial
insert into public.payment_methods (name, sort, active) values ('Crédito', 90, true)
on conflict (name) do update set active = true;

create table if not exists public.customers (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (length(trim(name)) > 0),
  phone       text not null default '',
  note        text not null default '',
  active      boolean not null default true,
  created_by  uuid references public.profiles (id) default auth.uid(),
  created_at  timestamptz not null default now()
);

create table if not exists public.credits (
  id            uuid primary key default gen_random_uuid(),
  number        bigint generated always as identity (start with 1) unique,
  sale_id       uuid not null unique references public.sales (id),
  customer_id   uuid not null references public.customers (id),
  total         numeric(12,2) not null,
  down_payment  numeric(12,2) not null default 0 check (down_payment >= 0),
  down_method   text,
  financed      numeric(12,2) not null check (financed > 0),
  installments  int not null check (installments between 1 and 52),
  frequency     text not null check (frequency in ('semanal', 'quincenal', 'mensual')),
  first_due     date not null,
  status        text not null default 'activo' check (status in ('activo', 'pagado', 'anulado')),
  created_by    uuid not null references public.profiles (id) default auth.uid(),
  created_at    timestamptz not null default now()
);

create table if not exists public.credit_installments (
  id         uuid primary key default gen_random_uuid(),
  credit_id  uuid not null references public.credits (id) on delete cascade,
  n          int not null,
  due_date   date not null,
  amount     numeric(12,2) not null check (amount > 0),
  paid       numeric(12,2) not null default 0 check (paid >= 0),
  unique (credit_id, n),
  check (paid <= amount)
);

create table if not exists public.credit_payments (
  id             uuid primary key default gen_random_uuid(),
  number         bigint generated always as identity (start with 1) unique,
  credit_id      uuid not null references public.credits (id),
  amount         numeric(12,2) not null check (amount > 0),
  method         text not null,
  note           text not null default '',
  balance_after  numeric(12,2) not null,
  user_id        uuid not null references public.profiles (id) default auth.uid(),
  created_at     timestamptz not null default now(),
  day            date not null default (now() at time zone 'America/Managua')::date
);
create index if not exists credit_payments_credit on public.credit_payments (credit_id);

alter table public.customers           enable row level security;
alter table public.credits             enable row level security;
alter table public.credit_installments enable row level security;
alter table public.credit_payments     enable row level security;
revoke all on public.customers, public.credits, public.credit_installments, public.credit_payments from anon, authenticated;
grant select on public.customers, public.credits, public.credit_installments, public.credit_payments to authenticated;
grant update (name, phone, note) on public.customers to authenticated;

drop policy if exists customers_read on public.customers;
create policy customers_read on public.customers for select to authenticated using (public.is_active_user());
drop policy if exists customers_update on public.customers;
create policy customers_update on public.customers for update to authenticated using (public.is_active_user()) with check (public.is_active_user());
drop policy if exists credits_read on public.credits;
create policy credits_read on public.credits for select to authenticated using (public.is_active_user());
drop policy if exists credit_installments_read on public.credit_installments;
create policy credit_installments_read on public.credit_installments for select to authenticated using (public.is_active_user());
drop policy if exists credit_payments_read on public.credit_payments;
create policy credit_payments_read on public.credit_payments for select to authenticated using (public.is_active_user());

-- Venta a crédito: registra la venta y arma el plan de pagos en una sola operación
create or replace function public.register_credit_sale(
  p_items jsonb, p_discount jsonb, p_customer jsonb, p_down numeric, p_down_method text,
  p_installments int, p_frequency text, p_first_due date
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_cust uuid; v_sale jsonb; v_total numeric; v_fin numeric; v_amt numeric; v_acc numeric := 0; v_cid uuid; v_num bigint;
        v_step interval; v_phone text; i int;
begin
  if not public.is_active_user() then raise exception 'Usuario inactivo'; end if;
  if coalesce(p_installments, 0) not between 1 and 52 then raise exception 'Las cuotas van de 1 a 52'; end if;
  if p_frequency not in ('semanal', 'quincenal', 'mensual') then raise exception 'Frecuencia no válida'; end if;
  if p_first_due is null or p_first_due < (now() at time zone 'America/Managua')::date then raise exception 'La primera cuota no puede ser en una fecha pasada'; end if;
  p_down := round(coalesce(p_down, 0), 2);
  if p_down < 0 then raise exception 'La prima no puede ser negativa'; end if;
  if p_down > 0 and (p_down_method is null or p_down_method ilike 'crédito'
      or not exists (select 1 from public.payment_methods where name = p_down_method and active)) then
    raise exception 'Elegí cómo se pagó la prima';
  end if;
  -- clienta: existente o nueva
  if nullif(p_customer->>'id', '') is not null then
    select id, phone into v_cust, v_phone from public.customers where id = (p_customer->>'id')::uuid and active;
    if v_cust is null then raise exception 'Clienta no encontrada'; end if;
    if nullif(trim(p_customer->>'phone'), '') is not null and trim(p_customer->>'phone') <> v_phone then
      update public.customers set phone = trim(p_customer->>'phone') where id = v_cust; v_phone := trim(p_customer->>'phone');
    end if;
  else
    if nullif(trim(p_customer->>'name'), '') is null then raise exception 'Escribí el nombre de la clienta'; end if;
    insert into public.customers (name, phone) values (trim(p_customer->>'name'), coalesce(trim(p_customer->>'phone'), ''))
    returning id, phone into v_cust, v_phone;
  end if;

  v_sale := public.register_sale(p_items, 'Crédito', p_discount, nullif(v_phone, ''));
  v_total := (v_sale->>'total')::numeric;
  if p_down >= v_total then raise exception 'La prima cubre todo el total: registrala como venta de contado'; end if;
  v_fin := v_total - p_down;
  v_step := case p_frequency when 'semanal' then interval '7 days' when 'quincenal' then interval '15 days' else interval '1 month' end;

  insert into public.credits (sale_id, customer_id, total, down_payment, down_method, financed, installments, frequency, first_due)
  values ((v_sale->>'id')::uuid, v_cust, v_total, p_down, case when p_down > 0 then p_down_method end, v_fin, p_installments, p_frequency, p_first_due)
  returning id, number into v_cid, v_num;

  for i in 1..p_installments loop
    v_amt := case when i = p_installments then v_fin - v_acc else round(v_fin / p_installments, 2) end;
    v_acc := v_acc + v_amt;
    insert into public.credit_installments (credit_id, n, due_date, amount)
    values (v_cid, i, (p_first_due + v_step * (i - 1))::date, v_amt);
  end loop;

  return v_sale || jsonb_build_object('credit_id', v_cid, 'credit_number', v_num, 'customer_id', v_cust, 'financed', v_fin);
end $$;

-- Abono: se aplica a las cuotas más antiguas primero
create or replace function public.credit_pay(p_credit uuid, p_amount numeric, p_method text, p_note text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare c public.credits; v_bal numeric; v_left numeric; v_take numeric; q record; v_pid uuid; v_num bigint;
begin
  if not public.is_active_user() then raise exception 'Usuario inactivo'; end if;
  p_amount := round(coalesce(p_amount, 0), 2);
  if p_amount <= 0 then raise exception 'El abono debe ser mayor que cero'; end if;
  if p_method is null or p_method ilike 'crédito' or not exists (select 1 from public.payment_methods where name = p_method and active) then
    raise exception 'Forma de pago no válida';
  end if;
  select * into c from public.credits where id = p_credit for update;
  if c.id is null then raise exception 'Crédito no encontrado'; end if;
  if c.status <> 'activo' then raise exception 'Este crédito ya está %', c.status; end if;
  if p_method ilike 'efectivo%' and not exists (select 1 from public.cash_sessions where status = 'abierta') then
    raise exception 'Abrí la caja para recibir abonos en efectivo';
  end if;
  select c.financed - coalesce(sum(paid), 0) into v_bal from public.credit_installments where credit_id = c.id;
  if p_amount > v_bal then raise exception 'El abono (%) es mayor que el saldo (%)', p_amount, v_bal; end if;
  v_left := p_amount;
  for q in select * from public.credit_installments where credit_id = c.id and paid < amount order by n for update loop
    exit when v_left <= 0;
    v_take := least(v_left, q.amount - q.paid);
    update public.credit_installments set paid = paid + v_take where id = q.id;
    v_left := v_left - v_take;
  end loop;
  v_bal := v_bal - p_amount;
  insert into public.credit_payments (credit_id, amount, method, note, balance_after)
  values (c.id, p_amount, p_method, coalesce(trim(p_note), ''), v_bal) returning id, number into v_pid, v_num;
  if v_bal <= 0 then update public.credits set status = 'pagado' where id = c.id; end if;
  return jsonb_build_object('id', v_pid, 'number', v_num, 'balance', v_bal);
end $$;

-- Anular una venta a crédito: solo si no tiene abonos; el crédito queda anulado
create or replace function public.void_sale(p_sale uuid, p_reason text default null)
returns void
language plpgsql security definer set search_path = public as $$
declare v_sale public.sales; v_it record; v_cred uuid;
begin
  if public.my_role() not in ('propietaria', 'admin') then raise exception 'Solo la propietaria o la administradora pueden anular ventas'; end if;
  select * into v_sale from public.sales where id = p_sale for update;
  if v_sale.id is null then raise exception 'Venta no encontrada'; end if;
  if v_sale.status = 'anulada' then raise exception 'La venta ya estaba anulada'; end if;
  if exists (select 1 from public.sale_returns where sale_id = p_sale) then raise exception 'Esta venta tiene devoluciones: devolvé las piezas que faltan en lugar de anularla'; end if;
  select id into v_cred from public.credits where sale_id = p_sale;
  if v_cred is not null and exists (select 1 from public.credit_payments where credit_id = v_cred) then
    raise exception 'Esta venta a crédito ya tiene abonos: no se puede anular';
  end if;
  for v_it in select * from public.sale_items where sale_id = p_sale loop
    update public.variants set stock = stock + v_it.qty where id = v_it.variant_id;
    insert into public.stock_moves (variant_id, partner_id, type, qty, user_id, sale_id, note)
    values (v_it.variant_id, v_it.partner_id, 'anulacion', v_it.qty, auth.uid(), p_sale, p_reason);
  end loop;
  if v_sale.discount_code is not null then
    update public.discount_codes set uses = greatest(uses - 1, 0) where code = v_sale.discount_code;
  end if;
  update public.sales set status = 'anulada', voided_at = now(), voided_by = auth.uid() where id = p_sale;
  if v_cred is not null then update public.credits set status = 'anulado' where id = v_cred; end if;
end $$;

-- Las devoluciones parciales no aplican a ventas a crédito (se anula la venta si no tiene abonos)
create or replace function public.return_items_credit_guard() returns trigger
language plpgsql as $$
begin
  if exists (select 1 from public.credits where sale_id = new.sale_id and status <> 'anulado') then
    raise exception 'Las ventas a crédito no admiten devoluciones: si no tiene abonos, anulá la venta';
  end if;
  return new;
end $$;
drop trigger if exists sale_returns_credit_guard on public.sale_returns;
create trigger sale_returns_credit_guard before insert on public.sale_returns for each row execute function public.return_items_credit_guard();

-- Caja: la prima y los abonos en efectivo entran a la gaveta
create or replace function public._cash_calc(p_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.cash_sessions; v_until timestamptz; v_cash numeric; v_n int; v_in numeric; v_out numeric; v_exp numeric; v_ref numeric; v_cred numeric; v_other jsonb;
begin
  select * into s from public.cash_sessions where id = p_id;
  v_until := coalesce(s.closed_at, now());
  select coalesce(sum(total), 0), count(*) into v_cash, v_n from public.sales
   where status = 'cerrada' and payment_method ilike 'efectivo%' and created_at >= s.opened_at and created_at <= v_until;
  select coalesce(jsonb_agg(jsonb_build_object('method', payment_method, 'total', t, 'n', n) order by t desc), '[]'::jsonb) into v_other
    from (select payment_method, sum(total) t, count(*) n from public.sales
           where status = 'cerrada' and payment_method not ilike 'efectivo%' and created_at >= s.opened_at and created_at <= v_until
           group by payment_method) x;
  select coalesce(sum(amount) filter (where type = 'ingreso'), 0), coalesce(sum(amount) filter (where type = 'retiro'), 0)
    into v_in, v_out from public.cash_moves where session_id = s.id;
  select coalesce(sum(amount), 0) into v_exp from public.expenses where cash_session_id = s.id;
  select coalesce(sum(amount), 0) into v_ref from public.sale_returns
   where refund_method = 'efectivo' and created_at >= s.opened_at and created_at <= v_until;
  select coalesce((select sum(down_payment) from public.credits
                    where status <> 'anulado' and down_method ilike 'efectivo%' and created_at >= s.opened_at and created_at <= v_until), 0)
       + coalesce((select sum(amount) from public.credit_payments
                    where method ilike 'efectivo%' and created_at >= s.opened_at and created_at <= v_until), 0)
    into v_cred;
  return jsonb_build_object('opening', s.opening, 'cash_sales', v_cash, 'cash_sales_n', v_n, 'ins', v_in, 'outs', v_out,
    'expenses', v_exp, 'refunds', v_ref, 'credit_cash', v_cred,
    'expected', s.opening + v_cash + v_in - v_out - v_exp - v_ref + v_cred, 'other', v_other);
end $$;
revoke all on function public._cash_calc(uuid) from public, anon, authenticated;

revoke all on function public.register_credit_sale(jsonb, jsonb, jsonb, numeric, text, int, text, date) from public, anon;
grant execute on function public.register_credit_sale(jsonb, jsonb, jsonb, numeric, text, int, text, date) to authenticated;
revoke all on function public.credit_pay(uuid, numeric, text, text) from public, anon;
grant execute on function public.credit_pay(uuid, numeric, text, text) to authenticated;

-- Pantalla "Créditos" para todos los roles
create or replace function public.roles_guard() returns trigger
language plpgsql as $$
begin
  if new.key = 'propietaria' then
    new.max_disc := 100;
    new.views := array['panel','venta','creditos','inventario','gastos','reportes','catalogos','usuarios'];
    new.see_all_sales := true; new.can_see_cost := true; new.can_see_profit := true;
    new.can_stock_in := true; new.can_expense := true; new.can_edit_catalog := true;
  end if;
  if new.can_see_profit then new.can_see_cost := true; end if;
  if array_length(new.views, 1) is null then
    raise exception 'Cada rol necesita al menos una pantalla';
  end if;
  new.updated_at := now();
  return new;
end $$;
update public.roles set views = array_append(views, 'creditos') where not ('creditos' = any (views));

do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    begin alter publication supabase_realtime add table public.credits, public.credit_payments; exception when duplicate_object then null; end;
  end if;
end $$;
