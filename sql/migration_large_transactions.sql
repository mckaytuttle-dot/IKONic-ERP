-- Allow large demo transactions (up to 5,000 units per item) and negative on-hand stock.
-- Run once in Supabase SQL Editor after the shared transaction and pickup-cart migrations.

create or replace function public.ikon_commit_sale(p_order jsonb, p_lines jsonb)
returns text language plpgsql security definer set search_path = public as $$
declare
  v_id text := coalesce(p_order->>'id', 'SO-' || substr(gen_random_uuid()::text, 1, 8));
  v_loc text := p_order->>'location_id';
  v_customer text := nullif(p_order->>'customer_id', '');
  v_sub numeric := 0; v_cogs numeric := 0;
  v_discount numeric := coalesce((p_order->>'discount')::numeric, 0);
  v_tax_rate numeric; v_tax numeric; v_total numeric;
  v_line jsonb; v_item public.items%rowtype; v_comp record; v_qty integer;
begin
  if auth.uid() is null or not public.ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
  if not exists(select 1 from public.locations where id = v_loc) then raise exception 'Unknown sale location'; end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then raise exception 'Add at least one item'; end if;
  if exists (
    select 1 from (select value->>'item_id' item_id, sum((value->>'qty')::integer) qty from jsonb_array_elements(p_lines) group by value->>'item_id') q
    where q.qty > 5000
  ) then raise exception 'Maximum combined quantity per item is 5,000'; end if;
  for v_line in select value from jsonb_array_elements(p_lines) loop
    v_qty := coalesce((v_line->>'qty')::integer, 0);
    if v_qty < 1 or v_qty > 5000 then raise exception 'Each item quantity must be between 1 and 5,000'; end if;
    select * into v_item from public.items where id = v_line->>'item_id' and price > 0;
    if not found then raise exception 'Unknown or unsellable item'; end if;
    v_sub := v_sub + v_item.price * v_qty;
    v_cogs := v_cogs + v_item.cost * v_qty;
    insert into public.inventory(item_id, location_id, qty, avg_cost)
      values(v_item.id, v_loc, 0, coalesce(v_item.cost, 0)) on conflict(item_id, location_id) do nothing;
    perform 1 from public.inventory where item_id = v_item.id and location_id = v_loc for update;
    update public.inventory set qty = qty - v_qty where item_id = v_item.id and location_id = v_loc;
    insert into public.inventory_events(item_id, location_id, qty_delta, reason, ref_type, ref_id, actor)
      values(v_item.id, v_loc, -v_qty, 'POS sale', 'sales_order', v_id, auth.uid());
    if v_item.is_parent then
      for v_comp in select b.component_id, (b.qty_per * v_qty)::integer as qty from public.bom b where b.parent_id = v_item.id loop
        insert into public.inventory(item_id, location_id, qty, avg_cost)
          select item.id, v_loc, 0, coalesce(item.cost, 0) from public.items item where item.id = v_comp.component_id
          on conflict(item_id, location_id) do nothing;
        perform 1 from public.inventory where item_id = v_comp.component_id and location_id = v_loc for update;
        update public.inventory set qty = qty - v_comp.qty where item_id = v_comp.component_id and location_id = v_loc;
        insert into public.inventory_events(item_id, location_id, qty_delta, reason, ref_type, ref_id, actor)
          values(v_comp.component_id, v_loc, -v_comp.qty, 'BOM issue on sale', 'sales_order', v_id, auth.uid());
      end loop;
    end if;
  end loop;
  v_discount := least(v_sub, greatest(0, v_discount));
  select coalesce(value, .075) into v_tax_rate from public.settings where key = 'tax_rate';
  v_tax := round((v_sub - v_discount) * coalesce(v_tax_rate, .075), 2);
  v_total := v_sub - v_discount + v_tax;
  insert into public.sales_orders(id, customer_id, location_id, status, channel, subtotal, tax, discount, total, cogs)
    values(v_id, v_customer, v_loc, 'Closed', 'POS', v_sub, v_tax, v_discount, v_total, v_cogs);
  for v_line in select value from jsonb_array_elements(p_lines) loop
    select * into v_item from public.items where id = v_line->>'item_id';
    insert into public.sales_lines(order_id, item_id, qty, unit_price, unit_cost)
      values(v_id, v_item.id, (v_line->>'qty')::integer, v_item.price, v_item.cost);
  end loop;
  insert into public.audit_log(actor, action, entity, entity_id) values(auth.uid(), 'POS sale', 'sales_order', v_id);
  return v_id;
