// Leaflet a volte, se la mappa viene chiusa durante un'animazione di zoom, cerca la posizione di un pezzo
// che non c'è più ed esce l'errore «Cannot read properties of undefined (reading '_leaflet_pos')».
// Se il pezzo non c'è, rispondo «posizione 0,0»: la mappa è già chiusa, non cambia niente per chi usa l'app.
import L from "leaflet";

if (!L.DomUtil.__protetto) {
  const originale = L.DomUtil.getPosition;
  L.DomUtil.getPosition = (el) => (el ? originale(el) : new L.Point(0, 0));
  L.DomUtil.__protetto = true;
}

// Leaflet mette i testi di tooltip e popup dentro la pagina come HTML: i testi scritti dagli utenti (nomi dei campi,
// note, nomi delle zone arrivati da file o da altri) vanno ripuliti, così un nome con dentro del codice resta solo testo.
export const testoSicuro = (t) => String(t ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

export default L;
