// Tetti solari in zona — l'AI guarda la foto aerea di ogni tetto e dice se ci sono pannelli fotovoltaici.
// Le foto arrivano dal servizio WMS delle ortofoto della Regione Piemonte (o un altro WMS pubblico),
// l'AI è europea (Mistral, Francia). La pagina è /tetti/; il riconoscimento è riservato a chi ha il codice.
//   POST { azione: "livelli", wms }                         → livelli del servizio WMS (per scegliere l'ortofoto)
//   POST { azione: "analizza", wms, livello, tetti: [{ id, bbox: [ovest, sud, est, nord] }] }  → per ogni tetto: pannelli sì/no
// Variabili su Netlify:
//   TETTI_CODICE     il codice d'accesso (lungo) da dare a chi usa la pagina
//   MISTRAL_API_KEY  la chiave di Mistral (console.mistral.ai), solo qui sul server
//   TETTI_MODELLO    facoltativa, modello con la vista (predefinito: pixtral-large-latest)
//   TETTI_AZIENDA    facoltativa: nome dell'azienda che usa la pagina (es. «Giampower»), mostrato in alto e proposto nella lettera
//   POST { azione: "resa", lat, lon }  → { resa }: kWh prodotti in un anno da 1 kWp lì (PVGIS, Commissione europea), per i tetti senza pannelli
//   POST { azione: "config" }  → { azienda } (solo il nome, non serve il codice)
const crypto = require("crypto");

const WMS_PREDEFINITO = "https://geomap.reteunitaria.piemonte.it/mapproxy/service";
const MAX_TETTI = 8;
const json = (statusCode, dati) => ({ statusCode, headers: { "Content-Type": "application/json; charset=utf-8" }, body: JSON.stringify(dati) });

function stessoCodice(a, b) {
  const x = Buffer.from(String(a || "")), y = Buffer.from(String(b || ""));
  return x.length > 0 && x.length === y.length && crypto.timingSafeEqual(x, y);
}

// solo indirizzi https/http pubblici, senza credenziali dentro: il server non deve diventare un «proxy» per altro
function wmsValido(u) {
  try {
    const url = new URL(String(u || WMS_PREDEFINITO));
    if (!/^https?:$/.test(url.protocol) || url.username || url.password) return null;
    if (/^(localhost|127\.|10\.|192\.168\.|169\.254\.|0\.)/.test(url.hostname) || /^172\.(1[6-9]|2\d|3[01])\./.test(url.hostname)) return null;
    url.search = "";
    return url.toString();
  } catch { return null; }
}

// freno contro l'uso a raffica (ogni analisi costa)
const contatori = new Map();
function troppi(chiave, limite, finestra = 10 * 60 * 1000) {
  const ora = Date.now();
  const lista = (contatori.get(chiave) || []).filter((t) => ora - t < finestra);
  if (lista.length >= limite) { contatori.set(chiave, lista); return true; }
  lista.push(ora); contatori.set(chiave, lista);
  return false;
}

// produzione di 1 kWp con inclinazione ottimale, dati solari della Commissione europea (PVGIS, JRC)
async function resaPvgis(lat, lon) {
  lat = Number(lat); lon = Number(lon);
  if (!(lat > 35 && lat < 48 && lon > 6 && lon < 19.5)) return { resa: null };
  try {
    const r = await fetch(`https://re.jrc.ec.europa.eu/api/v5_3/PVcalc?lat=${lat.toFixed(3)}&lon=${lon.toFixed(3)}&peakpower=1&loss=14&optimalangles=1&outputformat=json`, { signal: AbortSignal.timeout(9000) });
    const j = r.ok ? await r.json() : null;
    const e = j && j.outputs && j.outputs.totals && j.outputs.totals.fixed && j.outputs.totals.fixed.E_y;
    return { resa: Number(e) > 0 ? Math.round(e) : null, fonte: "PVGIS" };
  } catch { return { resa: null }; }
}

async function livelli(wms) {
  const r = await fetch(`${wms}?service=WMS&version=1.3.0&request=GetCapabilities`, { signal: AbortSignal.timeout(15000) });
  if (!r.ok) throw new Error(`Il servizio delle foto aeree non risponde (${r.status}).`);
  const xml = await r.text();
  const out = [];
  const re = /<Layer[^>]*>\s*<Name>([^<]+)<\/Name>\s*<Title>([^<]*)<\/Title>/g;
  let m;
  while ((m = re.exec(xml)) && out.length < 200) out.push({ nome: m[1].trim(), titolo: m[2].trim() });
  const vincoli = (xml.match(/<AccessConstraints>([^<]*)<\/AccessConstraints>/) || [])[1] || "";
  return { livelli: out, vincoli: vincoli.trim().slice(0, 300) };
}

