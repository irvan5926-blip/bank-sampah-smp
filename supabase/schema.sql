-- =====================================================================
-- Bank Sampah Digital Sekolah — skema database Supabase (versi 6)
-- Cara pakai: Supabase Dashboard > SQL Editor > New query >
-- tempel seluruh isi file ini > Run. Cukup dijalankan sekali.
--
-- Peran akun:
--   admin   : guru pendamping. Semua fitur, termasuk tarik saldo,
--             ubah harga, dan kelola pengguna.
--   petugas : siswa petugas. Catat setoran, lihat saldo dan rekap.
--   siswa   : hanya melihat saldo dan riwayatnya sendiri.
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------- Tabel ----------------------------------------------------

create table if not exists public.siswa (
  id          uuid primary key default gen_random_uuid(),
  nama        text not null check (length(trim(nama)) > 0),
  kelas       text not null check (length(trim(kelas)) > 0),
  nis         text unique,
  aktif       boolean not null default true,
  dibuat_pada timestamptz not null default now()
);

-- Satu baris untuk setiap akun login. Akun dibuat lewat menu
-- Pengguna di aplikasi (fungsi kelola-pengguna), bukan dari sini.
create table if not exists public.pengguna (
  id          uuid primary key references auth.users(id) on delete cascade,
  nama        text not null check (length(trim(nama)) > 0),
  peran       text not null check (peran in ('admin', 'petugas', 'siswa')),
  siswa_id    uuid unique references public.siswa(id),
  dibuat_pada timestamptz not null default now(),
  constraint siswa_wajib_terhubung check ((peran = 'siswa') = (siswa_id is not null))
);

create table if not exists public.jenis_sampah (
  id           smallserial primary key,
  nama         text not null unique,
  harga_per_kg integer not null default 0 check (harga_per_kg >= 0),
  aktif        boolean not null default true
);

insert into public.jenis_sampah (nama, harga_per_kg) values
  ('Plastik', 0), ('Kertas', 0), ('Kardus', 0), ('Logam', 0)
on conflict (nama) do nothing;

-- Setiap setoran menyimpan harga saat itu, jadi saldo lama tidak
-- berubah kalau harga diubah di kemudian hari.
create table if not exists public.setoran (
  id           bigserial primary key,
  siswa_id     uuid not null references public.siswa(id),
  jenis_id     smallint not null references public.jenis_sampah(id),
  berat_kg     numeric(8,2) not null check (berat_kg > 0 and berat_kg <= 500),
  harga_per_kg integer not null default 0,
  nilai        integer not null default 0,
  petugas_id   uuid references public.pengguna(id) on delete set null,
  dibuat_pada  timestamptz not null default now()
);

create table if not exists public.penarikan (
  id          bigserial primary key,
  siswa_id    uuid not null references public.siswa(id),
  jumlah      integer not null check (jumlah > 0),
  keterangan  text,
  petugas_id  uuid references public.pengguna(id) on delete set null,
  dibuat_pada timestamptz not null default now()
);

-- Nama akun yang mencatat (disimpan saat transaksi dibuat, tetap ada
-- walau akunnya kelak diganti nama atau dihapus).
alter table public.setoran   add column if not exists petugas_nama text;
alter table public.penarikan add column if not exists petugas_nama text;
-- Kelas siswa saat transaksi, supaya laporan lama tidak berubah setelah naik kelas.
alter table public.setoran   add column if not exists kelas text;
alter table public.penarikan add column if not exists kelas text;

create index if not exists setoran_siswa_idx   on public.setoran (siswa_id);
create index if not exists setoran_waktu_idx   on public.setoran (dibuat_pada);
create index if not exists penarikan_siswa_idx on public.penarikan (siswa_id);
create index if not exists penarikan_waktu_idx on public.penarikan (dibuat_pada);

-- ---------- Fungsi bantu ---------------------------------------------

create or replace function public.peran_saya() returns text
language sql stable security definer set search_path = public as $$
  select peran from public.pengguna where id = auth.uid();
$$;

create or replace function public.siswa_saya() returns uuid
language sql stable security definer set search_path = public as $$
  select siswa_id from public.pengguna where id = auth.uid();
$$;

