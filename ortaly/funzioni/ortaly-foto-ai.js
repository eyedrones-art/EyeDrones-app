// Ortaly — «Fotografa e vendi»: il produttore fa una foto al prodotto e l'AI (Claude) propone nome, categoria,
// come si vende (a confezione, a peso, a pezzo), l'unità e una nota breve. Il prezzo lo scrive sempre il produttore.
// Prima di chiamare l'AI chiede al database se il produttore può ancora usarla oggi (supabase/ortaly-foto-ai.sql, 30 al giorno).
// Variabili su Netlify (sito Ortaly): ANTHROPIC_API_KEY, la chiave creata su console.anthropic.com. Mai in chiaro altrove.
const Anthropic = require("@anthropic-ai/sdk");

const ORTALY_SUPABASE_URL = "https://qqxzqiwxhyyzylmkvdew.supabase.co";
const ORTALY_PUBBLICA = "sb_publishable_0mJhOzqQ8XgCT7T5axuGlw_6Lm5eq6j";
const MAX_FOTO = 3 * 1024 * 1024; // byte dopo la decodifica: il telefono la rimpicciolisce prima
const CAT = ["Verdura", "Frutta", "Uova e latticini", "Formaggi", "Carne e salumi", "Miele e conserve", "Vino e olio", "Pane e farine", "Altro"];

const json = (statusCode, dati) => ({ statusCode, headers: { "Content-Type": "application/json; charset=utf-8" }, body: JSON.stringify(dati) });

const ISTRUZIONI = `Aiuti un piccolo produttore agricolo italiano a mettere in vendita un prodotto su Ortaly, un mercato online di produttori locali.
Ricevi la foto che il produttore ha appena scattato al suo prodotto. Compila la scheda in italiano semplice:
- nome: il nome comune del prodotto, al plurale se si vende sfuso (es. «Arance», «Zucchine», «Miele di castagno»). Al massimo 40 caratteri. Scrivi la varietà solo se si legge su un'etichetta o è inconfondibile; nel dubbio, il nome generico.
- categoria: una sola di quelle permesse.
- vendita: «peso» per frutta e verdura sfusa venduta al kg; «pezzo» per prodotti grandi venduti uno a uno ma pagati a peso (angurie, meloni, zucche, forme di formaggio, salami interi); «confezione» per tutto quello che ha già una confezione o un'unità (vasetti, bottiglie, uova, mazzi, pane, cassette chiuse).
- unita: solo per «confezione», com'è venduto (es. «vasetto», «bottiglia 0,75 l», «6 uova», «mazzo», «pagnotta»). Scrivi pesi o volumi solo se si leggono sull'etichetta. Per «peso» e «pezzo» lascia vuoto.
- nota: al massimo 60 caratteri, solo cose che si vedono nella foto (es. «Mazzi con le foglie», «Vasetto con etichetta artigianale»). Mai scrivere biologico, chilometro zero, provenienza, freschezza, data di raccolta o proprietà per la salute: non si possono vedere da una foto. Se non c'è niente di utile, lascia vuoto.
- riconosciuto: false se nella foto non c'è un prodotto alimentare o agricolo da vendere, o se non si capisce cosa sia.
- avviso: se riconosciuto è false, una frase breve che spiega cosa fare (es. «Non riesco a capire cos'è: rifai la foto più da vicino, con più luce»). Altrimenti vuoto.`;

const SCHEMA = {
  type: "object",
  additionalProperties: false,
  required: ["riconosciuto", "nome", "categoria", "vendita", "unita", "nota", "avviso"],
  properties: {
    riconosciuto: { type: "boolean" },
    nome: { type: "string" },
    categoria: { type: "string", enum: CAT },
    vendita: { type: "string", enum: ["confezione", "peso", "pezzo"] },
    unita: { type: "string" },
    nota: { type: "string" },
    avviso: { type: "string" },
  },
};

