const { pool } = require('../src/db/pool');

const TENANT_NAME = 'Delirio/André';

const SITES = [
  'Assembleia', 'Tijuca', 'Plaza', 'Barra', 'Niteroi',
  'Shopping1', 'Shopping2', 'Shopping3', 'Shopping4', 'Shopping5',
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

async function seed() {
  const tenantId = await getOrCreateTenant();

  for (const siteName of SITES) {
    const existing = await pool.query(
      `SELECT id FROM site WHERE tenant_id = $1 AND name = $2`,
      [tenantId, siteName]
    );
    if (existing.rows.length === 0) {
      await pool.query(
        `INSERT INTO site (tenant_id, name) VALUES ($1, $2)`,
        [tenantId, siteName]
      );
      console.log(`site criado: ${siteName}`);
    }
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

module.exports = { seed };
