-- DineFlow duplicate-submission protection
-- Safe additive migration: existing orders and reviews are preserved.
-- This prevents the same browser request from creating duplicate records.
-- It is not a substitute for CAPTCHA or IP-based rate limiting.

alter table public.orders
  add column if not exists customer_request_id uuid;
alter table public.reviews
  add column if not exists customer_request_id uuid;

create unique index if not exists idx_orders_customer_request_id
  on public.orders(customer_request_id)
  where customer_request_id is not null;
create unique index if not exists idx_reviews_customer_request_id
  on public.reviews(customer_request_id)
  where customer_request_id is not null;

create or replace function public.submit_customer_order(
  p_table_qr uuid,
  p_customer_name text,
  p_customer_note text,
  p_items jsonb,
  p_request_id uuid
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
  if p_request_id is null then
    raise exception 'Please refresh the ordering page and try again.';
  end if;

  insert into public.orders(customer_request_id, restaurant_id, table_id, table_number, customer_name, customer_note, total)
  values (p_request_id, (select restaurant_id from public.dining_tables where qr_code = p_table_qr and is_active = true),
          null, 0, null, null, 0)
  on conflict (customer_request_id) where customer_request_id is not null do nothing
  returning id into v_order_id;

  if v_order_id is not null then
    delete from public.orders where id = v_order_id;
  else
    select id into v_order_id from public.orders where customer_request_id = p_request_id;
    if v_order_id is not null then return v_order_id; end if;
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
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

  insert into public.orders(customer_request_id, restaurant_id, table_id, table_number, customer_name, customer_note, total)
  values (p_request_id, v_table.restaurant_id, v_table.id, v_table.table_number,
          nullif(trim(p_customer_name),''), nullif(trim(p_customer_note),''), v_total)
  on conflict (customer_request_id) where customer_request_id is not null do nothing
  returning id into v_order_id;

  if v_order_id is null then
    select id into v_order_id from public.orders where customer_request_id = p_request_id;
    return v_order_id;
  end if;

  insert into public.order_items(order_id, menu_item_id, item_name, unit_price, quantity, line_total, preparation_cost_snapshot)
  select v_order_id, m.id, m.name, m.price, x.quantity, m.price * x.quantity, m.preparation_cost
  from jsonb_to_recordset(p_items) as x(menu_item_id uuid, quantity integer)
  join public.menu_items m on m.id = x.menu_item_id;

  return v_order_id;
end;
$$;

create or replace function public.submit_customer_review(
  p_restaurant_slug text,
  p_rating integer,
  p_customer_name text,
  p_comment text,
  p_request_id uuid
) returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_restaurant_id uuid;
  v_review_id uuid;
begin
  if p_request_id is null then
    raise exception 'Please refresh the review page and try again.';
  end if;
  select id into v_restaurant_id from public.restaurants where slug = p_restaurant_slug limit 1;
  if v_restaurant_id is null then raise exception 'Restaurant not found.'; end if;
  if p_rating is null or p_rating < 1 or p_rating > 5 then
    raise exception 'Rating must be between 1 and 5.';
  end if;
  if char_length(coalesce(p_customer_name,'')) > 80 or char_length(coalesce(p_comment,'')) > 1000 then
    raise exception 'Review is too long.';
  end if;

  insert into public.reviews(customer_request_id, restaurant_id, rating, customer_name, comment, is_approved)
  values (p_request_id, v_restaurant_id, p_rating, nullif(trim(p_customer_name),''), nullif(trim(p_comment),''), false)
  on conflict (customer_request_id) where customer_request_id is not null do nothing
  returning id into v_review_id;

  if v_review_id is null then
    select id into v_review_id from public.reviews where customer_request_id = p_request_id;
  end if;
  return v_review_id;
end;
$$;

revoke all on function public.submit_customer_order(uuid,text,text,jsonb) from public;
revoke all on function public.submit_customer_order(uuid,text,text,jsonb,uuid) from public;
grant execute on function public.submit_customer_order(uuid,text,text,jsonb,uuid) to anon, authenticated;
revoke all on function public.submit_customer_review(text,integer,text,text) from public;
revoke all on function public.submit_customer_review(text,integer,text,text,uuid) from public;
grant execute on function public.submit_customer_review(text,integer,text,text,uuid) to anon, authenticated;
