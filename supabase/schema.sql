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
-- dan sistem ejen (daftar ejen, ahli di bawah ejen, komisen jualan)
-- Tampal semua ini dalam Supabase > SQL Editor > New query, kemudian tekan Run.
-- Selepas itu, tambah e-mel admin anda (lihat langkah 7 di bawah). Fail ini selamat dijalankan semula.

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

-- 2. Ahli yang didaftarkan oleh admin atau ejen (nama pada kad, nombor ahli, nama pengguna bagi akaun lama).
--    Hanya fungsi daftar-ahli (kunci service role) menulis di sini.
create table if not exists public.ahli (
  user_id       uuid primary key references auth.users on delete cascade,
  no_ahli       bigint generated always as identity unique,
  nama_pengguna text unique check (nama_pengguna ~ '^[a-z0-9_]{3,20}$'),
  nama          text not null check (char_length(nama) between 1 and 40),
  akses_penuh   boolean not null default true,
  didaftar_oleh text,
  created_at    timestamptz not null default now()
);
alter table public.ahli enable row level security;
-- Nombor telefon ahli (pilihan), diisi semasa pendaftaran.
alter table public.ahli add column if not exists telefon text check (telefon is null or char_length(telefon) <= 20);
-- Log masuk dengan e-mel: ahli baharu didaftar dengan e-mel sendiri (boleh tetapkan semula kata laluan
-- melalui e-mel). Nama pengguna hanya untuk akaun lama, yang masih boleh log masuk seperti biasa.
alter table public.ahli alter column nama_pengguna drop not null;
-- Kelulusan admin: ahli yang didaftarkan oleh ejen menunggu kelulusan (diluluskan_pada kosong) dan
-- belum boleh log masuk. Ahli sedia ada dan ahli yang didaftar oleh admin dikira sudah diluluskan.
alter table public.ahli add column if not exists diluluskan_pada timestamptz default now();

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

-- 5. Ejen: admin mendaftar ejen baharu (nombor EP-0001, EP-0002, ...). Orang yang mahu
--    menjadi ejen perlu akaun ejen baharu yang berasingan daripada akaun ahli. Ejen mendaftar ahli dan menerima komisen daripada setiap
--    jualan. Komisen satu peringkat sahaja: hanya daripada ahli yang didaftarkan sendiri oleh
--    ejen, tidak sekali-kali daripada merekrut ejen lain. Hanya fungsi di bawah dan fungsi daftar-ahli
--    (kunci rahsia) membaca atau menulis jadual ini. Ejen hanya nampak ahli dan komisen sendiri.

-- 5a. Tetapan jualan (satu baris sahaja): harga keahlian dan kadar komisen ejen.
--     Kadar baharu hanya digunakan untuk jualan selepas ia ditukar.
create table if not exists public.tetapan_ejen (
  id              boolean primary key default true check (id),
  harga_ahli      numeric(10,2) not null default 39 check (harga_ahli >= 0),
  komisen_peratus numeric(5,2)  not null default 50 check (komisen_peratus between 0 and 100),
  updated_at      timestamptz not null default now()
);
alter table public.tetapan_ejen enable row level security;
insert into public.tetapan_ejen (id) values (true) on conflict (id) do nothing;
-- Fee pengurusan yang dibayar sekali oleh orang yang mahu menjadi ejen (kosong = tiada fee).
-- Bayaran diterima di luar aplikasi; admin hanya merekodkan bahawa fee sudah diterima.
alter table public.tetapan_ejen add column if not exists fee_ejen numeric(10,2) check (fee_ejen is null or fee_ejen >= 0);

-- 5b. Ejen. Ejen baharu log masuk dengan e-mel sendiri. Ejen lama log masuk dengan nama pengguna
--     (nama_pengguna@ahli.graffitimalaysia.com).
create table if not exists public.ejen (
  user_id       uuid primary key references auth.users on delete cascade,
  no_ejen       bigint generated always as identity unique,
  nama_pengguna text unique check (nama_pengguna ~ '^[a-z0-9_]{3,20}$'),
  nama          text not null check (char_length(nama) between 1 and 40),
  telefon       text check (telefon is null or char_length(telefon) <= 20),
  aktif         boolean not null default true,
  didaftar_oleh text,
  created_at    timestamptz not null default now()
);
alter table public.ejen enable row level security;
alter table public.ejen alter column nama_pengguna drop not null;
-- Fee pengurusan ejen: jumlah yang perlu dibayar (dikunci semasa menjadi ejen) dan tarikh diterima.
alter table public.ejen add column if not exists fee_jumlah numeric(10,2) check (fee_jumlah is null or fee_jumlah >= 0);
alter table public.ejen add column if not exists fee_diterima_pada timestamptz;

