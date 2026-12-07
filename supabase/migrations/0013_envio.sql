-- 0013: el costo de un producto se separa en precio de compra + envío.
-- product_costs.cost sigue siendo el costo unitario (compra + envío) que usan ventas y reportes.
alter table public.product_costs add column if not exists purchase numeric(12,2);
alter table public.product_costs add column if not exists shipping numeric(12,2) not null default 0;
update public.product_costs set purchase = cost where purchase is null;
alter table public.product_costs alter column purchase set default 0;
alter table public.product_costs alter column purchase set not null;

-- save_product acepta además "purchase" y "shipping"; si vienen, cost = purchase + shipping.
create or replace function public.save_product(p jsonb)
returns uuid
language plpgsql security definer set search_path = public as $$
declare v_buy numeric := nullif(p ->> 'purchase', '')::numeric; v_ship numeric := coalesce(nullif(p ->> 'shipping', '')::numeric, 0);
        v_cost numeric := coalesce(nullif(p ->> 'cost', '')::numeric, 0); v_id uuid := nullif(p ->> 'id', '')::uuid; v jsonb; v_vid uuid; v_keep uuid[] := '{}'; v_code text; v_init int;
begin
  -- si viene el precio de compra, el costo es compra + envío
  if v_buy is not null then v_cost := v_buy + v_ship; end if;
  if not public.perm('can_edit_catalog') then raise exception 'Tu rol no puede editar productos'; end if;
  if coalesce(trim(p ->> 'name'), '') = '' then raise exception 'El producto necesita un nombre'; end if;
  if jsonb_array_length(coalesce(p -> 'variants', '[]')) = 0 then raise exception 'El producto necesita al menos una talla/color'; end if;

  if v_id is null then
    insert into public.products (name, category_id, brand_id, partner_id, price, photo_path)
    values (trim(p ->> 'name'), (p ->> 'category_id')::int, (p ->> 'brand_id')::int, (p ->> 'partner_id')::uuid,
            (p ->> 'price')::numeric, p ->> 'photo_path')
    returning id into v_id;
    if public.perm('can_see_cost') then
      insert into public.product_costs (product_id, cost, purchase, shipping) values (v_id, v_cost, coalesce(v_buy, v_cost), case when v_buy is null then 0 else v_ship end);
    else
      insert into public.product_costs (product_id, cost, purchase, shipping) values (v_id, 0, 0, 0);
    end if;
  else
    update public.products set name = trim(p ->> 'name'), category_id = (p ->> 'category_id')::int, brand_id = (p ->> 'brand_id')::int,
           partner_id = (p ->> 'partner_id')::uuid, price = (p ->> 'price')::numeric,
           photo_path = coalesce(p ->> 'photo_path', photo_path), updated_at = now()
     where id = v_id;
    if not found then raise exception 'Producto no encontrado'; end if;
    if public.perm('can_see_cost') and (p ? 'cost' or p ? 'purchase') then
      insert into public.product_costs (product_id, cost, purchase, shipping)
      values (v_id, v_cost, coalesce(v_buy, v_cost), case when v_buy is null then 0 else v_ship end)
      on conflict (product_id) do update set cost = excluded.cost, purchase = excluded.purchase, shipping = excluded.shipping, updated_at = now();
    end if;
  end if;

  for v in select * from jsonb_array_elements(p -> 'variants') loop
    v_code := nullif(trim(v ->> 'barcode'), '');
    v_vid := nullif(v ->> 'id', '')::uuid;
    if v_vid is null then
      insert into public.variants (product_id, size, color, barcode, stock)
      values (v_id, trim(v ->> 'size'), trim(v ->> 'color'), coalesce(v_code, nextval('public.barcode_seq')::text), 0)
      returning id into v_vid;
      v_init := coalesce((v ->> 'initial_stock')::int, 0);
      if v_init > 0 then
        if not public.perm('can_stock_in') then raise exception 'Tu rol no puede cargar stock inicial'; end if;
        update public.variants set stock = v_init where id = v_vid;
        insert into public.stock_moves (variant_id, partner_id, type, qty, user_id, note)
        values (v_vid, (p ->> 'partner_id')::uuid, 'inicial', v_init, auth.uid(), 'Stock inicial');
      end if;
    else
      update public.variants set size = trim(v ->> 'size'), color = trim(v ->> 'color'),
             barcode = coalesce(v_code, barcode), active = true
       where id = v_vid and product_id = v_id;
    end if;
    v_keep := v_keep || v_vid;
  end loop;

  -- variantes quitadas: se borran si nunca se usaron; si no, se desactivan
  delete from public.variants x where x.product_id = v_id and not (x.id = any (v_keep)) and x.stock = 0
     and not exists (select 1 from public.sale_items s where s.variant_id = x.id)
     and not exists (select 1 from public.stock_moves m where m.variant_id = x.id);
  update public.variants set active = false where product_id = v_id and not (id = any (v_keep));
  return v_id;
end $$;
