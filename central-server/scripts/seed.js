const { pool } = require('../src/db/pool');

const TENANT_NAME = 'Delirio/André';

// Mesmas chaves do Delirio Manager (server/config/pfsenseStores.js): o Delirio
// empurra a lista negra de cada loja por essa chave. `legacy` = nome usado no
// seed antigo (sem chave), adotado em vez de criar loja duplicada.
const SITES = [
  { key: 'assembleia', name: 'Assembleia', legacy: 'Assembleia' },
  { key: 'citta', name: 'Città' },
  { key: 'barra_shopping', name: 'Barra Shopping', legacy: 'Barra' },
  { key: 'metropolitano', name: 'Metropolitano' },
  { key: 'gavea', name: 'Gávea' },
  { key: 'ipanema', name: 'Ipanema' },
  { key: 'rio_sul', name: 'Rio Sul' },
  { key: 'tijuca', name: 'Tijuca', legacy: 'Tijuca' },
  { key: 'escritorio_central', name: 'Escritório Central' },
  { key: 'niteroi_plaza', name: 'Niterói Plaza', legacy: 'Plaza' },
];

async function getOrCreateTenant() {
  // tenant.name nao tem UNIQUE, entao ON CONFLICT nao protege contra duplicata:
  // procura primeiro e so insere se nao existir.
  const existing = await pool.query(
    `SELECT id FROM tenant WHERE name = $1 ORDER BY id LIMIT 1`,
    [TENANT_NAME]
  );
  if (existing.rows.length > 0) {
    return existing.rows[0].id;
  }
  const inserted = await pool.query(
    `INSERT INTO tenant (name) VALUES ($1) RETURNING id`,
    [TENANT_NAME]
  );
  console.log(`tenant criado: ${TENANT_NAME}`);
  return inserted.rows[0].id;
}

async function ensureSite(tenantId, site) {
  const byKey = await pool.query(
    `SELECT id FROM site WHERE tenant_id = $1 AND site_key = $2`,
    [tenantId, site.key]
  );
  if (byKey.rows.length > 0) {
    return;
  }
  if (site.legacy) {
    const adopted = await pool.query(
      `UPDATE site SET site_key = $3, name = $4
       WHERE id = (SELECT id FROM site WHERE tenant_id = $1 AND name = $2 AND site_key IS NULL
                   ORDER BY id LIMIT 1)
       RETURNING id`,
      [tenantId, site.legacy, site.key, site.name]
    );
    if (adopted.rows.length > 0) {
      console.log(`site adotado: ${site.legacy} -> ${site.key}`);
      return;
    }
  }
  await pool.query(
    `INSERT INTO site (tenant_id, name, site_key) VALUES ($1, $2, $3)`,
    [tenantId, site.name, site.key]
  );
  console.log(`site criado: ${site.key}`);
}

async function seed() {
  const tenantId = await getOrCreateTenant();
  for (const site of SITES) {
    await ensureSite(tenantId, site);
  }
  // Maquina em loja sem chave nunca recebe lista negra: avisa.
  const orphans = await pool.query(
    `SELECT s.name, count(m.id)::int AS machines FROM site s JOIN machine m ON m.site_id = s.id
     WHERE s.tenant_id = $1 AND s.site_key IS NULL GROUP BY s.name`,
    [tenantId]
  );
  for (const o of orphans.rows) {
    console.warn(`AVISO: loja "${o.name}" sem site_key tem ${o.machines} maquina(s) -- nao recebem lista negra`);
  }
}

if (require.main === module) {
  seed()
    .catch((err) => {
      console.error(err);
      process.exitCode = 1;
    })
    .finally(() => pool.end());
}

module.exports = { seed, SITES };
