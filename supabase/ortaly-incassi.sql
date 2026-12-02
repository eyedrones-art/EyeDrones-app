-- ORTALY — incassi senza perdere tempo: più metodi di pagamento, scelta del cliente, ordini accettati da soli, «Ho pagato» del cliente,
-- consegna con un tocco (contanti e POS = pagato) e chiusura automatica degli ordini dimenticati.
-- • il produttore spunta i metodi che accetta: contanti, POS, Satispay, PayPal, link carta (Stripe, SumUp, Revolut) — più di uno insieme
-- • il cliente sceglie il metodo quando ordina; chi non ha ritirato un ordine in passato paga online, se il produttore lo accetta
-- • «Accetta gli ordini da solo»: l'ordine parte già accettato, il produttore deve solo prepararlo
-- • il cliente che paga online tocca «Ho pagato»: l'ordine diventa «da controllare» (non pagato); il produttore controlla nella sua app
--   quando consegna e tocca «Arrivato» o «Non mi è arrivato». Un pagamento non arrivato conta come un ordine non ritirato
-- • «Consegnato» con contanti o POS segna anche pagato
-- • gli ordini accettati o pronti (non spediti) si chiudono da soli dopo 3 giorni; «Non si è presentato» resta possibile per 7 giorni
-- Da incollare nel progetto Supabase DI ORTALY, SQL Editor → Run, DOPO ortaly-pesi.sql. Si può rieseguire.

-- ── la bottega: metodi accettati e un link per metodo ──
alter table public.botteghe add column if not exists metodi text[];
alter table public.botteghe drop constraint if exists botteghe_metodi_ok;
alter table public.botteghe add constraint botteghe_metodi_ok check (metodi is null or (cardinality(metodi) between 1 and 5
  and metodi <@ array['contanti', 'pos', 'satispay', 'paypal', 'carta']::text[]));
alter table public.botteghe add column if not exists link_satispay text check (link_satispay is null or (char_length(link_satispay) <= 300
  and link_satispay ~* '^https://([a-z0-9-]+\.)*satispay\.com(/[^\s<>"]*)?$'));
-- chi ha Satispay personale e nessun link: il nome o il numero con cui il cliente lo trova nell'app
alter table public.botteghe add column if not exists satispay_chi text check (satispay_chi is null or char_length(btrim(satispay_chi)) between 3 and 60);
alter table public.botteghe add column if not exists link_paypal text check (link_paypal is null or (char_length(link_paypal) <= 300
  and link_paypal ~* '^https://([a-z0-9-]+\.)*(paypal\.me|paypal\.com)(/[^\s<>"]*)?$'));
alter table public.botteghe add column if not exists link_carta text check (link_carta is null or (char_length(link_carta) <= 300
  and link_carta ~* '^https://([a-z0-9-]+\.)*(stripe\.com|sumup\.com|sumup\.link|revolut\.me)(/[^\s<>"]*)?$'));
alter table public.botteghe add column if not exists auto_accetta boolean not null default false;

-- le botteghe di prima: metodi e link ricavati da «come ti pagano» e dal link unico
update public.botteghe set
  link_satispay = coalesce(link_satispay, case when link_pagamento ~* '^https://([a-z0-9-]+\.)*satispay\.com' then link_pagamento end),
  link_paypal   = coalesce(link_paypal,   case when link_pagamento ~* '^https://([a-z0-9-]+\.)*(paypal\.me|paypal\.com)' then link_pagamento end),
  link_carta    = coalesce(link_carta,    case when link_pagamento ~* '^https://([a-z0-9-]+\.)*(stripe\.com|sumup\.com|sumup\.link|revolut\.me)' then link_pagamento end)
where link_pagamento is not null;
update public.botteghe set metodi = array_remove(array[
    case when pagamento in ('consegna', 'entrambi') then 'contanti' end,
    case when pagamento <> 'consegna' and link_satispay is not null then 'satispay' end,
    case when pagamento <> 'consegna' and link_paypal is not null then 'paypal' end,
    case when pagamento <> 'consegna' and link_carta is not null then 'carta' end], null)
where metodi is null;
update public.botteghe set metodi = array['contanti'] where metodi is null or cardinality(metodi) = 0;

-- ogni metodo online ha il suo link (per Satispay basta il nome o il numero)
alter table public.botteghe drop constraint if exists botteghe_metodi_link;
alter table public.botteghe add constraint botteghe_metodi_link check (metodi is null or (
  (not 'satispay' = any(metodi) or link_satispay is not null or satispay_chi is not null)
  and (not 'paypal' = any(metodi) or link_paypal is not null)
  and (not 'carta' = any(metodi) or link_carta is not null)));
-- la regola di prima (online = serve il link unico) ora vale solo per chi non ha ancora i metodi: Satispay può avere solo il nome
alter table public.botteghe drop constraint if exists botteghe_pagamento_link;
alter table public.botteghe add constraint botteghe_pagamento_link check (pagamento = 'consegna' or link_pagamento is not null or metodi is not null);
grant update (metodi, link_satispay, satispay_chi, link_paypal, link_carta, auto_accetta) on public.botteghe to authenticated;

