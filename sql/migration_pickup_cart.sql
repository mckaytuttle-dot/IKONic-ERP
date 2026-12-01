-- Guest checkout for multi-item pickup reservations from the customer storefront.
-- Run once in Supabase SQL Editor after migration_shared_transactions.sql.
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
