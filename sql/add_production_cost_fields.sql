-- Safe to run before or after the updated site is deployed.
-- Adds cost fields needed for production order cost and scrap allocation.
alter table if exists public.production_orders
  add column if not exists material_cost numeric(12,2) not null default 0;

alter table if exists public.production_orders
  add column if not exists scrap_cost numeric(12,2) not null default 0;
