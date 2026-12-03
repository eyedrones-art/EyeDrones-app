-- ORTALY — «Bio certificato» solo con il codice del certificato.
-- • botteghe: «bio_codice», il codice scritto sul certificato (organismo di controllo e numero del produttore)
-- • la vetrina mostra «bio» solo se c'è anche il codice; il codice lo vedono i clienti nella pagina della bottega
-- Da incollare nel progetto Supabase DI ORTALY, SQL Editor → Run, DOPO ortaly-vetrina.sql. Si può rieseguire.

alter table public.botteghe add column if not exists bio_codice text;
alter table public.botteghe drop constraint if exists botteghe_bio_codice_ok;
alter table public.botteghe add constraint botteghe_bio_codice_ok check (
  bio_codice is null or (char_length(bio_codice) between 6 and 60 and bio_codice ~* 'bio' and bio_codice ~ '\d' and bio_codice !~ '[<>"]'));
grant update (bio_codice) on public.botteghe to authenticated;

-- la vetrina: come ortaly-vetrina.sql; «bio» vale solo con il codice, e il codice va in fondo
create or replace view public.vetrina_botteghe with (security_invoker = false) as
  select id, nome, paese, provincia, tipo, storia, foto, consegna_casa, ritiro, spedizione, (bio and bio_codice is not null) as bio, creata, pagamento,
         costo_casa, gratis_casa, costo_spedizione, gratis_spedizione, banco_aggiornato, metodi, auto_accetta,
         (select jsonb_agg(jsonb_build_object('id', x->>'id', 'nome', x->>'nome', 'citta', x->>'citta', 'giorni', x->'giorni', 'orari', x->>'orari')
                           || case when mostra_indirizzo then jsonb_build_object('via', x->>'via', 'cap', x->>'cap') else '{}'::jsonb end)
            from jsonb_array_elements(case when jsonb_typeof(luoghi) = 'array' then luoghi else '[]'::jsonb end) x) as luoghi,
         case when bio then bio_codice end as bio_codice
  from public.botteghe
  where visibile and (abbonamento = 'attivo' or (abbonamento = 'prova' and prova_fino >= current_date));
grant select on public.vetrina_botteghe to anon, authenticated;

notify pgrst, 'reload schema';
