-- Dompet Koi migrasi 2: log perubahan + tempat sampah, kode undangan sekali pakai.
-- Jalankan sekali di Supabase: SQL Editor > New query > tempel semua > Run.
-- Aman dijalankan ulang. Semua atau tidak sama sekali (begin/commit).
-- Batalkan: jalankan batal-migrasi-2.sql.
begin;

-- 1. Hanya display_name yang boleh diubah anggota (sama dengan schema.sql).
revoke update on public.members from authenticated;
grant update (display_name) on public.members to authenticated;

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
  insert into tx_log (household_id, tx_id, action, old_row)
  values (old.household_id, old.id, case when tg_op = 'DELETE' then 'hapus' else 'ubah' end, to_jsonb(old));
  return null;
end $$;
drop trigger if exists tx_log_trg on public.transactions;
create trigger tx_log_trg after update or delete on public.transactions
  for each row execute function public.log_tx_change();

-- Kembalikan transaksi dari log (yang dihapus muncul lagi, yang diubah balik ke isi lama).
create or replace function public.restore_tx(p_log bigint) returns void
language plpgsql security definer set search_path = public as $$
declare l tx_log; r transactions;
begin
  select * into l from tx_log where id = p_log for update;
  if l.id is null or not is_member(l.household_id) then raise exception 'Catatan log tidak ditemukan'; end if;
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

commit;
