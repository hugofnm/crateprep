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

L'app est créée dans `build/CratePrep.app`, à glisser dans Applications. Avec un certificat « Apple Development » dans le trousseau, macOS garde l'autorisation d'accès à la clé d'une version à l'autre.

## Bon à savoir

- **Rien ne bouge avant d'avoir choisi le dossier de la playlist.** Ensuite, les correspondances sûres sont rangées automatiquement.
- Une durée, une version ou un artiste différent place le morceau dans **À vérifier**. On peut aussi glisser un fichier directement sur une ligne.
- Les fichiers du dossier surveillé sont mis à la corbeille après relecture de la copie (désactivable dans les réglages). Ceux qui viennent d'ailleurs sont seulement copiés.
- **Liste noire** : un morceau qu'on y met n'est plus téléchargé ni rangé, dans aucune playlist, même s'il vient d'un autre service. On peut aussi le refuser dans une seule playlist. Un fichier déjà sur la clé y reste.
- Un morceau commun à plusieurs playlists n'est rangé que dans l'une d'elles (désactivable dans les réglages). **Ranger ici aussi** fait une exception.
- **Clé débranchée** : la playlist passe hors ligne. On peut toujours chercher, télécharger et vérifier ; les morceaux sont rangés au retour de la clé. Le reste (synchronisation, dossier, sources, doublons, remplacement) est grisé.
- Une petite onde à côté du titre signale un fichier sans perte.
- Clic droit sur un morceau : écouter un extrait, le remplacer par un autre fichier, ou le refaire. L'ancien fichier part à la corbeille.
- **Versions longues**, en haut d'une playlist, cherche d'abord la version « extended » de chaque morceau, puis la version normale.
- **Annuler** : Édition > Revenir sur… (⌥⌘Z) défait un remplacement, un refus ou une mise en liste noire, tant que l'app reste ouverte.
- Les playlists sont synchronisées à l'ouverture de l'app (désactivable dans les réglages).
- La place à prévoir pour les morceaux manquants est estimée en haut de chaque playlist.
- Formats : MP3, FLAC, M4A (AAC et ALAC), AIFF et WAV. Tes propres fichiers ne sont jamais convertis : certaines platines ne lisent pas le FLAC.
- **Spotify** ne montre publiquement que les 100 premiers titres d'une playlist. L'app prévient quand il en manque.
- Les morceaux manquants peuvent être cherchés sur Soulseek, à activer dans les réglages.

## Soulseek

- **Téléchargements**, dans la barre latérale, montre l'avancement, la vitesse et un journal des échecs.
- Les réglages limitent les recherches et téléchargements simultanés, avec une pause entre deux lancements. Si un utilisateur refuse ou ne répond pas, le suivant est essayé.
- Si personne n'a le format préféré, un équivalent est téléchargé puis converti : FLAC, WAV et AIFF entre eux, MP3 et AAC entre eux. Créer un MP3 demande `lame` ou `ffmpeg` (`brew install lame`).
- Un fichier dont le nom annonce une autre version (remix, live, instrumental…) n'est jamais pris automatiquement. La recherche manuelle le montre quand même.
- **Faux « sans perte »** : un MP3 réenregistré en FLAC, AIFF ou WAV se reconnaît à ses aigus coupés net. Un autre utilisateur est alors essayé ; si personne n'a mieux, le fichier passe dans **À vérifier**. Un AAC à 256 kbps, lui, est indétectable.
- Répondre **Non** à un faux « sans perte » bloque l'utilisateur qui l'a envoyé (désactivable dans les réglages).
- La file de téléchargement est gardée quand on quitte l'app. Les introuvables sont cherchés à nouveau chaque jour, si l'app est ouverte.
- Un clic droit sur un téléchargement ou un résultat bloque son utilisateur. Les réglages permettent de le débloquer.
- Les téléchargements sans perte sont ramenés à 16 bits et 48 kHz au plus, lisibles sur toutes les platines. Les réglages permettent de garder 24 bits ou la qualité d'origine.
- **Recherche manuelle** (la loupe) montre tous les fichiers trouvés, avec ce qui cloche pour chacun. Celui que tu choisis est rangé sans autre question.
- Les fichiers arrivent dans un dossier cache, puis sont rangés et effacés du Mac. Les restes de téléchargements ratés ou refusés sont effacés aussi.
- Beaucoup d'utilisateurs n'envoient rien à qui ne partage rien. CratePrep partage donc un **dossier tampon**, rempli de clics de métronome générés sur place. Tout ce qu'on y ajoute est public ; on peut le désactiver.

## Clé USB

- **Espace** : une barre montre ce que prennent chaque playlist, les autres musiques, rekordbox, la corbeille et le reste.
- **Prête à jouer ?** liste ce qu'il reste à régler. **Tout vérifier et sauvegarder** contrôle les nouveaux fichiers et met la sauvegarde à jour, **Éjecter** libère la clé.
- **Renommer** ne touche pas aux fichiers : playlists et sauvegardes suivent.
- **Formater** efface tout le disque et le prépare en FAT32 avec une table MBR, puis recrée les dossiers des playlists et peut y remettre la sauvegarde. Il faut retaper le nom de la clé, et c'est irréversible.
- **Restaurer** recopie une sauvegarde sur une autre clé ; les playlists l'utilisent ensuite.
- **Sauvegardes** : toute la clé est copiée vers un dossier du Mac, un partage réseau ou une deuxième clé, à l'ouverture de l'app, au branchement de la clé et après chaque rangement. Rien ne tourne quand l'app est fermée.
- La copie va dans un seul sens et ne supprime rien : ce qui a disparu de la clé va dans « Fichiers retirés ». Si beaucoup de fichiers disparaissent d'un coup, rien n'est retiré sans ton accord.
- **Tout contrôler** repère les fichiers abîmés, les jaquettes manquantes, les faux « sans perte » et les longs silences au début ou à la fin. Un MP3 coupé peut passer inaperçu.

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
