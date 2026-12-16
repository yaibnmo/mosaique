#!/bin/bash
# Installe (ou met à jour) Mosaïque dans /Applications depuis la dernière version publiée sur GitHub.
#   curl -fsSL https://raw.githubusercontent.com/yaibnmo/mosaique/main/install.sh | bash
set -euo pipefail
REPO="yaibnmo/mosaique"
APP="/Applications/Mosaique.app"
BUNDLE_ID="io.github.yaibnmo.mosaique"

major=$(sw_vers -productVersion | cut -d. -f1)
if [ "$major" -lt 15 ]; then echo "Mosaïque demande macOS 15 Sequoia ou plus récent." >&2; exit 1; fi

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
echo "› Téléchargement de la dernière version…"
curl -fsSL "https://github.com/$REPO/releases/latest/download/Mosaique.zip" -o "$tmp/Mosaique.zip"
ditto -x -k "$tmp/Mosaique.zip" "$tmp"

# Une copie déjà ouverte (même ailleurs qu'Applications) garderait la main : la nouvelle s'effacerait devant elle.
# Seuls les processus de l'utilisateur courant sont visés ; aucun statut de pgrep/pkill ne doit arrêter le script (set -e).
me=$(id -u)
if pgrep -u "$me" -x Mosaique >/dev/null 2>&1; then
  echo "› Fermeture de Mosaïque…"
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  sleep 1; pkill -u "$me" -x Mosaique >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -u "$me" -x Mosaique >/dev/null 2>&1 || break; sleep 0.3; done
  # Encore là : la nouvelle copie passerait la main à celle qui meurt, puis quitterait.
  if pgrep -u "$me" -x Mosaique >/dev/null 2>&1; then
    pkill -9 -u "$me" -x Mosaique >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5; do pgrep -u "$me" -x Mosaique >/dev/null 2>&1 || break; sleep 0.2; done
  fi
fi
if [ -d "$APP" ]; then
  echo "› Remplacement de la version installée…"
  rm -rf "$APP"
  # Une nouvelle copie a une nouvelle signature : l'ancienne autorisation Accessibilité ne vaut plus.
  tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
fi
ditto "$tmp/Mosaique.app" "$APP"
# L'app n'est pas notarisée par Apple : on retire la quarantaine du téléchargement.
xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
echo "› Ouverture de Mosaïque…"
open "$APP"
echo "✓ Installé. Suis la visite de bienvenue et autorise Mosaïque dans Réglages Système › Confidentialité et sécurité › Accessibilité."
