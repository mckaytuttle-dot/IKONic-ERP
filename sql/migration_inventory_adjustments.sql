-- Inventory adjustments update stock, movement history, and audit history atomically.
-- This migration also adds cycle-count reason handling to PO receipts.
-- Run this file once in Supabase SQL Editor on an existing project.

create or replace function ikon_receive_purchase_order(p_po_id text,p_location_id text,p_quantities jsonb) returns text
language plpgsql security definer set search_path=public as $$
declare v_po purchase_orders%rowtype; v_req jsonb; v_item_id text; v_qty int; v_remaining int; v_unit numeric; v_old_qty int; v_old_avg numeric; v_total_qty int; v_new_avg numeric; v_all_received boolean; v_left int; v_take int; v_line record; v_reason text;
begin
 if auth.uid() is null or not ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
 select * into v_po from purchase_orders where id=p_po_id for update;
 if not found then raise exception 'Purchase order not found'; end if;
 if v_po.status in ('Closed','Received') then raise exception 'Purchase order is already complete'; end if;
 if not exists(select 1 from locations where id=p_location_id) then raise exception 'Unknown receiving location'; end if;
 for v_req in select value from jsonb_array_elements(p_quantities) loop
  v_item_id:=v_req->>'item_id';v_qty:=coalesce((v_req->>'qty')::int,0);v_reason:=coalesce(nullif(trim(v_req->>'reason'),''),'Supplier receipt');
  if v_qty<0 then raise exception 'Received quantities cannot be negative'; end if;
  if v_qty=0 then continue; end if;
  perform 1 from purchase_lines where po_id=p_po_id and item_id=v_item_id for update;
  select sum(qty_ordered-qty_received)::int,coalesce(min(unit_cost),0) into v_remaining,v_unit from purchase_lines where po_id=p_po_id and item_id=v_item_id;
  if v_remaining is null then raise exception 'Item % is not on this purchase order',v_item_id; end if;
  if v_qty>v_remaining then raise exception 'Received quantity exceeds the open balance for %',v_item_id; end if;
  select qty,avg_cost into v_old_qty,v_old_avg from inventory where item_id=v_item_id and location_id=p_location_id for update;
  v_old_qty:=coalesce(v_old_qty,0);v_old_avg:=coalesce(v_old_avg,v_unit);
  v_total_qty:=coalesce((select sum(qty) from inventory where item_id=v_item_id),0);
  v_new_avg:=case when v_total_qty+v_qty>0 then ((v_total_qty*coalesce((select cost from items where id=v_item_id),v_old_avg))+(v_qty*v_unit))/(v_total_qty+v_qty) else v_unit end;
  insert into inventory(item_id,location_id,qty,avg_cost) values(v_item_id,p_location_id,v_qty,v_unit) on conflict(item_id,location_id) do update set qty=inventory.qty+excluded.qty,avg_cost=case when inventory.qty+excluded.qty>0 then ((inventory.qty*inventory.avg_cost)+(excluded.qty*excluded.avg_cost))/(inventory.qty+excluded.qty) else excluded.avg_cost end;
  v_left:=v_qty;for v_line in select id,qty_ordered,qty_received from purchase_lines where po_id=p_po_id and item_id=v_item_id order by id for update loop v_take:=least(v_left,v_line.qty_ordered-v_line.qty_received);if v_take>0 then update purchase_lines set qty_received=qty_received+v_take where id=v_line.id;v_left:=v_left-v_take;end if;exit when v_left=0;end loop;
  update items set cost=round(v_new_avg,2) where id=v_item_id;
  insert into inventory_events(item_id,location_id,qty_delta,reason,ref_type,ref_id,actor) values(v_item_id,p_location_id,v_qty,v_reason,'purchase_order',p_po_id,auth.uid());
 end loop;
 select bool_and(qty_received>=qty_ordered) into v_all_received from purchase_lines where po_id=p_po_id;
 update purchase_orders set status=case when v_all_received then 'Received' else 'Order Sent' end,received_at=now() where id=p_po_id;
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Purchase order received','purchase_order',p_po_id);
 return p_po_id;
end $$;

create index if not exists idx_inventory_events_location_created_at
  on public.inventory_events(location_id, created_at desc);
create unique index if not exists idx_inventory_events_adjustment_ref
  on public.inventory_events(ref_type, ref_id)
  where ref_type = 'inventory_adjustment' and ref_id is not null;

create or replace function public.ikon_adjust_inventory(
  p_adjustment_id text,
  p_item_id text,
  p_location_id text,
  p_qty_delta integer,
  p_reason text
) returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_qty integer;
  v_existing_item text;
  v_existing_location text;
begin
  if auth.uid() is null or not public.ikon_is_staff() then
    raise exception 'Staff sign-in required';
  end if;
  if nullif(trim(p_adjustment_id), '') is null then
    raise exception 'Adjustment ID is required';
  end if;
  if p_qty_delta is null or (p_qty_delta = 0 and trim(coalesce(p_reason, '')) not ilike 'Cycle count%') then
    raise exception 'Quantity change must be nonzero unless recording a cycle count';
  end if;
  if nullif(trim(p_reason), '') is null then
    raise exception 'A reason is required';
  end if;
  if not exists (select 1 from public.locations where id = p_location_id) then
    raise exception 'Unknown inventory location';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_adjustment_id, 0));
  select item_id, location_id into v_existing_item, v_existing_location
  from public.inventory_events
  where ref_type = 'inventory_adjustment' and ref_id = p_adjustment_id;
  if found then
    if v_existing_item <> p_item_id or v_existing_location <> p_location_id then
      raise exception 'Adjustment ID has already been used';
    end if;
    select qty into v_qty from public.inventory
    where item_id = p_item_id and location_id = p_location_id;
    return coalesce(v_qty, 0);
  end if;

  insert into public.inventory(item_id, location_id, qty, avg_cost)
  select id, p_location_id, 0, coalesce(cost, 0)
  from public.items
  where id = p_item_id
  on conflict (item_id, location_id) do nothing;

  select qty into v_qty
  from public.inventory
  where item_id = p_item_id and location_id = p_location_id
  for update;
  if not found then
    raise exception 'Unknown inventory item';
  end if;
  if v_qty + p_qty_delta < 0 then
    raise exception 'Adjustment would make inventory negative';
  end if;

  update public.inventory
  set qty = v_qty + p_qty_delta
  where item_id = p_item_id and location_id = p_location_id;

  insert into public.inventory_events(
    item_id, location_id, qty_delta, reason, ref_type, ref_id, actor
  ) values (
    p_item_id, p_location_id, p_qty_delta, trim(p_reason),
    'inventory_adjustment', p_adjustment_id, auth.uid()
  );
  insert into public.audit_log(actor, action, entity, entity_id)
  values (auth.uid(), 'Inventory movement', 'inventory_adjustment', p_adjustment_id);

  return v_qty + p_qty_delta;
end;
$$;

revoke all on function public.ikon_adjust_inventory(text, text, text, integer, text) from public;
grant execute on function public.ikon_adjust_inventory(text, text, text, integer, text) to authenticated;
