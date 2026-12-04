// EyeDrones — «Ponte», il traduttore da tavolo (prototipo).
// Riceve la voce di una delle due persone, capisce in quale delle due lingue parla, traduce nell'altra e la restituisce già parlata.
//   POST /.netlify/functions/ponte?lingue=it,en            corpo = audio (wav dal dispositivo, webm/ogg/mp4 dalla pagina di prova)
//   &formato=pcm  → risposta binaria PCM 24 kHz 16 bit mono, testi nelle intestazioni (per il dispositivo, come il robottino)
//   senza formato → JSON { originale, da, a, traduzione, audio (mp3 in base64) } (per la pagina di prova)
// Chi può usarlo: il dispositivo con l'intestazione x-ponte-segreto, oppure un amministratore entrato in EyeDrones (AI_UTENTI).
// Variabili su Netlify: PONTE_SEGRETO (una parola lunga inventata, la stessa scritta nel programma del dispositivo),
//   ANTHROPIC_API_KEY e OPENAI_API_KEY (già presenti per il robottino), AI_UTENTI (già presente).
const crypto = require("crypto");
const Anthropic = require("@anthropic-ai/sdk");

const SUPABASE_URL = "https://kywmesdqemxqjasixpzq.supabase.co";
const SUPABASE_KEY = "sb_publishable_TuA4NliBCPZ8ggPAfIvF1w_JNd1qQcZ";
const OPENAI = (process.env.OPENAI_BASE_URL || "https://api.openai.com/v1").replace(/\/$/, "");
const MAX_AUDIO = 4 * 1024 * 1024; // circa 2 minuti di voce: basta per un turno di conversazione

// lingue: codice → [nome in italiano, nome nella sua lingua]
const LINGUE = {
  it: ["italiano", "Italiano"], en: ["inglese", "English"], fr: ["francese", "Français"], de: ["tedesco", "Deutsch"],
  es: ["spagnolo", "Español"], pt: ["portoghese", "Português"], nl: ["olandese", "Nederlands"], ro: ["rumeno", "Română"],
  pl: ["polacco", "Polski"], uk: ["ucraino", "Українська"], ru: ["russo", "Русский"], ar: ["arabo", "العربية"],
  zh: ["cinese", "中文"], ja: ["giapponese", "日本語"], hi: ["hindi", "हिन्दी"], sq: ["albanese", "Shqip"],
};

