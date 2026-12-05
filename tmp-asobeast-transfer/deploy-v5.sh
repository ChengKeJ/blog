#!/bin/bash
# deploy-asobeast-modelscope-v5.sh — AsoBeast 2.1.0 FRESH setup on ModelScope DSW CPU
# No DB dump: creates a fresh database via Prisma migrations, then the app is
# imported afterwards through the web UI. Domestic mirrors + GitHub public only.
# Run inside the instance (WebIDE terminal) as root, from /mnt/workspace.
# Needs env vars: PG_PASSWORD, AUTH_SECRET.
# Args: <creds-dir>  (holds cloudflared-token.txt + cloudflared-credentials.json)
set -e
CREDS_DIR="$1"
BASE=/mnt/workspace/asobeast
mkdir -p "$BASE"
cd "$BASE"

echo "== 1. Node 24 from npmmirror (instance has Node 22 via nvm, AsoBeast needs >=24.9) =="
if [ ! -s /tmp/node.tar.xz ]; then
  curl -fsSL -o /tmp/node.tar.xz https://npmmirror.com/mirrors/node/v24.11.0/node-v24.11.0-linux-x64.tar.xz
else
  echo "Node 24 tarball already downloaded, skip"
fi
tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1
export PATH=/usr/local/bin:$PATH
hash -r
echo "node path: $(command -v node)"
node -v
NODE_MAJOR=$(node -v | cut -d. -f1 | tr -d v)
if [ "$NODE_MAJOR" -lt 24 ]; then echo "FATAL: node is still v$NODE_MAJOR, /usr/local/bin not first in PATH: $PATH"; exit 1; fi
export NPM_CONFIG_REGISTRY=https://registry.npmmirror.com
/usr/local/bin/npm config set registry https://registry.npmmirror.com
rm -f /usr/local/bin/pnpm /usr/local/bin/pnpx
/usr/local/bin/npm i -g pnpm@12.4.1 --force --registry=https://registry.npmmirror.com
hash -r
echo "pnpm path: $(command -v pnpm)"
pnpm -v

echo "== 2. PostgreSQL + Redis via apt (Alibaba mirror) =="
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq postgresql postgresql-contrib redis-server > /tmp/apt.log 2>&1 || tail -20 /tmp/apt.log
mkdir -p "$BASE/pgdata" "$BASE/redisdata"
chown -R postgres:postgres "$BASE/pgdata"
PG_BIN=$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)
echo "Postgres bin: $PG_BIN"
if [ ! -s "$BASE/pgdata/PG_VERSION" ]; then
  sudo -u postgres "$PG_BIN/initdb" -D "$BASE/pgdata" -E UTF8
fi
sudo -u postgres "$PG_BIN/pg_ctl" -D "$BASE/pgdata" -o "-c listen_addresses=127.0.0.1 -p 5432 -k /tmp" -l "$BASE/pg.log" start || true
redis-server --daemonize yes --port 6379 --dir "$BASE/redisdata" --dbfilename dump.rdb || true
sleep 2
sudo -u postgres psql -tc "SELECT 1 FROM pg_roles WHERE rolname='asobeast'" | grep -q 1 || sudo -u postgres psql -c "CREATE USER asobeast WITH PASSWORD '$PG_PASSWORD' CREATEDB CREATEROLE;"
sudo -u postgres psql -c "ALTER USER asobeast WITH PASSWORD '$PG_PASSWORD';"
sudo -u postgres psql -tc "SELECT 1 FROM pg_database WHERE datname='asobeast'" | grep -q 1 || sudo -u postgres psql -c "CREATE DATABASE asobeast OWNER asobeast;"

echo "== 3. AsoBeast source via git clone (shallow) =="
rm -rf "$BASE/src"
git clone --depth 1 --branch v2.1.0 https://github.com/AsoBeast/asobeast.git "$BASE/src" || git clone --depth 1 https://github.com/AsoBeast/asobeast.git "$BASE/src"

