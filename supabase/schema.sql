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


-- 6. Admin page: member accounts (ahli), devices and online time (peranti), child limits, admin list.
--    After running, add your own email to public.admins (see the last lines).
-- Planet Poton: halaman admin (daftar ahli, siapa dalam talian, masa kegunaan, peranti, had anak)
-- Tampal semua ini dalam Supabase > SQL Editor > New query, kemudian tekan Run.
-- Selepas itu, tambah e-mel admin anda (lihat langkah 6 di bawah). Fail ini selamat dijalankan semula.

-- 1. Senarai admin. Hanya e-mel dalam jadual ini boleh guna halaman admin.
--    Tiada polisi baca/tulis: jadual ini hanya dibaca oleh fungsi di bawah.
create table if not exists public.admins (
  email      text primary key,
  created_at timestamptz not null default now()
);
alter table public.admins enable row level security;

create or replace function public.adakah_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins a
                 where lower(a.email) = lower(auth.jwt() ->> 'email'));
$$;
revoke all on function public.adakah_admin() from public, anon;
grant execute on function public.adakah_admin() to authenticated;

-- 2. Ahli yang didaftarkan oleh admin (nama pengguna, nama pada kad, nombor ahli).
--    Hanya fungsi daftar-ahli (kunci service role) menulis di sini.
create table if not exists public.ahli (
  user_id       uuid primary key references auth.users on delete cascade,
  no_ahli       bigint generated always as identity unique,
  nama_pengguna text not null unique check (nama_pengguna ~ '^[a-z0-9_]{3,20}$'),
  nama          text not null check (char_length(nama) between 1 and 40),
  akses_penuh   boolean not null default true,
  didaftar_oleh text,
  created_at    timestamptz not null default now()
);
alter table public.ahli enable row level security;

-- 3. Peranti dan masa kegunaan. Permainan menghantar "ping" setiap minit semasa dibuka.
create table if not exists public.peranti (
  user_id    uuid not null references auth.users on delete cascade,
  device_id  text not null,
  label      text,
  first_seen timestamptz not null default now(),
  last_seen  timestamptz not null default now(),
  saat       bigint not null default 0,          -- jumlah saat digunakan
  hari       date,                               -- tarikh (waktu Malaysia) bagi saat_hari
  saat_hari  bigint not null default 0,          -- saat digunakan pada tarikh itu
  primary key (user_id, device_id)
);
alter table public.peranti enable row level security;

create or replace function public.ping_peranti(p_device text, p_label text) returns void
language plpgsql security definer set search_path = public as $$
declare
  today date := (now() at time zone 'Asia/Kuala_Lumpur')::date;
begin
  if auth.uid() is null or coalesce(p_device, '') = '' then return; end if;
  insert into public.peranti as p (user_id, device_id, label, hari)
  values (auth.uid(), left(p_device, 64), left(p_label, 60), today)
  on conflict (user_id, device_id) do update set
    saat = p.saat + case when now() - p.last_seen < interval '3 minutes'
                    then least(90, greatest(0, extract(epoch from now() - p.last_seen)))::bigint else 0 end,
    saat_hari = case when p.hari = today then p.saat_hari else 0 end
              + case when p.hari = today and now() - p.last_seen < interval '3 minutes'
                     then least(90, greatest(0, extract(epoch from now() - p.last_seen)))::bigint else 0 end,
    hari = today,
    last_seen = now(),
    label = coalesce(excluded.label, p.label);
end $$;
revoke all on function public.ping_peranti(text, text) from public, anon;
grant execute on function public.ping_peranti(text, text) to authenticated;

-- 4. Had anak: 3 secara lalai, admin boleh naikkan sehingga 5 (sama seperti had-anak.sql;
--    selamat dijalankan semula walaupun had-anak.sql sudah dijalankan).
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

