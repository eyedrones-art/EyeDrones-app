-- EyeDrones — «Ufficio»: la pagina riservata app.eyedrones.it/ufficio per chi segue clienti e contatti
-- (chiamate con feedback, materiali da mandare, diario, cose da fare).
-- Entra solo chi ha l'email nella tabella ufficio_membri: tutti gli altri, anche se iscritti a EyeDrones, non vedono niente.
-- Da eseguire una volta su Supabase EyeDrones: SQL Editor → New query → incolla → Run. Si può rieseguire.
-- Poi aggiungi le persone (con le email con cui entrano in EyeDrones):
--   insert into public.ufficio_membri (email, nome) values ('email@esempio.it', 'Nome') on conflict (email) do update set nome = excluded.nome;

create table if not exists public.ufficio_membri (
  email text primary key check (email = lower(btrim(email)) and email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  nome text not null check (char_length(btrim(nome)) between 1 and 40),
  aggiunto timestamptz not null default now()
);
alter table public.ufficio_membri enable row level security;

-- chi sta usando la pagina è nella lista? (security definer: legge la lista anche se la lista stessa è protetta)
create or replace function public.ufficio_sono_membro()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.ufficio_membri where email = lower(coalesce(auth.jwt() ->> 'email', '')));
$$;
revoke all on function public.ufficio_sono_membro() from public, anon;
grant execute on function public.ufficio_sono_membro() to authenticated;

drop policy if exists "ufficio membri leggono" on public.ufficio_membri;
create policy "ufficio membri leggono" on public.ufficio_membri for select to authenticated using (public.ufficio_sono_membro());

-- testo con un limite di lunghezza (vuoto ammesso)
create or replace function public.ufficio_testo_ok(t text, massimo int)
returns boolean language sql immutable as $$ select t is null or char_length(t) <= massimo $$;

create table if not exists public.ufficio_contatti (
  id uuid primary key default gen_random_uuid(),
  nome text not null check (char_length(btrim(nome)) between 2 and 80),
  tema text not null default 'EyeDrones' check (tema in ('EyeDrones', 'Ortaly', 'Ponte', 'Altro')),
  referente text check (public.ufficio_testo_ok(referente, 80)),
  telefono text check (public.ufficio_testo_ok(telefono, 40)),
  email text check (public.ufficio_testo_ok(email, 120)),
  citta text check (public.ufficio_testo_ok(citta, 60)),
  chi text check (public.ufficio_testo_ok(chi, 40)),
  perche text check (public.ufficio_testo_ok(perche, 1000)),
  stato text not null default 'chiamare' check (stato in ('chiamare', 'chiamato', 'richiamare', 'interessato', 'chiuso', 'no')),
  prossimo text check (public.ufficio_testo_ok(prossimo, 200)),
  quando date,
  autore text default lower(auth.jwt() ->> 'email'),
  creato timestamptz not null default now()
);

create table if not exists public.ufficio_note (
  id uuid primary key default gen_random_uuid(),
  contatto uuid not null references public.ufficio_contatti(id) on delete cascade,
  testo text not null check (char_length(btrim(testo)) between 1 and 3000),
  autore text default lower(auth.jwt() ->> 'email'),
  creato timestamptz not null default now()
);
create index if not exists ufficio_note_contatto on public.ufficio_note (contatto);

create table if not exists public.ufficio_materiali (
  id uuid primary key default gen_random_uuid(),
  titolo text not null check (char_length(btrim(titolo)) between 2 and 100),
  tema text not null default 'EyeDrones' check (tema in ('EyeDrones', 'Ortaly', 'Ponte', 'Altro')),
  per text check (public.ufficio_testo_ok(per, 100)),
  url text check (url is null or url = '' or (char_length(url) <= 400 and url ~ '^https://[^\s<>"]+$')),
  testo text check (public.ufficio_testo_ok(testo, 20000)),
  file text check (file is null or file ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]{1,120}$'),
  autore text default lower(auth.jwt() ->> 'email'),
  creato timestamptz not null default now()
);

create table if not exists public.ufficio_diario (
  id uuid primary key default gen_random_uuid(),
  giorno date not null default current_date,
  tema text not null default 'EyeDrones' check (tema in ('EyeDrones', 'Ortaly', 'Ponte', 'Altro')),
  titolo text not null check (char_length(btrim(titolo)) between 2 and 140),
  testo text check (public.ufficio_testo_ok(testo, 3000)),
  autore text default lower(auth.jwt() ->> 'email'),
  creato timestamptz not null default now()
);

create table if not exists public.ufficio_todo (
  id uuid primary key default gen_random_uuid(),
  testo text not null check (char_length(btrim(testo)) between 2 and 200),
  chi text check (public.ufficio_testo_ok(chi, 40)),
  entro date,
  fatto boolean not null default false,
  autore text default lower(auth.jwt() ->> 'email'),
  creato timestamptz not null default now()
);

-- solo i membri leggono e scrivono, tutto il resto non esiste per nessuno
do $$
declare t text;
begin
  foreach t in array array['ufficio_contatti', 'ufficio_note', 'ufficio_materiali', 'ufficio_diario', 'ufficio_todo'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "ufficio solo membri" on public.%I', t);
    execute format('create policy "ufficio solo membri" on public.%I for all to authenticated using (public.ufficio_sono_membro()) with check (public.ufficio_sono_membro())', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
end $$;
revoke all on public.ufficio_membri from anon;
grant select on public.ufficio_membri to authenticated;

-- brochure e file: cartella privata «ufficio», solo per i membri (si aprono con un link temporaneo)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('ufficio', 'ufficio', false, 20971520, array['application/pdf', 'image/png', 'image/jpeg', 'image/webp'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
drop policy if exists "ufficio file solo membri" on storage.objects;
create policy "ufficio file solo membri" on storage.objects for all to authenticated
  using (bucket_id = 'ufficio' and public.ufficio_sono_membro())
  with check (bucket_id = 'ufficio' and public.ufficio_sono_membro());

notify pgrst, 'reload schema';
select 'Ufficio pronto: ora aggiungi le persone in ufficio_membri' as fatto;

-- ——— Lavagna: i post-it condivisi (aggiunta dopo; rieseguibile) ———
create table if not exists public.ufficio_lavagna (
  id uuid primary key default gen_random_uuid(),
  testo text not null check (char_length(btrim(testo)) between 1 and 500),
  colore text not null default 'giallo' check (colore in ('giallo', 'verde', 'azzurro', 'rosa', 'arancio')),
  x numeric not null default 5 check (x between 0 and 100),
  y numeric not null default 5 check (y between 0 and 100),
  autore text default lower(auth.jwt() ->> 'email'),
  creato timestamptz not null default now()
);
alter table public.ufficio_lavagna enable row level security;
drop policy if exists "ufficio solo membri" on public.ufficio_lavagna;
create policy "ufficio solo membri" on public.ufficio_lavagna for all to authenticated using (public.ufficio_sono_membro()) with check (public.ufficio_sono_membro());
revoke all on public.ufficio_lavagna from anon;
grant select, insert, update, delete on public.ufficio_lavagna to authenticated;
notify pgrst, 'reload schema';
