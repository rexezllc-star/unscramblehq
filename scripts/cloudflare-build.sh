#!/usr/bin/env bash
set -euo pipefail

# Cloudflare Workers Free deployment: retain the existing Next.js routes.
# No database, R2 bucket, paid cache, or other optional bindings are created.
npm install --no-save --package-lock=false @opennextjs/cloudflare@1.21.2 wrangler@4.177.0
npm audit --omit=dev || true

# OpenNext requires an explicit Next.js config even when defaults are used.
if [[ ! -f next.config.js && ! -f next.config.mjs && ! -f next.config.ts ]]; then
  printf 'export default {};
' > next.config.mjs
fi
cat > open-next.config.ts <<'EOF'
import { defineCloudflareConfig } from "@opennextjs/cloudflare";
export default defineCloudflareConfig();
EOF
cat > wrangler.jsonc <<'EOF'
{
  "$schema": "node_modules/wrangler/config-schema.json",
  "name": "unscramblehq",
  "main": ".open-next/worker.js",
  "compatibility_date": "2026-12-17",
  "compatibility_flags": ["nodejs_compat"],
  "assets": { "directory": ".open-next/assets", "binding": "ASSETS" },
  "observability": { "enabled": false }
}
EOF
npx --no-install opennextjs-cloudflare build
