-- Dompet Koi migrasi 2: log perubahan + tempat sampah, kode undangan sekali pakai.
-- Jalankan sekali di Supabase: SQL Editor > New query > tempel semua > Run.
-- Aman dijalankan ulang. Semua atau tidak sama sekali (begin/commit).
-- Batalkan: jalankan batal-migrasi-2.sql.
begin;

-- 1. Hanya display_name yang boleh diubah anggota (sama dengan schema.sql).
revoke update on public.members from authenticated;
grant update (display_name) on public.members to authenticated;

-- 1b. Tanda bintang (penting) dan sudah dicek (cocok dengan mutasi rekening).
alter table public.transactions add column if not exists starred boolean not null default false;
alter table public.transactions add column if not exists checked boolean not null default false;

-- 2. Log: setiap ubah/hapus transaksi menyimpan isi lamanya.
create table if not exists public.tx_log (
  id bigserial primary key,
  household_id uuid not null references public.households on delete cascade,
  tx_id uuid not null,
  action text not null check (action in ('ubah', 'hapus')),
  old_row jsonb not null,
  by_user uuid default auth.uid(),
  at timestamptz not null default now(),
  restored_at timestamptz
);
create index if not exists tx_log_hh_at on public.tx_log (household_id, at desc);
alter table public.tx_log enable row level security;
drop policy if exists log_read on public.tx_log;
create policy log_read on public.tx_log for select using (public.is_member(household_id));
-- Anggota hanya bisa membaca log, tidak bisa mengubah atau menghapusnya.
grant select on public.tx_log to authenticated;
grant select on public.tx_log to service_role;

create or replace function public.log_tx_change() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- Rumah tangga ikut terhapus (cascade): tidak ada yang perlu dicatat.
  if not exists (select 1 from households where id = old.household_id) then return null; end if;
  -- Hanya tanda bintang/sudah dicek yang berubah: tidak perlu dicatat.
  if tg_op = 'UPDATE' and (to_jsonb(old) - 'starred' - 'checked') = (to_jsonb(new) - 'starred' - 'checked') then return null; end if;
  insert into tx_log (household_id, tx_id, action, old_row)
  values (old.household_id, old.id, case when tg_op = 'DELETE' then 'hapus' else 'ubah' end, to_jsonb(old));
  return null;
end $$;
drop trigger if exists tx_log_trg on public.transactions;
create trigger tx_log_trg after update or delete on public.transactions
  for each row execute function public.log_tx_change();

-- Fungsi restore_tx (kembalikan dari log) ada di bagian 4, karena butuh peran anggota.

-- 3. Kode undangan: maksimal 10 percobaan per jam, dan kode langsung diganti setelah dipakai.
create table if not exists public.join_attempts (
  user_id uuid not null,
  at timestamptz not null default now()
);
create index if not exists join_attempts_user_at on public.join_attempts (user_id, at);
alter table public.join_attempts enable row level security; -- tanpa policy: aplikasi tidak bisa membacanya

-- Kode salah mengembalikan null (bukan error), supaya percobaannya tetap tercatat.
create or replace function public.join_household(p_code text, p_display text) returns uuid
language plpgsql security definer set search_path = public as $$
declare h uuid;
begin
  if auth.uid() is null then raise exception 'Belum login'; end if;
  if (select count(*) from join_attempts where user_id = auth.uid() and at > now() - interval '1 hour') >= 10 then
    raise exception 'Terlalu banyak percobaan. Coba lagi 1 jam lagi.';
  end if;
  insert into join_attempts (user_id) values (auth.uid());
  select id into h from households where invite_code = upper(trim(p_code));
  if h is null then return null; end if;
  insert into members (household_id, user_id, display_name)
    values (h, auth.uid(), coalesce(nullif(trim(p_display), ''), 'Anggota'))
    on conflict (household_id, user_id) do nothing;
  update households set invite_code = upper(substr(md5(random()::text || clock_timestamp()::text), 1, 6)) where id = h;
  return h;
end $$;
revoke all on function public.join_household(text, text) from public, anon;
grant execute on function public.join_household(text, text) to authenticated;

-- 4. Peran anggota: penuh (semua), catat (catat & ubah, tidak bisa hapus/atur), lihat (baca saja).
--    Anggota lama otomatis "penuh", jadi tidak ada yang berubah sampai peran diganti.
alter table public.members add column if not exists role text not null default 'penuh';
do $$ begin
  alter table public.members add constraint members_role_check check (role in ('penuh', 'catat', 'lihat'));
exception when duplicate_object then null; end $$;

create or replace function public.my_role(h uuid) returns text
language sql security definer stable set search_path = public as $$
  select role from members where household_id = h and user_id = auth.uid();
$$;
create or replace function public.can_write(h uuid) returns boolean
language sql security definer stable set search_path = public as $$
  select coalesce(public.my_role(h) in ('penuh', 'catat'), false);