const pulito = (t, max) => String(t || "").replace(/[<>"]/g, "").replace(/\s+/g, " ").trim().slice(0, max);

exports.handler = async (event) => {
  if (event.httpMethod !== "POST") return json(405, { errore: "Usa POST." });
  if (!process.env.ANTHROPIC_API_KEY) return json(503, { errore: "La compilazione con la foto non è ancora attiva." });

  const token = String(event.headers.authorization || event.headers.Authorization || "").replace(/^Bearer\s+/i, "");
  if (!token) return json(401, { errore: "Accedi alla tua bottega." });

  let dati;
  try { dati = JSON.parse(event.body || "{}"); } catch { return json(400, { errore: "Richiesta non leggibile." }); }
  const immagine = String(dati.immagine || "").replace(/^data:[^,]*,/, "");
  if (!immagine || !/^[A-Za-z0-9+/=]+$/.test(immagine)) return json(400, { errore: "Manca la foto." });
  if (Buffer.byteLength(immagine, "base64") > MAX_FOTO) return json(413, { errore: "Foto troppo grande." });

  // il database controlla chi è, che abbia una bottega e quante volte l'ha usata oggi
  const r = await fetch(`${ORTALY_SUPABASE_URL}/rest/v1/rpc/usa_foto_ai`, {
    method: "POST", headers: { apikey: ORTALY_PUBBLICA, Authorization: `Bearer ${token}`, "Content-Type": "application/json" }, body: "{}",
  }).catch(() => null);
  if (!r) return json(503, { errore: "Connessione assente, riprova tra poco." });
  if (!r.ok) {
    const e = await r.json().catch(() => ({}));
    if (r.status === 401 || /JWT/i.test(e.message || "")) return json(401, { errore: "Accedi di nuovo alla tua bottega." });
    if (/usa_foto_ai/.test(e.message || "") && /find|exist/i.test(e.message || "")) return json(503, { errore: "La compilazione con la foto non è ancora attiva." });
    return json(429, { errore: e.message || "Non disponibile in questo momento." });
  }

  const client = new Anthropic({ apiKey: process.env.ANTHROPIC_API_KEY });
  try {
    const risposta = await client.beta.messages.create({
      model: "claude-opus-5-5",
      max_tokens: 2000,
      // se l'AI rifiuta per i suoi filtri di sicurezza, il server riprova da solo con un modello di riserva
      betas: ["server-side-fallback-2026-07-01"],
      fallbacks: "default",
      output_config: { effort: "low", format: { type: "json_schema", schema: SCHEMA } },
      system: ISTRUZIONI,
      messages: [{
        role: "user",
        content: [
          { type: "image", source: { type: "base64", media_type: "image/jpeg", data: immagine } },
          { type: "text", text: "Compila la scheda di questo prodotto." },
        ],
      }],
    });
    if (risposta.stop_reason === "refusal") return json(422, { errore: "Non riesco a leggere questa foto: compila a mano." });
    if (risposta.stop_reason === "max_tokens") return json(502, { errore: "Non ci sono riuscito, riprova." });
    const blocco = risposta.content.find((b) => b.type === "text");
    if (!blocco) return json(502, { errore: "Non ci sono riuscito, riprova." });
    const x = JSON.parse(blocco.text);
    const vendita = ["confezione", "peso", "pezzo"].includes(x.vendita) ? x.vendita : "confezione";
    return json(200, {
      riconosciuto: !!x.riconosciuto,
      nome: pulito(x.nome, 50),
      categoria: CAT.includes(x.categoria) ? x.categoria : "Altro",
      vendita,
      unita: vendita === "confezione" ? pulito(x.unita, 30) : "",
      nota: pulito(x.nota, 60),
      avviso: pulito(x.avviso, 160),
    });
  } catch (e) {
    if (e instanceof SyntaxError) return json(502, { errore: "Non ci sono riuscito, riprova." });
    if (e instanceof Anthropic.RateLimitError) return json(429, { errore: "Troppe richieste in questo momento: riprova tra un minuto." });
    if (e instanceof Anthropic.AuthenticationError) return json(503, { errore: "La compilazione con la foto non è ancora attiva." });
    if (e instanceof Anthropic.BadRequestError) return json(400, { errore: "Foto non accettata: riprova con un'altra." });
    if (e instanceof Anthropic.APIError) return json(502, { errore: "Servizio non disponibile, riprova tra poco." });
    return json(500, { errore: "Qualcosa è andato storto, riprova." });
  }
};
