# CratePrep

App Mac qui prépare une clé USB DJ à partir de playlists Apple Music, Deezer ou Spotify et de tes propres fichiers audio.

1. **Import** : colle le lien d'une playlist publique. Aucun compte ni clé d'API nécessaire.
2. **Tri** : l'app repère les morceaux déjà présents sur le Mac ou sur la clé, et liste ceux qui manquent.
3. **Récupération** : elle surveille un dossier (Téléchargements par défaut) et associe chaque nouveau fichier au bon morceau.
4. **Métadonnées** : titre, artiste, album, genre, date, numéro de piste et jaquette, sans réencoder le son.
5. **Rangement** : le fichier va dans le dossier associé à la playlist, sur la clé.

## Installation

Il faut macOS 15 ou plus récent, et Xcode.

```bash
./scripts/build.sh
```

L'app est créée dans `build/CratePrep.app`, à glisser dans Applications.

## Bon à savoir

- **Rien ne bouge avant d'avoir choisi le dossier de la playlist.** Ensuite, les correspondances sûres sont rangées automatiquement.
- Une durée, une version ou un artiste différent place le morceau dans **À vérifier**. On peut aussi glisser un fichier directement sur une ligne.
- Les fichiers du dossier surveillé sont mis à la corbeille après relecture de la copie (désactivable dans les réglages). Ceux qui viennent d'ailleurs sont seulement copiés.
- Si la clé est débranchée, les morceaux attendent son retour.
- Formats : MP3, FLAC, M4A (AAC et ALAC), AIFF et WAV. L'app ne convertit pas : certaines platines ne lisent pas le FLAC.
- **Spotify** ne montre publiquement que les 100 premiers titres d'une playlist. L'app prévient quand il en manque.
- Les morceaux manquants peuvent être cherchés sur Soulseek, à activer dans les réglages.

## Master playlists

Une master playlist réunit plusieurs playlists, même de services différents, dans un seul dossier.

- **Doublon sûr** (même code ISRC, ou même titre, même artiste et même durée à 5 secondes près) : fusionné, un seul fichier.
- **Doute** (autre durée, version longue, titre approchant) : les deux morceaux sont en pause dans l'onglet **Doublons ?** jusqu'à ton choix.
- **Synchroniser** relit toutes les playlists réunies et ajoute les nouveautés, sans oublier tes choix. Un morceau retiré d'une playlist disparaît de la liste, mais son fichier reste sur la clé.

## Développement

```bash
swift test
```

Les tests sur de vrais fichiers audio demandent `ffmpeg`. `CRATEPREP_LIVE=1 swift test --filter LiveTests` lit de vraies playlists en ligne. Pour essayer l'app sans toucher à ses données, définis `CRATEPREP_DATA` sur un dossier vide.

| Dossier | Contenu |
| --- | --- |
| `Sources/CratePrepCore` | Lecture de la playlist, correspondances, tags, rangement |
| `Sources/CratePrep` | Interface SwiftUI et enchaînement des étapes |