end;
$$;

create or replace function public.ikon_fulfill_order(p_order_id text)
returns text language plpgsql security definer set search_path = public as $$
declare v_order public.sales_orders%rowtype; v_need record; v_cost numeric;
begin
  if auth.uid() is null or not public.ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
  select * into v_order from public.sales_orders where id = p_order_id for update;
  if not found then raise exception 'Order not found'; end if;
  if v_order.status <> 'Order Placed' then raise exception 'Order is no longer awaiting fulfillment'; end if;
  if exists(select 1 from public.sales_lines where order_id = p_order_id and (qty < 1 or qty > 5000)) then
    raise exception 'Each item quantity must be between 1 and 5,000';
  end if;
  for v_need in
    select item_id, sum(qty)::integer qty from (
      select line.item_id, line.qty from public.sales_lines line where line.order_id = p_order_id
      union all
      select b.component_id, (b.qty_per * line.qty)::integer from public.sales_lines line
        join public.bom b on b.parent_id = line.item_id
        join public.items parent on parent.id = line.item_id and parent.is_parent
      where line.order_id = p_order_id
    ) requirements group by item_id order by item_id
  loop
    select coalesce(item.cost, 0) into v_cost from public.items item where item.id = v_need.item_id;
    insert into public.inventory(item_id, location_id, qty, avg_cost)
      values(v_need.item_id, v_order.location_id, 0, coalesce(v_cost, 0)) on conflict(item_id, location_id) do nothing;
    perform 1 from public.inventory where item_id = v_need.item_id and location_id = v_order.location_id for update;
    update public.inventory set qty = qty - v_need.qty
      where item_id = v_need.item_id and location_id = v_order.location_id;
    insert into public.inventory_events(item_id, location_id, qty_delta, reason, ref_type, ref_id, actor)
      values(v_need.item_id, v_order.location_id, -v_need.qty, 'Sales order fulfillment', 'sales_order', p_order_id, auth.uid());
  end loop;
  update public.sales_orders set status = 'Fulfilled', closed_at = now() where id = p_order_id;
  insert into public.audit_log(actor, action, entity, entity_id) values(auth.uid(), 'Order fulfilled', 'sales_order', p_order_id);
  return p_order_id;
end;
$$;

create or replace function public.ikon_create_sales_order(p_order jsonb, p_lines jsonb)
returns text language plpgsql security definer set search_path = public as $$
declare
  v_id text := coalesce(p_order->>'id', 'SO-' || substr(gen_random_uuid()::text, 1, 8));
  v_loc text := p_order->>'location_id'; v_customer text := nullif(p_order->>'customer_id', '');
  v_line jsonb; v_item public.items%rowtype; v_qty integer; v_sub numeric := 0; v_cogs numeric := 0; v_tax_rate numeric; v_tax numeric;
begin
  if auth.uid() is null or not public.ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
  if not exists(select 1 from public.locations where id = v_loc) then raise exception 'Unknown sales location'; end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then raise exception 'Add at least one item'; end if;
  if exists (
    select 1 from (select value->>'item_id' item_id, sum((value->>'qty')::integer) qty from jsonb_array_elements(p_lines) group by value->>'item_id') q
    where q.qty > 5000
  ) then raise exception 'Maximum combined quantity per item is 5,000'; end if;
  for v_line in select value from jsonb_array_elements(p_lines) loop
    v_qty := coalesce((v_line->>'qty')::integer, 0);
    if v_qty < 1 or v_qty > 5000 then raise exception 'Each item quantity must be between 1 and 5,000'; end if;
    select * into v_item from public.items where id = v_line->>'item_id' and price > 0;
    if not found then raise exception 'Each order line must use an available sellable item'; end if;
    v_sub := v_sub + v_item.price * v_qty;
    v_cogs := v_cogs + v_item.cost * v_qty;
  end loop;
  select coalesce(value, .075) into v_tax_rate from public.settings where key = 'tax_rate';
  v_tax := round(v_sub * coalesce(v_tax_rate, .075), 2);
  insert into public.sales_orders(id, customer_id, location_id, status, channel, subtotal, tax, total, cogs)
    values(v_id, v_customer, v_loc, 'Order Placed', 'Pickup', v_sub, v_tax, v_sub + v_tax, v_cogs);
  for v_line in select value from jsonb_array_elements(p_lines) loop
    insert into public.sales_lines(order_id, item_id, qty, unit_price, unit_cost)
      select v_id, item.id, (v_line->>'qty')::integer, item.price, item.cost
      from public.items item where item.id = v_line->>'item_id';
  end loop;
  insert into public.audit_log(actor, action, entity, entity_id) values(auth.uid(), 'Sales order created', 'sales_order', v_id);
  return v_id;