const json = (statusCode, dati) => ({ statusCode, headers: { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" }, body: JSON.stringify(dati) });
const intestazione = (s) => encodeURIComponent(String(s || "").slice(0, 400));
function stessoSegreto(a, b) {
  const x = Buffer.from(String(a || "")), y = Buffer.from(String(b || ""));
  return x.length > 0 && x.length === y.length && crypto.timingSafeEqual(x, y);
}
async function amministratore(token) {
  if (!token) return false;
  const r = await fetch(`${SUPABASE_URL}/auth/v1/user`, { headers: { apikey: SUPABASE_KEY, Authorization: `Bearer ${token}` }, signal: AbortSignal.timeout(4000) }).catch(() => null);
  if (!r || !r.ok) return false;
  const u = await r.json().catch(() => ({}));
  const ammessi = String(process.env.AI_UTENTI || "").toLowerCase().split(",").map((x) => x.trim()).filter(Boolean);
  return !!u.email && ammessi.includes(String(u.email).toLowerCase());
}

// ——— voce → testo (lingua riconosciuta da sola) ———
const ESTENSIONI = { "audio/wav": "wav", "audio/x-wav": "wav", "audio/webm": "webm", "audio/ogg": "ogg", "audio/mp4": "mp4", "audio/mpeg": "mp3", "audio/aac": "m4a" };
async function trascrivi(audio, tipo, coppia) {
  const est = ESTENSIONI[tipo] || "wav";
  const fd = new FormData();
  fd.append("file", new Blob([audio], { type: tipo || "audio/wav" }), `voce.${est}`);
  fd.append("model", "gpt-4o-mini-transcribe");
  fd.append("prompt", `Conversazione tra due persone, una parla ${LINGUE[coppia[0]][0]} e l'altra ${LINGUE[coppia[1]][0]}. Al mercato, in negozio, in un B&B o al ristorante.`);
  const r = await fetch(`${OPENAI}/audio/transcriptions`, { method: "POST", headers: { Authorization: `Bearer ${process.env.OPENAI_API_KEY}` }, body: fd, signal: AbortSignal.timeout(10000) });
  if (!r.ok) throw new Error("trascrizione " + r.status + " " + (await r.text().catch(() => "")).slice(0, 200));
  return String((await r.json()).text || "").replace(/\s+/g, " ").trim();
}

// ——— traduzione: quale delle due lingue ha parlato e cosa vuol dire nell'altra ———
const ISTRUZIONI = `Sei l'interprete di «Ponte», un piccolo traduttore appoggiato sul tavolo tra due persone che non parlano la stessa lingua: per esempio un produttore al mercato e un turista, un gestore di B&B e un ospite, un cameriere e un cliente.
Ricevi la trascrizione di quello che una delle due persone ha appena detto. Le due lingue della conversazione sono indicate.
- Capisci in quale delle due lingue è la frase («da») e traducila nell'altra («a»). Se è mescolata, scegli la lingua prevalente.
- Traduci il senso in modo naturale e parlato, come farebbe un interprete umano gentile: frasi brevi, registro cortese, niente spiegazioni, niente note, niente virgolette.
- Prezzi, numeri, quantità, orari e nomi propri vanno tradotti esattamente (per esempio «tre euro e cinquanta al chilo»).
- La trascrizione può avere errori di riconoscimento: correggili seguendo il senso.
- Se la trascrizione è vuota, è solo rumore o non ha senso, metti «capito» a false e lascia vuota la traduzione.`;
const SCHEMA = {
  type: "object", additionalProperties: false, required: ["capito", "da", "traduzione"],
  properties: { capito: { type: "boolean" }, da: { type: "string" }, traduzione: { type: "string" } },
};
async function traduci(testo, coppia) {
  const client = new Anthropic();
  const r = await client.beta.messages.create({
    model: "claude-opus-5-5",
    max_tokens: 2000,
    // se l'AI rifiuta per i suoi filtri di sicurezza, il server riprova da solo con un modello di riserva
    betas: ["server-side-fallback-2026-07-01"],
    fallbacks: "default",
    output_config: { effort: "low", format: { type: "json_schema", schema: { ...SCHEMA, properties: { ...SCHEMA.properties, da: { type: "string", enum: coppia } } } } },
    system: ISTRUZIONI,
    messages: [{ role: "user", content: `Lingue della conversazione: ${coppia.map((c) => `${c} (${LINGUE[c][0]})`).join(" e ")}.\nTrascrizione: ${testo}` }],
  });
  if (r.stop_reason === "refusal") return { capito: false };
  const blocco = (r.content || []).find((b) => b.type === "text");
  if (!blocco) return { capito: false };
  const x = JSON.parse(blocco.text);
  const da = coppia.includes(x.da) ? x.da : coppia[0];
  return { capito: !!x.capito && !!String(x.traduzione || "").trim(), da, a: da === coppia[0] ? coppia[1] : coppia[0], traduzione: String(x.traduzione || "").replace(/\s+/g, " ").trim().slice(0, 800) };
}

// ——— testo → voce ———
async function parla(frase, lingua, formato) {
  const r = await fetch(`${OPENAI}/audio/speech`, {
    method: "POST",
    headers: { Authorization: `Bearer ${process.env.OPENAI_API_KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify({
      model: "gpt-4o-mini-tts", voice: "sage", input: frase, response_format: formato,
      instructions: `Parla in ${LINGUE[lingua][0]} con pronuncia madrelingua. Voce calda, chiara e gentile, ritmo calmo, come un interprete discreto.`,
    }),
    signal: AbortSignal.timeout(12000),
  });
  if (!r.ok) throw new Error("voce " + r.status + " " + (await r.text().catch(() => "")).slice(0, 200));
  return Buffer.from(await r.arrayBuffer());
}

exports.handler = async (event) => {
  if (event.httpMethod !== "POST") return json(405, { errore: "Usa POST." });
  if (!process.env.ANTHROPIC_API_KEY || !process.env.OPENAI_API_KEY) return json(503, { errore: "Mancano ANTHROPIC_API_KEY o OPENAI_API_KEY su Netlify." });

  const h = event.headers || {};
  const dispositivo = stessoSegreto(h["x-ponte-segreto"], process.env.PONTE_SEGRETO);
  if (!dispositivo) {
    const token = String(h.authorization || h.Authorization || "").replace(/^Bearer\s+/i, "");
    if (!(await amministratore(token))) return json(401, { errore: "Per ora Ponte è in prova: entra in EyeDrones con un account amministratore." });
  }

  const q = event.queryStringParameters || {};
  const coppia = String(q.lingue || "it,en").toLowerCase().split(",").map((x) => x.trim()).filter((x) => LINGUE[x]).slice(0, 2);
  if (coppia.length !== 2 || coppia[0] === coppia[1]) return json(400, { errore: "Scegli due lingue diverse." });
  const pcm = q.formato === "pcm";

  const audio = Buffer.from(event.body || "", event.isBase64Encoded ? "base64" : "binary");
  if (audio.length < 3000) return json(422, { errore: "Non ho sentito niente: parla più vicino." });
  if (audio.length > MAX_AUDIO) return json(413, { errore: "Turno troppo lungo: fai frasi più brevi." });
  const tipo = String(h["content-type"] || h["Content-Type"] || "audio/wav").split(";")[0].trim().toLowerCase();

  try {
    const t0 = Date.now();
    const originale = await trascrivi(audio, tipo, coppia);
    const t1 = Date.now();
    const x = originale ? await traduci(originale, coppia) : { capito: false };
    const t2 = Date.now();
    if (!x.capito) return json(422, { errore: "Non ho capito: puoi ripetere?", originale });
    const voce = await parla(x.traduzione, x.a, pcm ? "pcm" : "mp3");
    const tempi = `${t1 - t0},${t2 - t1},${Date.now() - t2}`; // millisecondi: ascolto, traduzione, voce
    if (pcm) {
      return {
        statusCode: 200,
        headers: { "Content-Type": "application/octet-stream", "Cache-Control": "no-store", "X-Da": x.da, "X-A": x.a, "X-Originale": intestazione(originale), "X-Traduzione": intestazione(x.traduzione), "X-Tempi": tempi },
        body: voce.toString("base64"),
        isBase64Encoded: true,
      };
    }
    return json(200, { originale, da: x.da, a: x.a, traduzione: x.traduzione, audio: voce.toString("base64"), tempi });
  } catch (e) {
    console.error("ponte:", e.message);
    if (e instanceof Anthropic.RateLimitError) return json(429, { errore: "Troppe richieste: riprova tra un attimo." });
    if (e instanceof Anthropic.AuthenticationError) return json(503, { errore: "La chiave dell'AI sul server non è valida." });
    if (e instanceof Anthropic.APIError) return json(502, { errore: "Traduzione non disponibile, riprova." });
    return json(502, { errore: "Ponte non riesce a tradurre adesso, riprova." });
  }
};
