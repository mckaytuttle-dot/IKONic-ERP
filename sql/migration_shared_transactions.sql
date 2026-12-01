-- Apply this to an existing IKONic Supabase project after the original schema.
alter table suppliers add column if not exists active boolean not null default true;
alter table production_orders add column if not exists material_cost numeric(12,2) not null default 0;
alter table production_orders add column if not exists scrap_cost numeric(12,2) not null default 0;

-- Query indexes used by live inventory, reservations, PO receipts, and activity.
create index if not exists idx_inventory_location_item on inventory(location_id,item_id);
create index if not exists idx_sales_orders_status_location on sales_orders(status,location_id,created_at desc);
create index if not exists idx_sales_lines_order_id on sales_lines(order_id);
create index if not exists idx_sales_lines_item_order on sales_lines(item_id,order_id);
create index if not exists idx_purchase_orders_status_location on purchase_orders(status,location_id);
create index if not exists idx_purchase_lines_po_item on purchase_lines(po_id,item_id);
create index if not exists idx_inventory_events_created_at on inventory_events(created_at desc);
create index if not exists idx_audit_log_entity_created_at on audit_log(entity,entity_id,created_at desc);

-- POS commits the order and all stock movements in one transaction.
create or replace function ikon_commit_sale(p_order jsonb,p_lines jsonb) returns text language plpgsql security definer set search_path=public as $$
declare
 v_id text:=coalesce(p_order->>'id','SO-'||substr(gen_random_uuid()::text,1,8));
 v_loc text:=p_order->>'location_id'; v_customer text:=nullif(p_order->>'customer_id','');
 v_sub numeric:=0; v_cogs numeric:=0; v_discount numeric:=coalesce((p_order->>'discount')::numeric,0);
 v_tax_rate numeric; v_tax numeric; v_total numeric; v_line jsonb; v_item items%rowtype;
 v_qty int; v_stock int; v_reserved int; v_comp record;
begin
 if auth.uid() is null or not ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
 if not exists(select 1 from locations where id=v_loc) then raise exception 'Unknown sale location'; end if;
 for v_line in select value from jsonb_array_elements(p_lines) loop
  v_qty:=(v_line->>'qty')::int;
  if v_qty<1 then raise exception 'Quantity must be positive'; end if;
  select * into v_item from items where id=v_line->>'item_id';
  if not found then raise exception 'Unknown item'; end if;
  v_sub:=v_sub+v_item.price*v_qty; v_cogs:=v_cogs+v_item.cost*v_qty;
  select qty into v_stock from inventory where item_id=v_item.id and location_id=v_loc for update;
  select coalesce(sum(qty),0)::int into v_reserved from (select l.qty from sales_orders o join sales_lines l on l.order_id=o.id where o.status='Order Placed' and o.location_id=v_loc and l.item_id=v_item.id union all select (b.qty_per*l.qty)::int from sales_orders o join sales_lines l on l.order_id=o.id join bom b on b.parent_id=l.item_id join items parent on parent.id=l.item_id and parent.is_parent where o.status='Order Placed' and o.location_id=v_loc and b.component_id=v_item.id) held;
  if coalesce(v_stock,0)-coalesce(v_reserved,0)<v_qty then raise exception 'Insufficient available inventory for %',v_item.name; end if;
  update inventory set qty=qty-v_qty where item_id=v_item.id and location_id=v_loc;
  insert into inventory_events(item_id,location_id,qty_delta,reason,ref_type,ref_id,actor) values(v_item.id,v_loc,-v_qty,'POS sale','sales_order',v_id,auth.uid());
  if v_item.is_parent then
   for v_comp in select b.component_id,(b.qty_per*v_qty)::int as qty from bom b where b.parent_id=v_item.id loop
    select qty into v_stock from inventory where item_id=v_comp.component_id and location_id=v_loc for update;
    select coalesce(sum(qty),0)::int into v_reserved from (select l.qty from sales_orders o join sales_lines l on l.order_id=o.id where o.status='Order Placed' and o.location_id=v_loc and l.item_id=v_comp.component_id union all select (b.qty_per*l.qty)::int from sales_orders o join sales_lines l on l.order_id=o.id join bom b on b.parent_id=l.item_id join items parent on parent.id=l.item_id and parent.is_parent where o.status='Order Placed' and o.location_id=v_loc and b.component_id=v_comp.component_id) held;
    if coalesce(v_stock,0)-coalesce(v_reserved,0)<v_comp.qty then raise exception 'Insufficient available assembly component stock'; end if;
    update inventory set qty=qty-v_comp.qty where item_id=v_comp.component_id and location_id=v_loc;
    insert into inventory_events(item_id,location_id,qty_delta,reason,ref_type,ref_id,actor) values(v_comp.component_id,v_loc,-v_comp.qty,'BOM issue on sale','sales_order',v_id,auth.uid());
   end loop;
  end if;
 end loop;
 v_discount:=least(v_sub,greatest(0,v_discount));
 select coalesce(value,.075) into v_tax_rate from settings where key='tax_rate';
 v_tax:=round((v_sub-v_discount)*coalesce(v_tax_rate,.075),2); v_total:=v_sub-v_discount+v_tax;
 insert into sales_orders(id,customer_id,location_id,status,channel,subtotal,tax,discount,total,cogs) values(v_id,v_customer,v_loc,'Closed','POS',v_sub,v_tax,v_discount,v_total,v_cogs);
 for v_line in select value from jsonb_array_elements(p_lines) loop
  select * into v_item from items where id=v_line->>'item_id';
  insert into sales_lines(order_id,item_id,qty,unit_price,unit_cost) values(v_id,v_item.id,(v_line->>'qty')::int,v_item.price,v_item.cost);
 end loop;
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'POS sale','sales_order',v_id);
 return v_id;
