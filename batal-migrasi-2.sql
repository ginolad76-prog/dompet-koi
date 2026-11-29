-- Membatalkan migrasi-2.sql. Data transaksi tidak tersentuh.
-- Tabel berisi data sengaja TIDAK dihapus (tx_log, recurring, kolom members.role),
-- supaya riwayat dan daftar transaksi rutin tidak hilang. Hapus manual kalau benar-benar yakin:
--   drop table public.tx_log; drop table public.recurring; alter table public.members drop column role;
--   drop table public.goals, public.debts, public.transfers, public.categories; drop table public.accounts cascade;
--   alter table public.transactions drop column starred, drop column checked, drop column qty, drop column photo_path;
begin;

-- Log perubahan
drop trigger if exists tx_log_trg on public.transactions;
drop function if exists public.log_tx_change();
drop function if exists public.restore_tx(bigint);

-- Kode undangan: versi lama (kode tidak berganti, tanpa batas percobaan)
drop table if exists public.join_attempts;
create or replace function public.join_household(p_code text, p_display text) returns uuid
language plpgsql security definer set search_path = public as $$
declare h uuid;
begin
  if auth.uid() is null then raise exception 'Belum login'; end if;
  select id into h from households where invite_code = upper(trim(p_code));
  if h is null then raise exception 'Kode undangan tidak ditemukan'; end if;
  insert into members (household_id, user_id, display_name)
    values (h, auth.uid(), coalesce(nullif(trim(p_display), ''), 'Anggota'))
    on conflict (household_id, user_id) do nothing;
  return h;
end $$;

-- Peran: kembali ke aturan lama (semua anggota boleh semuanya)
drop policy if exists tx_read on public.transactions;
drop policy if exists tx_ins on public.transactions;
drop policy if exists tx_upd on public.transactions;
drop policy if exists tx_del on public.transactions;
drop policy if exists tx_all on public.transactions;
create policy tx_all on public.transactions for all
  using (public.is_member(household_id)) with check (public.is_member(household_id));
drop policy if exists bud_read on public.budgets;
drop policy if exists bud_write on public.budgets;
drop policy if exists bud_all on public.budgets;
create policy bud_all on public.budgets for all
  using (public.is_member(household_id)) with check (public.is_member(household_id));
drop policy if exists hh_update on public.households;
create policy hh_update on public.households for update using (public.is_member(id)) with check (public.is_member(id));
drop function if exists public.set_member_role(uuid, text);
drop function if exists public.remove_member(uuid);
-- Kolom households.ojol_fee_pct dibiarkan (berisi pengaturan). Hapus manual: alter table public.households drop column ojol_fee_pct;
-- recurring masih memakai can_write; ganti dulu ke is_member sebelum fungsinya dihapus.
drop policy if exists rec_write on public.recurring;
create policy rec_write on public.recurring for all using (public.is_member(household_id)) with check (public.is_member(household_id));
-- Foto nota: policy dilepas (file di storage dibiarkan). Tanpa policy, foto tidak bisa dibuka dari aplikasi.
drop policy if exists nota_read on storage.objects;
drop policy if exists nota_insert on storage.objects;
drop policy if exists nota_delete on storage.objects;
-- goals, debts, accounts, transfers, categories memakai can_write: ganti ke is_member dulu. Tabelnya dibiarkan (berisi data).
do $$ declare t text; begin
  foreach t in array array['goals', 'debts', 'accounts', 'transfers', 'categories'] loop
    if to_regclass('public.' || t) is not null then
      execute format('drop policy if exists %I on public.%I', t || '_write', t);
      execute format('create policy %I on public.%I for all using (public.is_member(household_id)) with check (public.is_member(household_id))', t || '_write', t);
    end if;
  end loop;
end $$;
drop function if exists public.can_write(uuid);
drop function if exists public.is_owner(uuid);
drop function if exists public.my_role(uuid);

-- Pembatasan kolom members (langkah 1) tidak dibatalkan: itu perbaikan keamanan.
commit;
