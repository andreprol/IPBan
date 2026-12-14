-- Cadastro de maquina por sistema do cliente: identidade externa (external_id),
-- token guardado so como hash, hostname deixa de ser unico (ex.: "Gerente" em varias lojas).
-- O migrator roda TODOS os arquivos a cada execucao: tudo aqui precisa ser idempotente.

ALTER TABLE machine ADD COLUMN IF NOT EXISTS tenant_id INTEGER REFERENCES tenant(id);
UPDATE machine m SET tenant_id = s.tenant_id
  FROM site s WHERE m.site_id = s.id AND m.tenant_id IS NULL;

ALTER TABLE machine ADD COLUMN IF NOT EXISTS external_id TEXT;
CREATE UNIQUE INDEX IF NOT EXISTS machine_tenant_external_uq
  ON machine (tenant_id, external_id) WHERE external_id IS NOT NULL;

ALTER TABLE machine DROP CONSTRAINT IF EXISTS machine_hostname_key;

ALTER TABLE machine ADD COLUMN IF NOT EXISTS api_token_hash TEXT;
CREATE UNIQUE INDEX IF NOT EXISTS machine_api_token_hash_uq
  ON machine (api_token_hash) WHERE api_token_hash IS NOT NULL;
UPDATE machine SET api_token_hash = encode(sha256(convert_to(api_token, 'UTF8')), 'hex')
  WHERE api_token IS NOT NULL AND api_token_hash IS NULL;
ALTER TABLE machine ALTER COLUMN api_token DROP NOT NULL;
UPDATE machine SET api_token = NULL WHERE api_token_hash IS NOT NULL AND api_token IS NOT NULL;