end $$;

-- Customers reserve pickup stock; fulfillment is recorded by staff later.
create or replace function ikon_place_pickup(p_item_id text,p_qty int,p_location_id text) returns text language plpgsql security definer set search_path=public as $$
declare v_item items%rowtype; v_id text:='PU-'||substr(gen_random_uuid()::text,1,8); v_customer text; v_tax numeric; v_stock int;
begin
 if auth.uid() is null then raise exception 'Customer sign-in required'; end if;
 if p_qty<1 then raise exception 'Quantity must be positive'; end if;
 select * into v_item from items where id=p_item_id and price>0;
 if not found then raise exception 'Item is unavailable'; end if;
 if not exists(select 1 from locations where id=p_location_id) then raise exception 'Unknown pickup location'; end if;
 select qty into v_stock from inventory where item_id=p_item_id and location_id=p_location_id for update;
 if coalesce(v_stock,0)<p_qty then raise exception 'Insufficient pickup stock; ask staff to place a backorder'; end if;
 select id into v_customer from customers where lower(email)=lower(auth.jwt()->>'email') limit 1;
 if v_customer is null then
  v_customer:=auth.uid()::text;
  insert into customers(id,name,email) values(v_customer,coalesce(auth.jwt()->>'email','IKONic customer'),auth.jwt()->>'email') on conflict(id) do nothing;
 end if;
 select coalesce(value,.075) into v_tax from settings where key='tax_rate';
 insert into sales_orders(id,customer_id,location_id,status,channel,subtotal,tax,total,cogs) values(v_id,v_customer,p_location_id,'Order Placed','Pickup',v_item.price*p_qty,round(v_item.price*p_qty*coalesce(v_tax,.075),2),round(v_item.price*p_qty*(1+coalesce(v_tax,.075)),2),v_item.cost*p_qty);
 insert into sales_lines(order_id,item_id,qty,unit_price,unit_cost) values(v_id,v_item.id,p_qty,v_item.price,v_item.cost);
 return v_id;
end $$;

alter table suppliers add column if not exists active boolean not null default true;

alter table production_orders add column if not exists material_cost numeric(12,2) not null default 0;
alter table production_orders add column if not exists scrap_cost numeric(12,2) not null default 0;