-- la vetrina mostra i metodi (i link no: arrivano solo a chi ha ordinato). Stesse colonne di prima + metodi e auto_accetta in fondo
create or replace view public.vetrina_botteghe with (security_invoker = false) as
  select id, nome, paese, provincia, tipo, storia, foto, consegna_casa, ritiro, spedizione, bio, creata, pagamento,
         costo_casa, gratis_casa, costo_spedizione, gratis_spedizione, banco_aggiornato, metodi, auto_accetta
  from public.botteghe
  where visibile and (abbonamento = 'attivo' or (abbonamento = 'prova' and prova_fino >= current_date));
grant select on public.vetrina_botteghe to anon, authenticated;

-- ── l'ordine: metodo scelto, chi ha segnato il pagamento, chiuso in automatico ──
alter table public.ordini add column if not exists metodo text check (metodo is null or metodo in ('contanti', 'pos', 'satispay', 'paypal', 'carta'));
alter table public.ordini add column if not exists pagato_da text check (pagato_da is null or pagato_da in ('cliente', 'produttore', 'consegna'));
alter table public.ordini add column if not exists pagato_il timestamptz;
alter table public.ordini add column if not exists contestato boolean not null default false;
alter table public.ordini add column if not exists segnalato timestamptz;
alter table public.ordini add column if not exists chiuso_auto boolean not null default false;
alter table public.ordini add column if not exists cambiato timestamptz not null default now();
grant select (metodo, pagato_da, pagato_il, contestato, chiuso_auto, cambiato, segnalato) on public.ordini to authenticated;

-- regole automatiche su ogni cambio dell'ordine
create or replace function public.ordini_incasso() returns trigger language plpgsql set search_path = public as $$
begin
  if new.stato is distinct from old.stato then
    new.cambiato := now();
    if tg_op = 'UPDATE' and new.stato <> 'consegnato' then new.chiuso_auto := false; end if;
  end if;
  -- consegnato con contanti o POS: i soldi li ha già presi, è pagato
  if new.stato = 'consegnato' and old.stato <> 'consegnato' and new.metodo in ('contanti', 'pos') and not new.pagato then
    new.pagato := true; new.pagato_da := 'consegna';
  end if;
  -- non si è presentato dopo una chiusura automatica: il pagamento in contanti non c'è stato
  if new.stato = 'non_ritirato' and old.pagato_da = 'consegna' then
    new.pagato := false; new.pagato_da := null;
  end if;
  if new.pagato and not old.pagato then
    if new.pagato_da is not distinct from old.pagato_da or new.pagato_da is null then new.pagato_da := 'produttore'; end if;
    new.pagato_il := now();
    if new.pagato_da = 'produttore' then new.contestato := false; end if;
    new.segnalato := null;
  elsif old.pagato and not new.pagato then
    -- il produttore toglie il pagato segnato dal cliente: «non mi è arrivato»
    if old.pagato_da = 'cliente' then new.contestato := true; end if;
    new.pagato_da := null; new.pagato_il := null;
  end if;
  return new;
end $$;
drop trigger if exists ordini_incasso on public.ordini;
create trigger ordini_incasso before update on public.ordini for each row execute function public.ordini_incasso();

-- ── ordine del cliente: come ortaly-pesi.sql, con il metodo scelto e l'accettazione automatica ──
drop function if exists public.ordina(uuid, jsonb, text, text, text, text, text, boolean, text);
create or replace function public.ordina(p_bottega uuid, p_righe jsonb, p_nome text, p_email text, p_modo text, p_indirizzo text, p_nota text, p_novita boolean default false, p_pagamento text default 'consegna', p_metodo text default null)
returns json language plpgsql security definer set search_path = public as $$
declare b record; r jsonb; p record; righe jsonb := '[]'::jsonb; tot numeric := 0; q int; o record; recenti int; mancati int; botteghe_mancati int; pag text; bt record; spese numeric := 0;
        g int; imp numeric; variabile boolean := false; met text[]; online text[]; metodo text; stato0 text;
