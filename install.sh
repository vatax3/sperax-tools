#!/bin/zsh
# Compile SperaxWalk et l'installe sur l'iPhone branche en USB.
#
# Avec un compte Apple gratuit, le profil de provisionnement expire au bout de
# 7 jours et l'app cesse de se lancer. Il n'y a rien a reparer : il suffit de
# relancer ce script, l'app est reinstallee par-dessus et ses reglages sont
# conserves.
#
#   ./install.sh
#
# Prerequis : Xcode, xcodegen (brew install xcodegen), iPhone appairé et
# deverrouille.

set -e
cd "$(dirname "$0")"

BUNDLE_ID=com.valentin.SperaxWalk

echo "› Recherche de l'iPhone…"
# Sortie JSON plutot que le tableau texte : ses colonnes changent selon que
# l'appareil est relie en USB, en Wi-Fi ou seulement appaire.
JSON=$(mktemp)
xcrun devicectl list devices --timeout 20 --json-output "$JSON" >/dev/null 2>&1 || true
read -r DEVICE NAME <<< "$(python3 - "$JSON" <<'PY'
import json, sys
try:
    devices = json.load(open(sys.argv[1]))["result"]["devices"]
except Exception:
    devices = []
# Un appareil physique iOS appaire suffit : devicectl retablit le tunnel a la demande.
paired = [d for d in devices
          if d.get("connectionProperties", {}).get("pairingState") == "paired"
          and d.get("hardwareProperties", {}).get("reality") == "physical"
          and d.get("hardwareProperties", {}).get("platform") == "iOS"]
paired.sort(key=lambda d: (
    d.get("hardwareProperties", {}).get("deviceType") != "iPhone",
    d["connectionProperties"].get("tunnelState") != "connected",
))
if paired:
    hw = paired[0].get("hardwareProperties", {})
    print(hw.get("udid") or paired[0]["identifier"], paired[0]["deviceProperties"].get("name", ""))
PY
)"
rm -f "$JSON"
if [[ -z "$DEVICE" ]]; then
  echo "✗ Aucun iPhone appairé."
  echo "  Branchez-le, déverrouillez-le et acceptez « Se fier à cet ordinateur »."
  exit 1
fi
echo "  $NAME ($DEVICE)"

echo "› Génération du projet…"
(cd app && xcodegen generate >/dev/null)

echo "› Compilation…"
xcodebuild -project app/SperaxWalk.xcodeproj -scheme SperaxWalk \
           -destination "id=$DEVICE" -configuration Debug \
           -allowProvisioningUpdates build >/tmp/sperax-build.log 2>&1 \
  || { echo "✗ Échec de la compilation, voir /tmp/sperax-build.log"; exit 1; }

APP=$(xcodebuild -project app/SperaxWalk.xcodeproj -scheme SperaxWalk \
                 -destination "id=$DEVICE" -configuration Debug -showBuildSettings 2>/dev/null \
      | awk -F' = ' '/ BUILT_PRODUCTS_DIR/{d=$2} / FULL_PRODUCT_NAME/{n=$2} END{print d"/"n}')

echo "› Installation…"
xcrun devicectl device install app --device "$DEVICE" "$APP" >/dev/null

echo "› Lancement…"
xcrun devicectl device process launch --device "$DEVICE" "$BUNDLE_ID" >/dev/null 2>&1 \
  || echo "  (téléphone verrouillé — ouvrez l'app depuis l'écran d'accueil)"

echo "✓ SperaxWalk installée."
