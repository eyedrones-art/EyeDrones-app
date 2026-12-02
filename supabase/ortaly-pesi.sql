-- ORTALY — prodotti a peso e a pezzo con peso indicativo, e indirizzo per il ritiro in azienda (con il tasto «Vai»).
-- • il produttore sceglie come vende: «confezione» (come prima), «peso» (€/kg, minimo e passo in grammi), «pezzo» (€/kg, peso indicativo di un pezzo)
-- • il cliente ordina a passi (es. 500 g, 750 g…) o a pezzi; il totale è indicativo finché il produttore non pesa
-- • il produttore scrive il peso vero; se il totale sale più del 15% il cliente deve dare l'ok prima di pagare
-- Da incollare nel progetto Supabase DI ORTALY, SQL Editor → Run, DOPO ortaly-corriere.sql. Si può rieseguire.

-- ── indirizzo per il ritiro: lo vede solo chi ha ordinato con ritiro (pagina dell'ordine, tasto «Vai») ──
alter table public.botteghe add column if not exists indirizzo_ritiro text check (indirizzo_ritiro is null or char_length(btrim(indirizzo_ritiro)) between 5 and 150);
grant update (indirizzo_ritiro) on public.botteghe to authenticated;

-- ── come si vende un prodotto ──────────────────────────────────────────────
alter table public.prodotti add column if not exists vendita text not null default 'confezione';
alter table public.prodotti add column if not exists passo_g int;
alter table public.prodotti add column if not exists minimo_g int;
alter table public.prodotti add column if not exists pezzo_min_g int;
alter table public.prodotti add column if not exists pezzo_max_g int;
alter table public.prodotti drop constraint if exists prodotti_vendita_ok;
alter table public.prodotti add constraint prodotti_vendita_ok check (
  vendita in ('confezione', 'peso', 'pezzo')
  and (vendita <> 'peso' or (passo_g is not null and minimo_g is not null and passo_g between 10 and 5000 and minimo_g between 10 and 20000 and minimo_g >= passo_g))
  and (vendita <> 'pezzo' or (pezzo_min_g is not null and pezzo_max_g is not null and pezzo_min_g between 10 and 100000 and pezzo_max_g between pezzo_min_g and 100000))
);

create or replace view public.vetrina_prodotti with (security_invoker = false) as
  select p.id, p.bottega, p.nome, p.categoria, p.unita, p.prezzo, p.nota, p.foto, p.creato,
         p.vendita, p.passo_g, p.minimo_g, p.pezzo_min_g, p.pezzo_max_g
  from public.prodotti p join public.vetrina_botteghe b on b.id = p.bottega
  where p.disponibile;
grant select on public.vetrina_prodotti to anon, authenticated;

-- ── l'ordine ricorda se il totale è indicativo e se il produttore ha pesato ──
alter table public.ordini add column if not exists indicativo boolean not null default false;
alter table public.ordini add column if not exists totale_stimato numeric(10,2);
alter table public.ordini add column if not exists pesato boolean not null default false;
alter table public.ordini add column if not exists peso_ok text check (peso_ok is null or peso_ok in ('attesa', 'ok'));
grant select (indicativo, totale_stimato, pesato, peso_ok) on public.ordini to authenticated;

-- ── ordine del cliente: come ortaly-spese.sql, con le righe a peso e a pezzo ──
-- righe a peso:  qta = numero di passi → g = qta × passo; importo = prezzo €/kg × g / 1000
-- righe a pezzo: qta = numero di pezzi → importo stimato sul peso medio indicativo
create or replace function public.ordina(p_bottega uuid, p_righe jsonb, p_nome text, p_email text, p_modo text, p_indirizzo text, p_nota text, p_novita boolean default false, p_pagamento text default 'consegna')
returns json language plpgsql security definer set search_path = public as $$
declare b record; r jsonb; p record; righe jsonb := '[]'::jsonb; tot numeric := 0; q int; o record; recenti int; mancati int; botteghe_mancati int; pag text; bt record; spese numeric := 0;
        g int; imp numeric; variabile boolean := false;
begin
  select * into b from public.vetrina_botteghe where id = p_bottega;
  if b.id is null then raise exception 'Questa bottega non riceve ordini in questo momento'; end if;
  if (p_modo = 'casa' and b.consegna_casa is null) or (p_modo = 'ritiro' and b.ritiro is null) or (p_modo = 'spedizione' and b.spedizione is null) or p_modo not in ('casa', 'ritiro', 'spedizione') then
    raise exception 'Questo modo di consegna non è disponibile'; end if;
  if p_modo in ('casa', 'spedizione') and char_length(btrim(coalesce(p_indirizzo, ''))) < 8 then raise exception 'Scrivi l''indirizzo completo'; end if;
  if jsonb_typeof(p_righe) <> 'array' or jsonb_array_length(p_righe) = 0 or jsonb_array_length(p_righe) > 40 then raise exception 'Il cestino è vuoto'; end if;
  if coalesce(btrim(p_email), '') !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' or char_length(btrim(p_email)) > 120 then raise exception 'Scrivi la tua email: ti avvisiamo lì quando il produttore risponde'; end if;
  select count(*), count(distinct bottega) into mancati, botteghe_mancati from public.ordini
   where stato = 'non_ritirato' and lower(cliente_email) = lower(btrim(p_email)) and creato > now() - interval '12 months';
  if mancati >= 3 or (mancati >= 2 and botteghe_mancati >= 2) then
    raise exception 'Non puoi ordinare: risultano ordini non ritirati. Se è un errore scrivi a info@ortaly.it'; end if;
  pag := case when b.pagamento = 'online' then 'online' when b.pagamento = 'consegna' then 'consegna'
              when mancati >= 1 or p_pagamento = 'online' then 'online' else 'consegna' end;
  select count(*) filter (where lower(btrim(cliente_nome)) = lower(btrim(p_nome))), count(*) into recenti, q
    from public.ordini where bottega = p_bottega and creato > now() - interval '1 hour';
  if recenti >= 5 or q >= 60 then raise exception 'Hai già mandato diversi ordini: aspetta la risposta del produttore'; end if;
  for r in select * from jsonb_array_elements(p_righe) loop
    q := (r->>'qta')::int;
    if q is null or q < 1 or q > 99 then raise exception 'Quantità non valida'; end if;
    select * into p from public.vetrina_prodotti where id = (r->>'id')::uuid and bottega = p_bottega;
    if p.id is null then raise exception 'Un prodotto non è più disponibile: ricarica la pagina'; end if;
    if p.vendita = 'peso' then
      g := q * p.passo_g;
      if g < p.minimo_g then raise exception 'Di «%» il minimo è % g', p.nome, p.minimo_g; end if;
      imp := round(p.prezzo * g / 1000.0, 2); variabile := true;
      righe := righe || jsonb_build_object('id', p.id, 'nome', p.nome, 'unita', 'kg', 'prezzo', p.prezzo, 'qta', q, 'vendita', 'peso', 'g', g, 'importo', imp);
    elsif p.vendita = 'pezzo' then
      g := q * ((p.pezzo_min_g + p.pezzo_max_g) / 2);
      imp := round(p.prezzo * g / 1000.0, 2); variabile := true;
      righe := righe || jsonb_build_object('id', p.id, 'nome', p.nome, 'unita', 'pezzo', 'prezzo', p.prezzo, 'qta', q, 'vendita', 'pezzo', 'g', g, 'importo', imp,
                                           'pezzo_min_g', p.pezzo_min_g, 'pezzo_max_g', p.pezzo_max_g);
    else
      imp := p.prezzo * q;
      righe := righe || jsonb_build_object('id', p.id, 'nome', p.nome, 'unita', p.unita, 'prezzo', p.prezzo, 'qta', q);
    end if;
    tot := tot + imp;
  end loop;
  select costo_casa, gratis_casa, costo_spedizione, gratis_spedizione into bt from public.botteghe where id = p_bottega;
  spese := case p_modo
    when 'casa' then case when bt.gratis_casa is not null and tot >= bt.gratis_casa then 0 else coalesce(bt.costo_casa, 0) end
    when 'spedizione' then case when bt.gratis_spedizione is not null and tot >= bt.gratis_spedizione then 0 else coalesce(bt.costo_spedizione, 0) end
    else 0 end;
  insert into public.ordini (bottega, cliente_nome, cliente_email, modo, indirizzo, nota, righe, totale, mancati_precedenti, pagamento, spese, indicativo, totale_stimato)
  values (p_bottega, btrim(p_nome), nullif(btrim(coalesce(p_email, '')), ''), p_modo,
          nullif(btrim(coalesce(p_indirizzo, '')), ''), nullif(btrim(coalesce(p_nota, '')), ''), righe, round(tot + spese, 2), mancati, pag, spese,
          variabile, case when variabile then round(tot + spese, 2) end)
  returning id, codice, totale, segreto into o;
  if p_novita then
    insert into public.novita (email, provincia) values (lower(btrim(p_email)), b.provincia)
    on conflict (email) do update set disiscritto = null, consenso = now(), provincia = excluded.provincia;
  end if;
  return json_build_object('id', o.id, 'codice', o.codice, 'totale', o.totale, 'segreto', o.segreto, 'pagamento', pag, 'spese', spese, 'indicativo', variabile);
end $$;
revoke all on function public.ordina(uuid, jsonb, text, text, text, text, text, boolean, text) from public;
grant execute on function public.ordina(uuid, jsonb, text, text, text, text, text, boolean, text) to anon, authenticated;

-- ── il produttore pesa: p_pesi = [{ "i": indice della riga, "g": grammi pesati }] ──
create or replace function public.pesa_ordine(p_ordine uuid, p_pesi jsonb)
returns json language plpgsql security definer set search_path = public as $$
declare o record; x jsonb; rr jsonb; r jsonb; i int; g int; sub numeric := 0; nuovo numeric; ok text;
begin
  select ord.* into o from public.ordini ord join public.botteghe bo on bo.id = ord.bottega
   where ord.id = p_ordine and bo.utente = auth.uid();
  if o.id is null then raise exception 'Ordine non trovato'; end if;
  if not o.indicativo then raise exception 'Questo ordine non ha prodotti a peso'; end if;
  if o.stato not in ('nuovo', 'accettato', 'pronto') then raise exception 'L''ordine è già chiuso'; end if;
  if coalesce(o.pagato, false) then raise exception 'L''ordine è già pagato: per cambiare il totale scrivi al cliente'; end if;
  if jsonb_typeof(p_pesi) <> 'array' then raise exception 'Pesi non validi'; end if;
  rr := o.righe;
  for x in select * from jsonb_array_elements(p_pesi) loop
    i := (x->>'i')::int; g := (x->>'g')::int;
    if i is null or i < 0 or i >= jsonb_array_length(rr) then raise exception 'Riga non valida'; end if;
    r := rr->i;
    if coalesce(r->>'vendita', '') not in ('peso', 'pezzo') then raise exception 'Questa riga non è a peso'; end if;
    if g is null or g < 1 or g > 200000 then raise exception 'Peso non valido'; end if;
    rr := jsonb_set(rr, array[i::text], r || jsonb_build_object('g_vero', g, 'importo_vero', round((r->>'prezzo')::numeric * g / 1000.0, 2)));
  end loop;
  for r in select * from jsonb_array_elements(rr) loop
    sub := sub + coalesce((r->>'importo_vero')::numeric, (r->>'importo')::numeric, (r->>'prezzo')::numeric * (r->>'qta')::int);
  end loop;
  nuovo := round(sub + coalesce(o.spese, 0), 2);
  -- oltre il 15% in più del totale indicativo serve l'ok del cliente prima di pagare
  ok := case when nuovo > coalesce(o.totale_stimato, o.totale) * 1.15 then 'attesa' else 'ok' end;
  update public.ordini set righe = rr, totale = nuovo, pesato = true, peso_ok = ok where id = o.id;
  return json_build_object('totale', nuovo, 'peso_ok', ok, 'stimato', o.totale_stimato);
end $$;
revoke all on function public.pesa_ordine(uuid, jsonb) from public;
grant execute on function public.pesa_ordine(uuid, jsonb) to authenticated;

-- ── il cliente dà l'ok al nuovo totale (dal link segreto dell'ordine) ──
create or replace function public.conferma_peso(p_segreto text)
returns json language plpgsql security definer set search_path = public as $$
declare o record;
begin
  if p_segreto is null or p_segreto !~ '^[0-9a-f]{64}$' then raise exception 'Ordine non trovato'; end if;
  update public.ordini set peso_ok = 'ok' where segreto = p_segreto and peso_ok = 'attesa' returning id, totale into o;
  if o.id is null then raise exception 'Niente da confermare'; end if;
  return json_build_object('totale', o.totale);
