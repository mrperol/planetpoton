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
-- dan sistem ejen (daftar ejen, ahli di bawah ejen, sistem kredit ejen)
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
--    menjadi ejen perlu akaun ejen baharu yang berasingan daripada akaun ahli. Sistem kredit:
--    ejen membeli kredit daripada admin (bayaran di luar aplikasi, admin mengesahkannya). Satu kredit
--    untuk satu akaun ahli. Jika ejen ada kredit, ahli yang didaftarkan terus aktif. Jika tiada kredit,
--    pendaftaran dihantar dan menunggu pengesahan admin selepas bayaran dibuat. Komisen tidak digunakan lagi.
--    Hanya fungsi di bawah dan fungsi daftar-ahli (kunci rahsia) membaca atau menulis jadual ini.

-- 5a. Tetapan ejen (satu baris sahaja). harga_ahli kini ialah harga satu kredit; komisen_peratus tidak digunakan lagi.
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

-- Ejen baharu: fee pengurusan ditetapkan bagi setiap ejen semasa didaftarkan (kosong = tiada fee).
-- Jika ada fee dan belum diterima, akaun ejen tidak aktif sehingga admin tandakan fee sudah diterima.
create or replace function public.ejen_fee_awal() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.fee_jumlah := nullif(round(new.fee_jumlah, 2), 0);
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

-- Baki kredit ejen. Satu kredit digunakan bagi setiap ahli yang didaftarkan oleh ejen.
alter table public.ejen add column if not exists kredit int not null default 0 check (kredit >= 0);

-- Pembelian kredit: ejen membuat permintaan, membayar admin di luar aplikasi, dan admin mengesahkannya.
-- Admin juga boleh menambah atau menolak kredit terus (contohnya bayaran tunai).
create table if not exists public.kredit_ejen (
  id            bigint generated always as identity primary key,
  ejen_id       uuid references public.ejen (user_id) on delete set null,
  no_ejen       bigint not null,
  bil           int not null check (bil <> 0 and bil between -1000 and 1000),
  harga_seunit  numeric(10,2) not null default 0 check (harga_seunit >= 0),
  jumlah        numeric(12,2) generated always as (round(greatest(bil, 0) * harga_seunit, 2)) stored,
  status        text not null default 'menunggu' check (status in ('menunggu', 'disahkan', 'dibatalkan')),
  oleh_admin    boolean not null default false,
  created_at    timestamptz not null default now(),
  diproses_pada timestamptz
);
create index if not exists kredit_ejen_ejen_idx on public.kredit_ejen (ejen_id);
-- Slip bayaran yang dihantar oleh ejen bersama permintaan kredit (gambar atau PDF, sebagai data URL).
alter table public.kredit_ejen add column if not exists slip text
  check (slip is null or (char_length(slip) <= 3000000 and slip ~ '^data:(image/[a-z0-9.+-]+|application/pdf);base64,'));
alter table public.kredit_ejen enable row level security;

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
-- Sistem kredit: pendaftaran yang menggunakan kredit terus aktif; yang lain menunggu pengesahan admin.
alter table public.jualan_ejen add column if not exists guna_kredit boolean not null default false;

-- 5d. Ejen: profil, baki kredit dan bilangan ahli sendiri (hanya akaun ejen yang sedang log masuk).
drop function if exists public.ejen_saya();
create function public.ejen_saya()
returns table (
  no_ejen bigint, nama text, nama_pengguna text, aktif boolean, didaftar timestamptz,
  harga_kredit numeric, kredit int, kredit_menunggu int, bil_ahli int, bil_menunggu int,
  email text, fee_jumlah numeric, fee_diterima_pada timestamptz)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not exists (select 1 from public.ejen e where e.user_id = auth.uid()) then
    raise exception 'bukan ejen' using errcode = '42501';
  end if;
  return query
  select e.no_ejen, e.nama, e.nama_pengguna, e.aktif, e.created_at,
         t.harga_ahli, e.kredit,
         coalesce((select sum(k.bil) from public.kredit_ejen k
                   where k.ejen_id = e.user_id and k.status = 'menunggu'), 0)::int,
         coalesce(j.bil, 0)::int, coalesce(j.menunggu, 0)::int,
         (select u.email::text from auth.users u where u.id = e.user_id), e.fee_jumlah, e.fee_diterima_pada
  from public.ejen e
  cross join public.tetapan_ejen t
  left join lateral (
    select count(*) filter (where s.diluluskan_pada is not null) as bil,
           count(*) filter (where s.diluluskan_pada is null
                              and exists (select 1 from public.ahli a where a.user_id = s.ahli_id)) as menunggu
    from public.jualan_ejen s where s.ejen_id = e.user_id
  ) j on true
  where e.user_id = auth.uid();
