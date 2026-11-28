# LeleTube

Client YouTube non ufficiale per iPhone: niente pubblicità, accesso con il tuo account Google e tasto **Scarica** con tutte le risoluzioni pubblicate (fino a 1080p) o solo audio.

## Scaricare l'app
Ogni push su `main` compila automaticamente un `.ipa` non firmato con GitHub Actions.
Lo trovi nella sezione **Releases** del repository (l'ultima build è in alto).

- **LiveContainer**: apri la pagina Releases da Safari sull'iPhone, scarica `LeleTube.ipa`, poi aprilo con LiveContainer.
- **Sideloadly**: scarica l'`.ipa` sul computer, trascinalo in Sideloadly e installalo con il tuo Apple ID.

## Funzioni
- Home, ricerca con suggerimenti, Shorts, Iscrizioni, canali, playlist
- Accesso Google: iscrizioni, cronologia, "Guarda più tardi", video piaciuti, playlist, mi piace/non mi piace, commenti, iscriviti
- Player nativo: qualità fino a 1080p, velocità, capitoli, Picture-in-Picture, riproduzione in background, mini player, AirPlay
- Download video (360p–1080p) o solo audio, salvataggio in Foto o nell'app File
- Nessuna pubblicità
- Italiano e inglese

## Note
LeleTube è un client non ufficiale e non è affiliato a YouTube o Google. Usa le API interne di YouTube, che possono cambiare senza preavviso.

Librerie open source usate (licenza MIT):
- [b5i/YouTubeKit](https://github.com/b5i/YouTubeKit): API di YouTube (feed, ricerca, account)
- [alexeichhorn/YouTubeKit](https://github.com/alexeichhorn/YouTubeKit): estrazione degli stream, inclusa in `Packages/StreamKit` e rinominata per evitare conflitti di nomi