// una foto del tetto (con un po' di margine intorno) dal servizio WMS, in JPEG
async function fotoTetto(wms, livello, [o, s, e, n], lato = 320) {
  const mx = (e - o) * 0.25 + 0.00004, my = (n - s) * 0.25 + 0.00003;
  const bbox = [s - my, o - mx, n + my, e + mx].map((x) => x.toFixed(7)).join(","); // WMS 1.3.0 con EPSG:4326: lat,lon
  const url = `${wms}?service=WMS&version=1.3.0&request=GetMap&layers=${encodeURIComponent(livello)}&styles=&crs=EPSG:4326&bbox=${bbox}&width=${lato}&height=${lato}&format=image/jpeg`;
  const r = await fetch(url, { signal: AbortSignal.timeout(15000) });
  const tipo = r.headers.get("content-type") || "";
  if (!r.ok || !/image\//.test(tipo)) throw new Error("foto non disponibile");
  const buf = Buffer.from(await r.arrayBuffer());
  if (buf.length < 800) throw new Error("foto vuota");
  return `data:${tipo.split(";")[0]};base64,${buf.toString("base64")}`;
}

const ISTRUZIONI = `Ricevi delle foto aeree verticali (ortofoto), ognuna centrata su UN edificio. Per ogni foto dimmi se sul tetto dell'edificio al centro ci sono pannelli fotovoltaici o solari termici.
I pannelli fotovoltaici sono rettangoli scuri (blu, neri o grigio scuro), regolari, spesso in file ordinate, con una griglia sottile. Non confonderli con lucernari, ombre, tetti in lamiera scura, finestre da tetto, cortili o auto.
Se NON ci sono pannelli, valuta anche se il tetto centrale sarebbe adatto a un impianto nuovo: abbastanza spazio libero, non tutto in ombra (alberi alti, palazzi vicini), non coperto da impianti, terrazzi o lucernari.
Rispondi SOLO con un JSON: {"risultati":[{"i":0,"pannelli":true,"confidenza":0.9,"copertura":0.3,"adatto":null,"nota":"breve"}]}
- i: il numero della foto, a partire da 0, nello stesso ordine
- pannelli: true se sul tetto centrale ci sono pannelli
- confidenza: da 0 a 1, quanto sei sicuro
- copertura: da 0 a 1, che parte del tetto centrale è coperta da pannelli (0 se non ci sono)
- adatto: solo se pannelli è false; true se il tetto è adatto a un impianto nuovo, false se no (ombra, poco spazio, ingombri); null se ci sono già i pannelli
- nota: massimo 8 parole in italiano (es. «due file sul lato sud», «grande falda libera a sud», «in ombra di alberi», «foto sfocata»)
Se la foto è inutilizzabile metti pannelli false, confidenza 0 e spiega nella nota.`;

async function analizza(wms, livello, tetti) {
  const foto = [];
  for (const t of tetti) {
    try { foto.push({ id: t.id, img: await fotoTetto(wms, livello, t.bbox) }); } catch (e) { foto.push({ id: t.id, errore: e.message }); }
  }
  const buone = foto.filter((f) => f.img);
  const esiti = Object.fromEntries(foto.filter((f) => f.errore).map((f) => [f.id, { pannelli: false, confidenza: 0, copertura: 0, nota: "foto aerea non disponibile" }]));
  if (!buone.length) return esiti;
  const r = await fetch("https://api.mistral.ai/v1/chat/completions", {
    method: "POST",
    headers: { Authorization: `Bearer ${process.env.MISTRAL_API_KEY}`, "Content-Type": "application/json" },
    signal: AbortSignal.timeout(60000),
    body: JSON.stringify({
      model: process.env.TETTI_MODELLO || "pixtral-large-latest",
      temperature: 0,
      max_tokens: 1200,
      response_format: { type: "json_object" },
      messages: [
        { role: "system", content: ISTRUZIONI },
        { role: "user", content: [{ type: "text", text: `Ecco ${buone.length} foto, dalla 0 alla ${buone.length - 1}.` }, ...buone.map((f) => ({ type: "image_url", image_url: f.img }))] },
      ],
    }),
  });
  if (r.status === 401) throw Object.assign(new Error("La chiave di Mistral sul server non è valida."), { stato: 503 });
  if (r.status === 429) throw Object.assign(new Error("Troppe richieste all'AI: riprova tra un minuto."), { stato: 429 });
  if (!r.ok) throw Object.assign(new Error(`L'AI non ha risposto (${r.status}).`), { stato: 502 });
  const j = await r.json();
  let dati = {};
  try { dati = JSON.parse(String(j.choices?.[0]?.message?.content || "{}").replace(/^```(?:json)?|```$/g, "")); } catch { dati = {}; }
  (Array.isArray(dati.risultati) ? dati.risultati : []).forEach((x) => {
    const f = buone[Number(x.i)];
    if (!f) return;
    const n = (v) => Math.max(0, Math.min(1, Number(v) || 0));
    esiti[f.id] = { pannelli: x.pannelli === true, confidenza: n(x.confidenza), copertura: x.pannelli === true ? n(x.copertura) : 0, adatto: x.pannelli === true ? null : x.adatto === false ? false : x.adatto === true ? true : null, nota: String(x.nota || "").slice(0, 80) };
  });
  buone.forEach((f) => { if (!esiti[f.id]) esiti[f.id] = { pannelli: false, confidenza: 0, copertura: 0, nota: "nessuna risposta" }; });
  return esiti;
}

exports.handler = async (event) => {
  if (event.httpMethod !== "POST") return json(405, { errore: "Usa POST." });
  if (/"azione"\s*:\s*"config"/.test(event.body || "")) return json(200, { azienda: String(process.env.TETTI_AZIENDA || "").replace(/[\u0000-\u001f<>]/g, "").trim().slice(0, 60) });
  if (!process.env.TETTI_CODICE) return json(503, { errore: "La pagina non è ancora attiva: manca TETTI_CODICE su Netlify." });
  if (!stessoCodice(event.headers["x-tetti-codice"], process.env.TETTI_CODICE)) return json(401, { errore: "Codice d'accesso sbagliato." });
  let d;
  try { d = JSON.parse(event.body || "{}"); } catch { return json(400, { errore: "Richiesta non leggibile." }); }
  const wms = wmsValido(d.wms);
  if (!wms) return json(400, { errore: "Indirizzo del servizio WMS non valido." });
  try {
    if (d.azione === "livelli") return json(200, await livelli(wms));
    if (d.azione === "resa") return json(200, await resaPvgis(d.lat, d.lon));
    // la foto di un tetto (per l'anteprima con i pannelli nella lettera): stessa inquadratura dell'analisi, più grande
    if (d.azione === "foto") {
      const livello = String(d.livello || "").slice(0, 120), b = Array.isArray(d.bbox) ? d.bbox.map(Number) : [];
      if (!livello || b.length !== 4 || !b.every(Number.isFinite) || !(b[2] > b[0] && b[3] > b[1] && b[2] - b[0] < 0.01 && b[3] - b[1] < 0.01)) return json(400, { errore: "Tetto non valido." });
      if (troppi("foto", 600)) return json(429, { errore: "Troppe foto in poco tempo: riprova tra qualche minuto." });
      try { return json(200, { img: await fotoTetto(wms, livello, b, 640) }); } catch { return json(502, { errore: "Foto aerea non disponibile." }); }
    }
    if (d.azione === "analizza") {
      if (!process.env.MISTRAL_API_KEY) return json(503, { errore: "Manca la chiave dell'AI (MISTRAL_API_KEY) su Netlify." });
      if (troppi("analisi", 300)) return json(429, { errore: "Troppe analisi in poco tempo: riprova tra qualche minuto." });
      const livello = String(d.livello || "").slice(0, 120);
      const tetti = (Array.isArray(d.tetti) ? d.tetti : []).slice(0, MAX_TETTI).filter((t) => t && t.id != null && Array.isArray(t.bbox) && t.bbox.length === 4 && t.bbox.every(Number.isFinite));
      if (!livello || !tetti.length) return json(400, { errore: "Mancano il livello delle foto o i tetti da analizzare." });
      const piccoli = tetti.filter(({ bbox: [o, s, e, n] }) => e > o && n > s && e - o < 0.01 && n - s < 0.01);
      return json(200, { esiti: await analizza(wms, livello, piccoli.map((t) => ({ id: String(t.id).slice(0, 40), bbox: t.bbox.map(Number) }))) });
    }
    return json(400, { errore: "Azione sconosciuta." });
  } catch (e) {
    return json(e.stato || 502, { errore: e.message || "Qualcosa è andato storto." });
  }
};
exports._prova = { wmsValido, stessoCodice };