-- Ejen baharu: kunci fee mengikut tetapan semasa. Jika ada fee dan belum diterima,
-- akaun ejen tidak aktif sehingga admin tandakan fee sudah diterima.
create or replace function public.ejen_fee_awal() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.fee_jumlah is null then
    select nullif(t.fee_ejen, 0) into new.fee_jumlah from public.tetapan_ejen t;
  end if;
  if new.fee_jumlah is null then
    new.fee_diterima_pada := null;
  elsif new.fee_diterima_pada is null then
    new.aktif := false;
  end if;
  return new;
end $$;
drop trigger if exists ejen_fee_awal on public.ejen;
create trigger ejen_fee_awal before insert on public.ejen
  for each row execute function public.ejen_fee_awal();

-- Ahli yang didaftarkan oleh ejen.
alter table public.ahli add column if not exists ejen_id uuid references public.ejen (user_id) on delete set null;
create index if not exists ahli_ejen_idx on public.ahli (ejen_id);

-- 5c. Jualan ejen: satu baris bagi setiap ahli yang didaftarkan oleh ejen.
--     Rekod ini kekal walaupun akaun ahli atau ejen dibuang kemudian.
create table if not exists public.jualan_ejen (
  id            bigint generated always as identity primary key,
  ejen_id       uuid references public.ejen (user_id) on delete set null,
  no_ejen       bigint not null,
  ahli_id       uuid,
  nama_ahli     text,
  nama_pengguna text,
  no_ahli       bigint,
  jumlah        numeric(10,2) not null check (jumlah >= 0),
  peratus       numeric(5,2)  not null check (peratus between 0 and 100),
  komisen       numeric(10,2) generated always as (round(jumlah * peratus / 100, 2)) stored,
  dibayar_pada  timestamptz,
  created_at    timestamptz not null default now()
);
create index if not exists jualan_ejen_ejen_idx on public.jualan_ejen (ejen_id);
create index if not exists jualan_ejen_ahli_idx on public.jualan_ejen (ahli_id);
alter table public.jualan_ejen enable row level security;
-- Jualan dikira (dan komisen boleh dibayar) hanya selepas admin meluluskan ahli itu.
-- Jualan sedia ada dikira sudah diluluskan. Jika ahli ditolak (keahlian dibuang), jualan tidak dikira.
alter table public.jualan_ejen add column if not exists diluluskan_pada timestamptz default now();

-- 5d. Ejen: profil dan jumlah komisen sendiri (hanya akaun ejen yang sedang log masuk).
drop function if exists public.ejen_saya();
create function public.ejen_saya()
returns table (
  no_ejen bigint, nama text, nama_pengguna text, aktif boolean, didaftar timestamptz,
  harga_ahli numeric, komisen_peratus numeric,
  bil_ahli int, jumlah_jualan numeric, komisen_jumlah numeric,
  komisen_dibayar numeric, komisen_belum numeric,
  email text, fee_jumlah numeric, fee_diterima_pada timestamptz, bil_menunggu int)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not exists (select 1 from public.ejen e where e.user_id = auth.uid()) then
    raise exception 'bukan ejen' using errcode = '42501';
  end if;
  return query
  select e.no_ejen, e.nama, e.nama_pengguna, e.aktif, e.created_at,
         t.harga_ahli, t.komisen_peratus,
         coalesce(j.bil, 0)::int, coalesce(j.jualan, 0), coalesce(j.komisen, 0),
         coalesce(j.dibayar, 0), coalesce(j.komisen, 0) - coalesce(j.dibayar, 0),
         (select u.email::text from auth.users u where u.id = e.user_id), e.fee_jumlah, e.fee_diterima_pada,
         coalesce(j.menunggu, 0)::int
  from public.ejen e
  cross join public.tetapan_ejen t
  left join lateral (
    select count(*) filter (where s.diluluskan_pada is not null) as bil,
           sum(s.jumlah) filter (where s.diluluskan_pada is not null) as jualan,
           sum(s.komisen) filter (where s.diluluskan_pada is not null) as komisen,
           sum(s.komisen) filter (where s.diluluskan_pada is not null and s.dibayar_pada is not null) as dibayar,
           count(*) filter (where s.diluluskan_pada is null
                              and exists (select 1 from public.ahli a where a.user_id = s.ahli_id)) as menunggu
    from public.jualan_ejen s where s.ejen_id = e.user_id
  ) j on true
  where e.user_id = auth.uid();