end;
$$;

create or replace function public.ikon_create_purchase_order(p_order jsonb, p_lines jsonb)
returns text language plpgsql security definer set search_path = public as $$
declare
  v_id text := coalesce(nullif(p_order->>'id', ''), 'PO-' || substr(gen_random_uuid()::text, 1, 8));
  v_supplier text := p_order->>'supplier_id'; v_location text := p_order->>'location_id';
  v_line jsonb; v_total numeric := 0; v_qty integer; v_unit numeric;
begin
  if auth.uid() is null or not public.ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
  if not exists(select 1 from public.suppliers where id = v_supplier and active) then raise exception 'Supplier is unavailable'; end if;
  if not exists(select 1 from public.locations where id = v_location) then raise exception 'Unknown receiving location'; end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then raise exception 'Add at least one PO item'; end if;
  if exists (
    select 1 from (select value->>'item_id' item_id, sum((value->>'qty_ordered')::integer) qty from jsonb_array_elements(p_lines) group by value->>'item_id') q
    where q.qty > 5000
  ) then raise exception 'Maximum combined quantity per item is 5,000'; end if;
  for v_line in select value from jsonb_array_elements(p_lines) loop
    v_qty := coalesce((v_line->>'qty_ordered')::integer, 0);
    if v_qty < 1 or v_qty > 5000 then raise exception 'Each PO quantity must be between 1 and 5,000'; end if;
    select cost into v_unit from public.items where id = v_line->>'item_id';
    if not found then raise exception 'PO item not found'; end if;
    v_total := v_total + v_unit * v_qty;
  end loop;
  insert into public.purchase_orders(id, supplier_id, location_id, status, ordered_at, expected_at, payment_due, paid, total)
    values(v_id, v_supplier, v_location, 'Order Sent', coalesce((p_order->>'ordered_at')::timestamptz, now()), (p_order->>'expected_at')::timestamptz::date, (p_order->>'payment_due')::timestamptz::date, 0, v_total);
  for v_line in select value from jsonb_array_elements(p_lines) loop
    select cost into v_unit from public.items where id = v_line->>'item_id';
    insert into public.purchase_lines(id, po_id, item_id, qty_ordered, qty_received, unit_cost)
      values(coalesce(nullif(v_line->>'id', '')::uuid, gen_random_uuid()), v_id, v_line->>'item_id', (v_line->>'qty_ordered')::integer, 0, v_unit);
  end loop;
  insert into public.audit_log(actor, action, entity, entity_id) values(auth.uid(), 'Purchase order created', 'purchase_order', v_id);
  return v_id;
end;
$$;