begin
  select * into b from public.vetrina_botteghe where id = p_bottega;
  if b.id is null then raise exception 'Questa bottega non riceve ordini in questo momento'; end if;
  if (p_modo = 'casa' and b.consegna_casa is null) or (p_modo = 'ritiro' and b.ritiro is null) or (p_modo = 'spedizione' and b.spedizione is null) or p_modo not in ('casa', 'ritiro', 'spedizione') then
    raise exception 'Questo modo di consegna non è disponibile'; end if;
  if p_modo in ('casa', 'spedizione') and char_length(btrim(coalesce(p_indirizzo, ''))) < 8 then raise exception 'Scrivi l''indirizzo completo'; end if;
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
  insert into public.ordini (bottega, cliente_nome, cliente_email, modo, indirizzo, nota, righe, totale, mancati_precedenti, pagamento, spese, indicativo, totale_stimato, metodo, stato)
  values (p_bottega, btrim(p_nome), nullif(btrim(coalesce(p_email, '')), ''), p_modo,
          nullif(btrim(coalesce(p_indirizzo, '')), ''), nullif(btrim(coalesce(p_nota, '')), ''), righe, round(tot + spese, 2), mancati, pag, spese,
          variabile, case when variabile then round(tot + spese, 2) end, metodo, stato0)
  returning id, codice, totale, segreto into o;
  if p_novita then
    insert into public.novita (email, provincia) values (lower(btrim(p_email)), b.provincia)
    on conflict (email) do update set disiscritto = null, consenso = now(), provincia = excluded.provincia;
  end if;
  return json_build_object('id', o.id, 'codice', o.codice, 'totale', o.totale, 'segreto', o.segreto, 'pagamento', pag, 'metodo', metodo,
                           'stato', stato0, 'spese', spese, 'indicativo', variabile);
end $$;
revoke all on function public.ordina(uuid, jsonb, text, text, text, text, text, boolean, text, text) from public;
grant execute on function public.ordina(uuid, jsonb, text, text, text, text, text, boolean, text, text) to anon, authenticated;

-- ── il cliente tocca «Ho pagato» (dal link segreto dell'ordine): l'ordine diventa «da controllare», non pagato ──
create or replace function public.ho_pagato(p_segreto text)
returns json language plpgsql security definer set search_path = public as $$
declare o record;
begin
  if p_segreto is null or p_segreto !~ '^[0-9a-f]{64}$' then raise exception 'Ordine non trovato'; end if;
  select * into o from public.ordini where segreto = p_segreto;
  if o.id is null then raise exception 'Ordine non trovato'; end if;
  if o.pagamento <> 'online' then raise exception 'Questo ordine si paga alla consegna'; end if;
  if o.pagato then return json_build_object('pagato', true); end if;
  if o.stato not in ('accettato', 'pronto', 'consegnato') then raise exception 'Aspetta che il produttore accetti l''ordine'; end if;
  if o.indicativo and not (o.pesato and o.peso_ok = 'ok') then raise exception 'Aspetta il totale esatto dopo la pesata'; end if;
  update public.ordini set segnalato = now() where id = o.id;
  return json_build_object('segnalato', true);
end $$;
revoke all on function public.ho_pagato(text) from public;
grant execute on function public.ho_pagato(text) to anon, authenticated;

-- ── il produttore controlla nella sua app: i soldi non sono arrivati ──
-- (se sono arrivati basta segnare pagato: lo fa il tocco «Arrivato»)
create or replace function public.pagamento_non_arrivato(p_ordine uuid)
returns json language plpgsql security definer set search_path = public as $$
declare o record;
begin
  select ord.* into o from public.ordini ord join public.botteghe bo on bo.id = ord.bottega
   where ord.id = p_ordine and bo.utente = auth.uid();
  if o.id is null then raise exception 'Ordine non trovato'; end if;
  if o.pagamento <> 'online' then raise exception 'Questo ordine si paga alla consegna'; end if;
  update public.ordini set pagato = false, segnalato = null, contestato = true where id = o.id;
  return json_build_object('contestato', true);
end $$;
revoke all on function public.pagamento_non_arrivato(uuid) from public;
grant execute on function public.pagamento_non_arrivato(uuid) to authenticated;

-- ── chiusura automatica: la chiama la pagina del produttore quando carica gli ordini ──
-- accettati o pronti da più di 3 giorni (non spediti) diventano consegnati; con contanti o POS anche pagati
create or replace function public.chiudi_ordini_miei()
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update public.ordini ord set stato = 'consegnato', chiuso_auto = true
   from public.botteghe bo
   where bo.id = ord.bottega and bo.utente = auth.uid()
     and ord.stato in ('accettato', 'pronto') and ord.modo <> 'spedizione'
     and ord.cambiato < now() - interval '3 days' and ord.creato < now() - interval '3 days';
  get diagnostics n = row_count;
  -- anche lo stato «avvisato»: al cliente non arriva un'email per la chiusura automatica
  update public.ordini ord set stato_avvisato = 'consegnato'
   from public.botteghe bo
   where bo.id = ord.bottega and bo.utente = auth.uid() and ord.chiuso_auto and ord.stato = 'consegnato' and ord.stato_avvisato <> 'consegnato';
  return n;
end $$;
revoke all on function public.chiudi_ordini_miei() from public;
grant execute on function public.chiudi_ordini_miei() to authenticated;

-- ── pagina dell'ordine del cliente: come ortaly-pesi.sql, più il metodo e il suo link (solo quando si può pagare) ──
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
      'indirizzo_ritiro', case when o.modo = 'ritiro' and o.stato <> 'annullato' then b.indirizzo_ritiro end,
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