end $$;
revoke all on function public.ejen_saya() from public, anon;
grant execute on function public.ejen_saya() to authenticated;

-- 5e. Ejen: senarai ahli yang didaftarkan oleh ejen itu sendiri, dengan jualan dan komisen.
drop function if exists public.ejen_senarai_ahli();
create function public.ejen_senarai_ahli()
returns table (
  jualan_id bigint, nama text, nama_pengguna text, no_ahli bigint, didaftar timestamptz,
  masih_ahli boolean, akhir_dilihat timestamptz, dalam_talian boolean,
  jumlah numeric, peratus numeric, komisen numeric, dibayar_pada timestamptz, telefon text,
  email text, diluluskan_pada timestamptz)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not exists (select 1 from public.ejen e where e.user_id = auth.uid()) then
    raise exception 'bukan ejen' using errcode = '42501';
  end if;
  return query
  select s.id, coalesce(a.nama, s.nama_ahli), coalesce(a.nama_pengguna, s.nama_pengguna),
         s.no_ahli, s.created_at, (a.user_id is not null), d.akhir,
         coalesce(d.akhir > now() - interval '2 minutes', false),
         s.jumlah, s.peratus, s.komisen, s.dibayar_pada, a.telefon,
         u.email::text, s.diluluskan_pada
  from public.jualan_ejen s
  left join public.ahli a on a.user_id = s.ahli_id
  left join auth.users u on u.id = a.user_id
  left join lateral (select max(p.last_seen) as akhir from public.peranti p where p.user_id = s.ahli_id) d on true
  where s.ejen_id = auth.uid()
  order by s.created_at desc;
end $$;
revoke all on function public.ejen_senarai_ahli() from public, anon;
grant execute on function public.ejen_senarai_ahli() to authenticated;

-- 5f. Tetapan jualan: dibaca oleh admin dan ejen, ditukar oleh admin sahaja.
drop function if exists public.tetapan_ejen_baca();
create function public.tetapan_ejen_baca()
returns table (harga_ahli numeric, komisen_peratus numeric, fee_ejen numeric)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not (public.adakah_admin() or exists (select 1 from public.ejen e where e.user_id = auth.uid())) then
    raise exception 'tiada kebenaran' using errcode = '42501';
  end if;
  return query select t.harga_ahli, t.komisen_peratus, t.fee_ejen from public.tetapan_ejen t;
end $$;
revoke all on function public.tetapan_ejen_baca() from public, anon;
grant execute on function public.tetapan_ejen_baca() to authenticated;

drop function if exists public.admin_tetapan_ejen(numeric, numeric);
drop function if exists public.admin_tetapan_ejen(numeric, numeric, numeric);
create function public.admin_tetapan_ejen(p_harga numeric, p_peratus numeric, p_fee numeric)
returns table (harga_ahli numeric, komisen_peratus numeric, fee_ejen numeric)
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public.adakah_admin() then
    raise exception 'bukan admin' using errcode = '42501';
  end if;
  if p_harga is null or p_harga < 0 or p_harga > 100000 then
    raise exception 'harga tidak sah' using errcode = '22023';
  end if;
  if p_peratus is null or p_peratus < 0 or p_peratus > 100 then
    raise exception 'peratus mesti antara 0 hingga 100' using errcode = '22023';
  end if;
  if p_fee is not null and (p_fee < 0 or p_fee > 100000) then
    raise exception 'fee tidak sah' using errcode = '22023';
  end if;
  update public.tetapan_ejen t
     set harga_ahli = round(p_harga, 2), komisen_peratus = round(p_peratus, 2),
         fee_ejen = nullif(round(p_fee, 2), 0), updated_at = now();
  return query select t.harga_ahli, t.komisen_peratus, t.fee_ejen from public.tetapan_ejen t;
end $$;
revoke all on function public.admin_tetapan_ejen(numeric, numeric, numeric) from public, anon;
grant execute on function public.admin_tetapan_ejen(numeric, numeric, numeric) to authenticated;