create or replace function public.is_petugas() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.peran_saya() in ('admin', 'petugas'), false);
$$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.peran_saya() = 'admin', false);
$$;

-- Harga dan nilai setoran dihitung oleh database, bukan oleh aplikasi,
-- supaya tidak bisa dimanipulasi dari ponsel.
create or replace function public.isi_nilai_setoran() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_aktif boolean; v_jenis text;
begin
  -- Saat memulihkan cadangan, nilai asli dipertahankan apa adanya.
  if current_setting('bank.pulihkan', true) = 'ya' then return new; end if;
  select harga_per_kg, aktif, nama into new.harga_per_kg, v_aktif, v_jenis
  from public.jenis_sampah where id = new.jenis_id;
  if v_aktif is false then
    raise exception 'Jenis sampah ini sudah tidak dipakai. Muat ulang halaman Setor.';
  end if;
  if coalesce(new.harga_per_kg, 0) = 0 then
    raise exception 'Harga % belum diisi. Minta admin mengisinya di menu Kelola.', v_jenis;
  end if;
  new.nilai := round(new.berat_kg * new.harga_per_kg);
  new.petugas_id := auth.uid();
  new.petugas_nama := (select nama from public.pengguna where id = auth.uid());
  new.kelas := (select kelas from public.siswa where id = new.siswa_id);
  new.dibuat_pada := now();   -- waktu dicatat server, tidak bisa dimundurkan dari HP
  return new;
end $$;


drop trigger if exists trg_isi_nilai_setoran on public.setoran;
create trigger trg_isi_nilai_setoran
  before insert on public.setoran
  for each row execute function public.isi_nilai_setoran();

-- Penarikan ditolak kalau melebihi saldo. Setelah tersimpan,
-- saldo otomatis berkurang karena saldo = total setoran - total penarikan.
create or replace function public.cek_saldo_penarikan() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_saldo integer;
begin
  -- Saat memulihkan cadangan, nilai asli dipertahankan apa adanya.
  if current_setting('bank.pulihkan', true) = 'ya' then return new; end if;
  perform pg_advisory_xact_lock(hashtext(new.siswa_id::text));
  select coalesce((select sum(nilai)  from public.setoran   where siswa_id = new.siswa_id), 0)
       - coalesce((select sum(jumlah) from public.penarikan where siswa_id = new.siswa_id), 0)
    into v_saldo;
  if new.jumlah > v_saldo then
    raise exception 'Saldo tidak cukup. Saldo saat ini Rp %', v_saldo;
  end if;
  new.petugas_id := auth.uid();
  new.petugas_nama := (select nama from public.pengguna where id = auth.uid());
  new.kelas := (select kelas from public.siswa where id = new.siswa_id);
  new.dibuat_pada := now();
  return new;
end $$;

drop trigger if exists trg_cek_saldo_penarikan on public.penarikan;
create trigger trg_cek_saldo_penarikan
  before insert on public.penarikan
  for each row execute function public.cek_saldo_penarikan();

-- Fungsi trigger hanya dijalankan oleh trigger, tidak lewat API.
revoke execute on function public.isi_nilai_setoran()   from public, anon, authenticated;
revoke execute on function public.cek_saldo_penarikan() from public, anon, authenticated;

-- Setoran yang dibatalkan admin tidak boleh membuat saldo siswa minus
-- (misalnya karena nilainya sudah ditarik).
create or replace function public.cek_batal_setoran() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_saldo integer;
begin
  perform pg_advisory_xact_lock(hashtext(old.siswa_id::text));
  select coalesce((select sum(nilai)  from public.setoran   where siswa_id = old.siswa_id), 0)
       - coalesce((select sum(jumlah) from public.penarikan where siswa_id = old.siswa_id), 0)
    into v_saldo;
  if v_saldo - old.nilai < 0 then
    raise exception 'Setoran tidak bisa dibatalkan: saldo siswa tinggal Rp %, sebagian sudah ditarik. Batalkan atau sesuaikan penarikannya dulu.', v_saldo;
  end if;
  return old;
end $$;

drop trigger if exists trg_cek_batal_setoran on public.setoran;
create trigger trg_cek_batal_setoran
  before delete on public.setoran
  for each row execute function public.cek_batal_setoran();

