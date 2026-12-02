-- Read-only check for the two POs reported as missing inventory.
-- Compares ordered/received quantities with inventory events and stock by receipt location.
with receipt_events as (
  select ref_id as po_id,
         item_id,
         location_id,
         sum(qty_delta) filter (where qty_delta > 0) as received_qty_logged,
         max(created_at) as last_inventory_event
  from public.inventory_events
  where ref_type = 'purchase_order'
    and ref_id in ('PO-9770669', 'PO-9768969')
  group by ref_id, item_id, location_id
)
select po.id as purchase_order,
       po.status as po_status,
       po.location_id as ordered_location,
       pl.item_id,
       i.name as item_name,
       pl.qty_ordered,
       pl.qty_received as po_received_qty,
       greatest(pl.qty_ordered - pl.qty_received, 0) as po_remaining_qty,
       coalesce(re.received_qty_logged, 0) as inventory_event_received_qty,
       coalesce(re.location_id, po.location_id) as stock_location,
       inv.qty as on_hand_at_stock_location,
       re.last_inventory_event
from public.purchase_orders po
join public.purchase_lines pl on pl.po_id = po.id
left join public.items i on i.id = pl.item_id
left join receipt_events re on re.po_id = po.id and re.item_id = pl.item_id
left join public.inventory inv
  on inv.item_id = pl.item_id
 and inv.location_id = coalesce(re.location_id, po.location_id)
where po.id in ('PO-9770669', 'PO-9768969')
order by po.id, pl.item_id, re.location_id;