-- 5g. Admin: senarai ejen dengan jumlah jualan dan komisen.
drop function if exists public.admin_senarai_ejen();
create function public.admin_senarai_ejen()
returns table (
  user_id uuid, no_ejen bigint, nama text, nama_pengguna text, telefon text, aktif boolean,
  didaftar timestamptz, bil_ahli int, jumlah_jualan numeric, komisen_jumlah numeric,
  komisen_dibayar numeric, komisen_belum numeric,
  email text, fee_jumlah numeric, fee_diterima_pada timestamptz, bil_menunggu int)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public.adakah_admin() then
    raise exception 'bukan admin' using errcode = '42501';
  end if;
  return query
  select e.user_id, e.no_ejen, e.nama, e.nama_pengguna, e.telefon, e.aktif, e.created_at,
         coalesce(j.bil, 0)::int, coalesce(j.jualan, 0), coalesce(j.komisen, 0),
         coalesce(j.dibayar, 0), coalesce(j.komisen, 0) - coalesce(j.dibayar, 0),
         u.email::text, e.fee_jumlah, e.fee_diterima_pada, coalesce(j.menunggu, 0)::int
  from public.ejen e
  left join auth.users u on u.id = e.user_id
  left join lateral (
    select count(*) filter (where s.diluluskan_pada is not null) as bil,
           sum(s.jumlah) filter (where s.diluluskan_pada is not null) as jualan,
           sum(s.komisen) filter (where s.diluluskan_pada is not null) as komisen,
           sum(s.komisen) filter (where s.diluluskan_pada is not null and s.dibayar_pada is not null) as dibayar,
           count(*) filter (where s.diluluskan_pada is null
                              and exists (select 1 from public.ahli a where a.user_id = s.ahli_id)) as menunggu
    from public.jualan_ejen s where s.ejen_id = e.user_id
  ) j on true
  order by e.no_ejen;
end $$;
revoke all on function public.admin_senarai_ejen() from public, anon;
grant execute on function public.admin_senarai_ejen() to authenticated;

-- 5h. Admin: tandakan semua komisen yang belum dibayar bagi seorang ejen sebagai sudah dibayar
--     (hanya jualan yang sudah diluluskan).
--     Pulangkan jumlah yang baru ditandakan.
create or replace function public.admin_bayar_komisen(p_ejen uuid) returns numeric
language plpgsql security definer set search_path = public as $$
declare
  v_jumlah numeric;
begin
  if not public.adakah_admin() then
    raise exception 'bukan admin' using errcode = '42501';
  end if;
  with d as (
    update public.jualan_ejen s set dibayar_pada = now()
     where s.ejen_id = p_ejen and s.dibayar_pada is null and s.diluluskan_pada is not null
    returning s.komisen
  ) select coalesce(sum(komisen), 0) into v_jumlah from d;
  return v_jumlah;
end $$;
revoke all on function public.admin_bayar_komisen(uuid) from public, anon;
grant execute on function public.admin_bayar_komisen(uuid) to authenticated;

-- 5i. Admin: aktifkan atau nyahaktifkan ejen. Ejen tidak aktif masih boleh melihat
--     ahli dan komisennya, tetapi tidak boleh mendaftar ahli baharu.
create or replace function public.admin_tetap_ejen_aktif(p_ejen uuid, p_aktif boolean) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if not public.adakah_admin() then
    raise exception 'bukan admin' using errcode = '42501';
  end if;
  update public.ejen set aktif = coalesce(p_aktif, true) where user_id = p_ejen;
  if not found then
    raise exception 'ejen tidak dijumpai' using errcode = 'P0002';
  end if;
  return coalesce(p_aktif, true);
end $$;
revoke all on function public.admin_tetap_ejen_aktif(uuid, boolean) from public, anon;
grant execute on function public.admin_tetap_ejen_aktif(uuid, boolean) to authenticated;

-- 5j. Fungsi naik taraf ahli kepada ejen tidak digunakan lagi (dibuang jika pernah dipasang).
drop function if exists public.admin_naik_taraf_ejen(uuid, text, text, boolean);

-- 5k. Admin: tandakan fee pengurusan ejen sudah diterima (akaun ejen diaktifkan),
--     atau batalkan tanda itu jika tersilap.
drop function if exists public.admin_tetap_fee_ejen(uuid, boolean);
create function public.admin_tetap_fee_ejen(p_ejen uuid, p_diterima boolean)
returns table (fee_jumlah numeric, fee_diterima_pada timestamptz, aktif boolean)
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public.adakah_admin() then
    raise exception 'bukan admin' using errcode = '42501';
  end if;
  if not exists (select 1 from public.ejen e where e.user_id = p_ejen) then
    raise exception 'ejen tidak dijumpai' using errcode = 'P0002';
  end if;
  if coalesce(p_diterima, true) then
    update public.ejen e
       set fee_jumlah = coalesce(e.fee_jumlah, (select nullif(t.fee_ejen, 0) from public.tetapan_ejen t))
     where e.user_id = p_ejen;
    if exists (select 1 from public.ejen e where e.user_id = p_ejen and e.fee_jumlah is null) then
      raise exception 'tetapkan fee pengurusan ejen dahulu' using errcode = '22023';
    end if;
    update public.ejen e set fee_diterima_pada = coalesce(e.fee_diterima_pada, now()), aktif = true
     where e.user_id = p_ejen;
  else
    update public.ejen e set fee_diterima_pada = null where e.user_id = p_ejen;
  end if;
  return query select e.fee_jumlah, e.fee_diterima_pada, e.aktif from public.ejen e where e.user_id = p_ejen;