revoke execute on function public.cek_batal_setoran() from public, anon, authenticated;


-- ---------- View saldo ------------------------------------------------
-- security_invoker: siswa hanya mendapat baris miliknya sendiri.

create or replace view public.saldo_siswa with (security_invoker = true) as
select
  s.id as siswa_id, s.nama, s.kelas, s.nis, s.aktif,
  coalesce(st.total_kg, 0)    as total_kg,
  coalesce(st.total_nilai, 0) as total_nilai,
  coalesce(p.total_tarik, 0)  as total_tarik,
  coalesce(st.total_nilai, 0) - coalesce(p.total_tarik, 0) as saldo,
  st.terakhir_setor
from public.siswa s
left join (
  select siswa_id, sum(berat_kg) as total_kg, sum(nilai) as total_nilai,
         max(dibuat_pada) as terakhir_setor
  from public.setoran group by siswa_id
) st on st.siswa_id = s.id
left join (
  select siswa_id, sum(jumlah) as total_tarik
  from public.penarikan group by siswa_id
) p on p.siswa_id = s.id;

grant select on public.saldo_siswa to authenticated;

-- ---------- Keamanan (Row Level Security) ----------------------------

alter table public.pengguna     enable row level security;
alter table public.siswa        enable row level security;
alter table public.jenis_sampah enable row level security;
alter table public.setoran      enable row level security;
alter table public.penarikan    enable row level security;

-- (select fungsi()) dihitung sekali per permintaan, bukan sekali per baris.
-- pengguna: tiap orang melihat akunnya sendiri, admin melihat semua.
-- Tambah/ubah/hapus akun hanya lewat fungsi kelola-pengguna.
drop policy if exists "pengguna: baca" on public.pengguna;
create policy "pengguna: baca" on public.pengguna for select
  using (id = (select auth.uid()) or (select public.is_admin()));

drop policy if exists "siswa: baca"       on public.siswa;
drop policy if exists "siswa: admin ubah" on public.siswa;
create policy "siswa: baca" on public.siswa for select
  using ((select public.is_petugas()) or id = (select public.siswa_saya()));
create policy "siswa: admin ubah" on public.siswa for update
  using ((select public.is_admin())) with check ((select public.is_admin()));

drop policy if exists "jenis: baca"       on public.jenis_sampah;
drop policy if exists "jenis: admin ubah" on public.jenis_sampah;
drop policy if exists "jenis: admin tambah" on public.jenis_sampah;
create policy "jenis: baca" on public.jenis_sampah for select
  using ((select public.peran_saya()) is not null);
-- Jenis sampah tidak dihapus (riwayat setoran memakainya), cukup dinonaktifkan.
create policy "jenis: admin tambah" on public.jenis_sampah for insert
  with check ((select public.is_admin()));
create policy "jenis: admin ubah" on public.jenis_sampah for update
  using ((select public.is_admin())) with check ((select public.is_admin()));

drop policy if exists "setoran: baca"        on public.setoran;
drop policy if exists "setoran: tambah"      on public.setoran;
drop policy if exists "setoran: admin hapus" on public.setoran;
create policy "setoran: baca" on public.setoran for select
  using ((select public.is_petugas()) or siswa_id = (select public.siswa_saya()));
create policy "setoran: tambah" on public.setoran for insert
  with check ((select public.is_petugas()));
create policy "setoran: admin hapus" on public.setoran for delete
  using ((select public.is_admin()));

-- Tarik saldo hanya oleh admin.
drop policy if exists "penarikan: baca"         on public.penarikan;
drop policy if exists "penarikan: admin tambah" on public.penarikan;
drop policy if exists "penarikan: admin hapus"  on public.penarikan;
create policy "penarikan: baca" on public.penarikan for select
  using ((select public.is_petugas()) or siswa_id = (select public.siswa_saya()));
create policy "penarikan: admin tambah" on public.penarikan for insert
  with check ((select public.is_admin()));
create policy "penarikan: admin hapus" on public.penarikan for delete
  using ((select public.is_admin()));

