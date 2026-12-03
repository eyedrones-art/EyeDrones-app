-- ORTALY — «Fotografa e vendi»: il produttore fa una foto al prodotto e l'AI compila nome, categoria e come si vende.
-- Qui solo il contatore: ogni produttore può usarla al massimo 30 volte al giorno (la funzione ortaly-foto-ai lo chiede prima di chiamare l'AI).
-- Da incollare nel progetto Supabase DI ORTALY, SQL Editor → Run. Si può rieseguire.

create table if not exists public.foto_ai_usi (
  utente uuid not null references auth.users(id) on delete cascade,
  giorno date not null default current_date,
  n int not null default 0,
  primary key (utente, giorno)
);
alter table public.foto_ai_usi enable row level security; -- nessuna regola: si passa solo dalla funzione qui sotto

create or replace function public.usa_foto_ai()
returns int language plpgsql volatile security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_n int;
begin
  if v_uid is null then raise exception 'Accedi alla tua bottega'; end if;
  if not exists (select 1 from public.botteghe where utente = v_uid) then raise exception 'Prima crea la tua bottega'; end if;
  insert into public.foto_ai_usi (utente, giorno, n) values (v_uid, current_date, 1)
  on conflict (utente, giorno) do update set n = foto_ai_usi.n + 1
  returning n into v_n;
  if v_n > 30 then raise exception 'Per oggi hai usato tutte le foto automatiche (30): domani si riparte'; end if;
  delete from public.foto_ai_usi where giorno < current_date - 30;
  return v_n;
end $$;
revoke all on function public.usa_foto_ai() from public, anon;
grant execute on function public.usa_foto_ai() to authenticated;

notify pgrst, 'reload schema';
