-- IKONic Supabase schema. Run in Supabase SQL Editor. Designed for RLS and live subscriptions.
create extension if not exists pgcrypto;
create table if not exists profiles(id uuid primary key references auth.users on delete cascade, full_name text, role text not null default 'customer' check(role in ('admin','manager','staff','customer')), created_at timestamptz not null default now());
create table if not exists locations(id text primary key, name text not null, kind text not null default 'store', city text not null);
create table if not exists suppliers(id text primary key, name text not null, contact_name text, email text, phone text, lead_days int not null default 14, payment_terms int not null default 30, active boolean not null default true, created_at timestamptz not null default now());
create table if not exists customers(id text primary key, name text not null, email text, phone text, loyalty_points int not null default 0, created_at timestamptz not null default now());
create table if not exists items(id text primary key, sku text unique not null, barcode text unique not null, name text not null, category text not null, description text, cost numeric(12,2) not null, price numeric(12,2) not null, lead_days int not null default 14, reorder_point int not null default 5, supplier_id text references suppliers, is_parent boolean not null default false, emoji text, created_at timestamptz not null default now());
create table if not exists bom(parent_id text references items on delete cascade, component_id text references items, qty_per numeric(12,3) not null, primary key(parent_id,component_id));
create table if not exists inventory(item_id text references items on delete cascade, location_id text references locations, qty int not null default 0, avg_cost numeric(12,2) not null default 0, primary key(item_id,location_id));
create table if not exists inventory_events(id uuid primary key default gen_random_uuid(), item_id text references items, location_id text references locations, qty_delta int not null, reason text not null, ref_type text, ref_id text, actor uuid references auth.users, created_at timestamptz not null default now());
create table if not exists sales_orders(id text primary key, customer_id text references customers, location_id text references locations, status text not null default 'Order Placed', channel text not null default 'POS', subtotal numeric(12,2) not null default 0, tax numeric(12,2) not null default 0, discount numeric(12,2) not null default 0, total numeric(12,2) not null default 0, cogs numeric(12,2) not null default 0, created_at timestamptz not null default now(), required_ship_date date, fulfillment_shortage int not null default 0, closed_at timestamptz);
alter table sales_orders add column if not exists required_ship_date date;
alter table sales_orders add column if not exists fulfillment_shortage int not null default 0;
create table if not exists sales_lines(id uuid primary key default gen_random_uuid(), order_id text references sales_orders on delete cascade, item_id text references items, qty int not null, unit_price numeric(12,2) not null, unit_cost numeric(12,2) not null, returned_qty int not null default 0);
create table if not exists purchase_orders(id text primary key, supplier_id text references suppliers, location_id text references locations, status text not null default 'Order Sent', ordered_at timestamptz not null default now(), expected_at date, received_at timestamptz, payment_due date, paid numeric(12,2) not null default 0, total numeric(12,2) not null default 0);
create table if not exists purchase_lines(id uuid primary key default gen_random_uuid(), po_id text references purchase_orders on delete cascade, item_id text references items, qty_ordered int not null, qty_received int not null default 0, unit_cost numeric(12,2) not null);
create table if not exists production_orders(id text primary key, item_id text references items, location_id text references locations, qty_started int not null, qty_good int not null default 0, qty_scrap int not null default 0, scrap_reason text, status text not null default 'Planned', started_at timestamptz, finished_at timestamptz, unit_cost numeric(12,2), material_cost numeric(12,2) not null default 0, scrap_cost numeric(12,2) not null default 0);
create table if not exists returns(id text primary key, order_id text references sales_orders, item_id text references items, location_id text references locations, qty int not null, reason text not null, disposition text not null, refund numeric(12,2) not null, created_at timestamptz not null default now());
create table if not exists transfers(id text primary key, item_id text references items, from_location text references locations, to_location text references locations, qty int not null, status text not null default 'In Transit', created_at timestamptz not null default now(), received_at timestamptz);
create table if not exists settings(key text primary key, value numeric not null);
create table if not exists audit_log(id uuid primary key default gen_random_uuid(), actor uuid references auth.users, action text not null, entity text not null, entity_id text, created_at timestamptz not null default now());
create or replace function ikon_is_staff() returns boolean language sql stable security definer set search_path=public as $$ select exists(select 1 from profiles where id=auth.uid() and role in ('admin','manager','staff')) $$;
do $$ declare t text; begin foreach t in array array['profiles','locations','suppliers','customers','items','bom','inventory','inventory_events','sales_orders','sales_lines','purchase_orders','purchase_lines','production_orders','returns','transfers','settings','audit_log'] loop execute format('alter table %I enable row level security',t); execute format('drop policy if exists %I on %I','ikon_read_'||t,t); execute format('create policy %I on %I for select to authenticated using (ikon_is_staff())','ikon_read_'||t,t); execute format('drop policy if exists %I on %I','ikon_staff_'||t,t); if t='customers' then execute format('create policy %I on %I for all to authenticated using (ikon_is_staff() or auth.uid()::text = id) with check (ikon_is_staff() or auth.uid()::text = id)','ikon_staff_'||t,t); else execute format('create policy %I on %I for all to authenticated using (ikon_is_staff()) with check (ikon_is_staff())','ikon_staff_'||t,t); end if; end loop; end $$;
alter table inventory_events replica identity full; alter table inventory replica identity full; alter table sales_orders replica identity full; alter table purchase_orders replica identity full;
do $$ declare t text; begin foreach t in array array['inventory','sales_orders','sales_lines','purchase_orders','purchase_lines','production_orders','returns','transfers','settings','customers','suppliers','items'] loop begin execute format('alter publication supabase_realtime add table %I',t); exception when duplicate_object then null; end; end loop; end $$;
insert into settings(key,value) values('ordering_cost',65),('annual_holding_rate',0.24),('tax_rate',0.075) on conflict(key) do nothing;

