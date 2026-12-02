-- MRP requested ship dates and explicit stock-short fulfillment tracking.
-- Safe to run on an existing Supabase project.
alter table public.sales_orders add column if not exists required_ship_date date;
alter table public.sales_orders add column if not exists fulfillment_shortage int not null default 0;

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


-- Refresh PostgREST's schema cache so the new sales-order fields are visible immediately.
notify pgrst, 'reload schema';
