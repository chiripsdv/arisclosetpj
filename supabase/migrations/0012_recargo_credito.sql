-- =====================================================================
-- 0012 · Recargo por venta a crédito
-- Un % opcional que se suma al precio de las prendas cuando se venden a
-- crédito. La venta queda a precio normal y el recargo se guarda en el
-- crédito (los reportes lo muestran como "Recargos por crédito").
-- Correr una vez, después de 0011.
-- =====================================================================

alter table public.credits
  add column if not exists surcharge_pct numeric(5,2) not null default 0 check (surcharge_pct between 0 and 100),
  add column if not exists surcharge     numeric(12,2) not null default 0 check (surcharge >= 0);

drop function if exists public.register_credit_sale(jsonb, jsonb, jsonb, numeric, text, int, text, date);

-- Venta a crédito: registra la venta y arma el plan de pagos en una sola operación
create or replace function public.register_credit_sale(
  p_items jsonb, p_discount jsonb, p_customer jsonb, p_down numeric, p_down_method text,
  p_installments int, p_frequency text, p_first_due date, p_surcharge_pct numeric default 0
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_cust uuid; v_sale jsonb; v_total numeric; v_fin numeric; v_amt numeric; v_acc numeric := 0; v_cid uuid; v_num bigint;
        v_step interval; v_phone text; i int; v_sur numeric;
begin
  if not public.is_active_user() then raise exception 'Usuario inactivo'; end if;
  if coalesce(p_installments, 0) not between 1 and 52 then raise exception 'Las cuotas van de 1 a 52'; end if;
  if p_frequency not in ('semanal', 'quincenal', 'mensual') then raise exception 'Frecuencia no válida'; end if;
  if p_first_due is null or p_first_due < (now() at time zone 'America/Managua')::date then raise exception 'La primera cuota no puede ser en una fecha pasada'; end if;
  p_down := round(coalesce(p_down, 0), 2);
  p_surcharge_pct := round(coalesce(p_surcharge_pct, 0), 2);
  if p_surcharge_pct < 0 or p_surcharge_pct > 100 then raise exception 'El recargo va de 0 a 100 %%'; end if;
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
  v_sur := round(v_total * p_surcharge_pct / 100, 2);
  if p_down >= v_total + v_sur then raise exception 'La prima cubre todo el total: registrala como venta de contado'; end if;
  v_fin := v_total + v_sur - p_down;
  v_step := case p_frequency when 'semanal' then interval '7 days' when 'quincenal' then interval '15 days' else interval '1 month' end;

  insert into public.credits (sale_id, customer_id, total, surcharge_pct, surcharge, down_payment, down_method, financed, installments, frequency, first_due)
  values ((v_sale->>'id')::uuid, v_cust, v_total, p_surcharge_pct, v_sur, p_down, case when p_down > 0 then p_down_method end, v_fin, p_installments, p_frequency, p_first_due)
  returning id, number into v_cid, v_num;

  for i in 1..p_installments loop
    v_amt := case when i = p_installments then v_fin - v_acc else round(v_fin / p_installments, 2) end;
    v_acc := v_acc + v_amt;
    insert into public.credit_installments (credit_id, n, due_date, amount)
    values (v_cid, i, (p_first_due + v_step * (i - 1))::date, v_amt);
  end loop;

  return v_sale || jsonb_build_object('credit_id', v_cid, 'credit_number', v_num, 'customer_id', v_cust, 'financed', v_fin, 'surcharge', v_sur);
end $$;


revoke all on function public.register_credit_sale(jsonb, jsonb, jsonb, numeric, text, int, text, date, numeric) from public, anon;
grant execute on function public.register_credit_sale(jsonb, jsonb, jsonb, numeric, text, int, text, date, numeric) to authenticated;
