# Pellicule

Appareil photo Android avec filtres en direct, dans l'esprit de Retrica.

- 17 filtres appliqués en temps réel sur l'aperçu (par le GPU), puis à l'identique sur la photo
- Glisser à gauche ou à droite sur l'image pour changer de filtre, bouton « Hasard »
- Flou artistique en direct : **Flou rond** (net au centre, flou autour) ou **Flou bande**
  (effet miniature). Touche l'image pour placer la zone nette, et règle l'intensité avec le
  curseur Léger / Fort.
- Sur iPhone, onglet **Effets** : vignette, grain, fuite de lumière, poussières et rayures, date incrustée et cadre
  (bord blanc d'instantané ou bord noir de négatif). Un toucher allume l'effet, un
  second ouvre son curseur Léger / Fort (la date s'éteint, le cadre passe au suivant). **Éteindre** coupe
  tous les effets, et la double exposition si la première prise n'est pas encore faite ; une première prise déjà faite
  est gardée et attend la seconde. La fuite et les poussières changent à chaque photo : celles de l'écran sont celles de
  la photo.
- Sur iPhone, **double exposition** (bouton **Double**, onglet Effets) : deux prises superposées en une seule photo. Le
  déclencheur affiche 1/2 puis 2/2, et la première prise reste visible en transparence pour cadrer la seconde. Touche
  **1re prise** pour la refaire ou l'enregistrer seule. Si l'app se ferme entre les deux, elle la retrouve au retour
- Sur iPhone, **modifier une photo déjà enregistrée** : touche la miniature, puis **Modifier** pour la dernière photo, ou
  **Autre photo** pour en choisir une dans Photos. Mêmes filtres, flou, effets et formats que l'appareil photo ; maintiens le
  doigt sur l'image pour revoir l'original. **Enregistrer une copie** crée une nouvelle photo, avec la date et le lieu de
  l'originale, qui n'est jamais modifiée. Pellicule ne voit que la photo choisie, pas le reste de ta photothèque
- Sur iPhone, l'intensité du filtre se règle aussi : touche encore le filtre choisi
- Vignette et grain de film, minuteur 3 s / 10 s, flash (flash écran pour les selfies)
- Toucher pour faire la mise au point, pincer pour zoomer, double toucher pour changer de caméra
- Sur iPhone, tous les objectifs arrière : touche **0,5×** pour l'ultra grand-angle, **1×** pour le grand-angle, et le téléobjectif
  s'il y en a un
- Les boutons de volume déclenchent aussi la photo (sur iPhone, à partir d'iOS 17.2)
- Sur iPhone, à partir d'iOS 18 : bouton **Pellicule** à ajouter au centre de contrôle, pour ouvrir l'app d'un geste
- Photos enregistrées dans la galerie : album **Pellicule** sur Android, avec toutes les autres photos sur
  iPhone (sans album : l'app a seulement le droit d'ajouter des photos). Appui long sur la miniature pour partager.

Android 8.0 ou plus récent. Aucune pub, aucun compte, rien n'est envoyé sur Internet.

## Installer sur ton téléphone

1. Prends `Pellicule.apk` (dans les Releases GitHub du projet, ou à la racine du dossier) et copie-le sur le téléphone (câble USB, Google Drive, e-mail à toi-même…).
2. Ouvre le fichier depuis le téléphone. Android demande d'autoriser l'installation
   d'applications depuis cette source (Fichiers, Drive ou Chrome) : accepte.
3. Ouvre **Pellicule** et autorise l'accès à la caméra.

Avec un câble USB et le débogage USB activé, tu peux aussi faire :

```bash
~/Library/Android/sdk/platform-tools/adb install -r Pellicule.apk
```

## Recompiler

```bash
export JAVA_HOME=/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home
./gradlew assembleRelease
```

L'APK sort dans `app/build/outputs/apk/release/app-release.apk`.
Pour le Play Store : `./gradlew bundleRelease`, le fichier sort dans
`app/build/outputs/bundle/release/app-release.aab`.

Les deux sont signés avec la clé d'envoi du dossier `signing/` (à sauvegarder, à ne jamais partager).
Sans ce dossier, la compilation utilise la clé de debug.

## Publier sur le Play Store

Tout est dans [`play-store/fiche.md`](play-store/fiche.md) : textes de la fiche, réponses aux
questionnaires, icône, bannière, captures et politique de confidentialité.

Une app installée depuis le Play Store n'a pas la même signature que `Pellicule.apk` :
désinstalle l'une avant d'installer l'autre.

Le projet s'ouvre aussi tel quel dans Android Studio.

## Version iPhone

Le dossier `ios/` contient la même app en Swift (iOS 16 minimum), avec les mêmes filtres et le même
rendu. `Pellicule.ipa` (Releases GitHub, ou à la racine du dossier) n'est pas signé : AltServer (ou AltStore) le signe avec ton
identifiant Apple au moment de l'installer.

Pour recompiler le .ipa (il faut Xcode et xcodegen) :

```bash
cd ios && xcodegen generate && xcodebuild -project Pellicule.xcodeproj -scheme Pellicule -configuration Release -sdk iphoneos -derivedDataPath build CODE_SIGNING_ALLOWED=NO build && rm -rf build/ipa && mkdir -p build/ipa/Payload && cp -R build/Build/Products/Release-iphoneos/Pellicule.app build/ipa/Payload/ && (cd build/ipa && zip -qry ../../../Pellicule.ipa Payload)
```

Avec un identifiant Apple gratuit, l'app expire au bout de 7 jours : AltStore la renouvelle tout seul
quand le téléphone est sur le même Wi-Fi que le Mac où tourne AltServer.

## Où est quoi

| Fichier | Rôle |
| --- | --- |
| `app/src/main/java/com/pellicule/app/Filters.kt` | La liste des filtres (matrices de couleur). Pour ajouter un filtre, c'est ici. |
| `app/src/main/java/com/pellicule/app/MainActivity.kt` | Écran caméra, gestes, prise de vue |
| `app/src/main/java/com/pellicule/app/Effects.kt` | Rendu de la photo : filtre, flou, vignette, grain |
| `app/src/main/java/com/pellicule/app/Blur.kt` | Flou artistique (rond et bande) : réglages communs, calcul sur la photo, et aperçu avant Android 12 |
| `app/src/main/java/com/pellicule/app/LiveBlur.kt` | Filtre et flou de l'aperçu calculés par la carte graphique (Android 12 et plus) |
| `app/src/main/java/com/pellicule/app/Formats.kt` | Formats d'image (4:3, 16:9, plein écran, 1:1, 3:2). Pour en ajouter un, c'est ici. |
| `app/src/main/java/com/pellicule/app/PhotoSaver.kt` | Enregistrement dans la galerie |
| `app/src/main/res/layout/activity_main.xml` | Disposition de l'écran |
| `ios/Pellicule/Look.swift` | iPhone : réglages gardés avec chaque photo, et ordre du rendu (aperçu et photo) |
| `ios/Pellicule/LookPanel.swift` | iPhone : les quatre onglets de réglages, communs à l'appareil photo et à la retouche |
| `ios/Pellicule/EditViewController.swift` | iPhone : retouche d'une photo déjà enregistrée |
| `ios/Pellicule/SourcePhoto.swift` | iPhone : lecture de la photo à retoucher (formats, RAW, date de prise de vue) |
| `ios/Pellicule/Effects.swift` | iPhone : les effets de l'onglet Effets, tous dessinés par le code |
