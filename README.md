# Puente AirPlay

Mandá **solo Spotify** a un HomePod (o cualquier parlante AirPlay) desde la Mac, como hace la app Música de Apple, sin cambiar la salida de audio de todo el sistema.

> **EN:** A tiny macOS menu bar app that captures only Spotify's audio and plays it on an AirPlay speaker (e.g. HomePod), per-app, like Apple Music does. Includes a Spicetify extension that adds an AirPlay button to Spotify's playbar.

- Un botón de AirPlay dentro de Spotify prende y apaga el envío.
- Pausar en Spotify corta el HomePod al instante.
- El resto de la Mac (videos, notificaciones, llamadas) sigue sonando en los parlantes.
- El ícono de la barra de menú es el selector de altavoces de macOS: click izquierdo para elegir el HomePod, click derecho para el menú.

## Capturas

**El botón de AirPlay en la barra de Spotify** (en verde cuando está enviando):

![Botón de AirPlay en la barra de reproducción de Spotify](docs/spotify-boton.png)

| Click izquierdo en <img src="docs/barra.png" height="22" alt="ícono"> — elegir altavoz | Click derecho — menú de la app |
|---|---|
| ![Lista de altavoces AirPlay](docs/altavoces.png) | ![Menú de Puente AirPlay](docs/menu.png) |

## Por qué hace falta

Spotify en Mac no soporta AirPlay y el HomePod no soporta Spotify Connect. La única opción de fábrica es mandar **todo** el audio de la Mac al HomePod.

Una extensión de Spicetify sola no alcanza: el audio lo reproduce el motor nativo de Spotify, no la interfaz web, así que desde JavaScript no hay forma de elegir AirPlay. Por eso el trabajo pesado lo hace una app nativa chica, y la extensión solo es el control remoto.

## Cómo funciona

```mermaid
flowchart LR
    S[Spotify] -- audio --> T[Core Audio<br/>process tap]
    T -- PCM 48 kHz --> E[Encoder AAC<br/>ADTS]
    E --> H[Servidor HTTP<br/>127.0.0.1:47811]
    H -- stream --> P[AVPlayer]
    P -- AirPlay 2 --> HP[(HomePod)]
    X[Extensión Spicetify<br/>botón en Spotify] -- /control/start, pause… --> H
    M[Ícono de la barra<br/>AVRoutePickerView] -. elige el altavoz .-> P
```

1. **Captura solo Spotify.** Usa los *process taps* de Core Audio (macOS 14.2+) sobre el proceso `com.spotify.client`, con `muteBehavior = .mutedWhenTapped`: mientras el puente está activo, Spotify deja de sonar en la Mac.
2. **Lo codifica a AAC** (256 kbps, frames ADTS) con `AVAudioConverter`.
3. **Lo sirve como una radio por HTTP** en `127.0.0.1:47811/stream.aac`, solo en loopback.
4. **Lo reproduce con `AVPlayer`.** En macOS, `AVRoutePickerView.player` permite mandar el audio de *un* reproductor a AirPlay sin tocar la salida del sistema. Es el mismo mecanismo que usa Música.
5. **La extensión de Spotify** llama a una API local (`/control/start`, `/stop`, `/pause`, `/resume`) para prender y apagar el puente y para pausar al instante.

### El truco de la latencia

`AVPlayer` no arranca un stream en vivo hasta tener unos **5 segundos** cargados. Esa espera depende del tiempo de audio, no de los bytes, y el stream no permite saltar hacia adelante. Eso hacía que pausar en Spotify tardara ~7 s en llegar al HomePod.

La solución: cuando el reproductor se conecta, el servidor le manda de golpe ~5 s de **silencio** ya codificado, así arranca enseguida, y retiene el audio en vivo hasta que al silencio le quedan ~0,6 s. El buffer local queda en ~0,5 s y es estable. Con lo que suma AirPlay, el retraso total es de **2 a 3 s**.

Para que la pausa sea instantánea, la extensión avisa `pause` y la app pausa el `AVPlayer` (AirPlay corta enseguida) y descarta el audio en vivo mientras dura la pausa, para que el retraso no se acumule.

## Requisitos