-- Safe defaults: self-service signups are customers. Promote the first manager in SQL Editor.
create or replace function ikon_new_profile() returns trigger language plpgsql security definer set search_path=public as $$
begin
 insert into profiles(id,full_name,role) values(new.id,coalesce(new.raw_user_meta_data->>'full_name',split_part(coalesce(new.email,''),'@',1)),'customer') on conflict(id) do nothing;
 return new;
end $$;
drop trigger if exists ikon_auth_profile on auth.users;
create trigger ikon_auth_profile after insert on auth.users for each row execute function ikon_new_profile();

drop policy if exists ikon_read_profiles on profiles;
create policy ikon_read_profiles on profiles for select to authenticated using (id=auth.uid() or ikon_is_staff());
drop policy if exists ikon_profile_self_insert on profiles;
create policy ikon_profile_self_insert on profiles for insert to authenticated with check (id=auth.uid() and role='customer');
drop policy if exists ikon_profile_self_update on profiles;
create policy ikon_profile_self_update on profiles for update to authenticated using(id=auth.uid()) with check(id=auth.uid() and role='customer');

-- Catalog and availability are readable to signed-in pickup customers.
drop policy if exists ikon_catalog_read on locations;
create policy ikon_catalog_read on locations for select to authenticated using (true);
drop policy if exists ikon_items_read on items;
create policy ikon_items_read on items for select to authenticated using (true);
drop policy if exists ikon_bom_read on bom;
create policy ikon_bom_read on bom for select to authenticated using (true);
drop policy if exists ikon_inventory_read on inventory;
create policy ikon_inventory_read on inventory for select to authenticated using (true);
drop policy if exists ikon_customers_read_self on customers;
create policy ikon_customers_read_self on customers for select to authenticated using (ikon_is_staff() or lower(email)=lower(auth.jwt()->>'email'));
drop policy if exists ikon_orders_read_owner on sales_orders;
create policy ikon_orders_read_owner on sales_orders for select to authenticated using (ikon_is_staff() or customer_id in (select id from customers where lower(email)=lower(auth.jwt()->>'email')));
drop policy if exists ikon_lines_read_owner on sales_lines;
create policy ikon_lines_read_owner on sales_lines for select to authenticated using (ikon_is_staff() or exists(select 1 from sales_orders o join customers c on c.id=o.customer_id where o.id=sales_lines.order_id and lower(c.email)=lower(auth.jwt()->>'email')));

