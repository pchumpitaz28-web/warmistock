#!/usr/bin/env bash
# Despliega WarmiStock en AWS Lambda (modo gratuito). Pensado para AWS CloudShell.
#   bash lambda/deploy.sh          -> instala o actualiza
#   bash lambda/deploy.sh build    -> solo arma el paquete, sin tocar AWS
#   bash lambda/deploy.sh borrar   -> elimina todo lo creado en AWS
set -euo pipefail
cd "$(dirname "$0")/.."

STACK=warmistock-gratis
REGION="${WARMISTOCK_REGION:-us-east-1}"
OUT=lambda/dist

build() {
  rm -rf "$OUT" lambda/warmistock.zip
  mkdir -p "$OUT/api" "$OUT/public"
  cp lambda/index.js "$OUT/"
  cp api/src/app.js api/src/metrics.js api/src/supabase.js "$OUT/api/"
  cp -r index.html manifest.webmanifest sw.js vendor icons "$OUT/public/"
  echo '{"type":"module"}' > "$OUT/package.json"
  chmod -R a+rX "$OUT"
  (cd "$OUT" && zip -qr ../warmistock.zip .)
  echo "Paquete listo: $(du -h lambda/warmistock.zip | cut -f1)"
}

case "${1:-instalar}" in
  build) build; exit 0 ;;
  borrar)
    read -rp "Se eliminará WarmiStock de AWS (no afecta a Supabase ni a GitHub). Escribe BORRAR: " ok
    [ "$ok" = BORRAR ] || { echo "Cancelado."; exit 1; }
    aws cloudformation delete-stack --stack-name "$STACK" --region "$REGION"
    aws cloudformation wait stack-delete-complete --stack-name "$STACK" --region "$REGION"
    echo "Eliminado."; exit 0 ;;
  instalar) ;;
  *) echo "Uso: $0 [build|borrar]" >&2; exit 1 ;;
esac

build
echo "Cuenta de AWS: $(aws sts get-caller-identity --query Account --output text) | Región: $REGION"

PARAMS=()
if ! aws cloudformation describe-stacks --stack-name "$STACK" --region "$REGION" >/dev/null 2>&1; then
  read -rp "Correo para avisarte si se empieza a gastar crédito: " correo
  PARAMS=(--parameter-overrides "AlertEmail=$correo")
fi

aws cloudformation deploy --stack-name "$STACK" --region "$REGION" \
  --template-file lambda/template.yaml --capabilities CAPABILITY_IAM \
  --no-fail-on-empty-changeset "${PARAMS[@]}"

aws lambda update-function-code --function-name warmistock --region "$REGION" \
  --zip-file fileb://lambda/warmistock.zip --query LastUpdateStatus --output text
aws lambda wait function-updated-v2 --function-name warmistock --region "$REGION"

URL=$(aws cloudformation describe-stacks --stack-name "$STACK" --region "$REGION" \
  --query "Stacks[0].Outputs[?OutputKey=='AppUrl'].OutputValue" --output text)
curl -fsS --retry 5 --retry-all-errors --retry-delay 3 "${URL}health"
echo "WarmiStock está en línea: $URL"