-- ---------- Katalog produk daur ulang --------------------------------
-- Katalog dan nomor pemesanannya bisa dibaca tanpa login. Diubah hanya oleh admin.
create table if not exists public.produk (
  id          bigint generated always as identity primary key,
  nama        text not null check (length(trim(nama)) between 1 and 60),
  harga       integer not null default 0 check (harga >= 0),
  keterangan  text not null default '' check (length(keterangan) <= 500),
  foto        text,                      -- nama berkas di bucket "produk"
  dibuat_pada timestamptz not null default now()
);
alter table public.produk enable row level security;
revoke all on public.produk from anon;
grant select on public.produk to anon;
grant select, insert, update, delete on public.produk to authenticated;
drop policy if exists "produk: baca umum"    on public.produk;
drop policy if exists "produk: admin tambah" on public.produk;
drop policy if exists "produk: admin ubah"   on public.produk;
drop policy if exists "produk: admin hapus"  on public.produk;
create policy "produk: baca umum" on public.produk for select using (true);
create policy "produk: admin tambah" on public.produk for insert to authenticated
  with check ((select public.is_admin()));
create policy "produk: admin ubah" on public.produk for update to authenticated
  using ((select public.is_admin())) with check ((select public.is_admin()));
create policy "produk: admin hapus" on public.produk for delete to authenticated
  using ((select public.is_admin()));

-- Nomor WhatsApp penerima pesanan: tepat satu baris, dibaca umum, diubah admin.
create table if not exists public.kontak_katalog (
  id boolean primary key default true check (id),
  wa text not null default '' check (wa ~ '^(62[0-9]{8,13})?$')
);
insert into public.kontak_katalog default values on conflict (id) do nothing;
alter table public.kontak_katalog enable row level security;
revoke all on public.kontak_katalog from anon, authenticated;
grant select on public.kontak_katalog to anon, authenticated;
grant update on public.kontak_katalog to authenticated;
drop policy if exists "kontak: baca umum"  on public.kontak_katalog;
drop policy if exists "kontak: admin ubah" on public.kontak_katalog;
create policy "kontak: baca umum" on public.kontak_katalog for select using (true);
create policy "kontak: admin ubah" on public.kontak_katalog for update to authenticated
  using ((select public.is_admin())) with check ((select public.is_admin()));

-- Foto produk: alamat fotonya terbuka untuk umum; unggah dan hapus hanya admin.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('produk', 'produk', true, 1048576, array['image/jpeg'])
on conflict (id) do update set public = excluded.public, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
drop policy if exists "foto produk: admin lihat"  on storage.objects;
drop policy if exists "foto produk: admin unggah" on storage.objects;
drop policy if exists "foto produk: admin hapus"  on storage.objects;
create policy "foto produk: admin lihat" on storage.objects for select to authenticated
  using (bucket_id = 'produk' and (select public.is_admin()));
create policy "foto produk: admin unggah" on storage.objects for insert to authenticated
  with check (bucket_id = 'produk' and (select public.is_admin()));
create policy "foto produk: admin hapus" on storage.objects for delete to authenticated
  using (bucket_id = 'produk' and (select public.is_admin()));

-- ---------- Naik kelas & papan peringkat ----------------------------

-- Papan peringkat (semua akun yang login, termasuk siswa). Hanya nama,
-- kelas, dan berat sampah; tanpa NIS dan tanpa saldo.
create or replace function public.peringkat(p_dari timestamptz, p_sampai timestamptz, p_batas integer default 10)
returns json language sql stable security definer set search_path = public as $$
  with data as (
    select s.id, s.nama, s.kelas, coalesce(t.kelas, s.kelas) as kelas_setor, t.berat_kg
      from public.setoran t join public.siswa s on s.id = t.siswa_id
     where t.dibuat_pada >= p_dari and t.dibuat_pada < p_sampai and s.aktif
  ), per_siswa as (
    select id, nama, kelas, sum(berat_kg) as kg from data group by id, nama, kelas
  ), urut as (
    select *, rank() over (order by kg desc) as peringkat from per_siswa
  ), per_kelas as (
    select kelas_setor as kelas, sum(berat_kg) as kg, count(distinct id) as siswa from data group by kelas_setor
  )
  select case when public.peran_saya() is null then null else json_build_object(
    'siswa', coalesce((select json_agg(json_build_object('peringkat', x.peringkat, 'nama', x.nama, 'kelas', x.kelas, 'kg', x.kg, 'saya', x.id is not distinct from public.siswa_saya()) order by x.peringkat, x.nama)
                         from (select * from urut order by peringkat, nama limit least(greatest(coalesce(p_batas, 10), 1), 50)) x), '[]'::json),
    'kelas', coalesce((select json_agg(json_build_object('kelas', k.kelas, 'kg', k.kg, 'siswa', k.siswa) order by k.kg desc)
                         from (select * from per_kelas order by kg desc limit 10) k), '[]'::json),
    'saya', (select json_build_object('peringkat', u.peringkat, 'kg', u.kg) from urut u where u.id = public.siswa_saya()),
    'peserta', (select count(*) from urut)
  ) end;
