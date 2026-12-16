<p align="center"><img src="docs/icon.png" width="128" alt="Icône de Mosaïque"></p>

# Mosaïque

Rangement automatique des fenêtres pour macOS. Ouvre une fenêtre, Mosaïque lui donne une place : pas de glisser, pas de redimensionnement, pas de disposition à configurer.

- **Grille ou colonnes**, de 1 à 4 fenêtres par écran (des lignes sur un écran vertical). Chaque écran et chaque Space garde son choix.
- **Piles** : quand l'écran est plein, la nouvelle fenêtre rejoint la case où tu travailles. Une poignée orange au-dessus de la fenêtre montre la pile ; en la survolant, une barre affiche les onglets (glisse-les pour les réordonner, ou sur une autre case pour y déplacer la fenêtre).
- **Focus**, **No peek** (les autres fenêtres s'effacent), **Clean Space** (fond uni pour partager l'écran) et **Tab View** (toutes les fenêtres, écran par écran).
- **Souris ou clavier** : glisser une fenêtre sur une autre pour échanger, ⌥-glisser pour empiler, ⌘-glisser une fenêtre flottante sur une case pour l'y ranger, tirer un bord pour redimensionner, raccourcis ⌃⌥.
- **Chaque fenêtre garde sa place** : en changeant de Space, d'onglet (Finder, Terminal, Xcode), après l'avoir masquée, réduite ou sortie du plein écran, elle revient là où elle était.
- Animations fluides, plusieurs écrans, tailles minimales apprises, apps exclues, réglages complets. Fonctionne hors ligne, ne lit jamais le contenu des fenêtres (seulement leur titre, pour les onglets des piles), n'envoie rien.

## Installation

Il faut **macOS 15 Sequoia** ou plus récent, macOS 26 et 27 compris (Apple Silicon ou Intel).

**En une commande** — colle ceci dans Terminal :

```sh
curl -fsSL https://raw.githubusercontent.com/yaibnmo/mosaique/main/install.sh | bash
```

Le script télécharge la dernière version, l'installe dans Applications et l'ouvre.

**À la main** — télécharge `Mosaique.zip` dans les [Releases](https://github.com/yaibnmo/mosaique/releases/latest), décompresse-le et place `Mosaique.app` dans Applications. L'app n'est pas notarisée par Apple : au premier lancement, macOS la bloque. Lance alors dans Terminal :

```sh
xattr -dr com.apple.quarantine /Applications/Mosaique.app
```

ou va dans Réglages Système › Confidentialité et sécurité et clique sur « Ouvrir quand même ».

### Premier lancement

1. Une visite de bienvenue s'ouvre. Rien ne bouge avant la fin.
2. Autorise Mosaïque dans **Réglages Système › Confidentialité et sécurité › Accessibilité** : macOS l'exige pour qu'une app puisse déplacer les fenêtres des autres.
3. Choisis ta disposition, puis clique sur **Ranger mon espace**.

Si tu fermes la visite en cours de route, elle reprend à la même étape au prochain lancement.

Mosaïque vit dans la barre des menus (pas d'icône dans le Dock). Si son icône n'apparaît pas, ta barre des menus est peut-être pleine : vérifie Réglages Système › Barre des menus, ou rouvre Mosaïque depuis Applications : ses réglages s'affichent.

### Mettre à jour

Relance la même commande :

```sh
curl -fsSL https://raw.githubusercontent.com/yaibnmo/mosaique/main/install.sh | bash
```

Elle quitte la copie en cours, la remplace et rouvre Mosaïque. Tes réglages sont conservés.

macOS considère la nouvelle copie comme une autre app : il faut la **réautoriser dans Accessibilité**. Le script remet l'autorisation à zéro pour que la demande réapparaisse. Si tu as mis à jour à la main et que la case est cochée mais que Mosaïque attend toujours, retire la ligne avec « − », puis relance l'app.

## Nouveautés de la 1.1.0

- Les dispositions survivent aux changements de Space, aux onglets natifs, à la veille et au rebranchement d'un écran.
- Un simple glisser échange deux fenêtres (désactivable dans Réglages › Disposition › « Glisser pour échanger »).
- ⌃⌥⌘ + flèches active la fenêtre voisine.
- Focus et Clean Space ne concernent plus que leur écran et leur Space ; le reste continue d'être rangé.
- Les raccourcis sont rendus aux autres apps quand le rangement est coupé ou pendant Stage Manager.
- Le survol n'active plus une fenêtre cachée sous une autre ; No peek ne grise plus la fenêtre que tu utilises.
- Les fenêtres d'une même app s'animent ensemble ; moins de travail en arrière-plan.
- Compile avec les seuls Command Line Tools, y compris sur macOS 27.

## Raccourcis

| Raccourci | Action |
|---|---|
| ⌃⌥⌘ 1 à 4 | Nombre de fenêtres sur l'écran actif |
| ⌃⌥ ← → ↑ ↓ | Échanger avec la fenêtre voisine (ou passer à l'écran suivant) |
| ⌃⌥ ↩ | Mettre la fenêtre active en grande place |
| ⌃⌥ ` / ⌃⌥⇧ ` | Fenêtre suivante / précédente de la pile |
| ⌃⌥ ] / ⌃⌥ [ | Fenêtre suivante / précédente |
| ⌃⌥⌘ ← → ↑ ↓ | Activer la fenêtre voisine (ou celle de l'écran d'à côté) |
| ⌥ ⇥ | Tab View |
| ⌃⌥ = / ⌃⌥ - / ⌃⌥ 0 | Agrandir / réduire / tailles égales |
| ⌃⌥ F / ⌃⌥⇧ F | Faire flotter / toujours faire flotter ce type de fenêtre |
| ⌃⌥ Z | Focus |
| ⌃⌥ D | No peek |
| ⌃⌥ P | Clean Space |

Les raccourcis suivent les lettres de ton clavier (AZERTY compris).

## Compiler soi-même

Il faut les outils de développement d'Apple : Xcode, ou seulement les Command Line Tools (`xcode-select --install`). Avec les Command Line Tools seuls, `build.sh` choisit tout seul le SDK le plus récent qui compile SwiftUI (celui de macOS 27 n'y suffit pas) ; pour en imposer un, `MOSAIQUE_SDK=/chemin/vers/MacOSX26.5.sdk zsh build.sh`.

```sh
git clone https://github.com/yaibnmo/mosaique.git
cd mosaique
zsh build.sh                 # → dist/Mosaique.app (universelle) et dist/Mosaique.zip
cp -R dist/Mosaique.app /Applications/
```

Avec la signature par défaut (ad hoc), macOS redemande l'autorisation Accessibilité à chaque recompilation. Pour l'éviter, signe avec ton certificat : `MOSAIQUE_SIGN="Apple Development: toi@exemple.com (XXXXXXXXXX)" zsh build.sh` (liste tes certificats avec `security find-identity -v -p codesigning`).

Le code est en Swift (AppKit + SwiftUI), sans dépendance. `Sources/WindowEngine.swift` contient le moteur, `Sources/Layout.swift` la géométrie et les piles (testées par `Tests/LayoutTests.swift`).

## Désinstaller

Quitte Mosaïque depuis son menu, supprime `/Applications/Mosaique.app`, puis, si tu veux tout effacer :

```sh
defaults delete io.github.yaibnmo.mosaique
rm -rf ~/Library/Application\ Support/Mosaïque
tccutil reset Accessibility io.github.yaibnmo.mosaique
```

## Licence

MIT. Projet indépendant inspiré des gestionnaires de fenêtres par pavage ; il n'est affilié à aucun autre logiciel ni à aucune marque.