-- Transactional order lifecycle updates keep shared inventory and order status together.
create or replace function ikon_fulfill_order(p_order_id text) returns text
language plpgsql security definer set search_path=public as $$
declare v_order sales_orders%rowtype; v_need record; v_stock int;
begin
 if auth.uid() is null or not ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
 select * into v_order from sales_orders where id=p_order_id for update;
 if not found then raise exception 'Order not found'; end if;
 if v_order.status<>'Order Placed' then raise exception 'Order is no longer awaiting fulfillment'; end if;
 for v_need in
  select item_id,sum(qty)::int qty from (
   select l.item_id,l.qty from sales_lines l where l.order_id=p_order_id
   union all
   select b.component_id,(b.qty_per*l.qty)::int from sales_lines l join bom b on b.parent_id=l.item_id join items parent on parent.id=l.item_id and parent.is_parent where l.order_id=p_order_id
  ) requirements group by item_id
 loop
  select qty into v_stock from inventory where item_id=v_need.item_id and location_id=v_order.location_id for update;
  if coalesce(v_stock,0)<v_need.qty then raise exception 'Insufficient stock for item %',v_need.item_id; end if;
 end loop;
 for v_need in
  select item_id,sum(qty)::int qty from (
   select l.item_id,l.qty from sales_lines l where l.order_id=p_order_id
   union all
   select b.component_id,(b.qty_per*l.qty)::int from sales_lines l join bom b on b.parent_id=l.item_id join items parent on parent.id=l.item_id and parent.is_parent where l.order_id=p_order_id
  ) requirements group by item_id
 loop
  update inventory set qty=qty-v_need.qty where item_id=v_need.item_id and location_id=v_order.location_id;
  insert into inventory_events(item_id,location_id,qty_delta,reason,ref_type,ref_id,actor) values(v_need.item_id,v_order.location_id,-v_need.qty,'Sales order fulfillment','sales_order',p_order_id,auth.uid());
 end loop;
 update sales_orders set status='Fulfilled',closed_at=now() where id=p_order_id;
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Order fulfilled','sales_order',p_order_id);
 return p_order_id;
end $$;

create or replace function ikon_cancel_order(p_order_id text) returns text
language plpgsql security definer set search_path=public as $$
declare v_status text;
begin
 if auth.uid() is null or not ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
 select status into v_status from sales_orders where id=p_order_id for update;
 if not found then raise exception 'Order not found'; end if;
 if v_status<>'Order Placed' then raise exception 'Only unfulfilled orders can be cancelled'; end if;
 update sales_orders set status='Cancelled' where id=p_order_id;
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Order cancelled','sales_order',p_order_id);
 return p_order_id;
end $$;

create or replace function ikon_close_order(p_order_id text) returns text
language plpgsql security definer set search_path=public as $$
declare v_status text;
begin
 if auth.uid() is null or not ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
 select status into v_status from sales_orders where id=p_order_id for update;
 if not found then raise exception 'Order not found'; end if;
 if v_status<>'Fulfilled' then raise exception 'Only fulfilled orders can be closed'; end if;
 update sales_orders set status='Closed' where id=p_order_id;
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Order closed','sales_order',p_order_id);
 return p_order_id;
end $$;

-- A partial PO receipt updates its lines, stock, item cost, and audit entry atomically.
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

