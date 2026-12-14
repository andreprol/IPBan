const request = require('supertest');
const { pool } = require('../src/db/pool');
const { migrate } = require('../src/db/migrate');
const { hashApiKey } = require('../src/auth/tenantAuth');
const app = require('../src/app');

const KEY = 'ipbt_test-machines';
const OTHER_KEY = 'ipbt_other-machines';
let tenantId;
let otherTenantId;

async function cleanup() {
  await pool.query('DELETE FROM site_blocklist');
  await pool.query('DELETE FROM tenant_api_key');
  await pool.query('DELETE FROM command');
  await pool.query('DELETE FROM ban_event');
  await pool.query('DELETE FROM machine');
  await pool.query('DELETE FROM site');
  await pool.query('DELETE FROM tenant');
}

beforeAll(async () => {
  await migrate();
  await cleanup();
  tenantId = (await pool.query(`INSERT INTO tenant (name) VALUES ('Delirio') RETURNING id`)).rows[0].id;
  otherTenantId = (await pool.query(`INSERT INTO tenant (name) VALUES ('Outro') RETURNING id`)).rows[0].id;
  await pool.query(
    `INSERT INTO site (tenant_id, name, site_key) VALUES ($1,'A','loja_a'), ($1,'B','loja_b'), ($2,'X','loja_x')`,
    [tenantId, otherTenantId]
  );
  await pool.query(
    `INSERT INTO tenant_api_key (tenant_id, key_hash) VALUES ($1,$2), ($3,$4)`,
    [tenantId, hashApiKey(KEY), otherTenantId, hashApiKey(OTHER_KEY)]
  );
});

afterAll(async () => {
  await cleanup();
  await pool.end();
});

const enroll = (site, body, key = KEY) =>
  request(app).post(`/api/sites/${site}/machines`).set('Authorization', `Bearer ${key}`).send(body);
const roster = (site, body, key = KEY) =>
  request(app).put(`/api/sites/${site}/machines`).set('Authorization', `Bearer ${key}`).send(body);
const beat = (token) =>
  request(app).post('/api/heartbeat').set('Authorization', `Bearer ${token}`).send({ events: [] });

test('cadastro cria maquina e devolve token que autentica no heartbeat', async () => {
  const res = await enroll('loja_a', { externalId: 'uuid-1', hostname: 'GERENTE' });
  expect(res.status).toBe(201);
  expect(res.body).toMatchObject({ externalId: 'uuid-1', site: 'loja_a' });
  expect(res.body.token).toMatch(/^ipbm_[A-Za-z0-9_-]{43}$/);
  expect((await beat(res.body.token)).status).toBe(200);

  const row = (await pool.query('SELECT api_token, api_token_hash, tenant_id FROM machine WHERE id = $1', [res.body.machineId])).rows[0];
  expect(row.api_token).toBeNull();
  expect(row.api_token_hash).toBe(hashApiKey(res.body.token));
  expect(row.tenant_id).toBe(tenantId);
});

test('recadastro troca token (antigo da 401) e loja, e zera a versao da lista', async () => {
  const first = await enroll('loja_a', { externalId: 'uuid-2', hostname: 'CAIXA1' });
  await pool.query(`UPDATE machine SET blocklist_version = 'v1', blocklist_applied_at = now() WHERE id = $1`, [first.body.machineId]);
  const second = await enroll('loja_b', { externalId: 'uuid-2', hostname: 'CAIXA1-NOVO' });
  expect(second.status).toBe(201);
  expect(second.body.machineId).toBe(first.body.machineId);
  expect(second.body.token).not.toBe(first.body.token);
  expect((await beat(first.body.token)).status).toBe(401);
  expect((await beat(second.body.token)).status).toBe(200);

  const row = (await pool.query(
    `SELECT s.site_key, m.hostname, m.blocklist_version, m.blocklist_applied_at
     FROM machine m JOIN site s ON s.id = m.site_id WHERE m.id = $1`, [first.body.machineId])).rows[0];
  expect(row).toMatchObject({ site_key: 'loja_b', hostname: 'CAIXA1-NOVO', blocklist_version: null, blocklist_applied_at: null });
});