-- PO receipts remain partial; each receipt call is limited to 5,000 units per line.
create or replace function public.ikon_receive_purchase_order(p_po_id text, p_location_id text, p_quantities jsonb)
returns text language plpgsql security definer set search_path = public as $$
declare v_po public.purchase_orders%rowtype; v_req jsonb; v_item_id text; v_qty integer; v_remaining integer; v_unit numeric; v_old_qty integer; v_old_avg numeric; v_total_qty integer; v_new_avg numeric; v_all_received boolean; v_left integer; v_take integer; v_line record; v_reason text;
begin
  if auth.uid() is null or not public.ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
  select * into v_po from public.purchase_orders where id = p_po_id for update;
  if not found then raise exception 'Purchase order not found'; end if;
  if v_po.status in ('Closed', 'Received') then raise exception 'Purchase order is already complete'; end if;
  if not exists(select 1 from public.locations where id = p_location_id) then raise exception 'Unknown receiving location'; end if;
  for v_req in select value from jsonb_array_elements(p_quantities) loop
    v_item_id := v_req->>'item_id'; v_qty := coalesce((v_req->>'qty')::integer, 0); v_reason := coalesce(nullif(trim(v_req->>'reason'), ''), 'Supplier receipt');
    if v_qty < 0 or v_qty > 5000 then raise exception 'Each received quantity must be between 0 and 5,000'; end if;
    if v_qty = 0 then continue; end if;
    perform 1 from public.purchase_lines where po_id = p_po_id and item_id = v_item_id for update;
    select sum(qty_ordered - qty_received)::integer, coalesce(min(unit_cost), 0) into v_remaining, v_unit
      from public.purchase_lines where po_id = p_po_id and item_id = v_item_id;
    if v_remaining is null then raise exception 'Item % is not on this purchase order', v_item_id; end if;
    if v_qty > v_remaining then raise exception 'Received quantity exceeds the open balance for %', v_item_id; end if;
    select qty, avg_cost into v_old_qty, v_old_avg from public.inventory where item_id = v_item_id and location_id = p_location_id for update;
    v_old_qty := coalesce(v_old_qty, 0); v_old_avg := coalesce(v_old_avg, v_unit);
    v_total_qty := coalesce((select sum(qty) from public.inventory where item_id = v_item_id), 0);
    v_new_avg := case when v_total_qty <= 0 then v_unit else ((v_total_qty * coalesce((select cost from public.items where id = v_item_id), v_old_avg)) + (v_qty * v_unit)) / (v_total_qty + v_qty) end;
    insert into public.inventory(item_id, location_id, qty, avg_cost) values(v_item_id, p_location_id, 0, v_unit)
      on conflict(item_id, location_id) do nothing;
    update public.inventory set qty = qty + v_qty,
      avg_cost = case when qty <= 0 then v_unit when qty + v_qty > 0 then ((qty * avg_cost) + (v_qty * v_unit)) / (qty + v_qty) else avg_cost end
      where item_id = v_item_id and location_id = p_location_id;
    v_left := v_qty;
    for v_line in select id, qty_ordered, qty_received from public.purchase_lines where po_id = p_po_id and item_id = v_item_id order by id for update loop
      v_take := least(v_left, v_line.qty_ordered - v_line.qty_received);
      if v_take > 0 then update public.purchase_lines set qty_received = qty_received + v_take where id = v_line.id; v_left := v_left - v_take; end if;
      exit when v_left = 0;
    end loop;
    update public.items set cost = round(v_new_avg, 2) where id = v_item_id;
    insert into public.inventory_events(item_id, location_id, qty_delta, reason, ref_type, ref_id, actor)
      values(v_item_id, p_location_id, v_qty, v_reason, 'purchase_order', p_po_id, auth.uid());
  end loop;
  select bool_and(qty_received >= qty_ordered) into v_all_received from public.purchase_lines where po_id = p_po_id;
  update public.purchase_orders set status = case when v_all_received then 'Received' else 'Order Sent' end, received_at = now() where id = p_po_id;
  insert into public.audit_log(actor, action, entity, entity_id) values(auth.uid(), 'Purchase order received', 'purchase_order', p_po_id);
  return p_po_id;
end;
$$;

-- Replacements retain audit history while allowing the requested negative inventory state.
create or replace function public.ikon_adjust_inventory(p_adjustment_id text, p_item_id text, p_location_id text, p_qty_delta integer, p_reason text)
returns integer language plpgsql security definer set search_path = public as $$
declare v_qty integer; v_existing_item text; v_existing_location text;
begin
  if auth.uid() is null or not public.ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
  if nullif(trim(p_adjustment_id), '') is null then raise exception 'Adjustment ID is required'; end if;
  if p_qty_delta is null or (p_qty_delta < -5000 or p_qty_delta > 5000) or (p_qty_delta = 0 and trim(coalesce(p_reason, '')) not ilike 'Cycle count%') then
    raise exception 'Adjustment must be within 5,000 units; zero is allowed for cycle counts';
  end if;
  if nullif(trim(p_reason), '') is null then raise exception 'A reason is required'; end if;
  if not exists(select 1 from public.locations where id = p_location_id) then raise exception 'Unknown inventory location'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_adjustment_id, 0));
  select item_id, location_id into v_existing_item, v_existing_location from public.inventory_events
    where ref_type = 'inventory_adjustment' and ref_id = p_adjustment_id;
  if found then
    if v_existing_item <> p_item_id or v_existing_location <> p_location_id then raise exception 'Adjustment ID has already been used'; end if;
    select qty into v_qty from public.inventory where item_id = p_item_id and location_id = p_location_id;
    return coalesce(v_qty, 0);
  end if;
  insert into public.inventory(item_id, location_id, qty, avg_cost)
    select id, p_location_id, 0, coalesce(cost, 0) from public.items where id = p_item_id
    on conflict(item_id, location_id) do nothing;
  select qty into v_qty from public.inventory where item_id = p_item_id and location_id = p_location_id for update;
  if not found then raise exception 'Unknown inventory item'; end if;
  update public.inventory set qty = v_qty + p_qty_delta where item_id = p_item_id and location_id = p_location_id;
  insert into public.inventory_events(item_id, location_id, qty_delta, reason, ref_type, ref_id, actor)
    values(p_item_id, p_location_id, p_qty_delta, trim(p_reason), 'inventory_adjustment', p_adjustment_id, auth.uid());
  insert into public.audit_log(actor, action, entity, entity_id)
    values(auth.uid(), 'Inventory movement', 'inventory_adjustment', p_adjustment_id);
  return v_qty + p_qty_delta;
