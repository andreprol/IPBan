-- Lista negra permanente por loja (site), empurrada por um sistema do cliente
-- (ex.: Delirio Manager) e aplicada pelo Companion na Blacklist do IPBan.
-- O migrator roda TODOS os arquivos a cada execucao: tudo aqui precisa ser idempotente.

-- Chave estavel da loja, igual a usada pelo sistema do cliente (ex.: 'escritorio_central').
ALTER TABLE site ADD COLUMN IF NOT EXISTS site_key TEXT;
CREATE UNIQUE INDEX IF NOT EXISTS site_tenant_key_uq
  ON site (tenant_id, site_key) WHERE site_key IS NOT NULL;

-- Chave de API por cliente (tenant). So o hash sha256 fica guardado.
CREATE TABLE IF NOT EXISTS tenant_api_key (
  id SERIAL PRIMARY KEY,
  tenant_id INTEGER NOT NULL REFERENCES tenant(id),
  key_hash TEXT NOT NULL UNIQUE,
  label TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  revoked_at TIMESTAMPTZ
);

-- Lista atual de cada loja. version = sha256 da lista normalizada (ordenada, sem
-- repeticao): reenviar a mesma lista nao muda nada.
CREATE TABLE IF NOT EXISTS site_blocklist (
  site_id INTEGER PRIMARY KEY REFERENCES site(id),
  version TEXT NOT NULL,
  ips TEXT[] NOT NULL DEFAULT '{}',
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Versao que o Companion da maquina diz ja ter aplicado (observabilidade).
ALTER TABLE machine ADD COLUMN IF NOT EXISTS blocklist_version TEXT;
ALTER TABLE machine ADD COLUMN IF NOT EXISTS blocklist_applied_at TIMESTAMPTZ;
