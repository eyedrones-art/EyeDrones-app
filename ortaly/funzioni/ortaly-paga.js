// Ortaly — come si paga un ordine: testo e link per il metodo scelto dal cliente (ortaly-incassi.sql).
// La usano ortaly-avviso.js e ortaly-stato.js. Ortaly non tocca i soldi: il cliente paga direttamente al produttore.
const NOMI = { contanti: "in contanti", pos: "con bancomat o carta (POS)", satispay: "con Satispay", paypal: "con PayPal", carta: "con carta online" };
const HOST = {
  satispay: /^https:\/\/([a-z0-9-]+\.)*satispay\.com(\/[^\s<>"]*)?$/i,
  paypal: /^https:\/\/([a-z0-9-]+\.)*(paypal\.me|paypal\.com)(\/[^\s<>"]*)?$/i,
  carta: /^https:\/\/([a-z0-9-]+\.)*(stripe\.com|sumup\.com|sumup\.link|revolut\.me)(\/[^\s<>"]*)?$/i,
  vecchio: /^https:\/\/([a-z0-9-]+\.)*(stripe\.com|paypal\.me|paypal\.com|sumup\.com|sumup\.link|satispay\.com|revolut\.me)(\/[^\s<>"]*)?$/i,
};
const euro = (n) => Number(n || 0).toLocaleString("it-IT", { minimumFractionDigits: 2, maximumFractionDigits: 2 });

// si può già pagare online? (accettato, e per i prodotti a peso dopo la pesata con l'ok)
function sipuoPagare(o) {
  return o.pagamento === "online" && !o.pagato && ["accettato", "pronto", "consegnato"].includes(o.stato) && (!o.indicativo || (o.pesato && o.peso_ok === "ok"));
}

// { testo, link } — link solo per i metodi online con il link del produttore
function comePagare(o, b) {
  b = b || {};
  const nome = NOMI[o.metodo];
  if (o.pagamento !== "online") return { testo: `Paghi ${nome || ""} al produttore alla consegna o al ritiro.`.replace("Paghi  al", "Paghi al"), link: null };
  if (!sipuoPagare(o)) return { testo: o.indicativo && !o.pesato ? `Paghi ${nome || "online"} quando il produttore ha pesato: ti arriva il totale esatto.` : `Paghi ${nome || "online"} dopo che il produttore accetta.`, link: null };
  const grezzo = o.metodo === "satispay" ? b.link_satispay : o.metodo === "paypal" ? b.link_paypal : o.metodo === "carta" ? b.link_carta : b.link_pagamento;
  let link = grezzo && (HOST[o.metodo] || HOST.vecchio).test(grezzo) ? grezzo : null;
  // PayPal.me: l'importo si scrive nel link
  try { const u = new URL(link); if (/(^|\.)paypal\.me$/i.test(u.hostname) && u.pathname.split("/").filter(Boolean).length === 1) link = link.replace(/\/$/, "") + "/" + Number(o.totale).toFixed(2) + "EUR"; } catch {}
  const poi = o.metodo ? " Poi tocca «Ho pagato» nella pagina dell'ordine: il produttore controlla e conferma." : "";
  if (o.metodo === "satispay") {
    const chi = b.satispay_chi ? ` cerca «${b.satispay_chi}»,` : "";
    return { testo: `Ora puoi pagare ${euro(o.totale)} € con Satispay:${chi} scrivi l'importo e nel messaggio il codice ${o.codice}.${poi}`, link };
  }
  const come = o.metodo === "paypal" ? "con PayPal, dal link del produttore" : o.metodo === "carta" ? "con carta, dal link del produttore" : "con il link del produttore";
  return { testo: `Ora puoi pagare ${euro(o.totale)} € ${come} (nella causale scrivi ${o.codice}).${poi}`, link };
}

module.exports = { comePagare, sipuoPagare, NOMI, handler: async () => ({ statusCode: 404, body: "" }) };