end;
$$;
revoke all on function public.ikon_adjust_inventory(text, text, text, integer, text) from public;
grant execute on function public.ikon_adjust_inventory(text, text, text, integer, text) to authenticated;


-- Keep customer pickup available up to 5,000 units even when it creates a backorder.
create or replace function public.ikon_place_pickup_cart(
  p_customer_name text,
  p_customer_email text,
  p_location_id text,
  p_lines jsonb
) returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order_id text := 'PU-' || substr(gen_random_uuid()::text, 1, 8);
  v_customer_id text;
  v_customer_email text;
  v_line jsonb;
  v_item public.items%rowtype;
  v_qty integer;
  v_subtotal numeric := 0;
  v_cogs numeric := 0;
  v_tax_rate numeric;
  v_tax numeric;
begin
  if nullif(trim(p_customer_name), '') is null or length(trim(p_customer_name)) > 120 then
    raise exception 'Enter a customer name of 1 to 120 characters';
  end if;
  if nullif(trim(p_customer_email), '') is not null and length(trim(p_customer_email)) > 320 then
    raise exception 'Email address is too long';
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Add at least one item to the pickup cart';
  end if;
  if not exists (select 1 from public.locations where id = p_location_id) then
    raise exception 'Unknown pickup location';
  end if;
  if exists (select 1 from (select value->>'item_id' item_id, sum((value->>'qty')::integer) qty from jsonb_array_elements(p_lines) group by value->>'item_id') q where q.qty > 5000) then
    raise exception 'Maximum combined quantity per item is 5,000';
  end if;

  for v_line in select value from jsonb_array_elements(p_lines) loop
    v_qty := coalesce((v_line->>'qty')::integer, 0);
    if v_qty < 1 or v_qty > 5000 then raise exception 'Each pickup quantity must be between 1 and 5,000'; end if;
    select * into v_item from public.items where id = v_line->>'item_id' and price > 0;
    if not found then raise exception 'A pickup item is unavailable'; end if;
    v_subtotal := v_subtotal + v_item.price * v_qty;
    v_cogs := v_cogs + v_item.cost * v_qty;
  end loop;

  if auth.uid() is not null then
    v_customer_email := coalesce(nullif(trim(auth.jwt()->>'email'), ''), nullif(trim(p_customer_email), ''));
    select id into v_customer_id from public.customers
    where lower(email) = lower(v_customer_email) limit 1;
    if v_customer_id is null then
      v_customer_id := auth.uid()::text;
      insert into public.customers(id, name, email)
      values (v_customer_id, trim(p_customer_name), v_customer_email)
      on conflict (id) do update set name = excluded.name, email = coalesce(excluded.email, customers.email);
    end if;
  else
    v_customer_email := nullif(trim(p_customer_email), '');
    v_customer_id := 'GUEST-' || replace(gen_random_uuid()::text, '-', '');
    insert into public.customers(id, name, email)
    values (v_customer_id, trim(p_customer_name), v_customer_email);
  end if;

  select coalesce(value, 0.075) into v_tax_rate
  from public.settings where key = 'tax_rate';
  v_tax := round(v_subtotal * coalesce(v_tax_rate, 0.075), 2);
  insert into public.sales_orders(id, customer_id, location_id, status, channel, subtotal, tax, total, cogs)
  values (v_order_id, v_customer_id, p_location_id, 'Order Placed', 'Pickup', v_subtotal, v_tax, v_subtotal + v_tax, v_cogs);
  for v_line in select value from jsonb_array_elements(p_lines) loop
    insert into public.sales_lines(order_id, item_id, qty, unit_price, unit_cost)
    select v_order_id, item.id, (v_line->>'qty')::integer, item.price, item.cost
    from public.items item where item.id = v_line->>'item_id';
  end loop;
  insert into public.audit_log(actor, action, entity, entity_id)
  values (auth.uid(), 'Pickup order placed', 'sales_order', v_order_id);
  return v_order_id;
end;
$$;

revoke all on function public.ikon_place_pickup_cart(text, text, text, jsonb) from public;
grant execute on function public.ikon_place_pickup_cart(text, text, text, jsonb) to anon, authenticated;
