#!/usr/bin/env bash
# Run in Google Cloud Shell, in the folder with app.py, requirements.txt and Dockerfile.
# Deploys the ZUGFeRD service to Cloud Run, then tests it. Safe to run again.
set -euo pipefail

SERVICE=zugferd
REGION=europe-west4   # Netherlands
MUSTANG=2.26.0
TOKEN_FILE="$HOME/.zugferd-token"

for f in app.py requirements.txt Dockerfile; do
  [ -f "$f" ] || { echo "Missing file: $f"; exit 1; }
done

PROJECT=$(gcloud config get-value project 2>/dev/null)
if [ -z "$PROJECT" ] || [ "$PROJECT" = "(unset)" ]; then
  echo "No project selected. Run: gcloud config set project YOUR_PROJECT_ID"; exit 1
fi
read -r -p "Deploy '$SERVICE' to Google project '$PROJECT'? (y/n) " OK
[ "$OK" = "y" ] || exit 1

# Copy only the needed files, so nothing else from this folder is uploaded
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/src"
cp app.py requirements.txt Dockerfile "$WORK/src/"

# Keep the same token when the script is run again
if [ ! -s "$TOKEN_FILE" ]; then (umask 077; openssl rand -hex 32 > "$TOKEN_FILE"); fi
TOKEN=$(cat "$TOKEN_FILE")

echo "== 1/3 Preparing the project"
gcloud services enable run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com
NUMBER=$(gcloud projects describe "$PROJECT" --format='value(projectNumber)')
gcloud projects add-iam-policy-binding "$PROJECT" \
  --member="serviceAccount:${NUMBER}-compute@developer.gserviceaccount.com" \
  --role=roles/run.builder --condition=None >/dev/null
sleep 30

echo "== 2/3 Building and deploying (takes a few minutes)"
# Publicly reachable so n8n Cloud can call it; app.py rejects requests without the token.
gcloud run deploy "$SERVICE" --source "$WORK/src" --region "$REGION" --quiet \
  --allow-unauthenticated --set-env-vars "API_TOKEN=$TOKEN" \
  --port 8080 --cpu 1 --memory 1Gi --concurrency 2 \
  --min-instances 0 --max-instances 3 --timeout 120
URL=$(gcloud run services describe "$SERVICE" --region "$REGION" --format='value(status.url)')/zugferd

echo "== 3/3 Testing with an official KoSIT sample invoice"
cd "$WORK"
curl -fsSL -o t.xml https://raw.githubusercontent.com/itplr-kosit/xrechnung-testsuite/master/src/test/business-cases/standard/01.01a-INVOICE_uncefact.xml
curl -fsSL -o mustang.jar "https://github.com/ZUGFeRD/mustangproject/releases/download/core-${MUSTANG}/Mustang-CLI-${MUSTANG}.jar"
python3 - <<'PY'
text = b"BT /F1 14 Tf 50 780 Td (Rechnung Nr. 123456XX) Tj ET"
objs = [
    b"<</Type/Catalog/Pages 2 0 R>>",
    b"<</Type/Pages/Kids[3 0 R]/Count 1>>",
    b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 595 842]/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>>>>>",
    b"<</Length %d>>stream\n%s\nendstream" % (len(text), text),
    b"<</Type/Font/Subtype/Type1/BaseFont/Helvetica/Encoding/WinAnsiEncoding>>",
]
out, pos = b"%PDF-1.4\n", []
for i, o in enumerate(objs, 1):
    pos.append(len(out))
    out += b"%d 0 obj\n%s\nendobj\n" % (i, o)
xref = len(out)
out += b"xref\n0 6\n0000000000 65535 f \n" + b"".join(b"%010d 00000 n \n" % p for p in pos)
out += b"trailer<</Size 6/Root 1 0 R>>\nstartxref\n%d\n%%%%EOF\n" % xref
open("t.pdf", "wb").write(out)
PY

CODE=$(curl -s -o /dev/null -w '%{http_code}' -F pdf=@t.pdf -F xml=@t.xml "$URL")
[ "$CODE" = 401 ] || { echo "TEST FAILED: request without token returned $CODE, expected 401"; exit 1; }
CODE=$(curl -s -o result.pdf -w '%{http_code}' -H "Authorization: Bearer $TOKEN" -F pdf=@t.pdf -F xml=@t.xml "$URL")
[ "$CODE" = 200 ] || { echo "TEST FAILED: HTTP $CODE"; head -c 1000 result.pdf; echo; exit 1; }
java -jar mustang.jar --action validate --source result.pdf > report.xml 2> mustang.log || true
if grep -q 'status="invalid"' report.xml || ! grep -q 'status="valid"' report.xml; then
  cp report.xml "$HOME/zugferd-report.xml"
  echo "TEST FAILED: the PDF is not valid ZUGFeRD. Send Claude this output:"
  grep -iE '<error|<exception|status="' report.xml | cut -c1-400 | head -n 30
  tail -n 5 mustang.log
  exit 1
fi

echo
echo "SUCCESS: the test PDF is valid ZUGFeRD."
echo "Endpoint: $URL"
echo "Token:    run 'cat $TOKEN_FILE' and paste it only into the n8n credential"
