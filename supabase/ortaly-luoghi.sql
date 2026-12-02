-- ORTALY — posti di ritiro con indirizzo completo (via, CAP, città) e banchi in posti diversi secondo il giorno.
-- • la bottega ha fino a 8 posti di ritiro: la cascina, il mercato del martedì, quello del sabato… ognuno con via, CAP, città, giorni e orari
-- • il cliente sceglie dove ritira; nella pagina dell'ordine trova quell'indirizzo con il tasto «Vai»
-- • la vetrina mostra solo nome del posto, città, giorni e orari: la via la vede chi ha ordinato
-- • consegna a casa e spedizione: l'indirizzo deve avere il CAP
-- Da incollare nel progetto Supabase DI ORTALY, SQL Editor → Run, DOPO ortaly-incassi.sql. Si può rieseguire.

-- ── controllo di un elenco di posti: [{ id, nome, via, cap, citta, giorni: [1..7], orari }] ──
create or replace function public.luoghi_ok(l jsonb) returns boolean language sql immutable as $$
  select l is null or (jsonb_typeof(l) = 'array' and jsonb_array_length(l) between 1 and 8 and not exists (
    select 1 from jsonb_array_elements(l) x where jsonb_typeof(x) <> 'object'
      or coalesce(x->>'id', '') !~ '^[a-z0-9]{1,12}$'
      or char_length(btrim(coalesce(x->>'nome', ''))) not between 2 and 60
      or char_length(btrim(coalesce(x->>'via', ''))) not between 3 and 100
      or coalesce(x->>'cap', '') !~ '^\d{5}$'
      or char_length(btrim(coalesce(x->>'citta', ''))) not between 2 and 60
      or char_length(coalesce(x->>'orari', '')) > 60
      or (x ? 'giorni' and (jsonb_typeof(x->'giorni') <> 'array' or exists (
            select 1 from jsonb_array_elements_text(x->'giorni') g where g !~ '^[1-7]$'))))
    and (select count(distinct x->>'id') from jsonb_array_elements(l) x) = jsonb_array_length(l))
$$;

alter table public.botteghe add column if not exists luoghi jsonb;
alter table public.botteghe drop constraint if exists botteghe_luoghi_ok;
alter table public.botteghe add constraint botteghe_luoghi_ok check (public.luoghi_ok(luoghi));
grant update (luoghi) on public.botteghe to authenticated;
-- chi aveva già scritto l'indirizzo per il ritiro con il CAP (es. «Strada dei Noci 12, 10023 Chieri»): diventa il primo posto
update public.botteghe set luoghi = jsonb_build_array(jsonb_build_object('id', 'l1', 'nome', 'In azienda',
    'via', btrim(regexp_replace(indirizzo_ritiro, '^\s*(.+?)[,\s]+(\d{5})\s+(.+?)\s*$', '\1')),
    'cap', regexp_replace(indirizzo_ritiro, '^\s*(.+?)[,\s]+(\d{5})\s+(.+?)\s*$', '\2'),
    'citta', btrim(regexp_replace(indirizzo_ritiro, '^\s*(.+?)[,\s]+(\d{5})\s+(.+?)\s*$', '\3'))))
where luoghi is null and ritiro is not null and indirizzo_ritiro ~ '^\s*.{3,}[,\s]+\d{5}\s+.{2,}$';

alter table public.ordini add column if not exists luogo jsonb;
grant select (luogo) on public.ordini to authenticated;

-- la vetrina: nome del posto, città, giorni e orari (senza via e CAP). Stesse colonne di prima + luoghi in fondo
create or replace view public.vetrina_botteghe with (security_invoker = false) as
  select id, nome, paese, provincia, tipo, storia, foto, consegna_casa, ritiro, spedizione, bio, creata, pagamento,
         costo_casa, gratis_casa, costo_spedizione, gratis_spedizione, banco_aggiornato, metodi, auto_accetta,
         (select jsonb_agg(jsonb_build_object('id', x->>'id', 'nome', x->>'nome', 'citta', x->>'citta', 'giorni', x->'giorni', 'orari', x->>'orari'))
            from jsonb_array_elements(case when jsonb_typeof(luoghi) = 'array' then luoghi else '[]'::jsonb end) x) as luoghi
  from public.botteghe
  where visibile and (abbonamento = 'attivo' or (abbonamento = 'prova' and prova_fino >= current_date));
grant select on public.vetrina_botteghe to anon, authenticated;