-- Admin tetapkan had anak bagi satu akaun (3 = lalai, 4 atau 5). Anak sedia ada tidak dipadam.
create or replace function public.admin_tetap_had_anak(p_user uuid, p_had int) returns int
language plpgsql security definer set search_path = public as $$
declare
  v_email text;
begin
  if not public.adakah_admin() then
    raise exception 'bukan admin' using errcode = '42501';
  end if;
  if p_had is null or p_had not between 3 and 5 then
    raise exception 'had mesti 3, 4 atau 5' using errcode = '22023';
  end if;
  select lower(u.email) into v_email from auth.users u where u.id = p_user;
  if v_email is null then
    raise exception 'akaun tidak dijumpai' using errcode = 'P0002';
  end if;
  delete from public.kid_limits where lower(email) = v_email and email <> v_email;
  if p_had = 3 then
    delete from public.kid_limits where email = v_email;
  else
    insert into public.kid_limits (email, max_kids, updated_at) values (v_email, p_had, now())
    on conflict (email) do update set max_kids = excluded.max_kids, updated_at = now();
  end if;
  return p_had;
end $$;
revoke all on function public.admin_tetap_had_anak(uuid, int) from public, anon;
grant execute on function public.admin_tetap_had_anak(uuid, int) to authenticated;

-- 5. Senarai untuk halaman admin: semua akaun, siapa dalam talian (2 minit terakhir),
--    masa kegunaan, peranti dan had anak. Hanya admin boleh panggil.
drop function if exists public.admin_senarai_ahli();
create function public.admin_senarai_ahli()
returns table (
  user_id uuid, email text, nama_pengguna text, nama text, no_ahli bigint,
  akses_penuh boolean, didaftar timestamptz, akhir_dilihat timestamptz,
  dalam_talian boolean, saat_jumlah bigint, saat_hari_ini bigint,
  bil_peranti int, peranti jsonb,
  had_anak int, bil_anak int, adalah_admin boolean)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare
  today date := (now() at time zone 'Asia/Kuala_Lumpur')::date;
begin
  if not public.adakah_admin() then
    raise exception 'bukan admin' using errcode = '42501';
  end if;
  return query
  select u.id, u.email::text, a.nama_pengguna, a.nama, a.no_ahli,
         coalesce(a.akses_penuh,
                  exists (select 1 from public.purchases pu where lower(pu.email) = lower(u.email))),
         u.created_at, d.akhir,
         coalesce(d.akhir > now() - interval '2 minutes', false),
         coalesce(d.jumlah, 0)::bigint, coalesce(d.hariini, 0)::bigint,
         coalesce(d.bil, 0)::int, coalesce(d.senarai, '[]'::jsonb),
         coalesce((select max(l.max_kids) from public.kid_limits l where lower(l.email) = lower(u.email)), 3)::int,
         (select count(*) from public.kids k where k.user_id = u.id)::int,
         exists (select 1 from public.admins ad where lower(ad.email) = lower(u.email))
  from auth.users u
  left join public.ahli a on a.user_id = u.id
  left join lateral (
    select max(p.last_seen) as akhir, sum(p.saat) as jumlah,
           sum(case when p.hari = today then p.saat_hari else 0 end) as hariini,
           count(*) as bil,
           jsonb_agg(jsonb_build_object('label', p.label, 'akhir', p.last_seen, 'saat', p.saat)
                     order by p.last_seen desc) as senarai
    from public.peranti p where p.user_id = u.id
  ) d on true
  order by d.akhir desc nulls last, u.created_at desc;
end $$;
revoke all on function public.admin_senarai_ahli() from public, anon;
grant execute on function public.admin_senarai_ahli() to authenticated;

-- 6. Jadikan akaun anda admin: tukar e-mel di bawah kepada e-mel akaun Supabase anda
--    (akaun yang anda guna untuk log masuk), kemudian jalankan baris ini.
-- insert into public.admins (email) values (lower('e-mel-anda@contoh.com')) on conflict do nothing;
