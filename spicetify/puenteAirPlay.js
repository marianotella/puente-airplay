// NAME: Puente AirPlay
// DESCRIPTION: Botón en la barra de reproducción para mandar Spotify al HomePod vía la app Puente AirPlay.
// Requiere la app Puente AirPlay abierta (escucha en http://127.0.0.1:47811).

(function puenteAirPlay() {
  if (!(Spicetify?.Player?.addEventListener && Spicetify?.Playbar?.Button && Spicetify?.showNotification)) {
    setTimeout(puenteAirPlay, 300);
    return;
  }

  const BASE = "http://127.0.0.1:47811/control";
  const ICON = `<svg role="img" height="16" width="16" aria-hidden="true" viewBox="0 0 16 16" fill="currentColor"><path d="M8 1a7 7 0 0 0-4.95 11.95l.71-.71a6 6 0 1 1 8.48 0l.71.71A7 7 0 0 0 8 1z"/><path d="M8 4a4 4 0 0 0-2.83 6.83l.71-.71a3 3 0 1 1 4.24 0l.71.71A4 4 0 0 0 8 4z"/><path d="M8 9.5 4.25 15h7.5z"/></svg>`;

  let active = false;

  async function call(cmd) {
    try {
      const r = await fetch(`${BASE}/${cmd}?t=${Date.now()}`, { cache: "no-store" });
      return await r.json();
    } catch {
      return null; // app cerrada
    }
  }

  function setActive(v) {
    active = v;
    button.active = v;
    button.label = v ? "Sonando en AirPlay (click para volver a la Mac)" : "Mandar a AirPlay (HomePod)";
    button.element.setAttribute("aria-label", button.label);
    button.element.title = button.label;
    button.element.style.color = v ? "#1ed760" : "";
  }

  // Spicetify ubica los botones con clases CSS que cambian entre versiones de Spotify
  // (en 1.3.11 no encuentra la barra). Lo montamos nosotros junto a botones con
  // data-testid, que son estables, y lo re-montamos si React lo saca.
  function mount() {
    const el = button.element;
    if (document.contains(el)) return;
    const bar = document.querySelector('[data-testid="now-playing-bar"]');
    const anchor = bar?.querySelector('[data-testid="lyrics-button"]') || bar?.querySelector('[data-testid="control-button-queue"]');
    if (!anchor?.parentElement?.parentElement) return;
    el.className = anchor.className;
    el.dataset.testid = "puente-airplay-button";
    el.parentElement?.removeChild(el);
    anchor.parentElement.parentElement.insertBefore(el, anchor.parentElement);
    setActive(active);
  }

  const button = new Spicetify.Playbar.Button(
    "Mandar a AirPlay (HomePod)",
    ICON,
    async () => {
      if (active) {
        await call("stop");
        setActive(false);
        Spicetify.showNotification("Spotify vuelve a sonar en la Mac");
        return;
      }
      const st = await call("start");
      if (!st) {
        Spicetify.showNotification("Abrí la app Puente AirPlay y probá de nuevo", true);
        return;
      }
      if (!st.active) {
        Spicetify.showNotification(st.error || "No se pudo arrancar el puente", true);
        return;
      }
      setActive(true);
      if (!Spicetify.Player.isPlaying()) await call("pause");
      Spicetify.showNotification("Spotify → AirPlay. Si no suena en el HomePod, elegilo en Puente AirPlay.");
    },
    false,
    false
  );
  setInterval(mount, 1000);
  mount();

  // Pausa al instante en el HomePod (sin esperar el buffer de ~2-3 s).
  Spicetify.Player.addEventListener("onplaypause", (e) => {
    if (!active) return;
    const paused = e?.data?.isPaused ?? !Spicetify.Player.isPlaying();
    call(paused ? "pause" : "resume");
  });

  // Mantener el botón sincronizado si la app se cierra o se para desde su ventana.
  setInterval(async () => {
    const st = await call("status");
    const a = !!(st && st.active);
    if (a !== active) setActive(a);
  }, 3000);
})();
