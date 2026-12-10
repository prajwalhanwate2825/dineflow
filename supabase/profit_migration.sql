-- DineFlow profit tracking migration
-- Run once in Supabase SQL Editor. Existing orders and records are preserved.
alter table public.menu_items
  add column if not exists preparation_cost numeric(10,2) not null default 0;
alter table public.order_items
  add column if not exists preparation_cost_snapshot numeric(10,2) not null default 0;

create table if not exists public.expenses (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  title text not null,
  category text not null default 'Other',
  amount numeric(10,2) not null check (amount > 0),
  expense_date date not null default current_date,
  created_at timestamptz not null default now()
);
create index if not exists idx_expenses_restaurant_date
  on public.expenses(restaurant_id, expense_date desc);
alter table public.expenses enable row level security;
drop policy if exists "Owners manage restaurant expenses" on public.expenses;
create policy "Owners manage restaurant expenses" on public.expenses
for all to authenticated
using (exists (
  select 1 from public.restaurants r
  where r.id = restaurant_id and r.owner_id = auth.uid()
))
with check (exists (
  select 1 from public.restaurants r
  where r.id = restaurant_id and r.owner_id = auth.uid()
));
grant select, insert, update, delete on public.expenses to authenticated;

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
  if v_count <> jsonb_array_length(p_items) then raise exception 'Invalid item or quantity.'; end if;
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
  insert into public.order_items(order_id, menu_item_id, item_name, unit_price, quantity, line_total, preparation_cost_snapshot)
  select v_order_id, m.id, m.name, m.price, x.quantity, m.price * x.quantity, m.preparation_cost
  from jsonb_to_recordset(p_items) as x(menu_item_id uuid, quantity integer)
  join public.menu_items m on m.id = x.menu_item_id;
  return v_order_id;
end;
$$;
revoke all on function public.submit_customer_order(uuid,text,text,jsonb) from public;
grant execute on function public.submit_customer_order(uuid,text,text,jsonb) to anon, authenticated;