$$;
revoke execute on function public.peringkat(timestamptz, timestamptz, integer) from public, anon;
grant  execute on function public.peringkat(timestamptz, timestamptz, integer) to authenticated;

-- ---------- Cadangan data ------------------------------------------
-- Salinan seluruh data (otomatis tiap minggu, sebelum naik kelas, atau
-- dibuat admin), plus salinan data setiap siswa yang dihapus supaya bisa
-- dipulihkan. Hanya admin yang bisa membaca; isinya ditulis lewat fungsi.
create table if not exists public.cadangan (
  id              bigint generated always as identity primary key,
  dibuat_pada     timestamptz not null default now(),
  jenis           text not null check (jenis in ('mingguan', 'manual', 'naik-kelas', 'hapus-siswa')),
  keterangan      text,
  ringkas         jsonb not null default '{}'::jsonb,
  isi             jsonb not null,
  dipulihkan_pada timestamptz
);
create index if not exists cadangan_jenis_idx on public.cadangan (jenis, id desc);
alter table public.cadangan enable row level security;
drop policy if exists "cadangan: admin baca" on public.cadangan;
create policy "cadangan: admin baca" on public.cadangan for select using ((select public.is_admin()));
revoke all on public.cadangan from anon;
revoke insert, update, delete on public.cadangan from authenticated;

-- Membuat satu cadangan lengkap. Hanya dipanggil fungsi lain / jadwal.
create or replace function public.buat_cadangan(p_jenis text, p_ket text default null) returns bigint
language plpgsql security definer set search_path = public as $$
declare v_id bigint; v_isi jsonb; v_simpan integer;
begin
  v_isi := jsonb_build_object(
    'versi', 6, 'dibuat_pada', now(),
    'jenis_sampah', coalesce((select jsonb_agg(to_jsonb(j) order by j.id) from public.jenis_sampah j), '[]'::jsonb),
    'siswa', coalesce((select jsonb_agg(to_jsonb(s) order by s.nama) from public.siswa s), '[]'::jsonb),
    'pengguna', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'nama', p.nama, 'peran', p.peran, 'siswa_id', p.siswa_id) order by p.nama) from public.pengguna p), '[]'::jsonb),
    'setoran', coalesce((select jsonb_agg(to_jsonb(t) order by t.dibuat_pada, t.id) from public.setoran t), '[]'::jsonb),
    'penarikan', coalesce((select jsonb_agg(to_jsonb(t) order by t.dibuat_pada, t.id) from public.penarikan t), '[]'::jsonb));
  insert into public.cadangan (jenis, keterangan, isi, ringkas)
  values (p_jenis, p_ket, v_isi, jsonb_build_object(
    'siswa', jsonb_array_length(v_isi->'siswa'), 'setoran', jsonb_array_length(v_isi->'setoran'),
    'penarikan', jsonb_array_length(v_isi->'penarikan')))
  returning id into v_id;
  -- Simpan secukupnya supaya database gratis tidak penuh.
  v_simpan := case p_jenis when 'mingguan' then 4 when 'manual' then 5 else 3 end;
  delete from public.cadangan c where c.jenis = p_jenis
    and c.id not in (select id from public.cadangan where jenis = p_jenis order by id desc limit v_simpan);
  return v_id;
end $$;
revoke execute on function public.buat_cadangan(text, text) from public, anon, authenticated;