-- POS commits the order and all stock movements in one transaction.
create or replace function ikon_commit_sale(p_order jsonb,p_lines jsonb) returns text language plpgsql security definer set search_path=public as $$
declare
 v_id text:=coalesce(p_order->>'id','SO-'||substr(gen_random_uuid()::text,1,8));
 v_loc text:=p_order->>'location_id'; v_customer text:=nullif(p_order->>'customer_id','');
 v_sub numeric:=0; v_cogs numeric:=0; v_discount numeric:=coalesce((p_order->>'discount')::numeric,0);
 v_tax_rate numeric; v_tax numeric; v_total numeric; v_line jsonb; v_item items%rowtype;
 v_qty int; v_stock int; v_comp record;
begin
 if auth.uid() is null or not ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
 if not exists(select 1 from locations where id=v_loc) then raise exception 'Unknown sale location'; end if;
 if p_lines is null or jsonb_typeof(p_lines)<>'array' or jsonb_array_length(p_lines)=0 then raise exception 'Add at least one item'; end if;
 if exists(select 1 from jsonb_array_elements(p_lines) x where coalesce((x.value->>'qty')::int,0)<1 or (x.value->>'qty')::int>5000 or not exists(select 1 from items i where i.id=x.value->>'item_id' and i.price>0)) then raise exception 'Each line needs a sellable item and quantity from 1 to 5,000'; end if;
 if exists(select 1 from jsonb_array_elements(p_lines) x group by x.value->>'item_id' having sum((x.value->>'qty')::int)>5000) then raise exception 'A single item cannot exceed 5,000 units'; end if;
 for v_line in select value from jsonb_array_elements(p_lines) loop
  v_qty:=(v_line->>'qty')::int;
  select * into v_item from items where id=v_line->>'item_id';
  v_sub:=v_sub+v_item.price*v_qty; v_cogs:=v_cogs+v_item.cost*v_qty;
  insert into inventory(item_id,location_id,qty,avg_cost) values(v_item.id,v_loc,0,v_item.cost) on conflict(item_id,location_id) do nothing;
  select qty into v_stock from inventory where item_id=v_item.id and location_id=v_loc for update;
  update inventory set qty=qty-v_qty where item_id=v_item.id and location_id=v_loc;
  insert into inventory_events(item_id,location_id,qty_delta,reason,ref_type,ref_id,actor) values(v_item.id,v_loc,-v_qty,'POS sale','sales_order',v_id,auth.uid());
  if v_item.is_parent then
   for v_comp in select b.component_id,(b.qty_per*v_qty)::int as qty from bom b where b.parent_id=v_item.id loop
    insert into inventory(item_id,location_id,qty,avg_cost) select i.id,v_loc,0,i.cost from items i where i.id=v_comp.component_id on conflict(item_id,location_id) do nothing;
    select qty into v_stock from inventory where item_id=v_comp.component_id and location_id=v_loc for update;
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
-- Pickup requests may be backordered for class demonstrations; staff fulfillment updates inventory.
create or replace function ikon_place_pickup(p_item_id text,p_qty int,p_location_id text) returns text
language plpgsql security definer set search_path=public as $$
declare v_item items%rowtype;v_id text:='PU-'||substr(gen_random_uuid()::text,1,8);v_customer text;v_tax numeric;
begin
 if auth.uid() is null then raise exception 'Customer sign-in required'; end if;
 if p_qty<1 or p_qty>5000 then raise exception 'Quantity must be between 1 and 5,000'; end if;
 select * into v_item from items where id=p_item_id and price>0;
 if not found then raise exception 'Item is unavailable'; end if;
 if not exists(select 1 from locations where id=p_location_id) then raise exception 'Unknown pickup location'; end if;
 select id into v_customer from customers where lower(email)=lower(auth.jwt()->>'email') limit 1;
 if v_customer is null then v_customer:=auth.uid()::text;insert into customers(id,name,email) values(v_customer,coalesce(auth.jwt()->>'email','IKONic customer'),auth.jwt()->>'email') on conflict(id) do nothing;end if;
 select coalesce(value,.075) into v_tax from settings where key='tax_rate';
 insert into sales_orders(id,customer_id,location_id,status,channel,subtotal,tax,total,cogs) values(v_id,v_customer,p_location_id,'Order Placed','Pickup',v_item.price*p_qty,round(v_item.price*p_qty*coalesce(v_tax,.075),2),round(v_item.price*p_qty*(1+coalesce(v_tax,.075)),2),v_item.cost*p_qty);
 insert into sales_lines(order_id,item_id,qty,unit_price,unit_cost) values(v_id,v_item.id,p_qty,v_item.price,v_item.cost);
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Pickup order placed','sales_order',v_id);
 return v_id;