-- ── ordine del cliente: come ortaly-incassi.sql, con il CAP obbligatorio e il posto di ritiro scelto ──
drop function if exists public.ordina(uuid, jsonb, text, text, text, text, text, boolean, text, text);
create or replace function public.ordina(p_bottega uuid, p_righe jsonb, p_nome text, p_email text, p_modo text, p_indirizzo text, p_nota text, p_novita boolean default false, p_pagamento text default 'consegna', p_metodo text default null, p_luogo text default null)
returns json language plpgsql security definer set search_path = public as $$
declare b record; r jsonb; p record; righe jsonb := '[]'::jsonb; tot numeric := 0; q int; o record; recenti int; mancati int; botteghe_mancati int; pag text; bt record; spese numeric := 0;
        g int; imp numeric; variabile boolean := false; met text[]; online text[]; metodo text; stato0 text; luoghi jsonb; luogo jsonb;
begin
  select * into b from public.vetrina_botteghe where id = p_bottega;
  if b.id is null then raise exception 'Questa bottega non riceve ordini in questo momento'; end if;
  if (p_modo = 'casa' and b.consegna_casa is null) or (p_modo = 'ritiro' and b.ritiro is null) or (p_modo = 'spedizione' and b.spedizione is null) or p_modo not in ('casa', 'ritiro', 'spedizione') then
    raise exception 'Questo modo di consegna non è disponibile'; end if;
  if p_modo in ('casa', 'spedizione') and char_length(btrim(coalesce(p_indirizzo, ''))) < 8 then raise exception 'Scrivi l''indirizzo completo'; end if;
  if p_modo in ('casa', 'spedizione') and btrim(p_indirizzo) !~ '(^|\D)\d{5}(\D|$)' then raise exception 'Scrivi anche il CAP (5 cifre)'; end if;
  -- ritiro: il posto scelto dal cliente tra quelli della bottega (il primo se non sceglie)
  if p_modo = 'ritiro' then
    select bo.luoghi into luoghi from public.botteghe bo where bo.id = p_bottega;
    if jsonb_typeof(luoghi) = 'array' and jsonb_array_length(luoghi) > 0 then
      select x into luogo from jsonb_array_elements(luoghi) x where x->>'id' = p_luogo limit 1;
      if luogo is null then luogo := luoghi->0; end if;
    end if;
  end if;
  if jsonb_typeof(p_righe) <> 'array' or jsonb_array_length(p_righe) = 0 or jsonb_array_length(p_righe) > 40 then raise exception 'Il cestino è vuoto'; end if;
  if coalesce(btrim(p_email), '') !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' or char_length(btrim(p_email)) > 120 then raise exception 'Scrivi la tua email: ti avvisiamo lì quando il produttore risponde'; end if;
  select count(*), count(distinct bottega) into mancati, botteghe_mancati from public.ordini
   where (stato = 'non_ritirato' or contestato) and lower(cliente_email) = lower(btrim(p_email)) and creato > now() - interval '12 months';
  if mancati >= 3 or (mancati >= 2 and botteghe_mancati >= 2) then
    raise exception 'Non puoi ordinare: risultano ordini non ritirati o non pagati. Se è un errore scrivi a info@ortaly.it'; end if;
  -- come si paga: il cliente sceglie tra i metodi della bottega; con la spedizione niente contanti né POS
  met := coalesce(b.metodi, array['contanti']);
  if p_modo = 'spedizione' and exists (select 1 from unnest(met) m where m not in ('contanti', 'pos')) then
    met := array(select m from unnest(met) m where m not in ('contanti', 'pos')); end if;
  online := array(select m from unnest(met) m where m in ('satispay', 'paypal', 'carta'));
  metodo := case when p_metodo = any(met) then p_metodo
                 when p_pagamento = 'online' and cardinality(online) > 0 then online[1]
                 else met[1] end;
  if mancati >= 1 and metodo in ('contanti', 'pos') and cardinality(online) > 0 then metodo := online[1]; end if;
  pag := case when metodo in ('contanti', 'pos') then 'consegna' else 'online' end;
  stato0 := case when coalesce(b.auto_accetta, false) then 'accettato' else 'nuovo' end;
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
  insert into public.ordini (bottega, cliente_nome, cliente_email, modo, indirizzo, nota, righe, totale, mancati_precedenti, pagamento, spese, indicativo, totale_stimato, metodo, stato, luogo)
  values (p_bottega, btrim(p_nome), nullif(btrim(coalesce(p_email, '')), ''), p_modo,
          nullif(btrim(coalesce(p_indirizzo, '')), ''), nullif(btrim(coalesce(p_nota, '')), ''), righe, round(tot + spese, 2), mancati, pag, spese,
          variabile, case when variabile then round(tot + spese, 2) end, metodo, stato0, luogo)
  returning id, codice, totale, segreto into o;
  if p_novita then
    insert into public.novita (email, provincia) values (lower(btrim(p_email)), b.provincia)
    on conflict (email) do update set disiscritto = null, consenso = now(), provincia = excluded.provincia;
  end if;
  return json_build_object('id', o.id, 'codice', o.codice, 'totale', o.totale, 'segreto', o.segreto, 'pagamento', pag, 'metodo', metodo,
                           'stato', stato0, 'spese', spese, 'indicativo', variabile, 'luogo', luogo->>'nome');
