-- Run as the Supabase project owner in SQL Editor to include the account that acted.
select *
from (
  select 'Sales order' as kind, o.id as record_id, o.created_at as occurred_at,
         o.status as details, a.actor as actor_id, u.email as actor_email
  from public.sales_orders o
  left join lateral (
    select actor from public.audit_log
    where entity='sales_order' and entity_id=o.id
    order by created_at desc limit 1
  ) a on true
  left join auth.users u on u.id=a.actor

  union all

  select 'Purchase order', p.id, coalesce(p.received_at,p.ordered_at), p.status,
         a.actor, u.email
  from public.purchase_orders p
  left join lateral (
    select actor from public.audit_log
    where entity='purchase_order' and entity_id=p.id
    order by created_at desc limit 1
  ) a on true
  left join auth.users u on u.id=a.actor

  union all

  select 'Production', p.id, coalesce(p.finished_at,p.started_at), p.status,
         a.actor, u.email
  from public.production_orders p
  left join lateral (
    select actor from public.audit_log
    where entity='production_order' and entity_id=p.id
    order by created_at desc limit 1
  ) a on true
  left join auth.users u on u.id=a.actor

  union all

  select 'Return', r.id, r.created_at, r.reason || ' · ' || r.disposition,
         a.actor, u.email
  from public.returns r
  left join lateral (
    select actor from public.audit_log
    where entity='return' and entity_id=r.id
    order by created_at desc limit 1
  ) a on true
  left join auth.users u on u.id=a.actor

  union all

  select 'Inventory event', e.id::text, e.created_at,
         e.reason || ' · qty ' || e.qty_delta,
         e.actor, u.email
  from public.inventory_events e
  left join auth.users u on u.id=e.actor
) as recent_activity
order by occurred_at desc nulls last
limit 100;