-- Tombol "Buat cadangan sekarang" (khusus admin).
create or replace function public.cadangan_sekarang() returns bigint
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Hanya admin yang boleh membuat cadangan.'; end if;
  return public.buat_cadangan('manual', 'Dibuat oleh ' || coalesce((select nama from public.pengguna where id = auth.uid()), 'admin'));
end $$;
revoke execute on function public.cadangan_sekarang() from public, anon;
grant  execute on function public.cadangan_sekarang() to authenticated;

-- Menghapus siswa beserta SELURUH datanya (setoran, penarikan, akun)
-- dalam satu transaksi. Salinannya disimpan dulu di tabel cadangan agar
-- bisa dipulihkan admin. Hanya dipanggil fungsi kelola-pengguna (service_role).
create or replace function public.hapus_data_siswa(p_siswa uuid) returns json
language plpgsql security definer set search_path = public as $$
declare n_setor integer; n_tarik integer; v_isi jsonb;
begin
  perform pg_advisory_xact_lock(hashtext(p_siswa::text));
  select jsonb_build_object(
      'versi', 6,
      'siswa', to_jsonb(s),
      'pengguna', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'nama', p.nama, 'peran', p.peran)) from public.pengguna p where p.siswa_id = s.id), '[]'::jsonb),
      'setoran', coalesce((select jsonb_agg(to_jsonb(t) order by t.dibuat_pada, t.id) from public.setoran t where t.siswa_id = s.id), '[]'::jsonb),
      'penarikan', coalesce((select jsonb_agg(to_jsonb(t) order by t.dibuat_pada, t.id) from public.penarikan t where t.siswa_id = s.id), '[]'::jsonb))
    into v_isi
    from public.siswa s where s.id = p_siswa;
  if v_isi is not null then
    insert into public.cadangan (jenis, keterangan, isi, ringkas)
    values ('hapus-siswa', (v_isi->'siswa'->>'nama') || ' · ' || (v_isi->'siswa'->>'kelas') || ' · NIS ' || coalesce(v_isi->'siswa'->>'nis', '-'), v_isi,
      jsonb_build_object('siswa', 1, 'setoran', jsonb_array_length(v_isi->'setoran'), 'penarikan', jsonb_array_length(v_isi->'penarikan'),
        'saldo', coalesce((select sum((x->>'nilai')::integer) from jsonb_array_elements(v_isi->'setoran') x), 0)
               - coalesce((select sum((x->>'jumlah')::integer) from jsonb_array_elements(v_isi->'penarikan') x), 0)));
    delete from public.cadangan c where c.jenis = 'hapus-siswa'
      and c.id not in (select id from public.cadangan where jenis = 'hapus-siswa' order by id desc limit 200);
  end if;
  delete from public.penarikan where siswa_id = p_siswa;   -- penarikan dulu, agar pembatalan setoran tidak membuat saldo minus
  get diagnostics n_tarik = row_count;
  delete from public.setoran where siswa_id = p_siswa;
  get diagnostics n_setor = row_count;
  delete from public.pengguna where siswa_id = p_siswa;
  delete from public.siswa where id = p_siswa;
  return json_build_object('setoran', n_setor, 'penarikan', n_tarik);
end $$;
revoke execute on function public.hapus_data_siswa(uuid) from public, anon, authenticated;
grant  execute on function public.hapus_data_siswa(uuid) to service_role;

