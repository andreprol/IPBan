#!/usr/bin/env bash
# Provisiona o central-server do IPBan SaaS numa VM Ubuntu 24.04 limpa.
# Rodar como root:  sudo bash provision-central.sh <hostname> [dump.pgc]
#
# - Postgres 16 (repo Ubuntu), banco ipban_saas, role ipban com senha aleatoria
# - Node 22 (repo oficial NodeSource), app em /opt/ipban-saas (clone do repo publico)
# - systemd ipban-central.service (User=ipban, Restart=always) -- sem PM2: o padrao
#   PM2 do Delirio Manager ja gerou processo fantasma em producao (ver CLAUDE.md)
# - Caddy na frente: HTTPS automatico (Let's Encrypt) pro <hostname>
# - Segredos em /etc/ipban-central/env (root:ipban 640), nunca no repo
# Idempotente: rodar de novo atualiza o codigo e reinicia sem recriar banco/senha.
set -euo pipefail

HOST="${1:?uso: provision-central.sh <hostname> [dump]}"
DUMP="${2:-}"
REPO="https://github.com/andreprol/IPBan.git"
APP=/opt/ipban-saas
ENVF=/etc/ipban-central/env

export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q postgresql caddy git curl ca-certificates gnupg unattended-upgrades

# Node 22 via repo apt da NodeSource (chave + repo explicitos, sem curl|bash)
if ! command -v node >/dev/null || [[ "$(node -v)" != v22* ]]; then
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" > /etc/apt/sources.list.d/nodesource.list
  apt-get update -q && apt-get install -y -q nodejs
fi
echo "node $(node -v)"

id ipban >/dev/null 2>&1 || useradd --system --home-dir "$APP" --shell /usr/sbin/nologin ipban

# Codigo
if [[ -d "$APP/.git" ]]; then
  git -c safe.directory="$APP" -C "$APP" fetch -q origin master && git -c safe.directory="$APP" -C "$APP" reset -q --hard origin/master
else
  git clone -q --depth 1 "$REPO" "$APP"
fi
cd "$APP/central-server" && npm ci --omit=dev --no-audit --no-fund
chown -R ipban:ipban "$APP"
echo "codigo em $(git -c safe.directory="$APP" -C "$APP" rev-parse --short HEAD)"

# Banco + segredo (so na primeira vez)
install -d -m 0750 -o root -g ipban /etc/ipban-central
if [[ ! -f "$ENVF" ]]; then
  PW="$(openssl rand -hex 24)"
  sudo -u postgres psql -v ON_ERROR_STOP=1 -q -c "CREATE ROLE ipban LOGIN PASSWORD '$PW';"
  sudo -u postgres createdb -O ipban ipban_saas
  if [[ -n "$DUMP" ]]; then
    sudo -u postgres pg_restore --no-owner --role=ipban -d ipban_saas "$DUMP"
    echo "dump restaurado"
  else
    sudo -u ipban env DATABASE_URL="postgresql://ipban:$PW@127.0.0.1:5432/ipban_saas" node "$APP/central-server/src/db/migrate.js"
  fi
  umask 027
  cat > "$ENVF" <<EOF
DATABASE_URL=postgresql://ipban:$PW@127.0.0.1:5432/ipban_saas
PORT=3000
NODE_ENV=production
EOF
  chown root:ipban "$ENVF"; chmod 0640 "$ENVF"
fi

# Migrations a cada execucao (todas idempotentes), ANTES do restart: o codigo
# novo pode depender de coluna/tabela nova.
sudo -u ipban bash -c "set -a; . '$ENVF'; set +a; node '$APP/central-server/src/db/migrate.js'"

cat > /etc/systemd/system/ipban-central.service <<EOF
[Unit]
Description=IPBan SaaS central-server
After=network-online.target postgresql.service
Wants=network-online.target

[Service]
User=ipban
Group=ipban
WorkingDirectory=$APP/central-server
EnvironmentFile=$ENVF
ExecStart=/usr/bin/node src/app.js
Restart=always
RestartSec=5
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/caddy/Caddyfile <<EOF
$HOST {
	reverse_proxy 127.0.0.1:3000
	encode gzip
}
EOF

systemctl daemon-reload
systemctl enable -q --now ipban-central
systemctl restart ipban-central

# HTTPS so com DNS ja apontando pra esta VM: Caddy tentando certificado antes do
# DNS existir queima o limite do Let's Encrypt (5 validacoes falhas/hora -> 429,
# aconteceu no 1o provisionamento 14/12). Sem DNS: Caddy fica parado, rodar de novo depois.
MYIP="$(curl -s --max-time 10 https://api.ipify.org || true)"
DNSIP="$(getent ahostsv4 "$HOST" | awk 'NR==1{print $1}')"
if [[ -n "$MYIP" && "$MYIP" == "$DNSIP" ]]; then
  systemctl enable -q caddy
  systemctl reload caddy || systemctl restart caddy
else
  systemctl stop caddy
  echo "AVISO: $HOST resolve pra '${DNSIP:-nada}', VM e '$MYIP' -- Caddy parado. Crie o registro A e rode este script de novo."
fi
sleep 3
systemctl is-active ipban-central caddy postgresql
curl -s -o /dev/null -w "local /api/heartbeat sem token -> HTTP %{http_code}\n" -X POST http://127.0.0.1:3000/api/heartbeat

# Firewall local (2a barreira alem do NSG do Azure): Node escuta :3000 em todas as interfaces
ufw allow 22/tcp >/dev/null && ufw allow 80/tcp >/dev/null && ufw allow 443/tcp >/dev/null && ufw --force enable >/dev/null
