-- Planet Poton: halaman admin (daftar ahli, siapa dalam talian, masa kegunaan, peranti)
-- Tampal semua ini dalam Supabase > SQL Editor > New query, kemudian tekan Run.
-- Selepas itu, tambah e-mel admin anda (lihat langkah 5 di bawah).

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

-- 4. Senarai untuk halaman admin: semua akaun, siapa dalam talian (2 minit terakhir),
--    masa kegunaan dan peranti. Hanya admin boleh panggil.
create or replace function public.admin_senarai_ahli()
returns table (
  user_id uuid, email text, nama_pengguna text, nama text, no_ahli bigint,
  akses_penuh boolean, didaftar timestamptz, akhir_dilihat timestamptz,
  dalam_talian boolean, saat_jumlah bigint, saat_hari_ini bigint,
  bil_peranti int, peranti jsonb)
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
         coalesce(d.bil, 0)::int, coalesce(d.senarai, '[]'::jsonb)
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

-- 5. Jadikan akaun anda admin: tukar e-mel di bawah kepada e-mel akaun Supabase anda
--    (akaun yang anda guna untuk log masuk), kemudian jalankan baris ini.
-- insert into public.admins (email) values (lower('e-mel-anda@contoh.com')) on conflict do nothing;
