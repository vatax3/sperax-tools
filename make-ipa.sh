#!/bin/zsh
# Produit build/SperaxWalk.ipa.
#
# ATTENTION a ce que ca ne fait pas : l'ipa embarque le profil de
# provisionnement du compte utilise pour le signer. Avec un compte Apple
# gratuit, ce profil **expire au bout de 7 jours** et ne vaut que pour les
# appareils qui y sont enregistres. Fabriquer un ipa ne prolonge donc rien et ne
# le rend pas installable ailleurs.
#
# Son interet est d'etre re-signable : AltStore, SideStore ou Sideloadly le
# re-signent avec votre propre compte, et savent le rafraichir automatiquement
# avant expiration — ce qui evite de repasser par le Mac chaque semaine.
#
#   ./make-ipa.sh
#
# Prerequis : Xcode, xcodegen (brew install xcodegen).

set -e
cd "$(dirname "$0")"

TEAM=$(awk -F': ' '/DEVELOPMENT_TEAM/ {print $2}' app/project.yml | tr -d ' ')
OUT=build

echo "› Génération du projet…"
(cd app && xcodegen generate >/dev/null)

echo "› Archivage…"
rm -rf "$OUT/SperaxWalk.xcarchive" "$OUT/ipa"
mkdir -p "$OUT"
xcodebuild archive -project app/SperaxWalk.xcodeproj -scheme SperaxWalk \
           -destination 'generic/platform=iOS' \
           -archivePath "$OUT/SperaxWalk.xcarchive" \
           -allowProvisioningUpdates >/tmp/sperax-archive.log 2>&1 \
  || { echo "✗ Échec de l'archivage, voir /tmp/sperax-archive.log"; exit 1; }

cat > "$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>debugging</string>
  <key>teamID</key><string>$TEAM</string>
  <key>signingStyle</key><string>automatic</string>
  <key>stripSwiftSymbols</key><true/>
  <key>compileBitcode</key><false/>
</dict>
</plist>
EOF

echo "› Export…"
xcodebuild -exportArchive -archivePath "$OUT/SperaxWalk.xcarchive" \
           -exportPath "$OUT/ipa" -exportOptionsPlist "$OUT/ExportOptions.plist" \
           -allowProvisioningUpdates >/tmp/sperax-export.log 2>&1 \
  || { echo "✗ Échec de l'export, voir /tmp/sperax-export.log"; exit 1; }

mv "$OUT/ipa/SperaxWalk.ipa" "$OUT/SperaxWalk.ipa"

# Rappelle la date d'expiration reelle plutot que de laisser la decouvrir le
# jour ou l'app refuse de s'ouvrir.
EXPIRY=$(security cms -D -i "$OUT/ipa/../SperaxWalk.xcarchive/Products/Applications/SperaxWalk.app/embedded.mobileprovision" 2>/dev/null \
         | plutil -extract ExpirationDate raw -o - - 2>/dev/null || echo inconnue)

echo "✓ $OUT/SperaxWalk.ipa"
echo "  Profil valable jusqu'au : $EXPIRY"