end $$;
revoke all on function public.ejen_saya() from public, anon;
grant execute on function public.ejen_saya() to authenticated;

-- 5e. Ejen: senarai ahli yang didaftarkan oleh ejen itu sendiri.
drop function if exists public.ejen_senarai_ahli();
create function public.ejen_senarai_ahli()
returns table (
  jualan_id bigint, nama text, nama_pengguna text, no_ahli bigint, didaftar timestamptz,
  masih_ahli boolean, akhir_dilihat timestamptz, dalam_talian boolean,
  telefon text, email text, diluluskan_pada timestamptz, guna_kredit boolean)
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
         a.telefon, u.email::text, s.diluluskan_pada, s.guna_kredit
  from public.jualan_ejen s
  left join public.ahli a on a.user_id = s.ahli_id
  left join auth.users u on u.id = a.user_id
  left join lateral (select max(p.last_seen) as akhir from public.peranti p where p.user_id = s.ahli_id) d on true
  where s.ejen_id = auth.uid()
  order by s.created_at desc;
end $$;
revoke all on function public.ejen_senarai_ahli() from public, anon;
grant execute on function public.ejen_senarai_ahli() to authenticated;

-- 5e2. Ejen: minta kredit bersama slip bayaran, batalkan permintaan, dan lihat sejarah kredit.
drop function if exists public.ejen_minta_kredit(int);
drop function if exists public.ejen_minta_kredit(int, text);
create function public.ejen_minta_kredit(p_bil int, p_slip text) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_id bigint;
begin
  if not exists (select 1 from public.ejen e where e.user_id = auth.uid() and e.aktif) then
    raise exception 'akaun ejen tidak aktif' using errcode = '42501';
  end if;
  if p_bil is null or p_bil < 1 or p_bil > 1000 then
    raise exception 'bilangan kredit mesti antara 1 hingga 1000' using errcode = '22023';
  end if;
  if p_slip is null or char_length(p_slip) > 3000000
     or p_slip !~ '^data:(image/[a-z0-9.+-]+|application/pdf);base64,' then
    raise exception 'slip bayaran diperlukan' using errcode = '22023';
  end if;
  insert into public.kredit_ejen (ejen_id, no_ejen, bil, harga_seunit, slip)
  select e.user_id, e.no_ejen, p_bil, t.harga_ahli, p_slip
    from public.ejen e cross join public.tetapan_ejen t where e.user_id = auth.uid()
  returning id into v_id;
  return v_id;
end $$;
revoke all on function public.ejen_minta_kredit(int, text) from public, anon;
grant execute on function public.ejen_minta_kredit(int, text) to authenticated;

drop function if exists public.ejen_batal_kredit(bigint);
create function public.ejen_batal_kredit(p_id bigint) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  update public.kredit_ejen k set status = 'dibatalkan', diproses_pada = now()
   where k.id = p_id and k.ejen_id = auth.uid() and k.status = 'menunggu';
  if not found then
    raise exception 'permintaan tidak dijumpai atau sudah diproses' using errcode = 'P0002';
  end if;
  return true;
end $$;
revoke all on function public.ejen_batal_kredit(bigint) from public, anon;
grant execute on function public.ejen_batal_kredit(bigint) to authenticated;

drop function if exists public.ejen_senarai_kredit();
create function public.ejen_senarai_kredit()
returns table (id bigint, bil int, harga_seunit numeric, jumlah numeric, status text,
               oleh_admin boolean, dibuat timestamptz, diproses_pada timestamptz, ada_slip boolean)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not exists (select 1 from public.ejen e where e.user_id = auth.uid()) then
    raise exception 'bukan ejen' using errcode = '42501';
  end if;
  return query
  select k.id, k.bil, k.harga_seunit, k.jumlah, k.status, k.oleh_admin, k.created_at, k.diproses_pada,
         (k.slip is not null)
    from public.kredit_ejen k where k.ejen_id = auth.uid()
   order by (k.status = 'menunggu') desc, k.created_at desc
   limit 100;
end $$;
revoke all on function public.ejen_senarai_kredit() from public, anon;
grant execute on function public.ejen_senarai_kredit() to authenticated;

drop function if exists public.ejen_slip_kredit(bigint);
create function public.ejen_slip_kredit(p_id bigint) returns text
language sql stable security definer set search_path = public as $$
  select k.slip from public.kredit_ejen k where k.id = p_id and k.ejen_id = auth.uid();
$$;
revoke all on function public.ejen_slip_kredit(bigint) from public, anon;
grant execute on function public.ejen_slip_kredit(bigint) to authenticated;

-- 5e3. Guna dan pulangkan satu kredit. Dipanggil oleh fungsi daftar-ahli (kunci rahsia) sahaja.
drop function if exists public.ejen_guna_kredit(uuid);
create function public.ejen_guna_kredit(p_ejen uuid) returns int
language plpgsql security definer set search_path = public as $$
declare
  v_baki int;