$$;
create or replace function public.is_owner(h uuid) returns boolean
language sql security definer stable set search_path = public as $$
  select coalesce(public.my_role(h) = 'penuh', false);
$$;
grant execute on function public.my_role(uuid), public.can_write(uuid), public.is_owner(uuid) to authenticated;

drop policy if exists tx_all on public.transactions;
drop policy if exists tx_read on public.transactions;
drop policy if exists tx_ins on public.transactions;
drop policy if exists tx_upd on public.transactions;
drop policy if exists tx_del on public.transactions;
create policy tx_read on public.transactions for select using (public.is_member(household_id));
create policy tx_ins on public.transactions for insert with check (public.can_write(household_id));
create policy tx_upd on public.transactions for update using (public.can_write(household_id)) with check (public.can_write(household_id));
create policy tx_del on public.transactions for delete using (public.is_owner(household_id));

drop policy if exists bud_all on public.budgets;
drop policy if exists bud_read on public.budgets;
drop policy if exists bud_write on public.budgets;
create policy bud_read on public.budgets for select using (public.is_member(household_id));
create policy bud_write on public.budgets for all using (public.is_owner(household_id)) with check (public.is_owner(household_id));

drop policy if exists hh_update on public.households;
create policy hh_update on public.households for update using (public.is_owner(id)) with check (public.is_owner(id));

-- Kembalikan transaksi dari log (yang dihapus muncul lagi, yang diubah balik ke isi lama). Butuh hak menulis.
create or replace function public.restore_tx(p_log bigint) returns void
language plpgsql security definer set search_path = public as $$
declare l tx_log; r transactions;
begin
  select * into l from tx_log where id = p_log for update;
  if l.id is null or not can_write(l.household_id) then raise exception 'Catatan log tidak ditemukan atau kamu tidak boleh mengubah'; end if;
  if l.restored_at is not null then raise exception 'Sudah dikembalikan'; end if;
  r := jsonb_populate_record(null::transactions, l.old_row);
  if l.action = 'hapus' then
    insert into transactions values (r.*);
  else
    update transactions set book = r.book, kind = r.kind, amount = r.amount, category = r.category,
      note = r.note, tx_date = r.tx_date
    where id = r.id and household_id = l.household_id;
    if not found then raise exception 'Transaksinya sudah dihapus. Kembalikan yang dihapus dulu.'; end if;
  end if;
  update tx_log set restored_at = now() where id = p_log;
end $$;
revoke all on function public.restore_tx(bigint) from public, anon;
grant execute on function public.restore_tx(bigint) to authenticated;

-- Ganti peran hanya lewat fungsi ini (kolom role tidak bisa diubah langsung). Minimal satu anggota penuh.
create or replace function public.set_member_role(p_user uuid, p_role text) returns void
language plpgsql security definer set search_path = public as $$
declare h uuid;
begin
  select household_id into h from members where user_id = auth.uid() limit 1;
  if h is null or not is_owner(h) then raise exception 'Hanya anggota penuh yang bisa mengubah peran'; end if;
  if p_role not in ('penuh', 'catat', 'lihat') then raise exception 'Peran tidak dikenal'; end if;
  if p_role <> 'penuh' and not exists (select 1 from members where household_id = h and role = 'penuh' and user_id <> p_user) then
    raise exception 'Harus ada minimal satu anggota penuh';
  end if;
  update members set role = p_role where household_id = h and user_id = p_user;
end $$;
revoke all on function public.set_member_role(uuid, text) from public, anon;
grant execute on function public.set_member_role(uuid, text) to authenticated;

-- 5. Transaksi rutin (cicilan, langganan): diingatkan tiap bulan, dicatat dengan satu tombol.
create table if not exists public.recurring (
  id uuid primary key default gen_random_uuid(),
  household_id uuid not null references public.households on delete cascade,
  book text not null check (book in ('keluarga', 'toko')),
  kind text not null check (kind in ('keluar', 'masuk')),
  amount bigint not null check (amount > 0),
  category text not null,
  note text,
  day_of_month int not null check (day_of_month between 1 and 28),
  last_done date, -- tanggal 1 bulan terakhir yang sudah dicatat
  created_at timestamptz not null default now()
);
alter table public.recurring enable row level security;
drop policy if exists rec_read on public.recurring;
drop policy if exists rec_write on public.recurring;
create policy rec_read on public.recurring for select using (public.is_member(household_id));
create policy rec_write on public.recurring for all using (public.can_write(household_id)) with check (public.can_write(household_id));
grant select, insert, update, delete on public.recurring to authenticated, service_role;

-- 6. Potongan GoFood/Grab dalam persen (diisi di menu Atur).
alter table public.households add column if not exists ojol_fee_pct numeric(4,1) not null default 0;
do $$ begin
  alter table public.households add constraint households_ojol_fee_check check (ojol_fee_pct between 0 and 50);
