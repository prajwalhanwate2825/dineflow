-- DineFlow database foundation
-- Run this file once in Supabase SQL Editor for a NEW DineFlow project.
-- Uses Supabase Auth for restaurant owners. Never put a service_role key in the browser.

create extension if not exists pgcrypto;

create table if not exists public.restaurants (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users(id) on delete cascade,
  name text not null,
  slug text not null unique,
  phone text,
  currency text not null default 'INR',
  created_at timestamptz not null default now()
);

create table if not exists public.dining_tables (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  table_number integer not null check (table_number > 0),
  qr_code uuid not null unique default gen_random_uuid(),
  is_active boolean not null default true,
  unique (restaurant_id, table_number)
);

create table if not exists public.menu_items (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  name text not null,
  description text,
  category text,
  food_type text not null default 'Veg' check (food_type in ('Veg','Non-Veg','Egg')),
  price numeric(10,2) not null check (price >= 0),
  image_url text,
  is_available boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  table_id uuid references public.dining_tables(id) on delete set null,
  table_number integer not null,
  customer_name text,
  customer_note text,
  status text not null default 'Pending' check (status in ('Pending','Accepted','Preparing','Ready','Served','Cancelled','Paid')),
  total numeric(10,2) not null default 0 check (total >= 0),
  created_at timestamptz not null default now()
);

create table if not exists public.order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  menu_item_id uuid references public.menu_items(id) on delete set null,
  item_name text not null,
  unit_price numeric(10,2) not null check (unit_price >= 0),
  quantity integer not null check (quantity between 1 and 50),
  line_total numeric(10,2) not null check (line_total >= 0)
);

create table if not exists public.reviews (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  rating integer not null check (rating between 1 and 5),
  customer_name text,
  comment text check (char_length(coalesce(comment,'')) <= 1000),
  is_approved boolean not null default false,
  created_at timestamptz not null default now()
);

create index if not exists idx_tables_restaurant on public.dining_tables(restaurant_id);
create index if not exists idx_menu_restaurant on public.menu_items(restaurant_id);
create index if not exists idx_orders_restaurant_created on public.orders(restaurant_id, created_at desc);
create index if not exists idx_order_items_order on public.order_items(order_id);
create index if not exists idx_reviews_restaurant on public.reviews(restaurant_id, created_at desc);

alter table public.restaurants enable row level security;
alter table public.dining_tables enable row level security;
alter table public.menu_items enable row level security;
alter table public.orders enable row level security;
alter table public.order_items enable row level security;
alter table public.reviews enable row level security;

drop policy if exists "Owners manage their restaurants" on public.restaurants;
create policy "Owners manage their restaurants" on public.restaurants
for all to authenticated using (owner_id = auth.uid()) with check (owner_id = auth.uid());

-- Expose only public restaurant details; do not expose owner_id to customers.
drop policy if exists "Public can view active restaurants" on public.restaurants;
create or replace view public.restaurant_public_info as
select id, name, slug, currency from public.restaurants;
grant select on public.restaurant_public_info to anon, authenticated;

drop policy if exists "Owners manage their tables" on public.dining_tables;
create policy "Owners manage their tables" on public.dining_tables
for all to authenticated using (
  exists (select 1 from public.restaurants r where r.id = restaurant_id and r.owner_id = auth.uid())
) with check (
  exists (select 1 from public.restaurants r where r.id = restaurant_id and r.owner_id = auth.uid())
);

drop policy if exists "Owners manage menu" on public.menu_items;
create policy "Owners manage menu" on public.menu_items
for all to authenticated using (
  exists (select 1 from public.restaurants r where r.id = restaurant_id and r.owner_id = auth.uid())
) with check (
  exists (select 1 from public.restaurants r where r.id = restaurant_id and r.owner_id = auth.uid())
);

drop policy if exists "Customers can view available menu" on public.menu_items;
create policy "Customers can view available menu" on public.menu_items
for select to anon, authenticated using (
  is_available and exists (select 1 from public.restaurants r where r.id = restaurant_id)
);

drop policy if exists "Owners manage orders" on public.orders;
create policy "Owners manage orders" on public.orders
for all to authenticated using (
  exists (select 1 from public.restaurants r where r.id = restaurant_id and r.owner_id = auth.uid())
) with check (
  exists (select 1 from public.restaurants r where r.id = restaurant_id and r.owner_id = auth.uid())
);

drop policy if exists "Owners view order items" on public.order_items;
create policy "Owners view order items" on public.order_items
for select to authenticated using (
  exists (
    select 1 from public.orders o join public.restaurants r on r.id = o.restaurant_id
    where o.id = order_id and r.owner_id = auth.uid()
  )
);