-- Memulihkan siswa yang terhapus beserta riwayatnya (khusus admin).
-- Akun login tidak ikut pulih: buat akun baru dengan NIS yang sama.
create or replace function public.pulihkan_siswa(p_id bigint) returns json
language plpgsql security definer set search_path = public as $$
declare c public.cadangan; s jsonb; n_s integer; n_t integer;
begin
  if not public.is_admin() then raise exception 'Hanya admin yang boleh memulihkan data.'; end if;
  select * into c from public.cadangan where id = p_id for update;
  if not found or c.jenis <> 'hapus-siswa' then raise exception 'Cadangan siswa tidak ditemukan.'; end if;
  if c.dipulihkan_pada is not null then raise exception 'Data siswa ini sudah pernah dipulihkan.'; end if;
  s := c.isi->'siswa';
  if exists (select 1 from public.siswa where id = (s->>'id')::uuid) then raise exception 'Data siswa ini sudah ada.'; end if;
  if s->>'nis' is not null and exists (select 1 from public.siswa where nis = s->>'nis') then
    raise exception 'NIS % sudah dipakai siswa lain. Ubah NIS siswa tersebut dulu.', s->>'nis';
  end if;
  perform set_config('bank.pulihkan', 'ya', true);
  insert into public.siswa (id, nama, kelas, nis, aktif, dibuat_pada)
  values ((s->>'id')::uuid, s->>'nama', s->>'kelas', s->>'nis', true, coalesce((s->>'dibuat_pada')::timestamptz, now()));
  insert into public.setoran (siswa_id, jenis_id, berat_kg, harga_per_kg, nilai, petugas_id, petugas_nama, kelas, dibuat_pada)
  select (s->>'id')::uuid, x.jenis_id, x.berat_kg, x.harga_per_kg, x.nilai,
         (select p.id from public.pengguna p where p.id = x.petugas_id), x.petugas_nama, x.kelas, x.dibuat_pada
    from jsonb_to_recordset(c.isi->'setoran') as x(jenis_id smallint, berat_kg numeric, harga_per_kg integer, nilai integer,
         petugas_id uuid, petugas_nama text, kelas text, dibuat_pada timestamptz);
  get diagnostics n_s = row_count;
  insert into public.penarikan (siswa_id, jumlah, keterangan, petugas_id, petugas_nama, kelas, dibuat_pada)
  select (s->>'id')::uuid, x.jumlah, x.keterangan,
         (select p.id from public.pengguna p where p.id = x.petugas_id), x.petugas_nama, x.kelas, x.dibuat_pada
    from jsonb_to_recordset(c.isi->'penarikan') as x(jumlah integer, keterangan text, petugas_id uuid, petugas_nama text, kelas text, dibuat_pada timestamptz);
  get diagnostics n_t = row_count;
  perform set_config('bank.pulihkan', '', true);
  update public.cadangan set dipulihkan_pada = now() where id = p_id;
  return json_build_object('nama', s->>'nama', 'nis', s->>'nis', 'setoran', n_s, 'penarikan', n_t);
end $$;
revoke execute on function public.pulihkan_siswa(bigint) from public, anon;
grant  execute on function public.pulihkan_siswa(bigint) to authenticated;

-- Naik kelas massal (khusus admin). peta = {"VII-1":"VIII-1","IX-3":"LULUS 2027",...}
-- Semua kelas diganti sekaligus dalam satu perintah, jadi VII->VIII dan VIII->IX
-- tidak saling menimpa. Cadangan dibuat dulu secara otomatis.
create or replace function public.naik_kelas(peta jsonb) returns integer
language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  if not public.is_admin() then
    raise exception 'Hanya admin yang boleh menaikkan kelas.';
  end if;
  if jsonb_typeof(peta) is distinct from 'object' then
    raise exception 'Data kelas tidak valid.';
  end if;
  if exists (select 1 from public.siswa s where peta ? s.kelas
               and length(trim(coalesce(peta->>s.kelas, ''))) > 0 and left(upper(trim(peta->>s.kelas)), 30) <> s.kelas) then
    perform public.buat_cadangan('naik-kelas', 'Otomatis sebelum naik kelas');
  end if;
  update public.siswa s
     set kelas = left(upper(trim(peta->>s.kelas)), 30)
   where peta ? s.kelas
     and length(trim(coalesce(peta->>s.kelas, ''))) > 0
     and left(upper(trim(peta->>s.kelas)), 30) <> s.kelas;
  get diagnostics n = row_count;
  return n;
end $$;
revoke execute on function public.naik_kelas(jsonb) from public, anon;
grant  execute on function public.naik_kelas(jsonb) to authenticated;

-- Jadwal cadangan otomatis: setiap Senin pukul 01.00 WIB (Minggu 18.00 UTC).
create extension if not exists pg_cron with schema pg_catalog;
select cron.schedule('cadangan-mingguan', '0 18 * * 0', $$select public.buat_cadangan('mingguan', 'Cadangan otomatis mingguan')$$);