end $$;
revoke all on function ikon_place_pickup(text,int,text) from public;
grant execute on function ikon_place_pickup(text,int,text) to authenticated;

alter table suppliers add column if not exists active boolean not null default true;

alter table production_orders add column if not exists material_cost numeric(12,2) not null default 0;
alter table production_orders add column if not exists scrap_cost numeric(12,2) not null default 0;

-- Transactional order lifecycle updates keep shared inventory and order status together.
create or replace function ikon_fulfill_order(p_order_id text) returns text
language plpgsql security definer set search_path=public as $$
declare v_order sales_orders%rowtype; v_need record; v_onhand int; v_shortage int:=0;
begin
 if auth.uid() is null or not ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
 select * into v_order from sales_orders where id=p_order_id for update;
 if not found then raise exception 'Order not found'; end if;
 if v_order.status<>'Order Placed' then raise exception 'Order is no longer awaiting fulfillment'; end if;
 if exists(select 1 from sales_lines where order_id=p_order_id and (qty<1 or qty>5000)) then raise exception 'An order line must be between 1 and 5,000 units'; end if;
 for v_need in select item_id,sum(qty)::int qty from (select l.item_id,l.qty from sales_lines l where l.order_id=p_order_id union all select b.component_id,(b.qty_per*l.qty)::int from sales_lines l join bom b on b.parent_id=l.item_id join items parent on parent.id=l.item_id and parent.is_parent where l.order_id=p_order_id) requirements group by item_id order by item_id loop
  insert into inventory(item_id,location_id,qty,avg_cost) select i.id,v_order.location_id,0,i.cost from items i where i.id=v_need.item_id on conflict(item_id,location_id) do nothing;
  perform 1 from inventory where item_id=v_need.item_id and location_id=v_order.location_id for update;
 end loop;
 for v_need in select item_id,sum(qty)::int qty from (select l.item_id,l.qty from sales_lines l where l.order_id=p_order_id union all select b.component_id,(b.qty_per*l.qty)::int from sales_lines l join bom b on b.parent_id=l.item_id join items parent on parent.id=l.item_id and parent.is_parent where l.order_id=p_order_id) requirements group by item_id order by item_id loop
  select qty into v_onhand from inventory where item_id=v_need.item_id and location_id=v_order.location_id;
  v_shortage:=v_shortage+greatest(v_need.qty-coalesce(v_onhand,0),0);
  update inventory set qty=qty-v_need.qty where item_id=v_need.item_id and location_id=v_order.location_id;
  insert into inventory_events(item_id,location_id,qty_delta,reason,ref_type,ref_id,actor) values(v_need.item_id,v_order.location_id,-v_need.qty,'Sales order fulfillment','sales_order',p_order_id,auth.uid());
 end loop;
 update sales_orders set status='Fulfilled',fulfillment_shortage=v_shortage,closed_at=now() where id=p_order_id;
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
  v_item_id:=v_req->>'item_id';v_qty:=coalesce((v_req->>'qty')::int,0);v_reason:=coalesce(nullif(v_req->>'reason_code',''),'RC01 — Purchase order receipt');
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
-- Customer pickup requests may be backordered for class demonstrations; staff fulfillment updates inventory.
-- Pickup requests may be backordered for class demonstrations; staff fulfillment updates inventory.
create or replace function ikon_place_pickup(p_item_id text,p_qty int,p_location_id text) returns text
language plpgsql security definer set search_path=public as $$
declare v_item items%rowtype;v_id text:='PU-'||substr(gen_random_uuid()::text,1,8);v_customer text;v_tax numeric;
begin
 if auth.uid() is null then raise exception 'Customer sign-in required'; end if;
 if p_qty<1 or p_qty>5000 then raise exception 'Quantity must be between 1 and 5,000'; end if;
 select * into v_item from items where id=p_item_id and price>0;
 if not found then raise exception 'Item is unavailable'; end if;
 if not exists(select 1 from locations where id=p_location_id) then raise exception 'Unknown pickup location'; end if;
 select id into v_customer from customers where lower(email)=lower(auth.jwt()->>'email') limit 1;
 if v_customer is null then v_customer:=auth.uid()::text;insert into customers(id,name,email) values(v_customer,coalesce(auth.jwt()->>'email','IKONic customer'),auth.jwt()->>'email') on conflict(id) do nothing;end if;
 select coalesce(value,.075) into v_tax from settings where key='tax_rate';
 insert into sales_orders(id,customer_id,location_id,status,channel,subtotal,tax,total,cogs) values(v_id,v_customer,p_location_id,'Order Placed','Pickup',v_item.price*p_qty,round(v_item.price*p_qty*coalesce(v_tax,.075),2),round(v_item.price*p_qty*(1+coalesce(v_tax,.075)),2),v_item.cost*p_qty);
 insert into sales_lines(order_id,item_id,qty,unit_price,unit_cost) values(v_id,v_item.id,p_qty,v_item.price,v_item.cost);
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Pickup order placed','sales_order',v_id);
 return v_id;
