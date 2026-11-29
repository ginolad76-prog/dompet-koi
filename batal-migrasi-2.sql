-- Membatalkan migrasi-2-log-undangan.sql. Data transaksi tidak tersentuh.
-- Tabel tx_log (isi lama transaksi) sengaja TIDAK dihapus supaya riwayat tidak hilang.
-- Kalau benar-benar yakin, hapus manual: drop table public.tx_log;
begin;

drop trigger if exists tx_log_trg on public.transactions;
drop function if exists public.log_tx_change();
drop function if exists public.restore_tx(bigint);
drop table if exists public.join_attempts;

-- join_household versi lama (kode tidak berganti, tanpa batas percobaan).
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

-- Pembatasan kolom members (langkah 1) tidak dibatalkan: itu perbaikan keamanan.
commit;