echo "== 4. Env files =="
cat > "$BASE/src/.env" <<EOF
POSTGRES_PASSWORD=$PG_PASSWORD
AUTH_SECRET=$AUTH_SECRET
EOF
cat > "$BASE/src/apps/api/.env" <<EOF
NODE_ENV=development
DATABASE_URL=postgresql://asobeast:$PG_PASSWORD@127.0.0.1:5432/asobeast
REDIS_HOST=127.0.0.1
REDIS_PORT=6379
PORT=4000
DEFAULT_COUNTRY=us
AUTH_SECRET=$AUTH_SECRET
AUTH_ALLOW_REGISTRATION=true
AUTH_COOKIE_SECURE=false
WEB_PUBLIC_URL=https://aso.aifly.tools
TRUST_PROXY=0
LOG_LEVEL=log
PRISMA_ENGINES_CHECKSUM_IGNORE_MISSING=1
EOF
cat > "$BASE/src/apps/web/.env" <<EOF
API_INTERNAL_URL=http://127.0.0.1:4000
TRUST_PROXY=0
EOF

echo "== 5. Install + migrate + build (npmmirror) =="
cd "$BASE/src"
pnpm install --registry=https://registry.npmmirror.com || pnpm install --ignore-scripts --registry=https://registry.npmmirror.com
cd "$BASE/src/apps/api" && npx prisma migrate deploy
cd "$BASE/src"
pnpm build

echo "== 6. Start API + Web =="
export PRISMA_ENGINES_CHECKSUM_IGNORE_MISSING=1
cd "$BASE/src/apps/api" && set -a && source .env && set +a && (nohup node dist/main > "$BASE/api.log" 2>&1 & echo $! > "$BASE/api.pid")
cd "$BASE/src/apps/web" && set -a && source .env && set +a && (PORT=3001 nohup npx next start -p 3001 > "$BASE/web.log" 2>&1 & echo $! > "$BASE/web.pid")
sleep 12
curl -s -m 5 -o /dev/null -w "api /health: %{http_code}\n" http://127.0.0.1:4000/health || tail -20 "$BASE/api.log"
curl -s -m 5 -o /dev/null -w "web /: %{http_code}\n" http://127.0.0.1:3001/ || tail -20 "$BASE/web.log"

echo "== 7. Cloudflare Tunnel (runs ON the instance) =="
curl -fsSL -o "$BASE/cloudflared" https://github.com/cloudflare/cloudflared/releases/download/2026.12.0/cloudflared-linux-amd64
chmod +x "$BASE/cloudflared"
mkdir -p "$BASE/cfcreds"
cp "$CREDS_DIR/cloudflared-token.txt" "$CREDS_DIR/cloudflared-credentials.json" "$BASE/cfcreds/"
TUNNEL_ID=$(python3 -c "import json;print(json.load(open('$BASE/cfcreds/cloudflared-credentials.json'))['TunnelID'])" 2>/dev/null || grep -o '"TunnelID": *"[^"]*"' "$BASE/cfcreds/cloudflared-credentials.json" | cut -d'"' -f4)
cat > "$BASE/cloudflared-config.yml" <<EOF
tunnel: $TUNNEL_ID
credentials-file: $BASE/cfcreds/cloudflared-credentials.json
protocol: http2
ingress:
  - hostname: aso.aifly.tools
    service: http://localhost:3001
  - service: http_status:404
EOF
(nohup "$BASE/cloudflared" tunnel --config "$BASE/cloudflared-config.yml" run > "$BASE/cloudflared.log" 2>&1 & echo $! > "$BASE/cloudflared.pid")
sleep 15
grep -E "Registered tunnel|Connection.*registered|INF.*Registered" "$BASE/cloudflared.log" | tail -3 || tail -15 "$BASE/cloudflared.log"
echo "DONE. Fresh AsoBeast is up. Next: register owner + import DropDrop + add keywords via the web UI at https://aso.aifly.tools"