end $$;
revoke all on function ikon_place_pickup(text,int,text) from public;
grant execute on function ikon_place_pickup(text,int,text) to authenticated;
revoke all on function ikon_place_pickup(text,int,text) from public;
grant execute on function ikon_place_pickup(text,int,text) to authenticated;

create or replace function ikon_create_sales_order(p_order jsonb,p_lines jsonb) returns text
language plpgsql security definer set search_path=public as $$
declare v_id text:=coalesce(p_order->>'id','SO-'||substr(gen_random_uuid()::text,1,8));v_loc text:=p_order->>'location_id';v_customer text:=nullif(p_order->>'customer_id','');v_line jsonb;v_sub numeric:=0;v_cogs numeric:=0;v_tax_rate numeric;v_tax numeric;
begin
 if auth.uid() is null or not ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
 if not exists(select 1 from locations where id=v_loc) then raise exception 'Unknown sales location'; end if;
 if p_lines is null or jsonb_typeof(p_lines)<>'array' or jsonb_array_length(p_lines)=0 then raise exception 'Add at least one item'; end if;
 if exists(select 1 from jsonb_array_elements(p_lines) x where coalesce((x.value->>'qty')::int,0)<1 or (x.value->>'qty')::int>5000 or not exists(select 1 from items i where i.id=x.value->>'item_id' and i.price>0)) then raise exception 'Each line needs a sellable item and quantity from 1 to 5,000'; end if;
 if exists(select 1 from jsonb_array_elements(p_lines) x group by x.value->>'item_id' having sum((x.value->>'qty')::int)>5000) then raise exception 'A single item cannot exceed 5,000 units'; end if;
 select coalesce(sum(i.price*(x.value->>'qty')::int),0),coalesce(sum(i.cost*(x.value->>'qty')::int),0) into v_sub,v_cogs from jsonb_array_elements(p_lines) x join items i on i.id=x.value->>'item_id' and i.price>0;
 if v_sub<=0 then raise exception 'Add at least one sellable item'; end if;
 select coalesce(value,.075) into v_tax_rate from settings where key='tax_rate';v_tax:=round(v_sub*coalesce(v_tax_rate,.075),2);
 insert into sales_orders(id,customer_id,location_id,status,channel,subtotal,tax,total,cogs,required_ship_date) values(v_id,v_customer,v_loc,'Order Placed','Pickup',v_sub,v_tax,v_sub+v_tax,v_cogs,nullif(p_order->>'required_ship_date','')::date);
 for v_line in select value from jsonb_array_elements(p_lines) loop
  insert into sales_lines(order_id,item_id,qty,unit_price,unit_cost) select v_id,i.id,(v_line->>'qty')::int,i.price,i.cost from items i where i.id=v_line->>'item_id';
 end loop;
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Sales order created','sales_order',v_id);
 return v_id;
end $$;

-- Final 5,000-unit transaction and backorder rules.
create or replace function ikon_commit_sale(p_order jsonb,p_lines jsonb) returns text language plpgsql security definer set search_path=public as $$
declare
 v_id text:=coalesce(p_order->>'id','SO-'||substr(gen_random_uuid()::text,1,8));
 v_loc text:=p_order->>'location_id'; v_customer text:=nullif(p_order->>'customer_id','');
 v_sub numeric:=0; v_cogs numeric:=0; v_discount numeric:=coalesce((p_order->>'discount')::numeric,0);
 v_tax_rate numeric; v_tax numeric; v_total numeric; v_line jsonb; v_item items%rowtype;
 v_qty int; v_stock int; v_comp record;