alter table returns add column if not exists replacement_item_id text references items;
create or replace function ikon_process_return(p_return jsonb) returns text
language plpgsql security definer set search_path=public as $$
declare v_order_id text:=p_return->>'order_id';v_item_id text:=p_return->>'item_id';v_loc text:=p_return->>'location_id';v_replacement text:=nullif(p_return->>'replacement_item_id','');v_disposition text:=p_return->>'disposition';v_qty int:=(p_return->>'qty')::int;v_line sales_lines%rowtype;v_order sales_orders%rowtype;v_item items%rowtype;v_replace items%rowtype;v_refund numeric;v_stock int;v_avg numeric;
begin
 if auth.uid() is null or not ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
 if v_qty<1 or v_disposition not in ('Restock','Quality failure','Exchange','Scrap') then raise exception 'Invalid return details'; end if;
 select * into v_order from sales_orders where id=v_order_id for update;
 if not found or v_order.status not in ('Closed','Fulfilled') then raise exception 'Original sale is not eligible for return'; end if;
 select * into v_line from sales_lines where order_id=v_order_id and item_id=v_item_id for update;
 if not found or v_qty>v_line.qty-v_line.returned_qty then raise exception 'Return quantity exceeds remaining sold quantity'; end if;
 select * into v_item from items where id=v_item_id;
 v_refund:=v_qty*v_line.unit_price;
 if v_disposition='Exchange' then
  if v_replacement is null then raise exception 'Choose a replacement item'; end if;
  select * into v_replace from items where id=v_replacement and price>0;
  if not found then raise exception 'Replacement item is unavailable'; end if;
  select qty into v_stock from inventory where item_id=v_replacement and location_id=v_loc for update;
  if coalesce(v_stock,0)<v_qty then raise exception 'Insufficient replacement stock'; end if;
  v_refund:=v_refund-v_qty*v_replace.price;
 end if;
 update sales_lines set returned_qty=returned_qty+v_qty where id=v_line.id;
 if v_disposition in ('Restock','Exchange') then
  select avg_cost into v_avg from inventory where item_id=v_item_id and location_id=v_loc for update;
  insert into inventory(item_id,location_id,qty,avg_cost) values(v_item_id,v_loc,v_qty,coalesce(v_avg,v_item.cost)) on conflict(item_id,location_id) do update set qty=inventory.qty+excluded.qty;
  insert into inventory_events(item_id,location_id,qty_delta,reason,ref_type,ref_id,actor) values(v_item_id,v_loc,v_qty,'Customer return','return',p_return->>'id',auth.uid());
 end if;
 if v_disposition='Exchange' then
  update inventory set qty=qty-v_qty where item_id=v_replacement and location_id=v_loc;
  insert into inventory_events(item_id,location_id,qty_delta,reason,ref_type,ref_id,actor) values(v_replacement,v_loc,-v_qty,'Exchange item issued','return',p_return->>'id',auth.uid());
 end if;
 update sales_orders set total=greatest(0,total-v_refund),cogs=greatest(0,cogs-case when v_disposition in ('Restock','Exchange') then v_qty*v_line.unit_cost else 0 end+case when v_disposition='Exchange' then v_qty*v_replace.cost else 0 end) where id=v_order_id;
 insert into returns(id,order_id,item_id,location_id,qty,reason,disposition,refund,replacement_item_id,created_at) values(p_return->>'id',v_order_id,v_item_id,v_loc,v_qty,p_return->>'reason',v_disposition,v_refund,v_replacement,now());
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Return processed','return',p_return->>'id');
 return p_return->>'id';
end $$;

