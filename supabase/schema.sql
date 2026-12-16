-- Poton's Number Quest: database setup
-- Paste all of this into Supabase > SQL Editor > New query, then press Run.

-- 1. Purchases: one row per paid BCL order. Only the webhook function writes here.
create table if not exists public.purchases (
  order_number text primary key,
  email        text not null,
  amount       numeric,
  created_at   timestamptz not null default now()
);
create index if not exists purchases_email_idx on public.purchases (lower(email));
alter table public.purchases enable row level security;

-- A signed-in parent can see only purchases made with their own email.
drop policy if exists "read own purchase" on public.purchases;
create policy "read own purchase" on public.purchases
  for select to authenticated
  using (lower(email) = lower(auth.jwt() ->> 'email'));

-- 2. Children: up to 5 per parent account, first name or nickname only.
create table if not exists public.kids (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users on delete cascade,
  name       text not null check (char_length(name) between 1 and 20),
  color      int  not null default 0 check (color between 0 and 5),
  stars      int[] not null default '{0,0,0,0,0,0}',
  created_at timestamptz not null default now()
);
create index if not exists kids_user_idx on public.kids (user_id);
alter table public.kids enable row level security;

drop policy if exists "read own kids" on public.kids;
create policy "read own kids" on public.kids
  for select to authenticated using (user_id = auth.uid());

drop policy if exists "add kid (max 5)" on public.kids;
create policy "add kid (max 5)" on public.kids
  for insert to authenticated
  with check (user_id = auth.uid()
              and (select count(*) from public.kids k where k.user_id = auth.uid()) < 5);

drop policy if exists "update own kid" on public.kids;
create policy "update own kid" on public.kids
  for update to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "delete own kid" on public.kids;
create policy "delete own kid" on public.kids
  for delete to authenticated using (user_id = auth.uid());

-- 3. Let signed-in parents use these tables through the API
--    (needed on projects where new tables are not exposed automatically).
grant usage on schema public to authenticated;
grant select on public.purchases to authenticated;
grant select, insert, update, delete on public.kids to authenticated;

-- 4. Progress details and Poton's outfit (added with 9 stages).
alter table public.kids add column if not exists stats jsonb not null default '{}'::jsonb;
alter table public.kids add column if not exists outfit int not null default 0;
alter table public.kids alter column stars set default '{0,0,0,0,0,0,0,0,0}';

-- 5. Child limit: 3 per parent by default. The admin can raise it (up to 5) per parent email
--    in Table Editor > kid_limits (email = parent's account email, max_kids = 4 or 5).
create table if not exists public.kid_limits (
  email      text primary key,
  max_kids   int  not null default 3 check (max_kids between 1 and 5),
  updated_at timestamptz not null default now()
);
alter table public.kid_limits enable row level security;

drop policy if exists "read own kid limit" on public.kid_limits;
create policy "read own kid limit" on public.kid_limits
  for select to authenticated
  using (lower(email) = lower(auth.jwt() ->> 'email'));
grant select on public.kid_limits to authenticated;

drop policy if exists "add kid (max 5)" on public.kids;
drop policy if exists "add kid (limit)" on public.kids;
create policy "add kid (limit)" on public.kids
  for insert to authenticated
  with check (
    user_id = auth.uid()
    and (select count(*) from public.kids k where k.user_id = auth.uid())
        < least(5, coalesce((select l.max_kids from public.kid_limits l
                             where lower(l.email) = lower(auth.jwt() ->> 'email')), 3))
  );