end $$;
revoke all on function public.ordina(uuid, jsonb, text, text, text, text, text, boolean, text, text, text) from public;
grant execute on function public.ordina(uuid, jsonb, text, text, text, text, text, boolean, text, text, text) to anon, authenticated;

-- ── pagina dell'ordine del cliente: come ortaly-incassi.sql, con l'indirizzo del posto di ritiro scelto ──
create or replace function public.ordine_cliente(p_segreto text)
returns json language plpgsql stable security definer set search_path = public as $$
declare o record; b record; puo boolean; link text;
begin
  if p_segreto is null or p_segreto !~ '^[0-9a-f]{64}$' then raise exception 'Ordine non trovato'; end if;
  select * into o from public.ordini where segreto = p_segreto;
  if o.id is null then raise exception 'Ordine non trovato'; end if;
  select nome, paese, provincia, consegna_casa, ritiro, spedizione, link_pagamento, indirizzo_ritiro, link_satispay, satispay_chi, link_paypal, link_carta
    into b from public.botteghe where id = o.bottega;
  puo := o.pagamento = 'online' and o.stato in ('accettato', 'pronto', 'consegnato') and (not o.indicativo or (o.pesato and o.peso_ok = 'ok'));
  link := case when not puo then null
               when o.metodo = 'satispay' then b.link_satispay
               when o.metodo = 'paypal' then b.link_paypal
               when o.metodo = 'carta' then b.link_carta
               else b.link_pagamento end;
  return json_build_object('codice', o.codice, 'stato', o.stato, 'righe', o.righe, 'totale', o.totale, 'modo', o.modo,
    'indirizzo', o.indirizzo, 'nota', o.nota, 'creato', o.creato, 'cliente', o.cliente_nome,
    'annullato_da', o.annullato_da, 'motivo_annullo', o.motivo_annullo, 'pagamento', o.pagamento, 'pagato', o.pagato, 'spese', o.spese, 'rimborsato', o.rimborsato, 'corriere', o.corriere, 'tracking', o.tracking,
    'indicativo', o.indicativo, 'totale_stimato', o.totale_stimato, 'pesato', o.pesato, 'peso_ok', o.peso_ok,
    'metodo', o.metodo, 'pagato_da', o.pagato_da, 'contestato', o.contestato, 'chiuso_auto', o.chiuso_auto, 'segnalato', o.segnalato,
    'bottega', json_build_object('id', o.bottega, 'nome', b.nome, 'paese', b.paese, 'provincia', b.provincia,
      'consegna_casa', b.consegna_casa, 'ritiro', b.ritiro, 'spedizione', b.spedizione,
      'indirizzo_ritiro', case when o.modo = 'ritiro' and o.stato <> 'annullato' then
                            coalesce(nullif(concat_ws(', ', o.luogo->>'via', btrim(concat_ws(' ', o.luogo->>'cap', o.luogo->>'citta'))), ''), b.indirizzo_ritiro) end,
      'luogo', case when o.modo = 'ritiro' and o.stato <> 'annullato' then o.luogo end,
      'link_pagamento', link,
      'satispay_chi', case when puo and o.metodo = 'satispay' then b.satispay_chi end),
    'messaggi', coalesce((select json_agg(json_build_object('id', m.id, 'da', m.da, 'testo', m.testo, 'creato', m.creato) order by m.creato)
                          from public.messaggi m where m.ordine = o.id), '[]'::json),
    'recensione', (select json_build_object('stelle', r.stelle, 'commento', r.commento, 'risposta', r.risposta, 'creata', r.creata)
                   from public.recensioni r where r.ordine = o.id),
    'segnalazioni', coalesce((select json_agg(json_build_object('tipo', s.tipo, 'testo', s.testo, 'risolta', s.risolta, 'creata', s.creata) order by s.creata)
                              from public.segnalazioni s where s.ordine = o.id), '[]'::json));
end $$;
revoke all on function public.ordine_cliente(text) from public;
grant execute on function public.ordine_cliente(text) to anon, authenticated;