begin
 if auth.uid() is null or not ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
 if not exists(select 1 from locations where id=v_loc) then raise exception 'Unknown sale location'; end if;
 if p_lines is null or jsonb_typeof(p_lines)<>'array' or jsonb_array_length(p_lines)=0 then raise exception 'Add at least one item'; end if;
 if exists(select 1 from jsonb_array_elements(p_lines) x where coalesce((x.value->>'qty')::int,0)<1 or (x.value->>'qty')::int>5000 or not exists(select 1 from items i where i.id=x.value->>'item_id' and i.price>0)) then raise exception 'Each line needs a sellable item and quantity from 1 to 5,000'; end if;
 if exists(select 1 from jsonb_array_elements(p_lines) x group by x.value->>'item_id' having sum((x.value->>'qty')::int)>5000) then raise exception 'A single item cannot exceed 5,000 units'; end if;
 for v_line in select value from jsonb_array_elements(p_lines) loop
  v_qty:=(v_line->>'qty')::int;
  select * into v_item from items where id=v_line->>'item_id';
  v_sub:=v_sub+v_item.price*v_qty; v_cogs:=v_cogs+v_item.cost*v_qty;
  insert into inventory(item_id,location_id,qty,avg_cost) values(v_item.id,v_loc,0,v_item.cost) on conflict(item_id,location_id) do nothing;
  select qty into v_stock from inventory where item_id=v_item.id and location_id=v_loc for update;
  update inventory set qty=qty-v_qty where item_id=v_item.id and location_id=v_loc;
  insert into inventory_events(item_id,location_id,qty_delta,reason,ref_type,ref_id,actor) values(v_item.id,v_loc,-v_qty,'POS sale','sales_order',v_id,auth.uid());
  if v_item.is_parent then
   for v_comp in select b.component_id,(b.qty_per*v_qty)::int as qty from bom b where b.parent_id=v_item.id loop
    insert into inventory(item_id,location_id,qty,avg_cost) select i.id,v_loc,0,i.cost from items i where i.id=v_comp.component_id on conflict(item_id,location_id) do nothing;
    select qty into v_stock from inventory where item_id=v_comp.component_id and location_id=v_loc for update;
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

-- Pickup requests may be backordered for class demonstrations; staff fulfillment updates inventory.
create or replace function ikon_place_pickup(p_item_id text,p_qty int,p_location_id text) returns text
language plpgsql security definer set search_path=public as $$
declare v_item items%rowtype;v_id text:='PU-'||substr(gen_random_uuid()::text,1,8);v_customer text;v_tax numeric;
begin
 if auth.uid() is null then raise exception 'Customer sign-in required'; end if;
 if p_qty<1 or p_qty>5000 then raise exception 'Quantity must be between 1 and 5,000'; end if;
 select * into v_item from items where id=p_item_id and price>0;
 if not found then raise exception 'Item is unavailable'; end if;
 if not exists(select 1 from locations where id=p_location_id) then raise exception 'Unknown pickup location'; end if;
 select id into v_customer from customers where lower(email)=lower(auth.jwt()->>'email') limit 1;
 if v_customer is null then v_customer:=auth.uid()::text;insert into customers(id,name,email) values(v_customer,coalesce(auth.jwt()->>'email','IKONic customer'),auth.jwt()->>'email') on conflict(id) do nothing;end if;
 select coalesce(value,.075) into v_tax from settings where key='tax_rate';
 insert into sales_orders(id,customer_id,location_id,status,channel,subtotal,tax,total,cogs) values(v_id,v_customer,p_location_id,'Order Placed','Pickup',v_item.price*p_qty,round(v_item.price*p_qty*coalesce(v_tax,.075),2),round(v_item.price*p_qty*(1+coalesce(v_tax,.075)),2),v_item.cost*p_qty);
 insert into sales_lines(order_id,item_id,qty,unit_price,unit_cost) values(v_id,v_item.id,p_qty,v_item.price,v_item.cost);
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Pickup order placed','sales_order',v_id);
 return v_id;
