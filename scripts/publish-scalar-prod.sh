#!/usr/bin/env bash
set -euo pipefail

NAMESPACE="${NAMESPACE:-diversifi-0qxwn}"
SLUG="${SLUG:-prod}"
# Production origins no longer serve a live /openapi.json (the endpoint was disabled at the
# origin for security). The diversifi-be deploy pipeline exports the spec from the deployed
# image and uploads it to the docs S3 bucket, where it is served same-origin as the site.
SPEC_URL="${SPEC_URL:-https://docs.diversifi.ai/openapi.json}"
S3_BUCKET="${S3_BUCKET:-docs-api-diversifi-ai}"
CLOUDFRONT_DISTRIBUTION_ID="${CLOUDFRONT_DISTRIBUTION_ID:-}"
SITE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../site" && pwd)"
CLI="npx -y @scalar/cli@2.1.0"
SCALAR_VERSION="1.72.1"

: "${SCALAR_TOKEN:?Please export SCALAR_TOKEN first}"

command -v curl >/dev/null || { echo "curl not found"; exit 1; }
command -v jq   >/dev/null || { echo "jq not found"; exit 1; }
command -v aws  >/dev/null || { echo "aws CLI not found"; exit 1; }

export SCALAR_TELEMETRY_DISABLED=1
$CLI auth logout >/dev/null 2>&1 || true
# Don't swallow login output — the CLI reports failures (bad token, unsupported node) on stdout.
$CLI auth login --token "$SCALAR_TOKEN"

echo "Validating OpenAPI spec..."
$CLI document validate "$SPEC_URL"

RAW_VER="$(curl -fsSL "$SPEC_URL" | jq -r '.info.version // empty')"
VER="${RAW_VER#v}"
VER="${VER%%-*}"
VER="${VER%%+*}"
VER="$(echo "$VER" | sed -E 's/[^0-9.].*$//')"
[[ "$VER" =~ ^[0-9]+\.[0-9]+$ ]] && VER="${VER}.0"
if [[ ! "$VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Could not normalize info.version ('$RAW_VER') to semver (x.y.z)."
  exit 1
fi

echo "Publishing to Scalar Registry (namespace=$NAMESPACE, slug=$SLUG, version=$VER)..."
OUT=$($CLI registry publish "$SPEC_URL" \
  --namespace "$NAMESPACE" \
  --slug "$SLUG" \
  --version "$VER" \
  --force 2>&1) || { echo "$OUT"; exit 1; }

echo "$OUT"
echo "Published version: v$VER"
echo "Public (latest): https://scalar.com/@$NAMESPACE/apis/$SLUG"
echo "Exact version  : https://registry.scalar.com/@$NAMESPACE/apis/$SLUG/$VER"

BUILD_DIR="${BUILD_DIR:-./public}"
mkdir -p "$BUILD_DIR"

cat > "${BUILD_DIR}/index.html" <<HTML
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <title>DiversiFi API Reference</title>
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <meta name="description" content="Read-only REST API for DiversiFi warehouse data: orders, inventory, products, returns, warehouses and billing entries." />
</head>
<body>
  <div id="app"></div>
  <noscript>
    <h1>DiversiFi API Reference</h1>
    <p>Read-only REST API for DiversiFi warehouse data. See the <a href="/llms.txt">API guide</a> or the <a href="/openapi.json">OpenAPI specification</a>.</p>
  </noscript>
  <script src="https://cdn.jsdelivr.net/npm/@scalar/api-reference@${SCALAR_VERSION}"></script>
  <script>
    Scalar.createApiReference('#app', {
      url: '${SPEC_URL}',
      proxyUrl: 'https://proxy.scalar.com'
    })
  </script>
</body>
</html>
HTML

echo "Uploading static site to s3://${S3_BUCKET}/ ..."
aws s3 cp "${BUILD_DIR}/index.html" "s3://${S3_BUCKET}/index.html" --content-type text/html --cache-control "no-store"
for file in llms.txt robots.txt; do
  aws s3 cp "${SITE_DIR}/${file}" "s3://${S3_BUCKET}/${file}" --content-type "text/plain; charset=utf-8" --cache-control "public, max-age=3600"
done

if [[ -n "$CLOUDFRONT_DISTRIBUTION_ID" ]]; then
  echo "Creating CloudFront invalidation on ${CLOUDFRONT_DISTRIBUTION_ID} ..."
  aws cloudfront create-invalidation --distribution-id "$CLOUDFRONT_DISTRIBUTION_ID" --paths '/' '/index.html' '/openapi.json' '/llms.txt' '/robots.txt' >/dev/null
fi

echo "Done."
echo "PROD URL: https://docs.diversifi.ai"