-- Pickup requests reserve available stock without deducting it before staff fulfillment.
create or replace function ikon_place_pickup(p_item_id text,p_qty int,p_location_id text) returns text
language plpgsql security definer set search_path=public as $$
declare v_item items%rowtype;v_id text:='PU-'||substr(gen_random_uuid()::text,1,8);v_customer text;v_tax numeric;v_need record;v_stock int;v_reserved int;
begin
 if auth.uid() is null then raise exception 'Customer sign-in required'; end if;
 if p_qty<1 then raise exception 'Quantity must be positive'; end if;
 select * into v_item from items where id=p_item_id and price>0;
 if not found then raise exception 'Item is unavailable'; end if;
 if not exists(select 1 from locations where id=p_location_id) then raise exception 'Unknown pickup location'; end if;
 for v_need in
  select item_id,sum(qty)::int qty from (
   select p_item_id as item_id,p_qty as qty
   union all
   select b.component_id,(b.qty_per*p_qty)::int from bom b join items parent on parent.id=b.parent_id and parent.is_parent where b.parent_id=p_item_id
  ) need group by item_id order by item_id
 loop
  select qty into v_stock from inventory where item_id=v_need.item_id and location_id=p_location_id for update;
  select coalesce(sum(l.qty),0)::int into v_reserved from sales_orders o join sales_lines l on l.order_id=o.id where o.status='Order Placed' and o.location_id=p_location_id and l.item_id=v_need.item_id;
  select v_reserved+coalesce(sum((b.qty_per*l.qty)::int),0)::int into v_reserved from sales_orders o join sales_lines l on l.order_id=o.id join bom b on b.parent_id=l.item_id join items parent on parent.id=l.item_id and parent.is_parent where o.status='Order Placed' and o.location_id=p_location_id and b.component_id=v_need.item_id;
  if coalesce(v_stock,0)-coalesce(v_reserved,0)<v_need.qty then raise exception 'Insufficient available pickup stock'; end if;
 end loop;
 select id into v_customer from customers where lower(email)=lower(auth.jwt()->>'email') limit 1;
 if v_customer is null then v_customer:=auth.uid()::text;insert into customers(id,name,email) values(v_customer,coalesce(auth.jwt()->>'email','IKONic customer'),auth.jwt()->>'email') on conflict(id) do nothing;end if;
 select coalesce(value,.075) into v_tax from settings where key='tax_rate';
 insert into sales_orders(id,customer_id,location_id,status,channel,subtotal,tax,total,cogs) values(v_id,v_customer,p_location_id,'Order Placed','Pickup',v_item.price*p_qty,round(v_item.price*p_qty*coalesce(v_tax,.075),2),round(v_item.price*p_qty*(1+coalesce(v_tax,.075)),2),v_item.cost*p_qty);
 insert into sales_lines(order_id,item_id,qty,unit_price,unit_cost) values(v_id,v_item.id,p_qty,v_item.price,v_item.cost);
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Pickup order placed','sales_order',v_id);
 return v_id;
end $$;

create or replace function ikon_create_sales_order(p_order jsonb,p_lines jsonb) returns text
language plpgsql security definer set search_path=public as $$
declare v_id text:=coalesce(p_order->>'id','SO-'||substr(gen_random_uuid()::text,1,8));v_loc text:=p_order->>'location_id';v_customer text:=nullif(p_order->>'customer_id','');v_line jsonb;v_need record;v_qty int;v_stock int;v_reserved int;v_sub numeric:=0;v_cogs numeric:=0;v_tax_rate numeric;v_tax numeric;
begin
 if auth.uid() is null or not ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
 if not exists(select 1 from locations where id=v_loc) then raise exception 'Unknown sales location'; end if;
 -- Validate sellable items and compute totals from current catalog costs and prices.
 if exists(select 1 from jsonb_array_elements(p_lines) x where coalesce((x.value->>'qty')::int,0)<1 or not exists(select 1 from items i where i.id=x.value->>'item_id' and i.price>0)) then raise exception 'Each line needs a sellable item and positive quantity'; end if;
 select coalesce(sum(i.price*(x.value->>'qty')::int),0),coalesce(sum(i.cost*(x.value->>'qty')::int),0) into v_sub,v_cogs from jsonb_array_elements(p_lines) x join items i on i.id=x.value->>'item_id' and i.price>0;
 if v_sub<=0 then raise exception 'Add at least one sellable item'; end if;
 for v_need in select item_id,sum(qty)::int qty from (select x.value->>'item_id' item_id,(x.value->>'qty')::int qty from jsonb_array_elements(p_lines) x union all select b.component_id,(b.qty_per*(x.value->>'qty')::int)::int from jsonb_array_elements(p_lines) x join bom b on b.parent_id=x.value->>'item_id' join items parent on parent.id=b.parent_id and parent.is_parent) req group by item_id order by item_id loop
  select qty into v_stock from inventory where item_id=v_need.item_id and location_id=v_loc for update;
  select coalesce(sum(l.qty),0)::int into v_reserved from sales_orders o join sales_lines l on l.order_id=o.id where o.status='Order Placed' and o.location_id=v_loc and l.item_id=v_need.item_id;
  select v_reserved+coalesce(sum((b.qty_per*l.qty)::int),0)::int into v_reserved from sales_orders o join sales_lines l on l.order_id=o.id join bom b on b.parent_id=l.item_id join items parent on parent.id=l.item_id and parent.is_parent where o.status='Order Placed' and o.location_id=v_loc and b.component_id=v_need.item_id;
  if coalesce(v_stock,0)-coalesce(v_reserved,0)<v_need.qty then raise exception 'Insufficient available stock for %',v_need.item_id; end if;
 end loop;
 select coalesce(value,.075) into v_tax_rate from settings where key='tax_rate';v_tax:=round(v_sub*coalesce(v_tax_rate,.075),2);
 insert into sales_orders(id,customer_id,location_id,status,channel,subtotal,tax,total,cogs) values(v_id,v_customer,v_loc,'Order Placed','Pickup',v_sub,v_tax,v_sub+v_tax,v_cogs);
 for v_line in select value from jsonb_array_elements(p_lines) loop
  insert into sales_lines(order_id,item_id,qty,unit_price,unit_cost) select v_id,i.id,(v_line->>'qty')::int,i.price,i.cost from items i where i.id=v_line->>'item_id';
 end loop;
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Sales order created','sales_order',v_id);
 return v_id;
