# =============================================================================
# WEB MÉMO CAMPUS — image Docker pour Render / Railway / VPS
# Contexte de build : la RACINE du dépôt (le monorepo entier).
#   docker build -f infrastructure/deploy/render-web.Dockerfile -t memo-web .
#
# Le port d'écoute suit la variable PORT (Render impose 10000 par défaut ;
# en local, PORT=3000). Ne jamais coder 3000 en dur dans le CMD.
#
# Choix assumé : pas de sortie « standalone » de Next.js. Le paquet partagé du
# monorepo (@memo/shared) est lié par symlink dans node_modules ; l'image
# standalone peut casser ce lien. On copie donc le node_modules complet, filtré
# des dépendances de développement. L'image pèse ~250 Mo (disque, pas RAM).
# =============================================================================
FROM node:20-bookworm-slim AS builder

WORKDIR /repo

RUN apt-get update \
 && apt-get install -y --no-install-recommends openssl ca-certificates \
 && rm -rf /var/lib/apt/lists/*

# npm ci (workspaces) exige TOUS les package.json du dépôt, même non compilés
COPY package.json package-lock.json ./
COPY packages/shared/package.json packages/shared/
COPY apps/api/package.json apps/api/
COPY apps/web/package.json apps/web/
COPY apps/mobile/package.json apps/mobile/

RUN npm ci --include-workspace-root --workspace @memo/shared --workspace @memo/web \
      --legacy-peer-deps --no-audit --no-fund

COPY packages/shared packages/shared
COPY apps/web apps/web

# Selon la version de npm, `npm ci --workspace @memo/web` installe les paquets à
# la racine (node_modules/) OU dans apps/web/node_modules/. On uniformise : tout
# ce qui a été niché dans le workspace est remonté à la racine, pour que l'image
# finale n'ait qu'un seul node_modules à copier.
RUN if [ -d apps/web/node_modules ]; then cp -a apps/web/node_modules/. node_modules/ ; fi

# Adresse de l'API vue depuis le serveur Next (appels côté serveur uniquement).
# Valeur par défaut sans effet : la vraie valeur est fournie par Render (env).
ARG API_INTERNAL_URL=http://127.0.0.1:4000
ENV API_INTERNAL_URL=$API_INTERNAL_URL
ENV NEXT_TELEMETRY_DISABLED=1

RUN npm run build -w @memo/shared && npm run build -w @memo/web

# --- Image finale ------------------------------------------------------------
FROM node:20-bookworm-slim AS runtime

ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1

RUN apt-get update && apt-get install -y --no-install-recommends curl \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --create-home --uid 10002 memo

WORKDIR /app

COPY --from=builder --chown=memo:memo /repo/package.json ./package.json
COPY --from=builder --chown=memo:memo /repo/node_modules ./node_modules
COPY --from=builder --chown=memo:memo /repo/packages/shared/dist ./packages/shared/dist
COPY --from=builder --chown=memo:memo /repo/packages/shared/package.json ./packages/shared/package.json
COPY --from=builder --chown=memo:memo /repo/apps/web/.next ./apps/web/.next
COPY --from=builder --chown=memo:memo /repo/apps/web/public ./apps/web/public
COPY --from=builder --chown=memo:memo /repo/apps/web/package.json ./apps/web/package.json
COPY --from=builder --chown=memo:memo /repo/apps/web/next.config.ts ./apps/web/next.config.ts
COPY --from=builder --chown=memo:memo /repo/apps/web/postcss.config.mjs ./apps/web/postcss.config.mjs

# Script de démarrage : cherche le binaire `next` là où npm a bien pu le
# placer (racine du monorepo ou workspace), puis écoute sur le port fourni par
# Render (PORT, 10000 par défaut). Aucun chemin n'est codé en dur, donc le
# déploiement ne peut plus échouer sur « next: not found ».
RUN printf '%s\n' \
      '#!/bin/sh' \
      'set -e' \
      'PORT="${PORT:-10000}"' \
      'for p in ./node_modules/.bin/next ../node_modules/.bin/next ../../node_modules/.bin/next /app/node_modules/.bin/next /app/apps/web/node_modules/.bin/next; do' \
      '  if [ -x "$p" ]; then' \
      '    echo "==> next trouve : $p (port $PORT)"' \
      '    exec "$p" start -H 0.0.0.0 -p "$PORT"' \
      '  fi' \
      'done' \
      'echo "==> Binaire next introuvable. Contenu inspecte :" >&2' \
      'ls -l /app/node_modules/.bin 2>/dev/null | head -20 >&2 || true' \
      'ls -l /app/apps/web/node_modules/.bin 2>/dev/null | head -20 >&2 || true' \
      'exit 127' \
    > /app/start-web.sh \
 && chmod 755 /app/start-web.sh

USER memo
WORKDIR /app/apps/web
EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=5s --start-period=40s --retries=3 \
  CMD curl -fsS "http://127.0.0.1:${PORT:-10000}/" > /dev/null || exit 1

CMD ["sh", "-c", "exec /app/start-web.sh"]