end $$;
revoke all on function ikon_place_pickup(text,int,text) from public;
grant execute on function ikon_place_pickup(text,int,text) to authenticated;

create or replace function ikon_create_sales_order(p_order jsonb,p_lines jsonb) returns text
language plpgsql security definer set search_path=public as $$
declare v_id text:=coalesce(p_order->>'id','SO-'||substr(gen_random_uuid()::text,1,8));v_loc text:=p_order->>'location_id';v_customer text:=nullif(p_order->>'customer_id','');v_line jsonb;v_sub numeric:=0;v_cogs numeric:=0;v_tax_rate numeric;v_tax numeric;
begin
 if auth.uid() is null or not ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
 if not exists(select 1 from locations where id=v_loc) then raise exception 'Unknown sales location'; end if;
 if p_lines is null or jsonb_typeof(p_lines)<>'array' or jsonb_array_length(p_lines)=0 then raise exception 'Add at least one item'; end if;
 if exists(select 1 from jsonb_array_elements(p_lines) x where coalesce((x.value->>'qty')::int,0)<1 or (x.value->>'qty')::int>5000 or not exists(select 1 from items i where i.id=x.value->>'item_id' and i.price>0)) then raise exception 'Each line needs a sellable item and quantity from 1 to 5,000'; end if;
 if exists(select 1 from jsonb_array_elements(p_lines) x group by x.value->>'item_id' having sum((x.value->>'qty')::int)>5000) then raise exception 'A single item cannot exceed 5,000 units'; end if;
 select coalesce(sum(i.price*(x.value->>'qty')::int),0),coalesce(sum(i.cost*(x.value->>'qty')::int),0) into v_sub,v_cogs from jsonb_array_elements(p_lines) x join items i on i.id=x.value->>'item_id' and i.price>0;
 if v_sub<=0 then raise exception 'Add at least one sellable item'; end if;
 select coalesce(value,.075) into v_tax_rate from settings where key='tax_rate';v_tax:=round(v_sub*coalesce(v_tax_rate,.075),2);
 insert into sales_orders(id,customer_id,location_id,status,channel,subtotal,tax,total,cogs,required_ship_date) values(v_id,v_customer,v_loc,'Order Placed','Pickup',v_sub,v_tax,v_sub+v_tax,v_cogs,nullif(p_order->>'required_ship_date','')::date);
 for v_line in select value from jsonb_array_elements(p_lines) loop
  insert into sales_lines(order_id,item_id,qty,unit_price,unit_cost) select v_id,i.id,(v_line->>'qty')::int,i.price,i.cost from items i where i.id=v_line->>'item_id';
 end loop;
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Sales order created','sales_order',v_id);
 return v_id;
end $$;

create or replace function ikon_fulfill_order(p_order_id text) returns text
language plpgsql security definer set search_path=public as $$
declare v_order sales_orders%rowtype; v_need record; v_onhand int; v_shortage int:=0;
begin
 if auth.uid() is null or not ikon_is_staff() then raise exception 'Staff sign-in required'; end if;
 select * into v_order from sales_orders where id=p_order_id for update;
 if not found then raise exception 'Order not found'; end if;
 if v_order.status<>'Order Placed' then raise exception 'Order is no longer awaiting fulfillment'; end if;
 if exists(select 1 from sales_lines where order_id=p_order_id and (qty<1 or qty>5000)) then raise exception 'An order line must be between 1 and 5,000 units'; end if;
 for v_need in select item_id,sum(qty)::int qty from (select l.item_id,l.qty from sales_lines l where l.order_id=p_order_id union all select b.component_id,(b.qty_per*l.qty)::int from sales_lines l join bom b on b.parent_id=l.item_id join items parent on parent.id=l.item_id and parent.is_parent where l.order_id=p_order_id) requirements group by item_id order by item_id loop
  insert into inventory(item_id,location_id,qty,avg_cost) select i.id,v_order.location_id,0,i.cost from items i where i.id=v_need.item_id on conflict(item_id,location_id) do nothing;
  perform 1 from inventory where item_id=v_need.item_id and location_id=v_order.location_id for update;
 end loop;
 for v_need in select item_id,sum(qty)::int qty from (select l.item_id,l.qty from sales_lines l where l.order_id=p_order_id union all select b.component_id,(b.qty_per*l.qty)::int from sales_lines l join bom b on b.parent_id=l.item_id join items parent on parent.id=l.item_id and parent.is_parent where l.order_id=p_order_id) requirements group by item_id order by item_id loop
  select qty into v_onhand from inventory where item_id=v_need.item_id and location_id=v_order.location_id;
  v_shortage:=v_shortage+greatest(v_need.qty-coalesce(v_onhand,0),0);
  update inventory set qty=qty-v_need.qty where item_id=v_need.item_id and location_id=v_order.location_id;
  insert into inventory_events(item_id,location_id,qty_delta,reason,ref_type,ref_id,actor) values(v_need.item_id,v_order.location_id,-v_need.qty,'Sales order fulfillment','sales_order',p_order_id,auth.uid());
 end loop;
 update sales_orders set status='Fulfilled',fulfillment_shortage=v_shortage,closed_at=now() where id=p_order_id;
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Order fulfilled','sales_order',p_order_id);
 return p_order_id;
