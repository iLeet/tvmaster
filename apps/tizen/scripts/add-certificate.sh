#!/usr/bin/env bash
# Register the certificate already made for your TV (in ~/SamsungCertificate/<profile>) with the
# Tizen tools, for example after reinstalling them. It asks for the certificate's password, which
# is not shown, and hands it only to the Tizen tools.
#
#   scripts/add-certificate.sh [profile]        (default TVDev2)
set -euo pipefail

PROFILE="${1:-TVDev2}"
TIZEN_HOME="${TIZEN_HOME:-$HOME/tizen-studio}"
DIR="$HOME/SamsungCertificate/$PROFILE"
TIZEN="$TIZEN_HOME/tools/ide/bin/tizen"

[ -x "$TIZEN" ] || { echo "Tizen tools not found in $TIZEN_HOME. Run scripts/setup-tools.sh first."; exit 1; }
[ -f "$DIR/author.p12" ] && [ -f "$DIR/distributor.p12" ] || { echo "No certificate in $DIR. Make one in Certificate Manager (see README.md)."; exit 1; }
cd "$HOME"

for try in 1 2 3; do
  read -rs -p "Password for the $PROFILE certificate (typing stays hidden): " CERT_PASSWORD
  echo
  export CERT_PASSWORD
  if keytool -list -storetype pkcs12 -keystore "$DIR/author.p12" -storepass:env CERT_PASSWORD >/dev/null 2>&1; then
    break
  fi
  echo "That password does not open the certificate."
  [ "$try" = 3 ] && exit 1
done

"$TIZEN" security-profiles remove -n "$PROFILE" >/dev/null 2>&1 || true
"$TIZEN" security-profiles add -A -n "$PROFILE" \
  -a "$DIR/author.p12" -p "$CERT_PASSWORD" \
  -d "$DIR/distributor.p12" -dp "$CERT_PASSWORD"
unset CERT_PASSWORD
echo "Done: the $PROFILE certificate is set up."