- macOS **14.2 o posterior**, por los process taps de Core Audio. Probado en macOS 27.
- Apple Silicon. Para Intel, cambiá `-target arm64-apple-macos14.2` en `build.sh`.
- Xcode **Command Line Tools** (`xcode-select --install`). No hace falta Xcode completo.
- Spotify de escritorio.
- [Spicetify](https://spicetify.app) para el botón dentro de Spotify. Es opcional: sin él podés usar el menú de la barra.
- Un parlante AirPlay 2 (HomePod, HomePod mini, AirPort, TV compatibles, etc.).

## Instalación

### 1. La app

```bash
git clone https://github.com/marianotella/puente-airplay.git
cd puente-airplay
./build.sh install
```

Esto compila con `swiftc`, firma ad-hoc, instala en `~/Applications/PuenteAirPlay.app`, la abre y la registra para abrirse al iniciar sesión.

La primera vez que se activa, macOS pide permiso para **capturar audio**. Hay que aceptarlo.

### 2. El botón en Spotify (opcional)

```bash
brew install spicetify-cli
spicetify                       # crea la configuración
cp spicetify/puenteAirPlay.js ~/.config/spicetify/Extensions/
spicetify config extensions puenteAirPlay.js
spicetify backup apply
```

Si `spicetify` dice *Cannot write to Spotify's application files*, andá a **Ajustes del Sistema → Privacidad y seguridad → Gestión de apps**, habilitá la terminal desde la que lo corrés, cerrala del todo (⌘Q) y volvé a intentar.

Cada vez que Spotify se actualiza, el parche se pierde. Se recupera con:

```bash
spicetify backup apply
```

## Uso

1. En Spotify, tocá el **botón de AirPlay** de la barra de reproducción, a la izquierda del de Letras. La primera vez en cada sesión se abre la lista de altavoces: elegí el HomePod.
2. Pausá, reanudá y cambiá de tema normalmente desde Spotify.
3. Tocá el botón de nuevo para volver a escuchar en la Mac.

Desde la barra de menú:

- **Click izquierdo** en el ícono: lista de altavoces AirPlay.
- **Click derecho**: estado, *Enviar Spotify a AirPlay*, *Abrir al iniciar sesión*, *Salir*.

## API de control

Todo por `GET` a `http://127.0.0.1:47811/control/<comando>`, responde JSON con CORS abierto:

| Comando | Qué hace |
|---|---|
| `status` | `{"running":true,"active":…,"paused":…,"error":…}` |
| `start` | Empieza a capturar Spotify y mandarlo a AirPlay |
| `stop` | Corta el puente; Spotify vuelve a sonar en la Mac |
| `pause` / `resume` | Pausa al instante sin acumular retraso |
| `show` | Muestra la ventana de estado |

```bash
curl http://127.0.0.1:47811/control/status
```

## Limitaciones

- **Retraso de 2 a 3 s** entre Spotify y el HomePod. Pausar es instantáneo gracias a la extensión, pero saltar de tema no.
- Al prender el puente se pierden los primeros ~4 s de audio, una sola vez.
- El altavoz se elige una vez por sesión de la app: macOS no expone una API pública para recordarlo.
- La app está firmada ad-hoc. Si la recompilás, puede que macOS vuelva a pedir el permiso de captura de audio.
- Modificar el cliente de Spotify con Spicetify va en contra de los términos de uso de Spotify. Usalo bajo tu responsabilidad.

### Nota sobre Spotify 1.3.11+

En esta versión, `Spicetify.Playbar.Button` (Spicetify 2.46.7) no encuentra la barra porque Spotify cambió los nombres de clases CSS. La extensión monta el botón ella misma junto a `[data-testid="lyrics-button"]`, que es un identificador estable, y lo vuelve a montar si Spotify redibuja la barra.

## Depuración

- Log: `~/Library/Logs/PuenteAirPlay.log`
- Modo diagnóstico, con fuentes de prueba (archivo y tono en vivo) y métricas del buffer:
  ```bash
  open ~/Applications/PuenteAirPlay.app --args --debug
  ```
- Para inspeccionar la interfaz de Spotify, abrilo con `--remote-debugging-port=9222` y conectate por Chrome DevTools Protocol:
  ```bash
  open -a Spotify --args --remote-debugging-port=9222
  ```

## Estructura

```
Sources/main.swift          App completa: tap, encoder, servidor HTTP, AVPlayer, barra de menú, API
spicetify/puenteAirPlay.js  Extensión de Spicetify (botón en Spotify)
Info.plist                  Bundle de la app (LSUIElement, permiso de captura de audio)
build.sh                    Compila sin Xcode; `install` la copia a ~/Applications
```

## Licencia

[MIT](LICENSE)