end $$;


create or replace function ikon_place_pickup_cart(p_customer jsonb,p_lines jsonb,p_location_id text) returns text
language plpgsql security definer set search_path=public as $$
declare v_id text:='PU-'||substr(gen_random_uuid()::text,1,8);v_customer text;v_name text;v_email text;v_line jsonb;v_sub numeric:=0;v_cogs numeric:=0;v_tax_rate numeric;v_tax numeric;
begin
 if auth.uid() is null then raise exception 'Customer sign-in required'; end if;
 if not exists(select 1 from locations where id=p_location_id) then raise exception 'Unknown pickup location'; end if;
 v_name:=nullif(trim(p_customer->>'name'),'');v_email:=nullif(lower(trim(p_customer->>'email')),'');
 if v_name is null then raise exception 'Customer name is required'; end if;
 if p_lines is null or jsonb_typeof(p_lines)<>'array' or jsonb_array_length(p_lines)=0 then raise exception 'Add at least one item'; end if;
 if exists(select 1 from jsonb_array_elements(p_lines) x where coalesce((x.value->>'qty')::int,0)<1 or (x.value->>'qty')::int>5000 or not exists(select 1 from items i where i.id=x.value->>'item_id' and i.price>0)) then raise exception 'Each pickup item must be sellable and between 1 and 5,000 units'; end if;
 if exists(select 1 from jsonb_array_elements(p_lines) x group by x.value->>'item_id' having sum((x.value->>'qty')::int)>5000) then raise exception 'A single pickup item cannot exceed 5,000 units'; end if;
 if v_email is not null then select id into v_customer from customers where lower(email)=v_email limit 1; end if;
 v_customer:=coalesce(v_customer,auth.uid()::text);
 insert into customers(id,name,email) values(v_customer,v_name,v_email) on conflict(id) do update set name=excluded.name,email=coalesce(excluded.email,customers.email);
 select coalesce(sum(i.price*(x.value->>'qty')::int),0),coalesce(sum(i.cost*(x.value->>'qty')::int),0) into v_sub,v_cogs from jsonb_array_elements(p_lines) x join items i on i.id=x.value->>'item_id' and i.price>0;
 select coalesce(value,.075) into v_tax_rate from settings where key='tax_rate';v_tax:=round(v_sub*coalesce(v_tax_rate,.075),2);
 insert into sales_orders(id,customer_id,location_id,status,channel,subtotal,tax,total,cogs) values(v_id,v_customer,p_location_id,'Order Placed','Pickup',v_sub,v_tax,v_sub+v_tax,v_cogs);
 for v_line in select value from jsonb_array_elements(p_lines) loop
  insert into sales_lines(order_id,item_id,qty,unit_price,unit_cost) select v_id,i.id,(v_line->>'qty')::int,i.price,i.cost from items i where i.id=v_line->>'item_id' and i.price>0;
 end loop;
 insert into audit_log(actor,action,entity,entity_id) values(auth.uid(),'Pickup cart checked out','sales_order',v_id);
 return v_id;
end $$;
revoke all on function ikon_place_pickup_cart(jsonb,jsonb,text) from public;
grant execute on function ikon_place_pickup_cart(jsonb,jsonb,text) to authenticated;