end $$;
revoke all on function public.admin_tetap_fee_ejen(uuid, boolean) from public, anon;
grant execute on function public.admin_tetap_fee_ejen(uuid, boolean) to authenticated;

-- 6. Senarai untuk halaman admin: semua akaun, siapa dalam talian (2 minit terakhir),
--    masa kegunaan, peranti dan had anak. Hanya admin boleh panggil.
drop function if exists public.admin_senarai_ahli();
create function public.admin_senarai_ahli()
returns table (
  user_id uuid, email text, nama_pengguna text, nama text, no_ahli bigint,
  akses_penuh boolean, didaftar timestamptz, akhir_dilihat timestamptz,
  dalam_talian boolean, saat_jumlah bigint, saat_hari_ini bigint,
  bil_peranti int, peranti jsonb,
  had_anak int, bil_anak int, adalah_admin boolean,
  no_ejen bigint, no_ejen_pendaftar bigint, telefon text, menunggu_kelulusan boolean)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare
  today date := (now() at time zone 'Asia/Kuala_Lumpur')::date;
begin
  if not public.adakah_admin() then
    raise exception 'bukan admin' using errcode = '42501';
  end if;
  return query
  select u.id, u.email::text, coalesce(a.nama_pengguna, ej.nama_pengguna), coalesce(a.nama, ej.nama), a.no_ahli,
         coalesce(a.akses_penuh,
                  exists (select 1 from public.purchases pu where lower(pu.email) = lower(u.email))),
         u.created_at, d.akhir,
         coalesce(d.akhir > now() - interval '2 minutes', false),
         coalesce(d.jumlah, 0)::bigint, coalesce(d.hariini, 0)::bigint,
         coalesce(d.bil, 0)::int, coalesce(d.senarai, '[]'::jsonb),
         coalesce((select max(l.max_kids) from public.kid_limits l where lower(l.email) = lower(u.email)), 3)::int,
         (select count(*) from public.kids k where k.user_id = u.id)::int,
         exists (select 1 from public.admins ad where lower(ad.email) = lower(u.email)),
         ej.no_ejen, pe.no_ejen, coalesce(a.telefon, ej.telefon),
         (a.user_id is not null and a.diluluskan_pada is null)
  from auth.users u
  left join public.ahli a on a.user_id = u.id
  left join public.ejen ej on ej.user_id = u.id
  left join public.ejen pe on pe.user_id = a.ejen_id
  left join lateral (
    select max(p.last_seen) as akhir, sum(p.saat) as jumlah,
           sum(case when p.hari = today then p.saat_hari else 0 end) as hariini,
           count(*) as bil,
           jsonb_agg(jsonb_build_object('label', p.label, 'akhir', p.last_seen, 'saat', p.saat)
                     order by p.last_seen desc) as senarai
    from public.peranti p where p.user_id = u.id
  ) d on true
  order by (a.user_id is not null and a.diluluskan_pada is null) desc, d.akhir desc nulls last, u.created_at desc;
end $$;
revoke all on function public.admin_senarai_ahli() from public, anon;
grant execute on function public.admin_senarai_ahli() to authenticated;

-- 7. Jadikan akaun anda admin: tukar e-mel di bawah kepada e-mel akaun Supabase anda
--    (akaun yang anda guna untuk log masuk), kemudian jalankan baris ini.
-- insert into public.admins (email) values (lower('e-mel-anda@contoh.com')) on conflict do nothing;

-- 8. Kebenaran untuk fungsi daftar-ahli (kunci rahsia) baca dan tulis jadual.
--    Perlu bagi projek yang tidak dedahkan jadual baharu secara automatik.
grant usage on schema public to service_role;
grant all on all tables in schema public to service_role;
grant all on all sequences in schema public to service_role;
grant execute on all functions in schema public to service_role;