drop policy if exists "Owners manage reviews" on public.reviews;
create policy "Owners manage reviews" on public.reviews
for all to authenticated using (
  exists (select 1 from public.restaurants r where r.id = restaurant_id and r.owner_id = auth.uid())
) with check (
  exists (select 1 from public.restaurants r where r.id = restaurant_id and r.owner_id = auth.uid())
);

drop policy if exists "Public can view approved reviews" on public.reviews;
create policy "Public can view approved reviews" on public.reviews
for select to anon, authenticated using (is_approved = true);

-- Customers submit orders through this function only. Prices are read from the database,
-- never trusted from the customer's browser. A table QR UUID identifies the table.
create or replace function public.submit_customer_order(
  p_table_qr uuid,
  p_customer_name text default null,
  p_customer_note text default null,
  p_items jsonb default '[]'::jsonb
) returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_table public.dining_tables%rowtype;
  v_order_id uuid;
  v_total numeric(10,2);
  v_count integer;
begin
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Please add at least one menu item.';
  end if;
  if char_length(coalesce(p_customer_name,'')) > 80 or char_length(coalesce(p_customer_note,'')) > 500 then
    raise exception 'Customer details are too long.';
  end if;

  select * into v_table from public.dining_tables
  where qr_code = p_table_qr and is_active = true;
  if not found then raise exception 'This table QR is invalid or inactive.'; end if;

  select count(*) into v_count
  from jsonb_to_recordset(p_items) as x(menu_item_id uuid, quantity integer)
  where x.quantity between 1 and 50;
  if v_count <> jsonb_array_length(p_items) then
    raise exception 'Invalid item or quantity.';
  end if;

  if exists (
    select 1 from jsonb_to_recordset(p_items) as x(menu_item_id uuid, quantity integer)
    left join public.menu_items m on m.id = x.menu_item_id
    where m.id is null or m.restaurant_id <> v_table.restaurant_id
       or m.is_available = false or x.quantity < 1 or x.quantity > 50
  ) then raise exception 'One or more menu items are unavailable.'; end if;

  select sum(m.price * x.quantity) into v_total
  from jsonb_to_recordset(p_items) as x(menu_item_id uuid, quantity integer)
  join public.menu_items m on m.id = x.menu_item_id;

  insert into public.orders(restaurant_id, table_id, table_number, customer_name, customer_note, total)
  values (v_table.restaurant_id, v_table.id, v_table.table_number,
          nullif(trim(p_customer_name),''), nullif(trim(p_customer_note),''), v_total)
  returning id into v_order_id;

  insert into public.order_items(order_id, menu_item_id, item_name, unit_price, quantity, line_total)
  select v_order_id, m.id, m.name, m.price, x.quantity, m.price * x.quantity
  from jsonb_to_recordset(p_items) as x(menu_item_id uuid, quantity integer)
  join public.menu_items m on m.id = x.menu_item_id;

  return v_order_id;
end;
$$;

-- Public review submission is isolated from owner-only review management.
create or replace function public.submit_customer_review(
  p_restaurant_slug text,
  p_rating integer,
  p_customer_name text default null,
  p_comment text default null
) returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare v_restaurant_id uuid; v_review_id uuid;
begin
  if p_rating < 1 or p_rating > 5 then raise exception 'Rating must be between 1 and 5.'; end if;
  if char_length(coalesce(p_customer_name,'')) > 80 or char_length(coalesce(p_comment,'')) > 1000 then
    raise exception 'Review is too long.';
  end if;
  select id into v_restaurant_id from public.restaurants where slug = p_restaurant_slug limit 1;
  if v_restaurant_id is null then raise exception 'Restaurant not found.'; end if;
  insert into public.reviews(restaurant_id, rating, customer_name, comment, is_approved)
  values (v_restaurant_id, p_rating, nullif(trim(p_customer_name),''), nullif(trim(p_comment),''), false)
  returning id into v_review_id;
  return v_review_id;
end;
$$;

revoke all on function public.submit_customer_order(uuid,text,text,jsonb) from public;
grant execute on function public.submit_customer_order(uuid,text,text,jsonb) to anon, authenticated;
revoke all on function public.submit_customer_review(text,integer,text,text) from public;
grant execute on function public.submit_customer_review(text,integer,text,text) to anon, authenticated;

revoke all on public.restaurants from anon;
grant select on public.menu_items, public.reviews to anon, authenticated;
grant select, insert, update, delete on public.restaurants, public.dining_tables, public.menu_items, public.orders, public.order_items, public.reviews to authenticated;
