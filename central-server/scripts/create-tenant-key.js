// Cria uma chave de API pro tenant (sistema do cliente empurrar lista negra).
// Uso: node scripts/create-tenant-key.js "<nome do tenant>" "<rotulo>" [arquivo-saida]
// A chave aparece UMA vez: no arquivo-saida (permissao 600) se informado,
// senao no stdout. So o hash sha256 fica no banco.
const crypto = require('crypto');
const fs = require('fs');
const { pool } = require('../src/db/pool');
const { hashApiKey } = require('../src/auth/tenantAuth');

async function createTenantKey(tenantName, label) {
  const tenant = await pool.query(`SELECT id FROM tenant WHERE name = $1 ORDER BY id LIMIT 1`, [tenantName]);
  if (tenant.rows.length === 0) {
    throw new Error(`tenant nao encontrado: ${tenantName}`);
  }
  const key = `ipbt_${crypto.randomBytes(32).toString('base64url')}`;
  await pool.query(
    `INSERT INTO tenant_api_key (tenant_id, key_hash, label) VALUES ($1, $2, $3)`,
    [tenant.rows[0].id, hashApiKey(key), label || null]
  );
  return key;
}

if (require.main === module) {
  const [tenantName, label, outFile] = process.argv.slice(2);
  if (!tenantName) {
    console.error('uso: node scripts/create-tenant-key.js "<tenant>" "<rotulo>" [arquivo-saida]');
    process.exitCode = 1;
  } else {
    createTenantKey(tenantName, label)
      .then((key) => {
        if (outFile) {
          // 'wx': nunca sobrescreve arquivo existente (que manteria permissao antiga).
          fs.writeFileSync(outFile, key, { mode: 0o600, flag: 'wx' });
          console.log(`chave gravada em ${outFile}`);
        } else {
          console.log(key);
        }
      })
      .catch((err) => {
        console.error(err.message);
        process.exitCode = 1;
      })
      .finally(() => pool.end());
  }
}

module.exports = { createTenantKey };