test('chave invalida 401, loja de outro tenant 404, corpo invalido 400', async () => {
  expect((await enroll('loja_a', { externalId: 'u', hostname: 'H' }, 'ipbt_nope')).status).toBe(401);
  expect((await request(app).post('/api/sites/loja_a/machines').send({})).status).toBe(401);
  expect((await enroll('loja_x', { externalId: 'u3', hostname: 'H' })).status).toBe(404);
  expect((await enroll('nao_existe', { externalId: 'u3', hostname: 'H' })).status).toBe(404);
  for (const bad of [
    {}, { externalId: 'u3' }, { hostname: 'H' },
    { externalId: '', hostname: 'H' },
    { externalId: 'a_b', hostname: 'H' },
    { externalId: 'a'.repeat(65), hostname: 'H' },
    { externalId: 'u3', hostname: 'h h' },
    { externalId: 'u3', hostname: 'h'.repeat(64) },
    { externalId: 5, hostname: 'H' },
  ]) {
    expect((await enroll('loja_a', bad)).status).toBe(400);
  }
  expect((await roster('loja_x', { machines: [] })).status).toBe(404);
  expect((await roster('loja_a', { machines: 'x' })).status).toBe(400);
});

test('mesmo hostname em duas lojas e permitido', async () => {
  const a = await enroll('loja_a', { externalId: 'uuid-g1', hostname: 'Gerente' });
  const b = await enroll('loja_b', { externalId: 'uuid-g2', hostname: 'Gerente' });
  expect(a.status).toBe(201);
  expect(b.status).toBe(201);
});

test('token antigo em claro migrado continua autenticando', async () => {
  const site = (await pool.query(`SELECT id FROM site WHERE site_key = 'loja_a'`)).rows[0].id;
  await pool.query(
    `INSERT INTO machine (site_id, hostname, api_token) VALUES ($1, 'BRUNO-LEGADO', 'legacy-plain-token')`, [site]
  );
  expect((await beat('legacy-plain-token')).status).toBe(401); // ainda sem hash
  await migrate();
  expect((await beat('legacy-plain-token')).status).toBe(200);
  const row = (await pool.query(`SELECT api_token, tenant_id FROM machine WHERE hostname = 'BRUNO-LEGADO'`)).rows[0];
  expect(row.api_token).toBeNull();
  expect(row.tenant_id).toBe(tenantId);
});

test('roster move maquina, zera versao, ignora outro tenant e desconhecido', async () => {
  const m1 = await enroll('loja_a', { externalId: 'uuid-r1', hostname: 'R1' });
  const m2 = await enroll('loja_b', { externalId: 'uuid-r2', hostname: 'R2' });
  await pool.query(`UPDATE machine SET blocklist_version = 'v9' WHERE id IN ($1,$2)`, [m1.body.machineId, m2.body.machineId]);
  const foreign = (await pool.query(
    `INSERT INTO machine (tenant_id, site_id, external_id, hostname)
     SELECT $1, id, 'uuid-foreign', 'F' FROM site WHERE site_key = 'loja_x' RETURNING id`, [otherTenantId])).rows[0].id;

  const res = await roster('loja_b', { machines: [
    { externalId: 'uuid-r1', hostname: 'R1-RENOMEADA' }, // move a -> b
    { externalId: 'uuid-r2', hostname: 'R2' },            // ja esta em b
    { externalId: 'uuid-foreign', hostname: 'F' },        // outro tenant: desconhecido
    { externalId: 'uuid-naoexiste', hostname: 'N' },
    { externalId: 'bad id', hostname: 'N' },              // invalido
  ] });
  expect(res.status).toBe(200);
  expect(res.body).toEqual({ site: 'loja_b', matched: 2, moved: 1, unknown: 2, rejected: 1 });

  const rows = (await pool.query(
    `SELECT m.id, s.site_key, m.hostname, m.blocklist_version FROM machine m JOIN site s ON s.id = m.site_id
     WHERE m.id = ANY($1)`, [[m1.body.machineId, m2.body.machineId, foreign]])).rows;
  const by = (id) => rows.find((r) => r.id === id);
  expect(by(m1.body.machineId)).toMatchObject({ site_key: 'loja_b', hostname: 'R1-RENOMEADA', blocklist_version: null });
  expect(by(m2.body.machineId)).toMatchObject({ site_key: 'loja_b', blocklist_version: 'v9' });
  expect(by(foreign)).toMatchObject({ site_key: 'loja_x', hostname: 'F' });
});

test('migration roda 2x sem erro', async () => {
  await migrate();
  await migrate();
});