end $$;
revoke all on function public.conferma_peso(text) from public;
grant execute on function public.conferma_peso(text) to anon, authenticated;

-- ── pagina dell'ordine del cliente: come ortaly-corriere.sql, più i pesi; il link per pagare arriva solo con il totale definitivo ──
create or replace function public.ordine_cliente(p_segreto text)
returns json language plpgsql stable security definer set search_path = public as $$
declare o record; b record;
begin
  if p_segreto is null or p_segreto !~ '^[0-9a-f]{64}$' then raise exception 'Ordine non trovato'; end if;
  select * into o from public.ordini where segreto = p_segreto;
  if o.id is null then raise exception 'Ordine non trovato'; end if;
  select nome, paese, provincia, consegna_casa, ritiro, spedizione, link_pagamento, indirizzo_ritiro into b from public.botteghe where id = o.bottega;
  return json_build_object('codice', o.codice, 'stato', o.stato, 'righe', o.righe, 'totale', o.totale, 'modo', o.modo,
    'indirizzo', o.indirizzo, 'nota', o.nota, 'creato', o.creato, 'cliente', o.cliente_nome,
    'annullato_da', o.annullato_da, 'motivo_annullo', o.motivo_annullo, 'pagamento', o.pagamento, 'pagato', o.pagato, 'spese', o.spese, 'rimborsato', o.rimborsato, 'corriere', o.corriere, 'tracking', o.tracking,
    'indicativo', o.indicativo, 'totale_stimato', o.totale_stimato, 'pesato', o.pesato, 'peso_ok', o.peso_ok,
    'bottega', json_build_object('id', o.bottega, 'nome', b.nome, 'paese', b.paese, 'provincia', b.provincia,
      'consegna_casa', b.consegna_casa, 'ritiro', b.ritiro, 'spedizione', b.spedizione,
      'indirizzo_ritiro', case when o.modo = 'ritiro' and o.stato <> 'annullato' then b.indirizzo_ritiro end,
      'link_pagamento', case when o.pagamento = 'online' and o.stato in ('accettato', 'pronto', 'consegnato')
                              and (not o.indicativo or (o.pesato and o.peso_ok = 'ok')) then b.link_pagamento end),
    'messaggi', coalesce((select json_agg(json_build_object('id', m.id, 'da', m.da, 'testo', m.testo, 'creato', m.creato) order by m.creato)
                          from public.messaggi m where m.ordine = o.id), '[]'::json),
    'recensione', (select json_build_object('stelle', r.stelle, 'commento', r.commento, 'risposta', r.risposta, 'creata', r.creata)
                   from public.recensioni r where r.ordine = o.id),
    'segnalazioni', coalesce((select json_agg(json_build_object('tipo', s.tipo, 'testo', s.testo, 'risolta', s.risolta, 'creata', s.creata) order by s.creata)
                              from public.segnalazioni s where s.ordine = o.id), '[]'::json));
end $$;