begin
  update public.ejen e set kredit = e.kredit - 1
   where e.user_id = p_ejen and e.kredit > 0
  returning e.kredit into v_baki;
  return v_baki;  -- null jika tiada kredit
end $$;
revoke all on function public.ejen_guna_kredit(uuid) from public, anon, authenticated;
grant execute on function public.ejen_guna_kredit(uuid) to service_role;

drop function if exists public.ejen_pulang_kredit(uuid);
create function public.ejen_pulang_kredit(p_ejen uuid) returns int
language plpgsql security definer set search_path = public as $$
declare
  v_baki int;
begin
  update public.ejen e set kredit = e.kredit + 1 where e.user_id = p_ejen
  returning e.kredit into v_baki;
  return v_baki;
end $$;
revoke all on function public.ejen_pulang_kredit(uuid) from public, anon, authenticated;
grant execute on function public.ejen_pulang_kredit(uuid) to service_role;

-- 5f. Tetapan ejen (harga satu kredit): dibaca oleh admin dan ejen, ditukar oleh admin sahaja.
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

-- p_harga ialah harga satu kredit. Komisen tidak digunakan lagi: p_peratus pilihan (kosong = tidak diubah).
-- Fee pengurusan ditetapkan bagi setiap ejen semasa didaftarkan; p_fee diabaikan.
drop function if exists public.admin_tetapan_ejen(numeric, numeric);
drop function if exists public.admin_tetapan_ejen(numeric, numeric, numeric);
create function public.admin_tetapan_ejen(p_harga numeric, p_peratus numeric default null, p_fee numeric default null)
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
  if p_peratus is not null and (p_peratus < 0 or p_peratus > 100) then
    raise exception 'peratus mesti antara 0 hingga 100' using errcode = '22023';
  end if;
  -- Supabase menolak UPDATE tanpa WHERE, jadi baris tunggal ini dinyatakan dengan jelas.
  update public.tetapan_ejen t
     set harga_ahli = round(p_harga, 2), komisen_peratus = coalesce(round(p_peratus, 2), t.komisen_peratus),
         fee_ejen = null, updated_at = now()
   where t.id;
  return query select t.harga_ahli, t.komisen_peratus, t.fee_ejen from public.tetapan_ejen t;
end $$;
revoke all on function public.admin_tetapan_ejen(numeric, numeric, numeric) from public, anon;
grant execute on function public.admin_tetapan_ejen(numeric, numeric, numeric) to authenticated;

-- 5g. Admin: senarai ejen dengan baki kredit dan bilangan ahli.
drop function if exists public.admin_senarai_ejen();
create function public.admin_senarai_ejen()
returns table (
  user_id uuid, no_ejen bigint, nama text, nama_pengguna text, telefon text, aktif boolean,
  didaftar timestamptz, bil_ahli int, bil_menunggu int, kredit int, kredit_menunggu int,
  email text, fee_jumlah numeric, fee_diterima_pada timestamptz)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public.adakah_admin() then
    raise exception 'bukan admin' using errcode = '42501';
  end if;
  return query
  select e.user_id, e.no_ejen, e.nama, e.nama_pengguna, e.telefon, e.aktif, e.created_at,
         coalesce(j.bil, 0)::int, coalesce(j.menunggu, 0)::int, e.kredit,
         coalesce((select sum(k.bil) from public.kredit_ejen k
                   where k.ejen_id = e.user_id and k.status = 'menunggu'), 0)::int,
         u.email::text, e.fee_jumlah, e.fee_diterima_pada
  from public.ejen e
  left join auth.users u on u.id = e.user_id
  left join lateral (
    select count(*) filter (where s.diluluskan_pada is not null) as bil,
           count(*) filter (where s.diluluskan_pada is null
                              and exists (select 1 from public.ahli a where a.user_id = s.ahli_id)) as menunggu
    from public.jualan_ejen s where s.ejen_id = e.user_id
  ) j on true
  order by e.no_ejen;
end $$;
revoke all on function public.admin_senarai_ejen() from public, anon;
grant execute on function public.admin_senarai_ejen() to authenticated;

-- 5h. Kredit untuk admin: senarai permintaan, sahkan atau batalkan, dan tambah atau tolak kredit terus.
--     Fungsi bayar komisen tidak digunakan lagi.
drop function if exists public.admin_bayar_komisen(uuid);
drop function if exists public.admin_senarai_kredit();
create function public.admin_senarai_kredit()
returns table (id bigint, ejen_id uuid, no_ejen bigint, nama_ejen text, bil int, harga_seunit numeric,
               jumlah numeric, status text, oleh_admin boolean, dibuat timestamptz, diproses_pada timestamptz,
               ada_slip boolean)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public.adakah_admin() then
    raise exception 'bukan admin' using errcode = '42501';
  end if;
  return query
  select k.id, k.ejen_id, k.no_ejen, coalesce(e.nama, e.nama_pengguna), k.bil, k.harga_seunit,
         k.jumlah, k.status, k.oleh_admin, k.created_at, k.diproses_pada, (k.slip is not null)
    from public.kredit_ejen k left join public.ejen e on e.user_id = k.ejen_id
   order by (k.status = 'menunggu') desc, k.created_at desc
   limit 200;