end $$;

-- Indexes for high-frequency inventory, reservation, PO receipt, and activity queries.
create index if not exists idx_inventory_location_item on inventory(location_id,item_id);
create index if not exists idx_sales_orders_status_location on sales_orders(status,location_id,created_at desc);
create index if not exists idx_sales_lines_order_id on sales_lines(order_id);
create index if not exists idx_sales_lines_item_order on sales_lines(item_id,order_id);
create index if not exists idx_purchase_orders_status_location on purchase_orders(status,location_id);
create index if not exists idx_purchase_lines_po_item on purchase_lines(po_id,item_id);
create index if not exists idx_inventory_events_created_at on inventory_events(created_at desc);
create index if not exists idx_audit_log_entity_created_at on audit_log(entity,entity_id,created_at desc);

-- Create a multi-line PO in one request so every user sees its header and lines together.
create or replace function ikon_create_purchase_order(p_order jsonb,p_lines jsonb) returns text
language plpgsql security definer set search_path=public as $$
declare v_id text:=coalesce(nullif(p_order->>'id',''),'PO-'||substr(gen_random_uuid()::text,1,8));v_supplier text:=p_order->>'supplier_id';v_location text:=p_order->>'location_id';v_line jsonb;v_total numeric:=0;v_qty int;v_unit numeric;
begin
 if auth.uid() is null or not ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
 if not exists(select 1 from suppliers where id=v_supplier and active) then raise exception 'Supplier is unavailable'; end if;
 if not exists(select 1 from locations where id=v_location) then raise exception 'Unknown receiving location'; end if;
 if jsonb_typeof(p_lines)<>'array' or jsonb_array_length(p_lines)=0 then raise exception 'Add at least one PO item'; end if;
 for v_line in select value from jsonb_array_elements(p_lines) loop
  v_qty:=coalesce((v_line->>'qty_ordered')::int,0);
  if v_qty<1 then raise exception 'PO quantities must be positive'; end if;
  select cost into v_unit from items where id=v_line->>'item_id';
  if not found then raise exception 'PO item not found'; end if;
  v_total:=v_total+v_unit*v_qty;
 end loop;
 insert into purchase_orders(id,supplier_id,location_id,status,ordered_at,expected_at,payment_due,paid,total)
 values(v_id,v_supplier,v_location,'Order Sent',coalesce((p_order->>'ordered_at')::timestamptz,now()),(p_order->>'expected_at')::timestamptz::date,(p_order->>'payment_due')::timestamptz::date,0,v_total);
 for v_line in select value from jsonb_array_elements(p_lines) loop
  select cost into v_unit from items where id=v_line->>'item_id';
  insert into purchase_lines(id,po_id,item_id,qty_ordered,qty_received,unit_cost)
  values(coalesce(nullif(v_line->>'id','')::uuid,gen_random_uuid()),v_id,v_line->>'item_id',(v_line->>'qty_ordered')::int,0,v_unit);
 end loop;
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Purchase order created','purchase_order',v_id);
 return v_id;
end $$;
