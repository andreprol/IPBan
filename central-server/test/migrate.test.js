const { pool } = require('../src/db/pool');
const { migrate } = require('../src/db/migrate');

afterAll(async () => {
  await pool.end();
});

test('migrate cria as 5 tabelas esperadas', async () => {
  await migrate();
  const { rows } = await pool.query(
    `SELECT table_name FROM information_schema.tables
     WHERE table_schema = 'public' AND table_name IN
     ('tenant','site','machine','ban_event','command')`
  );
  expect(rows.map((r) => r.table_name).sort()).toEqual(
    ['ban_event', 'command', 'machine', 'site', 'tenant']
  );
});