end $$;
revoke all on function public.admin_senarai_kredit() from public, anon;
grant execute on function public.admin_senarai_kredit() to authenticated;

drop function if exists public.admin_slip_kredit(bigint);
create function public.admin_slip_kredit(p_id bigint) returns text
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.adakah_admin() then
    raise exception 'bukan admin' using errcode = '42501';
  end if;
  return (select k.slip from public.kredit_ejen k where k.id = p_id);
end $$;
revoke all on function public.admin_slip_kredit(bigint) from public, anon;
grant execute on function public.admin_slip_kredit(bigint) to authenticated;

drop function if exists public.admin_proses_kredit(bigint, boolean);
create function public.admin_proses_kredit(p_id bigint, p_sah boolean) returns int
language plpgsql security definer set search_path = public as $$
declare
  v_ejen uuid; v_bil int; v_baki int;
begin
  if not public.adakah_admin() then
    raise exception 'bukan admin' using errcode = '42501';
  end if;
  update public.kredit_ejen k
     set status = case when coalesce(p_sah, false) then 'disahkan' else 'dibatalkan' end, diproses_pada = now()
   where k.id = p_id and k.status = 'menunggu'
  returning k.ejen_id, k.bil into v_ejen, v_bil;
  if not found then
    raise exception 'permintaan tidak dijumpai atau sudah diproses' using errcode = 'P0002';
  end if;
  if coalesce(p_sah, false) then
    update public.ejen e set kredit = e.kredit + v_bil where e.user_id = v_ejen
    returning e.kredit into v_baki;
  end if;
  return v_baki;
end $$;
revoke all on function public.admin_proses_kredit(bigint, boolean) from public, anon;
grant execute on function public.admin_proses_kredit(bigint, boolean) to authenticated;

drop function if exists public.admin_tambah_kredit(uuid, int);
create function public.admin_tambah_kredit(p_ejen uuid, p_bil int) returns int
language plpgsql security definer set search_path = public as $$
declare
  v_baki int;
begin
  if not public.adakah_admin() then
    raise exception 'bukan admin' using errcode = '42501';
  end if;
  if p_bil is null or p_bil = 0 or p_bil < -1000 or p_bil > 1000 then
    raise exception 'bilangan kredit tidak sah' using errcode = '22023';
  end if;
  update public.ejen e set kredit = e.kredit + p_bil
   where e.user_id = p_ejen and e.kredit + p_bil >= 0
  returning e.kredit into v_baki;
  if not found then
    raise exception 'ejen tidak dijumpai atau kredit tidak mencukupi' using errcode = '22023';
  end if;
  insert into public.kredit_ejen (ejen_id, no_ejen, bil, harga_seunit, status, oleh_admin, diproses_pada)
  select e.user_id, e.no_ejen, p_bil, case when p_bil > 0 then t.harga_ahli else 0 end, 'disahkan', true, now()
    from public.ejen e cross join public.tetapan_ejen t where e.user_id = p_ejen;
  return v_baki;
end $$;
revoke all on function public.admin_tambah_kredit(uuid, int) from public, anon;
grant execute on function public.admin_tambah_kredit(uuid, int) to authenticated;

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
    if exists (select 1 from public.ejen e where e.user_id = p_ejen and e.fee_jumlah is null) then
      raise exception 'ejen ini tiada fee pengurusan' using errcode = '22023';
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

-- Akses penuh: admin, ejen aktif dan semua ahli berdaftar (termasuk akaun lama dengan nama pengguna)
-- boleh main semua permainan. Ahli yang didaftar oleh ejen hanya boleh log masuk selepas diluluskan admin.
update public.ahli set akses_penuh = true where not akses_penuh;
create or replace function public.akses_penuh_saya() returns boolean
language sql stable security definer set search_path = public as $$
  select public.adakah_admin()
      or exists (select 1 from public.ahli a where a.user_id = auth.uid())
      or exists (select 1 from public.ejen e where e.user_id = auth.uid() and e.aktif)
      or exists (select 1 from public.purchases pu
                 where lower(pu.email) = lower(auth.jwt() ->> 'email'));
$$;
revoke all on function public.akses_penuh_saya() from public, anon;
grant execute on function public.akses_penuh_saya() to authenticated;
