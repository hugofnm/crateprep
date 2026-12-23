# CratePrep

App Mac qui prépare une clé USB DJ à partir d'une playlist Apple Music et de tes propres fichiers audio.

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
- L'app ne télécharge pas de musique.

## Développement

```bash
swift test
```

Les tests sur de vrais fichiers audio demandent `ffmpeg`. Pour essayer l'app sans toucher à ses données, définis `CRATEPREP_DATA` sur un dossier vide.

| Dossier | Contenu |
| --- | --- |
| `Sources/CratePrepCore` | Lecture de la playlist, correspondances, tags, rangement |
| `Sources/CratePrep` | Interface SwiftUI et enchaînement des étapes |