exception when duplicate_object then null; end $$;

-- 7. Keluarkan anggota (hanya anggota penuh, tidak bisa mengeluarkan diri sendiri).
--    Transaksi yang pernah dia catat tetap ada. Bisa gabung lagi kalau diberi kode baru.
create or replace function public.remove_member(p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
declare h uuid;
begin
  select household_id into h from members where user_id = auth.uid() limit 1;
  if h is null or not is_owner(h) then raise exception 'Hanya anggota penuh yang bisa mengeluarkan anggota'; end if;
  if p_user = auth.uid() then raise exception 'Tidak bisa mengeluarkan diri sendiri'; end if;
  delete from members where household_id = h and user_id = p_user;
  -- Kode lama mungkin sudah dia lihat: ganti supaya tidak bisa langsung gabung lagi.
  update households set invite_code = upper(substr(md5(random()::text || clock_timestamp()::text), 1, 6)) where id = h;
end $$;
revoke all on function public.remove_member(uuid) from public, anon;
grant execute on function public.remove_member(uuid) to authenticated;

-- 8. Tabungan (umroh, sekolah, dana darurat): target + jumlah terkumpul.
create table if not exists public.goals (
  id uuid primary key default gen_random_uuid(),
  household_id uuid not null references public.households on delete cascade,
  name text not null,
  target bigint not null check (target > 0),
  saved bigint not null default 0 check (saved >= 0),
  is_emergency boolean not null default false,
  created_at timestamptz not null default now()
);

-- 9. Utang-piutang: kita pinjam ke orang (utang) atau orang pinjam ke kita (piutang).
create table if not exists public.debts (
  id uuid primary key default gen_random_uuid(),
  household_id uuid not null references public.households on delete cascade,
  person text not null,
  direction text not null check (direction in ('utang', 'piutang')),
  amount bigint not null check (amount > 0),
  paid bigint not null default 0 check (paid >= 0),
  due_date date,
  note text,
  created_at timestamptz not null default now()
);

-- 10. Rekening/dompet (tunai, bank, e-wallet), transfer antar rekening, kategori sendiri.
create table if not exists public.accounts (
  id uuid primary key default gen_random_uuid(),
  household_id uuid not null references public.households on delete cascade,
  name text not null,
  opening bigint not null default 0, -- saldo awal saat mulai dicatat
  created_at timestamptz not null default now()
);
create table if not exists public.transfers (
  id uuid primary key default gen_random_uuid(),
  household_id uuid not null references public.households on delete cascade,
  from_account uuid not null references public.accounts on delete cascade,
  to_account uuid not null references public.accounts on delete cascade,
  amount bigint not null check (amount > 0),
  tx_date date not null default current_date,
  note text,
  created_at timestamptz not null default now()
);
create table if not exists public.categories (
  id uuid primary key default gen_random_uuid(),
  household_id uuid not null references public.households on delete cascade,
  book text not null check (book in ('keluarga', 'toko')),
  kind text not null check (kind in ('keluar', 'masuk')),
  name text not null,
  icon text,
  unique (household_id, book, kind, name)
);
alter table public.transactions add column if not exists account_id uuid references public.accounts on delete set null;
alter table public.transactions add column if not exists qty int check (qty is null or qty >= 0); -- jumlah cup untuk omzet
alter table public.transactions add column if not exists photo_path text; -- foto nota di storage "nota"

do $$ declare t text; begin
  foreach t in array array['goals', 'debts', 'accounts', 'transfers', 'categories'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_read', t);
    execute format('drop policy if exists %I on public.%I', t || '_write', t);
    execute format('create policy %I on public.%I for select using (public.is_member(household_id))', t || '_read', t);
    execute format('create policy %I on public.%I for all using (public.can_write(household_id)) with check (public.can_write(household_id))', t || '_write', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated, service_role', t);
  end loop;
end $$;

-- 11. Foto nota: tempat simpan pribadi "nota". File disimpan di folder <household_id>/...,
--     hanya anggota rumah tangga itu yang bisa melihat atau menambah.
insert into storage.buckets (id, name, public) values ('nota', 'nota', false) on conflict (id) do nothing;
drop policy if exists nota_read on storage.objects;
drop policy if exists nota_insert on storage.objects;
drop policy if exists nota_delete on storage.objects;
create policy nota_read on storage.objects for select to authenticated
  using (bucket_id = 'nota' and public.is_member(((storage.foldername(name))[1])::uuid));
create policy nota_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'nota' and public.can_write(((storage.foldername(name))[1])::uuid));
create policy nota_delete on storage.objects for delete to authenticated
  using (bucket_id = 'nota' and public.is_owner(((storage.foldername(name))[1])::uuid));

commit;
